//! The keys of a group's messages: a new one for every message.
//!
//! Members of a group often have no conversation with each other, only with its
//! creator. So the creator makes a secret now and then, and sends it to each
//! member in their one-to-one conversation, which has a ratchet of its own. What
//! is written while one secret is in use is an epoch. From the secret every
//! member works out a chain for each writer, and deletes it. A chain gives each
//! message its key and only goes forward: whoever takes a device later finds no
//! key of a message that was read on it.
//!
//! The app has the same in app/lib/group_keys.dart, and both have the same test
//! of the values.

use super::ratchet::{advance, b64, hkdf, Kept, Key, Primitives, MAX_CHAIN_STEPS, MAX_KEPT_KEYS};
use super::AnyResult;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

/// Separates these keys and texts from any other use
const GROUP_KEYS_DOMAIN: &str = "kast-g2";
/// Epochs kept for messages that may still come: more than two months of
/// daily ones, for a device that was away
const MAX_EPOCHS: usize = 64;
/// Secrets of epochs that cannot be divided yet
const MAX_FRESH: usize = 64;

/// A writer's chain at the start of an epoch
fn group_chain(secret: &Key, gid: &str, epoch: u64, tag: &str) -> Key {
    hkdf(&[0; 32], secret, &format!("{GROUP_KEYS_DOMAIN}|chain|{gid}|{epoch}|{tag}")).0
}

/// A group message as it is stored. All but the body can be read by whoever
/// can read the record; the encryption vouches for all of it.
#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct GroupMessage {
    pub gk: u8,
    /// The epoch
    pub e: u64,
    /// The tag of the writer's chain
    pub w: String,
    /// The number of the first message in the chain
    pub f: u64,
    #[serde(with = "b64")]
    n: Vec<u8>,
    #[serde(with = "b64")]
    c: Vec<u8>,
}

impl GroupMessage {
    /// What it is bound to: the group, the record it is stored in, by its
    /// tag, and its place in the keys
    fn aad(&self, gid: &str, head: &str, seq: u64) -> Vec<u8> {
        let Self { e, w, f, .. } = self;
        format!("{GROUP_KEYS_DOMAIN}|msg|{gid}|{head}|{e}|{w}|{f}|{seq}").into_bytes()
    }
}

/// One writer's keys in an epoch
#[derive(Serialize, Deserialize, Clone)]
struct Chain {
    c: Kept,
    /// The number of the first message in this chain; none while unused
    #[serde(default, skip_serializing_if = "Option::is_none")]
    f: Option<u64>,
    /// The number the chain stands at
    #[serde(default, skip_serializing_if = "Option::is_none")]
    n: Option<u64>,
    /// Keys of messages passed over
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    kept: BTreeMap<u64, Kept>,
}

impl Chain {
    /// The key of message `seq`, and the chain once it is used up
    fn at(&self, seq: u64, from: u64) -> AnyResult<(Key, Chain)> {
        if from > seq || self.f.is_some_and(|f| f != from) {
            return Err("its chain does not begin where it says".into());
        }
        let mut next = self.clone();
        if let Some(key) = next.kept.remove(&seq) {
            return Ok((key.0, next));
        }
        let at = self.n.unwrap_or(from);
        if seq < at {
            return Err(format!("the key of #{seq} is gone").into());
        }
        if seq - at > MAX_CHAIN_STEPS {
            return Err(format!("#{seq} is too far ahead").into());
        }
        for passed in at..seq {
            let (key, chain) = advance(&next.c.0);
            if seq - passed <= MAX_KEPT_KEYS as u64 {
                next.kept.insert(passed, Kept(key));
            }
            next.c = Kept(chain);
        }
        let (key, chain) = advance(&next.c.0);
        next.c = Kept(chain);
        next.f = Some(from);
        next.n = seq.checked_add(1);
        while next.kept.len() > MAX_KEPT_KEYS {
            next.kept.pop_first();
        }
        Ok((key, next))
    }
}

