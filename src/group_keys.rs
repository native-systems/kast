//! The keys of a group's messages: every member makes their own, and hands
//! them to the others.
//!
//! A member's messages have keys from a chain that only goes forward, as in
//! the one-to-one ratchet. A chain begins an epoch, which is the member's own
//! affair: nobody else has to be there. Each of the others is given the chain
//! as it stands, sealed in a box that waits in the member's record.
//!
//! A box is sealed to one-time keys the reader publishes, an offer: an X25519
//! key, used with a new key for every box, and an ML-KEM-768 key, whose secret
//! is used once and then moves on box by box. Offers are replaced as well, so
//! whoever copied a device's keys once loses the thread on both sides.
//!
//! The app has the same in app/lib/group_keys.dart, and both have the same
//! test of the values.

use super::ratchet::{
    advance, b64, hkdf, Kept, Key, KeyOffer, OwnOffer, Primitives, MAX_CHAIN_STEPS, MAX_KEPT_KEYS,
};
use super::AnyResult;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

/// Separates these keys and texts from any other use
pub const GROUP_DOMAIN: &str = "kast-g3";
/// Epochs of one writer kept for messages that may still come
const MAX_EPOCHS: usize = 64;
/// Boxes waiting for one reader; the oldest give way, and what was written
/// with their keys is lost to a reader who was away for that long
const MAX_BOXES: usize = 16;
/// Our own offers kept, the published one included: a box may have been
/// sealed to the one before
const MAX_OFFERS: usize = 3;
/// How far a box can be ahead of the last one opened
const MAX_BOX_STEPS: u64 = 4096;

pub(crate) fn short_hash(data: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(&Sha256::digest(data)[..8])
}

/// What a member goes by: a short form of their signing key in the group, the
/// same through every move to a new record
pub fn member_tag(public: &str) -> String {
    short_hash(format!("kast-member|{public}").as_bytes())
}

/// What an offer is named by
pub fn offer_id(offer: &KeyOffer) -> String {
    short_hash(offer.text().as_bytes())
}

/// What a group message is bound to: its writer, not the record, so that it
/// stays the same message when the writer moves
fn message_aad(gid: &str, writer: &str, epoch: u64, seq: u64) -> String {
    format!("{GROUP_DOMAIN}|msg|{gid}|{writer}|{epoch}|{seq}")
}

/// A group message as it is stored.
#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct GroupMessage {
    /// 3: keys of its writer's own
    pub gk: u8,
    pub e: u64,
    /// Nonce and ciphertext
    #[serde(with = "b64")]
    pub n: Vec<u8>,
    #[serde(with = "b64")]
    pub c: Vec<u8>,
}

/// A writer's keys from some message on: what a box holds
#[derive(Serialize, Deserialize, Clone)]
struct Grant {
    /// The epoch: a time in milliseconds that only grows
    e: u64,
    c: Kept,
    /// What the members' part of the writer's header is sealed with
    h: Kept,
    /// The number of the message the chain stands at
    n: u64,
}

impl Grant {
    fn pack(&self) -> Vec<u8> {
        [&self.c.0[..], &self.h.0, &self.n.to_be_bytes()].concat()
    }

    fn unpack(epoch: u64, bytes: &[u8]) -> AnyResult<Self> {
        if bytes.len() != 72 {
            return Err("a box holds no keys".into());
        }
        let n = u64::from_be_bytes(bytes[64..].try_into()?);
        if !(1..=1 << 53).contains(&n) {
            return Err("a box begins nowhere".into());
        }
        Ok(Self {
            e: epoch,
            c: Kept(bytes[..32].try_into()?),
            h: Kept(bytes[32..64].try_into()?),
            n,
        })
    }
}

/// A key and other bytes inside a tuple
#[derive(Serialize, Deserialize, Debug, Clone)]
struct Raw(#[serde(with = "b64")] Vec<u8>);

/// A sealed grant: step, epoch, public key, nonce and body
#[derive(Serialize, Deserialize, Debug, Clone)]
struct KeyBox(u64, u64, String, Raw, Raw);

/// Boxes for one reader, sealed to one of their offers
#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct Parcel {
    o: String,
    /// What the secret in `c` is named by, once that is gone too
    l: String,
    /// The ML-KEM ciphertext; gone once the reader is known to have used it
    #[serde(default, skip_serializing_if = "Option::is_none")]
    c: Option<Raw>,
    b: Vec<KeyBox>,
}

