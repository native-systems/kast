//! The keys of a one-to-one conversation: how two people agree on a session,
//! and the Double Ratchet that gives every message a key of its own.
//!
//! A session starts from an offer, one-time public keys that each side keeps
//! published in its signed header, and an answer to it in the other side's
//! header. It mixes three X25519 agreements, as X3DH does, with an ML-KEM-768
//! secret. From there on it is the Double Ratchet as Signal describes it, with
//! one difference: a message's place in its chain is worked out from its number
//! in the conversation, which only grows, so no other counters are sent.
//!
//! A message that does not open leaves the keys as they were. The app has the
//! same in app/lib/ratchet.dart, and both have the same test of an exchange.

use super::AnyResult;
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

/// What the ratchet needs from outside: Veilid's cryptography in the client,
/// a stand-in in tests.
pub trait Primitives {
    /// A new key pair: its public key, and the pair as text
    fn new_pair(&self) -> AnyResult<(String, String)>;
    /// The 32 bytes that a pair and a public key agree on
    fn agree(&self, pair: &str, public: &str) -> AnyResult<Key>;
    /// A new ML-KEM key pair: its seed and its public key
    fn new_kem(&self) -> AnyResult<(Vec<u8>, Vec<u8>)>;
    /// What carries a fresh secret to the holder of a public key, and the secret
    fn encapsulate(&self, public: &[u8]) -> AnyResult<(Vec<u8>, Key)>;
    fn decapsulate(&self, seed: &[u8], carried: &[u8]) -> AnyResult<Key>;
    /// Nonce and body
    fn seal(&self, key: &Key, plain: &[u8], ad: &[u8]) -> AnyResult<(Vec<u8>, Vec<u8>)>;
    fn open(&self, key: &Key, nonce: &[u8], body: &[u8], ad: &[u8]) -> AnyResult<Vec<u8>>;
}

pub type Key = [u8; 32];

/// Separates these keys and texts from any other use
pub const RATCHET_DOMAIN: &str = "kast-r1";
/// How far one message can be ahead of the last one in its chain: far more
/// than anyone leaves unread, and still a moment's work
pub(crate) const MAX_CHAIN_STEPS: u64 = 100_000;
/// Keys kept for messages that were passed over and may still come. A writer
/// keeps about a thousand unread messages.
pub(crate) const MAX_KEPT_KEYS: usize = 2000;

fn hmac(key: &[u8], parts: &[&[u8]]) -> Key {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("HMAC takes a key of any length");
    for part in parts {
        mac.update(part);
    }
    mac.finalize().into_bytes().into()
}

/// HKDF-SHA256 (RFC 5869), of 64 bytes in two halves
pub(crate) fn hkdf(salt: &[u8], secret: &[u8], info: &str) -> (Key, Key) {
    let prk = hmac(salt, &[secret]);
    let one = hmac(&prk, &[info.as_bytes(), &[1]]);
    let two = hmac(&prk, &[&one, info.as_bytes(), &[2]]);
    (one, two)
}

/// The root and the chain that follow from a root and a new agreement
fn step(root: &Key, agreed: &Key) -> (Key, Key) {
    hkdf(root, agreed, &format!("{RATCHET_DOMAIN}|step"))
}

/// One step of a chain: the key of the message it stands at, and the chain
/// after it. Neither leads back to what was before.
pub(crate) fn advance(chain: &Key) -> (Key, Key) {
    (hmac(chain, &[&[1]]), hmac(chain, &[&[2]]))
}

/// Keys and other bytes are kept and sent in base64.
pub(crate) mod b64 {
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer, B: AsRef<[u8]>>(bytes: &B, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&data_encoding::BASE64.encode(bytes.as_ref()))
    }
    pub fn deserialize<'de, D: Deserializer<'de>, B: TryFrom<Vec<u8>>>(
        d: D,
    ) -> Result<B, D::Error> {
        let text = String::deserialize(d)?;
        let bytes = data_encoding::BASE64
            .decode(text.as_bytes())
            .map_err(|_| serde::de::Error::custom("not base64"))?;
        B::try_from(bytes).map_err(|_| serde::de::Error::custom("the wrong length"))
    }
}

