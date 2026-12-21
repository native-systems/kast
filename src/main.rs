//! kast: proof-of-concept serverless messenger on the Veilid network.
//!
//! Each conversation is one DHT record with two writers, created by the inviter:
//!   side 0 (inviter, the record owner)   subkeys  0..32
//!   side 1 (invitee, a schema member)    subkeys 32..64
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
//! Two delivery paths run side by side:
//!   route  an app_call over the peer's private route; instant, needs both online
//!   dht    the message is written to the record; the peer reads it when next online

use clap::{Parser, Subcommand};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::path::PathBuf;
use std::str::FromStr;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::AsyncBufReadExt;
use tokio::sync::mpsc;
use veilid_core::*;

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
        invite: String,
    },
    /// List contacts
    Contacts,
    /// Chat with a contact: lines typed on stdin are sent, incoming messages are printed
    Chat { name: String },
    /// Send one message and exit once it is stored in the DHT
    Send { name: String, text: String },
}

#[derive(Serialize, Deserialize, Default)]
struct Profile {
    #[serde(default)]
    contacts: std::collections::BTreeMap<String, Contact>,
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
}

/// What an invite code decodes to.
#[derive(Serialize, Deserialize)]
struct Invite {
    id: String,
    /// Record key
    k: String,
    /// Invitee's writer keypair
    w: String,
    /// Subkeys per side of the record
    #[serde(default = "legacy_slots")]
    n: u16,
}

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
        self.extra.insert(seq);
        while self.extra.remove(&(self.floor + 1)) {
            self.floor += 1;
        }
    }
}

#[derive(Serialize, Deserialize, Debug)]
struct Header {
    v: u8,
    /// Sequence number the next message will get; messages 1..next exist
    next: u64,
    /// Base64 private route blob, present while the owner is online
    route: Option<String>,
    /// The writer's identity public key
    id: String,
}

/// A signed and encrypted message, as stored in the DHT.
#[derive(Serialize, Deserialize)]
struct Envelope {
    /// Nonce, base64
    n: String,
    /// Signature over the plaintext, base64
    s: String,
    /// Ciphertext, base64
    b: String,
}

/// A message sent over a private route.
#[derive(Serialize, Deserialize)]
struct Direct {
    /// Conversation id
    c: String,
    e: Envelope,
}

const DOMAIN: &[u8] = b"kast1";

/// What a signature covers: the conversation and the plaintext.
fn signed_data(conversation: &str, plain: &[u8]) -> Vec<u8> {
    let mut data = Vec::with_capacity(DOMAIN.len() + conversation.len() + plain.len() + 2);
    data.extend_from_slice(DOMAIN);
    data.push(b'|');
    data.extend_from_slice(conversation.as_bytes());
    data.push(b'|');
    data.extend_from_slice(plain);
    data
}

/// Sign with our identity and encrypt for the peer's.
fn seal(api: &VeilidAPI, contact: &Contact, plain: &[u8]) -> AnyResult<Envelope> {
    let peer = contact.peer_identity.as_deref().ok_or("the contact has not accepted the invite yet")?;
    let peer = PublicKey::from_str(peer)?;
    let own = KeyPair::from_str(&contact.identity)?;
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let shared = cs.generate_shared_secret(&peer, &own.secret(), DOMAIN)?;
    let sig = cs.sign(&own.key(), &own.secret(), &signed_data(&contact.id, plain))?;
    let nonce = cs.random_nonce();
    let body = cs.encrypt_aead(plain, &nonce, &shared, None)?;
    let b64 = &data_encoding::BASE64;
    Ok(Envelope {
        n: b64.encode(nonce.as_ref()),
        s: b64.encode(sig.value().as_ref()),
        b: b64.encode(&body),
    })
}