/// The chains made from one secret
#[derive(Serialize, Deserialize, Clone)]
struct Epoch {
    e: u64,
    /// The tag our own chain goes by; none if the creator does not list us
    #[serde(default, skip_serializing_if = "Option::is_none")]
    mine: Option<String>,
    /// By the tag of the record each writer had when the epoch was made
    chains: BTreeMap<String, Chain>,
}

/// Creator only: a secret some members have still to be sent
#[derive(Serialize, Deserialize, Clone)]
pub struct Owed {
    pub e: u64,
    /// Base64
    pub s: String,
    /// The conversations with those members, by id
    pub to: BTreeSet<String>,
}

/// How a message's epoch stands to the ones we have
#[derive(Debug, PartialEq)]
pub enum Standing {
    /// We have its keys
    Here,
    /// Its secret has not reached us, or we cannot use it yet
    Ahead,
    /// From before we were given any
    Before,
    /// It passed us by
    Missed,
}

/// Everything one profile keeps of a group's message keys.
#[derive(Serialize, Deserialize, Clone, Default)]
pub struct GroupKeys {
    /// Newest first
    #[serde(default)]
    epochs: Vec<Epoch>,
    /// Secrets not divided into chains yet, by epoch
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    fresh: BTreeMap<u64, Kept>,
    /// Creator only: what members have still to be sent
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub owed: Vec<Owed>,
    /// The first epoch we were given; 0 before that
    #[serde(default)]
    since: u64,
    /// The epoch the creator's header named when we last asked for keys
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asked: Option<u64>,
    /// The newest epoch the creator's header has named
    #[serde(default)]
    pub told: u64,
}

impl GroupKeys {
    pub fn newest(&self) -> u64 {
        self.epochs.first().map_or(0, |e| e.e)
    }

    /// Whether there are keys to write with
    pub fn can_write(&self) -> bool {
        self.epochs.iter().any(|e| e.mine.is_some())
    }

    /// The tags the newest epoch was made for: what the creator's header says
    pub fn writers(&self) -> Vec<String> {
        self.epochs.first().map(|e| e.chains.keys().cloned().collect()).unwrap_or_default()
    }

    /// Write in none of the epochs so far: the group moved
    pub fn stop_writing(&mut self) {
        for epoch in &mut self.epochs {
            epoch.mine = None;
        }
    }

    /// Whether the creator has made keys that did not reach us
    pub fn behind(&self) -> bool {
        self.fresh.is_empty() && (!self.can_write() || self.told > self.newest())
    }

    /// Whether we were ever sent keys
    pub fn had_any(&self) -> bool {
        self.since > 0
    }

    /// Whether the newest epoch began before `time` and was written in
    pub fn worn(&self, time: u64) -> bool {
        self.epochs.first().is_some_and(|e| e.e < time && e.chains.values().any(|c| c.f.is_some()))
    }

    /// A number for a new epoch, above every one known
    pub fn next_epoch(&self, now: u64) -> u64 {
        let known = self.fresh.keys().copied().chain([self.newest(), self.told]).max().unwrap_or(0);
        now.max(known + 1)
    }

    /// The creator sent a secret. Whether it is news.
    pub fn take(&mut self, epoch: u64, secret: Key) -> bool {
        if epoch <= self.newest() || self.fresh.contains_key(&epoch) {
            return false;
        }
        if self.fresh.len() >= MAX_FRESH {
            self.fresh.pop_first();
        }
        self.fresh.insert(epoch, Kept(secret));
        if self.since == 0 || (epoch < self.since && self.epochs.is_empty()) {
            self.since = epoch;
        }
        true
    }

    /// The creator's header names epoch `told` and the tags it was made for,
    /// `listed`: work out the chains of every secret up to there, for them
    /// and for the writers in `known` besides, and delete the secrets. `own`
    /// are the tags we may go by. Only of `told` is it known which of them
    /// the others take ours to be, so an epoch before it is not written in.
    /// Whether anything changed.
    pub fn divide(
        &mut self,
        gid: &str,
        told: u64,
        listed: &BTreeSet<String>,
        known: &BTreeSet<String>,
        own: &[String],
    ) -> bool {
        self.told = self.told.max(told);
        let mut changed = false;
        while let Some(entry) = self.fresh.first_entry().filter(|e| *e.key() <= told) {
            let (epoch, secret) = entry.remove_entry();
            changed = true;
            if epoch <= self.newest() {
                continue;
            }
            let chain = |tag: &String| {
                let c = Kept(group_chain(&secret.0, gid, epoch, tag));
                (tag.clone(), Chain { c, f: None, n: None, kept: BTreeMap::new() })
            };
            let chains = listed.iter().chain(known).chain(own).map(chain).collect();
            let mine = own.iter().find(|tag| epoch == told && listed.contains(*tag)).cloned();
            self.epochs.insert(0, Epoch { e: epoch, mine, chains });
        }
        self.epochs.truncate(MAX_EPOCHS);
        changed
    }