/// A key as it is kept in the profile
#[derive(Serialize, Deserialize, Clone, Copy, PartialEq)]
pub(crate) struct Kept(#[serde(with = "b64")] pub(crate) Key);

/// One-time keys that the other side can start a session with: an X25519 key,
/// and an ML-KEM-768 key in base64
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct KeyOffer {
    pub k: String,
    pub m: String,
}

impl KeyOffer {
    /// As it stands in the text a header is signed over
    pub fn text(&self) -> String {
        format!("{},{}", self.k, self.m)
    }
}

/// Our own offer, with its secret halves. Used once, then replaced.
#[derive(Serialize, Deserialize, Clone)]
pub struct OwnOffer {
    pair: String,
    #[serde(with = "b64")]
    seed: Vec<u8>,
    #[serde(flatten)]
    pub offer: KeyOffer,
}

impl OwnOffer {
    pub fn make(with: &impl Primitives) -> AnyResult<Self> {
        let (k, pair) = with.new_pair()?;
        let (seed, kem) = with.new_kem()?;
        Ok(Self { pair, seed, offer: KeyOffer { k, m: data_encoding::BASE64.encode(&kem) } })
    }

    /// What the holder of `public` agreed on with the X25519 key
    pub(crate) fn agree(&self, with: &impl Primitives, public: &str) -> AnyResult<Key> {
        with.agree(&self.pair, public)
    }

    /// The secret sent to the ML-KEM key
    pub(crate) fn decapsulate(&self, with: &impl Primitives, carried: &[u8]) -> AnyResult<Key> {
        with.decapsulate(&self.seed, carried)
    }
}

/// What the side that starts a session says of it: all public.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct KeyAnswer {
    /// Which session this is: a time in milliseconds that only grows
    pub e: u64,
    /// The X25519 key of the offer it answers
    pub o: String,
    /// The one-time key of whoever answers, and their first ratchet key
    pub k: String,
    pub r: String,
    /// The ML-KEM ciphertext, base64
    pub c: String,
}

impl KeyAnswer {
    pub fn text(&self) -> String {
        format!("{},{},{},{},{}", self.e, self.o, self.k, self.r, self.c)
    }
}

/// A message as it is stored and sent. All but the body can be read by
/// whoever can read the record, and all of it is signed.
#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct Envelope {
    /// The session it belongs to
    pub e: u64,
    /// The sender's ratchet key, and the number of the first message under it
    pub k: String,
    pub f: u64,
    /// The message's number in the conversation
    pub q: u64,
    /// Nonce, base64
    pub n: String,
    /// The sender's signature over `signed_text`, base64
    pub s: String,
    /// Ciphertext, base64
    pub b: String,
}

impl Envelope {
    fn place(&self, kind: &str, conversation: &str, side: u8) -> String {
        let Self { e, k, f, q, .. } = self;
        format!("{RATCHET_DOMAIN}|{kind}|{conversation}|{side}|{e}|{k}|{f}|{q}")
    }

    /// What the sender's identity key signs; `side` is the sender's. It
    /// covers the encrypted form, so the signature tells nothing of what the
    /// message says, and a message is known to be the contact's before any
    /// key is worked out for it.
    pub fn signed_text(&self, conversation: &str, side: u8) -> String {
        format!("{}|{}|{}", self.place("sent", conversation, side), self.n, self.b)
    }
}

/// Who the two are in a conversation, as keys are agreed on
pub struct Between<'a> {
    pub conversation: &'a str,
    /// Our identity key pair, and its public half
    pub identity: &'a str,
    pub identity_public: &'a str,
    pub peer_identity: &'a str,
}