/// Decrypt and check the peer's signature.
fn unseal(api: &VeilidAPI, contact: &Contact, env: &Envelope) -> AnyResult<Message> {
    let peer = contact.peer_identity.as_deref().ok_or("the contact's identity is not known yet")?;
    let peer = PublicKey::from_str(peer)?;
    let own = KeyPair::from_str(&contact.identity)?;
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let shared = cs.generate_shared_secret(&peer, &own.secret(), DOMAIN)?;
    let b64 = &data_encoding::BASE64;
    let nonce = Nonce::new(&b64.decode(env.n.as_bytes())?);
    let plain = cs.decrypt_aead(&b64.decode(env.b.as_bytes())?, &nonce, &shared, None)?;
    let sig = Signature::new(CRYPTO_KIND_VLD0, BareSignature::new(&b64.decode(env.s.as_bytes())?));
    if !cs.verify(&peer, &signed_data(&contact.id, &plain), &sig)? {
        return Err("signature does not match the contact's identity".into());
    }
    Ok(serde_json::from_slice(&plain)?)
}

/// Short code both sides can compare to confirm nobody sits between them.
fn safety_code(api: &VeilidAPI, contact: &Contact) -> AnyResult<Option<String>> {
    let Some(peer) = contact.peer_identity.as_deref() else { return Ok(None) };
    let own = KeyPair::from_str(&contact.identity)?.key().to_string();
    let (a, b) = if own.as_str() < peer { (own.as_str(), peer) } else { (peer, own.as_str()) };
    let crypto = api.crypto()?;
    let cs = crypto.get(CRYPTO_KIND_VLD0).ok_or("VLD0 crypto unavailable")?;
    let digest = cs.generate_hash(format!("{a}|{b}").as_bytes()).value();
    let hex = data_encoding::HEXLOWER.encode(&digest.as_ref()[..8]);
    Ok(Some(format!("{} {} {} {}", &hex[0..4], &hex[4..8], &hex[8..12], &hex[12..16])))
}

#[derive(Serialize, Deserialize, Debug)]
struct Message {
    seq: u64,
    /// Sender's clock, milliseconds since the Unix epoch
    ts: u64,
    text: String,
}

fn header_slot(side: u8, slots: u16) -> ValueSubkey {
    side as ValueSubkey * slots as ValueSubkey
}