    pub fn standing(&self, epoch: u64) -> Standing {
        if self.epochs.iter().any(|e| e.e == epoch) {
            Standing::Here
        } else if self.fresh.contains_key(&epoch) || self.since == 0 {
            Standing::Ahead
        } else if epoch < self.since {
            Standing::Before
        } else if epoch > self.newest() {
            Standing::Ahead
        } else {
            Standing::Missed
        }
    }

    /// Encrypt our message `seq` for the record with the tag `head`. The keys
    /// have to be saved before it leaves.
    pub fn seal(
        &mut self,
        crypto: &impl Primitives,
        gid: &str,
        head: &str,
        seq: u64,
        plain: &[u8],
    ) -> AnyResult<GroupMessage> {
        const NONE: &str = "there are no keys to write with yet";
        let epoch = self.epochs.iter_mut().find(|e| e.mine.is_some()).ok_or(NONE)?;
        let mine = epoch.mine.clone().ok_or(NONE)?;
        let chain = epoch.chains.get_mut(&mine).ok_or(NONE)?;
        let first = chain.f.unwrap_or(seq);
        let (key, next) = chain.at(seq, first)?;
        let mut msg =
            GroupMessage { gk: 2, e: epoch.e, w: mine, f: first, n: Vec::new(), c: Vec::new() };
        (msg.n, msg.c) = crypto.seal(&key, plain, &msg.aad(gid, head, seq))?;
        *chain = next;
        Ok(msg)
    }

    /// Decrypt message `seq` as stored in the record with the tag `head`.
    /// Whether its writer may go by the tag it names is the caller's to check.
    pub fn open(
        &mut self,
        crypto: &impl Primitives,
        gid: &str,
        head: &str,
        seq: u64,
        msg: &GroupMessage,
    ) -> AnyResult<Vec<u8>> {
        let chain = self
            .epochs
            .iter_mut()
            .find(|e| e.e == msg.e)
            .and_then(|e| e.chains.get_mut(&msg.w))
            .ok_or("its writer was not in the group then")?;
        let (key, next) = chain.at(seq, msg.f)?;
        let plain = crypto.open(&key, &msg.n, &msg.c, &msg.aad(gid, head, seq))?;
        *chain = next;
        Ok(plain)
    }