/// One side's keys in a session.
#[derive(Serialize, Deserialize, Clone)]
pub struct Session {
    #[serde(rename = "e")]
    pub epoch: u64,
    root: Kept,
    /// Our current ratchet key pair, and theirs as last heard
    own: String,
    #[serde(rename = "pub")]
    own_public: String,
    peer: String,
    /// The chain we send with, where it began and the number it stands at
    send: Kept,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    send_first: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    send_next: Option<u64>,
    /// The chain we receive with, and the number it stands at
    #[serde(default, skip_serializing_if = "Option::is_none")]
    receive: Option<Kept>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    receive_next: Option<u64>,
    /// The lowest number a message of theirs can have in this session; none
    /// until one arrived
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub heard_from: Option<u64>,
    /// Keys of messages passed over, by number and ratchet key
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    kept: BTreeMap<u64, BTreeMap<String, Kept>>,
}

fn first_root(
    conversation: &str,
    starter: &str,
    offerer: &str,
    answer: &KeyAnswer,
    kem: &str,
    agreed: [Key; 4],
) -> Key {
    let bound = Sha256::digest(format!("{kem}|{}", answer.c).as_bytes());
    let bound = data_encoding::HEXLOWER.encode(&bound);
    let secret = [&[0xff; 32], agreed.as_flattened()].concat();
    let KeyAnswer { e, o, k, r, .. } = answer;
    let info = format!(
        "{RATCHET_DOMAIN}|session|{conversation}|{e}|{starter}|{offerer}|{o}|{k}|{r}|{bound}"
    );
    hkdf(&[0; 32], &secret, &info).0
}

impl Session {
    /// Start a session from the contact's offer. We can send at once; they
    /// can follow as soon as they read the answer.
    pub fn start(
        with: &impl Primitives,
        who: &Between,
        epoch: u64,
        offer: &KeyOffer,
    ) -> AnyResult<(Self, KeyAnswer)> {
        let b64 = &data_encoding::BASE64;
        let (once, once_pair) = with.new_pair()?;
        let (first, first_pair) = with.new_pair()?;
        let (carried, secret) = with.encapsulate(&b64.decode(offer.m.as_bytes())?)?;
        let answer = KeyAnswer {
            e: epoch,
            o: offer.k.clone(),
            k: once,
            r: first.clone(),
            c: b64.encode(&carried),
        };
        let root = first_root(
            who.conversation,
            who.identity_public,
            who.peer_identity,
            &answer,
            &offer.m,
            [
                with.agree(who.identity, &offer.k)?,
                with.agree(&once_pair, who.peer_identity)?,
                with.agree(&once_pair, &offer.k)?,
                secret,
            ],
        );
        let (root, send) = step(&root, &with.agree(&first_pair, &offer.k)?);
        let session = Self {
            epoch,
            root: Kept(root),
            own: first_pair,
            own_public: first,
            peer: offer.k.clone(),
            send: Kept(send),
            send_first: None,
            send_next: None,
            receive: None,
            receive_next: None,
            heard_from: None,
            kept: BTreeMap::new(),
        };
        Ok((session, answer))
    }

    /// Follow the contact into the session they started from our offer,
    /// which is not to be used again.
    pub fn follow(
        with: &impl Primitives,
        who: &Between,
        offer: &OwnOffer,
        answer: &KeyAnswer,
    ) -> AnyResult<Self> {
        let carried = data_encoding::BASE64.decode(answer.c.as_bytes())?;
        let root = first_root(
            who.conversation,
            who.peer_identity,
            who.identity_public,
            answer,
            &offer.offer.m,
            [
                with.agree(&offer.pair, who.peer_identity)?,
                with.agree(who.identity, &answer.k)?,
                with.agree(&offer.pair, &answer.k)?,
                with.decapsulate(&offer.seed, &carried)?,
            ],
        );
        let (root, receive) = step(&root, &with.agree(&offer.pair, &answer.r)?);
        let (own_public, own) = with.new_pair()?;
        let (root, send) = step(&root, &with.agree(&own, &answer.r)?);
        Ok(Self {
            epoch: answer.e,
            root: Kept(root),
            own,
            own_public,
            peer: answer.r.clone(),
            send: Kept(send),
            send_first: None,
            send_next: None,
            receive: Some(Kept(receive)),
            receive_next: None,
            heard_from: None,
            kept: BTreeMap::new(),
        })
    }