/// What we keep for one reader of ours
#[derive(Serialize, Deserialize, Clone, Default)]
struct Reader {
    /// What the next box to the last parcel's offer is sealed with
    #[serde(default, skip_serializing_if = "Option::is_none")]
    k: Option<Kept>,
    #[serde(default)]
    s: u64,
    /// Oldest first; the last one is what `k` goes on in
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    p: Vec<Parcel>,
    /// To be boxed once we have read their offer
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    owed: Vec<Grant>,
}

impl Reader {
    fn waiting(&self) -> usize {
        self.p.iter().map(|p| p.b.len()).sum()
    }

    /// Drop parcels with nothing in them, but for the last
    fn tidy(&mut self) {
        let last = self.p.len().saturating_sub(1);
        let mut at = 0;
        self.p.retain(|p| {
            at += 1;
            !p.b.is_empty() || at - 1 == last
        });
    }

    fn drop_oldest(&mut self) {
        if let Some(p) = self.p.iter_mut().find(|p| !p.b.is_empty()) {
            p.b.remove(0);
        }
        self.tidy();
    }
}

/// A writer's epoch as a reader holds it
#[derive(Serialize, Deserialize, Clone)]
struct Held {
    e: u64,
    /// The first message we can read in it
    b: u64,
    h: Kept,
    c: Kept,
    n: u64,
    /// Keys of messages passed over
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    kept: BTreeMap<u64, Kept>,
}

impl Held {
    /// The key of message `seq`, and what is left once it is used
    fn at(&self, seq: u64) -> AnyResult<(Key, Self)> {
        let mut after = self.clone();
        if let Some(key) = after.kept.remove(&seq) {
            return Ok((key.0, after));
        }
        if seq < self.n {
            return Err(format!("the key of #{seq} is gone").into());
        }
        if seq - self.n > MAX_CHAIN_STEPS {
            return Err(format!("#{seq} is too far ahead").into());
        }
        while after.n < seq {
            let (key, next) = advance(&after.c.0);
            if seq - after.n <= MAX_KEPT_KEYS as u64 {
                after.kept.insert(after.n, Kept(key));
            }
            after.c = Kept(next);
            after.n += 1;
        }
        let (key, next) = advance(&after.c.0);
        after.c = Kept(next);
        after.n += 1;
        while after.kept.len() > MAX_KEPT_KEYS {
            after.kept.pop_first();
        }
        Ok((key, after))
    }
}

/// What we hold of one writer
#[derive(Serialize, Deserialize, Clone, Default)]
struct Writer {
    /// The newest epoch we were given: what our header confirms
    #[serde(default)]
    got: u64,
    /// By the name of a secret they sent: the offer of ours it came with, the
    /// key of the next box, and its number
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    links: BTreeMap<String, (String, Kept, u64)>,
    /// Newest first
    #[serde(default)]
    epochs: Vec<Held>,
}

/// An offer of ours, and when it was made
#[derive(Serialize, Deserialize, Clone)]
struct Offered {
    #[serde(flatten)]
    own: OwnOffer,
    at: u64,
}

/// How a message's epoch stands to the keys we have of its writer
#[derive(Debug, PartialEq, Clone, Copy)]
pub enum Standing {
    /// We have its keys
    Here,
    /// They have not reached us
    Ahead,
    /// They passed us by
    Missed,
}

/// What a reader's header says that decides what they are given: their offer,
/// none if it could not be read, and the epoch of ours they have
#[derive(Clone, Default)]
pub struct ReaderState {
    pub offer: Option<KeyOffer>,
    pub got: u64,
}

/// Everything one device keeps of a group's message keys.
#[derive(Serialize, Deserialize, Clone, Default)]
pub struct GroupKeys {
    /// Our own chain, as it stands
    #[serde(default, skip_serializing_if = "Option::is_none")]
    own: Option<Grant>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    used: bool,
    /// Newest first
    #[serde(default)]
    offers: Vec<Offered>,
    #[serde(default)]
    to: BTreeMap<String, Reader>,
    #[serde(default)]
    from: BTreeMap<String, Writer>,
}