    /// Everything up to `floor` of the writer who goes by `tags` was read:
    /// drop the keys that nothing can come for any more
    pub fn tidy(&mut self, tags: &[String], floor: u64) {
        let mut past = false;
        for epoch in &mut self.epochs {
            if past {
                epoch.chains.retain(|tag, _| !tags.contains(tag));
                continue;
            }
            for tag in tags {
                let Some(chain) = epoch.chains.get_mut(tag) else { continue };
                chain.kept.retain(|seq, _| *seq > floor);
                // They turned to this epoch, and nothing from before is missing
                past |= chain.f.is_some_and(|first| floor >= first - 1);
            }
        }
        self.epochs.retain(|e| !e.chains.is_empty());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use hmac::{Hmac, Mac};
    use sha2::{Digest, Sha256};
    use std::cell::Cell;

    /// Encryption that gives the same every time; the app's test has the same
    #[derive(Default)]
    struct Plain(Cell<u8>);

    fn tag(key: &Key, nonce: &[u8], ad: &[u8], plain: &[u8]) -> [u8; 16] {
        let mut mac = Hmac::<Sha256>::new_from_slice(key).unwrap();
        for part in [nonce, ad, plain] {
            mac.update(part);
        }
        mac.finalize().into_bytes()[..16].try_into().unwrap()
    }

    impl Primitives for Plain {
        fn seal(&self, key: &Key, plain: &[u8], ad: &[u8]) -> AnyResult<(Vec<u8>, Vec<u8>)> {
            self.0.set(self.0.get() + 1);
            let mut nonce = vec![0; 24];
            nonce[0] = self.0.get();
            let body = [plain, &tag(key, &nonce, ad, plain)].concat();
            Ok((nonce, body))
        }
        fn open(&self, key: &Key, nonce: &[u8], body: &[u8], ad: &[u8]) -> AnyResult<Vec<u8>> {
            let (plain, end) = body.split_at(body.len().checked_sub(16).ok_or("too short")?);
            if tag(key, nonce, ad, plain) != *end {
                return Err("does not open".into());
            }
            Ok(plain.to_vec())
        }
        fn new_pair(&self) -> AnyResult<(String, String)> {
            unimplemented!()
        }
        fn agree(&self, _: &str, _: &str) -> AnyResult<Key> {
            unimplemented!()
        }
        fn new_kem(&self) -> AnyResult<(Vec<u8>, Vec<u8>)> {
            unimplemented!()
        }
        fn encapsulate(&self, _: &[u8]) -> AnyResult<(Vec<u8>, Key)> {
            unimplemented!()
        }
        fn decapsulate(&self, _: &[u8], _: &[u8]) -> AnyResult<Key> {
            unimplemented!()
        }
    }

    const A: &str = "aaaaaaaaaaaaaaaa";
    const B: &str = "bbbbbbbbbbbbbbbb";

    fn tags(tags: &[&str]) -> BTreeSet<String> {
        tags.iter().map(|t| t.to_string()).collect()
    }

    #[test]
    fn keys_are_worn_once_used_and_old() {
        let mut keys = GroupKeys::default();
        assert!(!keys.worn(u64::MAX));
        add(&mut keys, A, 1000, 1);
        assert!(!keys.worn(5000), "nothing was written with them");
        keys.seal(&Plain::default(), "gid", A, 1, b"x").unwrap();
        assert!(keys.worn(5000));
        assert!(!keys.worn(1000), "not old yet");
        add(&mut keys, A, 2000, 2);
        assert!(!keys.worn(5000), "the newest is unused");
    }

    fn add(keys: &mut GroupKeys, own: &str, epoch: u64, byte: u8) {
        assert!(keys.take(epoch, [byte; 32]));
        assert!(keys.divide("gid", epoch, &tags(&[A, B]), &tags(&[]), &[own.into()]));
    }

    fn keys(own: &str) -> GroupKeys {
        let mut keys = GroupKeys::default();
        add(&mut keys, own, 1000, 1);
        keys
    }

    fn json(keys: &GroupKeys) -> String {
        serde_json::to_string(keys).unwrap()
    }

    #[test]
    fn the_values_are_the_same_as_the_apps() {
        let (crypto, mut keys) = (Plain::default(), keys(A));
        let mut said = String::new();
        for seq in [5, 6, 9] {
            let m = keys.seal(&crypto, "gid", A, seq, format!("#{seq}").as_bytes()).unwrap();
            let b64 = |bytes: &[u8]| data_encoding::BASE64.encode(bytes);
            said += &format!("{}|{}|{}|{}|{}\n", m.e, m.w, m.f, b64(&m.n), b64(&m.c));
        }
        assert_eq!(
            data_encoding::HEXLOWER.encode(&Sha256::digest(said)),
            "d6047b9ddd8072d16378a20506363126e6d9d7d65517336efd5beb986ee37f92"
        );
    }

    #[test]
    fn messages_open_in_any_order_once_each() {
        let (crypto, mut ann, mut ben) = (Plain::default(), keys(A), keys(B));
        let said: Vec<_> =
            (3..=6).map(|seq| (seq, ann.seal(&crypto, "gid", A, seq, b"x").unwrap())).collect();
        for at in [2, 0, 3, 1] {
            // Kept and read back as the profile is
            ben = serde_json::from_str(&json(&ben)).unwrap();
            let (seq, m) = &said[at];
            assert_eq!(ben.open(&crypto, "gid", A, *seq, m).unwrap(), b"x");
        }
        for (seq, m) in &said {
            assert!(ben.open(&crypto, "gid", A, *seq, m).is_err());
        }
        assert!(ann.seal(&crypto, "gid", A, 6, b"x").is_err());
    }

    #[test]
    fn one_that_does_not_open_changes_nothing() {
        let (crypto, mut ann, mut ben) = (Plain::default(), keys(A), keys(B));
        let m = ann.seal(&crypto, "gid", A, 7, b"x").unwrap();
        let before = json(&ben);
        let with = |w: &str, f: u64| GroupMessage { w: w.into(), f, ..m.clone() };
        for (gid, head, seq, bad) in [
            ("gid", B, 7, m.clone()),
            ("dig", A, 7, m.clone()),
            ("gid", A, 8, m.clone()),
            ("gid", A, 7, with(A, 6)),
            ("gid", A, 7, with(A, 8)),
            ("gid", A, 7, with(B, 7)),
            ("gid", A, 7, with("cccccccccccccccc", 7)),
            ("gid", A, u64::MAX, m.clone()),
        ] {
            assert!(ben.open(&crypto, gid, head, seq, &bad).is_err());
        }
        assert_eq!(json(&ben), before);
        assert!(ben.open(&crypto, "gid", A, 7, &m).is_ok());
    }

    #[test]
    fn a_secret_is_kept_only_until_the_creators_header_has_it() {
        let mut keys = GroupKeys::default();
        assert!(keys.take(1000, [9; 32]));
        let secret = data_encoding::BASE64.encode(&[9; 32]);
        let own = ["cccccccccccccccc".to_string(), B.to_string()];
        assert!(!keys.divide("gid", 999, &tags(&[A, B]), &tags(&[]), &own));
        assert!(json(&keys).contains(&secret) && keys.standing(1000) == Standing::Ahead);
        assert!(keys.divide("gid", 1000, &tags(&[A, B]), &tags(&[]), &own));
        assert!(!json(&keys).contains(&secret));
        assert_eq!(keys.epochs[0].mine.as_deref(), Some(B));
        // Behind the header, an epoch is read and not written in
        assert!(keys.take(2000, [8; 32]));
        assert!(keys.divide("gid", 3000, &tags(&[A, B]), &tags(&[]), &own));
        assert!(keys.epochs[0].mine.is_none() && keys.can_write() && keys.behind());
        keys.stop_writing();
        assert!(!keys.can_write());
    }

    #[test]
    fn how_an_epoch_stands_to_ours() {
        let mut keys = keys(A);
        add(&mut keys, A, 3000, 2);
        for (epoch, standing) in [
            (1000, Standing::Here),
            (999, Standing::Before),
            (2000, Standing::Missed),
            (3001, Standing::Ahead),
        ] {
            assert_eq!(keys.standing(epoch), standing);
        }
        assert_eq!(GroupKeys::default().standing(5), Standing::Ahead);
        assert!(!keys.take(3000, [0; 32]));
        assert_eq!(keys.next_epoch(5), 3001);
    }

    #[test]
    fn old_chains_go_once_their_writer_has_turned_to_a_new_epoch() {
        let (crypto, mut ann, mut ben) = (Plain::default(), keys(A), keys(B));
        let first = ann.seal(&crypto, "gid", A, 1, b"1").unwrap();
        let second = ann.seal(&crypto, "gid", A, 2, b"2").unwrap();
        add(&mut ann, A, 2000, 2);
        add(&mut ben, B, 2000, 2);
        let third = ann.seal(&crypto, "gid", A, 3, b"3").unwrap();
        ben.open(&crypto, "gid", A, 3, &third).unwrap();
        ben.tidy(&[A.into()], 0);
        ben.open(&crypto, "gid", A, 1, &first).unwrap();
        ben.tidy(&[A.into()], 1);
        ben.open(&crypto, "gid", A, 2, &second).unwrap();
        ben.tidy(&[A.into()], 3);
        assert_eq!(ben.epochs[1].chains.keys().collect::<Vec<_>>(), [B]);
    }
}
