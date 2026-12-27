//! Groups: what is kept of one, what its members publish, and how each of
//! them keeps up with the others.
//!
//! Every member writes to a record of their own and hands their keys to the
//! others there (see `group_keys`); who is in the group follows from signed
//! statements that all pass on (see `group_roster`). Nobody has to be online
//! for the others to go on. The app does the same in
//! app/lib/chat_engine.dart.

use super::group_keys::{
    member_tag, offer_id, GroupKeys, GroupMessage, Parcel, ReaderState, Standing, GROUP_DOMAIN,
};
use super::group_roster::{Roster, Statement};
use super::*;

/// Groups of this version: every member has keys of their own
pub(crate) const GROUP_KIND: u8 = 3;
/// Subkeys in a group member's record.
pub(crate) const GROUP_SLOTS: u16 = 128;
/// Most members taken from a list.
const MAX_MEMBERS: usize = 256;
/// Most people a group is offered to: what fits in a member's record
const MAX_PEOPLE: usize = 32;

// A member's record: the header, their offer, boxes with their keys, the list
// of members, and the ring of messages
const OFFER_SLOT: ValueSubkey = 1;
const BOX_SLOT: ValueSubkey = 2;
const BOX_SLOTS: usize = 8;
const LIST_SLOT: ValueSubkey = 10;
const LIST_SLOTS: usize = 4;
const RING_SLOT: u16 = 14;
/// Sizes a member's record may have
const GROUP_SIZES: std::ops::RangeInclusive<u16> = RING_SLOT + 2..=512;

/// How often other conversations are visited for a group at first; less and
/// less often while nothing comes of it
const MAIL_INTERVAL: Duration = Duration::from_secs(60);
/// How old a used key gets: whoever copied a member's keys can read no
/// further than that
const EPOCH_AGE_MS: u64 = 24 * 3600 * 1000;
/// How old the one-time keys we publish get once used, and how long they are
/// kept after that for what is on its way
const OFFER_AGE_MS: u64 = 3600 * 1000;
/// How long a record that is given up may be read for what is missing in it
const OVER_LIMIT_MS: u64 = 600_000;

/// The ring as the functions for pages count it: a record of one subkey
/// less than the ring's own first, and its messages
fn ring_slots(slots: u16) -> u16 {
    slots - RING_SLOT + 1
}
const RING_BASE: ValueSubkey = RING_SLOT as ValueSubkey - 1;

fn is_false(b: &bool) -> bool {
    !b
}

/// Another member, kept by their record
#[derive(Serialize, Deserialize, Clone, Default)]
pub(crate) struct Member {
    pub(crate) name: String,
    /// Their signing key in the group: who they are, whatever record they
    /// write to
    #[serde(default)]
    public: String,
    /// The conversation with them, if they are a contact who invited us or
    /// whom we invited
    #[serde(default, skip_serializing_if = "Option::is_none")]
    via: Option<String>,
    /// What we have received from this member
    #[serde(default)]
    seen: Seen,
    /// How far this member has confirmed reading our messages
    #[serde(default)]
    acked: u64,
    /// The newest epoch of ours they say they have
    #[serde(default)]
    got: u64,
    /// The member's header said they left, and we said so once
    #[serde(default, skip_serializing_if = "is_false")]
    left: bool,
    /// The count of the newest header of theirs that was read
    #[serde(default)]
    header_count: u64,
    /// The one-time keys they publish
    #[serde(default, skip_serializing_if = "Option::is_none")]
    offer: Option<KeyOffer>,
    /// Another member's word on where they write now
    #[serde(default, skip_serializing_if = "Option::is_none")]
    elsewhere: Option<String>,
    /// Since when we know that they go on in another record
    #[serde(default, skip_serializing_if = "Option::is_none")]
    over_since: Option<u64>,
    /// The boxes that had nothing for us, and the list taken last
    #[serde(skip)]
    tried: String,
    #[serde(skip)]
    listed: String,
    /// How often in a row their record could not be read, and when to try
    /// again
    #[serde(skip)]
    wait: Option<(u32, Instant)>,
}

impl Member {
    pub(crate) fn tag(&self) -> String {
        member_tag(&self.public)
    }
}

/// Where to read something in several subkeys: how many, and the SHA-256 of
/// it all
#[derive(Serialize, Deserialize, Debug, Clone, Default, PartialEq)]
struct PartsRef(usize, String);

impl PartsRef {
    fn check(&self, most: usize) -> AnyResult<()> {
        let hex = self.1.len() == 64 && self.1.bytes().all(|b| b.is_ascii_hexdigit());
        if !(1..=most).contains(&self.0) || !hex {
            return Err("it does not say where to read its keys".into());
        }
        Ok(())
    }
}

/// What the subkeys beside our header hold, so that they are written only
/// when it changes
#[derive(Serialize, Deserialize, Clone, Default)]
struct Wrote {
    offer: String,
    boxes: PartsRef,
    /// The digest and epoch of the list, and where it is
    list: (String, u64),
    list_at: PartsRef,
}

#[derive(Serialize, Deserialize, Clone, Default)]
pub(crate) struct Group {
    /// Random id shared by all members
    pub(crate) gid: String,
    /// The group's name as its creator set it
    pub(crate) title: String,
    /// Our record and its owner keypair
    pub(crate) head: String,
    head_owner: String,
    slots: u16,
    next_seq: u64,
    #[serde(default)]
    pub(crate) spill: Spill,
    /// The other members, by record
    #[serde(default)]
    pub(crate) members: BTreeMap<String, Member>,
    /// Admins: contacts invited but not joined yet, by conversation id
    #[serde(default)]
    invited: BTreeMap<String, String>,
    /// Of those, whom the invitation has still to be sent to
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    tell: BTreeSet<String>,
    /// The first message number kept in our current record
    #[serde(default)]
    first: u64,
    /// GROUP_KIND, or less in a group of an earlier version, which is over
    #[serde(default)]
    pub(crate) kind: u8,
    /// Our signing key pair in this group: who we are here
    #[serde(default)]
    pair: String,
    /// Who is in the group, and who may change that
    #[serde(default)]
    pub(crate) roster: Roster,
    /// The keys of messages: each has one of its own
    #[serde(default, rename = "chains")]
    keys: GroupKeys,
    /// The record we are about to go on in and its owner keypair: kept
    /// before the old record says so, since the others go by that
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) next: Option<(String, String)>,
    /// Those we have to leave behind and still share a record with
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    gone: BTreeSet<String>,
    /// We were removed: nothing more is read or written
    #[serde(default, skip_serializing_if = "is_false")]
    closed: bool,
    /// Our header is not yet as it should be
    #[serde(default, skip_serializing_if = "is_false")]
    stale: bool,
    /// Which writing of our header the last one was: it only grows
    #[serde(default)]
    count: u64,
    #[serde(default)]
    wrote: Wrote,
    /// The read confirmations last published in our header
    #[serde(skip)]
    acks_sent: BTreeMap<String, u64>,
}

impl Group {
    /// Whether it is a group of this version that we are in
    fn usable(&self) -> bool {
        self.kind == GROUP_KIND && !self.closed
    }

    fn public(&self) -> String {
        KeyPair::from_str(&self.pair).map(|pair| pair.key().to_string()).unwrap_or_default()
    }

    /// What we go by in this group
    fn me(&self) -> String {
        member_tag(&self.public())
    }

    fn is_admin(&self) -> bool {
        self.usable() && self.roster.is_admin(&self.me())
    }

    fn with_tag(&self, tag: &str) -> Option<&String> {
        self.members.iter().find(|(_, m)| m.tag() == tag).map(|(head, _)| head)
    }

    /// The record of the member we call `name`
    fn called(&self, name: &str) -> AnyResult<String> {
        let found = self.members.iter().find(|(_, m)| m.name == name);
        Ok(found.map(|(head, _)| head.clone()).ok_or_else(|| format!("{name} is not a member"))?)
    }

    fn reads(&self, head: &str) -> bool {
        self.members.keys().any(|other| same_record(other, head))
    }

    /// A name for a member that no other has here
    fn label(&self, given: &str) -> String {
        let name = short_name(given);
        let taken = |n: &str| self.members.values().any(|m| m.name == n);
        if !taken(&name) {
            return name;
        }
        (2..).map(|i| format!("{name} ({i})")).find(|n| !taken(n)).unwrap()
    }

    /// Where everyone writes, by tag, as far as we know
    fn heads(&self, own: &str) -> BTreeMap<String, String> {
        let others = self.members.iter().map(|(head, m)| (m.tag(), head.clone()));
        others.chain([(self.me(), own.to_owned())]).collect()
    }

    fn acks(&self) -> BTreeMap<String, u64> {
        self.members.values().map(|m| (m.tag(), m.seen.floor)).collect()
    }