fn link_key(secret: &Key, gid: &str, from: &str, to: &str, offer: &str) -> Key {
    hkdf(&[0; 32], secret, &format!("{GROUP_DOMAIN}|link|{gid}|{from}|{to}|{offer}")).0
}

impl GroupKeys {
    pub fn can_write(&self) -> bool {
        self.own.is_some()
    }

    pub fn epoch(&self) -> u64 {
        self.own.as_ref().map_or(0, |own| own.e)
    }

    /// What the members' part of our own header is sealed with
    pub fn head_key(&self) -> Option<Key> {
        self.own.as_ref().map(|own| own.h.0)
    }

    /// Whether our epoch began before `time` and was written in
    pub fn worn(&self, time: u64) -> bool {
        self.used && self.epoch() < time
    }

    /// The offer we publish
    pub fn offer(&self) -> Option<&KeyOffer> {
        self.offers.first().map(|o| &o.own.offer)
    }

    /// Those who were given our present keys, or will be
    pub fn readers(&self) -> impl Iterator<Item = &String> {
        self.to.keys()
    }

    /// Confirmations for our header: the newest epoch we have of each writer
    pub fn got(&self) -> BTreeMap<String, u64> {
        self.from.iter().filter(|(_, w)| w.got > 0).map(|(t, w)| (t.clone(), w.got)).collect()
    }

    /// Publish a new offer if there is none, or if the present one was made
    /// before `time` and used. Whether there is a new one. One that was
    /// replaced before `time` is forgotten: with it, whoever recorded the
    /// boxes sealed to it could still open them.
    pub fn renew_offer(&mut self, with: &impl Primitives, now: u64, time: u64) -> AnyResult<bool> {
        while self.offers.len() > 1 && self.offers[self.offers.len() - 2].at < time {
            self.offers.pop();
            self.drop_links();
        }
        if let Some(last) = self.offers.first() {
            let id = offer_id(&last.own.offer);
            let used = self.from.values().any(|w| w.links.values().any(|l| l.0 == id));
            if last.at >= time || !used {
                return Ok(false);
            }
        }
        self.offers.insert(0, Offered { own: OwnOffer::make(with)?, at: now });
        self.offers.truncate(MAX_OFFERS);
        self.drop_links();
        Ok(true)
    }

    /// Forget what belongs to offers that are gone
    fn drop_links(&mut self) {
        let ids: BTreeSet<String> = self.offers.iter().map(|o| offer_id(&o.own.offer)).collect();
        for w in self.from.values_mut() {
            w.links.retain(|_, l| ids.contains(&l.0));
        }
        self.from.retain(|_, w| !w.links.is_empty() || !w.epochs.is_empty());
    }

    /// Begin an epoch of ours from random bytes. `next` is the number of the
    /// first message to be sealed in it.
    pub fn begin(&mut self, random: &[u8; 64], now: u64, next: u64) {
        let (chain, head) = random.split_at(32);
        self.own = Some(Grant {
            e: now.max(self.epoch() + 1),
            c: Kept(chain.try_into().expect("32 bytes")),
            h: Kept(head.try_into().expect("32 bytes")),
            n: next,
        });
        self.used = false;
    }