    /// Encrypt our message `seq`, which has to be beyond every one sealed
    /// before it. The session has to be saved before the message leaves. The
    /// envelope is still to be signed.
    pub fn seal(
        &mut self,
        with: &impl Primitives,
        conversation: &str,
        side: u8,
        seq: u64,
        plain: &[u8],
    ) -> AnyResult<Envelope> {
        let first = self.send_first.unwrap_or(seq);
        let at = self.send_next.unwrap_or(seq);
        if seq < at {
            return Err(format!("the key of #{seq} was already used").into());
        }
        if seq - at > MAX_CHAIN_STEPS {
            return Err(format!("#{seq} is too far ahead").into());
        }
        let mut chain = self.send.0;
        for _ in at..seq {
            chain = advance(&chain).1;
        }
        let (key, next) = advance(&chain);
        let mut env = Envelope {
            e: self.epoch,
            k: self.own_public.clone(),
            f: first,
            q: seq,
            n: String::new(),
            s: String::new(),
            b: String::new(),
        };
        let ad = env.place("msg", conversation, side);
        let (nonce, body) = with.seal(&key, plain, ad.as_bytes())?;
        env.n = data_encoding::BASE64.encode(&nonce);
        env.b = data_encoding::BASE64.encode(&body);
        self.send = Kept(next);
        self.send_first = Some(first);
        self.send_next = Some(seq + 1);
        Ok(env)
    }

    /// Walk a chain from `at` to `to`, keeping the keys passed over.
    fn walk(&mut self, mut chain: Key, under: &str, at: u64, to: u64) -> AnyResult<Key> {
        if to.saturating_sub(at) > MAX_CHAIN_STEPS {
            return Err(format!("#{to} is too far ahead").into());
        }
        for seq in at..to {
            let (key, next) = advance(&chain);
            if to - seq <= MAX_KEPT_KEYS as u64 {
                self.kept.entry(seq).or_default().insert(under.to_owned(), Kept(key));
            }
            chain = next;
        }
        Ok(chain)
    }

    /// Decrypt a message of the contact's, whose signature was checked.
    /// `side` is theirs.
    pub fn open(
        &mut self,
        with: &impl Primitives,
        conversation: &str,
        side: u8,
        env: &Envelope,
    ) -> AnyResult<Vec<u8>> {
        // On a copy, which takes this one's place once the message opened
        let mut next = self.clone();
        let plain = next.opened(with, conversation, side, env)?;
        *self = next;
        Ok(plain)
    }