    fn sealed_for_members(&self, what: &str, tag: &str, epoch: u64) -> String {
        format!("{GROUP_DOMAIN}|{what}|{}|{tag}|{epoch}", self.gid)
    }

    /// Everyone in the group but us, with what they are here
    pub(crate) fn listing(&self) -> Vec<String> {
        let role = |m: &Member| {
            let tag = m.tag();
            if self.kind != GROUP_KIND {
                ""
            } else if tag == self.roster.creator_tag() {
                " (creator)"
            } else if self.roster.is_admin(&tag) {
                " (admin)"
            } else {
                ""
            }
        };
        self.members.values().map(|m| format!("{}{}", m.name, role(m))).collect()
    }
}

/// The members' part of a header: sealed with the writer's header key
#[derive(Serialize, Deserialize, Debug, Default)]
struct Private {
    /// The record its writer goes on in
    #[serde(default, skip_serializing_if = "Option::is_none")]
    to: Option<String>,
    /// The list of members, and a digest of what is in it: the same for
    /// everyone who has the same
    #[serde(default)]
    l: Option<PartsRef>,
    #[serde(default)]
    d: String,
}

#[derive(Serialize, Deserialize, Debug)]
struct SealedPart {
    #[serde(with = "ratchet::b64")]
    n: Vec<u8>,
    #[serde(with = "ratchet::b64")]
    c: Vec<u8>,
}

/// The list of members as one passes it on
#[derive(Serialize, Deserialize)]
struct MemberList {
    /// Statements, not yet checked
    say: Vec<serde_json::Value>,
    /// Where each member writes, by tag
    at: BTreeMap<String, String>,
}

/// A group header as stored: its text as it was written, and the signature of
/// the writer's key in the group over it
#[derive(Serialize, Deserialize)]
struct Signed {
    b: String,
    #[serde(with = "ratchet::b64")]
    s: Vec<u8>,
}

#[derive(Serialize, Deserialize, Default)]
struct Body {
    v: u8,
    /// Which writing of the header this is: a time that only grows
    c: u64,
    next: u64,
    #[serde(default)]
    main: Option<u64>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pages: BTreeMap<u64, String>,
    /// How far the writer has read each other member, by tag
    #[serde(default)]
    acks: BTreeMap<String, u64>,
    /// The newest epoch the writer has of each other member
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    got: BTreeMap<String, u64>,
    /// The writer's epoch; 0 before there is one
    #[serde(default, skip_serializing_if = "no_count")]
    e: u64,
    /// The name of the offer in OFFER_SLOT
    #[serde(default, skip_serializing_if = "Option::is_none")]
    o: Option<String>,
    /// What is in the subkeys from BOX_SLOT
    #[serde(default, skip_serializing_if = "Option::is_none")]
    k: Option<PartsRef>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    x: Option<SealedPart>,
    /// The first message number kept in this record
    #[serde(default, skip_serializing_if = "Option::is_none")]
    first: Option<u64>,
    #[serde(default, skip_serializing_if = "is_false")]
    left: bool,
    /// The writer goes on in another record, which the sealed part names
    #[serde(default, skip_serializing_if = "is_false")]
    over: bool,
    /// The tags of those the writer moved away from
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    gone: Vec<String>,
}

/// What the signature is over, for the header in the record `head`
fn head_text(gid: &str, head: &str, body: &str) -> String {
    let head: Vec<&str> = head.split(':').take(2).collect();
    format!("{GROUP_DOMAIN}|head|{gid}|{}|{body}", head.join(":"))
}

/// Check everything a member's header says but its signature: every number is
/// in range and every key parses. `sent` is the number of our last message,
/// which nobody can confirm more than.
fn check_body(body: &str, me: &str, slots: u16, sent: u64) -> AnyResult<(PeerHeader, Body)> {
    let head: Body =
        serde_json::from_str(body).map_err(|e| format!("its header is not valid: {e}"))?;
    if head.v != 4 {
        return Err("its header is of another version".into());
    }
    let in_range = |n: u64| n <= MAX_HEADER_COUNT;
    let got = head.got.get(me).copied().unwrap_or(0);
    if head.c == 0 || !in_range(head.c) || !in_range(head.e) || !in_range(got) {
        return Err("a count in its header is out of range".into());
    }
    let tags = head.o.iter().chain(&head.gone);
    if head.gone.len() > 4 * MAX_MEMBERS || !tags.into_iter().all(|t| is_tag(t)) {
        return Err("its header names no member or offer where it should".into());
    }
    if let Some(boxes) = &head.k {
        boxes.check(BOX_SLOTS)?;
    }
    let outer = Header {
        next: head.next,
        ack: head.acks.get(me).copied().unwrap_or(0),
        main: head.main,
        pages: head.pages.clone(),
        ..Default::default()
    };
    let mut outbox = check_outbox(&outer, ring_slots(slots), sent)?;
    outbox.first = head.first.unwrap_or(1);
    if outbox.first == 0 || outbox.first > head.next {
        return Err("its first message number is out of range".into());
    }
    Ok((outbox, head))
}

/// The boxes for one reader among those a member publishes
fn boxes_for(tag: &str, data: &[u8]) -> AnyResult<Vec<Parcel>> {
    let all: BTreeMap<String, serde_json::Value> = serde_json::from_slice(data)?;
    let mine = all.get(tag).cloned().unwrap_or_else(|| serde_json::json!([]));
    Ok(serde_json::from_value(mine)?)
}

fn sha256_hex(data: &[u8]) -> String {
    use sha2::Digest;
    data_encoding::HEXLOWER.encode(&sha2::Sha256::digest(data))
}

/// Whether `signature`, in base64, is `public`'s over `text`
fn signed_by(api: &VeilidAPI, public: &str, text: &str, signature: &str) -> bool {
    let check = || -> AnyResult<bool> {
        if !is_public_key(public) {
            return Ok(false);
        }
        let raw = data_encoding::BASE64.decode(signature.as_bytes())?;
        if raw.len() != 64 {
            return Ok(false);
        }
        let crypto = api.crypto()?;
        let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
        let signature = Signature::new(CRYPTO_KIND_VLD0, BareSignature::new(&raw));
        Ok(cs.verify(&PublicKey::from_str(public)?, text.as_bytes(), &signature)?)
    };
    check().unwrap_or(false)
}

fn sign(api: &VeilidAPI, pair: &str, text: &str) -> AnyResult<Vec<u8>> {
    let own = KeyPair::from_str(pair)?;
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let signature = cs.sign(&own.key(), &own.secret(), text.as_bytes())?;
    Ok(signature.value().as_ref().to_vec())
}

/// Say something about the group's members, signed with our key there
fn declare(api: &VeilidAPI, group: &mut Group, mut said: Statement) -> AnyResult<()> {
    said.a = group.me();
    said.c = now_ms().max(group.roster.last_count(&said.a) + 1);
    let signature = sign(api, &group.pair, &said.text(&group.gid))?;
    said.s = data_encoding::BASE64.encode(&signature);
    group.roster.say(said);
    group.stale = true;
    Ok(())
}

/// The creator: what a member may do from now on. Of what a former admin
/// said, that counts which we know of now.
fn set_admin(api: &VeilidAPI, group: &mut Group, public: &str, admin: bool) -> AnyResult<()> {
    let (t, u) = match admin {
        true => ("admin", 0),
        false => ("demote", group.roster.last_count(&member_tag(public))),
    };
    let said = Statement { t: t.into(), i: public.to_owned(), u, ..Default::default() };
    declare(api, group, said)
}

/// Check the record and the key a contact gives when they join: not ours, and
/// not somebody's who is or was in the group. Taken as it comes, a reply
/// could put its sender in another member's place.
fn check_joining(profile: &Profile, group: &Group, ctl: &GroupCtl) -> AnyResult<()> {
    let key = record_key(&ctl.head).map_err(|_| "it names no record")?;
    if profile.is_ours(&key) {
        return Err("it names a record of ours".into());
    }
    if group.reads(&ctl.head) {
        return Err("it names a record that someone in the group has".into());
    }
    if !is_public_key(&ctl.i) {
        return Err("it has no key".into());
    }
    let tag = member_tag(&ctl.i);
    if tag == group.me() || group.with_tag(&tag).is_some() || group.roster.is_gone(&tag) {
        return Err("it has a key that someone in the group has, or had".into());
    }
    Ok(())
}