    /// See that everyone in `readers`, by tag, has our keys or a box with
    /// them, and nobody else is given any more. The keys have to be saved
    /// before the boxes are published. Whether there are new boxes.
    pub fn share(
        &mut self,
        with: &impl Primitives,
        gid: &str,
        me: &str,
        readers: &BTreeMap<String, ReaderState>,
    ) -> AnyResult<bool> {
        let Some(own) = self.own.clone() else { return Ok(false) };
        self.to.retain(|tag, _| readers.contains_key(tag));
        let mut pair: Option<(String, String)> = None;
        let mut made = false;
        for (tag, state) in readers {
            let r = self.to.entry(tag.clone()).or_default();
            // Two parcels with one epoch: which of them they opened is not
            // known, so neither is gone on with
            let last = r.p.len().saturating_sub(1);
            let again: BTreeSet<u64> =
                r.p[..last].iter().flat_map(|p| p.b.iter().map(|b| b.1)).collect();
            for (at, p) in r.p.iter_mut().enumerate() {
                let before = p.b.len();
                let unsure =
                    at == last && p.b.iter().any(|b| b.1 <= state.got && again.contains(&b.1));
                p.b.retain(|b| b.1 > state.got);
                if unsure {
                    r.k = None;
                } else if p.b.len() < before {
                    p.c = None;
                }
            }
            r.tidy();
            r.owed.retain(|g| g.e > state.got);
            let id = state.offer.as_ref().map(offer_id);
            let under = r.p.iter().any(|p| {
                id.as_ref().is_none_or(|id| p.o == *id) && p.b.iter().any(|b| b.1 == own.e)
            });
            if state.got < own.e && !under && !r.owed.iter().any(|g| g.e == own.e) {
                r.owed.push(own.clone());
            }
            let (Some(offer), Some(id)) = (&state.offer, id) else { continue };
            if r.owed.is_empty() {
                continue;
            }
            if r.p.last().is_none_or(|p| p.o != id) || r.k.is_none() {
                let kem = data_encoding::BASE64.decode(offer.m.as_bytes())?;
                let (carried, secret) = with.encapsulate(&kem)?;
                r.p.retain(|p| !p.b.is_empty());
                r.k = Some(Kept(link_key(&secret, gid, me, tag, &id)));
                r.s = 0;
                let l = short_hash(&carried);
                r.p.push(Parcel { o: id.clone(), l, c: Some(Raw(carried)), b: Vec::new() });
            }
            if pair.is_none() {
                pair = Some(with.new_pair()?);
            }
            let (public, secret) = pair.as_ref().expect("made above");
            let agreed = with.agree(secret, &offer.k)?;
            for g in std::mem::take(&mut r.owed) {
                let (key, next) = advance(&r.k.as_ref().expect("made above").0);
                let text = box_text(gid, me, tag, &id, g.e, r.s, public);
                let (nonce, body) =
                    with.seal(&hkdf(&agreed, &key, &text).0, &g.pack(), text.as_bytes())?;
                let sealed = KeyBox(r.s, g.e, public.clone(), Raw(nonce), Raw(body));
                r.p.last_mut().expect("made above").b.push(sealed);
                r.k = Some(Kept(next));
                r.s += 1;
                made = true;
            }
            while r.waiting() > MAX_BOXES {
                r.drop_oldest();
            }
        }
        Ok(made)
    }

    /// The boxes as they are published, in `room` bytes at most: whoever has
    /// the most waiting gives up their oldest first.
    pub fn boxes(&mut self, room: usize) -> AnyResult<Vec<u8>> {
        loop {
            let waiting: BTreeMap<&String, Vec<&Parcel>> = self
                .to
                .iter()
                .filter(|(_, r)| r.waiting() > 0)
                .map(|(tag, r)| (tag, r.p.iter().filter(|p| !p.b.is_empty()).collect()))
                .collect();
            let out = serde_json::to_vec(&waiting)?;
            if out.len() <= room || waiting.is_empty() {
                return Ok(out);
            }
            if let Some(most) = self.to.values_mut().max_by_key(|r| r.waiting()) {
                most.drop_oldest();
            }
        }
    }

