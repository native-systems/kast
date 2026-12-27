//! kast: a private messenger with no accounts and no servers, on the Veilid network.
//!
//! Each conversation is one DHT record with two writers, created by the inviter:
//!   side 0 (inviter, the record owner)   subkeys   0..128
//!   side 1 (invitee, a schema member)    subkeys 128..256
//! A conversation made by the first versions has 32 subkeys a side, not 128:
//! the invite code says how many, and each side keeps the number.
//! Within a side, the first subkey is a header (next sequence number and the
//! writer's current private route) and the rest is a ring of recent messages.
//!
//! The invite code carries the record key, which includes the record's encryption
//! key, and the invitee's writer keypair. Only the two holders can read or write.
//!
//! Each side also has its own identity keypair, generated on its own device and
//! published in its header. Messages are signed with it and encrypted with a key
//! agreed between the two identities, so a party who only intercepted the invite
//! code cannot read them, and neither side can forge the other's messages. The
//! peer's identity is pinned the first time it is seen; comparing the safety code
//! out of band detects an attacker who used an intercepted invite first.
//!
//! When a side's ring is full and the reader has not confirmed the messages in
//! it, the writer continues in an extra record of its own instead of overwriting
//! them. Each header says which page of messages the ring holds, lists the extra
//! records, and confirms how far its writer has read the other side.
//!
//! A group has no shared record. Every member owns a head record laid out like
//! one side of a conversation, and reads the heads of the others. The creator's
//! header carries the member list. Invitations and replies travel as control
//! messages over the existing one-to-one conversations.
//!
//! Two delivery paths run side by side:
//!   route  an app_call over the peer's private route; instant, needs both online
//!   dht    the message is written to the record; the peer reads it when next online

use clap::{Parser, Subcommand};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashSet, VecDeque};
use std::path::PathBuf;
use std::str::FromStr;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::AsyncBufReadExt;
use tokio::sync::mpsc;
use veilid_core::*;

mod group_keys;
mod ratchet;
use group_keys::{GroupKeys, GroupMessage, Owed, Standing};
use ratchet::{Between, Envelope, KeyAnswer, KeyOffer, OwnOffer, Primitives, Session};

type AnyResult<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

/// Subkeys per side in new conversations: one header plus a ring of messages.
/// Veilid limits each value to 1 MiB divided by the record's subkey count, so
/// more subkeys keep more messages but make the longest possible one shorter.
/// 128 per side keeps 127 messages of up to about 2,800 bytes of text, and
/// leaves room for the header, whose route alone can exceed 1,400 bytes.
const SIDE_SUBKEYS: u16 = 128;
/// Subkeys per side in conversations created before the count was configurable.
const LEGACY_SIDE_SUBKEYS: u16 = 32;
const MAX_TEXT: usize = 4096;
/// Bytes Veilid adds to a value when it encrypts it for the record.
const VALUE_OVERHEAD: usize = 64;

fn legacy_slots() -> u16 {
    LEGACY_SIDE_SUBKEYS
}

/// Largest value Veilid accepts in a two-sided record with this many subkeys per side.
fn max_value(slots: u16) -> usize {
    (1_048_576 / (2 * slots as usize)).min(32_768) - VALUE_OVERHEAD
}
/// Largest value Veilid accepts in a single-writer record with this many subkeys.
fn max_value_single(slots: u16) -> usize {
    (1_048_576 / slots as usize).min(32_768) - VALUE_OVERHEAD
}
/// Largest header of a conversation. With a record of its own each side has
/// one subkey more than its slots at most (the announcement), and the header
/// needs the room: a route and the public keys for the next session.
fn max_header(slots: u16, own: bool) -> usize {
    if own {
        max_value_single(slots + 1)
    } else {
        max_value(slots)
    }
}
/// Groups of this version: every message has a key of its own
const GROUP_KIND: u8 = 2;
/// Start of the text of a message that announces, answers or ends a voice call.
const CALL_PREFIX: &str = "kast-call:";
/// How long a call rings before it counts as missed.
const CALL_RINGS_MS: u64 = 45_000;

/// Extra records kept per outbox before the oldest unread one is given up.
const MAX_PAGES: usize = 8;
/// Most extra records read from a peer's header: twice what this version keeps.
const MAX_PEER_PAGES: usize = 2 * MAX_PAGES;
/// The largest sequence number taken from a peer: what a JSON number holds
/// exactly in every implementation, and far enough from the end of u64 that
/// no sum or product of checked numbers overflows.
const MAX_SEQ: u64 = (1 << 53) - 1;
/// Subkeys a side of a conversation or a head record may have: at least a
/// header and one message, and few enough for two sides to fit in a record
/// with room for a message in each value.
const SLOTS: std::ops::RangeInclusive<u16> = 2..=512;
/// Most members taken from a group creator's header.
const MAX_MEMBERS: usize = 256;
/// Most characters kept of a name that a peer chose.
const MAX_NAME: usize = 64;
/// Subkeys in a group member's head record.
const GROUP_SLOTS: u16 = 128;
/// How many invitations to groups one contact can have waiting for our
/// answer; further ones are not kept.
const MAX_INVITES: usize = 8;
const POLL_INTERVAL: Duration = Duration::from_secs(20);
/// How many missed messages to fetch from the DHT at the same time.
const FETCH_BATCH: usize = 16;

#[derive(Parser)]
#[command(version, about)]
struct Cli {
    /// Profile name; each profile is a separate identity and Veilid node
    #[arg(short, long, default_value = "default")]
    profile: String,

    /// Directory holding all profiles
    #[arg(long, default_value = ".kast")]
    data_dir: PathBuf,

    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Create a conversation and print the invite code to give to the contact
    Invite {
        /// Your name for this contact
        name: String,
    },
    /// Join a conversation from an invite code
    Accept {
        /// Your name for this contact
        name: String,
        /// The invite code. What is on a command line can be read by every
        /// user of this machine while the command runs: leave the code
        /// out, or give - in its place, and it is read from standard
        /// input; or set KAST_INVITE
        #[arg(env = "KAST_INVITE", hide_env_values = true)]
        invite: Option<String>,
    },
    /// List contacts
    Contacts,
    /// Chat with a contact: lines typed on stdin are sent, incoming messages are printed
    Chat { name: String },
    /// Send one message and exit once it is stored in the DHT
    Send {
        name: String,
        /// The message; with --picture, its caption
        #[arg(default_value = "")]
        text: String,
        /// Send this picture: through the private relay shared with the
        /// contact if there is one, otherwise over Veilid, which is slower
        #[arg(long)]
        picture: Option<PathBuf>,
        /// Send this file as it is, under its own name
        #[arg(long, conflicts_with = "picture")]
        file: Option<PathBuf>,
    },
    /// Show, propose, answer or stop a private relay with a contact: a
    /// server one of you runs, which holds your encrypted pictures and files
    Relay {
        /// The contact
        name: String,
        /// The relay's address to propose it, or accept, decline or off;
        /// leave out to show
        action: Option<String>,
        /// The key the relay asks for before it opens a channel, if any.
        /// Give - to have it read from standard input, or set
        /// KAST_RELAY_SETUP_KEY, so that it is not on the command line
        #[arg(long, env = "KAST_RELAY_SETUP_KEY", hide_env_values = true)]
        setup_key: Option<String>,
    },
    /// Tell a contact the name, and optionally the picture, you go by
    Profile {
        /// The contact
        name: String,
        /// The name to show them
        #[arg(long)]
        r#as: String,
        /// A small picture of you
        #[arg(long)]
        picture: Option<PathBuf>,
    },
    /// Ask a contact's client to remove a message you sent, by its number
    Unsend {
        /// The contact
        name: String,
        /// The message's number, as shown when it was sent (#n)
        seq: u64,
    },
    /// Agree on new keys with a contact, or get new ones for a group. For a
    /// profile that was put back from an older copy, whose messages no longer
    /// open on the other side
    Renew {
        /// The contact or group
        name: String,
    },
    /// Show or set a second layer of encryption for a contact. Both sides
    /// must set the same kind.
    Extra {
        /// The contact
        name: String,
        /// psk (a shared secret), mlkem (post-quantum ML-KEM-768 keys),
        /// pgp (OpenPGP, through your gpg) or off; leave out to show
        kind: Option<String>,
        /// psk: the secret. mlkem: the contact's public key.
        /// pgp: the fingerprint of the contact's key in your gpg keyring.
        /// A secret on a command line can be read by every user of this
        /// machine while the command runs: give - in its place and it is
        /// read from standard input, or set KAST_EXTRA_VALUE
        #[arg(env = "KAST_EXTRA_VALUE", hide_env_values = true)]
        value: Option<String>,
        /// pgp: which of your keys signs, if not gpg's default
        #[arg(long)]
        signer: Option<String>,
        /// mlkem: use this 64-byte seed, base64, for your own key pair
        /// instead of making a new one. Give - to have it read from
        /// standard input (after the value, if that is read there too),
        /// or set KAST_MLKEM_SEED
        #[arg(long, env = "KAST_MLKEM_SEED", hide_env_values = true)]
        seed: Option<String>,
    },
    /// Create a group and invite contacts to it
    GroupCreate {
        /// Name of the group
        name: String,
        /// Contacts to invite; each must have accepted their invite already
        contacts: Vec<String>,
    },
    /// Creator only: take a member out of a group. The others move to new
    /// records, so the one taken out can read nothing that follows
    GroupRemove {
        /// Name of the group
        name: String,
        /// The member, by the name of your contact
        member: String,
    },
    /// List the groups contacts invited you to and you have not answered.
    /// A group is joined only when you say so
    Invitations,
    /// Join a group a contact invited you to
    GroupJoin {
        /// The contact who invited you
        contact: String,
        /// The group, as `kast invitations` names it
        group: String,
    },
    /// Decline a group a contact invited you to: the invitation is dropped
    /// and the contact is told nothing
    GroupDecline {
        /// The contact who invited you
        contact: String,
        /// The group, as `kast invitations` names it
        group: String,
    },
}

#[derive(Serialize, Deserialize, Default)]
struct Profile {
    #[serde(default)]
    contacts: BTreeMap<String, Contact>,
    #[serde(default)]
    groups: BTreeMap<String, Group>,
}

/// An extra record holding one page of an outbox.
#[derive(Serialize, Deserialize, Clone)]
struct PageRec {
    key: String,
    owner: String,
}

/// Where an outbox keeps its pages: one in the main record's ring, and the
/// ones readers have not caught up on in extra records.
#[derive(Serialize, Deserialize, Clone, Default)]
struct Spill {
    /// Page held by the ring; unset in profiles from before paging
    #[serde(default)]
    main: Option<u64>,
    #[serde(default)]
    pages: BTreeMap<u64, PageRec>,
}

#[derive(Serialize, Deserialize, Clone, Default)]
struct Member {
    name: String,
    /// What we have received from this member
    #[serde(default)]
    seen: Seen,
    /// How far this member has confirmed reading our messages
    #[serde(default)]
    acked: u64,
    /// The tag of the head record this member had before the group moved
    #[serde(default, skip_serializing_if = "Option::is_none")]
    was: Option<String>,
    /// The member's header said they left, and we said so once
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    left: bool,
    /// The count of the newest header of theirs whose open part its sealed
    /// part vouched for; 0 while they have published none such
    #[serde(default, skip_serializing_if = "no_count")]
    header_count: u64,
}

/// A short name for a head record that does not give the record away.
fn head_tag(head: &str) -> String {
    use sha2::Digest;
    data_encoding::HEXLOWER.encode(&sha2::Sha256::digest(head.as_bytes()))[..16].to_owned()
}

/// What a group's creator leaves in the old head record when the group moves:
/// proof, for those told the new record, that the move is the creator's.
fn move_proof(new_admin: &str) -> String {
    use sha2::Digest;
    data_encoding::HEXLOWER
        .encode(&sha2::Sha256::digest(format!("kast-move|{new_admin}").as_bytes()))
}

fn one() -> u64 {
    1
}

#[derive(Serialize, Deserialize, Clone)]
struct Group {
    /// Random id shared by all members
    gid: String,
    /// The group's name as its creator set it
    title: String,
    /// Our head record and its owner keypair
    head: String,
    head_owner: String,
    slots: u16,
    next_seq: u64,
    #[serde(default)]
    spill: Spill,
    /// The creator's head record; equal to `head` if we created the group
    admin: String,
    /// The other members, by head record
    #[serde(default)]
    members: BTreeMap<String, Member>,
    /// Creator only: contacts invited but not joined yet, by conversation id
    #[serde(default)]
    invited: BTreeMap<String, String>,
    /// Members as they were before the group moved to new records, who have
    /// not followed yet: still read, by their old head record
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    old: BTreeMap<String, Member>,
    /// Creator only: members told to move who have not answered, by
    /// conversation id, with the tag of their old head record
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    moving: BTreeMap<String, String>,
    /// Creator only: head records of members taken out since the last move
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    removed: Vec<String>,
    /// The first message number kept in our current head record
    #[serde(default = "one")]
    first: u64,
    /// The key that the private part of every header is sealed with, base64.
    /// It travels only inside one-to-one conversations.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    key: Option<String>,
    /// The keys before the group's last moves, newest first: members who
    /// have not followed yet still write with them
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    old_keys: Vec<String>,
    /// The keys of messages: each has one of its own
    #[serde(default)]
    keys: GroupKeys,
    /// The tag of the head record we had before the group last moved
    #[serde(default, skip_serializing_if = "Option::is_none")]
    own_was: Option<String>,
    /// GROUP_KIND, or 0 in a group of an earlier version, which is over
    #[serde(default)]
    kind: u8,
    /// The conversation, by its id, with the group's creator: the invitation
    /// came over it, and only over it is a move of the group taken. None in
    /// a group we created, or joined before this was kept.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    via: Option<String>,
}

/// The private part of a group header, sealed with the group's key.
#[derive(Serialize, Deserialize, Debug, Clone)]
struct GroupSealed {
    gk: u8,
    n: String,
    c: String,
}

/// An epoch, and the tags of the writers it was made for
#[derive(Serialize, Deserialize, Debug, Clone)]
struct EpochSaid {
    e: u64,
    w: Vec<String>,
}

/// The part of a group header that only members may read.
#[derive(Serialize, Deserialize, Debug, Clone, Default)]
struct HeaderPrivate {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    members: Vec<MemberEntry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    name: Option<String>,
    /// Sealed too, so that only a member can say who was removed or that
    /// the group moved; whoever was removed still holds this key
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    removed: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    moved: Option<String>,
    /// Creator only: the epoch of message keys now in use
    #[serde(default, skip_serializing_if = "Option::is_none")]
    ep: Option<EpochSaid>,
    /// Which writing of the header this is: a time in milliseconds that
    /// only grows. With `hd`, or not at all.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hc: Option<u64>,
    /// BLAKE3 of `group_header_text` over the header's open part, base64:
    /// what only a member can seal says what the open part has to be
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hd: Option<String>,
}

/// The text a group header's sealed part vouches for: the record it is in
/// and every field outside the sealed part that a reader acts on, in one
/// fixed order:
///
///   kast-g1|head|count|next|main|pages|acks|first|left
///
/// with `head` without its encryption key, `main` empty when there is none,
/// `pages` as `page=key` in rising order of page and `acks` as `record=n`
/// in the order of the records' texts, each joined by commas, and `left`
/// 1 or 0. The app makes the same text.
fn group_header_text(head: &str, count: u64, header: &Header) -> String {
    let head: Vec<&str> = head.split(':').take(2).collect();
    let pages: Vec<String> = header.pages.iter().map(|(p, key)| format!("{p}={key}")).collect();
    let acks: Vec<String> = header.acks.iter().map(|(r, n)| format!("{r}={n}")).collect();
    format!(
        "kast-g1|{}|{count}|{}|{}|{}|{}|{}|{}",
        head.join(":"),
        header.next,
        header.main.map(|m| m.to_string()).unwrap_or_default(),
        pages.join(","),
        acks.join(","),
        header.first.unwrap_or(1),
        u8::from(header.left),
    )
}

/// Take a member's group header as far as what its sealed part says of its
/// open part goes: an error says why it is not to be believed. `last` is
/// the count of the newest header of theirs that was vouched for, 0 if
/// none was. Returns the count to remember. A header that says nothing of
/// it is taken only from a member who never did: a client from before, or
/// a group without a key.
fn check_vouched(
    api: &VeilidAPI,
    group: &Group,
    head: &str,
    stored: &[u8],
    last: u64,
) -> AnyResult<u64> {
    let header: Header =
        serde_json::from_slice(stored).map_err(|e| format!("its header is not valid: {e}"))?;
    let private: Option<HeaderPrivate> = header
        .x
        .as_ref()
        .and_then(|x| group_open(api, group, head, x))
        .and_then(|plain| serde_json::from_slice(&plain).ok());
    let (count, digest) = match private.map(|p| (p.hc, p.hd)) {
        Some((Some(count), Some(digest))) => (count, digest),
        Some((None, None)) | None => {
            if last > 0 {
                return Err("its counts are not vouched for, and theirs have been".into());
            }
            return Ok(0);
        }
        Some(_) => return Err("a vouched header has a count and a digest, both".into()),
    };
    if count == 0 || count > MAX_HEADER_COUNT {
        return Err("its count is out of range".into());
    }
    let digest = data_encoding::BASE64
        .decode(digest.as_bytes())
        .ok()
        .filter(|d| d.len() == 32)
        .ok_or("its digest is not one")?;
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let want = cs.generate_hash(group_header_text(head, count, &header).as_bytes());
    let differs = want.value().as_ref().iter().zip(&digest).fold(0u8, |d, (a, b)| d | (a ^ b));
    if differs != 0 {
        return Err("its counts are not the ones it was sealed with".into());
    }
    if count < last {
        return Err("it is older than one already read".into());
    }
    Ok(count)
}

/// What a sealed group value is bound to: the group, the member's record it
/// is written in, and whether it is a message ("m") or a header ("h").
fn group_aad(gid: &str, head: &str, what: &str) -> Vec<u8> {
    format!("kast-group|{what}|{gid}|{}", head_tag(head)).into_bytes()
}

fn group_secret(key: &str) -> AnyResult<SharedSecret> {
    Ok(SharedSecret::new(
        CRYPTO_KIND_VLD0,
        BareSharedSecret::new(&data_encoding::BASE64.decode(key.as_bytes())?),
    ))
}

fn new_group_key(api: &VeilidAPI) -> AnyResult<String> {
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    Ok(data_encoding::BASE64.encode(cs.random_shared_secret().value().as_ref()))
}

/// Seal the private part of our header with the group's key. Messages have
/// keys of their own: see `group_keys`.
fn group_seal(api: &VeilidAPI, group: &Group, plain: &[u8]) -> AnyResult<GroupSealed> {
    let key = group.key.as_deref().ok_or("the group has no key")?;
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let nonce = cs.random_nonce();
    let aad = group_aad(&group.gid, &group.head, "h");
    let body = cs.encrypt_aead(plain, &nonce, &group_secret(key)?, Some(&aad))?;
    let b64 = &data_encoding::BASE64;
    Ok(GroupSealed { gk: 1, n: b64.encode(nonce.as_ref()), c: b64.encode(&body) })
}

/// Open the private part of a header in the record `head`, with the group's
/// key or one it had before a move. None if no key opens it.
fn group_open(api: &VeilidAPI, group: &Group, head: &str, sealed: &GroupSealed) -> Option<Vec<u8>> {
    let b64 = &data_encoding::BASE64;
    let nonce = Nonce::new(&b64.decode(sealed.n.as_bytes()).ok()?);
    let body = b64.decode(sealed.c.as_bytes()).ok()?;
    let crypto = api.crypto().ok()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0)?;
    let aad = group_aad(&group.gid, head, "h");
    group
        .key
        .iter()
        .chain(group.old_keys.iter())
        .find_map(|key| cs.decrypt_aead(&body, &nonce, &group_secret(key).ok()?, Some(&aad)).ok())
}

/// The members and name in a group header read from `head`.
fn header_private(api: &VeilidAPI, group: &Group, head: &str, header: &Header) -> HeaderPrivate {
    header
        .x
        .as_ref()
        .and_then(|x| group_open(api, group, head, x))
        .and_then(|plain| serde_json::from_slice(&plain).ok())
        .unwrap_or_default()
}

impl Group {
    /// Take a new key when the group moves
    fn rekey(&mut self, next: String) {
        if let Some(was) = self.key.replace(next) {
            self.old_keys.insert(0, was);
            self.old_keys.truncate(4);
        }
    }

    /// The tags our own messages may go by: of our head record, and of the
    /// one before the group last moved
    fn own_tags(&self) -> Vec<String> {
        std::iter::once(head_tag(&self.head)).chain(self.own_was.clone()).collect()
    }

    /// Creator: make the secret of a new epoch for everyone who is in the
    /// group now. The header has to be written after it, for the others to
    /// use it; `tell_owed` sends it to them.
    fn make_epoch(&mut self, contacts: &BTreeMap<String, Contact>) -> AnyResult<()> {
        let mut secret = [0u8; 32];
        getrandom::getrandom(&mut secret).map_err(|e| e.to_string())?;
        let epoch = self.keys.next_epoch(now_ms());
        let members = || self.members.iter().chain(&self.old).filter(|(_, m)| !m.left);
        let own = head_tag(&self.head);
        let writers: BTreeSet<String> =
            members().map(|(h, _)| head_tag(h)).chain([own.clone()]).collect();
        let to: BTreeSet<String> =
            members().filter_map(|(_, m)| Some(contacts.get(&m.name)?.id.clone())).collect();
        self.keys.take(epoch, secret);
        self.keys.divide(&self.gid, epoch, &writers, &BTreeSet::new(), &[own]);
        if !to.is_empty() {
            let s = data_encoding::BASE64.encode(&secret);
            self.keys.owed.push(Owed { e: epoch, s, to });
        }
        Ok(())
    }

    fn member_mut(&mut self, head: &str) -> Option<&mut Member> {
        if self.members.contains_key(head) {
            self.members.get_mut(head)
        } else {
            self.old.get_mut(head)
        }
    }
}

#[derive(Serialize, Deserialize, Clone)]
struct Contact {
    /// Random conversation id shared by both sides; tags direct messages
    id: String,
    /// The conversation's record key, including its encryption key
    record: String,
    /// Our writer keypair for our side of the record
    writer: String,
    /// 0 if we created the conversation, 1 if we were invited
    side: u8,
    /// Our identity keypair for this conversation; never leaves this device
    identity: String,
    /// The contact's identity public key, pinned when first seen
    #[serde(default)]
    peer_identity: Option<String>,
    /// Next sequence number we will send
    next_seq: u64,
    /// What we have already received
    #[serde(default)]
    seen: Seen,
    /// Subkeys per side of the record
    #[serde(default = "legacy_slots")]
    slots: u16,
    #[serde(default)]
    spill: Spill,
    /// Which of our messages the contact has confirmed receiving
    #[serde(default)]
    acked: Seen,
    /// The count of the newest signed header of theirs that was taken; 0
    /// while they have not signed one. Once they sign, a header of theirs
    /// counts only if signed and no older than this.
    #[serde(default, skip_serializing_if = "no_count")]
    peer_header_count: u64,
    /// 1: both sides write to the one record, the invited side with a key
    /// that was in the invite code. 2: each side has a record of its own;
    /// `record` is ours and `peer_record` the contact's.
    #[serde(default = "first_kind", skip_serializing_if = "is_first_kind")]
    proto: u8,
    /// Where the contact writes, when each side has a record of its own:
    /// for the invited side the inviter's record, for the inviter the
    /// record the invited side announced, none until then
    #[serde(default, skip_serializing_if = "Option::is_none")]
    peer_record: Option<String>,
    /// The invited side: the keypair that writes its announcement, in the
    /// one subkey of the inviter's record after the inviter's own
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hello_writer: Option<String>,
    /// What only the two who hold the invite code know, in base64
    #[serde(default, skip_serializing_if = "Option::is_none")]
    invite_secret: Option<String>,
    /// The invited side: the inviter's header names us as the other side
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    joined: bool,
    /// The invited side: the inviter's header names somebody else, who used
    /// the invite code first
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    invite_taken: bool,
    /// A second layer of encryption agreed with the contact, if any
    #[serde(default, skip_serializing_if = "Option::is_none")]
    extra: Option<ExtraConf>,
    /// A private relay shared with the contact for pictures and files
    #[serde(default, skip_serializing_if = "Option::is_none")]
    relay: Option<RelayConf>,
    /// A relay the contact proposed and we have not answered. It is used
    /// for nothing, and stands beside `relay`, until we accept it
    #[serde(default, skip_serializing_if = "Option::is_none")]
    relay_asked: Option<RelayConf>,
    /// Groups this contact invited us to, which we have not answered
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    invites: Vec<GroupInvite>,
    /// What the messages are encrypted with. Without any of it, the
    /// conversation is from a version that had one key for all of them
    #[serde(default)]
    keys: Keys,
}

/// The keys of a conversation, as `ratchet` makes them.
#[derive(Serialize, Deserialize, Clone, Default)]
struct Keys {
    /// The session in use first, then those before it that messages may
    /// still arrive in
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    sessions: Vec<Session>,
    /// One-time keys the contact can start a session with, published in our
    /// header
    #[serde(default, skip_serializing_if = "Option::is_none")]
    offer: Option<OwnOffer>,
    /// What we say of the session we started, until the contact is in it
    #[serde(default, skip_serializing_if = "Option::is_none")]
    answer: Option<KeyAnswer>,
}

impl Keys {
    /// The keys of a conversation that has no session yet
    fn new(api: &VeilidAPI) -> AnyResult<Self> {
        Ok(Self { offer: Some(OwnOffer::make(&Vld0(api))?), ..Default::default() })
    }

    /// The number of the session in use, 0 if there is none
    fn epoch(&self) -> u64 {
        self.sessions.first().map_or(0, |s| s.epoch)
    }

    /// Go on in `next`, and keep a way to read what is still under way in
    /// the session before.
    fn turn_to(&mut self, next: Session) {
        self.sessions.insert(0, next);
        self.sessions.truncate(3);
    }

    /// Drop the keys that nothing can come for any more, when everything up
    /// to message `floor` is accounted for.
    fn tidy(&mut self, floor: u64) {
        if self.sessions.first().and_then(|s| s.heard_from).is_some_and(|from| floor + 1 >= from) {
            self.sessions.truncate(1);
        }
        for session in &mut self.sessions {
            session.forget(floor);
        }
    }
}

/// Veilid's cryptography, and the ML-KEM-768 the extra encryption uses too,
/// for the ratchet.
struct Vld0<'a>(&'a VeilidAPI);

impl Vld0<'_> {
    fn with<R>(&self, f: impl FnOnce(&dyn CryptoSystem) -> AnyResult<R>) -> AnyResult<R> {
        let crypto = self.0.crypto()?;
        let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
        f(&*cs)
    }
    fn secret(key: &ratchet::Key) -> SharedSecret {
        SharedSecret::new(CRYPTO_KIND_VLD0, BareSharedSecret::new(key))
    }
}

impl Primitives for Vld0<'_> {
    fn new_pair(&self) -> AnyResult<(String, String)> {
        let pair = Crypto::generate_keypair(CRYPTO_KIND_VLD0)?;
        Ok((pair.key().to_string(), pair.to_string()))
    }
    fn agree(&self, pair: &str, public: &str) -> AnyResult<ratchet::Key> {
        let (pair, public) = (KeyPair::from_str(pair)?, PublicKey::from_str(public)?);
        let domain = format!("{}-dh", ratchet::RATCHET_DOMAIN);
        self.with(|cs| {
            let agreed = cs.generate_shared_secret(&public, &pair.secret(), domain.as_bytes())?;
            Ok(ratchet::Key::try_from(agreed.value().as_ref())?)
        })
    }
    fn new_kem(&self) -> AnyResult<(Vec<u8>, Vec<u8>)> {
        let seed = self.with(|cs| Ok(cs.random_bytes(64)))?;
        let public = kem_public(&data_encoding::BASE64.encode(&seed))?;
        Ok((seed, public))
    }
    fn encapsulate(&self, public: &[u8]) -> AnyResult<(Vec<u8>, ratchet::Key)> {
        let random = self.with(|cs| Ok(cs.random_bytes(32)))?;
        let (carried, secret) = kem_encapsulate(public, &random)?;
        Ok((carried, ratchet::Key::try_from(secret.as_slice())?))
    }
    fn decapsulate(&self, seed: &[u8], carried: &[u8]) -> AnyResult<ratchet::Key> {
        Ok(ratchet::Key::try_from(kem_decapsulate(seed, carried)?.as_slice())?)
    }
    fn seal(&self, key: &ratchet::Key, plain: &[u8], ad: &[u8]) -> AnyResult<(Vec<u8>, Vec<u8>)> {
        // Random, though a key is used once: should this profile ever lose
        // the last state it saved, the same key with another nonce gives
        // nothing away
        self.with(|cs| {
            let nonce = cs.random_nonce();
            let body = cs.encrypt_aead(plain, &nonce, &Self::secret(key), Some(ad))?;
            Ok((nonce.as_ref().to_vec(), body))
        })
    }
    fn open(&self, key: &ratchet::Key, nonce: &[u8], body: &[u8], ad: &[u8]) -> AnyResult<Vec<u8>> {
        if nonce.len() != 24 {
            return Err("its nonce has the wrong length".into());
        }
        self.with(|cs| {
            Ok(cs.decrypt_aead(body, &Nonce::new(nonce), &Self::secret(key), Some(ad))?)
        })
    }
}

fn first_kind() -> u8 {
    1
}

fn is_first_kind(kind: &u8) -> bool {
    *kind == 1
}

impl Contact {
    /// Start a session with the keys the contact offers. `after` is the
    /// latest session either side is known to have had.
    fn start_session(&mut self, api: &VeilidAPI, offer: &KeyOffer, after: u64) -> AnyResult<()> {
        let public = KeyPair::from_str(&self.identity)?.key().to_string();
        let who = self.between(&public)?;
        let epoch = now_ms().max(self.keys.epoch() + 1).max(after + 1);
        let (session, answer) = Session::start(&Vld0(api), &who, epoch, offer)?;
        self.keys.turn_to(session);
        self.keys.answer = Some(answer);
        Ok(())
    }

    fn between<'a>(&'a self, public: &'a str) -> AnyResult<Between<'a>> {
        Ok(Between {
            conversation: &self.id,
            identity: &self.identity,
            identity_public: public,
            peer_identity: self.peer_identity.as_deref().ok_or("the contact is not known yet")?,
        })
    }

    /// Agree with the contact on the keys to use, by what their header says:
    /// follow them into a session they started with the keys we offered, or
    /// start one with theirs if we have none, or none they can follow into.
    /// Whether there is a new session, which our header then has to say.
    fn agree_keys(&mut self, api: &VeilidAPI, header: &PeerHeader) -> AnyResult<bool> {
        if self.keys.answer.as_ref().is_some_and(|ours| header.epoch >= ours.e) {
            self.keys.answer = None;
        }
        let now = self.keys.epoch();
        // Both may start a session at the same time: the later one stands,
        // and of two at the same moment the inviter's
        let theirs = header.answer.as_ref().filter(|theirs| {
            self.keys.offer.as_ref().is_some_and(|ours| ours.offer.k == theirs.o)
                && (theirs.e > now
                    || theirs.e == now && self.keys.answer.is_some() && self.side == 1)
        });
        if let (Some(theirs), Some(offer)) = (theirs, &self.keys.offer) {
            let public = KeyPair::from_str(&self.identity)?.key().to_string();
            let session = Session::follow(&Vld0(api), &self.between(&public)?, offer, theirs)?;
            self.keys.turn_to(session);
            self.keys.answer = None;
            // Used once, and gone: whoever takes this profile later cannot
            // work out the session's first keys
            self.keys.offer = Some(OwnOffer::make(&Vld0(api))?);
            return Ok(true);
        }
        let Some(offered) = &header.offer else { return Ok(false) };
        let left_behind = self
            .keys
            .answer
            .as_ref()
            .is_some_and(|ours| ours.o != offered.k && header.epoch < ours.e);
        if self.keys.sessions.is_empty() || left_behind {
            let after = header.epoch.max(header.answer.as_ref().map_or(0, |a| a.e));
            self.start_session(api, offered, after)?;
            return Ok(true);
        }
        Ok(false)
    }

    /// Whether each side writes to a record of its own
    fn own(&self) -> bool {
        self.proto == 2
    }

    /// The subkey a side's header is at, in the record that side writes
    fn base(&self, side: u8) -> ValueSubkey {
        if self.own() {
            0
        } else {
            header_slot(side, self.slots)
        }
    }

    /// The relay to leave a picture or a file with: the one in use, unless
    /// the contact has proposed another since, for then they no longer look
    /// at the first; until we answer, what we send goes over Veilid.
    fn relay_to_send(&self) -> Option<&RelayConf> {
        self.relay.as_ref().filter(|r| r.state == "on" && self.relay_asked.is_none())
    }
}

/// A group a contact invited us to, as kept until we join it or decline:
/// checked when it arrived, so that nothing in it is used as it came.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
struct GroupInvite {
    gid: String,
    /// What the invitation goes by on the command line, and the group
    /// after it: made from its title, of letters, digits, `-`, `_` and `.`
    name: String,
    /// The group's name as its creator set it, cleaned and cut
    title: String,
    /// The creator's head record
    admin: String,
    slots: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    key: Option<String>,
}

/// A channel on a private relay, shared with one contact.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
struct RelayConf {
    /// The relay's address, such as https://relay.example.org
    url: String,
    /// The channel's secret, 32 bytes in hex; its SHA-256 names the channel
    secret: String,
    /// "offered" by us and not answered, "asked" of us and not answered,
    /// or "on"
    state: String,
}

/// A relay's address, checked and taken apart.
#[derive(Debug, PartialEq)]
struct RelayAddress {
    /// As it is kept and used: scheme, host, port and path, nothing else
    url: String,
    /// The host alone, in lower case and without a dot at its end
    host: String,
}

impl RelayAddress {
    /// Whether the relay is a Tor hidden service, reached through Tor only:
    /// such a name must never be asked of a name server.
    fn onion(&self) -> bool {
        self.host.ends_with(".onion")
    }
}

/// A relay's address as given, or None if it cannot be one. The rule is the
/// app's: http or https, a host, and neither a user name, a query nor a
/// fragment. It is taken apart here, not looked at from its start: in
/// `https://trusted.example@evil.example` the host is the second name, and
/// `x.onion.`, `x.onion?y` and `u:p@x.onion` are all a hidden service.
fn relay_address(given: &str) -> Option<RelayAddress> {
    let text = given.trim();
    if text.len() > 512 || !text.bytes().all(|b| b.is_ascii_graphic()) {
        return None;
    }
    let (scheme, rest) = text.split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return None;
    }
    let rest = rest.trim_end_matches('/');
    if rest.contains(['?', '#', '@', '\\', '%']) {
        return None;
    }
    let (authority, path) = match rest.find('/') {
        Some(at) => rest.split_at(at),
        None => (rest, ""),
    };
    let plain = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~');
    let part =
        |part: &str| !part.is_empty() && part != "." && part != ".." && part.bytes().all(plain);
    if !path.split('/').skip(1).all(part) {
        return None;
    }
    let (host, port) = match authority.strip_prefix('[') {
        // A numeric IPv6 address, in brackets
        Some(inner) => {
            let (address, after) = inner.split_once(']')?;
            let address: std::net::Ipv6Addr = address.parse().ok()?;
            let port = match after.strip_prefix(':') {
                Some(port) => Some(port),
                None if after.is_empty() => None,
                None => return None,
            };
            (format!("[{address}]"), port)
        }
        None => {
            let (name, port) = match authority.rsplit_once(':') {
                Some((name, port)) => (name, Some(port)),
                None => (authority, None),
            };
            let name = name.to_ascii_lowercase();
            let name = name.strip_suffix('.').unwrap_or(&name);
            let label = |label: &str| {
                (1..=63).contains(&label.len())
                    && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                    && !label.starts_with('-')
                    && !label.ends_with('-')
            };
            if name.len() > 253 || !name.split('.').all(label) {
                return None;
            }
            (name.to_owned(), port)
        }
    };
    let port = match port {
        None => String::new(),
        Some(port) => {
            let digits = (1..=5).contains(&port.len()) && port.bytes().all(|b| b.is_ascii_digit());
            let number: u16 = port.parse().ok().filter(|n| digits && *n != 0)?;
            format!(":{number}")
        }
    };
    Some(RelayAddress { url: format!("{scheme}://{host}{port}{path}"), host })
}

/// Whether this is a relay channel's secret: 32 bytes in lower-case hex.
fn is_relay_secret(secret: &str) -> bool {
    secret.len() == 64 && secret.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// An earlier version kept a relay the contact proposed where the relay in
/// use is kept, marked "asked": it is moved to where proposals wait.
fn settle_relay(contact: &mut Contact) {
    let waiting = |r: &RelayConf| r.state != "on" && r.state != "offered";
    if contact.relay.as_ref().is_some_and(waiting) {
        let asked = contact.relay.take().map(|r| RelayConf { state: "asked".into(), ..r });
        if contact.relay_asked.is_none() {
            contact.relay_asked = asked;
        }
    }
}

/// The contact said something about a private relay: what that changes in
/// what we hold, and the line to say of it, if any. A relay they propose
/// waits for our answer beside the one in use, which it does not replace.
fn relay_heard(contact: &mut Contact, name: &str, ctl: &RelayCtl) -> Option<String> {
    settle_relay(contact);
    let state = contact.relay.as_ref().map(|r| r.state.clone());
    match (ctl.t.as_str(), state.as_deref()) {
        ("offer", _) => {
            let (Some(url), Some(secret)) = (&ctl.u, &ctl.s) else { return None };
            let refused = format!("ignored a private relay that {name} proposed");
            let Some(address) = relay_address(url) else {
                return Some(format!("{refused}: what they gave is not a relay's address"));
            };
            if !is_relay_secret(secret) {
                return Some(format!("{refused}: its secret is not one"));
            }
            let kept = match state.as_deref() {
                Some("on") => "; the relay in use stays yours until you accept, and until you answer what you send goes over Veilid",
                _ => "",
            };
            let line = format!(
                "{name} proposes a private relay at {} for pictures and files; answer with: kast relay {name} accept (or decline){kept}",
                address.url
            );
            contact.relay_asked =
                Some(RelayConf { url: address.url, secret: secret.clone(), state: "asked".into() });
            Some(line)
        }
        ("accept", Some("offered")) => {
            if let Some(r) = &mut contact.relay {
                r.state = "on".into();
            }
            Some(format!("{name} accepted the private relay; pictures and files now go through it"))
        }
        ("decline", Some("offered")) => {
            contact.relay = None;
            Some(format!("{name} declined the private relay"))
        }
        // The app says so when it no longer reaches the relay as it did
        ("hold", Some("on")) => {
            if let Some(r) = &mut contact.relay {
                r.state = "offered".into();
            }
            Some(format!(
                "{name} has to accept the private relay again; until then pictures and files do not go through it"
            ))
        }
        ("off", _) if contact.relay.is_some() || contact.relay_asked.is_some() => {
            contact.relay = None;
            contact.relay_asked = None;
            Some(format!("{name} stopped using the private relay"))
        }
        _ => None,
    }
}

/// What our answer to a proposal, or stopping, changes in what we hold.
/// Returns the word to tell the contact, and the channel to remove from
/// its relay, if any: that of a relay that was in use or that we proposed,
/// never of one the contact proposed and we did not accept. To a server we
/// never agreed to, nothing is sent.
fn relay_answer(
    contact: &mut Contact,
    action: &str,
) -> AnyResult<(&'static str, Option<RelayConf>)> {
    settle_relay(contact);
    match (action, contact.relay_asked.is_some(), contact.relay.is_some()) {
        ("accept", true, _) => {
            let usable = |r: &RelayConf| relay_address(&r.url).is_some() && r.channel().is_ok();
            if !contact.relay_asked.as_ref().is_some_and(usable) {
                return Err("what they proposed is not a relay's address: decline it".into());
            }
            let was = contact.relay.take();
            contact.relay =
                contact.relay_asked.take().map(|r| RelayConf { state: "on".into(), ..r });
            Ok(("accept", was))
        }
        ("decline", true, _) => {
            contact.relay_asked = None;
            Ok(("decline", None))
        }
        ("accept" | "decline", false, _) => Err("there is no relay proposal to answer".into()),
        ("off", _, true) => {
            // Their side drops what it proposed when it hears "off"
            contact.relay_asked = None;
            Ok(("off", contact.relay.take()))
        }
        // Only a proposal of theirs, not answered: stopping declines it
        ("off", true, false) => {
            contact.relay_asked = None;
            Ok(("decline", None))
        }
        ("off", false, false) => Err("no private relay is set up with this contact".into()),
        _ => Err("accept, decline or off".into()),
    }
}

impl RelayConf {
    fn channel(&self) -> AnyResult<String> {
        use sha2::Digest;
        let secret = data_encoding::HEXLOWER.decode(self.secret.as_bytes())?;
        Ok(data_encoding::HEXLOWER.encode(&sha2::Sha256::digest(secret)))
    }

    fn base(&self) -> AnyResult<String> {
        Ok(format!("{}/c/{}", self.url.trim_end_matches('/'), self.channel()?))
    }
}

/// What one side tells the other about a private relay.
#[derive(Serialize, Deserialize, Debug, Clone)]
struct RelayCtl {
    /// "offer", "accept", "decline" or "off"
    t: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    u: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    s: Option<String>,
}

/// Start of the address of a blob held in the conversation's relay channel
const IN_RELAY: &str = "relay:";

/// How long a relay may take to accept a connection, to send or take the
/// next bytes, and to answer a request altogether.
const RELAY_CONNECT: Duration = Duration::from_secs(15);
const RELAY_IDLE: Duration = Duration::from_secs(30);
const RELAY_WHOLE: Duration = Duration::from_secs(120);

/// One request to a relay: the status and the body of its answer.
async fn relay_call(
    method: &'static str,
    url: String,
    secret: String,
    setup_key: Option<String>,
    body: Option<Vec<u8>>,
) -> AnyResult<(u16, Vec<u8>)> {
    let done = tokio::task::spawn_blocking(move || {
        relay_request(method, &url, &secret, setup_key.as_deref(), body.as_deref(), RELAY_WHOLE)
    })
    .await??;
    Ok(done)
}

/// The request itself, on a thread that may wait: at most `whole` for all
/// of it. The relay is the only kind of server this client connects to, and
/// a redirect is an answer like any other, never followed.
fn relay_request(
    method: &str,
    url: &str,
    secret: &str,
    setup_key: Option<&str>,
    body: Option<&[u8]>,
    whole: Duration,
) -> Result<(u16, Vec<u8>), String> {
    use std::io::Read;
    // Whatever was kept as the relay's address, a request goes only to
    // what is one
    let address = relay_address(url).ok_or("relay: its address is not a relay's address")?;
    let url = address.url.as_str();
    // A relay that is a Tor hidden service is reached through a Tor
    // client on this machine, named in KAST_TOR (such as 127.0.0.1:9050)
    let agent = ureq::AgentBuilder::new()
        .redirects(0)
        .timeout_read(RELAY_IDLE)
        .timeout_write(RELAY_IDLE)
        .timeout(whole);
    let agent = if address.onion() {
        let tor = std::env::var("KAST_TOR").map_err(|_| {
            "relay: an .onion address needs Tor; set KAST_TOR to its SOCKS port, \
             such as 127.0.0.1:9050"
                .to_string()
        })?;
        let proxy =
            ureq::Proxy::new(format!("socks5://{tor}")).map_err(|e| format!("relay: {e}"))?;
        // A circuit to a hidden service takes a while to build
        agent.timeout_connect(RELAY_CONNECT * 4).proxy(proxy).build()
    } else {
        agent.timeout_connect(RELAY_CONNECT).build()
    };
    let mut req = agent.request(method, url).set("Authorization", &format!("Bearer {secret}"));
    if let Some(key) = setup_key {
        req = req.set("X-Kast-Setup", key);
    }
    let reply = match body {
        Some(body) => req.set("Content-Type", "application/octet-stream").send_bytes(body),
        None => req.call(),
    };
    let reply = match reply {
        Ok(r) => r,
        Err(ureq::Error::Status(_, r)) => r,
        Err(e) => return Err(format!("relay: {e}")),
    };
    let status = reply.status();
    let mut out = Vec::new();
    reply.into_reader().take(MAX_MEDIA + 1024).read_to_end(&mut out).map_err(|e| e.to_string())?;
    Ok((status, out))
}

/// Leave an encrypted blob in the relay channel; returns its address.
async fn relay_put(relay: &RelayConf, body: Vec<u8>) -> AnyResult<String> {
    let (status, out) =
        relay_call("POST", format!("{}/b", relay.base()?), relay.secret.clone(), None, Some(body))
            .await?;
    let id = String::from_utf8_lossy(&out).trim().to_owned();
    if status != 201 || id.len() != 32 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(format!("the relay answered {status}: {}", brief(&out)).into());
    }
    Ok(format!("{IN_RELAY}{id}"))
}

/// What an invite code decodes to.
#[derive(Serialize, Deserialize)]
struct Invite {
    /// 3 since conversations have sessions: the two kinds before are not
    /// taken
    #[serde(default = "first_kind", skip_serializing_if = "is_first_kind")]
    v: u8,
    id: String,
    /// The inviter's record
    k: String,
    /// The keypair the invited side announces itself with, which writes
    /// nothing else
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hw: Option<String>,
    /// Subkeys per side
    #[serde(default = "legacy_slots")]
    n: u16,
    /// What only the two who hold the code know, 32 bytes
    /// in base64
    #[serde(default, skip_serializing_if = "Option::is_none")]
    s: Option<String>,
    /// The inviter's identity key
    #[serde(default, skip_serializing_if = "Option::is_none")]
    i: Option<String>,
}

/// The longest an invite code can be: those both clients make are under
/// 500 characters.
const MAX_INVITE_CODE: usize = 2048;

/// The kind of invite this version makes and takes
const INVITE_KIND: u8 = 3;

/// Check what an invite code says before a record is opened for it and
/// before anything of it is kept: the record's key with its encryption key,
/// our writer's keypair, and a number of subkeys per side that a record can
/// have. A number out of range would otherwise divide by zero, or place our
/// messages below the record's first subkey, in a conversation already kept.
fn check_code(profile: &Profile, code: &str) -> AnyResult<(Invite, RecordKey, KeyPair)> {
    let code = code.trim();
    let invalid = "that is not a valid invite code";
    if code.len() > MAX_INVITE_CODE {
        return Err(invalid.into());
    }
    let bytes = data_encoding::BASE64URL_NOPAD
        .decode(code.trim_end_matches('=').as_bytes())
        .map_err(|_| invalid)?;
    let invite: Invite = serde_json::from_slice(&bytes).map_err(|_| invalid)?;
    if !is_id(&invite.id) {
        return Err(invalid.into());
    }
    let key = record_key(&invite.k).map_err(|_| invalid)?;
    if key.ref_value().ref_encryption_key().is_none() {
        return Err(invalid.into());
    }
    match invite.v {
        INVITE_KIND => {}
        0 => return Err(invalid.into()),
        1 | 2 => {
            return Err("that invite was made by an earlier version of Kast: ask for a new one, \
                        made after they update"
                .into())
        }
        _ => return Err("that invite was made by a later version of Kast".into()),
    }
    let writer = KeyPair::from_str(invite.hw.as_deref().ok_or(invalid)?).map_err(|_| invalid)?;
    if writer.kind() != CRYPTO_KIND_VLD0 {
        return Err(invalid.into());
    }
    let secret = invite.s.as_deref().ok_or(invalid)?;
    let secret = data_encoding::BASE64.decode(secret.as_bytes()).map_err(|_| invalid)?;
    if secret.len() != 32 || !is_public_key(invite.i.as_deref().ok_or(invalid)?) {
        return Err(invalid.into());
    }
    if !SLOTS.contains(&invite.n) {
        return Err(format!(
            "the invite is for a conversation of {} subkeys a side, which this version cannot hold",
            invite.n
        )
        .into());
    }
    if profile.contacts.values().any(|c| c.id == invite.id) {
        return Err("you are already part of this conversation".into());
    }
    if profile.is_ours(&key) {
        return Err("the invite names a record you already write to".into());
    }
    Ok((invite, key, writer))
}

/// Check that a conversation's record is laid out as its invite says: as
/// many subkeys for its owner, and one other writer, who is us, with the one
/// subkey we announce our own record in. What we read is placed by that number.
fn check_layout(schema: &DHTSchema, member: &BareMemberId, slots: u16) -> AnyResult<()> {
    let fits = match schema {
        DHTSchema::SMPL(smpl) => {
            smpl.o_cnt() == slots
                && matches!(smpl.members(), [one] if one.m_cnt == 1 && one.m_key == *member)
        }
        _ => false,
    };
    if !fits {
        return Err("the conversation's record is not laid out as the invite says".into());
    }
    Ok(())
}

/// How far past what was received without a gap the number of a message
/// may be that arrives over a route. One further ahead is left for the read
/// of the DHT, which works out what was lost in between; over a route its
/// number would only be one more to keep.
const ROUTE_AHEAD: u64 = 1024;

/// How many numbers received out of order are kept one by one. A writer's
/// records hold fewer than this (17 pages of at most 511), and a route
/// brings at most `ROUTE_AHEAD`: it is reached only by numbers that were
/// kept before there was a limit.
const MAX_GAPS: usize = 16_384;

/// Received sequence numbers: everything up to `floor`, plus `extra` above it.
#[derive(Serialize, Deserialize, Default, Clone)]
struct Seen {
    floor: u64,
    #[serde(default)]
    extra: BTreeSet<u64>,
}

impl Seen {
    fn contains(&self, seq: u64) -> bool {
        seq <= self.floor || self.extra.contains(&seq)
    }
    fn insert(&mut self, seq: u64) {
        if seq > self.floor {
            self.extra.insert(seq);
            self.settle();
            self.trim();
        }
    }
    /// Keep no more than `MAX_GAPS` numbers one by one: beyond that, what is
    /// still missing below the lowest of them is given up.
    fn trim(&mut self) {
        while self.extra.len() > MAX_GAPS {
            if let Some(lowest) = self.extra.pop_first() {
                self.floor = lowest;
            }
            self.settle();
        }
    }
    /// Whether a message with this number may be taken from a route.
    fn near(&self, seq: u64) -> bool {
        seq <= self.floor.saturating_add(ROUTE_AHEAD)
    }
    /// Everything up to `floor` is received.
    fn raise(&mut self, floor: u64) {
        if floor > self.floor {
            self.floor = floor;
            self.extra.retain(|s| *s > floor);
            self.settle();
        }
    }
    /// Move the floor up over the numbers that follow it without a gap. The
    /// floor may be the largest number there is: nothing follows that one.
    fn settle(&mut self) {
        while let Some(next) = self.floor.checked_add(1) {
            if !self.extra.remove(&next) {
                break;
            }
            self.floor = next;
        }
    }
}

#[derive(Serialize, Deserialize, Debug, Default)]
struct Header {
    v: u8,
    /// Sequence number the next message will get; messages 1..next exist
    next: u64,
    /// Base64 private route blob, present while the owner is online
    #[serde(default)]
    route: Option<String>,
    /// The writer's identity public key; empty in group heads
    #[serde(default)]
    id: String,
    /// The writer has received everything up to here from the other side
    #[serde(default)]
    ack: u64,
    /// Page held by the ring; unset by versions that only had the ring
    #[serde(default)]
    main: Option<u64>,
    /// Pages held in extra records, by page number
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pages: BTreeMap<u64, String>,
    /// Groups: how far the writer has read each other member, by head record
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    acks: BTreeMap<String, u64>,
    /// Groups, creator only: the other members
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    members: Vec<MemberEntry>,
    /// Groups: the group's name
    #[serde(default, skip_serializing_if = "Option::is_none")]
    name: Option<String>,
    /// Groups: the first message number kept in this record
    #[serde(default, skip_serializing_if = "Option::is_none")]
    first: Option<u64>,
    /// Groups, creator only: head records of members taken out of the group
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    removed: Vec<String>,
    /// Groups, creator only: proof of the record the group moved to
    #[serde(default, skip_serializing_if = "Option::is_none")]
    moved: Option<String>,
    /// Groups with a key: the members and the name, sealed
    #[serde(default, skip_serializing_if = "Option::is_none")]
    x: Option<GroupSealed>,
    /// Groups: the writer has left. The app says so; this client never does
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    left: bool,
    /// Conversations: which writing of the header this is, a time in
    /// milliseconds that only grows. With `sig`, or not at all.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    c: Option<u64>,
    /// Conversations: the identity key's signature over `header_signed_text`
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sig: Option<String>,
    /// Conversations where each side has a record of its own: whose
    /// identity key the writer takes for the other side's
    #[serde(default, skip_serializing_if = "Option::is_none")]
    p: Option<String>,
    /// Conversations: the session the writer sends in, 0 before there is one
    #[serde(default, skip_serializing_if = "no_count")]
    se: u64,
    /// Conversations: one-time keys to start a session with the writer, and
    /// what they say of a session they started with ours: see `ratchet`
    #[serde(default, skip_serializing_if = "Option::is_none")]
    so: Option<KeyOffer>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sa: Option<KeyAnswer>,
}

/// The largest count a header can carry: far beyond any clock
const MAX_HEADER_COUNT: u64 = 1 << 50;

/// The text a conversation header's signature is made over. It names the
/// conversation and the side, so that a header cannot be moved to another
/// place, and every field a reader acts on, in one fixed order:
///
///   kast-h2|conversation|side|count|next|ack|main|pages|route|id
///
/// with `main` empty when there is none, `pages` as `page=key` in rising
/// order of page joined by commas, and `route` as published or empty. The
/// app makes the same text; the two have to agree to the byte.
///
/// Where each side has a record of its own (`own`), the text starts with
/// `kast-h4` and goes on with whom the writer takes for the other side, the
/// session they send in, their offer of keys and their answer to ours, each
/// empty if there is none.
fn header_signed_text(conversation: &str, side: u8, header: &Header, own: bool) -> String {
    let pages: Vec<String> = header.pages.iter().map(|(p, key)| format!("{p}={key}")).collect();
    let (kind, pinned) = if own {
        let more = format!(
            "|{}|{}|{}|{}",
            header.p.as_deref().unwrap_or(""),
            header.se,
            header.so.as_ref().map(KeyOffer::text).unwrap_or_default(),
            header.sa.as_ref().map(KeyAnswer::text).unwrap_or_default(),
        );
        ("kast-h4", more)
    } else {
        ("kast-h2", String::new())
    };
    format!(
        "{kind}|{conversation}|{side}|{}|{}|{}|{}|{}|{}|{}{pinned}",
        header.c.unwrap_or(0),
        header.next,
        header.ack,
        header.main.map(|m| m.to_string()).unwrap_or_default(),
        pages.join(","),
        header.route.as_deref().unwrap_or(""),
        header.id,
    )
}

/// The count and signature of a contact's header as stored, with the text
/// the signature has to be over; none if the header is not signed, as all
/// were before signatures.
fn header_signature(
    stored: &[u8],
    conversation: &str,
    side: u8,
    own: bool,
) -> AnyResult<Option<(u64, Vec<u8>, String)>> {
    let header: Header =
        serde_json::from_slice(stored).map_err(|e| format!("its header is not valid: {e}"))?;
    match (header.c, &header.sig) {
        (None, None) => Ok(None),
        (Some(count), Some(sig)) => {
            if count == 0 || count > MAX_HEADER_COUNT {
                return Err("its count is out of range".into());
            }
            let sig = data_encoding::BASE64
                .decode(sig.as_bytes())
                .ok()
                .filter(|sig| sig.len() == 64)
                .ok_or("its signature is not one")?;
            Ok(Some((count, sig, header_signed_text(conversation, side, &header, own))))
        }
        // A count without a signature says nothing, and a signature without
        // a count could be published again later
        _ => Err("a signed header has a count and a signature, both".into()),
    }
}

/// Take a contact's header as far as its signature goes: an error says why
/// it is not to be believed. `id` is the identity key the header names,
/// which the caller has compared with the pinned one, and `last` the count
/// of the newest signed header taken before, 0 if they never signed one.
/// Returns the count to remember. An unsigned header is taken only from a
/// contact who never signed one: an app from before signatures.
fn check_signature(
    api: &VeilidAPI,
    stored: &[u8],
    conversation: &str,
    side: u8,
    id: &str,
    last: u64,
    own: bool,
) -> AnyResult<u64> {
    let Some((count, sig, text)) = header_signature(stored, conversation, side, own)? else {
        if own {
            // No client that makes a record of its own leaves a header unsigned
            return Err("it is not signed".into());
        }
        if last > 0 {
            return Err("it is not signed, and theirs have been".into());
        }
        return Ok(0);
    };
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let sig = Signature::new(CRYPTO_KIND_VLD0, BareSignature::new(&sig));
    if !cs.verify(&PublicKey::from_str(id)?, text.as_bytes(), &sig)? {
        return Err("its signature is not their identity key's".into());
    }
    if count < last {
        return Err("it is older than one already read".into());
    }
    Ok(count)
}

/// Let a contact's outbox go on from where a signed header, of `side`, says
/// it had come: our own by what it counts, theirs by what it confirms.
fn carry_on(contact: &mut Contact, side: u8, header: &Header) {
    if side == contact.side {
        carry_on_outbox(&mut contact.next_seq, &mut contact.spill, contact.slots, header);
    } else if header.ack >= contact.next_seq && header.ack < MAX_SEQ {
        contact.next_seq = header.ack + 1;
    }
}

/// Let an outbox go on from where its own header on the network says it had
/// come. Whether it had come further than was known.
fn carry_on_outbox(next_seq: &mut u64, spill: &mut Spill, slots: u16, header: &Header) -> bool {
    let next = header.next;
    if next <= *next_seq || next > MAX_SEQ {
        return false;
    }
    *next_seq = next;
    // Pages made since are left to be read: without their keys we cannot
    // write there, so the one in use is made anew
    let current = page_of(next, slots);
    let had = std::mem::take(&mut spill.pages);
    for (page, key) in header.pages.iter().take(MAX_PAGES) {
        let rec = match had.get(page) {
            Some(rec) if rec.key == *key => rec.clone(),
            _ if *page != current => PageRec { key: key.clone(), owner: String::new() },
            _ => continue,
        };
        spill.pages.insert(*page, rec);
    }
    spill.main = header.main;
    true
}

/// Whom a header's writer takes for the other side, where each side has a
/// record of its own
fn header_pinned(stored: &[u8]) -> AnyResult<Option<String>> {
    let header: Header =
        serde_json::from_slice(stored).map_err(|e| format!("its header is not valid: {e}"))?;
    match header.p {
        None => Ok(None),
        Some(p) if PublicKey::from_str(&p).is_ok_and(|k| k.kind() == CRYPTO_KIND_VLD0) => {
            Ok(Some(p))
        }
        Some(_) => Err("whom it takes for the other side is not a public key".into()),
    }
}

/// An invited side's announcement, in the one subkey of the inviter's
/// record that the key in the invite code writes: who they are and, sealed
/// for the inviter, the record they write to.
#[derive(Serialize, Deserialize)]
struct Hello {
    v: u32,
    /// The identity key announced
    id: String,
    /// Nonce and body of the sealed record key
    n: String,
    b: String,
    /// BLAKE3 of the invite's secret followed by `hello_text`
    m: String,
    /// The announced identity key's signature over `hello_text`
    sig: String,
}

/// The longest an announcement can be as stored
const MAX_HELLO: usize = 1024;

/// What the two identity keys' shared key for an announcement is derived
/// under: not the key messages are sealed with
const HELLO_DOMAIN: &[u8] = b"kast-hello1";

/// The text an announcement is signed and keyed over. The app makes the
/// same text.
fn hello_text(conversation: &str, id: &str, record: &str) -> String {
    format!("kast-hello1|{conversation}|{id}|{record}")
}

/// The invite's secret in front of the text: BLAKE3 over the two is a
/// keyed hash, the secret being of a fixed length
fn hello_keyed(secret: &[u8], text: &str) -> Vec<u8> {
    [secret, text.as_bytes()].concat()
}

/// The invited side: the announcement of our identity and our record
fn make_hello(api: &VeilidAPI, contact: &Contact) -> AnyResult<Vec<u8>> {
    let own = KeyPair::from_str(&contact.identity)?;
    let peer = contact.peer_identity.as_deref().ok_or("the inviter is not known")?;
    let secret = contact.invite_secret.as_deref().ok_or("the invite's secret is not kept")?;
    let secret = data_encoding::BASE64.decode(secret.as_bytes())?;
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let id = own.key().to_string();
    let text = hello_text(&contact.id, &id, &contact.record);
    let shared =
        cs.generate_shared_secret(&PublicKey::from_str(peer)?, &own.secret(), HELLO_DOMAIN)?;
    let nonce = cs.random_nonce();
    let body = cs.encrypt_aead(contact.record.as_bytes(), &nonce, &shared, None)?;
    let mac = cs.generate_hash(&hello_keyed(&secret, &text));
    let sig = cs.sign(&own.key(), &own.secret(), text.as_bytes())?;
    let b64 = &data_encoding::BASE64;
    Ok(serde_json::to_vec(&Hello {
        v: 1,
        id,
        n: b64.encode(nonce.as_ref()),
        b: b64.encode(&body),
        m: b64.encode(mac.value().as_ref()),
        sig: b64.encode(sig.value().as_ref()),
    })?)
}

/// The inviter: take an announcement as far as it can be believed. It has
/// to be keyed with the invite's secret, which a relay that opened the
/// record for either side never saw, and signed by the identity it names.
/// Returns that identity and the record it writes to.
fn take_hello(api: &VeilidAPI, contact: &Contact, stored: &[u8]) -> AnyResult<(String, String)> {
    if stored.len() > MAX_HELLO {
        return Err("it is too long".into());
    }
    let hello: Hello = serde_json::from_slice(stored).map_err(|_| "it is not one")?;
    if hello.v != 1 {
        return Err("it is of a later version".into());
    }
    let b64 = &data_encoding::BASE64;
    let part = |text: &str, len: Option<usize>| -> AnyResult<Vec<u8>> {
        let bytes = b64.decode(text.as_bytes()).map_err(|_| "a part of it is not base64")?;
        if len.is_some_and(|len| bytes.len() != len) || bytes.len() > 256 {
            return Err("a part of it has the wrong length".into());
        }
        Ok(bytes)
    };
    let (nonce, body) = (part(&hello.n, Some(24))?, part(&hello.b, None)?);
    let (mac, sig) = (part(&hello.m, Some(32))?, part(&hello.sig, Some(64))?);
    let peer = PublicKey::from_str(&hello.id)
        .ok()
        .filter(|k| k.kind() == CRYPTO_KIND_VLD0 && k.to_string() == hello.id)
        .ok_or("it names nobody")?;
    let own = KeyPair::from_str(&contact.identity)?;
    let secret = contact.invite_secret.as_deref().ok_or("the invite's secret is not kept")?;
    let secret = b64.decode(secret.as_bytes())?;
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let shared = cs.generate_shared_secret(&peer, &own.secret(), HELLO_DOMAIN)?;
    let record = cs
        .decrypt_aead(&body, &Nonce::new(&nonce), &shared, None)
        .ok()
        .and_then(|plain| String::from_utf8(plain).ok())
        .ok_or("the record it names is not sealed for us")?;
    let _ = record_key(&record).map_err(|_| "it names no record")?;
    let text = hello_text(&contact.id, &hello.id, &record);
    let keyed = cs.generate_hash(&hello_keyed(&secret, &text));
    let differs = keyed.value().as_ref().iter().zip(&mac).fold(0u8, |d, (a, b)| d | (a ^ b));
    if differs != 0 {
        return Err("it was not made with the invite code".into());
    }
    let sig = Signature::new(CRYPTO_KIND_VLD0, BareSignature::new(&sig));
    if !cs.verify(&peer, text.as_bytes(), &sig)? {
        return Err("it is not signed by whom it names".into());
    }
    Ok((hello.id, record))
}

/// The count for a header written now: the clock, and never the same twice
fn next_header_count() -> u64 {
    static LAST: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let now = now_ms();
    let last = LAST.fetch_max(now, std::sync::atomic::Ordering::SeqCst);
    if last >= now {
        LAST.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1
    } else {
        now
    }
}

#[derive(Serialize, Deserialize, Debug, Clone)]
struct MemberEntry {
    /// Head record
    h: String,
    /// Name, as the creator knows this member
    n: String,
    /// The tag of the head record this member had before the group moved
    #[serde(default, skip_serializing_if = "Option::is_none")]
    w: Option<String>,
}

/// A record key that a peer, an invite or the profile names, in the one
/// spelling Veilid writes. The same key also parses without its kind, or
/// without the record's encryption key: taking only this spelling lets
/// records be told apart by their text as well.
fn record_key(text: &str) -> AnyResult<RecordKey> {
    let key = RecordKey::from_str(text).map_err(|_| "not a record key")?;
    let value = key.ref_value();
    let whole = key.kind() == CRYPTO_KIND_VLD0
        && value.ref_key().len() == 32
        && value.ref_encryption_key().is_none_or(|k| k.len() == 32)
        && key.to_string() == text;
    if !whole {
        return Err("not a record key".into());
    }
    Ok(key)
}

/// Whether this is an identity public key in the one spelling Veilid writes.
fn is_public_key(text: &str) -> bool {
    PublicKey::from_str(text).is_ok_and(|key| {
        key.kind() == CRYPTO_KIND_VLD0 && key.ref_value().len() == 32 && key.to_string() == text
    })
}

/// A name that a peer chose, for keeping: without the characters that
/// `draws`, and cut to a length that fits a line.
fn short_name(given: &str) -> String {
    let name: String = given.chars().filter(|c| !draws(*c)).take(MAX_NAME).collect();
    let name = name.trim();
    if name.is_empty() {
        "?".to_owned()
    } else {
        name.to_owned()
    }
}

/// Whether this is the tag of a head record, as `head_tag` makes it.
fn is_tag(text: &str) -> bool {
    text.len() == 16 && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// What we know that a peer's header has to agree with.
struct Expect<'a> {
    /// Subkeys of the record the header is in, as the invite or the group
    /// set them: ours to know, never the header's to say
    slots: u16,
    /// The last number we have sent to this reader, who cannot have read more
    sent: u64,
    /// For a group member's head: our own head record, by which the header
    /// confirms what its writer has read of us. None for a conversation
    group: Option<&'a str>,
}

/// What a peer's header says, after `check_header`: every number is in
/// range and every key parses, so that no loop or allocation that follows
/// grows with something the peer chose.
#[derive(Debug, Default)]
struct PeerHeader {
    /// The number their next message will get: 1 to MAX_SEQ
    next: u64,
    /// Their private route: as published, and decoded
    route: Option<(String, Vec<u8>)>,
    /// Their identity public key; empty in a group
    id: String,
    /// How far they have read what we wrote: never beyond what we sent
    ack: u64,
    /// The page their ring holds; none in a header from before paging
    main: Option<u64>,
    /// The pages they keep in extra records
    pages: BTreeMap<u64, RecordKey>,
    /// Groups: the first number kept in this record; 1 otherwise
    first: u64,
    /// Groups: the member has left
    left: bool,
    /// Groups: what only members may read
    listed: Listed,
    /// Conversations: the session they send in, the keys they offer, and
    /// their answer to ours
    epoch: u64,
    offer: Option<KeyOffer>,
    answer: Option<KeyAnswer>,
}

/// The private part of a group header, checked.
#[derive(Debug, Default)]
struct Listed {
    members: Vec<MemberEntry>,
    removed: Vec<String>,
    moved: Option<String>,
    /// The epoch of message keys now in use, 0 if it is not said, and the
    /// writers it was made for
    epoch: u64,
    writers: BTreeSet<String>,
    /// How many members were left out: not a record key, named twice, or
    /// more than a group may have
    ignored: usize,
}

/// Check everything a peer's header says, for a conversation and for a
/// group. This is the only way a header that someone else wrote is taken:
/// the header is not signed, so whoever can write the record chose every
/// field of it. `private` is what the header's sealed part opened to.
fn check_header(header: Header, private: HeaderPrivate, expect: &Expect) -> AnyResult<PeerHeader> {
    if !SLOTS.contains(&expect.slots) {
        return Err(format!("a record of {} subkeys cannot be read", expect.slots).into());
    }
    let last_page = page_of(MAX_SEQ, expect.slots);
    if header.next == 0 || header.next > MAX_SEQ {
        return Err(format!("its message counter is out of range: {}", header.next).into());
    }
    let ack = match expect.group {
        None => header.ack,
        Some(own) => header.acks.get(own).copied().unwrap_or(0),
    };
    if ack > expect.sent {
        // Taking it would let the writer of this header make us drop pages
        // and reuse the ring over messages that were never read
        return Err(format!(
            "it confirms message #{ack}, and only {} were sent; if this profile was put back from an older copy, `kast renew` with the contact's name mends that",
            expect.sent
        )
        .into());
    }
    if header.main.is_some_and(|page| page > last_page) {
        return Err("the page of its ring is out of range".into());
    }
    if header.pages.len() > MAX_PEER_PAGES {
        return Err(format!(
            "it lists {} extra pages; at most {MAX_PEER_PAGES} are read",
            header.pages.len()
        )
        .into());
    }
    let mut pages = BTreeMap::new();
    let mut records = HashSet::new();
    for (page, key) in &header.pages {
        if *page > last_page {
            return Err("an extra page is out of range".into());
        }
        let key =
            record_key(key).map_err(|_| format!("page {page} is not kept in a record key"))?;
        if !records.insert(key.opaque()) {
            return Err("two extra pages name the same record".into());
        }
        pages.insert(*page, key);
    }
    let route = match header.route.filter(|route| !route.is_empty()) {
        None => None,
        Some(text) => {
            let blob = data_encoding::BASE64
                .decode(text.as_bytes())
                .map_err(|_| "its route is not base64")?;
            Some((text, blob))
        }
    };
    let (id, first, left, listed) = match expect.group {
        None => {
            if !is_public_key(&header.id) {
                return Err("its identity is not a public key".into());
            }
            (header.id, 1, false, Listed::default())
        }
        Some(_) => {
            let first = header.first.unwrap_or(1);
            if first == 0 || first > header.next {
                return Err(format!("its first message number is out of range: {first}").into());
            }
            (String::new(), first, header.left, check_listed(private))
        }
    };
    let sized = |text: &str, bytes: usize| {
        data_encoding::BASE64.decode(text.as_bytes()).is_ok_and(|raw| raw.len() == bytes)
    };
    if header.so.as_ref().is_some_and(|o| !is_public_key(&o.k) || !sized(&o.m, 1184)) {
        return Err("the keys it offers are not keys".into());
    }
    let answers = |a: &KeyAnswer| {
        (1..=MAX_HEADER_COUNT).contains(&a.e)
            && [&a.o, &a.k, &a.r].iter().all(|k| is_public_key(k))
            && sized(&a.c, 1088)
    };
    if header.se > MAX_HEADER_COUNT || header.sa.as_ref().is_some_and(|a| !answers(a)) {
        return Err("what it says of its session cannot be used".into());
    }
    Ok(PeerHeader {
        epoch: header.se,
        offer: header.so,
        answer: header.sa,
        next: header.next,
        route,
        id,
        ack,
        main: header.main,
        pages,
        first,
        left,
        listed,
    })
}

/// Check the members a group's creator lists. An entry that cannot be used
/// is left out and counted, not refused with the whole header: the entry is
/// what a member sent the creator, and one member must not be able to make
/// the creator's header unreadable for all the others.
fn check_listed(private: HeaderPrivate) -> Listed {
    let mut listed = Listed::default();
    let mut heads = HashSet::new();
    for entry in private.members {
        let usable = listed.members.len() < MAX_MEMBERS
            && record_key(&entry.h).is_ok_and(|key| heads.insert(key.opaque()));
        if !usable {
            listed.ignored += 1;
            continue;
        }
        listed.members.push(MemberEntry {
            h: entry.h,
            n: short_name(&entry.n),
            w: entry.w.filter(|w| is_tag(w)),
        });
    }
    listed.removed =
        private.removed.into_iter().filter(|h| record_key(h).is_ok()).take(MAX_MEMBERS).collect();
    listed.moved =
        private.moved.filter(|m| m.len() == 64 && m.bytes().all(|b| b.is_ascii_hexdigit()));
    if let Some(ep) = private.ep.filter(|ep| (1..=MAX_HEADER_COUNT).contains(&ep.e)) {
        listed.epoch = ep.e;
        listed.writers = ep.w.into_iter().filter(|tag| is_tag(tag)).take(2 * MAX_MEMBERS).collect();
    }
    listed
}

impl PeerHeader {
    /// The numbers the writer still keeps, as ranges (first, last) in
    /// ascending order that neither overlap nor touch: the page in its ring
    /// and those in its extra records, as far as `next`. There is at most
    /// one range per record, each no longer than a page, whatever `next` is.
    fn kept(&self, slots: u16) -> Vec<(u64, u64)> {
        let per = per_page(slots);
        let last = self.next - 1;
        let page = |p: u64| (p * per + 1, (p + 1) * per);
        let mut ranges: Vec<(u64, u64)> = self.pages.keys().map(|p| page(*p)).collect();
        ranges.push(match self.main {
            Some(p) => page(p),
            // A plain ring: the last page's worth is still there
            None => (self.next.saturating_sub(per), last),
        });
        let mut ranges: Vec<(u64, u64)> = ranges
            .into_iter()
            .map(|(from, to)| (from.max(self.first).max(1), to.min(last)))
            .filter(|(from, to)| from <= to)
            .collect();
        ranges.sort_unstable();
        let mut merged: Vec<(u64, u64)> = Vec::with_capacity(ranges.len());
        for (from, to) in ranges {
            match merged.last_mut() {
                Some((_, end)) if from <= *end + 1 => *end = (*end).max(to),
                _ => merged.push((from, to)),
            }
        }
        merged
    }

    /// The numbers to fetch: those the writer still keeps that we have not
    /// received, in ascending order. At most a page for each of its records.
    fn wanted(&self, seen: &Seen, slots: u16) -> Vec<u64> {
        self.kept(slots)
            .into_iter()
            .flat_map(|(from, to)| from.max(seen.floor.saturating_add(1))..=to)
            .filter(|seq| !seen.contains(*seq))
            .collect()
    }

    /// After fetching: count as received what the writer no longer keeps,
    /// up to the first number that is still awaited, and return how many
    /// messages were lost that way. Worked out from the ranges, however far
    /// apart the numbers are.
    fn settle(&self, seen: &mut Seen, slots: u16) -> u64 {
        let kept = self.kept(slots);
        let awaited = kept
            .iter()
            .flat_map(|&(from, to)| from.max(seen.floor.saturating_add(1))..=to)
            .find(|seq| !seen.contains(*seq));
        let upto = awaited.map_or(self.next - 1, |seq| seq - 1);
        if upto <= seen.floor {
            return 0;
        }
        let within = |from: u64, to: u64| {
            let (from, to) = (from.max(seen.floor + 1), to.min(upto));
            if from <= to {
                to - from + 1
            } else {
                0
            }
        };
        let still_kept: u64 = kept.iter().map(|&(from, to)| within(from, to)).sum();
        let had = seen
            .extra
            .range(..=upto)
            .filter(|&&seq| !kept.iter().any(|&(from, to)| from <= seq && seq <= to))
            .count() as u64;
        let lost = (upto - seen.floor) - still_kept - had;
        seen.raise(upto);
        lost
    }

    /// Where message `seq`, one of `wanted`, is read from: the record of
    /// its extra page, or None for the ring of the main record.
    fn page_record(&self, seq: u64, slots: u16) -> Option<&RecordKey> {
        self.pages.get(&page_of(seq, slots))
    }
}

/// Take a peer's header as it is stored: typed, opened where it is sealed
/// for a group's members, and checked.
fn peer_header(
    api: &VeilidAPI,
    stored: &[u8],
    expect: &Expect,
    group: Option<(&Group, &str)>,
) -> AnyResult<PeerHeader> {
    let header: Header =
        serde_json::from_slice(stored).map_err(|e| format!("its header is not valid: {e}"))?;
    let private = match group {
        Some((group, head)) => header_private(api, group, head, &header),
        None => HeaderPrivate::default(),
    };
    check_header(header, private, expect)
}

/// A group invitation or the reply to one, carried in a one-to-one message.
#[derive(Serialize, Deserialize, Debug, Clone, Default)]
struct GroupCtl {
    /// "invite", "join", "move", "epoch" or "want"
    t: String,
    gid: String,
    #[serde(default)]
    name: String,
    /// invite: the creator's head record
    #[serde(default)]
    admin: String,
    /// join: the new member's head record
    #[serde(default)]
    head: String,
    #[serde(default)]
    slots: u16,
    /// join after a move: the tag of the member's old head record
    #[serde(default, skip_serializing_if = "String::is_empty")]
    was: String,
    /// invite and move: the group's key
    #[serde(default, skip_serializing_if = "Option::is_none")]
    key: Option<String>,
    /// epoch: which one, and the secret its message keys come from, base64
    #[serde(default, skip_serializing_if = "Option::is_none")]
    e: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    s: Option<String>,
}

/// A message sent over a private route.
#[derive(Serialize, Deserialize)]
struct Direct {
    /// Conversation id
    c: String,
    e: Envelope,
}

/// Encrypt message `seq` with the next key of the conversation, and sign it.
/// The contact has to be saved before the message leaves.
fn seal(api: &VeilidAPI, contact: &mut Contact, seq: u64, plain: &[u8]) -> AnyResult<Envelope> {
    let own = KeyPair::from_str(&contact.identity)?;
    let session =
        contact.keys.sessions.first_mut().ok_or("the contact has not accepted the invite yet")?;
    let mut env = session.seal(&Vld0(api), &contact.id, contact.side, seq, plain)?;
    let text = env.signed_text(&contact.id, contact.side);
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let sig = cs.sign(&own.key(), &own.secret(), text.as_bytes())?;
    env.s = data_encoding::BASE64.encode(sig.value().as_ref());
    Ok(env)
}

/// Check the contact's signature, and decrypt. The key is gone afterwards.
fn unseal(api: &VeilidAPI, contact: &mut Contact, env: &Envelope) -> AnyResult<Message> {
    let peer = contact.peer_identity.as_deref().ok_or("the contact's identity is not known yet")?;
    let peer = PublicKey::from_str(peer)?;
    let side = 1 - contact.side;
    let sig = data_encoding::BASE64.decode(env.s.as_bytes())?;
    if sig.len() != 64 {
        return Err("its signature is not one".into());
    }
    let sig = Signature::new(CRYPTO_KIND_VLD0, BareSignature::new(&sig));
    let text = env.signed_text(&contact.id, side);
    let real = Vld0(api).with(|cs| Ok(cs.verify(&peer, text.as_bytes(), &sig)?))?;
    if !real {
        return Err("signature does not match the contact's identity".into());
    }
    let mut opened = Err("its session is not known here".into());
    for session in contact.keys.sessions.iter_mut().filter(|s| s.epoch == env.e) {
        opened = session.open(&Vld0(api), &contact.id, side, env);
        if opened.is_ok() {
            break;
        }
    }
    let msg: Message = serde_json::from_slice(&opened?)?;
    if msg.seq != env.q {
        return Err("it has another number inside".into());
    }
    Ok(msg)
}

/// Short code both sides can compare to confirm nobody sits between them.
fn safety_code(api: &VeilidAPI, contact: &Contact) -> AnyResult<Option<String>> {
    let Some(peer) = contact.peer_identity.as_deref() else { return Ok(None) };
    let own = KeyPair::from_str(&contact.identity)?.key().to_string();
    let (a, b) = if own.as_str() < peer { (own.as_str(), peer) } else { (peer, own.as_str()) };
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let digest = cs.generate_hash(format!("{a}|{b}").as_bytes()).value();
    // 128 bits: too many for anyone to search for a look-alike pair of keys
    let hex = data_encoding::HEXLOWER.encode(&digest.as_ref()[..16]);
    let groups: Vec<&str> = (0..8).map(|i| &hex[4 * i..4 * i + 4]).collect();
    Ok(Some(groups.join(" ")))
}

#[derive(Serialize, Deserialize, Debug, Clone)]
struct Message {
    seq: u64,
    /// Sender's clock, milliseconds since the Unix epoch
    ts: u64,
    text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    g: Option<GroupCtl>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    m: Option<Media>,
    /// With extra encryption: the text and picture, encrypted once more
    #[serde(default, skip_serializing_if = "Option::is_none")]
    x: Option<Extra>,
    /// A request to remove the sender's earlier message with this number
    #[serde(default, skip_serializing_if = "Option::is_none")]
    d: Option<u64>,
    /// The sender's own name and picture
    #[serde(default, skip_serializing_if = "Option::is_none")]
    p: Option<ProfileCard>,
    /// About a private relay for this conversation
    #[serde(default, skip_serializing_if = "Option::is_none")]
    r: Option<RelayCtl>,
    /// The earlier message this one answers: `s` is its number and `a` its
    /// writer, as a side of the record or, in a group, a head record's tag
    #[serde(default, skip_serializing_if = "Option::is_none")]
    re: Option<serde_json::Value>,
    /// A reaction to an earlier message, named the same way: `e` is the
    /// emoji, empty to take it off again
    #[serde(default, skip_serializing_if = "Option::is_none")]
    rx: Option<serde_json::Value>,
}

/// What a contact says about themselves.
#[derive(Serialize, Deserialize, Debug, Clone)]
struct ProfileCard {
    n: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    m: Option<Media>,
}

/// The text and picture of a message under a second layer of encryption that
/// the user set up with the contact, independent of Veilid's own.
#[derive(Serialize, Deserialize, Clone, Debug)]
struct Extra {
    /// "psk" (shared secret), "mlkem" (ML-KEM-768 keys) or "pgp" (OpenPGP)
    t: String,
    /// Nonce, base64; not for pgp
    #[serde(default, skip_serializing_if = "String::is_empty")]
    n: String,
    /// ML-KEM ciphertext that carries this message's key, base64
    #[serde(default, skip_serializing_if = "String::is_empty")]
    e: String,
    /// The encrypted payload: base64, or for pgp an armored OpenPGP message
    d: String,
}

/// What the extra layer protects. It repeats the conversation and sequence
/// number so that a payload cannot be moved to another message.
#[derive(Serialize, Deserialize)]
struct Inner {
    c: String,
    seq: u64,
    text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    m: Option<Media>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    re: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    rx: Option<serde_json::Value>,
    /// What a message can ask for besides being shown, inside the layer
    /// for a contact whose version reads it there: a deletion, a profile,
    /// a word about the relay
    #[serde(default, skip_serializing_if = "Option::is_none")]
    d: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    p: Option<ProfileCard>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    r: Option<RelayCtl>,
}

/// How a conversation's extra layer is set up on this side.
#[derive(Serialize, Deserialize, Clone, Default)]
struct ExtraConf {
    kind: String,
    /// psk: the secret both sides typed in
    #[serde(default, skip_serializing_if = "Option::is_none")]
    secret: Option<String>,
    /// mlkem: the 64-byte seed of our key pair, base64
    #[serde(default, skip_serializing_if = "Option::is_none")]
    kem_seed: Option<String>,
    /// mlkem: the contact's public key, base64. pgp: their key's fingerprint
    #[serde(default, skip_serializing_if = "Option::is_none")]
    peer_key: Option<String>,
    /// pgp: which of our keys signs, if not gpg's default
    #[serde(default, skip_serializing_if = "Option::is_none")]
    signer: Option<String>,
}

const X_DOMAIN: &str = "kast-x1";

/// Bound into the encryption: the kind, the conversation and the message.
fn extra_ad(kind: &str, conversation: &str, seq: u64) -> Vec<u8> {
    format!("{X_DOMAIN}|{kind}|{conversation}|{seq}").into_bytes()
}

fn kem_public(seed_b64: &str) -> AnyResult<Vec<u8>> {
    use ml_kem::kem::KeyExport;
    let seed = data_encoding::BASE64.decode(seed_b64.as_bytes())?;
    let seed =
        ml_kem::Seed::try_from(seed.as_slice()).map_err(|_| "the ML-KEM seed must be 64 bytes")?;
    Ok(ml_kem::DecapsulationKey768::from_seed(seed).encapsulation_key().to_bytes().to_vec())
}

/// Hex fingerprint without spaces, upper case, for comparing.
/// Marks an ML-KEM public key sent as an ordinary message
const KEM_PREFIX: &str = "kast-mlkem:";

/// What carries a fresh secret to the holder of an ML-KEM-768 key, and the
/// secret, from 32 random bytes.
fn kem_encapsulate(public: &[u8], random: &[u8]) -> AnyResult<(Vec<u8>, Vec<u8>)> {
    use ml_kem::kem::TryKeyInit;
    let public = ml_kem::EncapsulationKey768::new_from_slice(public)
        .map_err(|_| "the contact's ML-KEM key is not valid")?;
    let random = ml_kem::B32::try_from(random).map_err(|_| "no randomness")?;
    let (carried, secret) = public.encapsulate_deterministic(&random);
    Ok((carried.to_vec(), secret.to_vec()))
}

fn kem_decapsulate(seed: &[u8], carried: &[u8]) -> AnyResult<Vec<u8>> {
    use ml_kem::kem::Decapsulate;
    let seed = ml_kem::Seed::try_from(seed).map_err(|_| "bad ML-KEM seed")?;
    let secret = ml_kem::DecapsulationKey768::from_seed(seed)
        .decapsulate_slice(carried)
        .map_err(|_| "the ML-KEM ciphertext has the wrong size")?;
    Ok(secret.to_vec())
}

/// A short stand-in for an ML-KEM public key: the first 16 bytes of its
/// SHA-256, in groups of four hex digits, as the app shows it
fn kem_fingerprint(public: &[u8]) -> String {
    use sha2::Digest;
    let hex = data_encoding::HEXUPPER.encode(&sha2::Sha256::digest(public)[..16]);
    hex.as_bytes()
        .chunks(4)
        .map(|c| String::from_utf8_lossy(c).into_owned())
        .collect::<Vec<_>>()
        .join(" ")
}

fn fingerprint(s: &str) -> String {
    s.chars().filter(|c| !c.is_whitespace()).collect::<String>().to_uppercase()
}

/// The most a message under the OpenPGP layer may open to. What the layer
/// holds is a message's text and the description of its picture, which
/// have to fit in one value of a record with the rest; a compressed
/// OpenPGP message of a kilobyte can expand to hundreds of megabytes.
const PGP_PLAIN_MOST: usize = 64 * 1024;
/// The most an OpenPGP message may measure, armored.
const PGP_ARMOR_MOST: usize = 256 * 1024;
/// The most that is kept of gpg's status lines, and of its log.
const GPG_SAID_MOST: usize = 64 * 1024;

/// What a run of gpg gave: each from a pipe of its own, so that nothing in
/// its log, which can quote what a message contains, is taken for a status
/// line.
struct GpgRun {
    /// Whether gpg ended without an error
    ok: bool,
    out: Vec<u8>,
    /// The lines of `--status-fd`, without their `[GNUPG:] ` in front
    status: Vec<String>,
    /// What gpg wrote for people to read
    log: String,
}

impl GpgRun {
    /// The last thing gpg said, for an error message.
    fn why(&self) -> String {
        self.log.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("gpg failed").trim().to_owned()
    }
}

#[cfg(unix)]
extern "C" {
    /// Of the C library that std links: makes `newfd` a copy of `oldfd`
    /// that stays open when the process becomes another program.
    fn dup2(oldfd: std::ffi::c_int, newfd: std::ffi::c_int) -> std::ffi::c_int;
}

/// Read a pipe to its end and keep at most `most` bytes of it. `seen` is
/// called with what is kept so far whenever more has come.
fn read_capped(mut from: impl std::io::Read, most: usize, mut seen: impl FnMut(&[u8])) -> Vec<u8> {
    let mut kept = Vec::new();
    let mut buf = [0u8; 8192];
    while let Ok(n @ 1..) = from.read(&mut buf) {
        let room = most - kept.len();
        kept.extend_from_slice(&buf[..n.min(room)]);
        seen(&kept);
    }
    kept
}

/// Why gpg is stopped before it has ended.
const GPG_TOO_MUCH: u8 = 1;
const GPG_ASKS: u8 = 2;

/// What gpg says on its status pipe before it asks its agent for the
/// passphrase of a message encrypted with one. No message of a contact's
/// is: such a message would otherwise put a passphrase prompt before the
/// user and hold this program until it is answered.
const GPG_ASKS_LINE: &[u8] = b"[GNUPG:] NEED_PASSPHRASE_SYM";

/// Run gpg with `input` on its standard input. Its output is read as far
/// as `most` bytes; if there is more, gpg is stopped and that is an error.
/// It never contacts a key server or any other host: a message decides
/// neither what is looked up nor where. `home` is the keyring to use
/// instead of the user's own.
#[cfg(unix)]
fn gpg(
    home: Option<&std::path::Path>,
    args: &[&str],
    input: &[u8],
    most: usize,
) -> AnyResult<GpgRun> {
    use std::io::{Read, Write};
    use std::os::fd::AsRawFd;
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};
    // The status lines get a pipe of their own, which gpg finds under a
    // number that none of its other pipes has
    let (status_end, status_start) = std::io::pipe()?;
    let ours = status_start.as_raw_fd();
    let theirs = if ours == 3 { 4 } else { 3 };
    let mut command = Command::new("gpg");
    command
        .args(["--batch", "--quiet", "--no-tty"])
        .args(["--no-auto-key-retrieve", "--no-auto-key-locate", "--disable-dirmngr"])
        .args(["--status-fd", &theirs.to_string()]);
    if let Some(home) = home {
        command.arg("--homedir").arg(home);
    }
    command.args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    // SAFETY: the closure runs in the new process before it becomes gpg,
    // and calls only dup2, which is safe there (async-signal-safe); the
    // pipe's end is open for as long as `status_start` lives, past spawn.
    unsafe {
        command.pre_exec(move || {
            if dup2(ours, theirs) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn().map_err(|e| format!("cannot run gpg: {e}"))?;
    // Ours must close, or the pipe would never end
    drop(status_start);
    drop(command);
    let mut stdin = child.stdin.take().ok_or("gpg has no input")?;
    let mut stdout = child.stdout.take().ok_or("gpg has no output")?;
    let stderr = child.stderr.take().ok_or("gpg has no log")?;
    let input = input.to_vec();
    // Each pipe has a thread, so that none of them can fill up and stop
    // gpg. Two of them can find a reason to stop it, which is done here
    let stop = Arc::new(std::sync::atomic::AtomicU8::new(0));
    let order = std::sync::atomic::Ordering::SeqCst;
    let writer = std::thread::spawn(move || stdin.write_all(&input));
    let asks = stop.clone();
    let status = std::thread::spawn(move || {
        read_capped(status_end, GPG_SAID_MOST, |said| {
            if said.windows(GPG_ASKS_LINE.len()).any(|part| part == GPG_ASKS_LINE) {
                asks.store(GPG_ASKS, order);
            }
        })
    });
    let log = std::thread::spawn(move || read_capped(stderr, GPG_SAID_MOST, |_| {}));
    let full = stop.clone();
    let output = std::thread::spawn(move || {
        let mut out = Vec::new();
        let read = (&mut stdout).take(most as u64 + 1).read_to_end(&mut out);
        if out.len() > most {
            full.store(GPG_TOO_MUCH, order);
        }
        read.map(|_| out)
    });
    let ended = loop {
        if let Some(ended) = child.try_wait()? {
            break ended;
        }
        if stop.load(order) != 0 {
            let _ = child.kill();
            break child.wait()?;
        }
        std::thread::sleep(Duration::from_millis(5));
    };
    let _ = writer.join();
    let status = status.join().unwrap_or_default();
    let log = log.join().unwrap_or_default();
    let out = output.join().map_err(|_| "gpg's output was not read")?;
    match stop.load(order) {
        GPG_ASKS => {
            return Err("it asks for a passphrase, and is not encrypted to a key alone".into())
        }
        GPG_TOO_MUCH => return Err("it is larger than a message can be".into()),
        _ => {}
    }
    let out = out?;
    Ok(GpgRun {
        ok: ended.success(),
        out,
        status: String::from_utf8_lossy(&status)
            .lines()
            .filter_map(|line| line.strip_prefix("[GNUPG:] "))
            .map(str::to_owned)
            .collect(),
        log: String::from_utf8_lossy(&log).into_owned(),
    })
}

#[cfg(not(unix))]
fn gpg(
    _home: Option<&std::path::Path>,
    _args: &[&str],
    _input: &[u8],
    _most: usize,
) -> AnyResult<GpgRun> {
    Err("the OpenPGP layer needs gpg on a Unix system".into())
}

/// Whether this is a key's full fingerprint, as `fingerprint` leaves it.
fn is_fingerprint(text: &str) -> bool {
    text.len() >= 40 && text.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Sign `plain` with our key and encrypt it to the key `to`, armored.
fn pgp_seal(
    home: Option<&std::path::Path>,
    to: &str,
    signer: Option<&str>,
    plain: &[u8],
) -> AnyResult<String> {
    let to = fingerprint(to);
    if !is_fingerprint(&to) {
        return Err("the contact's OpenPGP key is not set by its fingerprint".into());
    }
    let mut args = vec!["--armor", "--trust-model", "always", "--sign", "--encrypt", "-r", &to];
    if let Some(signer) = signer {
        args.extend(["-u", signer]);
    }
    let run = gpg(home, &args, plain, PGP_ARMOR_MOST)?;
    if !run.ok {
        return Err(run.why().into());
    }
    Ok(String::from_utf8(run.out)?)
}

/// Decrypt an OpenPGP message and return what it held, if and only if it
/// was encrypted to a key of ours and signed by the key `want`, a full
/// fingerprint.
fn pgp_open(home: Option<&std::path::Path>, armored: &str, want: &str) -> AnyResult<Vec<u8>> {
    if armored.len() > PGP_ARMOR_MOST {
        return Err("it is larger than a message can be".into());
    }
    let most = PGP_PLAIN_MOST.to_string();
    let run = gpg(home, &["--max-output", &most, "--decrypt"], armored.as_bytes(), PGP_PLAIN_MOST)?;
    if !run.ok {
        // gpg's own limit stops it after exactly that much, and what it
        // says of it is in the user's language
        if run.out.len() >= PGP_PLAIN_MOST {
            return Err("it is larger than a message can be".into());
        }
        return Err(run.why().into());
    }
    pgp_verdict(&run.status, want)?;
    Ok(run.out)
}

/// What gpg's status lines say about a message it decrypted. gpg ends
/// without an error for a message that was only signed, and for one signed
/// by a key that has expired or was revoked, and it says `VALIDSIG` for
/// those too: each line that matters is looked at.
fn pgp_verdict(status: &[String], want: &str) -> Result<(), String> {
    let want = fingerprint(want);
    if !is_fingerprint(&want) {
        return Err("the contact's OpenPGP key is not set by its fingerprint".into());
    }
    let word = |line: &'_ String| line.split(' ').next().unwrap_or("").to_owned();
    let words: Vec<String> = status.iter().map(word).collect();
    let count = |name: &str| words.iter().filter(|w| *w == name).count();
    let place = |name: &str| words.iter().position(|w| w == name);
    for (refused, why) in [
        ("BADSIG", "its signature is not good"),
        ("ERRSIG", "its signature could not be checked"),
        ("EXPSIG", "its signature has expired"),
        ("EXPKEYSIG", "it is signed with a key that has expired"),
        ("REVKEYSIG", "it is signed with a key that was revoked"),
        ("DECRYPTION_FAILED", "it could not be decrypted"),
        ("NODATA", "it is not an OpenPGP message"),
    ] {
        if count(refused) > 0 {
            return Err(why.into());
        }
    }
    // Encrypted, to a key whose secret half is in our keyring: a session
    // key came out of public-key decryption, and decryption ended well
    let (Some(begin), Some(end)) = (place("BEGIN_DECRYPTION"), place("END_DECRYPTION")) else {
        return Err("it is not encrypted".into());
    };
    let once = ["BEGIN_DECRYPTION", "END_DECRYPTION", "DECRYPTION_OKAY"];
    if once.iter().any(|name| count(name) != 1)
        || !place("DECRYPTION_KEY").is_some_and(|k| k < begin)
    {
        return Err("it is not encrypted to a key of ours".into());
    }
    // Signed, once, and what was signed is what was encrypted: one text,
    // and it and its signature lie inside the decryption
    let inside = |name: &str| place(name).is_some_and(|at| begin < at && at < end);
    if count("NEWSIG") == 0 || count("GOODSIG") == 0 {
        return Err("it is not signed".into());
    }
    let single = ["NEWSIG", "GOODSIG", "VALIDSIG", "PLAINTEXT"];
    if single.iter().any(|name| count(name) != 1 || !inside(name)) {
        return Err("it is not one signed and encrypted message".into());
    }
    // VALIDSIG names the key that signed first and its primary key last
    let valid = status.iter().find(|line| word(line) == "VALIDSIG").map(|line| {
        let fields: Vec<&str> = line.split(' ').skip(1).collect();
        fields.first().is_some_and(|f| f.eq_ignore_ascii_case(&want))
            || fields.last().is_some_and(|f| f.eq_ignore_ascii_case(&want))
    });
    if valid != Some(true) {
        return Err("it is not signed with the contact's OpenPGP key".into());
    }
    Ok(())
}

/// The key of a shared-secret layer: Argon2id over the secret, salted with
/// the conversation so that the same secret gives each conversation its own.
/// It is worked out once for a conversation and a secret and kept while the
/// program runs: the derivation is slow on purpose, and a contact would
/// otherwise have it done again with every message they send.
fn psk_key(node: &Node, conversation: &str, secret: &str) -> AnyResult<SharedSecret> {
    let known = (conversation.to_owned(), secret.to_owned());
    if let Some(key) = node.psk.lock().unwrap().get(&known) {
        return Ok(key.clone());
    }
    let crypto = node.api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let salt = cs.generate_hash(format!("{X_DOMAIN}-psk|{conversation}").as_bytes());
    let key = cs.derive_shared_secret(secret.as_bytes(), salt.value().as_ref())?;
    let mut kept = node.psk.lock().unwrap();
    if kept.len() >= 16 {
        kept.clear();
    }
    kept.insert(known, key.clone());
    Ok(key)
}

/// The key of one ML-KEM message, from the secret the two sides now share.
fn kem_key(api: &VeilidAPI, shared: &[u8]) -> AnyResult<SharedSecret> {
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let mut data = format!("{X_DOMAIN}-mlkem|").into_bytes();
    data.extend_from_slice(shared);
    let digest = cs.generate_hash(&data);
    Ok(SharedSecret::new(CRYPTO_KIND_VLD0, BareSharedSecret::new(digest.value().as_ref())))
}

/// Put a message's text and picture under the conversation's extra layer.
fn seal_extra(
    node: &Node,
    contact: &Contact,
    conf: &ExtraConf,
    seq: u64,
    text: &str,
    m: Option<Media>,
) -> AnyResult<Extra> {
    let inner = Inner {
        c: contact.id.clone(),
        seq,
        text: text.to_owned(),
        m,
        re: None,
        rx: None,
        d: None,
        p: None,
        r: None,
    };
    seal_inner(node, contact, conf, &inner)
}

/// Seal what a message says, or asks for, under the extra layer.
fn seal_inner(node: &Node, contact: &Contact, conf: &ExtraConf, inner: &Inner) -> AnyResult<Extra> {
    let seq = inner.seq;
    let b64 = &data_encoding::BASE64;
    let inner = serde_json::to_vec(inner)?;
    let kind = conf.kind.as_str();
    if kind == "pgp" {
        let to = conf.peer_key.as_deref().ok_or("the contact's OpenPGP key is not set")?;
        let d = pgp_seal(None, to, conf.signer.as_deref(), &inner)?;
        return Ok(Extra { t: "pgp".into(), n: String::new(), e: String::new(), d });
    }
    let crypto = node.api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let (key, e) = match kind {
        "psk" => {
            let secret = conf.secret.as_deref().ok_or("the shared secret is not set")?;
            (psk_key(node, &contact.id, secret)?, String::new())
        }
        "mlkem" => {
            let peer = conf.peer_key.as_deref().ok_or("the contact's ML-KEM key is not set")?;
            let peer = b64.decode(peer.as_bytes())?;
            let (ct, shared) = kem_encapsulate(&peer, &cs.random_bytes(32))?;
            (kem_key(&node.api, &shared)?, b64.encode(&ct))
        }
        other => return Err(format!("unknown kind of extra encryption: {other}").into()),
    };
    let nonce = cs.random_nonce();
    let body = cs.encrypt_aead(&inner, &nonce, &key, Some(&extra_ad(kind, &contact.id, seq)))?;
    Ok(Extra { t: kind.to_owned(), n: b64.encode(nonce.as_ref()), e, d: b64.encode(&body) })
}

/// Open a message's extra layer. Returns what it held and a note on what
/// protected it.
fn open_extra(node: &Node, contact: &Contact, seq: u64, x: &Extra) -> AnyResult<(Inner, String)> {
    let b64 = &data_encoding::BASE64;
    let conf = contact.extra.as_ref().filter(|c| c.kind == x.t).ok_or_else(|| {
        let kind: String = x.t.chars().take(16).collect();
        format!("it uses extra encryption ({kind}) that is not set up for this contact")
    })?;
    let (plain, note) = if x.t == "pgp" {
        let out = pgp_open(None, &x.d, conf.peer_key.as_deref().unwrap_or(""))?;
        (out, "OpenPGP, encrypted to you and signed by the contact".to_owned())
    } else {
        let crypto = node.api.crypto()?;
        let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
        let (key, note) = match x.t.as_str() {
            "psk" => {
                let secret = conf.secret.as_deref().ok_or("the shared secret is not set")?;
                (psk_key(node, &contact.id, secret)?, "shared secret")
            }
            "mlkem" => {
                let seed = conf.kem_seed.as_deref().ok_or("our ML-KEM key is missing")?;
                let seed = b64.decode(seed.as_bytes())?;
                let shared = kem_decapsulate(&seed, &b64.decode(x.e.as_bytes())?)?;
                (kem_key(&node.api, &shared)?, "ML-KEM-768")
            }
            other => {
                let kind: String = other.chars().take(16).collect();
                return Err(format!("unknown kind of extra encryption: {kind}").into());
            }
        };
        let nonce = Nonce::new(&b64.decode(x.n.as_bytes())?);
        let plain = cs
            .decrypt_aead(
                &b64.decode(x.d.as_bytes())?,
                &nonce,
                &key,
                Some(&extra_ad(&x.t, &contact.id, seq)),
            )
            .map_err(|_| "the key does not open it")?;
        (plain, note.to_owned())
    };
    let inner: Inner = serde_json::from_slice(&plain)?;
    if inner.c != contact.id || inner.seq != seq {
        return Err("it was made for another message".into());
    }
    Ok((inner, note))
}

/// A message as it is once its extra layer has been looked at.
struct Layered {
    /// What to act on and show: what the layer held, if there is one
    msg: Message,
    /// What to print before it
    mark: String,
    /// It came outside a layer that is set up with the contact
    outside: bool,
}

/// Open a message's extra layer, if it has one. With a layer, only what is
/// inside it counts: the text, picture, answer and reaction beside it are
/// dropped, also when it does not open.
fn through_layer(node: &Node, contact: &Contact, msg: &Message) -> Layered {
    let within = |text: String, m, re, rx| Message { text, m, re, rx, ..msg.clone() };
    match (&msg.x, &contact.extra) {
        (Some(x), _) => match open_extra(node, contact, msg.seq, x) {
            Ok((inner, note)) => Layered {
                // What is asked for inside the layer is taken as if it had
                // been asked for outside it
                msg: Message {
                    d: inner.d.or(msg.d),
                    p: inner.p.clone().or_else(|| msg.p.clone()),
                    r: inner.r.clone().or_else(|| msg.r.clone()),
                    ..within(inner.text, inner.m, inner.re, inner.rx)
                },
                mark: format!("[extra: {note}] "),
                outside: false,
            },
            Err(e) => Layered {
                msg: within(String::new(), None, None, None),
                mark: format!("[this message cannot be read: {e}] "),
                outside: false,
            },
        },
        (None, Some(_)) => Layered {
            msg: msg.clone(),
            mark: "[NOT protected by the extra encryption] ".to_owned(),
            outside: true,
        },
        (None, None) => Layered { msg: msg.clone(), mark: String::new(), outside: false },
    }
}

/// What a message is that is not taken when it comes outside the extra
/// layer set up with the contact, as the documents say: a call message and
/// a reaction. Both act without their text being shown, so that the mark
/// which says "not protected" would have nothing to stand before.
fn not_taken_outside(msg: &Message) -> Option<&'static str> {
    if msg.text.starts_with(CALL_PREFIX) {
        Some("a call message")
    } else if msg.rx.is_some() {
        Some("a reaction")
    } else {
        None
    }
}

/// Whether this is a call's identifier: 128 random bits in hex.
fn is_call_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit())
}

/// A picture or file held outside the message, encrypted with a key of its own.
#[derive(Serialize, Deserialize, Clone, Debug)]
struct Media {
    /// Kind: "img" for a picture, "file" for any other file
    t: String,
    /// For a file: its name, as the sender gave it
    #[serde(default, skip_serializing_if = "Option::is_none")]
    f: Option<String>,
    /// Where to fetch the encrypted blob
    u: String,
    /// Key and nonce it is encrypted with, base64
    k: String,
    n: String,
    /// Size once decrypted
    #[serde(default)]
    s: u64,
    /// For a picture kept in DHT records: how many values it is cut into
    #[serde(default, skip_serializing_if = "is_zero")]
    c: u16,
}

fn is_zero(n: &u16) -> bool {
    *n == 0
}

/// Start of the address of a picture kept in DHT records, not on a server;
/// the records' keys follow, separated by commas.
const IN_DHT: &str = "veilid:";
/// Most subkeys one of a picture's records has: 32 values of 32 KB fill a
/// record, and a larger picture continues in the next one.
const MEDIA_CHUNKS: usize = 32;
const MEDIA_CHUNK: usize = 32_768 - VALUE_OVERHEAD;

/// Largest picture sent or fetched, before encryption.
const MAX_MEDIA: u64 = 8 * 1024 * 1024;

/// Keep an encrypted picture in DHT records of its own, cut into values:
/// one record per megabyte or so. Slow, but it needs no server. Returns the
/// records' keys and the number of values.
async fn dht_put(rc: &RoutingContext, body: &[u8]) -> AnyResult<(Vec<String>, u16)> {
    let chunks: Vec<Vec<u8>> = body.chunks(MEDIA_CHUNK).map(<[u8]>::to_vec).collect();
    let mut keys = Vec::new();
    for record in chunks.chunks(MEDIA_CHUNKS) {
        let desc = rc
            .create_dht_record(CRYPTO_KIND_VLD0, DHTSchema::dflt(record.len() as u16)?, None)
            .await?;
        let key = desc.key();
        for (batch, group) in record.chunks(FETCH_BATCH).enumerate() {
            let mut jobs = Vec::new();
            for (i, chunk) in group.iter().enumerate() {
                let (rc, key, chunk) = (rc.clone(), key.clone(), chunk.clone());
                let subkey = (batch * FETCH_BATCH + i) as ValueSubkey;
                jobs.push(tokio::spawn(async move {
                    retry("store picture", || async {
                        rc.set_dht_value(key.clone(), subkey, chunk.clone(), None).await
                    })
                    .await
                    .map(|_| ())
                }));
            }
            for job in jobs {
                job.await??;
            }
        }
        // A write can succeed locally and reach the network later: wait for
        // that, or a reader could find parts missing
        let flushed = rc.flush_dht_record(key.clone(), Some(Duration::from_secs(120))).await?;
        rc.close_dht_record(key.clone()).await?;
        if !flushed {
            return Err("the network did not take every part of the picture".into());
        }
        keys.push(key.to_string());
    }
    Ok((keys, chunks.len() as u16))
}

/// Read back a picture kept in DHT records. The records are the sender's
/// to name: each is opened as someone else's, which refuses a record of
/// ours, and only a record that was opened here is closed again.
async fn dht_get(node: &Node, keys: &str, count: u16) -> AnyResult<Vec<u8>> {
    let rc = &node.rc;
    let keys: Vec<&str> = keys.split(',').collect();
    let count = count as usize;
    if count == 0
        || count > MAX_MEDIA as usize / MEDIA_CHUNK + 1
        || keys.len() != count.div_ceil(MEDIA_CHUNKS)
    {
        return Err("unexpected number of parts".into());
    }
    let mut body = Vec::new();
    for (r, key) in keys.iter().enumerate() {
        let parts = (count - r * MEDIA_CHUNKS).min(MEDIA_CHUNKS);
        let key = record_key(key)?;
        let opened_here = node.open_theirs(&key).await?;
        let mut jobs = Vec::new();
        for subkey in 0..parts as ValueSubkey {
            let (rc, key) = (rc.clone(), key.clone());
            jobs.push(tokio::spawn(async move {
                retry("read picture", || async {
                    rc.get_dht_value(key.clone(), subkey, true).await
                })
                .await
            }));
        }
        let mut missing = None;
        let mut failed = None;
        for (i, job) in jobs.into_iter().enumerate() {
            match job.await {
                Ok(Ok(Some(value))) => body.extend_from_slice(value.data()),
                Ok(Ok(None)) => missing = missing.or(Some(i)),
                Ok(Err(e)) => failed = failed.or(Some(e.to_string())),
                Err(e) => failed = failed.or(Some(e.to_string())),
            }
        }
        if opened_here {
            node.close_theirs(&key).await;
        }
        if let Some(e) = failed {
            return Err(e.into());
        }
        if let Some(i) = missing {
            return Err(format!(
                "part {} of {count} is not on the network",
                r * MEDIA_CHUNKS + i + 1
            )
            .into());
        }
    }
    Ok(body)
}

/// Encrypt a file with a fresh key and leave it with the private relay, or
/// without one, or if it fails, in the DHT.
async fn upload_picture(
    node: &Node,
    relay: Option<&RelayConf>,
    path: &std::path::Path,
) -> AnyResult<Media> {
    let plain = std::fs::read(path)?;
    if plain.len() as u64 > MAX_MEDIA {
        return Err("larger than 8 MiB".into());
    }
    let b64 = &data_encoding::BASE64;
    let (body, k, n) = {
        let crypto = node.api.crypto()?;
        let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
        let key = cs.random_shared_secret();
        let nonce = cs.random_nonce();
        let body = cs.encrypt_aead(&plain, &nonce, &key, None)?;
        (body, b64.encode(key.value().as_ref()), b64.encode(nonce.as_ref()))
    };
    let mut held = None;
    if let Some(relay) = relay.filter(|r| r.state == "on") {
        match relay_put(relay, body.clone()).await {
            Ok(address) => {
                status(format!("left with the private relay: {} bytes", body.len()));
                held = Some((address, 0));
            }
            Err(e) => status(format!("{e}; sending over Veilid instead")),
        }
    }
    let (u, c) = match held {
        Some(h) => h,
        None => {
            let started = Instant::now();
            let (keys, count) = dht_put(&node.rc, &body).await?;
            status(format!(
                "stored in the DHT: {} bytes in {count} parts, {:.1}s",
                body.len(),
                started.elapsed().as_secs_f32()
            ));
            (format!("{IN_DHT}{}", keys.join(",")), count)
        }
    };
    Ok(Media { t: "img".into(), f: None, u, k, n, s: plain.len() as u64, c })
}

/// Fetch and decrypt a picture into the profile's media directory; returns
/// where it was saved.
async fn fetch_picture(node: &Node, m: &Media, relay: Option<&RelayConf>) -> AnyResult<PathBuf> {
    let body = if let Some(key) = m.u.strip_prefix(IN_DHT) {
        dht_get(node, key, m.c).await?
    } else if let Some(id) = m.u.strip_prefix(IN_RELAY) {
        let relay = relay
            .filter(|r| r.state == "on")
            .ok_or("it is held by a private relay that is no longer set up")?;
        if id.len() != 32 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err("not a relay address".into());
        }
        let (status, out) = relay_call(
            "GET",
            format!("{}/b/{id}", relay.base()?),
            relay.secret.clone(),
            None,
            None,
        )
        .await?;
        if status != 200 {
            return Err(format!("the relay answered {status}").into());
        }
        out
    } else {
        // Nothing else is ever fetched, an address on some server least of
        // all: the sender of a message does not choose where we connect
        return Err("unknown kind of address".into());
    };
    let b64 = &data_encoding::BASE64;
    let crypto = node.api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let key =
        SharedSecret::new(CRYPTO_KIND_VLD0, BareSharedSecret::new(&b64.decode(m.k.as_bytes())?));
    let nonce = Nonce::new(&b64.decode(m.n.as_bytes())?);
    let plain = cs.decrypt_aead(&body, &nonce, &key, None)?;
    let ext = match plain.as_slice() {
        [0xff, 0xd8, ..] => "jpg",
        [0x89, b'P', b'N', b'G', ..] => "png",
        [b'G', b'I', b'F', ..] => "gif",
        [b'R', b'I', b'F', b'F', ..] => "webp",
        _ => "bin",
    };
    // A file keeps its name, after ours and stripped of anything that could
    // place it elsewhere
    let given = match (m.t.as_str(), &m.f) {
        ("file", Some(given)) => Some(given.as_str()),
        _ => None,
    };
    save_received(&node.media_dir, &plain, ext, given)
}

/// Keep what a contact sent as a new file in `dir`, readable by its owner
/// only. The name is ours: random, so that nothing the sender chose decides
/// which file is written, and a file that is there is never written over.
/// A file sent under a name keeps it after ours, reduced by `safe_name`.
fn save_received(
    dir: &std::path::Path,
    plain: &[u8],
    ext: &str,
    given: Option<&str>,
) -> AnyResult<PathBuf> {
    use std::io::Write;
    private_dir(dir)?;
    for _ in 0..8 {
        let mut raw = [0u8; 8];
        getrandom::getrandom(&mut raw).map_err(|e| e.to_string())?;
        let ours = data_encoding::HEXLOWER.encode(&raw);
        let path = dir.join(match given {
            Some(given) => format!("{ours}-{}", safe_name(given)),
            None => format!("{ours}.{ext}"),
        });
        let mut options = std::fs::OpenOptions::new();
        // Only ever a new file: not one that is there, nor where a link points
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        match options.open(&path) {
            Ok(mut file) => {
                file.write_all(plain)?;
                return Ok(path);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(format!("{}: {e}", path.display()).into()),
        }
    }
    Err("no free name was found for what was received".into())
}

/// What to print for a message: its text, and for a picture where it was saved.
/// A file name from the other side, reduced to what cannot leave a directory.
fn safe_name(given: &str) -> String {
    let last = given.rsplit(['/', '\\']).next().unwrap_or("");
    let clean: String = last
        .chars()
        .filter(|c| !c.is_control())
        .map(|c| if c.is_alphanumeric() || "._- ()".contains(c) { c } else { '_' })
        .take(100)
        .collect();
    let clean = clean.trim_start_matches('.').trim().to_owned();
    if clean.is_empty() {
        "file".to_owned()
    } else {
        clean
    }
}

/// The host of an `http://` or `https://` address, for showing only: cut
/// out of the text and reduced to what a host name is made of. Before
/// relays, a picture's address could be one on a server of the sender's
/// choosing. This client connects to no such address.
fn server_host(address: &str) -> Option<String> {
    let lower = address.to_ascii_lowercase();
    let rest = lower.strip_prefix("https://").or_else(|| lower.strip_prefix("http://"))?;
    let authority = rest.split(['/', '?', '#', '\\']).next().unwrap_or("");
    let host = authority.rsplit('@').next().unwrap_or("");
    let host: String = host
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || ".-:[]".contains(c) { c } else { '?' })
        .take(80)
        .collect();
    Some(if host.is_empty() { "?".to_owned() } else { host })
}

/// Whether a character is a pictograph: from the blocks emoji are in, and
/// neither a letter, a number nor a space.
fn is_pictograph(c: char) -> bool {
    let block = matches!(
        c as u32,
        0xA9 | 0xAE
            | 0x203C
            | 0x2049
            | 0x2122
            | 0x2190..=0x21FF
            | 0x2300..=0x23FF
            | 0x25A0..=0x27BF
            | 0x2900..=0x297F
            | 0x2B00..=0x2BFF
            | 0x3030
            | 0x303D
            | 0x3297
            | 0x3299
            | 0x1F000..=0x1FAFF
    );
    block && !c.is_alphabetic() && !c.is_numeric() && !c.is_whitespace()
}

/// Whether a reaction is one: emoji and nothing else, sixteen characters
/// at most. Pictographs, with the joiner and the variation selectors that
/// build one emoji out of several, and a key cap on a digit, `#` or `*`.
/// No letter, no digit of its own, no space of any kind and no other
/// character that changes how text is laid out: a reaction is printed in a
/// line of this program's, and is not a second place to write text.
fn is_reaction(text: &str) -> bool {
    let chars: Vec<char> = text.chars().take(17).collect();
    if chars.len() > 16 {
        return false;
    }
    let (mut at, mut pictographs) = (0, 0);
    while let Some(&c) = chars.get(at) {
        if matches!(c, '0'..='9' | '#' | '*') {
            // The key, the selector that may follow it, the cap
            let cap = if chars.get(at + 1) == Some(&'\u{fe0f}') { at + 2 } else { at + 1 };
            if chars.get(cap) != Some(&'\u{20e3}') {
                return false;
            }
            at = cap;
            pictographs += 1;
        } else if is_pictograph(c) {
            pictographs += 1;
        } else if !matches!(c, '\u{200d}' | '\u{fe0e}' | '\u{fe0f}') || pictographs == 0 {
            return false;
        }
        at += 1;
    }
    pictographs > 0
}

/// Whether there is nothing to print: a deletion request, which is
/// announced, or a message sent in place of one that could not be protected.
fn silent(msg: &Message, from: &str) -> bool {
    if let Some(card) = &msg.p {
        status(format!(
            "{from} calls themselves “{}”{}",
            short_name(&card.n),
            if card.m.is_some() { " and has a picture" } else { "" }
        ));
        return true;
    }
    if let Some(seq) = msg.d {
        status(format!("{from} deleted their message #{seq}"));
        return true;
    }
    if let Some(rx) = &msg.rx {
        // Only said: this client keeps no history to put it on
        let emoji = rx["e"].as_str().unwrap_or("");
        let seq = rx["s"].as_u64().unwrap_or(0);
        status(if emoji.is_empty() {
            format!("{from} took back their reaction to message #{seq}")
        } else if is_reaction(emoji) {
            format!("{from} reacted {emoji} to message #{seq}")
        } else {
            // A reaction is not a second place to write text
            format!("{from} reacted to message #{seq} with what is not an emoji: not shown")
        });
        return true;
    }
    msg.r.is_some()
        || (msg.text.is_empty() && msg.m.is_none() && msg.x.is_none() && msg.g.is_none())
}

fn shown(node: &Node, msg: &Message, relay: Option<&RelayConf>) -> String {
    // An answer says which message it answers, by number
    let answers = match msg.re.as_ref().and_then(|re| re["s"].as_u64()) {
        Some(seq) => format!("[answers #{seq}] "),
        None => String::new(),
    };
    let Some(m) = &msg.m else {
        return format!("{answers}{}", msg.text);
    };
    let what = if m.t == "file" { "file" } else { "picture" };
    let picture = if let Some(host) = server_host(&m.u) {
        format!("[{what} held by the server {host}: not fetched, this client connects to no server a message names]")
    } else {
        // Called from code that is not async: wait here for the fetch
        let fetched = tokio::task::block_in_place(|| {
            tokio::runtime::Handle::current().block_on(fetch_picture(node, m, relay))
        });
        match fetched {
            Ok(path) => format!("[{what} saved to {}]", path.display()),
            Err(e) => format!("[{what} could not be fetched: {e}]"),
        }
    };
    if msg.text.is_empty() {
        format!("{answers}{picture}")
    } else {
        format!("{answers}{picture} {}", msg.text)
    }
}

/// One line of `from`, without its end: a secret that was kept off the
/// command line.
fn secret_line(mut from: impl std::io::BufRead, what: &str) -> AnyResult<String> {
    use std::io::{BufRead, Read};
    let mut line = String::new();
    // A line, not all there is: another secret may follow it
    (&mut from).take(64 * 1024).read_line(&mut line)?;
    let line = line.trim_end_matches(['\n', '\r']);
    if line.is_empty() {
        return Err(format!("{what}: nothing was given on standard input").into());
    }
    Ok(line.to_owned())
}

/// A secret as it was given: itself, or `-` (or nothing at all, where that
/// is allowed) for a line of standard input. The arguments of a running
/// command can be read by every user of the machine; its input and its
/// environment cannot.
fn secret(given: Option<&str>, what: &str) -> AnyResult<String> {
    use std::io::{IsTerminal, Write};
    match given {
        Some(text) if text != "-" => Ok(text.to_owned()),
        _ => {
            let stdin = std::io::stdin();
            if stdin.is_terminal() {
                eprint!("{what} (it is shown as you type): ");
                let _ = std::io::stderr().flush();
            }
            secret_line(stdin.lock(), what)
        }
    }
}

/// The record that a key names, in any spelling Veilid parses and with or
/// without the record's encryption key.
fn record_of(key: &str) -> Option<OpaqueRecordKey> {
    let key = RecordKey::from_str(key).ok()?;
    // Veilid parses nothing at all as a key too, of no bytes
    (key.ref_value().ref_key().len() == 32).then(|| key.opaque())
}

/// Whether two record key strings name the same record.
fn same_record(a: &str, b: &str) -> bool {
    record_of(a).is_some_and(|record| Some(record) == record_of(b))
}

impl Profile {
    /// Every record we write to: our conversations, our head records in
    /// groups, and the extra records of both.
    fn own_records(&self) -> impl Iterator<Item = &str> {
        fn pages(spill: &Spill) -> impl Iterator<Item = &str> {
            spill.pages.values().map(|page| page.key.as_str())
        }
        let contacts = self
            .contacts
            .values()
            .flat_map(|c| std::iter::once(c.record.as_str()).chain(pages(&c.spill)));
        let groups = self
            .groups
            .values()
            .flat_map(|g| std::iter::once(g.head.as_str()).chain(pages(&g.spill)));
        contacts.chain(groups)
    }

    /// Whether a key names a record we write to.
    fn is_ours(&self, key: &RecordKey) -> bool {
        let record = key.opaque();
        self.own_records().any(|own| record_of(own).as_ref() == Some(&record))
    }
}

/// Check the head record a contact gives when they join a group or follow
/// its move, before the creator lists it for every member: it has to be a
/// record key, and neither a record of ours nor one that the group has or
/// had for someone, which it would otherwise replace in the list.
fn joining_head(profile: &Profile, group: &Group, head: &str) -> AnyResult<()> {
    let key = record_key(head).map_err(|_| "it names no record")?;
    if profile.is_ours(&key) {
        return Err("it names a record of ours".into());
    }
    let mut known = group
        .members
        .keys()
        .chain(group.old.keys())
        .chain(group.removed.iter())
        .chain([&group.head, &group.admin]);
    if known.any(|other| same_record(other, head)) {
        return Err("it names a record that someone in the group has, or had".into());
    }
    Ok(())
}

/// Whether this is a key for a group: 32 bytes in base64.
fn is_group_key(key: &str) -> bool {
    data_encoding::BASE64.decode(key.as_bytes()).is_ok_and(|raw| raw.len() == 32)
}

/// Whether the conversation `id`, with the contact we call `name`, is the
/// one with the creator of a group we joined. Only its creator moves a
/// group, and the new key a move carries is worth what the conversation
/// that brought it is: any other member knows the group's id as well.
fn from_creator(group: &Group, id: &str, name: &str) -> bool {
    if group.admin == group.head {
        return false;
    }
    match &group.via {
        Some(via) => via == id,
        // Joined before the conversation was kept: the creator's entry was
        // made by us, under the name of the contact who invited us
        None => group.members.get(&group.admin).is_some_and(|creator| creator.name == name),
    }
}

/// Check what a move says before anything is read or made for it: the
/// creator's new record has to be one nobody in the group has or had, and
/// no record of ours; a group with a key moves to a key.
fn check_move(profile: &Profile, group: &Group, ctl: &GroupCtl) -> AnyResult<()> {
    joining_head(profile, group, &ctl.admin)?;
    match &ctl.key {
        Some(key) if is_group_key(key) => Ok(()),
        Some(_) => Err("its key is not a group's key".into()),
        None if group.key.is_some() => Err("it has no key, and the group has one".into()),
        None => Ok(()),
    }
}

/// Whether this can be the id of a conversation or a group: both clients
/// make them of 12 random bytes in base64url.
fn is_id(text: &str) -> bool {
    (1..=64).contains(&text.len())
        && text.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// A name for the command line made from one a peer chose: its letters and
/// digits, with `-` for what is between them, so that it can be typed, or
/// copied from what this program prints, without meaning anything to a
/// shell or to this program.
fn handle(given: &str) -> String {
    let mut out = String::new();
    for c in given.chars() {
        if c.is_alphanumeric() || c == '_' || (c == '.' && !out.is_empty()) {
            out.push(c);
        } else if !out.is_empty() && !out.ends_with('-') {
            out.push('-');
        }
        if out.chars().count() >= MAX_NAME {
            break;
        }
    }
    let out = out.trim_end_matches(['-', '.']);
    if out.is_empty() {
        "group".to_owned()
    } else {
        out.to_owned()
    }
}

/// Check an invitation to a group, and make of it what is kept until the
/// user answers: the group's id, the creator's record, the size of the
/// records and the key are each what they have to be, or it is refused.
fn check_invite(profile: &Profile, ctl: &GroupCtl) -> AnyResult<GroupInvite> {
    if !is_id(&ctl.gid) {
        return Err("it names no group".into());
    }
    let slots = match ctl.slots {
        0 => GROUP_SLOTS,
        n if SLOTS.contains(&n) => n,
        n => return Err(format!("it asks for records of {n} parts").into()),
    };
    let admin = record_key(&ctl.admin).map_err(|_| "its creator's record is not a record")?;
    if profile.is_ours(&admin) {
        return Err("it names a record of ours as its creator's".into());
    }
    if ctl.key.as_deref().is_some_and(|key| !is_group_key(key)) {
        return Err("its key is not a group's key".into());
    }
    let title = short_name(&ctl.name);
    Ok(GroupInvite {
        gid: ctl.gid.clone(),
        name: handle(&title),
        title,
        admin: ctl.admin.clone(),
        slots,
        key: ctl.key.clone(),
    })
}

/// Keep an invitation among those waiting from one contact. Some with the
/// name it goes by if it is new, None if it was there already; an error
/// if the contact has as many waiting as are kept.
fn keep_invite(held: &mut Vec<GroupInvite>, mut invite: GroupInvite) -> AnyResult<Option<String>> {
    if let Some(known) = held.iter_mut().find(|known| known.gid == invite.gid) {
        // Said again: what was said last holds, under the name it has
        invite.name = known.name.clone();
        *known = invite;
        return Ok(None);
    }
    if held.len() >= MAX_INVITES {
        return Err(format!("{MAX_INVITES} invitations of theirs wait for your answer").into());
    }
    let taken = |name: &str| held.iter().any(|known| known.name == name);
    if taken(&invite.name) {
        let wanted = invite.name.clone();
        invite.name = (2..).map(|i| format!("{wanted}-{i}")).find(|n| !taken(n)).unwrap();
    }
    held.push(invite.clone());
    Ok(Some(invite.name))
}

/// How to answer an invitation, for a line that tells of one.
fn how_to_answer(contact: &str, invite: &GroupInvite) -> String {
    format!(
        "to join: kast group-join {contact} {name}   to decline: kast group-decline {contact} {name}",
        name = invite.name
    )
}

/// Messages per page: a record's subkeys minus the header.
fn per_page(slots: u16) -> u64 {
    slots as u64 - 1
}

fn page_of(seq: u64, slots: u16) -> u64 {
    (seq - 1) / per_page(slots)
}

/// Subkey of a message within its page, counted from the page's first subkey.
fn page_slot(seq: u64, slots: u16) -> ValueSubkey {
    (1 + (seq - 1) % per_page(slots)) as ValueSubkey
}

fn header_slot(side: u8, slots: u16) -> ValueSubkey {
    side as ValueSubkey * slots as ValueSubkey
}

/// Replace a file that holds secret keys, readable by its owner only.
fn write_private(path: &std::path::Path, bytes: &[u8]) -> AnyResult<()> {
    use std::io::Write;
    let tmp = path.with_extension("json.tmp");
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(&tmp)?;
    #[cfg(unix)]
    {
        // The mode above only applies to a file that did not exist
        use std::os::unix::fs::PermissionsExt;
        file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
    }
    file.write_all(bytes)?;
    file.sync_all()?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

/// Where a profile is kept.
fn profile_dir(cli: &Cli) -> PathBuf {
    cli.data_dir.join(&cli.profile)
}

/// Read a profile. One that is not there yet is empty; one that is there
/// and cannot be read is an error, not an empty profile to write over it.
fn load_profile(dir: &std::path::Path) -> AnyResult<Profile> {
    let path = dir.join("profile.json");
    match std::fs::read(&path) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)
            .map_err(|e| format!("the profile at {} cannot be read: {e}", path.display()))?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Profile::default()),
        Err(e) => Err(format!("the profile at {} cannot be read: {e}", path.display()).into()),
    }
}

/// Take the profile for this process alone, for as long as what is returned
/// lives. A command that changes the profile reads all of it, and later
/// writes all of it: two of them at once would each undo what the other
/// wrote, without a word. Taken before the profile is read.
fn lock_profile(dir: &std::path::Path) -> AnyResult<std::fs::File> {
    let path = dir.join("profile.lock");
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let file = options
        .open(&path)
        .map_err(|e| format!("the profile in {} cannot be locked: {e}", dir.display()))?;
    match file.try_lock() {
        Ok(()) => Ok(file),
        Err(std::fs::TryLockError::WouldBlock) => Err(format!(
            "another kast command is using the profile in {}: wait until it has ended, or end it, and try again",
            dir.display()
        )
        .into()),
        Err(std::fs::TryLockError::Error(e)) => {
            Err(format!("the profile in {} cannot be locked: {e}", dir.display()).into())
        }
    }
}

/// Create a profile's directory, closed to other users, and with it every
/// directory above it that is not there yet: the one that holds all
/// profiles too, whose listing gives away their names. A directory that
/// exists already, above the profile's own, is left as its owner made it.
fn private_dir(dir: &std::path::Path) -> AnyResult<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

fn no_count(n: &u64) -> bool {
    *n == 0
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// Print an invite as a QR code for the phone app to scan. Drawn for a dark
/// terminal: filled blocks are the code's light modules.
fn print_qr(code: &str) {
    use qrcode::render::unicode::Dense1x2;
    if let Ok(qr) = qrcode::QrCode::new(code.as_bytes()) {
        let image =
            qr.render::<Dense1x2>().dark_color(Dense1x2::Light).light_color(Dense1x2::Dark).build();
        eprintln!("{image}");
    }
}

/// Whether a character can change what a terminal shows beyond its own
/// place in the line: the control characters (C0 with escape, tab and the
/// line breaks, DEL, and C1 with its one-character form of an escape
/// sequence), the line and paragraph separators, and the characters that
/// set the direction of the text around them.
fn draws(c: char) -> bool {
    c.is_control()
        || matches!(c, '\u{2028}' | '\u{2029}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
}

/// Make text that someone else chose safe to print: every character that
/// `draws` is replaced by its number, written out. A message, a name, an
/// address or an error can then neither start a new line that looks like
/// one of ours, nor move the cursor, nor wipe or reorder what stands
/// before it on its own line, such as the mark of an unprotected message.
fn clean(text: &str) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        if !draws(c) {
            out.push(c);
            continue;
        }
        // Writing to a String does not fail
        let _ = match c as u32 {
            n if n < 0x100 => write!(out, "\\x{n:02x}"),
            n => write!(out, "\\u{{{n:04x}}}"),
        };
    }
    out
}

/// Print a line of our own on standard output. Whatever a peer chose in it
/// is shown as text, never acted on by the terminal.
fn say(line: impl AsRef<str>) {
    println!("{}", clean(line.as_ref()));
}

/// Print a line about what the client is doing, on standard error.
fn status(msg: impl AsRef<str>) {
    eprintln!("[kast] {}", clean(msg.as_ref()));
}

/// The start of what a server answered, for an error message.
fn brief(body: &[u8]) -> String {
    String::from_utf8_lossy(body).trim().chars().take(120).collect()
}

/// Retry an operation while Veilid reports the network is not ready yet.
async fn retry<R, F: std::future::Future<Output = VeilidAPIResult<R>>>(
    what: &str,
    f: impl Fn() -> F,
) -> VeilidAPIResult<R> {
    let mut attempts = 0;
    loop {
        match f().await {
            Err(VeilidAPIError::TryAgain { .. }) | Err(VeilidAPIError::Timeout)
                if attempts < 60 =>
            {
                if attempts == 0 {
                    status(format!("{what}: network not ready, retrying"));
                }
                attempts += 1;
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
            other => return other,
        }
    }
}

/// How this process holds a record open.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Held {
    /// With our keypair for it: we write to it
    Ours,
    /// Without one, to read what someone else wrote
    Theirs,
}

struct Node {
    api: VeilidAPI,
    rc: RoutingContext,
    updates: mpsc::UnboundedReceiver<VeilidUpdate>,
    profile_path: PathBuf,
    profile: Profile,
    /// Where received pictures are saved
    media_dir: PathBuf,
    /// The records this process has open, and how. They are told apart by
    /// the record itself: one record has several keys as text, with and
    /// without its encryption key
    opened: std::sync::Mutex<std::collections::HashMap<OpaqueRecordKey, Held>>,
    /// What `once` has said already
    said: std::sync::Mutex<HashSet<String>>,
    /// Keeps the profile ours alone until this process ends
    _lock: std::fs::File,
    /// The keys of shared-secret layers worked out so far, by conversation
    /// and secret
    psk: std::sync::Mutex<std::collections::HashMap<(String, String), SharedSecret>>,
}

impl Node {
    /// Start a node on the profile, which `lock` holds for this process.
    async fn start(cli: &Cli, lock: std::fs::File) -> AnyResult<Self> {
        let dir = profile_dir(cli);
        let profile_path = dir.join("profile.json");
        let profile = load_profile(&dir)?;

        let config = VeilidConfig {
            program_name: "kast".into(),
            namespace: cli.profile.clone(),
            protected_store: VeilidConfigProtectedStore {
                // Keys are kept in files readable only by their owner, not in the
                // OS keychain: a command-line client may run without one
                always_use_insecure_storage: true,
                directory: dir.join("protected_store").to_string_lossy().to_string(),
                ..Default::default()
            },
            table_store: VeilidConfigTableStore {
                directory: dir.join("table_store").to_string_lossy().to_string(),
                ..Default::default()
            },
            ..Default::default()
        };

        VeilidTracing::stderr().try_apply_default_env()?;

        let (tx, updates) = mpsc::unbounded_channel();
        let callback: UpdateCallback = Arc::new(move |update| {
            let _ = tx.send(update);
        });

        let started = Instant::now();
        let api = Box::pin(api_startup(callback, config)).await?;
        api.attach().await?;
        status("attaching to the Veilid network...");
        let condition = VeilidStateAttachmentCondition {
            opt_min_state: Some(AttachmentState::AttachedWeak),
            opt_public_internet_ready: Some(true),
            ..Default::default()
        };
        let state = api
            .wait_for_attachment_condition(Some(condition), Some(Duration::from_secs(180)))
            .await?;
        status(format!("attached in {:.1}s ({:?})", started.elapsed().as_secs_f32(), state.state));

        let rc = api.routing_context()?;
        let media_dir = dir.join("media");
        Ok(Self {
            api,
            rc,
            updates,
            profile_path,
            profile,
            media_dir,
            opened: Default::default(),
            said: Default::default(),
            _lock: lock,
            psk: Default::default(),
        })
    }

    /// Say something the first time only: a fault that stays is found again
    /// at every round, twenty seconds apart.
    fn once(&self, line: String) {
        let mut said = self.said.lock().unwrap();
        if said.len() > 500 {
            said.clear();
        }
        if said.insert(line.clone()) {
            status(line);
        }
    }

    fn save(&self) -> AnyResult<()> {
        write_private(&self.profile_path, &serde_json::to_vec_pretty(&self.profile)?)
    }

    async fn write_header(
        &self,
        key: &RecordKey,
        contact: &Contact,
        route: Option<&[u8]>,
    ) -> AnyResult<()> {
        let (side, slots) = (contact.side, contact.slots);
        let own = KeyPair::from_str(&contact.identity)?;
        let mut header = Header {
            v: 6,
            next: contact.next_seq,
            route: route.map(|b| data_encoding::BASE64.encode(b)),
            id: own.key().to_string(),
            ack: contact.seen.floor,
            main: contact.spill.main,
            pages: contact.spill.pages.iter().map(|(p, r)| (*p, r.key.clone())).collect(),
            c: Some(next_header_count()),
            p: contact.peer_identity.clone().filter(|_| contact.own()),
            se: contact.keys.epoch(),
            so: contact.keys.offer.as_ref().map(|ours| ours.offer.clone()),
            sa: contact.keys.answer.clone(),
            ..Default::default()
        };
        // Signed with the identity key: the record's writer key is not
        // enough to say this, and the invitee's is in the invite code
        let crypto = self.api.crypto()?;
        let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
        let sign = |header: &mut Header| -> AnyResult<Vec<u8>> {
            let text = header_signed_text(&contact.id, side, header, contact.own());
            let sig = cs.sign(&own.key(), &own.secret(), text.as_bytes())?;
            header.sig = Some(data_encoding::BASE64.encode(sig.value().as_ref()));
            Ok(serde_json::to_vec(header)?)
        };
        let mut bytes = sign(&mut header)?;
        if bytes.len() > max_header(slots, contact.own()) {
            // Better reachable through the DHT only than not at all
            status("route too large to publish; the contact will use the DHT");
            header.route = None;
            bytes = sign(&mut header)?;
        }
        retry("publish header", || async {
            self.rc.set_dht_value(key.clone(), contact.base(side), bytes.clone(), None).await
        })
        .await?;
        Ok(())
    }

    /// Whether a key names a record we write to: one the profile holds our
    /// keypair for, or one that is open here for writing.
    fn is_ours(&self, key: &RecordKey) -> bool {
        self.opened.lock().unwrap().get(&key.opaque()) == Some(&Held::Ours)
            || self.profile.is_ours(key)
    }

    /// Note a record that was created here, which leaves it open for writing.
    fn created(&self, key: &RecordKey) {
        self.opened.lock().unwrap().insert(key.opaque(), Held::Ours);
    }

    /// Open one of our own records for writing, unless it is open already.
    /// The key comes from our profile, never from a peer.
    async fn open_ours(&self, key: &str, writer: KeyPair) -> AnyResult<()> {
        let record = RecordKey::from_str(key)?;
        if self.opened.lock().unwrap().get(&record.opaque()) == Some(&Held::Ours) {
            return Ok(());
        }
        let _ = retry("open record", || async {
            self.rc.open_dht_record(record.clone(), Some(writer.clone()), None).await
        })
        .await?;
        self.created(&record);
        Ok(())
    }

    /// Open a record that is someone else's with a keypair that writes a
    /// part of it: the inviter's record, where the invited side announces
    /// itself.
    async fn open_with(&self, key: &RecordKey, writer: KeyPair) -> AnyResult<()> {
        if self.is_ours(key) {
            return Err("it names a record of our own as someone else's".into());
        }
        if self.opened.lock().unwrap().contains_key(&key.opaque()) {
            return Ok(());
        }
        let _ = retry("open record", || async {
            self.rc.open_dht_record(key.clone(), Some(writer.clone()), None).await
        })
        .await?;
        self.opened.lock().unwrap().insert(key.opaque(), Held::Theirs);
        Ok(())
    }

    /// Open a record that someone else named, to read it: a member's head,
    /// an extra page of a peer's outbox, a part of a picture. Returns
    /// whether it was opened now.
    ///
    /// Veilid opens a record that is open already by replacing its writer
    /// and its encryption key where it stands. So a key that names a
    /// record we write to is refused, or whoever named it could take our
    /// keypair off our own conversation or head record; and a record that
    /// is open for reading is left as it is.
    async fn open_theirs(&self, key: &RecordKey) -> AnyResult<bool> {
        if self.is_ours(key) {
            return Err("it names a record of our own as someone else's".into());
        }
        if self.opened.lock().unwrap().contains_key(&key.opaque()) {
            return Ok(false);
        }
        let _ = retry("open record", || async {
            self.rc.open_dht_record(key.clone(), None, None).await
        })
        .await?;
        self.opened.lock().unwrap().insert(key.opaque(), Held::Theirs);
        Ok(true)
    }

    /// Close a record that `open_theirs` opened just now. Never one of ours.
    async fn close_theirs(&self, key: &RecordKey) {
        let theirs = {
            let mut opened = self.opened.lock().unwrap();
            let theirs = opened.get(&key.opaque()) == Some(&Held::Theirs);
            if theirs {
                opened.remove(&key.opaque());
            }
            theirs
        };
        if theirs {
            let _ = self.rc.close_dht_record(key.clone()).await;
        }
    }

    /// Close every record this process opened.
    async fn close_opened(&self) {
        let records: Vec<OpaqueRecordKey> =
            self.opened.lock().unwrap().drain().map(|(record, _)| record).collect();
        for record in records {
            let _ = self.rc.close_dht_record(RecordKey::from_opaque(record, None)).await;
        }
    }

    /// Forget an extra record of ours that nobody needs any more.
    async fn drop_record(&self, key: &str) {
        if let Ok(record) = RecordKey::from_str(key) {
            self.opened.lock().unwrap().remove(&record.opaque());
            let _ = self.rc.close_dht_record(record.clone()).await;
            let _ = self.rc.delete_dht_record(record).await;
        }
    }

    /// Decide where message `seq` of an outbox goes, given that its readers have
    /// confirmed everything up to `acked`. Returns the extra record to write to,
    /// opened for writing, or None for the main record's ring.
    async fn place(
        &self,
        spill: &mut Spill,
        seq: u64,
        slots: u16,
        acked: u64,
    ) -> AnyResult<Option<RecordKey>> {
        let per = per_page(slots);
        let page = page_of(seq, slots);
        let done: Vec<u64> =
            spill.pages.keys().copied().filter(|p| (p + 1) * per <= acked).collect();
        for p in done {
            if let Some(rec) = spill.pages.remove(&p) {
                self.drop_record(&rec.key).await;
            }
        }
        if spill.main.is_none() {
            spill.main = Some(page);
        }
        if spill.main == Some(page) {
            return Ok(None);
        }
        if let Some(rec) = spill.pages.get(&page) {
            self.open_ours(&rec.key, KeyPair::from_str(&rec.owner)?).await?;
            return Ok(Some(RecordKey::from_str(&rec.key)?));
        }
        if acked >= page * per {
            // Everything before this page has been read: reuse the ring
            spill.main = Some(page);
            return Ok(None);
        }
        while spill.pages.len() >= MAX_PAGES {
            if let Some((p, rec)) = spill.pages.pop_first() {
                status(format!("giving up unread page {p}: too many are waiting"));
                self.drop_record(&rec.key).await;
            }
        }
        let desc =
            self.rc.create_dht_record(CRYPTO_KIND_VLD0, DHTSchema::dflt(slots)?, None).await?;
        let owner = desc.owner_keypair().ok_or("new record has no owner keypair")?;
        let key = desc.key().to_string();
        self.created(&desc.key());
        spill.pages.insert(page, PageRec { key, owner: owner.to_string() });
        status(format!("unread messages fill the ring; page {page} goes to an extra record"));
        Ok(Some(desc.key()))
    }

    /// Fetch messages of an outbox whose main record is `main`, with its header
    /// at subkey `base`: numbers the header says its writer still keeps, as
    /// `PeerHeader::wanted` gives them. Results come back in the order asked.
    async fn fetch(
        &self,
        main: &RecordKey,
        base: ValueSubkey,
        slots: u16,
        header: &PeerHeader,
        wanted: &[u64],
    ) -> AnyResult<Vec<Option<ValueData>>> {
        let mut jobs = Vec::new();
        for &seq in wanted {
            let (key, subkey) = match header.page_record(seq, slots) {
                None => (main.clone(), base + page_slot(seq, slots)),
                Some(key) => {
                    self.open_theirs(key).await?;
                    (key.clone(), page_slot(seq, slots))
                }
            };
            let rc = self.rc.clone();
            jobs.push(tokio::spawn(async move {
                retry("read message", || async {
                    rc.get_dht_value(key.clone(), subkey, true).await
                })
                .await
            }));
        }
        let mut out = Vec::new();
        for job in jobs {
            out.push(job.await??);
        }
        Ok(out)
    }

    async fn write_group_header(&self, key: &RecordKey, group: &Group) -> AnyResult<()> {
        self.write_group_header_with(key, group, None).await
    }

    async fn write_group_header_with(
        &self,
        key: &RecordKey,
        group: &Group,
        moved: Option<String>,
    ) -> AnyResult<()> {
        // Who is in the group and what it is called: for members only
        let mut private = HeaderPrivate {
            members: if group.admin == group.head {
                group
                    .members
                    .iter()
                    .map(|(h, m)| MemberEntry { h: h.clone(), n: m.name.clone(), w: m.was.clone() })
                    .collect()
            } else {
                Vec::new()
            },
            name: Some(group.title.clone()),
            removed: group.removed.clone(),
            moved,
            // Whoever was sent its secret can divide it once they read this
            ep: Some(EpochSaid { e: group.keys.newest(), w: group.keys.writers() })
                .filter(|ep| group.admin == group.head && ep.e > 0),
            hc: None,
            hd: None,
        };
        let mut header = Header {
            v: 3,
            next: group.next_seq,
            main: group.spill.main,
            pages: group.spill.pages.iter().map(|(p, r)| (*p, r.key.clone())).collect(),
            acks: group.members.iter().map(|(h, m)| (h.clone(), m.seen.floor)).collect(),
            first: (group.first > 1).then_some(group.first),
            ..Default::default()
        };
        // What only a member can seal says what the open part has to be: a
        // relay that writes for us has no group key to say otherwise
        let count = next_header_count();
        let crypto = self.api.crypto()?;
        let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
        let digest = cs.generate_hash(group_header_text(&group.head, count, &header).as_bytes());
        private.hc = Some(count);
        private.hd = Some(data_encoding::BASE64.encode(digest.value().as_ref()));
        header.x = Some(group_seal(&self.api, group, &serde_json::to_vec(&private)?)?);
        let bytes = serde_json::to_vec(&header)?;
        if bytes.len() > max_value_single(group.slots) {
            return Err("the group has too many members for its header".into());
        }
        retry("publish group header", || async {
            self.rc.set_dht_value(key.clone(), 0, bytes.clone(), None).await
        })
        .await?;
        Ok(())
    }

    /// Create a head record for a group and publish its first header.
    async fn new_head(&self, slots: u16) -> AnyResult<(String, String)> {
        let desc =
            self.rc.create_dht_record(CRYPTO_KIND_VLD0, DHTSchema::dflt(slots)?, None).await?;
        let owner = desc.owner_keypair().ok_or("new record has no owner keypair")?;
        self.created(&desc.key());
        Ok((desc.key().to_string(), owner.to_string()))
    }

    fn free_name(&self, wanted: &str) -> String {
        let taken =
            |n: &str| self.profile.contacts.contains_key(n) || self.profile.groups.contains_key(n);
        if !taken(wanted) {
            return wanted.to_owned();
        }
        (2..).map(|i| format!("{wanted}-{i}")).find(|n| !taken(n)).unwrap()
    }

    /// Creator: change the keys of a group's messages. Who has to be told is
    /// noted in the group: see `tell_owed`.
    async fn new_epoch(&mut self, name: &str) -> AnyResult<()> {
        let mut group = self.profile.groups.get(name).cloned().ok_or("there is no such group")?;
        group.make_epoch(&self.profile.contacts)?;
        self.profile.groups.insert(name.to_owned(), group.clone());
        self.save()?;
        self.open_ours(&group.head, KeyPair::from_str(&group.head_owner)?).await?;
        let key = RecordKey::from_str(&group.head)?;
        self.write_group_header(&key, &group).await?;
        self.flush(&key, "group").await;
        status(format!("new keys for group {name}"));
        Ok(())
    }

    /// Creator: take a member out and move the group to new records, which
    /// the one taken out never learns. Returns the contacts to tell.
    async fn rotate_group(&mut self, name: &str, who: &str) -> AnyResult<Vec<String>> {
        let mut group = self
            .profile
            .groups
            .get(name)
            .cloned()
            .ok_or_else(|| format!("no group named {name}"))?;
        if group.admin != group.head {
            return Err("only the group's creator can remove members".into());
        }
        let gone = group
            .members
            .iter()
            .chain(group.old.iter())
            .find(|(_, m)| m.name == who)
            .map(|(h, _)| h.clone())
            .ok_or_else(|| format!("{who} is not in {name}"))?;
        group.members.remove(&gone);
        group.old.remove(&gone);
        group.removed.push(gone);
        let (new_head, new_owner) = self.new_head(group.slots).await?;
        // The old record says who was removed and proves where the group went
        self.open_ours(&group.head, KeyPair::from_str(&group.head_owner)?).await?;
        let old_key = RecordKey::from_str(&group.head)?;
        self.write_group_header_with(&old_key, &group, Some(move_proof(&new_head))).await?;
        self.flush(&old_key, "group").await;
        let members = std::mem::take(&mut group.members);
        group.old.extend(members);
        group.moving.clear();
        let mut told = Vec::new();
        for (head, member) in &group.old {
            match self.profile.contacts.get(&member.name) {
                Some(contact) => {
                    group.moving.insert(contact.id.clone(), head_tag(head));
                    told.push(member.name.clone());
                }
                None => status(format!("{} could not be told: invite them again", member.name)),
            }
        }
        group.removed.clear();
        group.admin = new_head.clone();
        group.head = new_head.clone();
        group.head_owner = new_owner;
        group.first = group.next_seq;
        group.spill = Spill::default();
        group.rekey(new_group_key(&self.api)?);
        for owed in &mut group.keys.owed {
            if let Some(contact) = self.profile.contacts.get(who) {
                owed.to.remove(&contact.id);
            }
        }
        group.keys.owed.retain(|owed| !owed.to.is_empty());
        group.keys.stop_writing();
        group.make_epoch(&self.profile.contacts)?;
        let key = RecordKey::from_str(&new_head)?;
        self.write_group_header(&key, &group).await?;
        self.flush(&key, "group").await;
        self.profile.groups.insert(name.to_owned(), group);
        self.save()?;
        Ok(told)
    }

    async fn create_group(&mut self, name: &str) -> AnyResult<()> {
        self.check_new_name(name)?;
        let (head, head_owner) = self.new_head(GROUP_SLOTS).await?;
        let gid = data_encoding::BASE64URL_NOPAD
            .encode(&Crypto::generate_keypair(CRYPTO_KIND_VLD0)?.key().value()[..12]);
        let mut group = Group {
            gid,
            title: name.to_owned(),
            admin: head.clone(),
            head: head.clone(),
            head_owner,
            slots: GROUP_SLOTS,
            next_seq: 1,
            spill: Spill::default(),
            members: BTreeMap::new(),
            invited: BTreeMap::new(),
            old: BTreeMap::new(),
            moving: BTreeMap::new(),
            removed: Vec::new(),
            first: 1,
            key: Some(new_group_key(&self.api)?),
            old_keys: Vec::new(),
            keys: GroupKeys::default(),
            own_was: None,
            kind: GROUP_KIND,
            via: None,
        };
        group.make_epoch(&self.profile.contacts)?;
        let key = RecordKey::from_str(&head)?;
        self.write_group_header(&key, &group).await?;
        self.flush(&key, "group").await;
        self.profile.groups.insert(name.to_owned(), group);
        self.save()
    }

    /// Wait until queued writes to a record have reached the network.
    async fn flush(&self, key: &RecordKey, what: &str) {
        let started = Instant::now();
        match self.rc.flush_dht_record(key.clone(), Some(Duration::from_secs(60))).await {
            Ok(true) => {
                let ms = started.elapsed().as_millis();
                if ms > 50 {
                    status(format!("{what} confirmed on the network after {ms} ms"));
                }
            }
            Ok(false) => status(format!("{what} NOT confirmed on the network within 60s")),
            Err(e) => status(format!("{what} flush failed: {e}")),
        }
    }

    fn check_new_name(&self, name: &str) -> AnyResult<()> {
        if self.profile.contacts.contains_key(name) || self.profile.groups.contains_key(name) {
            return Err(format!("you already have a contact or group named {name}").into());
        }
        Ok(())
    }

    /// Create a conversation record and return the invite code for the contact.
    async fn invite(&mut self, name: &str) -> AnyResult<String> {
        self.check_new_name(name)?;
        let member = Crypto::generate_keypair(CRYPTO_KIND_VLD0)?;
        let member_id = self.api.generate_member_id(&member.key())?;
        // Testing aid: a small ring fills, and spills into extra records, quickly
        let slots: u16 = std::env::var("KAST_SIDE_SUBKEYS")
            .ok()
            .and_then(|v| v.parse().ok())
            .filter(|n| SLOTS.contains(n))
            .unwrap_or(SIDE_SUBKEYS);
        // The key in the code writes one subkey: where the invited side
        // says who it is and which record of its own it writes to
        let schema = DHTSchema::smpl(
            slots,
            vec![DHTSchemaSMPLMember { m_key: member_id.value(), m_cnt: 1 }],
        )?;
        let secret = {
            let crypto = self.api.crypto()?;
            crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?.random_bytes(32)
        };
        let desc = self.rc.create_dht_record(CRYPTO_KIND_VLD0, schema, None).await?;
        let owner = desc.owner_keypair().ok_or("new record has no owner keypair")?;
        let id = data_encoding::BASE64URL_NOPAD
            .encode(&Crypto::generate_keypair(CRYPTO_KIND_VLD0)?.key().value()[..12]);
        let contact = Contact {
            id: id.clone(),
            record: desc.key().to_string(),
            writer: owner.to_string(),
            side: 0,
            identity: Crypto::generate_keypair(CRYPTO_KIND_VLD0)?.to_string(),
            peer_identity: None,
            next_seq: 1,
            seen: Seen::default(),
            slots,
            spill: Spill::default(),
            acked: Seen::default(),
            peer_header_count: 0,
            proto: 2,
            peer_record: None,
            hello_writer: None,
            invite_secret: Some(data_encoding::BASE64.encode(&secret)),
            joined: false,
            invite_taken: false,
            extra: None,
            relay: None,
            relay_asked: None,
            invites: Vec::new(),
            keys: Keys::new(&self.api)?,
        };
        let invite = Invite {
            v: INVITE_KIND,
            id,
            k: contact.record.clone(),
            hw: Some(member.to_string()),
            n: slots,
            s: contact.invite_secret.clone(),
            i: Some(KeyPair::from_str(&contact.identity)?.key().to_string()),
        };
        self.profile.contacts.insert(name.to_owned(), contact.clone());
        self.save()?;

        let started = Instant::now();
        self.write_header(&desc.key(), &contact, None).await?;
        self.flush(&desc.key(), "conversation").await;
        status(format!("conversation published in {:.1}s", started.elapsed().as_secs_f32()));
        self.rc.close_dht_record(desc.key()).await?;
        Ok(data_encoding::BASE64URL_NOPAD.encode(&serde_json::to_vec(&invite)?))
    }

    /// Join the conversation an invite code describes.
    async fn accept(&mut self, name: &str, code: &str) -> AnyResult<()> {
        self.check_new_name(name)?;
        let (invite, key, writer) = check_code(&self.profile, code)?;
        if self.is_ours(&key) {
            return Err("the invite names a record you already write to".into());
        }
        let member = self.api.generate_member_id(&writer.key())?.value();
        let opened = retry("open conversation", || async {
            self.rc.open_dht_record(key.clone(), Some(writer.clone()), None).await
        })
        .await?;
        // Open with a key of ours, but the inviter's record
        self.opened.lock().unwrap().insert(key.opaque(), Held::Theirs);
        let done = self.join_own(name, invite, &key, &member, opened.ref_schema()).await;
        self.close_opened().await;
        done
    }

    /// The rest of `accept`, with the inviter's record open: we write to a record of our own. The inviter's
    /// identity key is in the code, so nothing the network hands us stands
    /// in for it.
    async fn join_own(
        &mut self,
        name: &str,
        invite: Invite,
        theirs: &RecordKey,
        member: &BareMemberId,
        schema: &DHTSchema,
    ) -> AnyResult<()> {
        check_layout(schema, member, invite.n)?;
        let stored = retry("read inviter header", || async {
            self.rc.get_dht_value(theirs.clone(), 0, true).await
        })
        .await?
        .ok_or("the invite is not on the network yet; try again shortly")?;
        let useless = |e: Box<dyn std::error::Error + Send + Sync>| {
            format!("the inviter's side of the conversation cannot be used: {e}")
        };
        // Said first: a header that names somebody has more in it that
        // would not fit a conversation nobody has joined
        if header_pinned(stored.data()).map_err(useless)?.is_some() {
            return Err("this invite was already used: ask for a new one".into());
        }
        let expect = Expect { slots: invite.n, sent: 0, group: None };
        let header = peer_header(&self.api, stored.data(), &expect, None).map_err(useless)?;
        let inviter = invite.i.clone().ok_or("the invite names nobody")?;
        if header.id != inviter {
            return Err("the inviter's side of the conversation is not the inviter's".into());
        }
        let offer = header.offer.clone().ok_or("the inviter offers no keys to begin with")?;
        let peer_header_count =
            check_signature(&self.api, stored.data(), &invite.id, 0, &header.id, 0, true)
                .map_err(useless)?;
        let desc =
            self.rc.create_dht_record(CRYPTO_KIND_VLD0, DHTSchema::dflt(invite.n)?, None).await?;
        let owner = desc.owner_keypair().ok_or("new record has no owner keypair")?;
        self.created(&desc.key());
        let mut contact = Contact {
            id: invite.id,
            record: desc.key().to_string(),
            writer: owner.to_string(),
            side: 1,
            identity: Crypto::generate_keypair(CRYPTO_KIND_VLD0)?.to_string(),
            peer_identity: Some(inviter),
            next_seq: 1,
            seen: Seen::default(),
            slots: invite.n,
            spill: Spill::default(),
            acked: Seen::default(),
            peer_header_count,
            proto: 2,
            peer_record: Some(invite.k),
            hello_writer: invite.hw,
            invite_secret: invite.s,
            joined: false,
            invite_taken: false,
            extra: None,
            relay: None,
            relay_asked: None,
            invites: Vec::new(),
            keys: Keys::new(&self.api)?,
        };
        // From here on we can write: they follow once they read our header
        contact.start_session(&self.api, &offer, header.epoch)?;
        self.profile.contacts.insert(name.to_owned(), contact.clone());
        self.save()?;
        // Our header first: the announcement names a record that has one
        self.write_header(&desc.key(), &contact, None).await?;
        self.say_hello(&contact, theirs).await?;
        self.flush(&desc.key(), "conversation").await;
        self.flush(theirs, "announcement").await;
        Ok(())
    }

    /// The invited side: write our announcement into the inviter's record,
    /// which is open with the invite's key to write with.
    async fn say_hello(&self, contact: &Contact, theirs: &RecordKey) -> AnyResult<()> {
        let hello = make_hello(&self.api, contact)?;
        retry("announce", || async {
            self.rc
                .set_dht_value(theirs.clone(), contact.slots as ValueSubkey, hello.clone(), None)
                .await
        })
        .await?;
        status("announced to the inviter");
        Ok(())
    }

    async fn shutdown(self) {
        self.api.shutdown().await;
    }
}

/// An open conversation with one contact.
struct Chat {
    node: Node,
    name: String,
    contact: Contact,
    key: RecordKey,
    /// The record the contact's side is read from: ours too, unless each
    /// side has a record of its own; none while the invited side has not
    /// announced its record
    in_key: Option<RecordKey>,
    /// Our private route; its blob is published in our header
    own_route: Option<RouteBlob>,
    /// The peer's route as last read from their header
    peer_route: Option<(String, RouteId)>,
    /// The read confirmation last published in our header
    ack_sent: u64,
    /// Group invitations and replies received but not handled yet
    pending_ctl: Vec<GroupCtl>,
    /// Calls that rang here and are still to be declined
    pending_calls: Vec<String>,
    /// Our profile, waiting to go out with the next message
    pending_profile: Option<ProfileCard>,
    /// A word about the private relay, waiting to go out likewise
    pending_relay: Option<RelayCtl>,
    /// How the last round failed, if it did
    sync_error: Option<String>,
}

impl Chat {
    async fn open(node: Node, name: &str) -> AnyResult<Self> {
        let records = Self::records(&node, name).await?;
        Ok(Self::with(node, name, records))
    }

    /// Check a contact and open the records of the conversation: ours, and
    /// the one we read if there is one.
    async fn records(
        node: &Node,
        name: &str,
    ) -> AnyResult<(Contact, RecordKey, Option<RecordKey>)> {
        let contact = node
            .profile
            .contacts
            .get(name)
            .cloned()
            .ok_or_else(|| format!("no contact named {name}"))?;
        if !SLOTS.contains(&contact.slots) || contact.next_seq == 0 || contact.side > 1 {
            return Err(format!(
                "the conversation with {name} is not usable as it is stored; ask for a new invite"
            )
            .into());
        }
        if contact.keys.offer.is_none() {
            return Err(format!(
                "the conversation with {name} was made by an earlier version of Kast: \
                 start again with a new invite"
            )
            .into());
        }
        let mut contact = contact;
        contact.seen.trim();
        settle_relay(&mut contact);
        // Nobody can have read more than we sent, whatever an earlier
        // version took from the contact's header
        contact.acked.floor = contact.acked.floor.min(contact.next_seq - 1);
        let key = RecordKey::from_str(&contact.record)?;
        node.open_ours(&contact.record, KeyPair::from_str(&contact.writer)?).await?;
        let in_key = if !contact.own() {
            Some(key.clone())
        } else if let Some(theirs) = &contact.peer_record {
            let theirs = RecordKey::from_str(theirs)?;
            match &contact.hello_writer {
                // The inviter's record, which we announce ourselves in
                Some(writer) => node.open_with(&theirs, KeyPair::from_str(writer)?).await?,
                None => {
                    node.open_theirs(&theirs).await?;
                }
            }
            Some(theirs)
        } else {
            None
        };
        Ok((contact, key, in_key))
    }

    fn with(
        node: Node,
        name: &str,
        (contact, key, in_key): (Contact, RecordKey, Option<RecordKey>),
    ) -> Self {
        let ack_sent = contact.seen.floor;
        Self {
            node,
            name: name.to_owned(),
            contact,
            key,
            in_key,
            own_route: None,
            peer_route: None,
            ack_sent,
            pending_ctl: Vec::new(),
            pending_calls: Vec::new(),
            pending_profile: None,
            pending_relay: None,
            sync_error: None,
        }
    }

    fn print_safety_code(&self) {
        if let Ok(Some(code)) = safety_code(&self.node.api, &self.contact) {
            status(format!("safety code with {}: {code}", self.name));
        }
    }

    fn peer_side(&self) -> u8 {
        1 - self.contact.side
    }

    fn save(&mut self) -> AnyResult<()> {
        self.node.profile.contacts.insert(self.name.clone(), self.contact.clone());
        self.node.save()
    }

    async fn write_header(&mut self) -> AnyResult<()> {
        let route = self.own_route.as_ref().map(|r| r.blob.as_slice());
        self.node.write_header(&self.key, &self.contact, route).await?;
        self.ack_sent = self.contact.seen.floor;
        Ok(())
    }

    /// Tell the peer how far we have read, if that changed.
    async fn publish_ack(&mut self) -> AnyResult<()> {
        if self.contact.seen.floor != self.ack_sent {
            self.write_header().await?;
        }
        Ok(())
    }

    async fn process_ctl(&mut self) -> AnyResult<()> {
        // This client has no microphone side: a call is declined, so that the
        // caller's phone stops ringing at once
        for id in std::mem::take(&mut self.pending_calls) {
            let answer = serde_json::json!({ "t": "decline", "id": id });
            if let Err(e) = self.send(&format!("{CALL_PREFIX}{answer}")).await {
                status(format!("call not declined: {e}"));
            }
        }
        let mut wanted = BTreeSet::new();
        for ctl in std::mem::take(&mut self.pending_ctl) {
            let done = match ctl.t.as_str() {
                "epoch" => self.take_epoch(&ctl),
                "want" => {
                    // Asked for more than once, it is still one new epoch
                    wanted.extend(self.wants_keys(&ctl));
                    Ok(())
                }
                "join" => self.admit(ctl).await,
                "move" => self.follow_move(ctl).await,
                _ => Ok(()),
            };
            if let Err(e) = done {
                status(format!("group message not handled: {e}"));
            }
        }
        for name in wanted {
            status(format!("{} asks for new keys for group {name}", self.name));
            self.node.new_epoch(&name).await?;
        }
        self.pay_owed().await
    }

    /// The creator of a group sent the secret of an epoch.
    fn take_epoch(&mut self, ctl: &GroupCtl) -> AnyResult<()> {
        let found = self.node.profile.groups.iter_mut();
        let Some((name, group)) =
            found.into_iter().find(|(_, g)| g.gid == ctl.gid && g.admin != g.head)
        else {
            return Ok(());
        };
        if !from_creator(group, &self.contact.id, &self.name) {
            return Err(format!("keys for {name} did not come from its creator").into());
        }
        let epoch = ctl.e.filter(|e| (1..=MAX_HEADER_COUNT).contains(e)).ok_or("no epoch")?;
        let raw = data_encoding::BASE64.decode(ctl.s.as_deref().unwrap_or("").as_bytes())?;
        let secret = raw.try_into().map_err(|_| "the secret of an epoch is not one")?;
        if group.keys.take(epoch, secret) {
            status(format!("new keys for group {name} arrived"));
            self.node.save()?;
        }
        Ok(())
    }

    /// The group of ours that the contact, a member of it, asks for keys of.
    fn wants_keys(&self, ctl: &GroupCtl) -> Option<String> {
        let mut groups = self.node.profile.groups.iter();
        let (name, group) = groups.find(|(_, g)| g.gid == ctl.gid && g.admin == g.head)?;
        let mut members = group.members.values().chain(group.old.values());
        members.any(|m| m.name == self.name && !m.left).then(|| name.clone())
    }

    /// Creator: send this contact the secrets of epochs they have still to
    /// get, in every group.
    async fn pay_owed(&mut self) -> AnyResult<()> {
        if self.contact.keys.sessions.is_empty() {
            return Ok(());
        }
        let id = self.contact.id.clone();
        let mut due = Vec::new();
        for (name, group) in &self.node.profile.groups {
            for owed in group.keys.owed.iter().filter(|o| o.to.contains(&id)) {
                due.push((name.clone(), group.gid.clone(), owed.e, owed.s.clone()));
            }
        }
        for (name, gid, epoch, secret) in due {
            let ctl = GroupCtl {
                t: "epoch".into(),
                gid,
                e: Some(epoch),
                s: Some(secret),
                ..Default::default()
            };
            self.send_msg("", Some(ctl), None).await?;
            if let Some(group) = self.node.profile.groups.get_mut(&name) {
                for owed in group.keys.owed.iter_mut().filter(|o| o.e == epoch) {
                    owed.to.remove(&id);
                }
                group.keys.owed.retain(|o| !o.to.is_empty());
            }
            self.node.save()?;
        }
        Ok(())
    }

    /// The contact invites us to a group: kept for the user to answer, and
    /// nothing is made or sent for it until they do.
    fn take_invite(&mut self, ctl: &GroupCtl) {
        let from = self.name.clone();
        let invite = match check_invite(&self.node.profile, ctl) {
            Ok(invite) => invite,
            Err(e) => {
                status(format!("ignored an invitation to a group from {from}: {e}"));
                return;
            }
        };
        if self.node.profile.groups.values().any(|g| g.gid == invite.gid) {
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

    /// Join the group `wanted` that this contact invited us to, and tell
    /// them our head record.
    async fn join_group(&mut self, wanted: &str) -> AnyResult<()> {
        let Some(at) = self.contact.invites.iter().position(|i| i.name == wanted) else {
            return Err(format!(
                "{} has not invited you to a group named {wanted}; see: kast invitations",
                self.name
            )
            .into());
        };
        let invite = self.contact.invites[at].clone();
        let joined = self
            .node
            .profile
            .groups
            .iter()
            .find(|(_, g)| g.gid == invite.gid)
            .map(|(name, g)| (name.clone(), g.head.clone(), g.via.clone()));
        let (name, head) = match joined {
            // Joined before, and the answer may not have gone out: said again
            Some((name, head, via)) if via.as_deref() == Some(&self.contact.id) => (name, head),
            Some(_) => {
                self.contact.invites.remove(at);
                self.save()?;
                return Err("you are in this group already".into());
            }
            None => self.make_group(&invite).await?,
        };
        let reply = GroupCtl { t: "join".into(), gid: invite.gid, head, ..Default::default() };
        self.send_msg("", Some(reply), None).await?;
        // Kept until the creator has our answer, so that it can be given again
        self.contact.invites.retain(|i| i.name != wanted);
        self.save()?;
        status(format!(
            "joined the group \"{}\", invited by {}; it is here as: kast chat {name}",
            invite.title, self.name
        ));
        Ok(())
    }

    /// Make our part of a group we were invited to: our head record, and
    /// the group in the profile. Returns its name here and our head.
    async fn make_group(&mut self, invite: &GroupInvite) -> AnyResult<(String, String)> {
        // Checked when it arrived; what is ours may have changed since
        if self.node.profile.is_ours(&record_key(&invite.admin)?) {
            return Err("the invitation names a record of ours as the creator's".into());
        }
        if !SLOTS.contains(&invite.slots) {
            return Err("the invitation is not usable as it is stored".into());
        }
        let (head, head_owner) = self.node.new_head(invite.slots).await?;
        let mut members = BTreeMap::new();
        members
            .insert(invite.admin.clone(), Member { name: self.name.clone(), ..Default::default() });
        let group = Group {
            gid: invite.gid.clone(),
            title: invite.title.clone(),
            admin: invite.admin.clone(),
            head: head.clone(),
            head_owner,
            slots: invite.slots,
            next_seq: 1,
            spill: Spill::default(),
            members,
            invited: BTreeMap::new(),
            old: BTreeMap::new(),
            moving: BTreeMap::new(),
            removed: Vec::new(),
            first: 1,
            key: invite.key.clone(),
            old_keys: Vec::new(),
            keys: GroupKeys::default(),
            own_was: None,
            kind: GROUP_KIND,
            via: Some(self.contact.id.clone()),
        };
        let key = RecordKey::from_str(&head)?;
        self.node.write_group_header(&key, &group).await?;
        self.node.flush(&key, "group").await;
        let name = self.node.free_name(&invite.name);
        self.node.profile.groups.insert(name.clone(), group);
        self.save()?;
        Ok((name, head))
    }

    /// The creator moved the group to new records after someone left or was
    /// removed: check their old record confirms it, then follow.
    async fn follow_move(&mut self, ctl: GroupCtl) -> AnyResult<()> {
        let Some((gname, mut group)) = self
            .node
            .profile
            .groups
            .iter()
            .find(|(_, g)| g.gid == ctl.gid && g.admin != g.head)
            .map(|(n, g)| (n.clone(), g.clone()))
        else {
            return Ok(());
        };
        if same_record(&group.admin, &ctl.admin) {
            // Already followed
            return Ok(());
        }
        if !from_creator(&group, &self.contact.id, &self.name) {
            status(format!(
                "ignored what {} said about a move of group {gname}: only its creator moves it",
                self.name
            ));
            return Ok(());
        }
        check_move(&self.node.profile, &group, &ctl)
            .map_err(|e| format!("the move of group {gname} is not followed: {e}"))?;
        group.via = Some(self.contact.id.clone());
        let old_admin_key = record_key(&group.admin)?;
        self.node.open_theirs(&old_admin_key).await?;
        let rc = self.node.rc.clone();
        let value = retry("read creator header", || async {
            rc.get_dht_value(old_admin_key.clone(), 0, true).await
        })
        .await?
        .ok_or("the creator's record could not be read")?;
        let expect = Expect {
            slots: group.slots,
            sent: group.next_seq.saturating_sub(1),
            group: Some(&group.head),
        };
        let header =
            peer_header(&self.node.api, value.data(), &expect, Some((&group, &group.admin)))?
                .listed;
        if header.moved.as_deref() != Some(move_proof(&ctl.admin).as_str()) {
            return Err("the group's creator has not confirmed this move".into());
        }
        let (head, head_owner) = self.node.new_head(group.slots).await?;
        let old_own = std::mem::replace(&mut group.head, head.clone());
        group.head_owner = head_owner;
        let old_admin = std::mem::replace(&mut group.admin, ctl.admin.clone());
        let mut members = std::mem::take(&mut group.members);
        let admin_name =
            members.remove(&old_admin).map(|m| m.name).unwrap_or_else(|| self.name.clone());
        for gone in &header.removed {
            members.remove(gone);
            group.old.remove(gone);
        }
        group.old.extend(members);
        group.members.insert(ctl.admin.clone(), Member { name: admin_name, ..Default::default() });
        group.first = group.next_seq;
        group.spill = Spill::default();
        if let Some(next) = ctl.key.clone() {
            group.rekey(next);
        }
        // The keys that whoever left still has are not written with any more
        group.keys.stop_writing();
        group.own_was = Some(head_tag(&old_own));
        let key = RecordKey::from_str(&head)?;
        self.node.write_group_header(&key, &group).await?;
        self.node.flush(&key, "group").await;
        self.node.profile.groups.insert(gname.clone(), group);
        self.node.save()?;
        let reply = GroupCtl {
            t: "join".into(),
            gid: ctl.gid,
            head,
            was: head_tag(&old_own),
            ..Default::default()
        };
        self.send_msg("", Some(reply), None).await?;
        status(format!("group {gname} moved to new keys; followed"));
        Ok(())
    }

    /// Creator: add the contact, who accepted our invitation, to the group.
    async fn admit(&mut self, ctl: GroupCtl) -> AnyResult<()> {
        let conversation = self.contact.id.clone();
        let Some((name, group)) =
            self.node.profile.groups.iter().find(|(_, g)| g.gid == ctl.gid && g.admin == g.head)
        else {
            return Ok(());
        };
        if !group.invited.contains_key(&conversation) && !group.moving.contains_key(&conversation) {
            status("ignored a group reply from a contact who was not invited");
            return Ok(());
        }
        let (name, checked) = (name.clone(), group.clone());
        if let Err(e) = joining_head(&self.node.profile, &checked, &ctl.head) {
            // They stay invited: a reply that can be used may still come
            status(format!("ignored {}'s reply about group {name}: {e}", self.name));
            return Ok(());
        }
        let Some(group) = self.node.profile.groups.get_mut(&name) else { return Ok(()) };
        group.invited.remove(&conversation);
        let tag = group.moving.remove(&conversation);
        group.members.insert(
            ctl.head,
            Member { name: self.name.clone(), was: tag.clone(), ..Default::default() },
        );
        let group = group.clone();
        self.node.save()?;
        if tag.is_none() {
            // Keys they can read and write with from now on, and none of what
            // was said before
            self.node.new_epoch(&name).await?;
            status(format!("{} joined group {name}", self.name));
            return Ok(());
        }
        self.node.open_ours(&group.head, KeyPair::from_str(&group.head_owner)?).await?;
        let key = RecordKey::from_str(&group.head)?;
        self.node.write_group_header(&key, &group).await?;
        self.node.flush(&key, "group").await;
        status(format!("{} joined group {name}", self.name));
        Ok(())
    }

    /// Create a fresh private route and publish it so the peer can reach us directly.
    async fn publish_route(&mut self) -> AnyResult<()> {
        if let Some(old) = self.own_route.take() {
            let _ = self.node.api.release_private_route(old.route_id);
        }
        let started = Instant::now();
        let api = self.node.api.clone();
        let route = retry("create route", || async { api.new_private_route().await }).await?;
        self.own_route = Some(route);
        self.write_header().await?;
        status(format!("route published in {:.1}s", started.elapsed().as_secs_f32()));
        Ok(())
    }

    /// The contact said something about a private relay.
    fn take_relay(&mut self, ctl: &RelayCtl) {
        if let Some(line) = relay_heard(&mut self.contact, &self.name, ctl) {
            status(line);
        }
    }

    /// Propose, answer or stop a private relay with this contact.
    async fn relay(&mut self, action: &str, setup_key: &Option<String>) -> AnyResult<()> {
        let word = |t: &str, conf: Option<&RelayConf>| RelayCtl {
            t: t.into(),
            u: conf.map(|c| c.url.clone()),
            s: conf.map(|c| c.secret.clone()),
        };
        match action {
            "accept" | "decline" | "off" => {
                let (said, gone) = relay_answer(&mut self.contact, action)?;
                if let Some(base) = gone.as_ref().and_then(|conf| conf.base().ok()) {
                    // Best effort: the channel and what it holds go with it
                    let secret = gone.map(|conf| conf.secret).unwrap_or_default();
                    let _ = relay_call("DELETE", base, secret, None, None).await;
                }
                self.pending_relay = Some(word(said, None));
            }
            url => {
                let address = relay_address(url).ok_or(
                    "give the relay's address (http:// or https:// and its host, with no user \
                     name, ? or # in it), accept, decline or off",
                )?;
                settle_relay(&mut self.contact);
                if self.contact.relay_asked.is_some() {
                    return Err(format!(
                        "{} has proposed a relay: answer that first, with accept or decline",
                        self.name
                    )
                    .into());
                }
                if self.contact.relay.is_some() {
                    return Err(
                        "there is a relay with this contact already; stop it first, with off"
                            .into(),
                    );
                }
                let mut raw = [0u8; 32];
                getrandom::getrandom(&mut raw).map_err(|e| e.to_string())?;
                let conf = RelayConf {
                    url: address.url,
                    secret: data_encoding::HEXLOWER.encode(&raw),
                    state: "offered".into(),
                };
                let (status_code, out) =
                    relay_call("PUT", conf.base()?, conf.secret.clone(), setup_key.clone(), None)
                        .await?;
                if status_code != 201 && status_code != 200 {
                    return Err(format!(
                        "the relay did not open a channel ({status_code}: {})",
                        brief(&out)
                    )
                    .into());
                }
                self.pending_relay = Some(word("offer", Some(&conf)));
                self.contact.relay = Some(conf);
                status("channel opened on the relay; waiting for the contact to accept");
            }
        }
        self.save()?;
        self.send_full("", None, None, None).await
    }

    fn deliver(&mut self, msg: &Message, path: &str) -> AnyResult<()> {
        if msg.seq == 0 || msg.seq > MAX_SEQ {
            return Err(format!("a message numbered {} is not taken", msg.seq).into());
        }
        if self.contact.seen.contains(msg.seq) {
            return Ok(());
        }
        self.contact.seen.insert(msg.seq);
        self.contact.keys.tidy(self.contact.seen.floor);
        if let Some(ctl) = &msg.r {
            self.take_relay(ctl);
            return self.save();
        }
        let lag = now_ms().saturating_sub(msg.ts);
        match &msg.g {
            // Kept with the message's number, in one write of the profile
            Some(ctl) if ctl.t == "invite" => self.take_invite(ctl),
            Some(ctl) => self.pending_ctl.push(ctl.clone()),
            None => {
                // Open the extra layer, or say plainly that it is missing
                let Layered { msg, mark, outside } = through_layer(&self.node, &self.contact, msg);
                if let Some(ctl) = &msg.r {
                    // A word about the relay that came inside the layer
                    self.take_relay(ctl);
                    return self.save();
                }
                if let Some(what) = not_taken_outside(&msg).filter(|_| outside) {
                    self.node.once(format!(
                        "ignored {what} from {}: it was not protected by the extra encryption",
                        self.name
                    ));
                    return self.save();
                }
                if let Some(call) = msg.text.strip_prefix(CALL_PREFIX) {
                    // Calls are made with messages; they are not text to show
                    let call: serde_json::Value = serde_json::from_str(call).unwrap_or_default();
                    match (call["t"].as_str(), call["id"].as_str().filter(|id| is_call_id(id))) {
                        (Some("ring"), Some(id)) if lag < CALL_RINGS_MS => {
                            status(format!(
                                "{} is calling; this client cannot take calls, declining",
                                self.name
                            ));
                            self.pending_calls.push(id.to_owned());
                        }
                        (Some("ring"), Some(_)) => {
                            status(format!("missed a call from {}", self.name))
                        }
                        _ => {}
                    }
                } else if !silent(&msg, "the contact") {
                    let text = shown(&self.node, &msg, self.contact.relay.as_ref());
                    say(format!(
                        "< {mark}{text}    [#{} via {}, {} ms after sending]",
                        msg.seq, path, lag
                    ))
                }
            }
        }
        self.save()
    }

    /// Read the peer's outbox from the DHT: pick up their route and any messages we lack.
    async fn sync(&mut self) -> AnyResult<()> {
        let rc = self.node.rc.clone();
        if self.in_key.is_none() && !self.take_hello().await? {
            // The contact has not accepted the invite yet
            return Ok(());
        }
        let key = self.in_key.clone().ok_or("the contact's record is not known")?;
        let peer = self.peer_side();
        let slots = self.contact.slots;
        let base = self.contact.base(peer);
        let Some(value) =
            retry("read peer header", || async { rc.get_dht_value(key.clone(), base, true).await })
                .await?
        else {
            // The contact has not accepted the invite yet
            return Ok(());
        };
        // Nothing the header says is used before it has been checked
        let expect = Expect { slots, sent: self.contact.next_seq.saturating_sub(1), group: None };
        let header = peer_header(&self.node.api, value.data(), &expect, None)
            .map_err(|e| format!("the contact's side of the conversation is not read: {e}"))?;
        if self.contact.peer_identity.as_ref().is_some_and(|pinned| *pinned != header.id) {
            status("WARNING: the contact's identity changed; ignoring their side");
            return Ok(());
        }
        let count = check_signature(
            &self.node.api,
            value.data(),
            &self.contact.id,
            peer,
            &header.id,
            self.contact.peer_header_count,
            self.contact.own(),
        )
        .map_err(|e| format!("the contact's side of the conversation is not read: {e}"))?;
        if count > self.contact.peer_header_count {
            self.contact.peer_header_count = count;
            self.save()?;
        }
        match &self.contact.peer_identity {
            None => {
                status(format!("{} accepted the invite", self.name));
                self.contact.peer_identity = Some(header.id.clone());
                self.save()?;
                self.print_safety_code();
            }
            Some(pinned) if *pinned != header.id => {
                status("WARNING: the contact's identity changed; ignoring their side");
                return Ok(());
            }
            Some(_) => {}
        }
        if self.contact.own() && self.contact.side == 1 && !self.contact.joined {
            // Whom the inviter took for the other side: us, or whoever
            // used the invite code before us
            let ours = KeyPair::from_str(&self.contact.identity)?.key().to_string();
            match header_pinned(value.data())? {
                None => self.say_hello_again(&key).await?,
                Some(taken) if taken == ours => {
                    self.contact.joined = true;
                    self.save()?;
                }
                Some(_) => {
                    if !self.contact.invite_taken {
                        self.contact.invite_taken = true;
                        self.save()?;
                    }
                    return Err("WARNING: this invite was used by somebody else first; \
                                nothing sent here reaches the inviter: ask for a new invite"
                        .into());
                }
            }
        }

        match &header.route {
            Some((b64, blob)) if self.peer_route.as_ref().map(|(b, _)| b) != Some(b64) => {
                match self.node.api.import_remote_private_route(blob.clone()) {
                    Ok(id) => {
                        status("peer route found; direct delivery available");
                        self.peer_route = Some((b64.clone(), id));
                    }
                    Err(e) => status(format!("could not import peer route: {e}")),
                }
            }
            None => self.peer_route = None,
            _ => {}
        }

        self.contact.acked.raise(header.ack);
        if self.contact.agree_keys(&self.node.api, &header)? {
            status("new keys agreed on");
            self.save()?;
            self.write_header().await?;
        }
        if self.contact.keys.answer.is_some() && self.contact.keys.sessions.len() == 1 {
            // They have yet to follow into the session: nothing they wrote
            // so far can be read, and they write it again when they do
            return Ok(());
        }
        // Only what the contact still keeps is fetched; the rest is counted
        // as lost below, without going through the numbers one by one
        let wanted = header.wanted(&self.contact.seen, slots);
        // Fetch a batch at a time in parallel, but deliver in order
        for batch in wanted.chunks(FETCH_BATCH) {
            let fetched = self.node.fetch(&key, base, slots, &header, batch).await?;
            for (&seq, value) in batch.iter().zip(fetched) {
                self.take_stored(seq, value)?;
            }
        }
        let lost = header.settle(&mut self.contact.seen, slots);
        if lost > 0 {
            status(format!("{lost} older messages are no longer available"));
            self.contact.keys.tidy(self.contact.seen.floor);
            self.save()?;
        }
        self.publish_ack().await?;
        self.process_ctl().await?;
        Ok(())
    }

    /// Open one message read from the peer's side of the record and deliver it.
    fn take_stored(&mut self, seq: u64, value: Option<ValueData>) -> AnyResult<()> {
        let Some(value) = value else { return Ok(()) };
        let opened = match serde_json::from_slice::<Envelope>(value.data()) {
            // The slot can hold another message; a later sync will retry
            Ok(env) if env.q != seq || self.contact.seen.contains(seq) => return Ok(()),
            Ok(env) => unseal(&self.node.api, &mut self.contact, &env),
            Err(e) => Err(e.into()),
        };
        match opened {
            Ok(msg) => self.deliver(&msg, "dht")?,
            // They write it again once they follow into the session we started
            Err(_) if self.contact.keys.answer.is_some() => {}
            Err(e) => {
                // Counted as received: a message that can never be read must
                // not be fetched again for ever, nor hold back the ones after
                status(format!("unreadable message #{seq}: {e}"));
                self.contact.seen.insert(seq);
                self.contact.keys.tidy(self.contact.seen.floor);
                self.save()?;
            }
        }
        Ok(())
    }

    async fn send(&mut self, text: &str) -> AnyResult<()> {
        self.send_msg(text, None, None).await
    }

    async fn send_msg(
        &mut self,
        text: &str,
        g: Option<GroupCtl>,
        m: Option<Media>,
    ) -> AnyResult<()> {
        self.send_full(text, g, m, None).await
    }

    /// Ask the contact's client to remove our earlier message `target`.
    async fn unsend(&mut self, target: u64) -> AnyResult<()> {
        if target == 0 || target >= self.contact.next_seq {
            return Err(format!("you have not sent a message #{target}").into());
        }
        self.send_full("", None, None, Some(target)).await
    }

    /// Bring the conversation up to date for a group: see `visit`.
    async fn look(&mut self, want: Option<&str>) -> AnyResult<()> {
        self.sync().await?;
        self.process_ctl().await?;
        let Some(gid) = want else { return Ok(()) };
        let groups = &mut self.node.profile.groups;
        let Some(group) = groups.values_mut().find(|g| g.gid == gid) else { return Ok(()) };
        let keys = &mut group.keys;
        if !keys.behind() || keys.asked == Some(keys.told) {
            return Ok(());
        }
        keys.asked = Some(keys.told);
        let ctl = GroupCtl { t: "want".into(), gid: gid.to_owned(), ..Default::default() };
        self.send_msg("", Some(ctl), None).await?;
        self.node.save()
    }

    /// Forget the keys of this conversation, and start a session anew.
    async fn renew(&mut self) -> AnyResult<()> {
        if self.contact.peer_identity.is_none() {
            return Err("the contact has not accepted the invite yet".into());
        }
        self.catch_up_own().await?;
        self.contact.keys = Keys::new(&self.node.api)?;
        self.save()?;
        self.sync().await?;
        if self.contact.keys.sessions.is_empty() {
            return Err("the contact's keys cannot be read right now: try again later".into());
        }
        Ok(())
    }

    /// Go on from the number our messages had reached, as far as the network
    /// tells: an older copy of the profile does not know what was sent since.
    async fn catch_up_own(&mut self) -> AnyResult<()> {
        let mut found = Vec::new();
        let ours = self.key.clone();
        let theirs = self.in_key.clone().ok_or("the contact has not accepted the invite yet")?;
        for (key, side) in [(ours, self.contact.side), (theirs, self.peer_side())] {
            let subkey = self.contact.base(side);
            let stored = retry("read header", || async {
                self.node.rc.get_dht_value(key.clone(), subkey, true).await
            })
            .await?;
            let Some(stored) = stored else { continue };
            let id = if side == self.contact.side {
                KeyPair::from_str(&self.contact.identity)?.key().to_string()
            } else {
                self.contact.peer_identity.clone().ok_or("the contact is not known yet")?
            };
            // Only what its writer signed: others can write the record
            let (api, own) = (&self.node.api, self.contact.own());
            match check_signature(api, stored.data(), &self.contact.id, side, &id, 0, own) {
                Ok(_) => found.push((side, serde_json::from_slice::<Header>(stored.data())?)),
                Err(e) => status(format!("a header on the network is not used: {e}")),
            }
        }
        let had = self.contact.next_seq;
        for (side, header) in found {
            carry_on(&mut self.contact, side, &header);
        }
        if self.contact.next_seq > had {
            status(format!("carrying on from message #{}", self.contact.next_seq));
        }
        Ok(())
    }

    /// Tell the contact our name and, optionally, our picture.
    async fn send_profile(&mut self, name: &str, picture: Option<Media>) -> AnyResult<()> {
        self.pending_profile = Some(ProfileCard { n: name.to_owned(), m: picture });
        self.send_full("", None, None, None).await
    }

    async fn send_full(
        &mut self,
        text: &str,
        g: Option<GroupCtl>,
        m: Option<Media>,
        d: Option<u64>,
    ) -> AnyResult<()> {
        if text.len() > MAX_TEXT {
            return Err(format!("message longer than {MAX_TEXT} bytes").into());
        }
        let seq = self.contact.next_seq;
        // Invitations to groups stay outside the extra layer: they carry no
        // text, and the other side must be able to act on them
        let msg = match (&self.contact.extra, &g) {
            // Our profile travels like a request, outside the extra layer
            _ if self.pending_profile.is_some() => Message {
                seq,
                ts: now_ms(),
                text: String::new(),
                g: None,
                m: None,
                x: None,
                d: None,
                p: self.pending_profile.take(),
                r: None,
                re: None,
                rx: None,
            },
            _ if self.pending_relay.is_some() => Message {
                seq,
                ts: now_ms(),
                text: String::new(),
                g: None,
                m: None,
                x: None,
                d: None,
                p: None,
                r: self.pending_relay.take(),
                re: None,
                rx: None,
            },
            // A request to delete carries nothing to protect
            _ if d.is_some() => Message {
                seq,
                ts: now_ms(),
                text: String::new(),
                g: None,
                m: None,
                x: None,
                d,
                p: None,
                r: None,
                re: None,
                rx: None,
            },
            (Some(conf), None) => {
                let x = seal_extra(&self.node, &self.contact, conf, seq, text, m)?;
                Message {
                    seq,
                    ts: now_ms(),
                    text: String::new(),
                    g,
                    m: None,
                    x: Some(x),
                    d: None,
                    p: None,
                    r: None,
                    re: None,
                    rx: None,
                }
            }
            _ => Message {
                seq,
                ts: now_ms(),
                text: text.to_owned(),
                g,
                m,
                x: None,
                d: None,
                p: None,
                r: None,
                re: None,
                rx: None,
            },
        };
        // A deletion, a profile and a word about the relay go inside the
        // extra layer for a contact whose version reads them there, which
        // is one that signs its headers
        let asks = msg.d.is_some() || msg.p.is_some() || msg.r.is_some();
        let msg = match &self.contact.extra {
            Some(conf) if asks && msg.g.is_none() && self.contact.peer_header_count > 0 => {
                let inner = Inner {
                    c: self.contact.id.clone(),
                    seq,
                    text: String::new(),
                    m: None,
                    re: None,
                    rx: None,
                    d: msg.d,
                    p: msg.p.clone(),
                    r: msg.r.clone(),
                };
                match seal_inner(&self.node, &self.contact, conf, &inner) {
                    Ok(x) => Message { x: Some(x), d: None, p: None, r: None, ..msg },
                    Err(e) => {
                        // As before there was a way to: what it asks for is not lost
                        status(format!("#{seq} goes outside the extra encryption: {e}"));
                        msg
                    }
                }
            }
            _ => msg,
        };
        // On a copy, whose keys are taken over once the message is sure to go
        let mut sealing = self.contact.clone();
        let env = seal(&self.node.api, &mut sealing, seq, &serde_json::to_vec(&msg)?)?;
        let bytes = serde_json::to_vec(&env)?;
        let slots = self.contact.slots;
        if bytes.len() > max_value(slots) {
            return Err(format!(
                "message too long for this conversation by {} bytes",
                bytes.len() - max_value(slots)
            )
            .into());
        }
        let direct = serde_json::to_vec(&Direct { c: self.contact.id.clone(), e: env })?;
        let acked = self.contact.acked.floor;
        let extra = self.node.place(&mut self.contact.spill, seq, slots, acked).await?;
        self.contact.next_seq = seq + 1;
        self.contact.keys = sealing.keys;
        self.save()?;

        // Fast path: runs in the background so a dead route cannot delay the DHT write
        if let Some((_, route_id)) = self.peer_route.clone() {
            let rc = self.node.rc.clone();
            let payload = direct;
            tokio::spawn(async move {
                let started = Instant::now();
                match rc.app_call(Target::RouteId(route_id), payload).await {
                    // Not counted as read: the peer replies before it has saved
                    // the message, so only its header confirms that
                    // Their relay answers for a phone that is away
                    Ok(answer) if answer == b"held" => {
                        status(format!("#{seq} held by their relay"))
                    }
                    Ok(_) => status(format!(
                        "#{seq} acknowledged by peer over route in {} ms",
                        started.elapsed().as_millis()
                    )),
                    Err(e) => status(format!("#{seq} not delivered over route: {e}")),
                }
            });
        }

        // Reliable path: store in our outbox for the peer to fetch
        let started = Instant::now();
        let rc = self.node.rc.clone();
        let (key, subkey) = match extra {
            None => {
                (self.key.clone(), self.contact.base(self.contact.side) + page_slot(seq, slots))
            }
            Some(key) => (key, page_slot(seq, slots)),
        };
        retry("store message", || async {
            rc.set_dht_value(key.clone(), subkey, bytes.clone(), None).await
        })
        .await?;
        self.write_header().await?;
        if key != self.key {
            self.node.flush(&key, "message").await;
        }
        self.node.flush(&self.key, "message").await;
        status(format!("#{seq} stored in DHT in {} ms", started.elapsed().as_millis()));
        Ok(())
    }

    /// Say that a round failed: once, for as long as it fails the same way.
    fn said_sync(&mut self, done: AnyResult<()>) {
        let failed = done.err().map(|e| e.to_string());
        if let Some(e) = failed.as_ref().filter(|e| self.sync_error.as_ref() != Some(*e)) {
            status(format!("sync failed: {e}"));
        }
        self.sync_error = failed;
    }

    async fn handle_update(&mut self, update: VeilidUpdate) -> AnyResult<()> {
        match update {
            VeilidUpdate::AppCall(call) => {
                // Acknowledge first so the sender is not kept waiting
                let _ = self.node.api.app_call_reply(call.id(), b"ok".to_vec()).await;
                // Only asked whether this client is there; the answer said so
                let ping = serde_json::from_slice::<serde_json::Value>(call.message())
                    .is_ok_and(|v| v.get("ping").is_some());
                if ping {
                    return Ok(());
                }
                match serde_json::from_slice::<Direct>(call.message()) {
                    // Its number is the contact's to choose: one far from what
                    // was received is not kept from here
                    Ok(d) if d.c == self.contact.id && !self.contact.seen.near(d.e.q) => {
                        self.node.once(
                            "a message that came over a route is numbered far ahead of what \
                             was received: left for the read of the DHT"
                                .into(),
                        )
                    }
                    // Read from the DHT already
                    Ok(d) if d.c == self.contact.id && self.contact.seen.contains(d.e.q) => {}
                    Ok(d) if d.c == self.contact.id => {
                        match unseal(&self.node.api, &mut self.contact, &d.e) {
                            Ok(msg) => {
                                self.deliver(&msg, "route")?;
                                self.process_ctl().await?;
                            }
                            Err(e) => status(format!("rejected direct message: {e}")),
                        }
                    }
                    // For another conversation; it will be read from the DHT later
                    Ok(_) => {}
                    Err(e) => status(format!("unreadable direct message: {e}")),
                }
            }
            VeilidUpdate::ValueChange(change)
                if change.key.opaque() == self.key.opaque()
                    || self.in_key.as_ref().is_some_and(|k| k.opaque() == change.key.opaque()) =>
            {
                let done = self.sync().await;
                self.said_sync(done);
            }
            VeilidUpdate::RouteChange(change) => {
                let own_dead = self
                    .own_route
                    .as_ref()
                    .is_some_and(|r| change.dead_routes.contains(&r.route_id));
                if own_dead {
                    status("our route died; publishing a new one");
                    self.publish_route().await?;
                }
                let peer_dead = self
                    .peer_route
                    .as_ref()
                    .is_some_and(|(_, id)| change.dead_remote_routes.contains(id));
                if peer_dead {
                    status("peer route died; looking for a new one");
                    self.peer_route = None;
                    self.sync().await?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    /// The inviter: read the invited side's announcement, in the subkey
    /// after our own. The first that can be believed is the contact from
    /// then on. Whether there is one.
    async fn take_hello(&mut self) -> AnyResult<bool> {
        let rc = self.node.rc.clone();
        let (key, subkey) = (self.key.clone(), self.contact.slots as ValueSubkey);
        let Some(value) = retry("read announcement", || async {
            rc.get_dht_value(key.clone(), subkey, true).await
        })
        .await?
        else {
            return Ok(false);
        };
        let unused = |e| format!("an answer to the invite was not used: {e}");
        let (id, record) =
            take_hello(&self.node.api, &self.contact, value.data()).map_err(unused)?;
        let theirs = record_key(&record)?;
        let used =
            self.node.profile.contacts.values().any(|c| c.peer_record.as_ref() == Some(&record));
        if used || self.node.is_ours(&theirs) {
            return Err(unused("the record it names is already in use".into()).into());
        }
        self.node.open_theirs(&theirs).await?;
        status(format!("{} accepted the invite", self.name));
        self.contact.peer_identity = Some(id);
        self.contact.peer_record = Some(record);
        self.in_key = Some(theirs);
        self.save()?;
        self.print_safety_code();
        self.watch_peer().await;
        // Says whom we took, so that anyone else who holds the code learns
        // it was not them
        self.write_header().await?;
        Ok(true)
    }

    /// The invited side: put our announcement back if it is not there, as
    /// when someone who holds the invite code wrote over it.
    async fn say_hello_again(&self, theirs: &RecordKey) -> AnyResult<()> {
        let rc = self.node.rc.clone();
        let subkey = self.contact.slots as ValueSubkey;
        let there = retry("read announcement", || async {
            rc.get_dht_value(theirs.clone(), subkey, true).await
        })
        .await?;
        let ours = KeyPair::from_str(&self.contact.identity)?.key().to_string();
        let stands = there
            .and_then(|v| serde_json::from_slice::<Hello>(v.data()).ok())
            .is_some_and(|hello| hello.id == ours);
        if stands {
            return Ok(());
        }
        self.node.say_hello(&self.contact, theirs).await
    }

    async fn watch_peer(&self) {
        // Where the contact writes; or, while the invited side has no
        // record yet, our own, where it will announce one
        let key = self.in_key.clone().unwrap_or_else(|| self.key.clone());
        match self.node.rc.watch_dht_values(key, None, None, None).await {
            Ok(true) => {}
            Ok(false) => status("conversation watch was not accepted; relying on polling"),
            Err(e) => status(format!("could not watch conversation: {e}")),
        }
    }

    async fn run(&mut self) -> AnyResult<()> {
        self.print_safety_code();
        self.publish_route().await?;
        // What waited before this run is said again; what comes now is said
        // as it comes
        let waited: Vec<String> = self.contact.invites.iter().map(|i| i.gid.clone()).collect();
        self.sync().await?;
        self.watch_peer().await;
        for invite in self.contact.invites.iter().filter(|i| waited.contains(&i.gid)) {
            status(format!(
                "{} invited you to the group \"{}\"; {}",
                self.name,
                invite.title,
                how_to_answer(&self.name, invite)
            ));
        }
        status("ready; type a message and press enter (ctrl-c to quit)");

        let mut lines = tokio::io::BufReader::new(tokio::io::stdin()).lines();
        let mut stdin_open = true;
        let mut poll = tokio::time::interval(POLL_INTERVAL);
        poll.tick().await;
        // Created once: a listener made per loop turn would miss an interrupt
        // that arrives while a branch body is running
        let ctrl_c = tokio::signal::ctrl_c();
        tokio::pin!(ctrl_c);

        loop {
            tokio::select! {
                line = lines.next_line(), if stdin_open => match line? {
                    Some(text) if !text.trim().is_empty() => {
                        if let Err(e) = self.send(text.trim()).await {
                            status(format!("send failed: {e}"));
                        }
                    }
                    Some(_) => {}
                    // Input closed: keep receiving until interrupted
                    None => stdin_open = false,
                },
                update = self.node.updates.recv() => match update {
                    Some(update) => {
                        if let Err(e) = self.handle_update(update).await {
                            status(format!("update failed: {e}"));
                        }
                    }
                    None => break,
                },
                // Watches are best-effort, so poll as a fallback
                _ = poll.tick() => {
                    let done = self.sync().await;
                    self.said_sync(done);
                }
                _ = &mut ctrl_c => {
                    status("shutting down");
                    break;
                }
            }
        }
        Ok(())
    }

    async fn close(mut self) -> Node {
        // Withdraw our route so the peer stops trying it
        if let Some(route) = self.own_route.take() {
            let _ = self.write_header().await;
            let _ = self.node.api.release_private_route(route.route_id);
        }
        let _ = self.publish_ack().await;
        self.node.flush(&self.key, "conversation").await;
        self.node.close_opened().await;
        self.node
    }
}

/// An open group.
struct GroupChat {
    node: Node,
    name: String,
    group: Group,
    /// Our head record
    key: RecordKey,
    /// The read confirmations last published in our header
    acks_sent: BTreeMap<String, u64>,
    /// Members whose record could not be read: how often in a row, and when
    /// to try again
    waits: std::collections::HashMap<String, (u32, Instant)>,
    /// Since when messages of an epoch that nobody has told us of have
    /// waited, by record and epoch
    ahead: std::collections::HashMap<(String, u64), Instant>,
    /// When we last looked for keys, or sent them, in other conversations,
    /// and how often in a row we came back without
    mail: Option<Instant>,
    missing: u32,
    /// The creator's old record says that the group moved, and we have not
    /// been told where, or that we were taken out
    moved: bool,
    removed: bool,
}

/// How long a message waits for the keys of an epoch that the group's
/// creator does not speak of either
const AHEAD_LIMIT: Duration = Duration::from_secs(600);
/// How often other conversations are visited for a group's keys
const MAIL_INTERVAL: Duration = Duration::from_secs(60);
/// How old a used epoch gets while the creator's client runs: whoever copied
/// a member's keys can read no further than that
const EPOCH_AGE_MS: u64 = 24 * 3600 * 1000;

/// Read one conversation, and send what is owed there, on behalf of a group.
/// With `want`, ask for new keys of the group with that id if none came.
async fn visit(node: Node, contact: &str, want: Option<&str>) -> Node {
    let mut chat = match Chat::records(&node, contact).await {
        Ok(records) => Chat::with(node, contact, records),
        Err(e) => {
            status(format!("{contact} is not reached: {e}"));
            return node;
        }
    };
    if let Err(e) = chat.look(want).await {
        status(format!("the conversation with {contact} could not be brought up to date: {e}"));
    }
    chat.close().await
}

/// Creator: send every member the keys they have still to get. What cannot
/// be sent now stays noted.
async fn tell_owed(mut node: Node) -> Node {
    let owed: BTreeSet<String> = node
        .profile
        .groups
        .values()
        .flat_map(|g| g.keys.owed.iter().flat_map(|o| o.to.iter().cloned()))
        .collect();
    let names: Vec<String> = node
        .profile
        .contacts
        .iter()
        .filter(|(_, c)| owed.contains(&c.id) && !c.keys.sessions.is_empty())
        .map(|(name, _)| name.clone())
        .collect();
    if !names.is_empty() {
        status(format!("sending new group keys to {}", names.join(", ")));
        node.close_opened().await;
    }
    for name in names {
        node = visit(node, &name, None).await;
    }
    node
}

impl GroupChat {
    async fn open(node: Node, name: &str) -> AnyResult<Self> {
        let group = node
            .profile
            .groups
            .get(name)
            .cloned()
            .ok_or_else(|| format!("no group named {name}"))?;
        if !SLOTS.contains(&group.slots) || group.next_seq == 0 {
            return Err(format!("the group {name} is not usable as it is stored").into());
        }
        if group.kind != GROUP_KIND {
            return Err(format!(
                "the group {name} was made by an earlier version of Kast: \
                 its creator has to make it again"
            )
            .into());
        }
        let mut group = group;
        // Nobody can have read more than we sent, whatever an earlier
        // version took from a member's header
        let sent = group.next_seq - 1;
        for member in group.members.values_mut().chain(group.old.values_mut()) {
            member.acked = member.acked.min(sent);
        }
        let key = RecordKey::from_str(&group.head)?;
        node.open_ours(&group.head, KeyPair::from_str(&group.head_owner)?).await?;
        Ok(Self {
            node,
            name: name.to_owned(),
            group,
            key,
            acks_sent: BTreeMap::new(),
            waits: Default::default(),
            ahead: Default::default(),
            mail: None,
            missing: 0,
            moved: false,
            removed: false,
        })
    }

    fn ours(&self) -> bool {
        self.group.admin == self.group.head
    }

    /// Whether another conversation has to be visited for this group: a
    /// member lacks keys, or its creator has some to send.
    fn mail_due(&self) -> bool {
        let need = if self.ours() {
            !self.group.keys.owed.is_empty()
        } else {
            self.moved || self.group.keys.behind()
        };
        need && !self.removed && self.mail.is_none_or(|last| last.elapsed() > MAIL_INTERVAL)
    }

    /// Put the group aside, visit the conversations its keys travel in, and
    /// open it again.
    async fn fetch_mail(mut self) -> AnyResult<Self> {
        self.save()?;
        let (name, missing) = (self.name.clone(), self.missing);
        let creator = {
            let contacts = self.node.profile.contacts.iter();
            let mut found = contacts.filter(|(n, c)| from_creator(&self.group, &c.id, n));
            found.next().map(|(n, _)| n.clone())
        };
        let (ours, gid) = (self.ours(), self.group.gid.clone());
        // Whoever has just joined waits to be let in. Others ask, if nothing
        // came the first time.
        let want = self.group.keys.had_any() && missing > 0;
        let ahead = std::mem::take(&mut self.ahead);
        let mut node = self.close().await;
        if ours {
            node = tell_owed(node).await;
        } else if let Some(creator) = creator {
            node = visit(node, &creator, want.then_some(gid.as_str())).await;
        }
        let mut chat = Self::open(node, &name).await?;
        chat.missing = if chat.group.keys.behind() { missing + 1 } else { 0 };
        chat.mail = Some(Instant::now());
        chat.ahead = ahead;
        Ok(chat)
    }

    /// Bring the group up to date, with keys to write with if there are any.
    async fn ready(mut self) -> AnyResult<Self> {
        self.sync().await?;
        if self.mail_due() {
            self = self.fetch_mail().await?;
            self.sync().await?;
        }
        Ok(self)
    }

    fn save(&mut self) -> AnyResult<()> {
        // Invitations may have been answered in another conversation meanwhile
        self.node.profile.groups.insert(self.name.clone(), self.group.clone());
        self.node.save()
    }

    fn acks(&self) -> BTreeMap<String, u64> {
        self.group.members.iter().map(|(h, m)| (h.clone(), m.seen.floor)).collect()
    }

    async fn write_header(&mut self) -> AnyResult<()> {
        self.node.write_group_header(&self.key, &self.group).await?;
        self.acks_sent = self.acks();
        Ok(())
    }

    /// Read every other member's head: the member list from the creator, and
    /// from each the messages we lack.
    async fn sync(&mut self) -> AnyResult<()> {
        let mut queue: VecDeque<String> = VecDeque::new();
        // The creator first: their header names members we may not know yet
        if self.group.admin != self.group.head {
            queue.push_back(self.group.admin.clone());
        }
        queue.extend(self.group.members.keys().filter(|h| **h != self.group.admin).cloned());
        queue.extend(self.group.old.keys().cloned());
        // Old records of members who followed are read once more, then dropped
        let mut followed: Vec<String> = self
            .group
            .old
            .keys()
            .filter(|o| self.group.members.values().any(|m| m.was.as_deref() == Some(&head_tag(o))))
            .cloned()
            .collect();
        while let Some(head) = queue.pop_front() {
            // A member whose record could not be read is left alone for a
            // while, so that it does not slow every round for the others
            if self.waits.get(&head).is_some_and(|(_, until)| Instant::now() < *until) {
                continue;
            }
            // What one member wrote, or failed to, stops at that member:
            // the others are still read, and what was read is still saved
            match self.sync_member(&head, &mut queue, &mut followed).await {
                Ok(()) => {
                    self.waits.remove(&head);
                }
                Err(e) => {
                    let who = match self.group.member_mut(&head) {
                        Some(member) => member.name.clone(),
                        None => "a member".to_owned(),
                    };
                    let failed = self.waits.get(&head).map_or(0, |(n, _)| *n) + 1;
                    let pause = POLL_INTERVAL * (1 << failed.min(5));
                    self.waits.insert(head.clone(), (failed, Instant::now() + pause));
                    self.node.once(format!("{who} is not read for now: {e}"));
                }
            }
        }
        for head in followed {
            self.group.old.remove(&head);
        }
        self.save()?;
        if self.acks() != self.acks_sent {
            self.write_header().await?;
        }
        Ok(())
    }

    /// Read one member's head record: its header, checked, and the messages
    /// we lack. The creator's header also names members, who are added to
    /// `queue`, and says which old records have been `followed`.
    async fn sync_member(
        &mut self,
        head: &str,
        queue: &mut VecDeque<String>,
        followed: &mut Vec<String>,
    ) -> AnyResult<()> {
        let rc = self.node.rc.clone();
        let slots = self.group.slots;
        let key = record_key(head)?;
        if self.node.open_theirs(&key).await? {
            match rc.watch_dht_values(key.clone(), None, None, None).await {
                Ok(true) => {}
                _ => status("a member's record could not be watched; relying on polling"),
            }
        }
        let Some(value) =
            retry("read member header", || async { rc.get_dht_value(key.clone(), 0, true).await })
                .await?
        else {
            return Ok(());
        };
        let expect = Expect {
            slots,
            sent: self.group.next_seq.saturating_sub(1),
            group: Some(&self.group.head),
        };
        let header = peer_header(&self.node.api, value.data(), &expect, Some((&self.group, head)))?;
        let last = self.group.members.get(head).or_else(|| self.group.old.get(head));
        let last = last.map_or(0, |m| m.header_count);
        let vouched = check_vouched(&self.node.api, &self.group, head, value.data(), last)?;
        if vouched > last {
            if let Some(member) = self.group.member_mut(head) {
                member.header_count = vouched;
            }
        }
        if head == self.group.admin {
            let listed = &header.listed;
            if listed.removed.contains(&self.group.head) {
                self.removed = true;
                self.node.once("you were removed from this group; nothing new will arrive".into());
            }
            self.moved = listed.moved.is_some();
            if listed.ignored > 0 {
                status(format!(
                    "{} members listed by the group's creator were left out: their records cannot be used",
                    listed.ignored
                ));
            }
            for entry in &listed.members {
                if let Some(was) = &entry.w {
                    followed.extend(self.group.old.keys().filter(|o| head_tag(o) == *was).cloned());
                }
                // Never a record of ours, and nobody twice under two spellings
                let ours = record_key(&entry.h).is_ok_and(|key| self.node.profile.is_ours(&key));
                let known = self.group.members.keys().any(|h| same_record(h, &entry.h));
                if !ours && !known && !same_record(&entry.h, &self.group.head) {
                    status(format!("{} is in the group", entry.n));
                    self.group.members.insert(
                        entry.h.clone(),
                        Member {
                            name: entry.n.clone(),
                            was: entry.w.clone(),
                            ..Default::default()
                        },
                    );
                    queue.push_back(entry.h.clone());
                }
            }
        }
        if head == self.group.admin {
            let everyone = self.group.members.iter().chain(&self.group.old);
            let known = everyone
                .flat_map(|(h, m)| std::iter::once(head_tag(h)).chain(m.was.clone()))
                .collect();
            let own = self.group.own_tags();
            let Listed { epoch, writers, .. } = &header.listed;
            let gid = self.group.gid.clone();
            if self.group.keys.divide(&gid, *epoch, writers, &known, &own) {
                self.save()?;
            }
        }
        let current = self.group.members.contains_key(head);
        let Some(member) = self.group.member_mut(head) else { return Ok(()) };
        let tags: Vec<String> = std::iter::once(head_tag(head)).chain(member.was.clone()).collect();
        // A record the member moved to starts at the number they had reached
        member.seen.raise(header.first - 1);
        member.acked = member.acked.max(header.ack);
        let name = member.name.clone();
        let mut leaves = header.left && current && !member.left;
        let mut closed = 0;
        // Only what the member still keeps is fetched; the rest is counted
        // as lost below, without going through the numbers one by one
        let wanted = header.wanted(&member.seen, slots);
        for batch in wanted.chunks(FETCH_BATCH) {
            let fetched = self.node.fetch(&key, 0, slots, &header, batch).await?;
            for (&seq, value) in batch.iter().zip(fetched) {
                let Some(value) = value else { continue };
                let sealed: AnyResult<GroupMessage> = serde_json::from_slice(value.data())
                    .map_err(Into::into)
                    .and_then(|m: GroupMessage| match m.gk == 2 && tags.contains(&m.w) {
                        true => Ok(m),
                        false => Err("not sealed with the keys of its writer".into()),
                    });
                if let Ok(sealed) = &sealed {
                    match self.standing(head, sealed.e) {
                        Standing::Here => {}
                        Standing::Ahead => {
                            // Its keys are on their way: read when they are here
                            leaves = false;
                            followed.retain(|h| h != head);
                            continue;
                        }
                        Standing::Before | Standing::Missed => {
                            closed += 1;
                            if let Some(member) = self.group.member_mut(head) {
                                member.seen.insert(seq);
                            }
                            continue;
                        }
                    }
                }
                let opened = sealed.and_then(|sealed| {
                    let Group { keys, gid, .. } = &mut self.group;
                    let vld0 = Vld0(&self.node.api);
                    let plain = keys.open(&vld0, gid, &head_tag(head), seq, &sealed)?;
                    Ok(serde_json::from_slice::<Message>(&plain)?)
                });
                match opened {
                    Ok(msg) if msg.seq == seq => {
                        if let Some(member) = self.group.member_mut(head) {
                            member.seen.insert(seq);
                        }
                        let lag = now_ms().saturating_sub(msg.ts);
                        if !silent(&msg, &name) {
                            let text = shown(&self.node, &msg, None);
                            say(format!(
                                "< {name}: {text}    [#{seq} via dht, {lag} ms after sending]"
                            ));
                        }
                    }
                    Ok(_) => {}
                    Err(e) => {
                        // Counted as received, as in a conversation: said
                        // once, and it does not hold back what follows
                        status(format!("unreadable message #{seq} from {name}: {e}"));
                        if let Some(member) = self.group.member_mut(head) {
                            member.seen.insert(seq);
                        }
                    }
                }
            }
        }
        let lost = match self.group.member_mut(head) {
            Some(member) => header.settle(&mut member.seen, slots),
            None => 0,
        };
        if lost > 0 {
            status(format!("{lost} older messages from {name} are no longer available"));
        }
        if closed > 0 {
            status(format!(
                "{closed} messages from {name} were written with keys you were not given"
            ));
        }
        if let Some(member) = self.group.member_mut(head) {
            let floor = member.seen.floor;
            if leaves {
                // After their last messages, which were just read
                member.left = true;
                status(format!("{name} left the group"));
            }
            self.group.keys.tidy(&tags, floor);
        }
        Ok(())
    }

    /// How the epoch of a message in the record `head` stands to our keys.
    /// One that the creator's header does not name either is not waited for
    /// for ever: only the creator makes epochs.
    fn standing(&mut self, head: &str, epoch: u64) -> Standing {
        let standing = self.group.keys.standing(epoch);
        if standing != Standing::Ahead || epoch <= self.group.keys.told {
            return standing;
        }
        let since = self.ahead.entry((head.to_owned(), epoch)).or_insert_with(Instant::now);
        if since.elapsed() < AHEAD_LIMIT {
            standing
        } else {
            Standing::Missed
        }
    }

    async fn send(&mut self, text: &str) -> AnyResult<()> {
        self.send_msg(text, None).await
    }

    async fn send_msg(&mut self, text: &str, m: Option<Media>) -> AnyResult<()> {
        let seq = self.group.next_seq;
        let slots = self.group.slots;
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
        if !self.group.keys.can_write() {
            return Err("the group's creator has not let you in yet, or not sent new keys: \
                        they have to be online once"
                .into());
        }
        // On a copy: a message that is not sent uses up no key
        let mut keys = self.group.keys.clone();
        let (gid, head) = (&self.group.gid, head_tag(&self.group.head));
        let plain = serde_json::to_vec(&msg)?;
        let bytes =
            serde_json::to_vec(&keys.seal(&Vld0(&self.node.api), gid, &head, seq, &plain)?)?;
        if bytes.len() > max_value_single(slots) {
            return Err("message too long for a group".into());
        }
        // With nobody else in the group yet, nothing needs keeping
        let acked = self.group.members.values().map(|m| m.acked).min().unwrap_or(u64::MAX);
        let extra = self.node.place(&mut self.group.spill, seq, slots, acked).await?;
        self.group.next_seq = seq + 1;
        keys.tidy(&self.group.own_tags(), seq);
        self.group.keys = keys;
        self.save()?;
        let started = Instant::now();
        let rc = self.node.rc.clone();
        let (key, subkey) = (extra.unwrap_or_else(|| self.key.clone()), page_slot(seq, slots));
        retry("store message", || async {
            rc.set_dht_value(key.clone(), subkey, bytes.clone(), None).await
        })
        .await?;
        self.write_header().await?;
        if key != self.key {
            self.node.flush(&key, "message").await;
        }
        self.node.flush(&self.key, "message").await;
        status(format!("#{seq} stored in DHT in {} ms", started.elapsed().as_millis()));
        Ok(())
    }

    async fn run(mut self) -> AnyResult<Self> {
        if self.ours() && self.group.keys.worn(now_ms().saturating_sub(EPOCH_AGE_MS)) {
            self.renew_epoch().await?;
        }
        self = self.ready().await?;
        let others: Vec<&str> = self.group.members.values().map(|m| m.name.as_str()).collect();
        status(format!("group {} with: {}", self.name, others.join(", ")));
        status("ready; type a message and press enter (ctrl-c to quit)");
        let mut lines = tokio::io::BufReader::new(tokio::io::stdin()).lines();
        let mut stdin_open = true;
        let mut poll = tokio::time::interval(POLL_INTERVAL);
        poll.tick().await;
        let ctrl_c = tokio::signal::ctrl_c();
        tokio::pin!(ctrl_c);
        loop {
            tokio::select! {
                line = lines.next_line(), if stdin_open => match line? {
                    Some(text) if !text.trim().is_empty() => {
                        if let Err(e) = self.send(text.trim()).await {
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
                        if self.group.members.keys().any(|h| same_record(h, &change.key.to_string())) =>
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
            if self.mail_due() {
                self = self.fetch_mail().await?;
                if let Err(e) = self.sync().await {
                    status(format!("sync failed: {e}"));
                }
            }
        }
        Ok(self)
    }

    /// Creator: change the keys of the group's messages.
    async fn renew_epoch(&mut self) -> AnyResult<()> {
        self.save()?;
        self.node.new_epoch(&self.name).await?;
        self.group = self.node.profile.groups[&self.name].clone();
        Ok(())
    }

    /// For a profile that was put back from an older copy: go on from the
    /// number our messages had reached, and get new keys.
    async fn renew(mut self) -> AnyResult<Self> {
        let rc = self.node.rc.clone();
        let key = self.key.clone();
        let stored =
            retry("read header", || async { rc.get_dht_value(key.clone(), 0, true).await }).await?;
        let mut told = 0;
        if let Some(stored) = stored {
            let own = self.group.head.clone();
            // Only what a member sealed: a relay can write the record as well
            if check_vouched(&self.node.api, &self.group, &own, stored.data(), 0)? == 0 {
                return Err("our record on the network is not as we wrote it".into());
            }
            let header: Header = serde_json::from_slice(stored.data())?;
            let private = header_private(&self.node.api, &self.group, &own, &header);
            if private.moved.is_some() {
                return Err("the group moved since: ask to be invited again".into());
            }
            told = check_listed(private).epoch;
            let Group { next_seq, spill, slots, .. } = &mut self.group;
            if carry_on_outbox(next_seq, spill, *slots, &header) {
                status(format!("carrying on from message #{next_seq}"));
            }
        }
        self.group.keys = GroupKeys::default();
        self.group.keys.told = told;
        if self.ours() {
            self.renew_epoch().await?;
            self.mail = None;
            return self.ready().await;
        }
        self.save()?;
        let creator = {
            let mut contacts = self.node.profile.contacts.iter();
            let found = contacts.find(|(n, c)| from_creator(&self.group, &c.id, n));
            found.map(|(n, _)| n.clone()).ok_or("the group's creator is not among your contacts")?
        };
        let (name, gid) = (self.name.clone(), self.group.gid.clone());
        let node = visit(self.close().await, &creator, Some(&gid)).await;
        if node.profile.groups.get(&name).is_some_and(|g| g.keys.behind()) {
            status(format!("asked {creator} for new keys; they come once {creator} is online"));
        }
        Self::open(node, &name).await
    }

    async fn close(self) -> Node {
        self.node.flush(&self.key, "group").await;
        self.node.close_opened().await;
        self.node
    }
}

#[tokio::main]
async fn main() {
    let code = match run().await {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("error: {}", clean(&e.to_string()));
            1
        }
    };
    // Exit explicitly: a pending blocking read on stdin would otherwise keep
    // the runtime, and so the process, alive after shutdown
    std::process::exit(code);
}

async fn run() -> AnyResult<()> {
    let cli = Cli::parse();

    // Commands that only show something read the profile as it is; it is
    // replaced in one step, so they see it whole
    if let Command::Contacts = cli.command {
        let profile = load_profile(&profile_dir(&cli))?;
        for (name, c) in &profile.contacts {
            let how = if c.side == 0 { "invited by you" } else { "invited you" };
            println!("{}\t{how}", clean(name));
        }
        for (name, g) in &profile.groups {
            // The names of members are the creator's, and a group's own
            // name was its creator's choice too
            let members: Vec<String> = g.members.values().map(|m| clean(&m.name)).collect();
            println!("{}\tgroup with {}", clean(name), members.join(", "));
        }
        return Ok(());
    }

    if let Command::Relay { name, action: None, .. } = &cli.command {
        let profile = load_profile(&profile_dir(&cli))?;
        let contact =
            profile.contacts.get(name).ok_or_else(|| format!("no contact named {name}"))?;
        let mut contact = contact.clone();
        settle_relay(&mut contact);
        if contact.relay.is_none() && contact.relay_asked.is_none() {
            say(format!("no private relay with {name}"));
        }
        if let Some(r) = &contact.relay {
            let how = if r.state == "on" { "in use" } else { "proposed by you, not answered yet" };
            let odd = if relay_address(&r.url).is_none() {
                ", and not an address this version uses"
            } else {
                ""
            };
            say(format!("private relay with {name}: {} ({how}{odd})", r.url));
        }
        if let Some(r) = &contact.relay_asked {
            say(format!(
                "{name} proposes a private relay at {}: answer with accept or decline",
                r.url
            ));
        }
        return Ok(());
    }

    if let Command::Extra { name, kind, value, signer, seed } = &cli.command {
        return set_extra(&cli, name, kind.as_deref(), value.as_deref(), signer, seed);
    }

    if let Command::Invitations = cli.command {
        let profile = load_profile(&profile_dir(&cli))?;
        let mut any = false;
        for (contact, c) in &profile.contacts {
            for invite in &c.invites {
                any = true;
                say(format!(
                    "{contact} invites you to the group \"{}\"; {}",
                    invite.title,
                    how_to_answer(contact, invite)
                ));
            }
        }
        if !any {
            say("no invitation to a group is waiting");
        }
        return Ok(());
    }

    if let Command::GroupDecline { contact, group } = &cli.command {
        return decline_invite(&cli, contact, group);
    }

    // Every command from here on changes the profile: it is taken for this
    // process before it is read, and kept until the process ends
    private_dir(&profile_dir(&cli))?;
    let lock = lock_profile(&profile_dir(&cli))?;

    // What is read from standard input is read before the node starts
    let invite_code = match &cli.command {
        Command::Accept { invite, .. } => secret(invite.as_deref(), "the invite code")?,
        _ => String::new(),
    };
    let relay_key = match &cli.command {
        Command::Relay { setup_key: Some(key), .. } => Some(secret(Some(key), "the relay's key")?),
        _ => None,
    };

    let mut node = Node::start(&cli, lock).await?;
    let result = match &cli.command {
        Command::Invite { name } => {
            let r = node.invite(name).await.map(|code| {
                print_qr(&code);
                println!("{code}");
            });
            node.shutdown().await;
            r
        }
        Command::Accept { name, .. } => {
            let r = node.accept(name, &invite_code).await;
            node.shutdown().await;
            r
        }
        Command::Chat { name } if node.profile.groups.contains_key(name) => {
            let chat = GroupChat::open(node, name).await?;
            tell_owed(chat.run().await?.close().await).await.shutdown().await;
            Ok(())
        }
        Command::Send { name, text, picture, file } if node.profile.groups.contains_key(name) => {
            match GroupChat::open(node, name).await?.ready().await {
                Ok(mut chat) => {
                    let r = match attach(&chat.node, picture, file, None).await {
                        Ok(m) => chat.send_msg(text, m).await,
                        Err(e) => Err(e),
                    };
                    chat.close().await.shutdown().await;
                    r
                }
                Err(e) => Err(e),
            }
        }
        Command::GroupJoin { contact, group } => match Chat::open(node, contact).await {
            Ok(mut chat) => {
                let r = match chat.sync().await {
                    Ok(()) => chat.join_group(group).await,
                    Err(e) => Err(e),
                };
                chat.close().await.shutdown().await;
                r
            }
            Err(e) => Err(e),
        },
        Command::GroupCreate { name, contacts } => create_group(node, name, contacts).await,
        Command::GroupRemove { name, member } => remove_member(node, name, member).await,
        Command::Chat { name } => match Chat::open(node, name).await {
            Ok(mut chat) => {
                let r = chat.run().await;
                tell_owed(chat.close().await).await.shutdown().await;
                r
            }
            Err(e) => Err(e),
        },
        Command::Send { name, text, picture, file } => match Chat::open(node, name).await {
            Ok(mut chat) => {
                let relay = chat.contact.relay_to_send().cloned();
                let r = match attach(&chat.node, picture, file, relay.as_ref()).await {
                    Ok(m) => chat.send_msg(text, None, m).await,
                    Err(e) => Err(e),
                };
                chat.close().await.shutdown().await;
                r
            }
            Err(e) => Err(e),
        },
        Command::Profile { name, r#as, picture } => match Chat::open(node, name).await {
            Ok(mut chat) => {
                let r = match attach(&chat.node, picture, &None, None).await {
                    Ok(m) => chat.send_profile(r#as, m).await,
                    Err(e) => Err(e),
                };
                chat.close().await.shutdown().await;
                r
            }
            Err(e) => Err(e),
        },
        Command::Relay { name, action: Some(action), .. } => match Chat::open(node, name).await {
            Ok(mut chat) => {
                let r = chat.relay(action, &relay_key).await;
                chat.close().await.shutdown().await;
                r
            }
            Err(e) => Err(e),
        },
        Command::Renew { name } if node.profile.groups.contains_key(name) => {
            let chat = GroupChat::open(node, name).await?.renew().await?;
            chat.close().await.shutdown().await;
            Ok(())
        }
        Command::Renew { name } => match Chat::open(node, name).await {
            Ok(mut chat) => {
                let r = chat.renew().await;
                chat.close().await.shutdown().await;
                r
            }
            Err(e) => Err(e),
        },
        Command::Unsend { name, seq } => match Chat::open(node, name).await {
            Ok(mut chat) => {
                let r = chat.unsend(*seq).await;
                chat.close().await.shutdown().await;
                r
            }
            Err(e) => Err(e),
        },
        Command::Contacts
        | Command::Extra { .. }
        | Command::Relay { .. }
        | Command::Invitations
        | Command::GroupDecline { .. } => unreachable!(),
    };
    result
}

/// Show or change a contact's extra encryption. Needs no network.
fn set_extra(
    cli: &Cli,
    name: &str,
    kind: Option<&str>,
    value: Option<&str>,
    signer: &Option<String>,
    seed: &Option<String>,
) -> AnyResult<()> {
    let b64 = &data_encoding::BASE64;
    let dir = profile_dir(cli);
    let path = dir.join("profile.json");
    // To change it, the profile is ours alone from before it is read until
    // it is written; to show it, it is only read
    let _lock = match kind {
        Some(_) => Some(lock_profile(&dir)?),
        None => None,
    };
    let mut profile = load_profile(&dir)?;
    let contact =
        profile.contacts.get_mut(name).ok_or_else(|| format!("no contact named {name}"))?;
    let old = contact.extra.clone().unwrap_or_default();
    match kind {
        None => {}
        Some("off") => contact.extra = None,
        Some("psk") => {
            let secret = secret(Some(value.ok_or("give the shared secret")?), "the shared secret")?;
            if secret.chars().count() < 12 {
                return Err("a shared secret needs at least 12 characters".into());
            }
            contact.extra =
                Some(ExtraConf { kind: "psk".into(), secret: Some(secret), ..Default::default() });
        }
        Some("mlkem") => {
            // Keep our key pair when only the contact's key is being added
            // The contact's key, if it comes from standard input, comes first
            let value = match value {
                Some(key) => Some(secret(Some(key), "the contact's public key")?),
                None => None,
            };
            let kem_seed = match (seed, old.kind.as_str(), old.kem_seed) {
                (Some(seed), _, _) => secret(Some(seed), "the seed of your key pair")?,
                (None, "mlkem", Some(seed)) => seed,
                _ => {
                    let mut raw = [0u8; 64];
                    getrandom::getrandom(&mut raw).map_err(|e| e.to_string())?;
                    b64.encode(&raw)
                }
            };
            kem_public(&kem_seed)?;
            let peer_key = match value {
                Some(key) => {
                    use ml_kem::kem::TryKeyInit;
                    // As the app sends it: with a prefix, possibly wrapped
                    let key: String = key
                        .trim()
                        .trim_start_matches(KEM_PREFIX)
                        .chars()
                        .filter(|c| !c.is_whitespace())
                        .collect();
                    let raw = b64
                        .decode(key.as_bytes())
                        .map_err(|_| "that is not an ML-KEM-768 public key")?;
                    ml_kem::EncapsulationKey768::new_from_slice(&raw)
                        .map_err(|_| "that is not an ML-KEM-768 public key")?;
                    Some(key)
                }
                None => old.peer_key.filter(|_| old.kind == "mlkem"),
            };
            contact.extra = Some(ExtraConf {
                kind: "mlkem".into(),
                kem_seed: Some(kem_seed),
                peer_key,
                ..Default::default()
            });
        }
        Some("pgp") => {
            let fpr = fingerprint(value.ok_or("give the fingerprint of the contact's key")?);
            if fpr.len() < 40 || !fpr.chars().all(|c| c.is_ascii_hexdigit()) {
                return Err("give the key's full fingerprint, not a short id or a name".into());
            }
            contact.extra = Some(ExtraConf {
                kind: "pgp".into(),
                peer_key: Some(fpr),
                signer: signer.clone(),
                ..Default::default()
            });
        }
        Some(other) => return Err(format!("unknown kind: {other} (psk, mlkem, pgp or off)").into()),
    }
    match &contact.extra {
        None => say(format!("extra encryption with {name}: off")),
        Some(c) if c.kind == "psk" => say(format!("extra encryption with {name}: shared secret")),
        Some(c) if c.kind == "mlkem" => {
            say(format!("extra encryption with {name}: ML-KEM-768"));
            let own = kem_public(c.kem_seed.as_deref().unwrap_or(""))?;
            say(format!("your public key, to give to {name}:"));
            say(format!("{KEM_PREFIX}{}", b64.encode(&own)));
            say(format!("its fingerprint: {}", kem_fingerprint(&own)));
            match &c.peer_key {
                Some(key) => say(format!(
                    "{name}'s public key is set; its fingerprint, to compare with them: {}",
                    kem_fingerprint(&b64.decode(key.as_bytes())?)
                )),
                None => say(format!("{name}'s public key is not set yet: messages cannot be sent")),
            }
        }
        Some(c) => say(format!(
            "extra encryption with {name}: OpenPGP, to key {}",
            c.peer_key.as_deref().unwrap_or("?")
        )),
    }
    if kind.is_some() {
        write_private(&path, &serde_json::to_vec_pretty(&profile)?)?;
    }
    Ok(())
}

/// Drop an invitation to a group without joining. Needs no network, and
/// tells the contact nothing.
fn decline_invite(cli: &Cli, name: &str, group: &str) -> AnyResult<()> {
    let dir = profile_dir(cli);
    let path = dir.join("profile.json");
    let _lock = lock_profile(&dir)?;
    let mut profile = load_profile(&dir)?;
    let contact =
        profile.contacts.get_mut(name).ok_or_else(|| format!("no contact named {name}"))?;
    let Some(at) = contact.invites.iter().position(|i| i.name == group) else {
        return Err(format!(
            "{name} has not invited you to a group named {group}; see: kast invitations"
        )
        .into());
    };
    let invite = contact.invites.remove(at);
    write_private(&path, &serde_json::to_vec_pretty(&profile)?)?;
    say(format!("declined {name}'s invitation to the group \"{}\"", invite.title));
    Ok(())
}

/// Upload the picture a send command names, if it names one.
async fn attach(
    node: &Node,
    picture: &Option<PathBuf>,
    file: &Option<PathBuf>,
    relay: Option<&RelayConf>,
) -> AnyResult<Option<Media>> {
    let Some(path) = picture.as_ref().or(file.as_ref()) else {
        return Ok(None);
    };
    let mut m = upload_picture(node, relay, path).await?;
    if file.is_some() {
        m.t = "file".into();
        m.f = Some(safe_name(&path.file_name().unwrap_or_default().to_string_lossy()));
    }
    Ok(Some(m))
}

/// Create a group and send its invitation to each contact over their conversation.
async fn remove_member(mut node: Node, name: &str, who: &str) -> AnyResult<()> {
    let told = match node.rotate_group(name, who).await {
        Ok(told) => told,
        Err(e) => {
            node.shutdown().await;
            return Err(e);
        }
    };
    status(format!("removed {who} from {name}; the group moved to new keys"));
    node.close_opened().await;
    let group = node.profile.groups[name].clone();
    for contact in &told {
        let mut chat = Chat::open(node, contact).await?;
        let ctl = GroupCtl {
            t: "move".into(),
            gid: group.gid.clone(),
            name: group.title.clone(),
            admin: group.head.clone(),
            slots: group.slots,
            key: group.key.clone(),
            ..Default::default()
        };
        let sent = match chat.sync().await {
            Ok(()) => match chat.send_msg("", Some(ctl), None).await {
                Ok(()) => chat.pay_owed().await,
                Err(e) => Err(e),
            },
            Err(e) => Err(e),
        };
        match sent {
            Ok(()) => status(format!("told {contact} about the new keys")),
            Err(e) => status(format!("could not tell {contact}: {e}")),
        }
        node = chat.close().await;
    }
    node.shutdown().await;
    Ok(())
}

async fn create_group(mut node: Node, name: &str, contacts: &[String]) -> AnyResult<()> {
    let missing = contacts.iter().find(|c| !node.profile.contacts.contains_key(*c));
    let prepared = match missing {
        Some(c) => Err(format!("no contact named {c}").into()),
        None => node.create_group(name).await,
    };
    if let Err(e) = prepared {
        node.shutdown().await;
        return Err(e);
    }
    node.close_opened().await;
    let group = node.profile.groups[name].clone();
    for contact in contacts {
        let mut chat = Chat::open(node, contact).await?;
        let invite = GroupCtl {
            t: "invite".into(),
            gid: group.gid.clone(),
            name: group.title.clone(),
            admin: group.head.clone(),
            slots: group.slots,
            key: group.key.clone(),
            ..Default::default()
        };
        let conversation = chat.contact.id.clone();
        if let Some(g) = chat.node.profile.groups.get_mut(name) {
            g.invited.insert(conversation, contact.clone());
        }
        let sent = match chat.sync().await {
            Ok(()) => chat.send_msg("", Some(invite), None).await,
            Err(e) => Err(e),
        };
        match sent {
            Ok(()) => status(format!("invited {contact} to {name}")),
            Err(e) => status(format!("could not invite {contact}: {e}")),
        }
        node = chat.close().await;
    }
    node.shutdown().await;
    Ok(())
}

#[cfg(test)]
mod move_tests {
    use super::*;

    #[test]
    fn group_values_are_bound_as_in_the_app() {
        // The same value as app/test/group_move_test.dart
        assert_eq!(
            String::from_utf8(group_aad("gid1", "VLD0:abc:def", "m")).unwrap(),
            "kast-group|m|gid1|7e43d17e327a7e55"
        );
    }

    #[test]
    fn tags_and_proofs_match_the_app() {
        // The same values as app/test/group_move_test.dart
        assert_eq!(head_tag("VLD0:abc:def"), "7e43d17e327a7e55");
        assert_eq!(
            move_proof("VLD0:abc:def"),
            "461322c03dfccfb405d833da0c0a9b2714700d03791002f68c39f754c9c42543"
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seen_tracks_a_floor_and_gaps() {
        let mut seen = Seen::default();
        seen.insert(1);
        seen.insert(3);
        assert!(seen.contains(1) && seen.contains(3) && !seen.contains(2));
        assert_eq!(seen.floor, 1);
        seen.insert(2);
        assert_eq!(seen.floor, 3);
        assert!(seen.extra.is_empty());
        seen.raise(10);
        assert!(seen.contains(7) && !seen.contains(11));
    }

    #[test]
    fn pages_cover_every_sequence_number_once() {
        for slots in [8u16, 32, 128] {
            let per = per_page(slots);
            assert_eq!(per, slots as u64 - 1);
            for seq in 1..=3 * per {
                let slot = page_slot(seq, slots);
                // Subkey 0 is the header
                assert!(slot >= 1 && (slot as u64) < slots as u64);
                assert_eq!(page_of(seq, slots) * per + slot as u64, seq);
            }
            assert_eq!(page_of(per, slots), 0);
            assert_eq!(page_of(per + 1, slots), 1);
        }
    }

    #[test]
    fn a_value_never_exceeds_what_a_record_holds() {
        for slots in [8u16, 32, 128, 512] {
            assert!(2 * slots as usize * (max_value(slots) + VALUE_OVERHEAD) <= 1_048_576);
            assert!(slots as usize * (max_value_single(slots) + VALUE_OVERHEAD) <= 1_048_576);
            assert!((slots as usize + 1) * (max_header(slots, true) + VALUE_OVERHEAD) <= 1_048_576);
        }
        const { assert!(MEDIA_CHUNKS * (MEDIA_CHUNK + VALUE_OVERHEAD) <= 1_048_576) };
    }

    #[test]
    fn records_match_with_or_without_their_encryption_key() {
        let key = |n: u8, secret: Option<u8>| {
            RecordKey::new(
                CRYPTO_KIND_VLD0,
                BareRecordKey::new(
                    BareOpaqueRecordKey::new(&[n; 32]),
                    secret.map(|s| BareSharedSecret::new(&[s; 32])),
                ),
            )
            .to_string()
        };
        assert!(same_record(&key(1, Some(5)), &key(1, None)));
        assert!(same_record(&key(1, Some(5)), &key(1, Some(6))));
        assert!(!same_record(&key(1, Some(5)), &key(2, Some(5))));
        // Veilid parses a key without its kind as the same record
        assert!(same_record(&key(1, Some(5)), key(1, None).strip_prefix("VLD0:").unwrap()));
        assert!(!same_record("", ""));
        assert!(!same_record("not a key", "not a key"));
    }

    #[test]
    fn extra_layer_binds_kind_conversation_and_message() {
        let ad = extra_ad("psk", "conv", 7);
        assert_ne!(ad, extra_ad("mlkem", "conv", 7));
        assert_ne!(ad, extra_ad("psk", "other", 7));
        assert_ne!(ad, extra_ad("psk", "conv", 8));
    }

    #[test]
    fn ml_kem_round_trip_from_a_seed() {
        use ml_kem::kem::{Decapsulate, TryKeyInit};
        let seed = data_encoding::BASE64.encode(&[5u8; 64]);
        let public = kem_public(&seed).unwrap();
        assert_eq!(public.len(), 1184);
        let ek = ml_kem::EncapsulationKey768::new_from_slice(&public).unwrap();
        let (ct, shared) =
            ek.encapsulate_deterministic(&ml_kem::B32::try_from([9u8; 32].as_slice()).unwrap());
        assert_eq!(ct.len(), 1088);
        let dk = ml_kem::DecapsulationKey768::from_seed(
            ml_kem::Seed::try_from([5u8; 64].as_slice()).unwrap(),
        );
        assert_eq!(dk.decapsulate_slice(&ct).unwrap(), shared);
    }

    #[test]
    fn a_key_fingerprint_is_sixteen_bytes_of_sha256() {
        // SHA-256 of the empty input starts e3b0c442 98fc1c14 9afbf4c8 996fb924
        assert_eq!(kem_fingerprint(b""), "E3B0 C442 98FC 1C14 9AFB F4C8 996F B924");
    }

    #[test]
    fn a_received_file_name_cannot_leave_its_directory() {
        assert_eq!(safe_name("../../etc/passwd"), "passwd");
        assert_eq!(safe_name("C:\\Users\\x\\report.pdf"), "report.pdf");
        assert_eq!(safe_name(".bashrc"), "bashrc");
        assert_eq!(safe_name("a\u{0}b;c.txt"), "ab_c.txt");
        assert_eq!(safe_name(".."), "file");
        assert_eq!(safe_name(""), "file");
    }

    #[test]
    fn text_from_a_peer_cannot_draw_on_the_terminal() {
        // Ordinary text is left alone, in any script and with emoji
        for text in ["hello", "żółć", "שלום", "مرحبا", "日本語", "👨‍👩‍👧 👍🏽", "a\\b \"c\""]
        {
            assert_eq!(clean(text), text);
        }
        // A forged line, and the erasing of what stands before the text
        assert_eq!(
            clean("hi\n[kast] safety code with bob: 0000"),
            "hi\\x0a[kast] safety code with bob: 0000"
        );
        assert_eq!(clean("\r\u{1b}[2K\u{1b}[1Afine"), "\\x0d\\x1b[2K\\x1b[1Afine");
        assert_eq!(clean("a\tb\u{7f}\u{0}\u{8}"), "a\\x09b\\x7f\\x00\\x08");
        // C1: a one-character CSI and a next-line
        assert_eq!(clean("\u{9b}2J\u{85}"), "\\x9b2J\\x85");
        // Separators and the characters that turn text around
        assert_eq!(clean("a\u{2028}b\u{2029}c"), "a\\u{2028}b\\u{2029}c");
        assert_eq!(clean("\u{202e}detcetorp\u{202c}"), "\\u{202e}detcetorp\\u{202c}");
        assert_eq!(clean("\u{2066}x\u{2069}"), "\\u{2066}x\\u{2069}");
        for c in ('\u{0}'..='\u{9f}').chain('\u{2000}'..='\u{206f}') {
            let cleaned = clean(&c.to_string());
            let listed = c < ' '
                || ('\u{7f}'..='\u{9f}').contains(&c)
                || ('\u{2028}'..='\u{202e}').contains(&c)
                || ('\u{2066}'..='\u{2069}').contains(&c);
            assert_eq!(cleaned != c.to_string(), listed, "U+{:04x}", c as u32);
            assert!(cleaned.chars().all(|c| !draws(c)));
        }
        // A name is kept without them, and short
        assert_eq!(short_name(" Ann\u{1b}[31m\n "), "Ann[31m");
        assert_eq!(short_name("\u{202e}"), "?");
        assert_eq!(short_name(&"é".repeat(300)).chars().count(), MAX_NAME);
        assert_eq!(brief(b"  no such channel\n"), "no such channel");
        assert_eq!(brief(&[b'x'; 5000]).len(), 120);
    }

    #[test]
    fn a_server_address_is_named_but_never_fetched() {
        assert_eq!(server_host("https://example.org/a/b.jpg").as_deref(), Some("example.org"));
        assert_eq!(server_host("HTTP://10.0.0.1:8080/x").as_deref(), Some("10.0.0.1:8080"));
        assert_eq!(server_host("http://user:pw@host.example/").as_deref(), Some("host.example"));
        assert_eq!(server_host("https://[::1]:9/x").as_deref(), Some("[::1]:9"));
        // Nothing that could draw on the terminal survives
        assert_eq!(server_host("http://evil\u{1b}[2J\nhost/x").as_deref(), Some("evil?[2j?host"));
        assert_eq!(server_host("https://").as_deref(), Some("?"));
        assert_eq!(server_host(&format!("http://{}", "a".repeat(500))).unwrap().len(), 80);
        // Addresses this client does fetch are not servers
        assert_eq!(server_host("veilid:VLD0:abc"), None);
        assert_eq!(server_host("relay:0123"), None);
        assert_eq!(server_host("ftp://example.org/"), None);
    }

    /// A server on this machine that takes one connection, reads the
    /// request and answers with `reply`, or with nothing at all.
    fn one_answer(reply: Option<String>) -> (String, std::thread::JoinHandle<String>) {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = format!("http://{}", listener.local_addr().unwrap());
        let served = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0u8; 4096];
            let n = stream.read(&mut request).unwrap_or(0);
            match reply {
                Some(reply) => stream.write_all(reply.as_bytes()).unwrap(),
                // Hold the connection open and say nothing
                None => std::thread::sleep(Duration::from_secs(60)),
            }
            String::from_utf8_lossy(&request[..n]).into_owned()
        });
        (address, served)
    }

    #[test]
    fn a_relay_request_follows_no_redirect() {
        // Where the redirect points: nothing may arrive there
        let elsewhere = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        elsewhere.set_nonblocking(true).unwrap();
        let target = format!("http://{}/metadata", elsewhere.local_addr().unwrap());
        let (relay, served) = one_answer(Some(format!(
            "HTTP/1.1 302 Found\r\nLocation: {target}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        )));
        let whole = Duration::from_secs(10);
        let (status, body) =
            relay_request("GET", &format!("{relay}/c/x/b/y"), "secret", None, None, whole).unwrap();
        assert_eq!((status, body.len()), (302, 0));
        let request = served.join().unwrap();
        assert!(request.starts_with("GET /c/x/b/y "), "{request}");
        assert!(elsewhere.accept().is_err(), "the redirect was followed");
    }

    #[test]
    fn a_relay_that_says_nothing_does_not_hold_the_client() {
        let (relay, _served) = one_answer(None);
        let started = Instant::now();
        let whole = Duration::from_secs(1);
        let answer = relay_request("GET", &format!("{relay}/c/x"), "secret", None, None, whole);
        assert!(answer.is_err());
        // Far sooner than the server lets go, on a machine however busy
        assert!(started.elapsed() < Duration::from_secs(30), "{:?}", started.elapsed());
    }

    #[test]
    fn a_secret_can_be_kept_off_the_command_line() {
        use clap::Parser;
        // Given as before, it is taken as it is
        assert_eq!(secret(Some("as an argument"), "x").unwrap(), "as an argument");
        // From standard input: a line each, without its end
        let mut input = std::io::Cursor::new(b"first secret \r\nsecond\nrest".to_vec());
        assert_eq!(secret_line(&mut input, "x").unwrap(), "first secret ");
        assert_eq!(secret_line(&mut input, "x").unwrap(), "second");
        assert_eq!(secret_line(&mut input, "x").unwrap(), "rest");
        assert!(secret_line(&mut input, "x").is_err());
        assert!(secret_line(std::io::Cursor::new(b"\n".to_vec()), "x").is_err());
        // Not without end
        let endless = std::io::Cursor::new(vec![b'a'; 1 << 20]);
        assert_eq!(secret_line(endless, "x").unwrap().len(), 64 * 1024);

        // The forms the commands take
        let parse = |args: &[&str]| Cli::try_parse_from(args).map(|cli| cli.command);
        match parse(&["kast", "accept", "ann"]).unwrap() {
            Command::Accept { invite, .. } => assert!(invite.is_none_or(|i| i.is_empty())),
            _ => panic!(),
        }
        for given in ["-", "the-code"] {
            match parse(&["kast", "accept", "ann", given]).unwrap() {
                Command::Accept { invite, .. } => assert_eq!(invite.as_deref(), Some(given)),
                _ => panic!(),
            }
        }
        match parse(&["kast", "extra", "ann", "mlkem", "-", "--seed", "-"]).unwrap() {
            Command::Extra { value, seed, .. } => {
                assert_eq!((value.as_deref(), seed.as_deref()), (Some("-"), Some("-")));
            }
            _ => panic!(),
        }
        match parse(&["kast", "relay", "ann", "https://relay.example", "--setup-key", "-"]) {
            Ok(Command::Relay { setup_key, .. }) => assert_eq!(setup_key.as_deref(), Some("-")),
            _ => panic!(),
        }
        // The help says so, and shows no value an environment variable has
        use clap::CommandFactory;
        let mut command = Cli::command();
        for (sub, word) in [
            ("accept", "KAST_INVITE"),
            ("extra", "KAST_EXTRA_VALUE"),
            ("extra", "KAST_MLKEM_SEED"),
            ("relay", "KAST_RELAY_SETUP_KEY"),
        ] {
            let help = command.find_subcommand_mut(sub).unwrap().render_long_help().to_string();
            assert!(help.contains(word) && help.contains("standard input"), "{sub}: {help}");
        }
    }

    #[test]
    fn a_profile_is_changed_by_one_command_at_a_time() {
        use clap::Parser;
        let mut raw = [0u8; 8];
        getrandom::getrandom(&mut raw).unwrap();
        let data = std::env::temp_dir()
            .join(format!("kast-test-lock-{}", data_encoding::HEXLOWER.encode(&raw)));
        let dir = data.join("p");
        private_dir(&dir).unwrap();
        let stored = serde_json::json!({"contacts": {"ann": {
            "id": "c", "record": "", "writer": "", "side": 0, "identity": "", "next_seq": 1,
            "invites": [{"gid": "g", "name": "team", "title": "team", "admin": "", "slots": 128}],
        }}});
        std::fs::write(dir.join("profile.json"), stored.to_string()).unwrap();
        let cli = |args: &[&str]| {
            let data = data.to_string_lossy().to_string();
            Cli::try_parse_from([&["kast", "--data-dir", &data, "-p", "p"], args].concat()).unwrap()
        };
        let secret = Some("a secret of some length");
        let extra = |kind: Option<&str>, value: Option<&str>| {
            set_extra(&cli(&["contacts"]), "ann", kind, value, &None, &None)
        };
        let has_secret = || load_profile(&dir).unwrap().contacts["ann"].extra.is_some();

        // As a chat holds it for as long as it runs
        let held = lock_profile(&dir).unwrap();
        let refused = lock_profile(&dir).unwrap_err().to_string();
        assert!(refused.contains("another kast command is using the profile"), "{refused}");
        // Nothing is changed meanwhile, and that is said
        let refused = extra(Some("psk"), secret).unwrap_err().to_string();
        assert!(refused.contains("another kast command"), "{refused}");
        assert!(!has_secret());
        assert!(decline_invite(&cli(&["contacts"]), "ann", "team").is_err());
        assert_eq!(load_profile(&dir).unwrap().contacts["ann"].invites.len(), 1);
        // To look is still possible
        extra(None, None).unwrap();

        drop(held);
        // The lock is let go when the last copy of the open file is closed,
        // and another test that starts a program at that very moment holds
        // one until the program has begun: tried again for a moment. A
        // command of its own never meets this, each being a process
        fn soon(what: impl Fn() -> AnyResult<()>) {
            for _ in 0..500 {
                match what() {
                    Ok(()) => return,
                    Err(e) if e.to_string().contains("another kast command") => {
                        std::thread::sleep(Duration::from_millis(10))
                    }
                    Err(e) => panic!("{e}"),
                }
            }
            panic!("the profile stayed taken");
        }
        soon(|| extra(Some("psk"), secret));
        assert!(has_secret());
        soon(|| decline_invite(&cli(&["contacts"]), "ann", "team"));
        let profile = load_profile(&dir).unwrap();
        assert!(profile.contacts["ann"].invites.is_empty());
        // What the other command wrote is still there
        assert!(profile.contacts["ann"].extra.is_some());

        // A profile that is not there is empty; one that cannot be read is
        // not taken for empty, to be written over
        assert!(load_profile(&data.join("none")).unwrap().contacts.is_empty());
        std::fs::write(dir.join("profile.json"), b"{ not json").unwrap();
        assert!(load_profile(&dir).is_err());
        for _ in 0..3 {
            assert!(extra(Some("off"), None).is_err());
        }
        assert_eq!(std::fs::read(dir.join("profile.json")).unwrap(), b"{ not json");
        let _ = std::fs::remove_dir_all(data);
    }

    #[test]
    fn a_relays_address_is_taken_apart_not_looked_at_from_its_start() {
        let taken =
            |given: &str| relay_address(given).map(|a| (a.url.clone(), a.host.clone(), a.onion()));
        let is =
            |url: &str, host: &str, onion: bool| Some((url.to_owned(), host.to_owned(), onion));
        assert_eq!(
            taken("https://relay.example.org"),
            is("https://relay.example.org", "relay.example.org", false)
        );
        assert_eq!(
            taken("  HTTPS://Relay.Example.org:8443/kast/relay//  "),
            is("https://relay.example.org:8443/kast/relay", "relay.example.org", false)
        );
        assert_eq!(
            taken("http://192.168.1.5:8080/"),
            is("http://192.168.1.5:8080", "192.168.1.5", false)
        );
        assert_eq!(taken("https://[::1]:8443"), is("https://[::1]:8443", "[::1]", false));
        assert_eq!(taken("http://[fe80::1]"), is("http://[fe80::1]", "[fe80::1]", false));
        // A hidden service, however it is spelled: never asked of a name server
        let name = "kastrelayexampleaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaad";
        for given in [
            format!("http://{name}.onion"),
            format!("http://{name}.onion."),
            format!("http://{}.ONION/", name.to_uppercase()),
            format!("http://{name}.onion:80"),
            format!("http://{name}.onion.:80/c/00"),
        ] {
            let address = relay_address(&given).unwrap_or_else(|| panic!("{given}"));
            assert!(address.onion(), "{given}");
            assert_eq!(address.host, format!("{name}.onion"));
        }
        assert!(!relay_address("https://onion.example.org").unwrap().onion());
        assert!(!relay_address("https://notonion").unwrap().onion());
        // Not an address of a relay
        for given in [
            // A host that is not the one that is read first
            "https://trusted.example@evil.example",
            "https://trusted.example:443@evil.example/",
            "https://trusted.example\\@evil.example",
            // A hidden service behind a user name, or with something after
            "http://u:p@x.onion/",
            "http://x.onion?y",
            "http://x.onion#y",
            "http://x.onion/?",
            "http://x.onion/%2e%2e",
            // No scheme of ours, or no host
            "x.onion",
            "relay.example.org",
            "ftp://relay.example.org",
            "file:///etc/passwd",
            "javascript://x",
            "https://",
            "https:///c",
            "https://:443",
            "http://.onion",
            // Not a name, a port or a path
            "https://a b.example",
            "https://exa\tmple.org",
            "https://relay.example.org\n.evil.example",
            "https://-x.example",
            "https://x..example",
            "https://x_y.example",
            "https://relay.exämple.org",
            "https://x:0",
            "https://x:65536",
            "https://x:+80",
            "https://x:80:80",
            "https://[::1",
            "https://[::1]x",
            "https://[not-an-address]",
            "https://x/a//b",
            "https://x/../y",
            "https://x/./y",
            "",
        ] {
            assert_eq!(relay_address(given), None, "{given:?}");
        }
        assert_eq!(relay_address(&format!("https://{}.example", "a".repeat(600))), None);

        // A request goes only to what is one, and to a hidden service only
        // through Tor: before anything is resolved or connected to
        let none = Duration::from_millis(200);
        let refused = relay_request("GET", "http://u:p@x.onion/c/00", "00", None, None, none);
        assert_eq!(refused.unwrap_err(), "relay: its address is not a relay's address");
        if std::env::var_os("KAST_TOR").is_none() {
            for hidden in ["http://x.onion./c/00", "http://X.ONION:80/c/00"] {
                let refused = relay_request("GET", hidden, "00", None, None, none).unwrap_err();
                assert!(refused.contains("needs Tor"), "{refused}");
            }
        }
    }

    #[test]
    fn a_proposed_relay_waits_beside_the_one_in_use() {
        let secret = |n: u8| data_encoding::HEXLOWER.encode(&[n; 32]);
        let conf = |url: &str, n: u8, state: &str| RelayConf {
            url: url.into(),
            secret: secret(n),
            state: state.into(),
        };
        let contact = |relay: Option<RelayConf>| -> Contact {
            let mut contact: Contact = serde_json::from_value(serde_json::json!({
                "id": "c", "record": "", "writer": "", "side": 0, "identity": "", "next_seq": 1,
            }))
            .unwrap();
            contact.relay = relay;
            contact
        };
        let offer = |url: &str, n: u8| RelayCtl {
            t: "offer".into(),
            u: Some(url.into()),
            s: Some(secret(n)),
        };
        let word = |t: &str| RelayCtl { t: t.into(), u: None, s: None };
        let ours = conf("https://ours.example", 1, "on");

        // What is not a relay's address is not kept, nor what is no secret
        let mut c = contact(None);
        for bad in ["https://trusted.example@evil.example", "http://x.onion?y", "ftp://x"] {
            let said = relay_heard(&mut c, "bob", &offer(bad, 2)).unwrap();
            assert!(said.starts_with("ignored"), "{said}");
        }
        let mut short = offer("https://theirs.example", 2);
        short.s = Some("abcd".into());
        assert!(relay_heard(&mut c, "bob", &short).unwrap().starts_with("ignored"));
        assert!(c.relay.is_none() && c.relay_asked.is_none());

        // A relay is in use, and the contact proposes another
        let mut c = contact(Some(ours.clone()));
        assert_eq!(c.relay_to_send(), Some(&ours));
        let said = relay_heard(&mut c, "bob", &offer("https://Theirs.example/", 2)).unwrap();
        assert!(said.contains("https://theirs.example") && said.contains("stays"), "{said}");
        assert_eq!(c.relay, Some(ours.clone()));
        assert_eq!(c.relay_asked, Some(conf("https://theirs.example", 2, "asked")));
        // Until we answer, nothing new is left with either
        assert_eq!(c.relay_to_send(), None);
        // Declined: nothing is asked of any server, and ours is used again
        let mut declined = c.clone();
        assert_eq!(relay_answer(&mut declined, "decline").unwrap(), ("decline", None));
        assert_eq!(
            (declined.relay.clone(), declined.relay_asked.clone()),
            (Some(ours.clone()), None)
        );
        assert_eq!(declined.relay_to_send(), Some(&ours));
        // Accepted: theirs is in use, and the channel on ours goes
        let mut accepted = c.clone();
        assert_eq!(relay_answer(&mut accepted, "accept").unwrap(), ("accept", Some(ours.clone())));
        assert_eq!(accepted.relay, Some(conf("https://theirs.example", 2, "on")));
        assert_eq!(accepted.relay_asked, None);
        // Stopped: the channel on ours goes; theirs is dropped, and asked nothing
        let mut stopped = c.clone();
        assert_eq!(relay_answer(&mut stopped, "off").unwrap(), ("off", Some(ours.clone())));
        assert!(stopped.relay.is_none() && stopped.relay_asked.is_none());

        // Only a proposal of theirs, unanswered: stopping declines it, and
        // no channel is removed from the server they named
        let mut c = contact(None);
        relay_heard(&mut c, "bob", &offer("https://theirs.example", 2)).unwrap();
        assert!(c.relay.is_none());
        assert_eq!(relay_answer(&mut c, "off").unwrap(), ("decline", None));
        assert!(c.relay.is_none() && c.relay_asked.is_none());
        assert!(relay_answer(&mut c, "off").is_err());
        assert!(relay_answer(&mut c, "accept").is_err());
        // The same as an earlier version stored it
        let mut c = contact(Some(conf("https://theirs.example", 2, "asked")));
        assert_eq!(relay_answer(&mut c, "off").unwrap(), ("decline", None));
        assert!(c.relay.is_none() && c.relay_asked.is_none());
        let mut c = contact(Some(conf("https://trusted.example@evil.example", 2, "asked")));
        assert!(relay_answer(&mut c, "accept").is_err());
        assert!(c.relay.is_none() && c.relay_asked.is_some());

        // What we proposed, and their answers
        let offered = conf("https://ours.example", 1, "offered");
        let mut c = contact(Some(offered.clone()));
        assert_eq!(c.relay_to_send(), None);
        relay_heard(&mut c, "bob", &word("accept")).unwrap();
        assert_eq!(c.relay, Some(ours.clone()));
        assert!(relay_heard(&mut c, "bob", &word("accept")).is_none());
        assert!(relay_heard(&mut c, "bob", &word("decline")).is_none());
        relay_heard(&mut c, "bob", &word("hold")).unwrap();
        assert_eq!(c.relay, Some(offered.clone()));
        relay_heard(&mut c, "bob", &word("decline")).unwrap();
        assert_eq!(c.relay, None);
        // They stop: what we had and what they proposed both go
        let mut c = contact(Some(ours.clone()));
        relay_heard(&mut c, "bob", &offer("https://theirs.example", 2)).unwrap();
        relay_heard(&mut c, "bob", &word("off")).unwrap();
        assert!(c.relay.is_none() && c.relay_asked.is_none());
        assert!(relay_heard(&mut c, "bob", &word("off")).is_none());
    }

    #[test]
    fn what_is_received_is_kept_under_a_name_of_ours_and_over_nothing() {
        let mut raw = [0u8; 8];
        getrandom::getrandom(&mut raw).unwrap();
        let base = std::env::temp_dir()
            .join(format!("kast-test-media-{}", data_encoding::HEXLOWER.encode(&raw)));
        let dir = base.join("media");
        let names = |dir: &std::path::Path| -> Vec<String> {
            let mut names: Vec<String> = std::fs::read_dir(dir)
                .unwrap()
                .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
                .collect();
            names.sort();
            names
        };
        // The same picture twice: two files, neither over the other
        let first = save_received(&dir, b"one", "jpg", None).unwrap();
        let second = save_received(&dir, b"two", "jpg", None).unwrap();
        assert_ne!(first, second);
        assert_eq!(std::fs::read(&first).unwrap(), b"one");
        assert_eq!(std::fs::read(&second).unwrap(), b"two");
        for path in [&first, &second] {
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            let (stem, ext) = name.split_once('.').unwrap();
            assert!(stem.len() == 16 && stem.bytes().all(|b| b.is_ascii_hexdigit()), "{name}");
            assert_eq!(ext, "jpg");
            assert_eq!(path.parent(), Some(dir.as_path()));
        }
        // A file's own name comes after ours, and stays in the directory
        for given in ["../../.ssh/authorized_keys", "/etc/passwd", ".bashrc", "a\\b\u{202e}gpj.exe"]
        {
            let path = save_received(&dir, b"file", "bin", Some(given)).unwrap();
            assert_eq!(path.parent(), Some(dir.as_path()), "{given}");
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            let (ours, theirs) = name.split_once('-').unwrap();
            assert!(ours.len() == 16 && ours.bytes().all(|b| b.is_ascii_hexdigit()), "{name}");
            assert!(
                !theirs.contains(['/', '\\', '\u{202e}']) && !theirs.starts_with('.'),
                "{name}"
            );
        }
        assert_eq!(names(&dir).len(), 6);
        assert_eq!(names(&base), ["media"]);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode =
                |path: &std::path::Path| path.metadata().unwrap().permissions().mode() & 0o777;
            assert_eq!(mode(&first), 0o600);
            assert_eq!(mode(&dir), 0o700);
        }
        let _ = std::fs::remove_dir_all(base);
    }

    #[test]
    fn numbers_received_out_of_order_are_kept_within_bounds() {
        // Over a route: near what was received, or not from there
        let mut seen = Seen::default();
        assert!(seen.near(1) && seen.near(ROUTE_AHEAD));
        assert!(!seen.near(ROUTE_AHEAD + 1) && !seen.near(MAX_SEQ) && !seen.near(u64::MAX));
        seen.raise(500);
        assert!(seen.near(3) && seen.near(500 + ROUTE_AHEAD) && !seen.near(501 + ROUTE_AHEAD));
        seen.raise(u64::MAX - 5);
        assert!(seen.near(u64::MAX));

        // Every second number, each one a gap of its own: only so many are
        // kept, and what was received last is still known
        let mut seen = Seen::default();
        let count = MAX_GAPS as u64 + 5000;
        for n in 1..=count {
            seen.insert(n * 2);
            assert!(seen.extra.len() <= MAX_GAPS);
        }
        assert_eq!((seen.extra.len(), seen.floor), (MAX_GAPS, 2 * 5000));
        assert!(seen.contains(2 * count) && seen.contains(7) && !seen.contains(2 * count - 1));
        // A set that was kept before there was a limit
        let scattered: Vec<u64> = (1..=40_000u64).map(|n| n * 3).collect();
        let mut stored: Seen =
            serde_json::from_value(serde_json::json!({"floor": 0, "extra": scattered})).unwrap();
        stored.trim();
        assert_eq!(stored.extra.len(), MAX_GAPS);
        assert!(stored.contains(120_000) && !stored.contains(119_999));
        // In order, nothing is kept one by one at all
        let mut seen = Seen::default();
        for n in 1..=50_000 {
            seen.insert(n);
        }
        assert_eq!((seen.floor, seen.extra.len()), (50_000, 0));
    }

    #[test]
    fn a_reaction_is_emoji_and_nothing_else() {
        for emoji in [
            "👍",
            "❤️",
            "👍🏽",
            "👨‍👩‍👧‍👦",
            "🏳️‍🌈",
            "🇫🇷",
            "1️⃣",
            "#️⃣",
            "*\u{20e3}",
            "☺\u{fe0e}",
            "©️",
            "💯",
            "🔟",
            "⭐",
            "↩️",
            "🫶",
        ] {
            assert!(is_reaction(emoji), "{emoji}");
        }
        assert!(is_reaction(&"👍".repeat(16)));
        for not in [
            "",
            "a",
            "ok",
            "é",
            "中",
            // Digits and the signs of a key, without its cap
            "5",
            "1",
            "#",
            "1\u{fe0f}",
            "\u{20e3}",
            "٣",
            "①",
            "❶",
            "½",
            // Letters in a square or a circle are letters
            "🄰",
            "🅰",
            "Ⓜ",
            "ℹ️",
            // Spaces of every kind
            "👍 ",
            " 👍",
            "👍\u{a0}",
            "👍\u{3000}",
            "👍\u{2003}",
            "👍\n",
            "👍\t",
            // What changes how a line is laid out, or cannot be seen
            "\u{202e}👍",
            "👍\u{202e}",
            "👍\u{2066}",
            "👍\u{200b}",
            "👍\u{2060}",
            "👍\u{feff}",
            "👍\u{e0067}",
            "👍\u{7}",
            "👍\u{1b}[2J",
            "👍\u{301}",
            // A joiner or a selector with nothing before it
            "\u{200d}",
            "\u{fe0f}",
            "\u{200d}👍",
            // Text after an emoji
            "👍a",
            "👍 to message #5",
            "😀1",
        ] {
            assert!(!is_reaction(not), "{not:?}");
        }
        assert!(!is_reaction(&"👍".repeat(17)));
        assert!(!is_reaction(&"👍".repeat(5000)));
    }

    #[cfg(unix)]
    #[test]
    fn the_directories_of_a_profile_are_made_closed_to_others() {
        use std::os::unix::fs::PermissionsExt;
        let mut raw = [0u8; 8];
        getrandom::getrandom(&mut raw).unwrap();
        let base = std::env::temp_dir()
            .join(format!("kast-test-dirs-{}", data_encoding::HEXLOWER.encode(&raw)));
        let mode = |path: &std::path::Path| path.metadata().unwrap().permissions().mode() & 0o777;
        // A directory that is there, as its owner made it
        std::fs::create_dir_all(&base).unwrap();
        std::fs::set_permissions(&base, std::fs::Permissions::from_mode(0o755)).unwrap();
        // The directory of all profiles and a profile in it, both new
        let data = base.join("data");
        let profile = data.join("alice");
        private_dir(&profile).unwrap();
        assert_eq!(mode(&profile), 0o700);
        assert_eq!(mode(&data) & 0o077, 0, "{:o}", mode(&data));
        assert_eq!(mode(&base), 0o755);
        // A profile that was open to others is closed; what is above it stays
        std::fs::set_permissions(&profile, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::set_permissions(&data, std::fs::Permissions::from_mode(0o750)).unwrap();
        private_dir(&profile).unwrap();
        assert_eq!((mode(&profile), mode(&data)), (0o700, 0o750));
        let _ = std::fs::remove_dir_all(base);
    }

    #[test]
    fn fingerprints_compare_without_spaces_or_case() {
        assert_eq!(fingerprint("1fdc 6974 a8f9"), "1FDC6974A8F9");
    }
}

#[cfg(test)]
mod header_tests {
    use super::*;
    use serde_json::json;

    /// A record key as Veilid writes it, made of one repeated byte.
    fn record(n: u8) -> String {
        RecordKey::new(
            CRYPTO_KIND_VLD0,
            BareRecordKey::new(
                BareOpaqueRecordKey::new(&[n; 32]),
                Some(BareSharedSecret::new(&[n; 32])),
            ),
        )
        .to_string()
    }

    fn identity() -> String {
        PublicKey::new(CRYPTO_KIND_VLD0, BarePublicKey::new(&[7; 32])).to_string()
    }

    /// Check the header of a conversation's other side, as stored, when we
    /// have sent `sent` messages.
    fn side(stored: &serde_json::Value, sent: u64) -> AnyResult<PeerHeader> {
        let header: Header = serde_json::from_slice(stored.to_string().as_bytes())?;
        check_header(header, HeaderPrivate::default(), &Expect { slots: 128, sent, group: None })
    }

    /// Check a group member's header, as stored, with our head record `own`.
    fn member(
        stored: &serde_json::Value,
        private: HeaderPrivate,
        own: &str,
        sent: u64,
    ) -> AnyResult<PeerHeader> {
        let header: Header = serde_json::from_slice(stored.to_string().as_bytes())?;
        check_header(header, private, &Expect { slots: 128, sent, group: Some(own) })
    }

    fn plain() -> serde_json::Value {
        json!({"v": 3, "next": 5, "route": null, "id": identity(), "ack": 2, "main": 0})
    }

    fn with(field: &str, value: serde_json::Value) -> serde_json::Value {
        let mut header = plain();
        header[field] = value;
        header
    }

    #[test]
    fn a_header_as_both_clients_write_it_is_taken() {
        let header = side(&plain(), 2).unwrap();
        assert_eq!((header.next, header.ack, header.main, header.first), (5, 2, Some(0), 1));
        assert!(header.route.is_none() && header.pages.is_empty() && !header.left);
        // With pages and a route, and fields this version does not know
        let mut stored = with("pages", json!({"1": record(1), "2": record(2)}));
        stored["route"] = json!("AAEC");
        stored["sig"] = json!("of a later version");
        stored["next"] = json!(300);
        let header = side(&stored, 2).unwrap();
        assert_eq!(header.pages.len(), 2);
        assert_eq!(header.route.unwrap().1, vec![0, 1, 2]);
        // From before paging and read confirmations
        let old = json!({"v": 1, "next": 9, "id": identity()});
        let header = side(&old, 0).unwrap();
        assert_eq!((header.next, header.ack, header.main), (9, 0, None));
    }

    #[test]
    fn a_counter_out_of_range_is_refused() {
        for next in [json!(0), json!(u64::MAX), json!(MAX_SEQ + 1)] {
            assert!(side(&with("next", next), 2).is_err());
        }
        assert!(side(&with("next", json!(MAX_SEQ)), 2).is_ok());
    }

    #[test]
    fn a_field_of_the_wrong_type_is_refused() {
        for (field, value) in [
            ("next", json!(-1)),
            ("next", json!(1.5)),
            ("next", json!("5")),
            ("next", json!(null)),
            ("ack", json!(-3)),
            ("ack", json!("2")),
            ("main", json!("0")),
            ("main", json!(-1)),
            ("pages", json!([record(1)])),
            ("pages", json!({"one": record(1)})),
            ("pages", json!({"-1": record(1)})),
            ("pages", json!({"1": 5})),
            ("route", json!(7)),
            ("id", json!(null)),
            ("left", json!("yes")),
            ("first", json!("1")),
            ("acks", json!({"a": -1})),
            ("acks", json!([1])),
            ("v", json!(300)),
        ] {
            assert!(side(&with(field, value.clone()), 2).is_err(), "{field}: {value}");
        }
        // Not JSON, or not an object
        for stored in ["", "[]", "5", "{\"next\":1", "\u{0}"] {
            assert!(serde_json::from_slice::<Header>(stored.as_bytes()).is_err(), "{stored:?}");
        }
    }

    #[test]
    fn a_confirmation_of_what_was_never_sent_is_refused() {
        assert!(side(&plain(), 2).is_ok());
        assert!(side(&plain(), 1).is_err());
        assert!(side(&with("ack", json!(u64::MAX)), 1_000_000).is_err());
        // In a group, the confirmation is the one for our own head record
        let own = record(9);
        let stored =
            json!({"v": 3, "next": 5, "main": 0, "acks": {own.clone(): 4, record(8): 900}});
        assert_eq!(member(&stored, HeaderPrivate::default(), &own, 4).unwrap().ack, 4);
        assert!(member(&stored, HeaderPrivate::default(), &own, 3).is_err());
        // Another member's record says nothing about ours
        assert_eq!(member(&stored, HeaderPrivate::default(), &record(7), 0).unwrap().ack, 0);
    }

    #[test]
    fn pages_are_counted_ranged_and_parsed() {
        let last = page_of(MAX_SEQ, 128);
        assert!(side(&with("main", json!(last)), 2).is_ok());
        assert!(side(&with("main", json!(last + 1)), 2).is_err());
        assert!(side(&with("main", json!(u64::MAX)), 2).is_err());
        assert!(side(&with("pages", json!({last.to_string(): record(1)})), 2).is_ok());
        assert!(side(&with("pages", json!({(last + 1).to_string(): record(1)})), 2).is_err());
        assert!(side(&with("pages", json!({u64::MAX.to_string(): record(1)})), 2).is_err());
        let many = |n: u8| {
            let pages: serde_json::Map<String, serde_json::Value> =
                (1..=n).map(|p| (p.to_string(), json!(record(p)))).collect();
            with("pages", serde_json::Value::Object(pages))
        };
        assert!(side(&many(MAX_PEER_PAGES as u8), 2).is_ok());
        assert!(side(&many(MAX_PEER_PAGES as u8 + 1), 2).is_err());
        // A key that is not one, and the same record under two spellings
        for key in ["", "VLD0:", "nonsense", "VLD0:abc:def:ghi", "../../etc/passwd"] {
            assert!(side(&with("pages", json!({"1": key})), 2).is_err(), "{key:?}");
        }
        let bare = record(1).rsplit_once(':').unwrap().0.to_owned();
        assert!(side(&with("pages", json!({"1": record(1), "2": bare})), 2).is_err());
        assert!(side(&with("pages", json!({"1": record(1), "2": record(1)})), 2).is_err());
    }

    #[test]
    fn a_record_key_has_one_spelling() {
        let key = record(3);
        assert!(record_key(&key).is_ok());
        // Without the encryption key it is a key still, of an older record
        let bare = key.rsplit_once(':').unwrap().0;
        assert!(record_key(bare).is_ok());
        // Veilid also parses these, as the same record
        let no_kind = key.strip_prefix("VLD0:").unwrap();
        assert!(RecordKey::from_str(no_kind).is_ok());
        assert!(record_key(no_kind).is_err());
        assert!(record_key(&key.replace("VLD0:", "XXXX:")).is_err());
        assert!(record_key(&format!("{key} ")).is_err());
        assert!(record_key("VLD0:AAAA").is_err());
        assert!(record_key("").is_err());
        assert!(is_public_key(&identity()));
        assert!(!is_public_key(identity().strip_prefix("VLD0:").unwrap()));
        assert!(!is_public_key("VLD0:AAAA"));
        assert!(!is_public_key(""));
    }

    #[test]
    fn a_route_and_an_identity_must_parse() {
        assert!(side(&with("route", json!("not base64!")), 2).is_err());
        assert!(side(&with("route", json!("")), 2).unwrap().route.is_none());
        assert!(side(&with("id", json!("")), 2).is_err());
        assert!(side(&with("id", json!("VLD0:AAAA")), 2).is_err());
        assert!(side(&with("id", json!("\u{1b}[2J")), 2).is_err());
    }

    #[test]
    fn a_group_header_is_checked_too() {
        let own = record(9);
        let stored =
            |first: serde_json::Value| json!({"v": 3, "next": 50, "main": 0, "first": first});
        let none = HeaderPrivate::default;
        assert_eq!(member(&stored(json!(40)), none(), &own, 0).unwrap().first, 40);
        assert_eq!(member(&stored(json!(50)), none(), &own, 0).unwrap().first, 50);
        assert!(member(&stored(json!(51)), none(), &own, 0).is_err());
        assert!(member(&stored(json!(0)), none(), &own, 0).is_err());
        assert!(member(&stored(json!(u64::MAX)), none(), &own, 0).is_err());
        let left = json!({"v": 3, "next": 2, "main": 0, "left": true});
        assert!(member(&left, none(), &own, 0).unwrap().left);
        // A record with a number of subkeys this client cannot work with
        let header: Header = serde_json::from_value(plain()).unwrap();
        let expect = Expect { slots: 1, sent: 2, group: None };
        assert!(check_header(header, none(), &expect).is_err());
    }

    #[test]
    fn the_epoch_a_creator_names_is_checked() {
        let said = |ep: serde_json::Value| {
            let private: HeaderPrivate = serde_json::from_value(json!({ "ep": ep })).unwrap();
            check_listed(private)
        };
        let tag = head_tag(&record(1));
        let good = said(json!({"e": 7, "w": [tag, "no tag", tag]}));
        assert_eq!((good.epoch, good.writers.len()), (7, 1));
        assert!(good.writers.contains(&tag));
        assert_eq!(said(json!({"e": 0, "w": [tag]})).epoch, 0);
        assert_eq!(said(json!({"e": MAX_HEADER_COUNT + 1, "w": [tag]})).epoch, 0);
    }

    #[test]
    fn a_new_epoch_is_owed_to_every_member() {
        let mut group: Group = serde_json::from_value(json!({
            "gid": "g", "title": "team", "head": record(1), "head_owner": "", "slots": 128,
            "next_seq": 1, "admin": record(1),
            "members": {record(2): {"name": "ann"}, record(4): {"name": "gone", "left": true}},
            "old": {record(3): {"name": "bob"}},
        }))
        .unwrap();
        let contact = |id: &str| {
            json!({"id": id, "record": record(10), "writer": "", "side": 0, "identity": "",
                   "next_seq": 1})
        };
        let contacts: BTreeMap<String, Contact> = serde_json::from_value(
            json!({"ann": contact("a"), "bob": contact("b"), "gone": contact("c")}),
        )
        .unwrap();
        group.make_epoch(&contacts).unwrap();
        let first = group.keys.newest();
        assert!(group.keys.can_write() && first > 0);
        assert_eq!(group.keys.owed[0].to, ["a", "b"].map(String::from).into());
        let mut writers = [1, 2, 3].map(|n| head_tag(&record(n)));
        writers.sort();
        assert_eq!(group.keys.writers(), writers);
        // Kept as the profile is, and always further on
        let mut group: Group =
            serde_json::from_str(&serde_json::to_string(&group).unwrap()).unwrap();
        group.make_epoch(&contacts).unwrap();
        assert!(group.keys.newest() > first && group.keys.owed.len() == 2);
    }

    #[test]
    fn a_joining_head_must_be_a_record_nobody_has() {
        let group: Group = serde_json::from_value(json!({
            "gid": "g", "title": "team", "head": record(1), "head_owner": "", "slots": 128,
            "next_seq": 1, "admin": record(1),
            "members": {record(2): {"name": "ann"}},
            "old": {record(3): {"name": "bob"}},
            "removed": [record(4)],
        }))
        .unwrap();
        let profile: Profile = serde_json::from_value(json!({
            "contacts": {"ann": {
                "id": "c", "record": record(10), "writer": "", "side": 0, "identity": "",
                "next_seq": 1,
                "spill": {"main": 0, "pages": {"1": {"key": record(11), "owner": ""}}},
            }},
            "groups": {"team": group.clone(), "other": {
                "gid": "h", "title": "other", "head": record(12), "head_owner": "", "slots": 128,
                "next_seq": 1, "admin": record(20),
                "spill": {"main": 0, "pages": {"3": {"key": record(13), "owner": ""}}},
            }},
        }))
        .unwrap();
        assert!(joining_head(&profile, &group, &record(50)).is_ok());
        // Not a record key, or one in a spelling of its own
        for head in ["", "x", "VLD0:AAAA", record(50).strip_prefix("VLD0:").unwrap()] {
            assert!(joining_head(&profile, &group, head).is_err(), "{head:?}");
        }
        // Our own head here, a member's, one from before a move, a removed
        // member's; then our records elsewhere: a conversation, its extra
        // page, our head in another group and its extra page
        for taken in [1, 2, 3, 4, 10, 11, 12, 13] {
            assert!(joining_head(&profile, &group, &record(taken)).is_err(), "{taken}");
            // Nor under the same record's other spelling
            let bare = record(taken).rsplit_once(':').unwrap().0.to_owned();
            assert!(joining_head(&profile, &group, &bare).is_err(), "{taken} bare");
        }
        // The creator of another group is nothing of ours
        assert!(joining_head(&profile, &group, &record(20)).is_ok());
    }

    #[test]
    fn a_move_is_taken_only_from_the_creators_conversation() {
        let key = data_encoding::BASE64.encode(&[5u8; 32]);
        let joined = |via: Option<&str>| -> Group {
            serde_json::from_value(json!({
                "gid": "g", "title": "team", "head": record(1), "head_owner": "", "slots": 128,
                "next_seq": 1, "admin": record(2), "key": key, "via": via,
                "members": {record(2): {"name": "ann"}, record(3): {"name": "bob"}},
            }))
            .unwrap()
        };
        // The conversation the invitation came over, whatever it is called
        let group = joined(Some("conv-ann"));
        assert!(from_creator(&group, "conv-ann", "ann"));
        assert!(from_creator(&group, "conv-ann", "renamed"));
        // Another member, who knows the group's id and its key as well
        assert!(!from_creator(&group, "conv-bob", "bob"));
        assert!(!from_creator(&group, "conv-bob", "ann"));
        // A group joined with an earlier version: by the creator's entry
        let before = joined(None);
        assert!(from_creator(&before, "conv-ann", "ann"));
        assert!(!from_creator(&before, "conv-bob", "bob"));
        // Nobody moves a group of ours
        let mut ours = joined(Some("conv-ann"));
        ours.admin = ours.head.clone();
        assert!(!from_creator(&ours, "conv-ann", "ann"));

        let profile = Profile::default();
        let ctl = |admin: String, key: Option<&str>| GroupCtl {
            t: "move".into(),
            gid: "g".into(),
            admin,
            key: key.map(str::to_owned),
            ..Default::default()
        };
        assert!(check_move(&profile, &group, &ctl(record(9), Some(&key))).is_ok());
        // To a record that is not one, is ours, or is a member's
        for admin in [String::new(), "x".into(), record(1), record(2), record(3)] {
            assert!(check_move(&profile, &group, &ctl(admin, Some(&key))).is_err());
        }
        // To no key, or to something that is not a key
        assert!(check_move(&profile, &group, &ctl(record(9), None)).is_err());
        assert!(check_move(&profile, &group, &ctl(record(9), Some("AAAA"))).is_err());
        assert!(check_move(&profile, &group, &ctl(record(9), Some("not base64"))).is_err());
        // A group from before keys may move without one
        let mut keyless = joined(Some("conv-ann"));
        keyless.key = None;
        assert!(check_move(&profile, &keyless, &ctl(record(9), None)).is_ok());
        assert!(check_move(&profile, &keyless, &ctl(record(9), Some(&key))).is_ok());
        // What an earlier version stored still loads, and says nothing new
        let stored = serde_json::to_value(&before).unwrap();
        assert!(stored.get("via").is_none());
    }

    #[test]
    fn an_invitation_is_checked_and_kept_for_the_user_to_answer() {
        let key = data_encoding::BASE64.encode(&[5u8; 32]);
        let profile: Profile = serde_json::from_value(json!({
            "contacts": {"ann": {
                "id": "c", "record": record(10), "writer": "", "side": 0, "identity": "",
                "next_seq": 1,
            }},
        }))
        .unwrap();
        // What an earlier version stored has no invitations, and loads
        assert!(profile.contacts["ann"].invites.is_empty());
        let ctl = |change: &dyn Fn(&mut GroupCtl)| {
            let mut ctl = GroupCtl {
                t: "invite".into(),
                gid: "Zm9vYmFyYmF6cXV4".into(),
                name: "Family chat".into(),
                admin: record(2),
                slots: 128,
                key: Some(key.clone()),
                ..Default::default()
            };
            change(&mut ctl);
            check_invite(&profile, &ctl)
        };
        let invite = ctl(&|_| {}).unwrap();
        assert_eq!((invite.name.as_str(), invite.title.as_str()), ("Family-chat", "Family chat"));
        assert_eq!((invite.slots, invite.admin.clone()), (128, record(2)));
        // As the first versions sent it: no size, and no key
        assert_eq!(ctl(&|c| c.slots = 0).unwrap().slots, GROUP_SLOTS);
        assert_eq!(ctl(&|c| c.key = None).unwrap().key, None);
        // A size no record of a group has
        for slots in [1, 513, 4096, u16::MAX] {
            assert!(ctl(&|c| c.slots = slots).is_err(), "{slots}");
        }
        // A creator's record that is none, or is ours
        for admin in [String::new(), "x".into(), record(10)] {
            assert!(ctl(&|c| c.admin = admin.clone()).is_err(), "{admin}");
        }
        assert!(ctl(&|c| c.key = Some("AAAA".into())).is_err());
        for gid in ["", "a b", "../x", &"g".repeat(65)] {
            assert!(ctl(&|c| c.gid = gid.to_owned()).is_err(), "{gid}");
        }
        // The name is its sender's: cut, and nothing in it draws or is
        // more than a name to a shell
        let long = ctl(&|c| c.name = "x".repeat(5000)).unwrap();
        assert_eq!((long.title.len(), long.name.len()), (MAX_NAME, MAX_NAME));
        let odd = ctl(&|c| c.name = "\u{1b}[2J--rm $(x); `y` 'z' \u{202e}été\n".into()).unwrap();
        assert_eq!(odd.name, "2J-rm-x-y-z-été");
        assert!(!odd.title.chars().any(draws));
        assert_eq!(ctl(&|c| c.name = "-- ;|&".into()).unwrap().name, "group");
        assert_eq!(ctl(&|c| c.name = String::new()).unwrap().name, "group");
        assert_eq!(handle("..hidden.file."), "hidden.file");

        // Kept: a bounded number for one contact, each under a name of its own
        let mut held = Vec::new();
        let numbered = |n: usize| GroupInvite { gid: format!("g{n}"), ..invite.clone() };
        assert_eq!(keep_invite(&mut held, numbered(0)).unwrap().as_deref(), Some("Family-chat"));
        assert_eq!(keep_invite(&mut held, numbered(1)).unwrap().as_deref(), Some("Family-chat-2"));
        // Said again, with something else in it: one invitation still
        let again = GroupInvite { admin: record(3), ..numbered(1) };
        assert_eq!(keep_invite(&mut held, again).unwrap(), None);
        assert_eq!(held.len(), 2);
        assert_eq!((held[1].name.as_str(), held[1].admin.clone()), ("Family-chat-2", record(3)));
        for n in 2..MAX_INVITES {
            assert!(keep_invite(&mut held, numbered(n)).unwrap().is_some());
        }
        assert!(keep_invite(&mut held, numbered(100)).is_err());
        assert_eq!(held.len(), MAX_INVITES);
        let names: std::collections::HashSet<&str> = held.iter().map(|i| i.name.as_str()).collect();
        assert_eq!(names.len(), MAX_INVITES);
        // One that is already there can still be said again when it is full
        assert_eq!(keep_invite(&mut held, numbered(3)).unwrap(), None);
    }

    #[test]
    fn an_invite_code_is_checked_before_anything_is_kept() {
        let writer = Crypto::generate_keypair(CRYPTO_KIND_VLD0).unwrap();
        let code = |invite: serde_json::Value| {
            data_encoding::BASE64URL_NOPAD.encode(invite.to_string().as_bytes())
        };
        let plain = || {
            json!({"v": 3, "id": "Zm9vYmFyYmF6cXV4", "k": record(1), "hw": writer.to_string(), "n": 128,
                "i": identity(), "s": data_encoding::BASE64.encode(&[7; 32])})
        };
        let with = |field: &str, value: serde_json::Value| {
            let mut invite = plain();
            invite[field] = value;
            code(invite)
        };
        let profile = Profile::default();
        let (invite, key, pair) = check_code(&profile, &code(plain())).unwrap();
        assert_eq!((invite.n, key.to_string(), pair), (128, record(1), writer.clone()));
        // As pasted, and as the app pads it
        assert!(check_code(&profile, &format!("  {}==\n", code(plain()))).is_ok());
        // From before the number of subkeys was in the code
        let mut early = plain();
        early.as_object_mut().unwrap().remove("n");
        assert_eq!(check_code(&profile, &code(early)).unwrap().0.n, LEGACY_SIDE_SUBKEYS);
        assert_eq!(check_code(&profile, &with("n", json!(2))).unwrap().0.n, 2);
        assert_eq!(check_code(&profile, &with("n", json!(512))).unwrap().0.n, 512);

        // No subkeys to divide by, one that leaves no room for a message,
        // and more than a record has
        for n in [0, 1, 513, 8192, 8193, 65535] {
            assert!(check_code(&profile, &with("n", json!(n))).is_err(), "{n}");
        }
        for n in [json!(-1), json!(65536), json!("128"), json!(1.5), json!(null)] {
            assert!(check_code(&profile, &with("n", n.clone())).is_err(), "{n}");
        }
        for id in [json!(""), json!("a b"), json!("x/../y"), json!("i".repeat(65)), json!(1)] {
            assert!(check_code(&profile, &with("id", id.clone())).is_err(), "{id}");
        }
        // A record key has its encryption key, in the one spelling
        let bare = record(1).rsplit_once(':').unwrap().0.to_owned();
        for k in [json!(""), json!("x"), json!(bare), json!(record(1).to_lowercase()), json!(7)] {
            assert!(check_code(&profile, &with("k", k.clone())).is_err(), "{k}");
        }
        for w in [json!(""), json!("x"), json!(writer.key().to_string()), json!(null)] {
            assert!(check_code(&profile, &with("hw", w.clone())).is_err(), "{w}");
        }
        for (field, value) in
            [("s", json!("AAAA")), ("s", json!(null)), ("i", json!("x")), ("i", json!(null))]
        {
            assert!(check_code(&profile, &with(field, value.clone())).is_err(), "{field} {value}");
        }
        // Of another version, and which way it differs is said
        for (v, said) in [(1, "earlier"), (2, "earlier"), (4, "later"), (0, "not a valid")] {
            let refused = check_code(&profile, &with("v", json!(v))).err().unwrap().to_string();
            assert!(refused.contains(said), "{v}: {refused}");
        }
        for text in ["", "hello", "!!!", "e30", &"A".repeat(MAX_INVITE_CODE + 4)] {
            assert!(check_code(&profile, text).is_err(), "{text:.20}");
        }

        // A conversation we are in, or a record we write to under another id
        let known = |id: &str, own: String| -> Profile {
            serde_json::from_value(json!({"contacts": {"ann": {
                "id": id, "record": own, "writer": "", "side": 0, "identity": "", "next_seq": 1,
            }}}))
            .unwrap()
        };
        let again = check_code(&known("Zm9vYmFyYmF6cXV4", record(9)), &code(plain()));
        assert!(again.is_err_and(|e| e.to_string().contains("already part")));
        assert!(check_code(&known("other", record(1)), &code(plain())).is_err());
        assert!(check_code(&known("other", bare), &code(plain())).is_err());
        assert!(check_code(&known("other", record(9)), &code(plain())).is_ok());
    }

    #[test]
    fn unusable_members_are_left_out_not_fatal() {
        let entry = |h: &str, n: &str, w: Option<&str>| MemberEntry {
            h: h.to_owned(),
            n: n.to_owned(),
            w: w.map(str::to_owned),
        };
        let long = "x".repeat(500);
        let private = HeaderPrivate {
            members: vec![
                entry(&record(1), "ann", Some("0123456789abcdef")),
                entry("not a record", "bad", None),
                entry(&record(1), "ann again", None),
                entry(&record(2), &long, Some("not a tag")),
                entry(&record(3), "\u{7}\n", None),
            ],
            name: Some("team".into()),
            removed: vec![record(4), "rubbish".into()],
            moved: Some("zz".into()),
            ..Default::default()
        };
        let stored = json!({"v": 3, "next": 1});
        let listed = member(&stored, private, &record(9), 0).unwrap().listed;
        let names: Vec<&str> = listed.members.iter().map(|m| m.n.as_str()).collect();
        assert_eq!(names, ["ann", &long[..MAX_NAME], "?"]);
        assert_eq!(listed.ignored, 2);
        assert_eq!(listed.members[0].w.as_deref(), Some("0123456789abcdef"));
        assert_eq!(listed.members[1].w, None);
        assert_eq!(listed.removed, vec![record(4)]);
        assert_eq!(listed.moved, None);
        // More members than a group may have
        let crowd = HeaderPrivate {
            members: (0..=255u8)
                .flat_map(|a| [(a, 0u8), (a, 1)])
                .map(|(a, b)| {
                    let mut raw = [a; 32];
                    raw[0] = b;
                    let key = RecordKey::new(
                        CRYPTO_KIND_VLD0,
                        BareRecordKey::new(BareOpaqueRecordKey::new(&raw), None),
                    );
                    entry(&key.to_string(), "m", None)
                })
                .collect(),
            ..Default::default()
        };
        let listed = member(&stored, crowd, &record(9), 0).unwrap().listed;
        assert_eq!((listed.members.len(), listed.ignored), (MAX_MEMBERS, 512 - MAX_MEMBERS));
    }

    fn header(next: u64, main: Option<u64>, pages: &[u64]) -> PeerHeader {
        PeerHeader {
            next,
            main,
            pages: pages.iter().map(|p| (*p, record_key(&record(*p as u8)).unwrap())).collect(),
            first: 1,
            ..Default::default()
        }
    }

    #[test]
    fn what_is_kept_is_a_page_per_record_whatever_the_counter() {
        // A plain ring keeps the last page's worth
        let ring = header(1000, None, &[]);
        assert_eq!(ring.kept(128), vec![(873, 999)]);
        assert_eq!(header(5, None, &[]).kept(128), vec![(1, 4)]);
        assert_eq!(header(1, None, &[]).kept(128), vec![]);
        // A ring that holds page 0, and extra records for pages 5 and 6
        let paged = header(127 * 6 + 10, Some(0), &[5, 6]);
        assert_eq!(paged.kept(128), vec![(1, 127), (636, 771)]);
        // The largest counter there is: still three short ranges
        let far = header(MAX_SEQ, Some(0), &[7, page_of(MAX_SEQ - 1, 128)]);
        let kept = far.kept(128);
        assert_eq!(kept.len(), 3);
        assert!(kept.iter().all(|(from, to)| to - from < 127));
        assert_eq!(kept[2].1, MAX_SEQ - 1);
        // A page beyond the counter holds nothing
        assert_eq!(header(10, Some(0), &[3]).kept(128), vec![(1, 9)]);
        // A group's record starts at `first`
        let moved = PeerHeader { first: 900, ..header(1000, None, &[]) };
        assert_eq!(moved.kept(128), vec![(900, 999)]);
    }

    #[test]
    fn the_lost_range_is_worked_out_without_walking_it() {
        // Nothing received, and a counter as far away as it can be
        let far = header(MAX_SEQ, None, &[]);
        let mut seen = Seen::default();
        let wanted = far.wanted(&seen, 128);
        assert_eq!(wanted.len(), 127);
        assert_eq!((wanted[0], wanted[126]), (MAX_SEQ - 127, MAX_SEQ - 1));
        // Before anything arrives, what the writer gave up is counted lost
        assert_eq!(far.settle(&mut seen, 128), MAX_SEQ - 128);
        assert_eq!(seen.floor, MAX_SEQ - 128);
        assert!(seen.extra.is_empty());
        // Once the rest has arrived the floor is the last number
        for seq in wanted {
            seen.insert(seq);
        }
        assert_eq!(far.settle(&mut seen, 128), 0);
        assert_eq!(seen.floor, MAX_SEQ - 1);
        assert!(far.wanted(&seen, 128).is_empty());
    }

    #[test]
    fn gaps_between_pages_are_lost_once_what_is_before_them_arrived() {
        // Ring: page 0. Extra records: pages 5 and 6. Pages 1 to 4 were given up
        let paged = header(127 * 6 + 10, Some(0), &[5, 6]);
        let mut seen = Seen { floor: 10, extra: BTreeSet::new() };
        let wanted = paged.wanted(&seen, 128);
        assert_eq!(wanted.len(), 117 + 136);
        assert_eq!((wanted[0], wanted[116], wanted[117]), (11, 127, 636));
        // Message 50 has not reached the network yet: nothing after it is
        // given up, though later messages are taken
        for seq in wanted.iter().filter(|s| **s != 50) {
            seen.insert(*seq);
        }
        assert_eq!(paged.settle(&mut seen, 128), 0);
        assert_eq!(seen.floor, 49);
        assert_eq!(paged.wanted(&seen, 128), vec![50]);
        // It arrives: the four pages in between are counted as lost
        seen.insert(50);
        assert_eq!(paged.settle(&mut seen, 128), 4 * 127);
        assert_eq!(seen.floor, 127 * 6 + 9);
        assert!(seen.extra.is_empty());
        // A message that came over the route and is no longer kept is not lost
        let mut seen = Seen { floor: 127, extra: BTreeSet::from([200, 636]) };
        assert_eq!(paged.settle(&mut seen, 128), 4 * 127 - 1);
        assert_eq!(seen.floor, 636);
        for seq in paged.wanted(&seen, 128) {
            seen.insert(seq);
        }
        assert_eq!(paged.settle(&mut seen, 128), 0);
        assert_eq!(seen.floor, 127 * 6 + 9);
    }

    #[test]
    fn a_header_that_went_back_changes_nothing() {
        let stale = header(20, Some(0), &[]);
        let mut seen = Seen { floor: 500, extra: BTreeSet::from([600]) };
        assert!(stale.wanted(&seen, 128).is_empty());
        assert_eq!(stale.settle(&mut seen, 128), 0);
        assert_eq!((seen.floor, seen.extra.len()), (500, 1));
    }

    #[test]
    fn the_largest_number_does_not_overflow() {
        let mut seen = Seen::default();
        seen.raise(u64::MAX);
        assert_eq!(seen.floor, u64::MAX);
        seen.insert(u64::MAX);
        seen.insert(5);
        assert!(seen.contains(u64::MAX) && seen.extra.is_empty());
        let mut seen = Seen { floor: u64::MAX - 1, extra: BTreeSet::new() };
        seen.insert(u64::MAX);
        assert_eq!(seen.floor, u64::MAX);
        // A floor left in a profile by an earlier version
        let far = header(MAX_SEQ, Some(0), &[]);
        assert!(far.wanted(&seen, 128).is_empty());
        assert_eq!(far.settle(&mut seen, 128), 0);
    }
}

/// Tests that run Veilid itself, without attaching it to the network: what
/// it does with records that are open is what the client has to allow for.
#[cfg(test)]
mod record_tests {
    use super::*;

    /// A node with a profile of its own in a fresh directory, never attached.
    pub(super) async fn offline(name: &str) -> (Node, PathBuf) {
        let mut raw = [0u8; 8];
        getrandom::getrandom(&mut raw).unwrap();
        let dir = std::env::temp_dir()
            .join(format!("kast-test-{name}-{}", data_encoding::HEXLOWER.encode(&raw)));
        private_dir(&dir).unwrap();
        let config = VeilidConfig {
            program_name: "kast-test".into(),
            namespace: name.into(),
            protected_store: VeilidConfigProtectedStore {
                always_use_insecure_storage: true,
                directory: dir.join("protected_store").to_string_lossy().to_string(),
                ..Default::default()
            },
            table_store: VeilidConfigTableStore {
                directory: dir.join("table_store").to_string_lossy().to_string(),
                ..Default::default()
            },
            ..Default::default()
        };
        let (tx, updates) = mpsc::unbounded_channel();
        let callback: UpdateCallback = Arc::new(move |update| {
            let _ = tx.send(update);
        });
        let api = Box::pin(api_startup(callback, config)).await.unwrap();
        let rc = api.routing_context().unwrap();
        let node = Node {
            api,
            rc,
            updates,
            profile_path: dir.join("profile.json"),
            profile: Profile::default(),
            media_dir: dir.join("media"),
            opened: Default::default(),
            said: Default::default(),
            _lock: lock_profile(&dir).unwrap(),
            psk: Default::default(),
        };
        (node, dir)
    }

    /// Whether writing to a record fails because it has no writer. Offline,
    /// a write that is allowed ends some other way.
    async fn unwritable(node: &Node, key: &RecordKey) -> bool {
        match node.rc.set_dht_value(key.clone(), 0, b"x".to_vec(), None).await {
            Err(e) => e.to_string().contains("not writable"),
            Ok(_) => false,
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_record_of_ours_named_by_a_peer_is_not_opened_over() {
        let (node, dir) = offline("own").await;
        let desc = node
            .rc
            .create_dht_record(CRYPTO_KIND_VLD0, DHTSchema::dflt(4).unwrap(), None)
            .await
            .unwrap();
        let key = desc.key();
        let bare = RecordKey::from_opaque(key.opaque(), None);
        let other_secret =
            RecordKey::from_opaque(key.opaque(), Some(BareSharedSecret::new(&[9; 32])));
        assert!(!unwritable(&node, &key).await);

        // Open here for writing: refused under every spelling of its key
        node.created(&key);
        for named in [&key, &bare, &other_secret] {
            assert!(node.is_ours(named));
            assert!(node.open_theirs(named).await.is_err());
        }
        assert!(!unwritable(&node, &key).await);
        // Nor is it closed by the path that reads a picture's records
        node.close_theirs(&bare).await;
        assert!(!unwritable(&node, &key).await);
        let listed = format!("{bare},{bare}");
        assert!(dht_get(&node, &listed, 40).await.is_err());
        assert!(!unwritable(&node, &key).await);

        // Known from the profile only, not open: refused as well
        node.opened.lock().unwrap().clear();
        assert!(!node.is_ours(&bare));
        let mut node = node;
        node.profile = serde_json::from_value(serde_json::json!({
            "groups": {"team": {
                "gid": "g", "title": "team", "head": key.to_string(), "head_owner": "",
                "slots": 4, "next_seq": 1, "admin": key.to_string(),
            }},
        }))
        .unwrap();
        assert!(node.is_ours(&bare));
        assert!(node.open_theirs(&bare).await.is_err());
        assert!(!unwritable(&node, &key).await);

        // What Veilid does when the record is opened again all the same,
        // as this client did before: our keypair is gone from it
        let _ = node.rc.open_dht_record(bare.clone(), None, None).await.unwrap();
        assert!(unwritable(&node, &key).await);

        node.shutdown().await;
        let _ = std::fs::remove_dir_all(dir);
    }
}

#[cfg(test)]
mod invite_tests {
    use super::*;

    #[tokio::test(flavor = "multi_thread")]
    async fn a_record_has_to_be_laid_out_as_its_invite_says() {
        let (mut node, dir) = record_tests::offline("layout").await;
        let writer = Crypto::generate_keypair(CRYPTO_KIND_VLD0).unwrap();
        let member = node.api.generate_member_id(&writer.key()).unwrap().value();
        let other = Crypto::generate_keypair(CRYPTO_KIND_VLD0).unwrap();
        let other = node.api.generate_member_id(&other.key()).unwrap().value();
        let entry = |who: &BareMemberId, m_cnt| DHTSchemaSMPLMember { m_key: who.clone(), m_cnt };
        let smpl = |o_cnt, m_cnt| DHTSchema::smpl(o_cnt, vec![entry(&member, m_cnt)]).unwrap();
        assert!(check_layout(&smpl(128, 1), &member, 128).is_ok());
        assert!(check_layout(&smpl(32, 1), &member, 32).is_ok());
        // Fewer subkeys than the invite says, or more, on either side
        for (o_cnt, m_cnt, said) in [(128, 1, 32), (4, 1, 128), (128, 128, 128), (128, 2, 128)] {
            assert!(check_layout(&smpl(o_cnt, m_cnt), &member, said).is_err());
        }
        // One writer only, a writer who is not us, or a third one
        assert!(check_layout(&DHTSchema::dflt(128).unwrap(), &member, 128).is_err());
        assert!(check_layout(&smpl(128, 1), &other, 128).is_err());
        let three = DHTSchema::smpl(128, vec![entry(&member, 1), entry(&other, 1)]).unwrap();
        assert!(check_layout(&three, &member, 128).is_err());

        // Through `accept`: a record of four subkeys a side, and an invite
        // that says 128. Nothing is kept of it.
        let desc = node.rc.create_dht_record(CRYPTO_KIND_VLD0, smpl(4, 1), None).await.unwrap();
        node.rc.close_dht_record(desc.key()).await.unwrap();
        let code = |n: u32| {
            let invite = serde_json::json!({
                "v": 3, "id": "Zm9vYmFyYmF6cXV4", "k": desc.key().to_string(),
                "hw": writer.to_string(), "n": n, "i": writer.key().to_string(),
                "s": data_encoding::BASE64.encode(&[7; 32]),
            });
            data_encoding::BASE64URL_NOPAD.encode(invite.to_string().as_bytes())
        };
        let refused = node.accept("ann", &code(128)).await.unwrap_err().to_string();
        assert!(refused.contains("not laid out as the invite says"), "{refused}");
        for n in [0, 1, 8193] {
            let refused = node.accept("ann", &code(n)).await.unwrap_err().to_string();
            assert!(refused.contains("cannot hold"), "{refused}");
        }
        assert!(node.profile.contacts.is_empty());
        assert!(!node.profile_path.exists());
        assert!(node.opened.lock().unwrap().is_empty());

        node.shutdown().await;
        let _ = std::fs::remove_dir_all(dir);
    }
}

#[cfg(test)]
mod layer_tests {
    use super::*;
    use serde_json::json;

    fn message(seq: u64, text: &str) -> Message {
        serde_json::from_value(json!({"seq": seq, "ts": now_ms(), "text": text})).unwrap()
    }

    /// A conversation as kept by one side, with a shared-secret layer or none.
    fn contact(layer: bool) -> Contact {
        let mut contact: Contact = serde_json::from_value(json!({
            "id": "conv", "record": "", "writer": "", "side": 0, "identity": "", "next_seq": 1,
        }))
        .unwrap();
        if layer {
            contact.extra = Some(ExtraConf {
                kind: "psk".into(),
                secret: Some("a secret of some length".into()),
                ..Default::default()
            });
        }
        contact
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn with_a_layer_set_a_call_or_a_reaction_outside_it_is_not_taken() {
        let (node, dir) = record_tests::offline("layer").await;
        let ring =
            format!("{CALL_PREFIX}{}", json!({"t": "ring", "id": "0123456789abcdef".repeat(2)}));
        let reaction = json!({"s": 3, "a": 1, "e": "👍"});
        let with = contact(true);
        let conf = with.extra.clone().unwrap();

        // No layer here: a call and a reaction are taken as they come
        let plain = through_layer(&node, &contact(false), &message(1, &ring));
        assert!(!plain.outside && plain.mark.is_empty());
        assert_eq!(not_taken_outside(&plain.msg), Some("a call message"));

        // A layer, and the message beside it
        let outside = through_layer(&node, &with, &message(1, &ring));
        assert!(outside.outside && outside.mark.contains("NOT protected"));
        assert_eq!(not_taken_outside(&outside.msg), Some("a call message"));
        let mut reacted = message(2, "");
        reacted.rx = Some(reaction.clone());
        let outside = through_layer(&node, &with, &reacted);
        assert!(outside.outside);
        assert_eq!(not_taken_outside(&outside.msg), Some("a reaction"));
        // Text beside the layer is still shown, with the mark before it
        let outside = through_layer(&node, &with, &message(3, "hello"));
        assert!(outside.outside && outside.mark.contains("NOT protected"));
        assert_eq!(not_taken_outside(&outside.msg), None);

        // Inside the layer both count, and nothing beside it does
        let mut sealed = message(4, "beside the layer");
        sealed.x = Some(seal_extra(&node, &with, &conf, 4, &ring, None).unwrap());
        sealed.rx = Some(reaction.clone());
        let inside = through_layer(&node, &with, &sealed);
        assert!(!inside.outside && inside.mark.contains("shared secret"));
        assert_eq!(inside.msg.text, ring);
        assert!(inside.msg.rx.is_none());

        // A layer that does not open: nothing of the message is taken, the
        // reaction beside it least of all
        let mut broken = sealed.clone();
        broken.seq = 5;
        let unread = through_layer(&node, &with, &broken);
        assert!(unread.mark.contains("cannot be read"), "{}", unread.mark);
        assert!(unread.msg.text.is_empty() && unread.msg.rx.is_none() && unread.msg.re.is_none());
        // What a contact writes where a nonce or a key belongs is an error,
        // nothing worse
        for (n, d) in [("", ""), ("AAAA", "AAAA"), ("not base64", "x"), (&"A".repeat(4000), "AAAA")]
        {
            let mut odd = sealed.clone();
            odd.x = Some(Extra { t: "psk".into(), n: n.into(), e: String::new(), d: d.into() });
            let unread = through_layer(&node, &with, &odd);
            assert!(unread.mark.contains("cannot be read"), "{}", unread.mark);
        }

        // Through a conversation: the ring outside the layer is not
        // answered, the one inside it is
        let key = node
            .rc
            .create_dht_record(CRYPTO_KIND_VLD0, DHTSchema::dflt(4).unwrap(), None)
            .await
            .unwrap()
            .key();
        let mut chat = Chat {
            node,
            name: "ann".into(),
            contact: with.clone(),
            key,
            in_key: None,
            own_route: None,
            peer_route: None,
            ack_sent: 0,
            pending_ctl: Vec::new(),
            pending_calls: Vec::new(),
            pending_profile: None,
            pending_relay: None,
            sync_error: None,
        };
        chat.deliver(&message(1, &ring), "route").unwrap();
        chat.deliver(&reacted, "route").unwrap();
        assert!(chat.pending_calls.is_empty());
        // Both are counted as received all the same
        assert!(chat.contact.seen.contains(1) && chat.contact.seen.contains(2));
        chat.deliver(&sealed, "route").unwrap();
        assert_eq!(chat.pending_calls, ["0123456789abcdef".repeat(2)]);
        // A ring that names no call is not one
        let mut odd = message(6, "");
        let named = format!("{CALL_PREFIX}{}", json!({"t": "ring", "id": "x\u{1b}[2J"}));
        odd.x = Some(seal_extra(&chat.node, &with, &conf, 6, &named, None).unwrap());
        chat.deliver(&odd, "route").unwrap();
        assert_eq!(chat.pending_calls.len(), 1);
        // Without a layer a ring is answered, as the documents say
        chat.contact.extra = None;
        chat.pending_calls.clear();
        chat.deliver(&message(7, &ring), "route").unwrap();
        assert_eq!(chat.pending_calls.len(), 1);

        chat.node.shutdown().await;
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_shared_secret_is_stretched_once_for_a_conversation() {
        let (node, dir) = record_tests::offline("psk").await;
        let with = contact(true);
        let conf = with.extra.clone().unwrap();
        let secret = conf.secret.clone().unwrap();

        let key = psk_key(&node, "conv", &secret).unwrap();
        assert_eq!(node.psk.lock().unwrap().len(), 1);
        assert_eq!(psk_key(&node, "conv", &secret).unwrap(), key);
        // It is the key that was kept which is given, not one worked out
        // again: put another in its place, and that one comes back
        let known = ("conv".to_owned(), secret.clone());
        let other = psk_key(&node, "elsewhere", &secret).unwrap();
        assert_ne!(other, key);
        node.psk.lock().unwrap().insert(known.clone(), other.clone());
        assert_eq!(psk_key(&node, "conv", &secret).unwrap(), other);
        node.psk.lock().unwrap().clear();
        assert_eq!(psk_key(&node, "conv", &secret).unwrap(), key);
        assert_eq!(node.psk.lock().unwrap().len(), 1);

        // Messages, readable and not, add nothing
        for seq in 1..=20 {
            let mut msg = message(seq, "");
            msg.x = Some(seal_extra(&node, &with, &conf, seq, "hello", None).unwrap());
            assert_eq!(through_layer(&node, &with, &msg).msg.text, "hello");
            msg.seq += 100;
            assert!(through_layer(&node, &with, &msg).mark.contains("cannot be read"));
        }
        assert_eq!(node.psk.lock().unwrap().len(), 1);

        // The key that was kept is the key anyone works out: what is sealed
        // with it opens for a program that has just started
        let mut msg = message(30, "");
        msg.x = Some(seal_extra(&node, &with, &conf, 30, "kept", None).unwrap());
        node.psk.lock().unwrap().clear();
        assert_eq!(through_layer(&node, &with, &msg).msg.text, "kept");
        // What is asked for inside the layer is read as if asked for outside
        let asked = Inner {
            c: with.id.clone(),
            seq: 31,
            text: String::new(),
            m: None,
            re: None,
            rx: None,
            d: Some(7),
            p: None,
            r: None,
        };
        let mut msg = message(31, "");
        msg.x = Some(seal_inner(&node, &with, &conf, &asked).unwrap());
        let read = through_layer(&node, &with, &msg);
        assert_eq!(read.msg.d, Some(7));
        assert!(!read.outside);
        // Made for another message, it asks for nothing
        let mut moved = message(32, "");
        moved.x = msg.x.clone();
        assert_eq!(through_layer(&node, &with, &moved).msg.d, None);
        // Another secret, or another conversation, has another key
        assert_ne!(psk_key(&node, "conv", "another secret entirely").unwrap(), key);
        assert_ne!(psk_key(&node, "other", &secret).unwrap(), key);
        assert_eq!(node.psk.lock().unwrap().len(), 3);

        node.shutdown().await;
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_route_message_numbered_far_ahead_is_left_for_the_dht() {
        let (node, dir) = record_tests::offline("ahead").await;
        let ours = Crypto::generate_keypair(CRYPTO_KIND_VLD0).unwrap();
        let theirs = Crypto::generate_keypair(CRYPTO_KIND_VLD0).unwrap();
        let side = |own: &KeyPair, peer: &KeyPair| -> Contact {
            serde_json::from_value(json!({
                "id": "conv", "record": "", "writer": "", "side": 0, "next_seq": 1,
                "identity": own.to_string(), "peer_identity": peer.key().to_string(),
            }))
            .unwrap()
        };
        let (mut mine, mut peer) = (side(&ours, &theirs), side(&theirs, &ours));
        peer.side = 1;
        key_tests::acquaint(&node.api, &mut mine, &mut peer);
        // As the contact sends them over a route, sealed and signed
        let mut sealed = |seq: u64| {
            let plain = serde_json::to_vec(&message(seq, "hello")).unwrap();
            seal(&node.api, &mut peer, seq, &plain).unwrap()
        };
        let (one, two, three) = (sealed(1), sealed(2), sealed(3));
        let ahead = sealed(1 + ROUTE_AHEAD);
        // Looked at for its number before anything else
        let far = |q: u64| Envelope { q, ..ahead.clone() };
        let numbers = [2 + ROUTE_AHEAD, 5000, 1 << 40, MAX_SEQ].map(far);
        let sent = [one.clone(), three, ahead.clone()].into_iter().chain(numbers).chain([two, one]);
        let calls: Vec<VeilidUpdate> = sent
            .map(|e| {
                let id = OperationId::new(e.q);
                let direct = serde_json::to_vec(&Direct { c: "conv".into(), e }).unwrap();
                VeilidUpdate::AppCall(Box::new(VeilidAppCall::new(None, None, direct, id)))
            })
            .collect();
        let key = node
            .rc
            .create_dht_record(CRYPTO_KIND_VLD0, DHTSchema::dflt(4).unwrap(), None)
            .await
            .unwrap()
            .key();
        let mut chat = Chat {
            node,
            name: "ann".into(),
            contact: mine,
            key,
            in_key: None,
            own_route: None,
            peer_route: None,
            ack_sent: 0,
            pending_ctl: Vec::new(),
            pending_calls: Vec::new(),
            pending_profile: None,
            pending_relay: None,
            sync_error: None,
        };
        for call in calls {
            chat.handle_update(call).await.unwrap();
        }
        let seen = &chat.contact.seen;
        assert_eq!(seen.floor, 3);
        assert_eq!(seen.extra.iter().copied().collect::<Vec<u64>>(), [1 + ROUTE_AHEAD]);
        for far in [2 + ROUTE_AHEAD, 5000, 1 << 40, MAX_SEQ] {
            assert!(!seen.contains(far), "{far}");
        }

        chat.node.shutdown().await;
        let _ = std::fs::remove_dir_all(dir);
    }
}

#[cfg(test)]
mod pgp_tests {
    use super::*;
    use std::path::Path;
    use std::process::{Command, Stdio};

    const ALICE: &str = "301852EFAB1DB6EC4A2A289E5CFA228F927199D2";
    const BOB: &str = "3F93D85025B2D3982B911D7E03A8C3CEAE690846";

    fn lines(status: &[&str]) -> Vec<String> {
        status.iter().map(|line| (*line).to_owned()).collect()
    }

    /// What gpg 2.4.7 says for a message Bob signed and encrypted to Alice.
    fn good() -> Vec<&'static str> {
        vec![
            "ENC_TO D3CE6437708AF109 18 0",
            "KEY_CONSIDERED 301852EFAB1DB6EC4A2A289E5CFA228F927199D2 0",
            "DECRYPTION_KEY F959E5693083DBEDB098C78ED3CE6437708AF109 301852EFAB1DB6EC4A2A289E5CFA228F927199D2 u",
            "BEGIN_DECRYPTION",
            "DECRYPTION_INFO 2 9 0",
            "PLAINTEXT 62 1798237416 ",
            "PLAINTEXT_LENGTH 33",
            "NEWSIG",
            "KEY_CONSIDERED 3F93D85025B2D3982B911D7E03A8C3CEAE690846 0",
            "SIG_ID zJEGnGjzW53lBn1dOKs2a9oa1DM 2026-12-25 1798237416",
            "GOODSIG 03A8C3CEAE690846 Bob <bob@kast.test>",
            "VALIDSIG 3F93D85025B2D3982B911D7E03A8C3CEAE690846 2026-12-25 1798237416 0 4 0 22 10 00 3F93D85025B2D3982B911D7E03A8C3CEAE690846",
            "TRUST_UNDEFINED 0 pgp",
            "DECRYPTION_OKAY",
            "GOODMDC",
            "END_DECRYPTION",
        ]
    }

    /// The good transcript with one line replaced by others.
    fn but(line: &str, with: &[&'static str]) -> Vec<String> {
        let mut out = Vec::new();
        for kept in good() {
            if kept.starts_with(line) {
                out.extend(with.iter().map(|w| (*w).to_owned()));
            } else {
                out.push(kept.to_owned());
            }
        }
        out
    }

    #[test]
    fn a_signed_and_encrypted_message_is_taken() {
        assert_eq!(pgp_verdict(&lines(&good()), BOB), Ok(()));
        assert_eq!(
            pgp_verdict(&lines(&good()), "3f93 d850 25b2 d398 2b91  1d7e 03a8 c3ce ae69 0846"),
            Ok(())
        );
        // Signed with a subkey: the contact is known by the primary key
        let sub = but(
            "VALIDSIG",
            &["VALIDSIG AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA 2026-12-25 1798237416 0 4 0 22 10 00 3F93D85025B2D3982B911D7E03A8C3CEAE690846"],
        );
        assert_eq!(pgp_verdict(&sub, BOB), Ok(()));
    }

    #[test]
    fn the_signer_must_be_the_contact() {
        assert!(pgp_verdict(&lines(&good()), ALICE).is_err());
        assert!(pgp_verdict(&lines(&good()), "").is_err());
        assert!(pgp_verdict(&lines(&good()), "03A8C3CEAE690846").is_err());
        // A fingerprint somewhere else in the line is not the signer
        let elsewhere = but(
            "VALIDSIG",
            &["VALIDSIG AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA 2026-12-25 3F93D85025B2D3982B911D7E03A8C3CEAE690846 0 4 0 22 10 00 BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"],
        );
        assert!(pgp_verdict(&elsewhere, BOB).is_err());
    }

    #[test]
    fn a_signature_gpg_marks_down_is_refused_though_it_says_validsig() {
        // As gpg prints them, with exit status 0 for the first two
        let expired = but("GOODSIG", &["KEYEXPIRED 1798237433", "EXPKEYSIG 03A8C3CEAE690846 Bob"]);
        let revoked = but("GOODSIG", &["REVKEYSIG 03A8C3CEAE690846 Bob"]);
        let old = but("GOODSIG", &["EXPSIG 03A8C3CEAE690846 Bob"]);
        let bad = but("GOODSIG", &["BADSIG 03A8C3CEAE690846 Bob"]);
        let unknown = but("GOODSIG", &["ERRSIG 03A8C3CEAE690846 22 10 00 1798237436 9 -"]);
        for status in [expired, revoked, old, bad, unknown] {
            assert!(status.iter().any(|l| l.starts_with("VALIDSIG")));
            assert!(pgp_verdict(&status, BOB).is_err(), "{status:?}");
        }
        // A good signature next to one that is not
        let mut two = lines(&good());
        two.insert(13, "BADSIG 03A8C3CEAE690846 Bob".into());
        assert!(pgp_verdict(&two, BOB).is_err());
    }

    #[test]
    fn a_message_that_was_not_encrypted_to_us_is_refused() {
        // Only signed: gpg --decrypt prints it and ends without an error
        let signed_only: Vec<String> = lines(&good())
            .into_iter()
            .filter(|l| l.starts_with("PLAINTEXT") || l.contains("SIG"))
            .collect();
        assert_eq!(pgp_verdict(&signed_only, BOB), Err("it is not encrypted".into()));
        // Encrypted with a passphrase, not to a key
        let symmetric = but("DECRYPTION_KEY", &["NEED_PASSPHRASE_SYM 9 3 10"]);
        assert!(pgp_verdict(&symmetric, BOB).is_err());
        // Encrypted but not signed
        let unsigned: Vec<String> =
            lines(&good()).into_iter().filter(|l| !l.contains("SIG")).collect();
        assert_eq!(pgp_verdict(&unsigned, BOB), Err("it is not signed".into()));
        // An encrypted message from anyone, then a signed one that was
        // never encrypted: the signature lies outside the decryption
        let mut appended: Vec<String> =
            lines(&good()).into_iter().filter(|l| !l.contains("SIG")).collect();
        appended.extend(lines(&[
            "NEWSIG",
            "GOODSIG 03A8C3CEAE690846 Bob <bob@kast.test>",
            "VALIDSIG 3F93D85025B2D3982B911D7E03A8C3CEAE690846 2026-12-25 1798237416 0 4 0 22 10 00 3F93D85025B2D3982B911D7E03A8C3CEAE690846",
        ]));
        assert!(pgp_verdict(&appended, BOB).is_err());
        let failed = but("DECRYPTION_OKAY", &["DECRYPTION_FAILED"]);
        assert!(pgp_verdict(&failed, BOB).is_err());
        assert!(pgp_verdict(&[], BOB).is_err());
    }

    /// A keyring of its own with one key pair, for a person in a test.
    struct Ring {
        home: PathBuf,
        fpr: String,
    }

    fn tool(home: &Path, args: &[&str], input: &[u8]) -> Vec<u8> {
        use std::io::Write;
        let mut child = Command::new("gpg")
            .args(["--batch", "--quiet", "--no-tty", "--homedir"])
            .arg(home)
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut stdin = child.stdin.take().unwrap();
        let input = input.to_vec();
        let writer = std::thread::spawn(move || stdin.write_all(&input));
        let out = child.wait_with_output().unwrap();
        let _ = writer.join();
        out.stdout
    }

    impl Ring {
        fn new(base: &Path, name: &str, expires: &str) -> Ring {
            let home = base.join(name);
            private_dir(&home).unwrap();
            // In place of the program that asks the user for a passphrase:
            // one that notes it was started, and then waits as a user would
            let asked = home.join("asked");
            let pinentry = home.join("pinentry.sh");
            let script = format!(
                "#!/bin/sh\n\
                 note() {{ echo \"$1\" >> '{}'; }}\n\
                 note started\n\
                 trap 'kill $nap 2>/dev/null; note ended; exit 0' INT TERM HUP\n\
                 echo 'OK ready'\n\
                 while read line; do\n\
                 case \"$line\" in\n\
                 GETPIN*) note asked; sleep 60 & nap=$!; wait $nap; echo 'ERR 83886179 canceled' ;;\n\
                 BYE*) echo OK; break ;;\n\
                 *) echo OK ;;\n\
                 esac\n\
                 done\n\
                 note ended\n",
                asked.display()
            );
            std::fs::write(&pinentry, script).unwrap();
            {
                use std::os::unix::fs::PermissionsExt;
                let run = std::fs::Permissions::from_mode(0o700);
                std::fs::set_permissions(&pinentry, run).unwrap();
            }
            let conf = format!("pinentry-program {}\n", pinentry.display());
            std::fs::write(home.join("gpg-agent.conf"), conf).unwrap();
            let who = format!("{name} <{name}@kast.test>");
            let make = ["--pinentry-mode", "loopback", "--passphrase", ""];
            tool(
                &home,
                &[&make[..], &["--quick-generate-key", &who, "default", "default", expires]]
                    .concat(),
                b"",
            );
            let listed =
                String::from_utf8(tool(&home, &["--list-keys", "--with-colons"], b"")).unwrap();
            let fpr = listed
                .lines()
                .find(|l| l.starts_with("fpr:"))
                .and_then(|l| l.split(':').nth(9))
                .expect("gpg made no key")
                .to_owned();
            Ring { home, fpr }
        }

        /// Give our public key to someone else's keyring.
        fn known_to(&self, other: &Ring) {
            let public = tool(&self.home, &["--export", &self.fpr], b"");
            tool(&other.home, &["--import"], &public);
        }
    }

    impl Drop for Ring {
        fn drop(&mut self) {
            let _ = Command::new("gpgconf")
                .arg("--homedir")
                .arg(&self.home)
                .args(["--kill", "all"])
                .stderr(Stdio::null())
                .status();
        }
    }

    #[test]
    fn gpg_opens_only_what_was_encrypted_to_us_and_signed_by_the_contact() {
        if Command::new("gpg").arg("--version").stdout(Stdio::null()).status().is_err() {
            eprintln!("gpg is not installed: not tested");
            return;
        }
        let mut raw = [0u8; 4];
        getrandom::getrandom(&mut raw).unwrap();
        // Short: gpg's agent listens on a socket under this path
        let base =
            std::env::temp_dir().join(format!("kast-pgp-{}", data_encoding::HEXLOWER.encode(&raw)));
        private_dir(&base).unwrap();
        let plain = br#"{"c":"conv","seq":1,"text":"hi"}"#;
        {
            let alice = Ring::new(&base, "alice", "never");
            let bob = Ring::new(&base, "bob", "never");
            alice.known_to(&bob);
            bob.known_to(&alice);
            let (a, b) = (Some(alice.home.as_path()), Some(bob.home.as_path()));

            // The layer as it is meant: Bob seals, Alice opens
            let sealed = pgp_seal(b, &alice.fpr, None, plain).unwrap();
            assert!(sealed.starts_with("-----BEGIN PGP MESSAGE-----"));
            assert_eq!(pgp_open(a, &sealed, &bob.fpr).unwrap(), plain);
            // Signed by Bob, when the contact's key is another one
            assert!(pgp_open(a, &sealed, &alice.fpr).is_err());
            // Encrypted to someone else: Bob himself
            let to_bob = pgp_seal(b, &bob.fpr, None, plain).unwrap();
            assert!(pgp_open(a, &to_bob, &bob.fpr).is_err());
            // A recipient who is not in the keyring is not looked up anywhere
            assert!(pgp_seal(b, "0123456789ABCDEF0123456789ABCDEF01234567", None, plain).is_err());
            assert!(pgp_seal(b, "bob@kast.test", None, plain).is_err());

            // Signed by Bob but never encrypted
            let signed = String::from_utf8(tool(&bob.home, &["--armor", "--sign"], plain)).unwrap();
            let refused = pgp_open(a, &signed, &bob.fpr).unwrap_err().to_string();
            assert_eq!(refused, "it is not encrypted");
            // Encrypted to Alice but not signed
            let args = ["--armor", "--trust-model", "always", "--encrypt", "-r", &alice.fpr];
            let unsigned = String::from_utf8(tool(&bob.home, &args, plain)).unwrap();
            let refused = pgp_open(a, &unsigned, &bob.fpr).unwrap_err().to_string();
            assert_eq!(refused, "it is not signed");
            // An encrypted message from anyone, with Bob's signed text after it
            let empty =
                tool(&bob.home, &["--trust-model", "always", "--encrypt", "-r", &alice.fpr], b"");
            let glued = [empty, tool(&bob.home, &["--sign"], plain)].concat();
            let armored = String::from_utf8(tool(&bob.home, &["--enarmor"], &glued)).unwrap();
            assert!(pgp_open(a, &armored, &bob.fpr).is_err());

            // Signed by a key Alice does not have: nothing is fetched
            let eve = Ring::new(&base, "eve", "never");
            alice.known_to(&eve);
            let by_eve = pgp_seal(Some(eve.home.as_path()), &alice.fpr, None, plain).unwrap();
            assert!(pgp_open(a, &by_eve, &eve.fpr).is_err());

            // Signed by a key that was revoked since
            let dave = Ring::new(&base, "dave", "never");
            alice.known_to(&dave);
            dave.known_to(&alice);
            let by_dave = pgp_seal(Some(dave.home.as_path()), &alice.fpr, None, plain).unwrap();
            assert_eq!(pgp_open(a, &by_dave, &dave.fpr).unwrap(), plain);
            let revocation = dave.home.join("openpgp-revocs.d").join(format!("{}.rev", dave.fpr));
            let revocation =
                std::fs::read_to_string(revocation).unwrap().replace(":-----BEGIN", "-----BEGIN");
            tool(&alice.home, &["--import"], revocation.as_bytes());
            let refused = pgp_open(a, &by_dave, &dave.fpr).unwrap_err().to_string();
            assert_eq!(refused, "it is signed with a key that was revoked");

            // Signed by a key that has expired since
            let carol = Ring::new(&base, "carol", "never");
            alice.known_to(&carol);
            carol.known_to(&alice);
            let by_carol = pgp_seal(Some(carol.home.as_path()), &alice.fpr, None, plain).unwrap();
            assert_eq!(pgp_open(a, &by_carol, &carol.fpr).unwrap(), plain);
            let soon = ["--pinentry-mode", "loopback", "--passphrase", ""];
            tool(
                &carol.home,
                &[&soon[..], &["--quick-set-expire", &carol.fpr, "seconds=1"]].concat(),
                b"",
            );
            carol.known_to(&alice);
            std::thread::sleep(Duration::from_secs(3));
            let refused = pgp_open(a, &by_carol, &carol.fpr).unwrap_err().to_string();
            assert_eq!(refused, "it is signed with a key that has expired");

            // Encrypted with a passphrase, alone or beside our key: gpg would
            // have its agent ask the user for it, and wait. It is stopped,
            // and this program goes on
            let pass = ["--pinentry-mode", "loopback", "--passphrase", "x", "--armor"];
            let alone = [&pass[..], &["--symmetric"]].concat();
            let beside = [
                &pass[..],
                &[
                    "--trust-model",
                    "always",
                    "--sign",
                    "--symmetric",
                    "--encrypt",
                    "-r",
                    &alice.fpr,
                ],
            ]
            .concat();
            for args in [alone, beside] {
                let asking = String::from_utf8(tool(&bob.home, &args, plain)).unwrap();
                assert!(asking.starts_with("-----BEGIN PGP MESSAGE-----"));
                let started = Instant::now();
                let refused = pgp_open(a, &asking, &bob.fpr).unwrap_err().to_string();
                assert!(refused.contains("asks for a passphrase"), "{refused}");
                // The program that asks would have waited a minute
                assert!(started.elapsed() < Duration::from_secs(30), "{:?}", started.elapsed());
            }
            // And what is as it should be still opens afterwards
            assert_eq!(pgp_open(a, &sealed, &bob.fpr).unwrap(), plain);
            // If the question was put at all, it was taken away again
            let asked = alice.home.join("asked");
            let noted = |word: &str| {
                let notes = std::fs::read_to_string(&asked).unwrap_or_default();
                notes.lines().filter(|line| *line == word).count()
            };
            // (the stand-in for the program that asks does answer as one)
            let before = noted("started");
            let spoken =
                Command::new(alice.home.join("pinentry.sh")).stdin(Stdio::null()).output().unwrap();
            assert_eq!(spoken.stdout, b"OK ready\n");
            assert_eq!(noted("started"), before + 1);
            for _ in 0..100 {
                if noted("started") == noted("ended") {
                    break;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            assert_eq!(noted("started"), noted("ended"), "a passphrase prompt was left open");
            eprintln!("passphrase prompts started and taken away: {}", noted("started"));

            // A small message that opens to far more than a message holds:
            // gpg is stopped, not waited for
            let zeros = vec![0u8; 64 * 1024 * 1024];
            let args = [
                "--armor",
                "--trust-model",
                "always",
                "--compress-algo",
                "bzip2",
                "-z",
                "9",
                "--sign",
                "--encrypt",
                "-r",
                &alice.fpr,
            ];
            let bomb = String::from_utf8(tool(&bob.home, &args, &zeros)).unwrap();
            assert!(bomb.len() < 16 * 1024, "{}", bomb.len());
            let started = Instant::now();
            let refused = pgp_open(a, &bomb, &bob.fpr).unwrap_err().to_string();
            assert_eq!(refused, "it is larger than a message can be");
            assert!(started.elapsed() < Duration::from_secs(30), "{:?}", started.elapsed());
            // And the cap is ours too, should gpg's own not hold
            let run = gpg(a, &["--decrypt"], bomb.as_bytes(), 1000);
            assert!(run.is_err());
        }
        let _ = std::fs::remove_dir_all(base);
    }
}

#[cfg(test)]
mod signed_header_tests {
    use super::*;

    #[test]
    fn the_text_a_header_is_signed_over_is_the_same_as_the_apps() {
        // The app has this same case: the two must agree to the byte
        let header = Header {
            v: 4,
            next: 42,
            route: Some("cnQ=".into()),
            id: "VLD0:IIII".into(),
            ack: 17,
            main: Some(2),
            pages: [(10, "VLD0:QQQQ:FFFF".to_owned()), (3, "VLD0:PPPP:EEEE".to_owned())].into(),
            c: Some(1766700000000),
            ..Default::default()
        };
        assert_eq!(
            header_signed_text("AbCdEf0123456789", 1, &header, false),
            "kast-h2|AbCdEf0123456789|1|1766700000000|42|17|2|\
             3=VLD0:PPPP:EEEE,10=VLD0:QQQQ:FFFF|cnQ=|VLD0:IIII"
        );
        let bare =
            Header { v: 4, next: 1, id: "VLD0:IIII".into(), c: Some(5), ..Default::default() };
        assert_eq!(header_signed_text("x", 0, &bare, false), "kast-h2|x|0|5|1|0||||VLD0:IIII");
        // Where each side has a record of its own: the app has these too
        assert_eq!(header_signed_text("x", 0, &bare, true), "kast-h4|x|0|5|1|0||||VLD0:IIII||0||");
        let named = Header {
            p: Some("VLD0:JJJJ".into()),
            se: 7,
            so: Some(KeyOffer { k: "VLD0:KKKK".into(), m: "bQ==".into() }),
            sa: Some(KeyAnswer {
                e: 8,
                o: "VLD0:OOOO".into(),
                k: "VLD0:EEEE".into(),
                r: "VLD0:RRRR".into(),
                c: "Yw==".into(),
            }),
            ..header
        };
        assert_eq!(
            header_signed_text("AbCdEf0123456789", 1, &named, true),
            "kast-h4|AbCdEf0123456789|1|1766700000000|42|17|2|\
             3=VLD0:PPPP:EEEE,10=VLD0:QQQQ:FFFF|cnQ=|VLD0:IIII|VLD0:JJJJ|7|VLD0:KKKK,bQ==|\
             8,VLD0:OOOO,VLD0:EEEE,VLD0:RRRR,Yw=="
        );
        // Whom a header names is not signed where it is not read
        let named = Header { p: Some("VLD0:JJJJ".into()), ..bare };
        assert_eq!(header_signed_text("x", 0, &named, false), "kast-h2|x|0|5|1|0||||VLD0:IIII");
        assert_eq!(
            hello_text("AbCdEf0123456789", "VLD0:IIII", "VLD0:RRRR:EEEE"),
            "kast-hello1|AbCdEf0123456789|VLD0:IIII|VLD0:RRRR:EEEE"
        );
        assert_eq!(hello_keyed(&[1, 2, 3], "ab"), [1, 2, 3, 0x61, 0x62]);
    }

    #[test]
    fn a_signed_header_has_a_count_and_a_signature_both() {
        let sig = data_encoding::BASE64.encode(&[7u8; 64]);
        let stored = |more: &str| format!(r#"{{"v":4,"next":3,"id":"VLD0:IIII"{more}}}"#);
        let read = |more: &str| header_signature(stored(more).as_bytes(), "conv", 1, false);
        assert!(read("").unwrap().is_none());
        let (count, raw, text) = read(&format!(r#","c":9,"sig":"{sig}""#)).unwrap().unwrap();
        assert_eq!((count, raw.len()), (9, 64));
        assert_eq!(text, "kast-h2|conv|1|9|3|0||||VLD0:IIII");
        assert!(read(r#","c":9"#).is_err());
        assert!(read(&format!(r#","sig":"{sig}""#)).is_err());
        assert!(read(&format!(r#","c":0,"sig":"{sig}""#)).is_err());
        assert!(read(&format!(r#","c":{},"sig":"{sig}""#, 1u64 << 60)).is_err());
        assert!(read(r#","c":9,"sig":"AAAA""#).is_err());
    }

    #[test]
    fn the_text_a_group_header_vouches_for_is_the_same_as_the_apps() {
        // The app has these same cases
        let header = Header {
            v: 3,
            next: 42,
            main: Some(2),
            pages: [(10, "VLD0:QQQQ:FFFF".to_owned()), (3, "VLD0:PPPP:EEEE".to_owned())].into(),
            acks: [("VLD0:BBBB:EEEE".to_owned(), 7), ("VLD0:AAAA:EEEE".to_owned(), 40)].into(),
            first: Some(5),
            left: true,
            ..Default::default()
        };
        assert_eq!(
            group_header_text("VLD0:HHHH:EEEE", 1766700000000, &header),
            "kast-g1|VLD0:HHHH|1766700000000|42|2|\
             3=VLD0:PPPP:EEEE,10=VLD0:QQQQ:FFFF|\
             VLD0:AAAA:EEEE=40,VLD0:BBBB:EEEE=7|5|1"
        );
        let bare = Header { v: 3, next: 1, ..Default::default() };
        assert_eq!(group_header_text("VLD0:HHHH", 5, &bare), "kast-g1|VLD0:HHHH|5|1||||1|0");
    }

    #[test]
    fn a_header_count_is_never_the_same_twice() {
        let a = next_header_count();
        let b = next_header_count();
        let c = next_header_count();
        assert!(a < b && b < c);
        assert!(a >= now_ms() - 1000);
    }
}

#[cfg(test)]
mod key_tests {
    use super::*;
    use serde_json::json;

    /// The two sides of a conversation, as kept before either has keys.
    fn two() -> (Contact, Contact) {
        let ann = Crypto::generate_keypair(CRYPTO_KIND_VLD0).unwrap();
        let ben = Crypto::generate_keypair(CRYPTO_KIND_VLD0).unwrap();
        let side = |side: u8, own: &KeyPair, peer: &KeyPair| -> Contact {
            serde_json::from_value(json!({
                "id": "conv", "record": "", "writer": "", "side": side, "next_seq": 1, "proto": 2,
                "slots": 128, "identity": own.to_string(), "peer_identity": peer.key().to_string(),
            }))
            .unwrap()
        };
        (side(0, &ann, &ben), side(1, &ben, &ann))
    }

    /// What the other side reads in a contact's header.
    fn header(contact: &Contact) -> PeerHeader {
        let header = json!({
            "v": 6, "next": 1, "id": contact.peer_identity, "se": contact.keys.epoch(),
            "so": contact.keys.offer.as_ref().map(|o| o.offer.clone()),
            "sa": contact.keys.answer.clone(),
        });
        let header: Header = serde_json::from_value(header).unwrap();
        let expect = Expect { slots: 128, sent: 0, group: None };
        check_header(header, HeaderPrivate::default(), &expect).unwrap()
    }

    /// Give two sides keys, as an invite and its acceptance do.
    pub(super) fn acquaint(api: &VeilidAPI, ann: &mut Contact, ben: &mut Contact) {
        ann.keys = Keys::new(api).unwrap();
        ben.keys = Keys::new(api).unwrap();
        ben.start_session(api, header(ann).offer.as_ref().unwrap(), 0).unwrap();
        assert!(ann.agree_keys(api, &header(ben)).unwrap());
        assert!(!ben.agree_keys(api, &header(ann)).unwrap());
        assert!(ben.keys.answer.is_none());
    }

    fn said(api: &VeilidAPI, from: &mut Contact, to: &mut Contact, seq: u64) -> AnyResult<()> {
        let plain = json!({"seq": seq, "ts": 1, "text": format!("#{seq}")}).to_string();
        let env = seal(api, from, seq, plain.as_bytes())?;
        assert_eq!(unseal(api, to, &env)?.text, format!("#{seq}"));
        Ok(())
    }

    /// Let each read the other's header until neither changes its keys.
    fn settle(api: &VeilidAPI, a: &mut Contact, b: &mut Contact) {
        for _ in 0..6 {
            let (of_a, of_b) = (header(a), header(b));
            let changed = a.agree_keys(api, &of_b).unwrap() | b.agree_keys(api, &of_a).unwrap();
            if !changed && a.keys.answer.is_none() && b.keys.answer.is_none() {
                assert_eq!(a.keys.epoch(), b.keys.epoch());
                return;
            }
        }
        panic!("they never agree");
    }

    #[test]
    fn an_older_copy_goes_on_from_where_the_network_says() {
        let (mut ann, _) = two();
        let page = |key: &str, owner: &str| PageRec { key: key.into(), owner: owner.into() };
        ann.next_seq = 130;
        ann.spill.main = Some(0);
        ann.spill.pages.insert(1, page("one", "owner"));
        let header = Header {
            next: 390,
            main: Some(0),
            pages: [(1, "one"), (2, "two"), (3, "three")].map(|(p, k)| (p, k.into())).into(),
            ..Default::default()
        };
        carry_on(&mut ann, 0, &header);
        assert_eq!(ann.next_seq, 390);
        let kept: Vec<_> =
            ann.spill.pages.iter().map(|(p, r)| (*p, r.key.as_str(), r.owner.as_str())).collect();
        // The page in use is ours to write only with its keys
        assert_eq!(kept, [(1, "one", "owner"), (2, "two", "")]);
        // Never back, and at least past what the contact has read
        carry_on(&mut ann, 0, &Header { next: 5, ..Default::default() });
        carry_on(&mut ann, 1, &Header { next: 900, ack: 388, ..Default::default() });
        assert_eq!(ann.next_seq, 390);
        carry_on(&mut ann, 1, &Header { ack: 395, ..Default::default() });
        assert_eq!((ann.next_seq, ann.spill.pages.len()), (396, 2));
        carry_on(&mut ann, 1, &Header { ack: u64::MAX, ..Default::default() });
        assert_eq!(ann.next_seq, 396);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn two_sides_agree_on_keys_and_agree_again() {
        let (node, dir) = record_tests::offline("keys").await;
        let api = &node.api;
        let (mut ann, mut ben) = two();
        assert!(seal(api, &mut ann, 1, b"{}").is_err());
        acquaint(api, &mut ann, &mut ben);
        // Either can write first, and the offer that was used is gone
        said(api, &mut ann, &mut ben, 1).unwrap();
        said(api, &mut ben, &mut ann, 1).unwrap();
        said(api, &mut ann, &mut ben, 2).unwrap();
        let first = header(&ann).offer;
        settle(api, &mut ann, &mut ben);
        assert_eq!(header(&ann).offer, first);

        // Kept and read back as the profile is
        ann = serde_json::from_str(&serde_json::to_string(&ann).unwrap()).unwrap();
        said(api, &mut ben, &mut ann, 2).unwrap();

        // Someone else's signature, and a message changed on the way
        let plain = br##"{"seq":3,"ts":1,"text":"#3"}"##;
        let env = seal(api, &mut ben, 3, plain).unwrap();
        let mut forged = env.clone();
        forged.f = 1;
        forged.q = 4;
        assert!(unseal(api, &mut ann, &forged).unwrap_err().to_string().contains("signature"));
        let other = Crypto::generate_keypair(CRYPTO_KIND_VLD0).unwrap();
        let mut stranger = ben.clone();
        stranger.identity = other.to_string();
        let forged = seal(api, &mut stranger, 4, plain).unwrap();
        assert!(unseal(api, &mut ann, &forged).unwrap_err().to_string().contains("signature"));
        // One whose number inside is not the one outside
        let odd = seal(api, &mut ben.clone(), 4, plain).unwrap();
        assert!(unseal(api, &mut ann.clone(), &odd).unwrap_err().to_string().contains("number"));
        // Still on its way when ben loses his keys
        ben.keys = Keys::new(api).unwrap();
        assert!(ben.agree_keys(api, &header(&ann)).unwrap());
        said(api, &mut ben, &mut ann.clone(), 4).unwrap_err();
        assert!(ann.agree_keys(api, &header(&ben)).unwrap());
        assert_eq!(unseal(api, &mut ann, &env).unwrap().text, "#3");
        said(api, &mut ben, &mut ann, 5).unwrap();
        said(api, &mut ann, &mut ben, 3).unwrap();
        settle(api, &mut ann, &mut ben);

        // Both lose them, and each answers an offer the other no longer has
        let (of_ann, of_ben) = (header(&ann), header(&ben));
        ann.keys = Keys::new(api).unwrap();
        ben.keys = Keys::new(api).unwrap();
        ann.agree_keys(api, &of_ben).unwrap();
        ben.agree_keys(api, &of_ann).unwrap();
        settle(api, &mut ann, &mut ben);
        said(api, &mut ann, &mut ben, 10).unwrap();
        said(api, &mut ben, &mut ann, 10).unwrap();

        // Both start a session with the other's fresh offer at one time
        ann.keys = Keys::new(api).unwrap();
        ben.keys = Keys::new(api).unwrap();
        settle(api, &mut ann, &mut ben);
        said(api, &mut ben, &mut ann, 11).unwrap();
        said(api, &mut ann, &mut ben, 11).unwrap();

        node.shutdown().await;
        let _ = std::fs::remove_dir_all(dir);
    }
}