/// Check an invitation to a group, and make of it what is kept until the
/// user answers: every part of it is what it has to be, or it is refused.
pub(crate) fn check_invite(profile: &Profile, ctl: &GroupCtl) -> AnyResult<GroupInvite> {
    if !is_id(&ctl.gid) {
        return Err("it names no group".into());
    }
    if !GROUP_SIZES.contains(&ctl.slots) {
        return Err(format!("it asks for records of {} parts", ctl.slots).into());
    }
    if !is_public_key(&ctl.creator) || !is_public_key(&ctl.by) {
        return Err("it does not say whose group it is: they may have an older version".into());
    }
    let head = record_key(&ctl.head).map_err(|_| "its sender's record is not a record")?;
    if profile.is_ours(&head) {
        return Err("it names a record of ours as its sender's".into());
    }
    let title = short_name(&ctl.name);
    Ok(GroupInvite {
        gid: ctl.gid.clone(),
        name: handle(&title),
        title,
        creator: ctl.creator.clone(),
        by: ctl.by.clone(),
        head: ctl.head.clone(),
        slots: ctl.slots,
    })
}

impl Node {
    fn keep_group(&mut self, name: &str, group: &Group) -> AnyResult<()> {
        self.profile.groups.insert(name.to_owned(), group.clone());
        self.save()
    }

    fn group(&self, name: &str) -> AnyResult<Group> {
        let group = self.profile.groups.get(name);
        let group = group.ok_or_else(|| format!("no group named {name}"))?;
        if group.kind != GROUP_KIND {
            return Err(format!(
                "the group {name} was made by an earlier version of Kast: it has to be made again"
            )
            .into());
        }
        if group.closed {
            return Err(format!("you are not in the group {name} any more").into());
        }
        if !GROUP_SIZES.contains(&group.slots) || group.next_seq == 0 {
            return Err(format!("the group {name} is not usable as it is stored").into());
        }
        Ok(group.clone())
    }

    /// Write `data` to the subkeys of our record from `slot` on.
    async fn write_parts(
        &self,
        group: &Group,
        slot: ValueSubkey,
        most: usize,
        data: &[u8],
    ) -> AnyResult<PartsRef> {
        let size = max_value_single(group.slots);
        let parts: Vec<&[u8]> = data.chunks(size).collect();
        if parts.len() > most {
            return Err("the group has too many members for our record".into());
        }
        let key = RecordKey::from_str(&group.head)?;
        for (at, part) in parts.iter().enumerate() {
            self.put("publish group keys", &key, slot + at as ValueSubkey, part).await?;
        }
        Ok(PartsRef(parts.len(), sha256_hex(data)))
    }

    /// Read what a member's header says is in the subkeys from `slot` on.
    /// None if what is there is not that, or not yet.
    async fn read_parts(
        &self,
        key: &RecordKey,
        slot: ValueSubkey,
        at: &PartsRef,
    ) -> AnyResult<Option<Vec<u8>>> {
        let mut jobs = Vec::new();
        for part in 0..at.0 {
            let (rc, key) = (self.rc.clone(), key.clone());
            jobs.push(tokio::spawn(async move {
                retry("read group keys", || async {
                    rc.get_dht_value(key.clone(), slot + part as ValueSubkey, true).await
                })
                .await
            }));
        }
        let mut out = Vec::new();
        for job in jobs {
            match job.await?? {
                Some(value) => out.extend_from_slice(value.data()),
                None => return Ok(None),
            }
        }
        if sha256_hex(&out) != at.1 {
            self.once(
                "a member's keys or list are not what their header says; trying again".into(),
            );
            return Ok(None);
        }
        Ok(Some(out))
    }

    /// Publish our side of a group: what changed of our offer, the boxes with
    /// our keys and the list of members, and then the header that vouches for
    /// them. With `to`, the last header of this record: it names the next.
    async fn write_group(&self, group: &mut Group, to: Option<&str>) -> AnyResult<()> {
        let vld0 = Vld0(&self.api);
        let key = RecordKey::from_str(&group.head)?;
        self.open_ours(&group.head, KeyPair::from_str(&group.head_owner)?).await?;
        let size = max_value_single(group.slots);
        let offer = group.keys.offer().cloned().ok_or("the group has no keys yet")?;
        let id = offer_id(&offer);
        if group.wrote.offer != id {
            let data = serde_json::to_vec(&offer)?;
            self.put("publish group keys", &key, OFFER_SLOT, &data).await?;
            group.wrote.offer = id.clone();
        }
        let (me, epoch) = (group.me(), group.keys.epoch());
        let (mut boxes, mut sealed) = (None, None);
        if let Some(head_key) = group.keys.head_key() {
            let data = group.keys.boxes(BOX_SLOTS * size)?;
            if group.wrote.boxes.1 != sha256_hex(&data) {
                group.wrote.boxes = self.write_parts(group, BOX_SLOT, BOX_SLOTS, &data).await?;
            }
            boxes = Some(group.wrote.boxes.clone());
            let heads = group.heads(to.unwrap_or(&group.head));
            let digest = group.roster.digest(&heads);
            if group.wrote.list != (digest.clone(), epoch) {
                let say: Result<_, _> =
                    group.roster.statements().map(serde_json::to_value).collect();
                let list = serde_json::to_vec(&MemberList { say: say?, at: heads })?;
                let ad = group.sealed_for_members("list", &me, epoch);
                let (nonce, body) = vld0.seal(&head_key, &list, ad.as_bytes())?;
                let data = [nonce, body].concat();
                group.wrote.list_at = self.write_parts(group, LIST_SLOT, LIST_SLOTS, &data).await?;
                group.wrote.list = (digest.clone(), epoch);
            }
            let private = Private {
                to: to.map(str::to_owned),
                l: Some(group.wrote.list_at.clone()),
                d: digest,
            };
            let ad = group.sealed_for_members("head", &me, epoch);
            let (n, c) = vld0.seal(&head_key, &serde_json::to_vec(&private)?, ad.as_bytes())?;
            sealed = Some(SealedPart { n, c });
        }
        group.count = now_ms().max(group.count + 1);
        let acks = group.acks();
        let body = Body {
            v: 4,
            c: group.count,
            next: group.next_seq,
            main: group.spill.main,
            pages: group.spill.pages.iter().map(|(p, r)| (*p, r.key.clone())).collect(),
            acks: acks.clone(),
            got: group.keys.got(),
            e: epoch,
            o: Some(id),
            k: boxes,
            x: sealed,
            first: (group.first > 1).then_some(group.first),
            left: false,
            over: to.is_some(),
            gone: if to.is_some() { group.gone.iter().cloned().collect() } else { Vec::new() },
        };
        let b = serde_json::to_string(&body)?;
        let s = sign(&self.api, &group.pair, &head_text(&group.gid, &group.head, &b))?;
        let bytes = serde_json::to_vec(&Signed { b, s })?;
        if bytes.len() > size {
            return Err("the group has too many members for its header".into());
        }
        self.put("publish group header", &key, 0, &bytes).await?;
        group.stale = false;
        group.acks_sent = acks;
        self.flush(&key, "group").await;
        Ok(())
    }

    /// Bring a group up to date: every other member's record, and then our
    /// own side of it.
    pub(crate) async fn sync_group(&mut self, name: &str) -> AnyResult<()> {
        let mut group = self.group(name)?;
        let mut queue: VecDeque<String> =
            group.members.values().filter(|m| !m.left).map(Member::tag).collect();
        let mut turns = 0;
        while let Some(tag) = queue.pop_front() {
            turns += 1;
            let Some(head) = group.with_tag(&tag).cloned() else { continue };
            // A member whose record could not be read is left alone for a
            // while, so that it does not slow every round for the others
            let wait = group.members[&head].wait;
            if turns > 4 * MAX_MEMBERS || wait.is_some_and(|(_, until)| Instant::now() < until) {
                continue;
            }
            // What one member wrote, or failed to, stops at that member: the
            // others are still read, and what was read is still saved
            let read = self.sync_member(name, &mut group, &head).await;
            if group.closed {
                self.keep_group(name, &group)?;
                status(format!("you were removed from the group {name}; nothing new will arrive"));
                return Ok(());
            }
            match read {
                Ok(next) => {
                    queue.extend(next);
                    if let Some(member) = group.members.get_mut(&head) {
                        member.wait = None;
                    }
                }
                Err(e) => {
                    let Some(member) = group.members.get_mut(&head) else { continue };
                    let failed = wait.map_or(0, |(n, _)| n) + 1;
                    let pause = POLL_INTERVAL * (1 << failed.min(5));
                    member.wait = Some((failed, Instant::now() + pause));
                    self.once(format!("{} is not read for now: {e}", member.name));
                }
            }
        }
        self.tend_group(name, &mut group).await
    }