    /// Open the boxes `writer` has for us. None if none held anything new;
    /// else the number of the first message we can read, if we could read
    /// none of theirs before, or 0.
    pub fn open(
        &mut self,
        with: &impl Primitives,
        gid: &str,
        me: &str,
        writer: &str,
        parcels: &[Parcel],
    ) -> AnyResult<Option<u64>> {
        let mut w = self.from.get(writer).cloned().unwrap_or_default();
        let first = w.epochs.is_empty();
        let mut news = false;
        for p in parcels {
            let Some(own) = self.offers.iter().find(|o| offer_id(&o.own.offer) == p.o) else {
                continue;
            };
            let (mut at, mut step) = match (w.links.get(&p.l), &p.c) {
                (Some((offer, key, step)), _) if *offer == p.o => (key.0, *step),
                (None, Some(carried)) if short_hash(&carried.0) == p.l => {
                    let Ok(secret) = own.own.decapsulate(with, &carried.0) else { continue };
                    (link_key(&secret, gid, writer, me, &p.o), 0)
                }
                _ => continue,
            };
            for KeyBox(number, epoch, public, nonce, body) in &p.b {
                if *number < step || number - step > MAX_BOX_STEPS {
                    continue;
                }
                let mut key = at;
                for _ in step..*number {
                    key = advance(&key).1;
                }
                let (key, next) = advance(&key);
                let text = box_text(gid, writer, me, &p.o, *epoch, *number, public);
                let opened = own
                    .own
                    .agree(with, public)
                    .and_then(|agreed| {
                        let key = hkdf(&agreed, &key, &text).0;
                        with.open(&key, &nonce.0, &body.0, text.as_bytes())
                    })
                    .and_then(|plain| Grant::unpack(*epoch, &plain));
                let Ok(grant) = opened else { continue };
                (at, step) = (next, number + 1);
                w.links.insert(p.l.clone(), (p.o.clone(), Kept(at), step));
                if grant.e <= w.got {
                    continue;
                }
                w.got = grant.e;
                let Grant { e, c, h, n } = grant;
                w.epochs.insert(0, Held { e, b: n, h, c, n, kept: BTreeMap::new() });
                w.epochs.truncate(MAX_EPOCHS);
                news = true;
            }
        }
        if !news {
            return Ok(None);
        }
        let start = if first { w.epochs.last().map_or(0, |e| e.b) } else { 0 };
        self.from.insert(writer.to_owned(), w);
        Ok(Some(start))
    }

    /// What the members' part of `writer`'s header is sealed with in `epoch`
    pub fn head_key_of(&self, writer: &str, epoch: u64) -> Option<Key> {
        self.from.get(writer)?.epochs.iter().find(|e| e.e == epoch).map(|e| e.h.0)
    }

    /// Whether we can read anything of `writer`
    pub fn reads(&self, writer: &str) -> bool {
        self.from.get(writer).is_some_and(|w| !w.epochs.is_empty())
    }

    pub fn standing(&self, writer: &str, epoch: u64) -> Standing {
        match self.from.get(writer) {
            Some(w) if epoch <= w.got => {
                if w.epochs.iter().any(|e| e.e == epoch) {
                    Standing::Here
                } else {
                    Standing::Missed
                }
            }
            _ => Standing::Ahead,
        }
    }

    /// Encrypt our message `seq`. The keys have to be saved before it leaves.
    pub fn seal(
        &mut self,
        with: &impl Primitives,
        gid: &str,
        me: &str,
        seq: u64,
        plain: &[u8],
    ) -> AnyResult<GroupMessage> {
        let own = self.own.as_mut().ok_or("there are no keys to write with yet")?;
        if seq < own.n {
            return Err(format!("the key of #{seq} is gone").into());
        }
        if seq - own.n > MAX_CHAIN_STEPS {
            return Err(format!("#{seq} is too far ahead").into());
        }
        while own.n < seq {
            own.c = Kept(advance(&own.c.0).1);
            own.n += 1;
        }
        let (key, next) = advance(&own.c.0);
        own.c = Kept(next);
        own.n += 1;
        self.used = true;
        let (n, c) = with.seal(&key, plain, message_aad(gid, me, own.e, seq).as_bytes())?;
        Ok(GroupMessage { gk: 3, e: own.e, n, c })
    }

    /// Decrypt message `seq` of `writer`.
    pub fn open_message(
        &mut self,
        with: &impl Primitives,
        gid: &str,
        writer: &str,
        seq: u64,
        message: &GroupMessage,
    ) -> AnyResult<Vec<u8>> {
        let held = self
            .from
            .get_mut(writer)
            .and_then(|w| w.epochs.iter_mut().find(|e| e.e == message.e))
            .ok_or("its keys are not here")?;
        let (key, after) = held.at(seq)?;
        let aad = message_aad(gid, writer, message.e, seq);
        let plain = with.open(&key, &message.n, &message.c, aad.as_bytes())?;
        *held = after;
        Ok(plain)
    }

    /// Everything of `writer` up to `floor` was read: drop the keys that
    /// nothing can come for any more.
    pub fn tidy(&mut self, writer: &str, floor: u64) {
        let Some(w) = self.from.get_mut(writer) else { return };
        if let Some(past) = w.epochs.iter().position(|e| floor + 1 >= e.b) {
            w.epochs.truncate(past + 1);
        }
        for e in &mut w.epochs {
            e.kept.retain(|seq, _| *seq > floor);
        }
    }