    fn opened(
        &mut self,
        with: &impl Primitives,
        conversation: &str,
        side: u8,
        env: &Envelope,
    ) -> AnyResult<Vec<u8>> {
        let ad = env.place("msg", conversation, side);
        let nonce = data_encoding::BASE64.decode(env.n.as_bytes())?;
        let body = data_encoding::BASE64.decode(env.b.as_bytes())?;
        if env.f > env.q {
            return Err("its chain begins after it".into());
        }
        if env.q > super::MAX_SEQ {
            return Err("its number is out of range".into());
        }
        self.heard_from = Some(self.heard_from.map_or(env.f, |first| first.min(env.f)));
        if let Some(key) = self.kept.get_mut(&env.q).and_then(|under| under.remove(&env.k)) {
            self.kept.retain(|_, under| !under.is_empty());
            return with.open(&key.0, &nonce, &body, ad.as_bytes());
        }
        let chain = if env.k == self.peer {
            let chain = self.receive.ok_or("it names a key that sends nothing")?.0;
            let at = self.receive_next.unwrap_or(env.f);
            if env.q < at {
                return Err(format!("the key of #{} is gone", env.q).into());
            }
            self.walk(chain, &env.k, at, env.q)?
        } else {
            // They heard from us and turned to a new key. What is missing
            // under the last one ends where this one begins.
            if let (Some(chain), Some(at)) = (self.receive, self.receive_next) {
                let peer = self.peer.clone();
                self.walk(chain.0, &peer, at, env.f)?;
            }
            let (root, chain) = step(&self.root.0, &with.agree(&self.own, &env.k)?);
            let chain = self.walk(chain, &env.k, env.f, env.q)?;
            let (own_public, own) = with.new_pair()?;
            let (root, send) = step(&root, &with.agree(&own, &env.k)?);
            self.root = Kept(root);
            self.own = own;
            self.own_public = own_public;
            self.peer = env.k.clone();
            self.send = Kept(send);
            self.send_first = None;
            self.send_next = None;
            chain
        };
        let (key, next) = advance(&chain);
        self.receive = Some(Kept(next));
        self.receive_next = Some(env.q + 1);
        while self.kept_keys() > MAX_KEPT_KEYS {
            self.kept.pop_first();
        }
        with.open(&key, &nonce, &body, ad.as_bytes())
    }

    /// How many keys of messages passed over there are
    fn kept_keys(&self) -> usize {
        self.kept.values().map(BTreeMap::len).sum()
    }