    /// Read one member's record: who they say is in the group, their keys,
    /// and the messages we lack. Returns the tags of those to read next.
    async fn sync_member(
        &mut self,
        name: &str,
        group: &mut Group,
        head: &str,
    ) -> AnyResult<Vec<String>> {
        let rc = self.rc.clone();
        let (slots, me) = (group.slots, group.me());
        let key = record_key(head)?;
        if self.open_theirs(&key).await? {
            match rc.watch_dht_values(key.clone(), None, None, None).await {
                Ok(true) => {}
                _ => status("a member's record could not be watched; relying on polling"),
            }
        }
        let read =
            retry("read member header", || async { rc.get_dht_value(key.clone(), 0, true).await });
        let Some(value) = read.await? else { return Ok(Vec::new()) };
        let signed: Signed =
            serde_json::from_slice(value.data()).map_err(|_| "its header is not valid")?;
        let (header, body) = check_body(&signed.b, &me, slots, group.next_seq.saturating_sub(1))?;
        let member = group.members.get_mut(head).ok_or("they are not a member")?;
        let signature = data_encoding::BASE64.encode(&signed.s);
        let text = head_text(&group.gid, head, &signed.b);
        if !signed_by(&self.api, &member.public, &text, &signature) {
            return Err("its header is not signed with their key".into());
        }
        if body.c < member.header_count {
            return Err("its header is older than one already read".into());
        }
        member.header_count = body.c;
        member.got = body.got.get(&me).copied().unwrap_or(0);
        let tag = member.tag();
        if body.gone.contains(&me) && group.roster.is_admin(&tag) {
            group.closed = true;
            return Ok(Vec::new());
        }
        if let Some(id) = &body.o {
            if member.offer.as_ref().map(offer_id).as_ref() != Some(id) {
                let read = retry("read group keys", || async {
                    rc.get_dht_value(key.clone(), OFFER_SLOT, true).await
                });
                let offer = read
                    .await?
                    .and_then(|v| serde_json::from_slice::<KeyOffer>(v.data()).ok())
                    .filter(|o| offer_id(o) == *id && is_offer(o));
                if offer.is_some() {
                    member.offer = offer;
                }
            }
        }
        self.take_boxes(name, group, head, &key, &body).await?;
        let mut next = Vec::new();
        let private = match (&body.x, group.keys.head_key_of(&tag, body.e)) {
            (Some(x), Some(head_key)) => {
                let ad = group.sealed_for_members("head", &tag, body.e);
                let plain = Vld0(&self.api).open(&head_key, &x.n, &x.c, ad.as_bytes())?;
                let private: Private = serde_json::from_slice(&plain)?;
                next = self.take_list(name, group, head, &key, body.e, &private).await?;
                Some(private)
            }
            _ => None,
        };
        let Some(member) = group.members.get_mut(head).filter(|_| !group.closed) else {
            return Ok(next);
        };
        let Some(private) = private.or_else(|| (!body.over).then(Private::default)) else {
            // They went on without having given us the keys to see where:
            // another member's word has to do
            let tried = body.k.as_ref().is_none_or(|boxes| member.tried == boxes.1);
            if let Some(to) = member.elsewhere.clone().filter(|_| tried) {
                next.extend(self.go_to(name, group, head, &to).await?);
            }
            return Ok(next);
        };
        // A record the member moved to starts at the number they had reached
        member.seen.raise(header.first - 1);
        member.acked = member.acked.max(header.ack);
        if !group.keys.reads(&tag) {
            return Ok(next);
        }
        let (whole, waiting) = self.read_messages(name, group, head, &key, &header).await?;
        let Some(member) = group.members.get_mut(head) else { return Ok(next) };
        if body.left && !waiting {
            // After their last messages, which were just read
            member.left = true;
            status(format!("{} left the group", member.name));
        }
        if body.over && !waiting {
            // Only once their old record is read to its end, or what is
            // missing there has had time to turn up
            let since = *member.over_since.get_or_insert_with(now_ms);
            if let Some(to) = private.to.filter(|_| whole || now_ms() > since + OVER_LIMIT_MS) {
                next.extend(self.go_to(name, group, head, &to).await?);
            }
        }
        Ok(next)
    }

    /// Fetch and show what a member wrote since. Returns whether their record
    /// is read to its end, and whether something in it waits for its keys.
    async fn read_messages(
        &mut self,
        name: &str,
        group: &mut Group,
        head: &str,
        key: &RecordKey,
        header: &PeerHeader,
    ) -> AnyResult<(bool, bool)> {
        let ring = ring_slots(group.slots);
        let (tag, who, mut seen) = {
            let member = &group.members[head];
            (member.tag(), member.name.clone(), member.seen.clone())
        };
        let (mut closed, mut waiting) = (0, false);
        // Only what the member still keeps is fetched; the rest is counted as
        // lost below, without going through the numbers one by one
        for batch in header.wanted(&seen, ring).chunks(FETCH_BATCH) {
            let fetched = self.fetch(key, RING_BASE, ring, header, batch).await?;
            for (&seq, value) in batch.iter().zip(fetched) {
                let Some(value) = value else { continue };
                let sealed: AnyResult<GroupMessage> = serde_json::from_slice(value.data())
                    .map_err(Into::into)
                    .and_then(|m: GroupMessage| match m.gk == GROUP_KIND {
                        true => Ok(m),
                        false => Err("not sealed with the keys of its writer".into()),
                    });
                match sealed.as_ref().map(|m| group.keys.standing(&tag, m.e)) {
                    Ok(Standing::Ahead) => {
                        // Its keys are on their way: read when they are here
                        waiting = true;
                        continue;
                    }
                    Ok(Standing::Missed) => {
                        closed += 1;
                        seen.insert(seq);
                        continue;
                    }
                    _ => {}
                }
                let vld0 = Vld0(&self.api);
                let opened = sealed.and_then(|m| {
                    let plain = group.keys.open_message(&vld0, &group.gid, &tag, seq, &m)?;
                    Ok(serde_json::from_slice::<Message>(&plain)?)
                });
                // An unreadable one counts as received, as in a conversation:
                // said once, and it does not hold back what follows
                seen.insert(seq);
                match opened {
                    Ok(msg) if msg.seq == seq => {
                        let lag = now_ms().saturating_sub(msg.ts);
                        if !silent(&msg, &who) {
                            let text = shown(self, &msg, None);
                            say(format!(
                                "< {who}: {text}    [#{seq} via dht, {lag} ms after sending]"
                            ));
                        }
                    }
                    Ok(_) => status(format!("message #{seq} from {who} has another's number")),
                    Err(e) => status(format!("unreadable message #{seq} from {who}: {e}")),
                }
            }
        }
        let lost = header.settle(&mut seen, ring);
        if lost > 0 {
            status(format!("{lost} older messages from {who} are no longer available"));
        }
        if closed > 0 {
            status(format!(
                "{closed} messages from {who} were written with keys you were not given"
            ));
        }
        let whole = header.wanted(&seen, ring).is_empty();
        group.keys.tidy(&tag, seen.floor);
        if let Some(member) = group.members.get_mut(head) {
            member.seen = seen;
        }
        self.keep_group(name, group)?;
        Ok((whole, waiting))
    }

    /// Read a member's further messages in the record `to`
    async fn go_to(
        &mut self,
        name: &str,
        group: &mut Group,
        head: &str,
        to: &str,
    ) -> AnyResult<Option<String>> {
        let key = record_key(to)?;
        if self.is_ours(&key) || group.reads(to) {
            return Ok(None);
        }
        let Some(mut member) = group.members.remove(head) else { return Ok(None) };
        (member.over_since, member.elsewhere) = (None, None);
        member.tried.clear();
        let tag = member.tag();
        status(format!("{} goes on in a new record", member.name));
        group.members.insert(to.to_owned(), member);
        group.stale = true;
        self.keep_group(name, group)?;
        self.close_theirs(&record_key(head)?).await;
        Ok(Some(tag))
    }

    /// Open the boxes a member has for us, if they have newer keys than we
    async fn take_boxes(
        &mut self,
        name: &str,
        group: &mut Group,
        head: &str,
        key: &RecordKey,
        body: &Body,
    ) -> AnyResult<()> {
        let (me, gid) = (group.me(), group.gid.clone());
        let Some(member) = group.members.get_mut(head) else { return Ok(()) };
        let Some(at) = &body.k else { return Ok(()) };
        let tag = member.tag();
        let had = group.keys.got().get(&tag).copied().unwrap_or(0);
        if had >= body.e || member.tried == at.1 {
            return Ok(());
        }
        let Some(data) = self.read_parts(key, BOX_SLOT, at).await? else { return Ok(()) };
        let parcels = boxes_for(&me, &data)?;
        match group.keys.open(&Vld0(&self.api), &gid, &me, &tag, &parcels)? {
            None => member.tried = at.1.clone(),
            Some(start) => {
                // From before we were given keys
                member.seen.raise(start.saturating_sub(1));
                status(format!("new keys from {}", member.name));
                group.stale = true;
                self.keep_group(name, group)?;
            }
        }
        Ok(())
    }