    /// `writer` is gone from the group. What the next box of theirs would be
    /// opened with stays, for as long as the offer it belongs to: they may
    /// turn out not to have been removed.
    pub fn forget(&mut self, writer: &str) {
        if let Some(w) = self.from.get_mut(writer) {
            w.epochs.clear();
            w.got = 0;
        }
    }
}

fn box_text(
    gid: &str,
    from: &str,
    to: &str,
    offer: &str,
    epoch: u64,
    step: u64,
    public: &str,
) -> String {
    format!("{GROUP_DOMAIN}|box|{gid}|{from}|{to}|{offer}|{epoch}|{step}|{public}")
}

#[cfg(test)]
mod tests {
    use super::super::ratchet::tests::Fake;
    use super::*;

    /// Someone in the group, with what the others read of them
    struct One {
        tag: &'static str,
        with: Fake,
        byte: u8,
        keys: GroupKeys,
        next: u64,
    }

    impl One {
        fn new(tag: &'static str, byte: u8) -> Self {
            let mut one =
                Self { tag, with: Fake::new(tag), byte, keys: GroupKeys::default(), next: 1 };
            one.start(1000);
            one
        }
        fn start(&mut self, now: u64) {
            self.keys.renew_offer(&self.with, now, 0).unwrap();
            self.begin(now);
        }
        fn begin(&mut self, now: u64) {
            self.keys.begin(&[self.byte; 64], now, self.next);
        }
        fn share(&mut self, others: &[&One]) -> bool {
            let readers = others
                .iter()
                .map(|o| {
                    let got = o.keys.got().get(self.tag).copied().unwrap_or(0);
                    (o.tag.to_owned(), ReaderState { offer: o.keys.offer().cloned(), got })
                })
                .collect();
            self.keys.share(&self.with, "gid", self.tag, &readers).unwrap()
        }
        fn published(&mut self) -> Vec<u8> {
            self.keys.boxes(1 << 20).unwrap()
        }
        fn take(&mut self, from: &str, boxes: &[u8]) -> Option<u64> {
            let all: BTreeMap<String, Vec<Parcel>> = serde_json::from_slice(boxes).unwrap();
            let mine = all.get(self.tag).cloned().unwrap_or_default();
            self.keys.open(&self.with, "gid", self.tag, from, &mine).unwrap()
        }
        fn write(&mut self, text: &str) -> (u64, GroupMessage) {
            let seq = self.next;
            self.next += 1;
            (seq, self.keys.seal(&self.with, "gid", self.tag, seq, text.as_bytes()).unwrap())
        }
        fn read(&mut self, from: &str, m: &(u64, GroupMessage)) -> AnyResult<String> {
            let plain = self.keys.open_message(&self.with, "gid", from, m.0, &m.1)?;
            Ok(String::from_utf8(plain)?)
        }
        fn reload(&mut self) {
            self.keys = serde_json::from_slice(&serde_json::to_vec(&self.keys).unwrap()).unwrap();
        }
    }

    const A: &str = "aaaaaaaaaaaaaaaa";
    const B: &str = "bbbbbbbbbbbbbbbb";
    const C: &str = "cccccccccccccccc";

    fn three() -> (One, One, One) {
        (One::new(A, 1), One::new(B, 2), One::new(C, 3))
    }

    #[test]
    fn the_values_are_the_same_as_the_apps() {
        let (mut ann, mut ben, mut cal) = three();
        let mut all = Vec::new();
        assert!(ann.share(&[&ben]));
        let boxes = ann.published();
        assert_eq!(ben.take(A, &boxes), Some(1));
        all.extend(boxes);
        let one = ann.write("one");
        assert_eq!(ben.read(A, &one).unwrap(), "one");
        assert!(ann.share(&[&ben, &cal]));
        let boxes = ann.published();
        assert_eq!(cal.take(A, &boxes), Some(2));
        all.extend(boxes);
        let two = ann.write("two");
        ann.begin(500);
        assert_eq!(ann.keys.epoch(), 1001);
        assert!(ann.share(&[&ben, &cal]));
        let boxes = ann.published();
        assert_eq!(ben.take(A, &boxes), Some(0));
        assert_eq!(cal.take(A, &boxes), Some(0));
        all.extend(boxes);
        let three = ann.write("three");
        for one in [&mut ben, &mut cal] {
            assert_eq!(one.read(A, &two).unwrap(), "two");
            assert_eq!(one.read(A, &three).unwrap(), "three");
        }
        for m in [one, two, three] {
            all.extend(serde_json::to_vec(&m.1).unwrap());
        }
        assert_eq!(
            data_encoding::HEXLOWER.encode(&Sha256::digest(&all)),
            "8feb6d893a7a86e725e290636ed11d16ee587d7fa7e51a162cbf5c53592cf03e"
        );
    }