fn slot(side: u8, seq: u64, slots: u16) -> ValueSubkey {
    header_slot(side, slots) + (1 + (seq - 1) % (slots as u64 - 1)) as ValueSubkey
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Print an invite as a QR code for the phone app to scan. Drawn for a dark
/// terminal: filled blocks are the code's light modules.
fn print_qr(code: &str) {
    use qrcode::render::unicode::Dense1x2;
    if let Ok(qr) = qrcode::QrCode::new(code.as_bytes()) {
        let image = qr
            .render::<Dense1x2>()
            .dark_color(Dense1x2::Light)
            .light_color(Dense1x2::Dark)
            .build();
        eprintln!("{image}");
    }
}

fn status(msg: impl AsRef<str>) {
    eprintln!("[kast] {}", msg.as_ref());
}

/// Retry an operation while Veilid reports the network is not ready yet.
async fn retry<R, F: std::future::Future<Output = VeilidAPIResult<R>>>(
    what: &str,
    f: impl Fn() -> F,
) -> VeilidAPIResult<R> {
    let mut attempts = 0;
    loop {
        match f().await {
            Err(VeilidAPIError::TryAgain { .. }) | Err(VeilidAPIError::Timeout) if attempts < 60 => {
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

struct Node {
    api: VeilidAPI,
    rc: RoutingContext,
    updates: mpsc::UnboundedReceiver<VeilidUpdate>,
    profile_path: PathBuf,
    profile: Profile,
}

impl Node {
    async fn start(cli: &Cli) -> AnyResult<Self> {
        let dir = cli.data_dir.join(&cli.profile);
        std::fs::create_dir_all(&dir)?;
        let profile_path = dir.join("profile.json");
        let profile = match std::fs::read(&profile_path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(_) => Profile::default(),
        };

        let config = VeilidConfig {
            program_name: "kast".into(),
            namespace: cli.profile.clone(),
            protected_store: VeilidConfigProtectedStore {
                // PoC only: keys are kept in a plain file instead of the OS keychain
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
        status(format!(
            "attached in {:.1}s ({:?})",
            started.elapsed().as_secs_f32(),
            state.state
        ));

        let rc = api.routing_context()?;
        Ok(Self { api, rc, updates, profile_path, profile })
    }

    fn save(&self) -> AnyResult<()> {
        let tmp = self.profile_path.with_extension("json.tmp");
        std::fs::write(&tmp, serde_json::to_vec_pretty(&self.profile)?)?;
        std::fs::rename(&tmp, &self.profile_path)?;
        Ok(())
    }

    async fn write_header(
        &self,
        key: &RecordKey,
        contact: &Contact,
        route: Option<&[u8]>,
    ) -> AnyResult<()> {
        let (side, slots) = (contact.side, contact.slots);
        let mut header = Header {
            v: 2,
            next: contact.next_seq,
            route: route.map(|b| data_encoding::BASE64.encode(b)),
            id: KeyPair::from_str(&contact.identity)?.key().to_string(),
        };
        let mut bytes = serde_json::to_vec(&header)?;
        if bytes.len() > max_value(slots) {
            // Better reachable through the DHT only than not at all
            status("route too large to publish; the contact will use the DHT");
            header.route = None;
            bytes = serde_json::to_vec(&header)?;
        }
        retry("publish header", || async {
            self.rc.set_dht_value(key.clone(), header_slot(side, slots), bytes.clone(), None).await
        })
        .await?;
        Ok(())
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
        if self.profile.contacts.contains_key(name) {
            return Err(format!("you already have a contact named {name}").into());
        }
        Ok(())
    }

    /// Create a conversation record and return the invite code for the contact.
    async fn invite(&mut self, name: &str) -> AnyResult<String> {
        self.check_new_name(name)?;
        let member = Crypto::generate_keypair(CRYPTO_KIND_VLD0)?;
        let member_id = self.api.generate_member_id(&member.key())?;
        let schema = DHTSchema::smpl(
            SIDE_SUBKEYS,
            vec![DHTSchemaSMPLMember { m_key: member_id.value(), m_cnt: SIDE_SUBKEYS }],
        )?;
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
            slots: SIDE_SUBKEYS,
        };
        let invite =
            Invite { id, k: contact.record.clone(), w: member.to_string(), n: SIDE_SUBKEYS };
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
        let bytes = data_encoding::BASE64URL_NOPAD
            .decode(code.trim().as_bytes())
            .map_err(|_| "that is not a valid invite code")?;
        let invite: Invite =
            serde_json::from_slice(&bytes).map_err(|_| "that is not a valid invite code")?;
        if self.profile.contacts.values().any(|c| c.id == invite.id) {
            return Err("you are already part of this conversation".into());
        }
        let key = RecordKey::from_str(&invite.k)?;
        let writer = KeyPair::from_str(&invite.w)?;
        let _ = retry("open conversation", || async {
            self.rc.open_dht_record(key.clone(), Some(writer.clone()), None).await
        })
        .await?;
        // The inviter's side can only be written with the record owner's key,
        // so the identity found there is the inviter's
        let header = retry("read inviter header", || async {
            self.rc.get_dht_value(key.clone(), header_slot(0, invite.n), true).await
        })
        .await?
        .ok_or("the invite is not on the network yet; try again shortly")?;
        let header: Header = serde_json::from_slice(header.data())?;
        let contact = Contact {
            id: invite.id,
            record: invite.k,
            writer: invite.w,
            side: 1,
            identity: Crypto::generate_keypair(CRYPTO_KIND_VLD0)?.to_string(),
            peer_identity: Some(header.id),
            next_seq: 1,
            seen: Seen::default(),
            slots: invite.n,
        };
        self.profile.contacts.insert(name.to_owned(), contact.clone());
        self.save()?;
        self.write_header(&key, &contact, None).await?;
        self.flush(&key, "conversation").await;
        self.rc.close_dht_record(key).await?;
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
    /// Our private route; its blob is published in our header
    own_route: Option<RouteBlob>,
    /// The peer's route as last read from their header
    peer_route: Option<(String, RouteId)>,
}

impl Chat {
    async fn open(node: Node, name: &str) -> AnyResult<Self> {
        let contact = node
            .profile
            .contacts
            .get(name)
            .cloned()
            .ok_or_else(|| format!("no contact named {name}"))?;
        let key = RecordKey::from_str(&contact.record)?;
        let writer = KeyPair::from_str(&contact.writer)?;
        let _ = retry("open conversation", || async {
            node.rc.open_dht_record(key.clone(), Some(writer.clone()), None).await
        })
        .await?;
        Ok(Self { node, name: name.to_owned(), contact, key, own_route: None, peer_route: None })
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

    async fn write_header(&self) -> AnyResult<()> {
        let route = self.own_route.as_ref().map(|r| r.blob.as_slice());
        self.node.write_header(&self.key, &self.contact, route).await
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

    fn deliver(&mut self, msg: &Message, path: &str) -> AnyResult<()> {
        if self.contact.seen.contains(msg.seq) {
            return Ok(());
        }
        self.contact.seen.insert(msg.seq);
        let lag = now_ms().saturating_sub(msg.ts);
        println!("< {}    [#{} via {}, {} ms after sending]", msg.text, msg.seq, path, lag);
        self.save()
    }

    /// Read the peer's outbox from the DHT: pick up their route and any messages we lack.
    async fn sync(&mut self) -> AnyResult<()> {
        let rc = self.node.rc.clone();
        let key = self.key.clone();
        let peer = self.peer_side();
        let slots = self.contact.slots;
        let Some(value) = retry("read peer header", || async {
            rc.get_dht_value(key.clone(), header_slot(peer, slots), true).await
        })
        .await?
        else {
            // The contact has not accepted the invite yet
            return Ok(());
        };
        let header: Header = serde_json::from_slice(value.data())?;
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

        match &header.route {
            Some(b64) if self.peer_route.as_ref().map(|(b, _)| b) != Some(b64) => {
                let blob = data_encoding::BASE64.decode(b64.as_bytes())?;
                match self.node.api.import_remote_private_route(blob) {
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

        let oldest = header.next.saturating_sub(slots as u64 - 1).max(1);
        let wanted: Vec<u64> = (oldest.max(self.contact.seen.floor + 1)..header.next)
            .filter(|seq| !self.contact.seen.contains(*seq))
            .collect();
        // Fetch a batch at a time in parallel, but deliver in order
        for batch in wanted.chunks(FETCH_BATCH) {
            let fetches: Vec<_> = batch
                .iter()
                .map(|&seq| {
                    let (rc, key) = (rc.clone(), key.clone());
                    tokio::spawn(async move {
                        retry("read message", || async {
                            rc.get_dht_value(key.clone(), slot(peer, seq, slots), true).await
                        })
                        .await
                    })
                })
                .collect();
            let mut values = Vec::new();
            for fetch in fetches {
                values.push(fetch.await?);
            }
            for (&seq, value) in batch.iter().zip(values) {
                self.take_stored(seq, value?)?;
            }
        }
        Ok(())
    }

    /// Open one message read from the peer's side of the record and deliver it.
    fn take_stored(&mut self, seq: u64, value: Option<ValueData>) -> AnyResult<()> {
        let Some(value) = value else { return Ok(()) };
        let opened = serde_json::from_slice::<Envelope>(value.data())
            .map_err(Into::into)
            .and_then(|env| unseal(&self.node.api, &self.contact, &env));
        match opened {
            Ok(msg) if msg.seq == seq => self.deliver(&msg, "dht")?,
            // The slot holds an older or newer message; a later sync will retry
            Ok(_) => {}
            Err(e) => status(format!("unreadable message #{seq}: {e}")),
        }
        Ok(())
    }

    async fn send(&mut self, text: &str) -> AnyResult<()> {
        if text.len() > MAX_TEXT {
            return Err(format!("message longer than {MAX_TEXT} bytes").into());
        }
        let seq = self.contact.next_seq;
        let msg = Message { seq, ts: now_ms(), text: text.to_owned() };
        let env = seal(&self.node.api, &self.contact, &serde_json::to_vec(&msg)?)?;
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
        self.contact.next_seq = seq + 1;
        self.save()?;

        // Fast path: runs in the background so a dead route cannot delay the DHT write
        if let Some((_, route_id)) = self.peer_route.clone() {
            let rc = self.node.rc.clone();
            let payload = direct;
            tokio::spawn(async move {
                let started = Instant::now();
                match rc.app_call(Target::RouteId(route_id), payload).await {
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
        let key = self.key.clone();
        let side = self.contact.side;
        retry("store message", || async {
            rc.set_dht_value(key.clone(), slot(side, seq, slots), bytes.clone(), None).await
        })
        .await?;
        self.write_header().await?;
        self.node.flush(&self.key, "message").await;
        status(format!("#{seq} stored in DHT in {} ms", started.elapsed().as_millis()));
        Ok(())
    }

    async fn handle_update(&mut self, update: VeilidUpdate) -> AnyResult<()> {
        match update {
            VeilidUpdate::AppCall(call) => {
                // Acknowledge first so the sender is not kept waiting
                let _ = self.node.api.app_call_reply(call.id(), b"ok".to_vec()).await;
                match serde_json::from_slice::<Direct>(call.message()) {
                    Ok(d) if d.c == self.contact.id => {
                        match unseal(&self.node.api, &self.contact, &d.e) {
                            Ok(msg) => self.deliver(&msg, "route")?,
                            Err(e) => status(format!("rejected direct message: {e}")),
                        }
                    }
                    // For another conversation; it will be read from the DHT later
                    Ok(_) => {}
                    Err(e) => status(format!("unreadable direct message: {e}")),
                }
            }
            VeilidUpdate::ValueChange(change) if change.key == self.key => {
                self.sync().await?;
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

    async fn watch_peer(&self) {
        match self.node.rc.watch_dht_values(self.key.clone(), None, None, None).await {
            Ok(true) => {}
            Ok(false) => status("conversation watch was not accepted; relying on polling"),
            Err(e) => status(format!("could not watch conversation: {e}")),
        }
    }

    async fn run(&mut self) -> AnyResult<()> {
        self.print_safety_code();
        self.publish_route().await?;
        self.sync().await?;
        self.watch_peer().await;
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
                    if let Err(e) = self.sync().await {
                        status(format!("sync failed: {e}"));
                    }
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
        self.node.flush(&self.key, "conversation").await;
        let _ = self.node.rc.close_dht_record(self.key.clone()).await;
        self.node
    }
}

#[tokio::main]
async fn main() {
    let code = match run().await {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("error: {e}");
            1
        }
    };
    // Exit explicitly: a pending blocking read on stdin would otherwise keep
    // the runtime, and so the process, alive after shutdown
    std::process::exit(code);
}

async fn run() -> AnyResult<()> {
    let cli = Cli::parse();

    if let Command::Contacts = cli.command {
        let path = cli.data_dir.join(&cli.profile).join("profile.json");
        let profile: Profile = match std::fs::read(path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(_) => Profile::default(),
        };
        for (name, c) in &profile.contacts {
            println!("{name}\t{}", if c.side == 0 { "invited by you" } else { "invited you" });
        }
        return Ok(());
    }

    let mut node = Node::start(&cli).await?;
    let result = match &cli.command {
        Command::Invite { name } => {
            let r = node.invite(name).await.map(|code| {
                print_qr(&code);
                println!("{code}");
            });
            node.shutdown().await;
            r
        }
        Command::Accept { name, invite } => {
            let r = node.accept(name, invite).await;
            node.shutdown().await;
            r
        }
        Command::Chat { name } => match Chat::open(node, name).await {
            Ok(mut chat) => {
                let r = chat.run().await;
                chat.close().await.shutdown().await;
                r
            }
            Err(e) => Err(e),
        },
        Command::Send { name, text } => match Chat::open(node, name).await {
            Ok(mut chat) => {
                let r = chat.send(text).await;
                chat.close().await.shutdown().await;
                r
            }
            Err(e) => Err(e),
        },
        Command::Contacts => unreachable!(),
    };
    result
}