    /// Take in the list of members as one of them has it. Returns the tags of
    /// those who are new.
    async fn take_list(
        &mut self,
        name: &str,
        group: &mut Group,
        head: &str,
        key: &RecordKey,
        epoch: u64,
        private: &Private,
    ) -> AnyResult<Vec<String>> {
        let Some(at) = &private.l else { return Ok(Vec::new()) };
        at.check(LIST_SLOTS)?;
        let (tag, listed) = match group.members.get(head) {
            Some(member) => (member.tag(), member.listed.clone()),
            None => return Ok(Vec::new()),
        };
        if private.d == listed || private.d == group.roster.digest(&group.heads(&group.head)) {
            return Ok(Vec::new());
        }
        let Some(data) = self.read_parts(key, LIST_SLOT, at).await? else {
            return Ok(Vec::new());
        };
        let head_key = group.keys.head_key_of(&tag, epoch).ok_or("its keys are not here")?;
        let ad = group.sealed_for_members("list", &tag, epoch);
        let (nonce, sealed) = data.split_at_checked(24).ok_or("its list is not one")?;
        let plain = Vld0(&self.api).open(&head_key, nonce, sealed, ad.as_bytes())?;
        let list: MemberList = serde_json::from_slice(&plain)?;
        let given = list.say.into_iter().filter_map(|s| serde_json::from_value(s).ok()).collect();
        let api = &self.api;
        let verify = |public: &str, text: &str, s: &str| signed_by(api, public, text, s);
        let gid = group.gid.clone();
        group.stale |= group.roster.merge(given, verify, &gid);
        if let Some(member) = group.members.get_mut(head) {
            member.listed = private.d.clone();
        }
        self.follow_list(name, group, &list.at).await
    }

    /// Make the members the ones the statements lead to. `heads` says where
    /// they write, as another member has it. Returns the tags of those who
    /// are new.
    async fn follow_list(
        &mut self,
        name: &str,
        group: &mut Group,
        heads: &BTreeMap<String, String>,
    ) -> AnyResult<Vec<String>> {
        let me = group.me();
        if group.roster.is_gone(&me) {
            group.closed = true;
            return Ok(Vec::new());
        }
        let listed = group.roster.members();
        for (head, tag) in
            group.members.iter().map(|(h, m)| (h.clone(), m.tag())).collect::<Vec<_>>()
        {
            if listed.contains_key(&tag) {
                if let Some(to) = heads.get(&tag).filter(|to| **to != head) {
                    group.members.get_mut(&head).expect("just listed").elsewhere = Some(to.clone());
                }
            } else if group.roster.is_gone(&tag) {
                // Whoever invited us is not on any list before we have theirs,
                // and stays until they are removed
                if let Some(member) = group.members.remove(&head) {
                    status(format!("{} was removed from the group", member.name));
                }
                group.keys.forget(&tag);
                self.close_theirs(&record_key(&head)?).await;
            }
        }
        let mut news = Vec::new();
        for (tag, who) in listed {
            if tag == me || group.with_tag(&tag).is_some() || group.members.len() >= MAX_MEMBERS {
                continue;
            }
            let head = heads.get(&tag).unwrap_or(&who.head).clone();
            let usable = is_public_key(&who.public)
                && record_key(&head).is_ok_and(|key| !self.is_ours(&key))
                && !group.reads(&head);
            if !usable {
                continue;
            }
            let name = group.label(&who.name);
            status(format!("{name} is in the group"));
            let member = Member { name, public: who.public, ..Default::default() };
            group.members.insert(head, member);
            news.push(tag);
        }
        self.keep_group(name, group)?;
        Ok(news)
    }

    /// See to our own side of a group: our keys, who has them, and whether we
    /// have to go on in a new record because somebody is gone. Publish what
    /// changed.
    async fn tend_group(&mut self, name: &str, group: &mut Group) -> AnyResult<()> {
        let (me, gid, now) = (group.me(), group.gid.clone(), now_ms());
        let listed = group.roster.members();
        let readers: BTreeMap<String, ReaderState> = group
            .members
            .values()
            .filter(|m| !m.left && listed.contains_key(&m.tag()))
            .map(|m| (m.tag(), ReaderState { offer: m.offer.clone(), got: m.got }))
            .collect();
        let old = now.saturating_sub(EPOCH_AGE_MS);
        let mut changed = {
            let vld0 = Vld0(&self.api);
            let keys = &mut group.keys;
            let mut changed = keys.renew_offer(&vld0, now, now.saturating_sub(OFFER_AGE_MS))?;
            // Until whoever invited us has let us in, there is nobody to
            // write to
            if listed.contains_key(&me) {
                let left: Vec<String> =
                    keys.readers().filter(|t| !readers.contains_key(*t)).cloned().collect();
                if !keys.can_write() || keys.worn(old) || !left.is_empty() {
                    let mut random = [0u8; 64];
                    getrandom::getrandom(&mut random).map_err(|e| e.to_string())?;
                    keys.begin(&random, now, group.next_seq);
                    changed = true;
                }
                group.gone.extend(left);
                changed |= keys.share(&vld0, &gid, &me, &readers)?;
            }
            changed
        };
        changed |= group.stale;
        self.keep_group(name, group)?;
        if !group.gone.is_empty() {
            self.move_on(name, group).await?;
        } else if changed || group.acks() != group.acks_sent {
            self.write_group(group, None).await?;
        }
        self.keep_group(name, group)
    }

    /// Go on in a new record, which those who are gone never learn. The old
    /// one says where, sealed with keys they were not given. Nobody else has
    /// to be there for it: each of the others does the same.
    async fn move_on(&mut self, name: &str, group: &mut Group) -> AnyResult<()> {
        if group.next.is_none() {
            group.next = Some(self.new_head(group.slots).await?);
            self.keep_group(name, group)?;
        }
        let (head, owner) = group.next.clone().expect("made above");
        self.write_group(group, Some(&head)).await?;
        (group.head, group.head_owner) = (head, owner);
        group.next = None;
        group.gone.clear();
        group.first = group.next_seq;
        group.spill = Spill::default();
        group.wrote = Wrote::default();
        group.stale = true;
        if group.is_admin() {
            // Whoever was invited and has not answered was told of the old one
            group.tell = group.invited.keys().cloned().collect();
        }
        self.keep_group(name, group)?;
        self.write_group(group, None).await?;
        status(format!("went on in a new record of group {name}, with new keys"));
        Ok(())
    }

    /// Make a group with nobody else in it yet.
    async fn create_group(&mut self, name: &str, own_name: &str) -> AnyResult<()> {
        self.check_new_name(name)?;
        let (head, head_owner) = self.new_head(GROUP_SLOTS).await?;
        let random = Crypto::generate_keypair(CRYPTO_KIND_VLD0)?;
        let pair = Crypto::generate_keypair(CRYPTO_KIND_VLD0)?;
        let public = pair.key().to_string();
        let mut group = Group {
            gid: data_encoding::BASE64URL_NOPAD.encode(&random.key().value()[..12]),
            title: name.to_owned(),
            head: head.clone(),
            head_owner,
            slots: GROUP_SLOTS,
            next_seq: 1,
            first: 1,
            kind: GROUP_KIND,
            pair: pair.to_string(),
            roster: Roster::new(&public),
            ..Default::default()
        };
        let said = Statement {
            t: "add".into(),
            i: public,
            h: head,
            n: short_name(own_name),
            ..Default::default()
        };
        declare(&self.api, &mut group, said)?;
        self.tend_group(name, &mut group).await
    }

    /// Note whom to invite to a group: see `tell_invited`.
    fn invite_to_group(&mut self, name: &str, contacts: &[String]) -> AnyResult<()> {
        let mut group = self.group(name)?;
        if !group.is_admin() {
            return Err("only the group's creator and its admins can invite people".into());
        }
        for contact in contacts {
            let found = self.profile.contacts.get(contact);
            let id = found.ok_or_else(|| format!("no contact named {contact}"))?.id.clone();
            if group.members.values().any(|m| m.via.as_ref() == Some(&id)) {
                return Err(format!("{contact} is in {name} already").into());
            }
            group.invited.insert(id.clone(), contact.clone());
            group.tell.insert(id);
        }
        if group.members.len() + group.invited.len() >= MAX_PEOPLE {
            return Err(format!("a group holds {MAX_PEOPLE} people at most").into());
        }
        self.keep_group(name, &group)
    }