    #[test]
    fn a_message_opens_once_and_not_for_who_came_later() {
        let (mut ann, mut ben, mut cal) = three();
        ann.share(&[&ben]);
        ben.take(A, &ann.published());
        let m: Vec<_> = (0..4).map(|i| ann.write(&i.to_string())).collect();
        ann.share(&[&ben, &cal]);
        cal.take(A, &ann.published());
        assert_eq!(ben.read(A, &m[2]).unwrap(), "2");
        ben.reload();
        for i in [0, 3, 1] {
            assert_eq!(ben.read(A, &m[i]).unwrap(), i.to_string());
        }
        for x in &m {
            assert!(ben.read(A, x).is_err());
            assert!(cal.read(A, x).is_err());
        }
        assert_eq!(cal.read(A, &ann.write("now")).unwrap(), "now");
    }

    #[test]
    fn who_is_taken_out_is_given_no_more() {
        let (mut ann, mut ben, mut cal) = three();
        ann.share(&[&ben, &cal]);
        cal.take(A, &ann.published());
        ann.begin(2000);
        ann.share(&[&ben]);
        assert_eq!(ann.keys.readers().collect::<Vec<_>>(), [B]);
        let boxes = ann.published();
        assert_eq!(cal.take(A, &boxes), None);
        let after = ann.write("after");
        assert_eq!(cal.keys.standing(A, 2000), Standing::Ahead);
        assert!(cal.read(A, &after).is_err());
        ben.take(A, &boxes);
        assert_eq!(ben.read(A, &after).unwrap(), "after");
    }

    #[test]
    fn boxes_wait_for_who_is_away() {
        let (mut ann, mut ben, _) = three();
        ann.write("before");
        ann.share(&[&ben]);
        let mut wrote = Vec::new();
        for i in 1..=5 {
            wrote.push(ann.write(&i.to_string()));
            ann.begin(1000 + i);
            ann.share(&[&ben]);
            ann.reload();
        }
        assert_eq!(ben.take(A, &ann.published()), Some(2));
        for (i, m) in wrote.iter().enumerate() {
            assert_eq!(ben.read(A, m).unwrap(), (i + 1).to_string());
        }
        assert!(!ann.share(&[&ben]));
        assert_eq!(ann.published(), b"{}");
        // The secret of the boxes goes on without being sent again
        ann.begin(3000);
        ann.share(&[&ben]);
        let boxes = ann.published();
        assert!(!String::from_utf8_lossy(&boxes).contains("\"c\""));
        assert_eq!(ben.take(A, &boxes), Some(0));
        assert_eq!(ben.read(A, &ann.write("x")).unwrap(), "x");
    }

    #[test]
    fn the_oldest_boxes_give_way() {
        let (mut ann, mut ben, cal) = three();
        for i in 1..=MAX_BOXES as u64 + 4 {
            ann.begin(1000 + i);
            ann.share(&[&ben, &cal]);
        }
        assert!(ben.take(A, &ann.published()).is_some());
        assert_eq!(ben.keys.standing(A, 1002), Standing::Missed);
        assert_eq!(ben.keys.standing(A, 1005), Standing::Here);
        assert!(ann.keys.boxes(1500).unwrap().len() <= 1500);
    }