    /// Drop the keys of messages up to `floor`, which are all accounted for.
    pub fn forget(&mut self, floor: u64) {
        self.kept = self.kept.split_off(&floor.saturating_add(1));
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::cell::Cell;

    /// Stands in for Veilid's cryptography, and gives the same every time.
    /// The app's test has the same.
    pub(crate) struct Fake {
        name: &'static str,
        made: Cell<u32>,
    }

    const PRIME: u128 = (1 << 61) - 1;

    fn power(base: u128, mut exponent: u128) -> u128 {
        let (mut result, mut square) = (1, base % PRIME);
        while exponent > 0 {
            if exponent & 1 == 1 {
                result = result * square % PRIME;
            }
            square = square * square % PRIME;
            exponent >>= 1;
        }
        result
    }

    fn hash(parts: &[&[u8]]) -> Key {
        Sha256::digest(parts.concat()).into()
    }

    impl Fake {
        pub(crate) fn new(name: &'static str) -> Self {
            Self { name, made: Cell::new(0) }
        }
        fn next(&self, what: &str) -> Key {
            self.made.set(self.made.get() + 1);
            hash(&[format!("{what}|{}|{}", self.name, self.made.get()).as_bytes()])
        }
    }

    impl Primitives for Fake {
        fn new_pair(&self) -> AnyResult<(String, String)> {
            let secret = self.next("pair")[..7].iter().fold(0u128, |n, b| n << 8 | *b as u128);
            Ok((format!("P{}", power(3, secret)), format!("S{secret}")))
        }
        fn agree(&self, pair: &str, public: &str) -> AnyResult<Key> {
            let agreed = power(public[1..].parse()?, pair[1..].parse()?);
            Ok(hash(&[format!("agree|{agreed}").as_bytes()]))
        }
        fn new_kem(&self) -> AnyResult<(Vec<u8>, Vec<u8>)> {
            let seed = self.next("kem");
            Ok((seed.to_vec(), hash(&[&seed]).to_vec()))
        }
        fn encapsulate(&self, public: &[u8]) -> AnyResult<(Vec<u8>, Key)> {
            let carried = self.next("carried");
            Ok((carried.to_vec(), hash(&[public, &carried])))
        }
        fn decapsulate(&self, seed: &[u8], carried: &[u8]) -> AnyResult<Key> {
            Ok(hash(&[&hash(&[seed]), carried]))
        }
        fn seal(&self, key: &Key, plain: &[u8], ad: &[u8]) -> AnyResult<(Vec<u8>, Vec<u8>)> {
            let nonce = self.next("nonce")[..24].to_vec();
            let tag = hmac(key, &[&nonce, ad, plain]);
            Ok((nonce, [plain, &tag[..16]].concat()))
        }
        fn open(&self, key: &Key, nonce: &[u8], body: &[u8], ad: &[u8]) -> AnyResult<Vec<u8>> {
            let (plain, tag) = body.split_at(body.len().checked_sub(16).ok_or("too short")?);
            if hmac(key, &[nonce, ad, plain])[..16] != *tag {
                return Err("does not open".into());
            }
            Ok(plain.to_vec())
        }
    }

    /// One of the two: ann made the invite and is side 0, ben is side 1
    struct Side {
        with: Fake,
        side: u8,
        session: Session,
    }

    impl Side {
        fn seal(&mut self, seq: u64) -> Envelope {
            let plain = format!("{} {seq}", self.with.name);
            self.session.seal(&self.with, "conv", self.side, seq, plain.as_bytes()).unwrap()
        }
        fn open(&mut self, env: &Envelope) -> AnyResult<String> {
            let plain = self.session.open(&self.with, "conv", 1 - self.side, env)?;
            Ok(String::from_utf8(plain)?)
        }
    }

    fn pair() -> (Side, Side) {
        let (ann, ben) = (Fake::new("ann"), Fake::new("ben"));
        let (ann_public, ann_identity) = ann.new_pair().unwrap();
        let (ben_public, ben_identity) = ben.new_pair().unwrap();
        let offer = OwnOffer::make(&ann).unwrap();
        let who = Between {
            conversation: "conv",
            identity: &ben_identity,
            identity_public: &ben_public,
            peer_identity: &ann_public,
        };
        let (started, answer) = Session::start(&ben, &who, 1000, &offer.offer).unwrap();
        let who = Between {
            conversation: "conv",
            identity: &ann_identity,
            identity_public: &ann_public,
            peer_identity: &ben_public,
        };
        let followed = Session::follow(&ann, &who, &offer, &answer).unwrap();
        assert!(answer.text().starts_with("1000,P"));
        (
            Side { with: ann, side: 0, session: followed },
            Side { with: ben, side: 1, session: started },
        )
    }

    #[test]
    fn an_exchange_is_the_same_as_the_apps() {
        let (mut ann, mut ben) = pair();
        let mut all = String::new();
        let mut note = |env: &Envelope, side: u8| {
            all.push_str(&env.signed_text("conv", side));
            all.push('\n');
        };
        // Both write before either has heard from the other
        let b: Vec<Envelope> = (1..=3).map(|seq| ben.seal(seq)).collect();
        let a: Vec<Envelope> = (1..=2).map(|seq| ann.seal(seq)).collect();
        // Out of order, and one that stays behind for now
        assert_eq!(ann.open(&b[0]).unwrap(), "ben 1");
        assert_eq!(ann.open(&b[2]).unwrap(), "ben 3");
        assert_eq!(ben.open(&a[1]).unwrap(), "ann 2");
        assert_eq!(ben.open(&a[0]).unwrap(), "ann 1");
        // Ben has a new key now, and leaves out a number
        let c = [ben.seal(4), ben.seal(5), ben.seal(7)];
        assert_ne!(c[0].k, b[0].k);
        assert_eq!((c[2].f, c[2].q), (4, 7));
        let d = ann.seal(3);
        assert_eq!(ann.open(&c[2]).unwrap(), "ben 7");
        assert_eq!(ann.open(&b[1]).unwrap(), "ben 2");
        assert_eq!(ann.open(&c[0]).unwrap(), "ben 4");
        assert_eq!(ann.open(&c[1]).unwrap(), "ben 5");
        let e = ann.seal(4);
        assert_eq!(ben.open(&e).unwrap(), "ann 4");
        assert_eq!(ben.open(&d).unwrap(), "ann 3");
        let f = ben.seal(8);
        assert_eq!(ann.open(&f).unwrap(), "ben 8");
        for env in b.iter().chain(&c).chain([&f]) {
            note(env, 1);
        }
        for env in a.iter().chain([&d, &e]) {
            note(env, 0);
        }
        assert_eq!(
            data_encoding::HEXLOWER.encode(&Sha256::digest(all.as_bytes())),
            "d9c379f4fc581c9246aef3d9629a4fc4ae866a2e230ef3bf0d9530a8997df304"
        );
    }

    #[test]
    fn a_key_works_once_and_leads_nowhere_back() {
        let (mut ann, mut ben) = pair();
        let first = ben.seal(1);
        ann.open(&first).unwrap();
        assert!(ann.open(&first).is_err());
        assert!(ben.session.seal(&ben.with, "conv", 1, 1, b"again").is_err());
        // What ann holds after a few turns opens nothing from before
        let old: Vec<Envelope> = (2..=4).map(|seq| ben.seal(seq)).collect();
        for env in &old {
            ann.open(env).unwrap();
        }
        let a = ann.seal(1);
        ben.open(&a).unwrap();
        ann.open(&ben.seal(5)).unwrap();
        let mut thief = Side { with: Fake::new("eve"), side: 0, session: ann.session.clone() };
        for env in old.iter().chain([&first]) {
            assert!(thief.open(env).is_err());
        }
        // and once ann has answered and ben too, nothing that comes later
        ben.open(&ann.seal(2)).unwrap();
        ann.open(&ben.seal(6)).unwrap();
        ben.open(&ann.seal(3)).unwrap();
        let later = ben.seal(7);
        assert!(thief.open(&later).is_err());
        assert_eq!(ann.open(&later).unwrap(), "ben 7");
    }

    #[test]
    fn what_does_not_open_changes_nothing() {
        let (mut ann, mut ben) = pair();
        ben.open(&ann.seal(1)).unwrap();
        let good = ben.seal(1);
        let before = serde_json::to_string(&ann.session).unwrap();
        let but = |change: &dyn Fn(&mut Envelope)| {
            let mut env = good.clone();
            change(&mut env);
            env
        };
        for bad in [
            but(&|e| e.q = 2),
            but(&|e| e.f = 2),
            but(&|e| (e.q, e.f) = (u64::MAX, 1)),
            but(&|e| (e.q, e.f) = (u64::MAX, u64::MAX - 1)),
            but(&|e| e.q = MAX_CHAIN_STEPS + 5),
            but(&|e| e.k = "P5".into()),
            but(&|e| e.e = 7),
            but(&|e| e.n = "AAAA".into()),
            but(&|e| e.b = "".into()),
            but(&|e| e.b = "%".into()),
        ] {
            assert!(ann.open(&bad).is_err());
            assert_eq!(serde_json::to_string(&ann.session).unwrap(), before);
        }
        // Kept and read back in between, as the profile is
        ann.session = serde_json::from_str(&before).unwrap();
        assert_eq!(ann.open(&good).unwrap(), "ben 1");
    }

    #[test]
    fn keys_passed_over_are_kept_within_bounds() {
        let (mut ann, mut ben) = pair();
        let early = ben.seal(1);
        let near = ben.seal(5999);
        let far = ben.seal(6000);
        ann.open(&far).unwrap();
        assert_eq!(ann.session.kept_keys(), MAX_KEPT_KEYS);
        assert!(ann.open(&early).is_err());
        ann.open(&near).unwrap();
        ann.session.forget(5990);
        assert_eq!(ann.session.kept_keys(), 8);
        ann.session.forget(u64::MAX);
        assert_eq!(ann.session.kept_keys(), 0);
    }
}