    async fn remove_from_group(&mut self, name: &str, who: &str) -> AnyResult<()> {
        self.sync_group(name).await?;
        let mut group = self.group(name)?;
        if !group.is_admin() {
            return Err("only the group's creator and its admins can remove members".into());
        }
        let Ok(head) = group.called(who) else {
            // Invited, and not here yet
            let id = group.invited.iter().find(|(_, n)| *n == who).map(|(id, _)| id.clone());
            let id = id.ok_or_else(|| format!("{who} is not in {name}"))?;
            group.invited.remove(&id);
            group.tell.remove(&id);
            return self.keep_group(name, &group);
        };
        let member = &group.members[&head];
        let (tag, public) = (member.tag(), member.public.clone());
        if group.roster.is_admin(&tag) {
            if group.roster.creator_tag() != group.me() {
                return Err("only the group's creator can remove an admin".into());
            }
            set_admin(&self.api, &mut group, &public, false)?;
        }
        let said = Statement { t: "remove".into(), m: tag.clone(), ..Default::default() };
        declare(&self.api, &mut group, said)?;
        group.members.remove(&head);
        group.keys.forget(&tag);
        self.keep_group(name, &group)?;
        self.close_theirs(&record_key(&head)?).await;
        self.tend_group(name, &mut group).await
    }

    async fn group_admin(&mut self, name: &str, who: &str, admin: bool) -> AnyResult<()> {
        self.sync_group(name).await?;
        let mut group = self.group(name)?;
        if group.roster.creator_tag() != group.me() {
            return Err("only the group's creator says who is an admin".into());
        }
        let member = &group.members[&group.called(who)?];
        if group.roster.is_admin(&member.tag()) == admin {
            return Ok(());
        }
        let public = member.public.clone();
        set_admin(&self.api, &mut group, &public, admin)?;
        self.keep_group(name, &group)?;
        self.tend_group(name, &mut group).await
    }

    /// For a profile that was put back from an older copy: go on from the
    /// number our messages had reached, with new keys. The others give us
    /// theirs again when they see that we lack them.
    async fn renew_group(&mut self, name: &str) -> AnyResult<()> {
        let mut group = self.group(name)?;
        let key = RecordKey::from_str(&group.head)?;
        self.open_ours(&group.head, KeyPair::from_str(&group.head_owner)?).await?;
        let read =
            retry("read header", || async { self.rc.get_dht_value(key.clone(), 0, true).await });
        if let Some(stored) = read.await? {
            let signed: Signed = serde_json::from_slice(stored.data())?;
            // Only what we signed: a relay can write the record as well
            let text = head_text(&group.gid, &group.head, &signed.b);
            let signature = data_encoding::BASE64.encode(&signed.s);
            if !signed_by(&self.api, &group.public(), &text, &signature) {
                return Err("our record on the network is not as we wrote it".into());
            }
            let body: Body = serde_json::from_str(&signed.b)?;
            if body.over {
                // Our keypair for that record is not in this copy
                group.closed = true;
                self.keep_group(name, &group)?;
                return Err("you went on in another record since this copy was made: \
                            ask to be removed and invited again"
                    .into());
            }
            group.count = group.count.max(body.c);
            let header = Header {
                next: body.next,
                main: body.main,
                pages: body.pages,
                ..Default::default()
            };
            let ring = ring_slots(group.slots);
            let Group { next_seq, spill, .. } = &mut group;
            if carry_on_outbox(next_seq, spill, ring, &header) {
                status(format!("carrying on from message #{next_seq}"));
            }
        }
        group.keys = GroupKeys::default();
        group.wrote = Wrote::default();
        for member in group.members.values_mut() {
            member.got = 0;
        }
        self.keep_group(name, &group)?;
        // Our new offer first, and what the others have for it, if they are
        // there to see it
        self.sync_group(name).await
    }

    /// The contacts whose conversation a group of ours is waiting for: to
    /// send an invitation, or, with `answers`, for the reply to one.
    fn to_visit(&self, only: Option<&str>, answers: bool) -> Vec<String> {
        let groups = self.profile.groups.iter();
        let ids: BTreeSet<&String> = groups
            .filter(|(name, g)| only.is_none_or(|n| n == *name) && g.is_admin())
            .flat_map(|(_, g)| g.tell.iter().chain(g.invited.keys().filter(|_| answers)))
            .collect();
        let contacts = self.profile.contacts.iter();
        contacts
            .filter(|(_, c)| ids.contains(&c.id) && c.peer_identity.is_some())
            .map(|(name, _)| name.clone())
            .collect()
    }
}

/// Whether these are one-time keys that something can be sealed to
fn is_offer(offer: &KeyOffer) -> bool {
    is_public_key(&offer.k)
        && data_encoding::BASE64.decode(offer.m.as_bytes()).is_ok_and(|raw| raw.len() == 1184)
}

/// Read a conversation and send what is due there, on behalf of a group.
async fn visit(node: Node, contact: &str) -> Node {
    let mut chat = match Chat::records(&node, contact).await {
        Ok(records) => Chat::with(node, contact, records),
        Err(e) => {
            status(format!("{contact} is not reached: {e}"));
            return node;
        }
    };
    let read = match chat.sync().await {
        Ok(()) => chat.process_ctl().await,
        Err(e) => Err(e),
    };
    if let Err(e) = read {
        status(format!("the conversation with {contact} could not be brought up to date: {e}"));
    }
    chat.close().await
}

/// Send the invitations that are still to be sent. What cannot be sent now
/// stays noted.
pub(crate) async fn tell_invited(mut node: Node) -> Node {
    let names = node.to_visit(None, false);
    if !names.is_empty() {
        node.close_opened().await;
    }
    for name in names {
        node = visit(node, &name).await;
    }
    node
}

impl Chat {
    /// Send this contact the invitations they have still to get.
    pub(crate) async fn send_invites(&mut self) -> AnyResult<()> {
        if self.contact.keys.sessions.is_empty() {
            return Ok(());
        }
        let id = self.contact.id.clone();
        let groups = self.node.profile.groups.iter();
        let due: Vec<(String, GroupCtl)> = groups
            .filter(|(_, g)| g.is_admin() && g.tell.contains(&id))
            .map(|(name, g)| {
                let ctl = GroupCtl {
                    t: "invite".into(),
                    gid: g.gid.clone(),
                    name: g.title.clone(),
                    creator: g.roster.creator.clone(),
                    by: g.public(),
                    head: g.head.clone(),
                    slots: g.slots,
                    ..Default::default()
                };
                (name.clone(), ctl)
            })
            .collect();
        for (name, ctl) in due {
            self.send_msg("", Some(ctl), None).await?;
            if let Some(group) = self.node.profile.groups.get_mut(&name) {
                group.tell.remove(&id);
            }
            self.node.save()?;
            status(format!("invited {} to {name}", self.name));
        }
        Ok(())
    }

    /// The contact invites us to a group: kept for the user to answer, and
    /// nothing is made or sent for it until they do.
    pub(crate) fn take_invite(&mut self, ctl: &GroupCtl) {
        let from = self.name.clone();
        let invite = match check_invite(&self.node.profile, ctl) {
            Ok(invite) => invite,
            Err(e) => {
                status(format!("ignored an invitation to a group from {from}: {e}"));
                return;
            }
        };
        let mut groups = self.node.profile.groups.values_mut();
        if let Some(group) = groups.find(|g| g.gid == invite.gid && !g.closed) {
            // Said again while we joined: they write elsewhere by now
            let via = Some(&self.contact.id);
            let mut members = group.members.iter_mut();
            if let Some((_, m)) = members
                .find(|(h, m)| m.via.as_ref() == via && m.public == invite.by && **h != invite.head)
            {
                m.elsewhere = Some(invite.head);
            }
            return;
        }
        let title = invite.title.clone();
        match keep_invite(&mut self.contact.invites, invite) {
            Ok(Some(name)) => {
                let kept = self.contact.invites.iter().find(|i| i.name == name);
                let how = kept.map(|i| how_to_answer(&from, i)).unwrap_or_default();
                status(format!("{from} invites you to the group \"{title}\"; {how}"));
            }
            Ok(None) => {}
            Err(e) => self.node.once(format!(
                "ignored an invitation to a group from {from}: {e} (kast invitations)"
            )),
        }
    }