    #[test]
    fn who_lost_their_keys_or_renewed_an_offer_reads_on() {
        let (mut ann, mut ben, _) = three();
        ann.share(&[&ben]);
        ben.take(A, &ann.published());
        ann.write("gone");
        ben.keys = GroupKeys::default();
        ben.start(5000);
        assert!(ann.share(&[&ben]));
        assert_eq!(ben.take(A, &ann.published()), Some(2));
        assert_eq!(ben.read(A, &ann.write("again")).unwrap(), "again");
        for (late, now) in [(false, 9000), (true, 9500)] {
            // A box waits while Ben makes a new offer
            ann.begin(ann.keys.epoch() + 1);
            ann.share(&[&ben]);
            let early = ann.published();
            let said = ann.write("between");
            assert!(ben.keys.renew_offer(&ben.with, now, now).unwrap());
            ann.share(&[&ben]);
            let both = ann.published();
            ben.take(A, if late { &both } else { &early });
            assert_eq!(ben.read(A, &said).unwrap(), "between");
            for _ in 0..3 {
                ann.begin(0);
                ann.share(&[&ben]);
                assert_eq!(ben.take(A, &ann.published()), Some(0));
                assert_eq!(ben.read(A, &ann.write("on")).unwrap(), "on");
            }
        }
    }

    #[test]
    fn a_recorded_box_does_not_open_once_the_offer_is_gone() {
        let (mut ann, mut ben, _) = three();
        ann.share(&[&ben]);
        let recorded = ann.published();
        ben.take(A, &recorded);
        assert!(ben.keys.renew_offer(&ben.with, 9000, 8000).unwrap());
        let opens = |keys: &GroupKeys| {
            // All that is on the device but what it has of Ann
            let mut thief = GroupKeys { offers: keys.offers.clone(), ..Default::default() };
            let all: BTreeMap<String, Vec<Parcel>> = serde_json::from_slice(&recorded).unwrap();
            thief.open(&Fake::new("thief"), "gid", B, A, &all[B]).unwrap().is_some()
        };
        // For as long as it is kept, for boxes that were on their way
        assert!(opens(&ben.keys));
        assert!(!ben.keys.renew_offer(&ben.with, 9500, 9000).unwrap());
        assert!(opens(&ben.keys));
        assert!(!ben.keys.renew_offer(&ben.with, 9999, 9001).unwrap());
        assert!(!opens(&ben.keys));
        // What was given before is still read, and new keys arrive
        assert_eq!(ben.read(A, &ann.write("on")).unwrap(), "on");
        ann.begin(0);
        ann.share(&[&ben]);
        assert_eq!(ben.take(A, &ann.published()), Some(0));
        assert_eq!(ben.read(A, &ann.write("new")).unwrap(), "new");
    }

    #[test]
    fn who_was_forgotten_can_be_read_again() {
        let (mut ann, mut ben, _) = three();
        ann.share(&[&ben]);
        ben.take(A, &ann.published());
        ann.share(&[&ben]);
        ben.keys.forget(A);
        assert!(ben.keys.got().is_empty());
        ann.write("missed");
        assert!(ann.share(&[&ben]));
        assert_eq!(ben.take(A, &ann.published()), Some(2));
        assert_eq!(ben.read(A, &ann.write("back")).unwrap(), "back");
    }

    #[test]
    fn a_box_changed_on_the_way_changes_nothing() {
        let (mut ann, mut ben, _) = three();
        ann.share(&[&ben]);
        let good = String::from_utf8(ann.published()).unwrap();
        for (was, now) in [("[0,1000", "[0,1001"), ("[0,1000", "[1,1000"), ("\"P", "\"P1")] {
            assert!(good.contains(was));
            assert_eq!(ben.take(A, good.replacen(was, now, 1).as_bytes()), None);
            assert!(ben.keys.from.is_empty());
        }
        assert_eq!(ben.take(A, good.as_bytes()), Some(1));
    }

    #[test]
    fn keys_are_worn_once_used_and_old_and_old_epochs_go() {
        let (mut ann, mut ben, _) = three();
        ann.share(&[&ben]);
        assert!(!ann.keys.worn(5000), "nothing was written with them");
        ann.write("1");
        assert!(ann.keys.worn(5000));
        assert!(!ann.keys.worn(1000), "not old yet");
        ann.begin(2000);
        ann.share(&[&ben]);
        ben.take(A, &ann.published());
        ben.keys.tidy(A, 0);
        assert_eq!(ben.keys.standing(A, 1000), Standing::Here);
        ben.keys.tidy(A, 1);
        assert_eq!(ben.keys.standing(A, 1000), Standing::Missed);
        assert_eq!(ben.keys.standing(A, 2000), Standing::Here);
        let _ = C;
    }
}