    /// Join the group `wanted` that this contact invited us to, and tell them
    /// our record and our key there.
    pub(crate) async fn join_group(&mut self, wanted: &str) -> AnyResult<()> {
        let Some(at) = self.contact.invites.iter().position(|i| i.name == wanted) else {
            return Err(format!(
                "{} has not invited you to a group named {wanted}; see: kast invitations",
                self.name
            )
            .into());
        };
        let invite = self.contact.invites[at].clone();
        let id = self.contact.id.clone();
        let mut groups = self.node.profile.groups.iter();
        let had = groups.find(|(_, g)| g.gid == invite.gid).map(|(n, g)| (n.clone(), g.clone()));
        let name = match had {
            // Joined before, and the answer may not have gone out: said again
            Some((name, g))
                if !g.closed && g.members.values().any(|m| m.via.as_ref() == Some(&id)) =>
            {
                name
            }
            Some((_, g)) if !g.closed => {
                self.contact.invites.remove(at);
                self.save()?;
                return Err("you are in this group already".into());
            }
            had => {
                // One we were removed from makes room
                if let Some((name, _)) = had {
                    self.node.profile.groups.remove(&name);
                }
                self.make_group(&invite).await?
            }
        };
        let group = &self.node.profile.groups[&name];
        let reply = GroupCtl {
            t: "join".into(),
            gid: invite.gid,
            head: group.head.clone(),
            i: group.public(),
            ..Default::default()
        };
        self.send_msg("", Some(reply), None).await?;
        // Kept until our answer is out, so that it can be given again
        self.contact.invites.retain(|i| i.name != wanted);
        self.save()?;
        status(format!(
            "joined the group \"{}\", invited by {}, who has to be online once to let you in; it is here as: kast chat {name}",
            invite.title, self.name
        ));
        Ok(())
    }

    /// Make our part of a group we were invited to: our record, with keys
    /// that whoever invited us can seal theirs to.
    async fn make_group(&mut self, invite: &GroupInvite) -> AnyResult<String> {
        // Checked when it arrived; what is ours may have changed since
        if !GROUP_SIZES.contains(&invite.slots)
            || !is_public_key(&invite.creator)
            || !is_public_key(&invite.by)
            || self.node.profile.is_ours(&record_key(&invite.head)?)
        {
            return Err("the invitation cannot be used: ask for a new one".into());
        }
        let (head, head_owner) = self.node.new_head(invite.slots).await?;
        let inviter = Member {
            name: self.name.clone(),
            public: invite.by.clone(),
            via: Some(self.contact.id.clone()),
            ..Default::default()
        };
        let mut group = Group {
            gid: invite.gid.clone(),
            title: invite.title.clone(),
            head,
            head_owner,
            slots: invite.slots,
            next_seq: 1,
            first: 1,
            kind: GROUP_KIND,
            pair: Crypto::generate_keypair(CRYPTO_KIND_VLD0)?.to_string(),
            roster: Roster::new(&invite.creator),
            members: [(invite.head.clone(), inviter)].into(),
            ..Default::default()
        };
        let name = self.node.free_name(&invite.name);
        self.node.tend_group(&name, &mut group).await?;
        Ok(name)
    }

    /// Admins: let the contact, who accepted our invitation, into the group.
    pub(crate) async fn admit(&mut self, ctl: GroupCtl) -> AnyResult<()> {
        let id = self.contact.id.clone();
        let mut groups = self.node.profile.groups.iter();
        let Some((name, group)) = groups.find(|(_, g)| g.gid == ctl.gid && g.is_admin()) else {
            return Ok(());
        };
        if !group.invited.contains_key(&id) {
            status("ignored a group reply from a contact who was not invited");
            return Ok(());
        }
        let (name, mut group) = (name.clone(), group.clone());
        if let Err(e) = check_joining(&self.node.profile, &group, &ctl) {
            // They stay invited: a reply that can be used may still come
            status(format!("ignored {}'s reply about group {name}: {e}", self.name));
            return Ok(());
        }
        group.invited.remove(&id);
        group.tell.remove(&id);
        let label = group.label(&self.name);
        let said = Statement {
            t: "add".into(),
            i: ctl.i.clone(),
            h: ctl.head.clone(),
            n: short_name(&self.name),
            ..Default::default()
        };
        declare(&self.node.api, &mut group, said)?;
        let member = Member { name: label, public: ctl.i, via: Some(id), ..Default::default() };
        group.members.insert(ctl.head, member);
        self.node.keep_group(&name, &group)?;
        status(format!("{} joined group {name}", self.name));
        self.node.sync_group(&name).await
    }
}

/// An open group.
pub(crate) struct GroupChat {
    node: Node,
    name: String,
    /// When we last looked for answers to invitations, and how often in a row
    mail: Option<Instant>,
    looked: u32,
}

impl GroupChat {
    pub(crate) async fn open(node: Node, name: &str) -> AnyResult<Self> {
        node.group(name)?;
        Ok(Self { node, name: name.to_owned(), mail: None, looked: 0 })
    }

    pub(crate) fn node(&self) -> &Node {
        &self.node
    }

    pub(crate) async fn sync(&mut self) -> AnyResult<()> {
        self.node.sync_group(&self.name).await
    }

    fn over(&self) -> bool {
        self.node.group(&self.name).is_err()
    }

    pub(crate) async fn send_msg(&mut self, text: &str, m: Option<Media>) -> AnyResult<()> {
        let mut group = self.node.group(&self.name)?;
        if !group.keys.can_write() {
            return Err("you are not let in yet: whoever invited you has to be online once".into());
        }
        let (seq, slots) = (group.next_seq, group.slots);
        let msg = Message {
            seq,
            ts: now_ms(),
            text: text.to_owned(),
            g: None,
            m,
            x: None,
            d: None,
            p: None,
            r: None,
            re: None,
            rx: None,
        };
        let (gid, me) = (group.gid.clone(), group.me());
        let plain = serde_json::to_vec(&msg)?;
        // The group here is a copy: a message that is not sent uses up no key
        let sealed = group.keys.seal(&Vld0(&self.node.api), &gid, &me, seq, &plain)?;
        let bytes = serde_json::to_vec(&sealed)?;
        if bytes.len() > max_value_single(slots) {
            return Err("message too long for a group".into());
        }
        // With nobody else in the group yet, nothing needs keeping
        let readers = group.members.values().filter(|m| !m.left);
        let acked = readers.map(|m| m.acked).min().unwrap_or(u64::MAX);
        let ring = ring_slots(slots);
        self.node.open_ours(&group.head, KeyPair::from_str(&group.head_owner)?).await?;
        let extra = self.node.place(&mut group.spill, seq, ring, acked).await?;
        group.next_seq = seq + 1;
        group.stale = true;
        self.node.keep_group(&self.name, &group)?;
        let started = Instant::now();
        let (key, subkey) = match extra {
            Some(page) => (page, page_slot(seq, ring)),
            None => (RecordKey::from_str(&group.head)?, RING_BASE + page_slot(seq, ring)),
        };
        self.node.put("store message", &key, subkey, &bytes).await?;
        if !same_record(&key.to_string(), &group.head) {
            self.node.flush(&key, "message").await;
        }
        self.node.write_group(&mut group, None).await?;
        self.node.keep_group(&self.name, &group)?;
        status(format!("#{seq} stored in DHT in {} ms", started.elapsed().as_millis()));
        Ok(())
    }

    pub(crate) async fn run(mut self) -> AnyResult<Self> {
        self.sync().await?;
        let others = self.node.profile.groups[&self.name].listing();
        status(format!("group {} with: {}", self.name, others.join(", ")));
        status("ready; type a message and press enter (ctrl-c to quit)");
        let mut lines = tokio::io::BufReader::new(tokio::io::stdin()).lines();
        let mut stdin_open = true;
        let mut poll = tokio::time::interval(POLL_INTERVAL);
        poll.tick().await;
        let ctrl_c = tokio::signal::ctrl_c();
        tokio::pin!(ctrl_c);
        while !self.over() {
            tokio::select! {
                line = lines.next_line(), if stdin_open => match line? {
                    Some(text) if !text.trim().is_empty() => {
                        if let Err(e) = self.send_msg(text.trim(), None).await {
                            status(format!("send failed: {e}"));
                        }
                    }
                    Some(_) => {}
                    None => stdin_open = false,
                },
                update = self.node.updates.recv() => match update {
                    Some(VeilidUpdate::AppCall(call)) => {
                        let _ = self.node.api.app_call_reply(call.id(), b"ok".to_vec()).await;
                    }
                    Some(VeilidUpdate::ValueChange(change))
                        if self.node.profile.groups[&self.name].reads(&change.key.to_string()) =>
                    {
                        status("a member's record changed");
                        if let Err(e) = self.sync().await {
                            status(format!("sync failed: {e}"));
                        }
                    }
                    Some(_) => {}
                    None => break,
                },
                _ = poll.tick() => {
                    if let Err(e) = self.sync().await {
                        status(format!("sync failed: {e}"));
                    }
                }
                _ = &mut ctrl_c => {
                    status("shutting down");
                    break;
                }
            }
            self = self.fetch_mail().await;
        }
        Ok(self)
    }

    /// Admins: whoever accepted an invitation says so in the conversation
    /// with them. Put the group aside and look there, now and then.
    async fn fetch_mail(mut self) -> Self {
        let pause = MAIL_INTERVAL * (1 << self.looked.min(4));
        if self.mail.is_some_and(|last| last.elapsed() < pause) {
            return self;
        }
        let names = self.node.to_visit(Some(&self.name), true);
        if names.is_empty() {
            return self;
        }
        self.node.close_opened().await;
        for name in names {
            self.node = visit(self.node, &name).await;
        }
        self.mail = Some(Instant::now());
        self.looked += 1;
        // The members' records are opened and watched again
        if let Err(e) = self.sync().await {
            status(format!("sync failed: {e}"));
        }
        self
    }

    pub(crate) async fn close(self) -> Node {
        self.node.close_opened().await;
        self.node
    }
}

/// The commands that change a group: each ends with the invitations that are
/// still to be sent.
pub(crate) async fn group_command(mut node: Node, command: &Command) -> AnyResult<()> {
    let done = match command {
        Command::GroupCreate { name, contacts, r#as } => {
            match contacts.iter().find(|c| !node.profile.contacts.contains_key(*c)) {
                Some(c) => Err(format!("no contact named {c}").into()),
                None => match node.create_group(name, r#as).await {
                    Ok(()) => node.invite_to_group(name, contacts),
                    Err(e) => Err(e),
                },
            }
        }
        // Whether we are an admin may be news
        Command::GroupInvite { name, contacts } => match node.sync_group(name).await {
            Ok(()) => node.invite_to_group(name, contacts),
            Err(e) => Err(e),
        },
        Command::GroupRemove { name, member } => {
            let done = node.remove_from_group(name, member).await;
            done.map(|()| status(format!("removed {member} from {name}")))
        }
        Command::GroupAdmin { name, member, off } => {
            let done = node.group_admin(name, member, !off).await;
            let word = if *off { "no longer" } else { "now" };
            done.map(|()| status(format!("{member} is {word} an admin of {name}")))
        }
        Command::Renew { name } => node.renew_group(name).await,
        _ => unreachable!(),
    };
    tell_invited(node).await.shutdown().await;
    done
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const ME: &str = "0123456789abcdef";

    fn record(n: u8) -> String {
        let (key, secret) = (BareOpaqueRecordKey::new(&[n; 32]), BareSharedSecret::new(&[n; 32]));
        RecordKey::new(CRYPTO_KIND_VLD0, BareRecordKey::new(key, Some(secret))).to_string()
    }

    fn public(n: u8) -> String {
        PublicKey::new(CRYPTO_KIND_VLD0, BarePublicKey::new(&[n; 32])).to_string()
    }

    #[test]
    fn the_signed_text_is_the_same_as_the_apps() {
        // The same case as app/test/wire_test.dart
        assert_eq!(
            head_text("gid", "VLD0:HHHH:EEEE", "{\"v\":4}"),
            "kast-g3|head|gid|VLD0:HHHH|{\"v\":4}"
        );
    }

    #[test]
    fn a_header_is_checked() {
        let hash = "ab".repeat(32);
        let read = |field: &str, value: serde_json::Value| {
            let mut body = json!({
                "v": 4, "c": 5, "next": 5, "first": 3, "main": 0, "acks": {ME: 7, "other": 99},
                "got": {ME: 1000}, "e": 2000, "o": ME, "k": [2, hash],
                "x": {"n": "AAAA", "c": "AQID"},
            });
            body[field] = value;
            check_body(&body.to_string(), ME, 128, 10)
        };
        let (outbox, body) = read("later", json!("unknown")).unwrap();
        assert_eq!((outbox.next, outbox.first, outbox.ack), (5, 3, 7));
        assert_eq!((body.e, body.got[ME], body.k), (2000, 1000, Some(PartsRef(2, hash.clone()))));
        for (field, value) in [
            ("v", json!(3)),
            ("c", json!(0)),
            ("c", json!(u64::MAX)),
            ("next", json!(0)),
            ("next", json!(u64::MAX)),
            ("first", json!(6)),
            ("first", json!(0)),
            ("acks", json!({ME: 11})),
            ("acks", json!({ME: -1})),
            ("got", json!({ME: u64::MAX})),
            ("e", json!(-1)),
            ("e", json!(u64::MAX)),
            ("o", json!("x")),
            ("k", json!([0, hash])),
            ("k", json!([BOX_SLOTS + 1, hash])),
            ("k", json!([1, "short"])),
            ("gone", json!(["x"])),
            ("gone", json!(vec![ME; 4 * MAX_MEMBERS + 1])),
            ("x", json!("sealed")),
            ("main", json!(u64::MAX)),
            ("pages", json!({"3": "x"})),
        ] {
            assert!(read(field, value.clone()).is_err(), "{field}: {value}");
        }
    }

    #[test]
    fn the_ring_is_where_the_app_has_it() {
        // 128 subkeys: messages in 14 to 127
        let ring = ring_slots(128);
        assert_eq!(per_page(ring), 114);
        assert_eq!(RING_BASE + page_slot(1, ring), 14);
        assert_eq!(RING_BASE + page_slot(114, ring), 127);
        assert_eq!(RING_BASE + page_slot(115, ring), 14);
    }

    #[test]
    fn boxes_are_read_one_reader_at_a_time() {
        let data = json!({ME: [{"o": ME, "l": ME, "b": []}], "other": "x"}).to_string();
        assert_eq!(boxes_for(ME, data.as_bytes()).unwrap().len(), 1);
        assert!(boxes_for("nobody", data.as_bytes()).unwrap().is_empty());
        assert!(boxes_for("other", data.as_bytes()).is_err());
        assert!(boxes_for(ME, b"[]").is_err());
    }

    fn group() -> Group {
        let pair = Crypto::generate_keypair(CRYPTO_KIND_VLD0).unwrap();
        let mut roster = Roster::new(&pair.key().to_string());
        roster.say(Statement {
            a: member_tag(&pair.key().to_string()),
            t: "remove".into(),
            c: 1,
            m: member_tag(&public(4)),
            ..Default::default()
        });
        let ann = Member { name: "ann".into(), public: public(2), ..Default::default() };
        Group {
            head: record(1),
            slots: 128,
            next_seq: 1,
            kind: GROUP_KIND,
            pair: pair.to_string(),
            roster,
            members: [(record(2), ann)].into(),
            ..Default::default()
        }
    }

    #[test]
    fn whoever_joins_takes_nobodys_place() {
        let group = group();
        let mut profile: Profile = serde_json::from_value(json!({"contacts": {"ann": {
            "id": "c", "record": record(10), "writer": "", "side": 0, "identity": "",
            "next_seq": 1, "spill": {"main": 0, "pages": {"1": {"key": record(11), "owner": ""}}},
        }}}))
        .unwrap();
        profile.groups.insert("team".into(), group.clone());
        let check = |head: String, i: String| {
            check_joining(&profile, &group, &GroupCtl { head, i, ..Default::default() })
        };
        assert!(check(record(50), public(50)).is_ok());
        // No record, a record of ours, or a member's; under both spellings
        for head in ["", "x", "VLD0:AAAA"] {
            assert!(check(head.into(), public(50)).is_err(), "{head:?}");
        }
        for taken in [1, 2, 10, 11] {
            assert!(check(record(taken), public(50)).is_err(), "{taken}");
            let bare = record(taken).rsplit_once(':').unwrap().0.to_owned();
            assert!(check(bare, public(50)).is_err(), "{taken} bare");
        }
        // No key, a member's, ours, or that of someone who was removed
        for key in [String::new(), public(2), group.public(), public(4)] {
            assert!(check(record(50), key.clone()).is_err(), "{key}");
        }
    }

    #[test]
    fn names_are_told_apart() {
        let mut group = group();
        assert_eq!(group.label("bob"), "bob");
        assert_eq!(group.label("ann"), "ann (2)");
        assert!(group.called("ann").is_ok() && group.called("bob").is_err());
        assert_eq!(group.listing(), ["ann"]);
        let said = Statement { t: "admin".into(), i: public(2), c: 2, ..Default::default() };
        group.roster.say(Statement { a: group.me(), ..said });
        assert_eq!(group.listing(), ["ann (admin)"]);
    }

    #[test]
    fn a_group_of_an_earlier_version_still_loads() {
        let old = json!({
            "gid": "g", "title": "team", "head": record(1), "head_owner": "", "slots": 128,
            "next_seq": 4, "admin": record(2), "kind": 2, "key": "AAAA", "first": 1,
            "keys": {"told": 5, "epochs": []}, "members": {record(2): {"name": "ann"}},
        });
        let group: Group = serde_json::from_value(old).unwrap();
        assert!(!group.usable() && !group.is_admin());
        assert_eq!(group.listing(), ["ann"]);
        // And what was kept of this version is the same when read back
        let group = self::group();
        let back: Group = serde_json::from_value(serde_json::to_value(&group).unwrap()).unwrap();
        assert_eq!((back.me(), back.is_admin()), (group.me(), true));
    }
}
