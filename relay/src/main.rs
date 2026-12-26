//! Relay for Kast.
//!
//! A relay does two things. Between two contacts it holds a channel, for
//! their encrypted pictures and files and the sound of their calls. For
//! someone who has an account on it, it is a personal relay: it runs the
//! Veilid node their phone would otherwise run (see `node.rs`) and reaches
//! other relays in their place (see `via.rs`).
//!
//! Two contacts share a channel on a relay that one of them runs or trusts.
//! Each holds the channel's secret; the relay knows only its SHA-256, which
//! is the channel's name. Through the channel they leave each other blobs
//! they have already encrypted. The relay never sees keys, names or content,
//! and it does not log addresses.
//!
//!   GET    /                     -> limits, as JSON
//!   PUT    /c/<channel>          -> 201 created, 200 already there
//!   DELETE /c/<channel>          -> 204, with everything in it
//!   POST   /c/<channel>/b        -> 201, body = blob id
//!   GET    /c/<channel>/b/<id>   -> 200, body = blob
//!   DELETE /c/<channel>/b/<id>   -> 204
//!
//! Everything under /c/<channel> needs `Authorization: Bearer <secret>`, the
//! secret in hex, whose SHA-256 is the channel. Creating a channel also needs
//! `X-Kast-Setup: <key>` when the relay was started with a setup key.
//!
//! For someone who has an account:
//!
//!   PUT    /a/<account>              -> 201 created (needs the setup key)
//!   DELETE /a/<account>              -> 204; the node forgets what it held
//!   POST   /a/<account>/node         -> one operation on the node, as JSON
//!   GET    /a/<account>/node/down    -> WebSocket: updates from the network
//!   ANY    /a/<account>/via/<relay>/c/...  -> passed on to that relay
//!
//! An account works like a channel: `Authorization: Bearer <secret>`, whose
//! SHA-256 names it.
//!
//! It speaks plain HTTP: put it behind a reverse proxy for HTTPS. What the
//! server allows of any client, before a request is looked at, is in
//! `http.rs`.

// The node's futures are deeply nested
#![recursion_limit = "256"]

use clap::Parser;
use hyper::Method;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant, SystemTime};
use tokio::sync::Semaphore;

use http::{Answer, Content, Request, Response, Upgrade};

mod call;
mod http;
#[cfg(test)]
mod http_tests;
mod node;
mod onion;
mod via;

#[derive(Parser)]
#[command(version, about = "Private relay for Kast")]
struct Args {
    /// Address and port to listen on [default: 0.0.0.0:8787; with --onion,
    /// none: the relay is then reached through its hidden service only]
    #[arg(long)]
    listen: Option<String>,
    /// Directory the channels are kept in
    #[arg(long, default_value = "kast-relay-data")]
    dir: PathBuf,
    /// Only someone who gives this key may create a channel. Without it,
    /// anyone who can reach the relay may.
    #[arg(long, env = "KAST_RELAY_SETUP_KEY")]
    setup_key: Option<String>,
    /// Largest blob accepted, in MiB
    #[arg(long, default_value_t = 8)]
    max_mb: u64,
    /// Days a blob is kept
    #[arg(long, default_value_t = 30)]
    ttl_days: u64,
    /// Disk space one channel may use, in MiB
    #[arg(long, default_value_t = 256)]
    channel_mb: u64,
    /// Disk space all channels together may use, in MiB
    #[arg(long, default_value_t = 4096)]
    quota_mb: u64,
    /// How many channels may exist
    #[arg(long, default_value_t = 1000)]
    max_channels: usize,
    /// Requests handled at once
    #[arg(long, default_value_t = 8)]
    threads: usize,
    /// Connections open at once, of every kind
    #[arg(long, default_value_t = 512)]
    max_connections: usize,

    /// Voice calls that can run at once; 0 turns calls off
    #[arg(long, default_value_t = 16)]
    max_calls: usize,

    /// Directory the Veilid node keeps its own data in [default: <dir>/node]
    #[arg(long)]
    node_dir: Option<PathBuf>,
    /// How many accounts may exist. An account is one person's phone.
    #[arg(long, default_value_t = 4)]
    max_accounts: usize,
    /// Let account holders reach relays inside this machine's own network.
    /// Only for testing: it opens that network to them.
    #[arg(long)]
    allow_private_relays: bool,
    /// Be a Tor hidden service as well: the relay joins Tor by itself and
    /// prints its address, which ends in .onion
    #[arg(long)]
    onion: bool,
    /// Directory Tor keeps its data and the service's key in
    /// [default: <dir>/tor]
    #[arg(long)]
    onion_dir: Option<PathBuf>,
}

struct Relay {
    dir: PathBuf,
    setup_key: Option<String>,
    max: u64,
    ttl: Duration,
    per_channel: u64,
    quota: u64,
    max_channels: usize,
    used: AtomicU64,
    max_calls: usize,
    calls: Arc<call::Calls>,
    max_accounts: usize,
    node: Arc<node::Node>,
    private_relays: bool,
    /// Call connections being passed on to other relays
    passing: Arc<Limit>,
    /// Places for what each account asks of the node and of other relays
    lanes: Mutex<HashMap<String, Lanes>>,
    /// Places for uploads being received
    uploads: Arc<Semaphore>,
    guesses: Guesses,
}

/// The largest request to the node: a value, in base64, and its envelope
const MAX_NODE_REQUEST: u64 = 2 * MIB;

const MIB: u64 = 1024 * 1024;

/// Uploads received at once. An upload waits for its client, so uploads are
/// counted apart from the handlers and cannot hold them up.
const UPLOADS: usize = 16;
/// Requests one account may have on their way to other relays at once. They
/// wait for the other relay: counted for each account, so that a relay that
/// does not answer holds up nobody but the account that asked for it.
const LANE: usize = 4;
/// Operations one account may have the node doing at once, counted from
/// when their request is read: the app asks for three at a time. Each can be
/// `MAX_NODE_REQUEST` large, so this is also what bounds the memory they
/// take.
const OPS: usize = 8;
/// Call connections one account may have passed on at once: two for a call,
/// and two that may linger from the call before
const PASSING_EACH: usize = 4;
/// Wrong setup keys the relay takes in `GUESS_WINDOW`, from everybody
/// together, before it stops looking at setup keys until the time is over
const GUESSES: u32 = 10;
const GUESS_WINDOW: Duration = Duration::from_secs(60);
/// How long a phone may take nothing of what its listening connection says
const LISTEN_WRITE: Duration = Duration::from_secs(30);
/// How long a phone may leave what its listening connection said
/// unacknowledged before it is taken for gone. Longer than for a call: a
/// phone in a pocket is out of reach for a while now and then, and finds
/// what it missed when it comes back.
const LISTEN_GONE: Duration = Duration::from_secs(120);

/// Lock, also after a thread panicked while it held the lock: what one
/// request broke must not stop all that come after it
pub fn hold<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// An account's places: for its requests on their way to other relays, and
/// for what it asks of the node
#[derive(Clone)]
struct Lanes {
    passing: Arc<Semaphore>,
    asking: Arc<Semaphore>,
}

/// Places that are limited in all and for each holder (a channel, an
/// account), so that one holder cannot take them all
pub struct Limit {
    all: usize,
    each: usize,
    taken: Mutex<HashMap<String, usize>>,
}

/// A place taken from a `Limit`, given back when dropped
pub struct Place {
    limit: Arc<Limit>,
    holder: String,
}

impl Limit {
    pub fn new(all: usize, each: usize) -> Arc<Self> {
        Arc::new(Self { all, each, taken: Mutex::default() })
    }

    pub fn take(self: &Arc<Self>, holder: &str) -> Option<Place> {
        let mut taken = hold(&self.taken);
        let held = taken.get(holder).copied().unwrap_or(0);
        if held >= self.each || taken.values().sum::<usize>() >= self.all {
            return None;
        }
        taken.insert(holder.to_owned(), held + 1);
        Some(Place { limit: self.clone(), holder: holder.to_owned() })
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let mut taken = hold(&self.limit.taken);
        if let Some(held) = taken.get_mut(&self.holder) {
            *held -= 1;
            if *held == 0 {
                taken.remove(&self.holder);
            }
        }
    }
}

/// Wrong setup keys, counted for the whole relay and not for each address:
/// behind a proxy or a hidden service every client has the same one
struct Guesses {
    most: u32,
    window: Duration,
    /// When the count began, and the count
    wrong: Mutex<(Instant, u32)>,
}

impl Guesses {
    fn new(most: u32, window: Duration) -> Self {
        Self { most, window, wrong: Mutex::new((Instant::now(), 0)) }
    }

    /// Whether too many wrong keys came lately for another to be looked at
    fn spent(&self) -> bool {
        let wrong = hold(&self.wrong);
        wrong.0.elapsed() < self.window && wrong.1 >= self.most
    }

    fn wrong(&self) {
        let mut wrong = hold(&self.wrong);
        if wrong.0.elapsed() >= self.window {
            *wrong = (Instant::now(), 0);
        }
        wrong.1 += 1;
    }
}

/// A space taken from the relay's quota for an upload, given back unless
/// the upload was kept
struct Reserved {
    relay: Arc<Relay>,
    len: u64,
    kept: bool,
}

impl Reserved {
    /// The upload is there: the space stays taken
    fn keep(mut self) {
        self.kept = true;
    }
}

impl Drop for Reserved {
    fn drop(&mut self) {
        if !self.kept {
            self.relay.used.fetch_sub(self.len, Ordering::Relaxed);
        }
    }
}

fn is_hex(s: &str, len: usize) -> bool {
    s.len() == len && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    if !s.len().is_multiple_of(2) || !s.is_ascii() {
        return None;
    }
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).ok()).collect()
}

/// The channel a secret opens: the SHA-256 of the secret's bytes, in hex.
fn channel_of(secret_hex: &str) -> Option<String> {
    let secret = unhex(secret_hex).filter(|s| s.len() == 32)?;
    Some(hex(&Sha256::digest(secret)))
}

/// Equal or not, in time that does not depend on where they differ.
fn same(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn new_id() -> std::io::Result<String> {
    let mut raw = [0u8; 16];
    getrandom::getrandom(&mut raw).map_err(|e| std::io::Error::other(e.to_string()))?;
    Ok(hex(&raw))
}

fn dir_size(dir: &Path) -> u64 {
    fs::read_dir(dir)
        .map(|entries| {
            entries
                .flatten()
                .filter(|e| is_hex(&e.file_name().to_string_lossy(), 32))
                .filter_map(|e| e.metadata().ok())
                .map(|m| m.len())
                .sum()
        })
        .unwrap_or(0)
}

type Reply = (u16, String);

impl Relay {
    /// Delete expired blobs and leftovers of interrupted uploads, and count
    /// what remains.
    fn sweep(&self) {
        let mut used = 0;
        let mut removed = 0;
        let Ok(channels) = fs::read_dir(&self.dir) else {
            return;
        };
        for channel in channels.flatten() {
            if !is_hex(&channel.file_name().to_string_lossy(), 64) {
                continue;
            }
            let Ok(entries) = fs::read_dir(channel.path()) else { continue };
            for e in entries.flatten() {
                let Ok(meta) = e.metadata() else { continue };
                let age = meta
                    .modified()
                    .ok()
                    .and_then(|m| SystemTime::now().duration_since(m).ok())
                    .unwrap_or_default();
                let name = e.file_name();
                let name = name.to_string_lossy();
                let blob = is_hex(&name, 32);
                let stale_upload = name.ends_with(".part") && age > Duration::from_secs(3600);
                if (blob && age > self.ttl) || stale_upload {
                    if fs::remove_file(e.path()).is_ok() {
                        removed += 1;
                    }
                } else if blob {
                    used += meta.len();
                }
            }
        }
        self.used.store(used, Ordering::Relaxed);
        if removed > 0 {
            println!("removed {removed} expired, {} MiB in use", used / MIB);
        }
    }

    fn info(&self) -> String {
        format!(
            "{{\"kast_relay\":1,\"max_bytes\":{},\"ttl_days\":{},\"channel_bytes\":{},\"setup_key\":{},\"calls\":{},\"node\":true}}",
            self.max,
            self.ttl.as_secs() / 86400,
            self.per_channel,
            self.setup_key.is_some(),
            self.max_calls > 0
        )
    }

    /// The channel's directory, if the request proves it holds the secret.
    fn authorized(&self, req: &Request, channel: &str) -> Result<PathBuf, Reply> {
        let secret = req
            .header("Authorization")
            .and_then(|v| v.strip_prefix("Bearer ").map(str::trim))
            .ok_or((401, "channel secret required".to_owned()))?;
        match channel_of(secret) {
            Some(opened) if same(&opened, channel) => Ok(self.dir.join(channel)),
            _ => Err((403, "wrong channel secret".into())),
        }
    }

    fn create(&self, req: &Request, channel: &str) -> Reply {
        let dir = match self.authorized(req, channel) {
            Ok(dir) => dir,
            Err(reply) => return reply,
        };
        if dir.is_dir() {
            return (200, "exists".into());
        }
        // An account holder needs no setup key, and is not kept waiting by
        // those who guess at it
        if self.setup_key.is_some() && !self.account_given(req) {
            match self.setup_given(req) {
                Ok(true) => {}
                Ok(false) => {
                    return (403, "this relay needs its setup key to create a channel".into())
                }
                Err(reply) => return reply,
            }
        }
        let count = fs::read_dir(&self.dir)
            .map(|d| d.flatten().filter(|e| is_hex(&e.file_name().to_string_lossy(), 64)).count())
            .unwrap_or(0);
        if count >= self.max_channels {
            return (507, "relay full".into());
        }
        match fs::create_dir(&dir) {
            Ok(()) => (201, "created".into()),
            Err(e) => (500, format!("could not create the channel: {}", e.kind())),
        }
    }

    /// Whether the request carries the relay's setup key. After too many
    /// wrong ones, from anybody, no key is looked at for a while: the answer
    /// is then `429`, for the right key as well.
    fn setup_given(&self, req: &Request) -> Result<bool, Reply> {
        let Some(key) = &self.setup_key else {
            return Ok(false);
        };
        let given = req.header("X-Kast-Setup").unwrap_or_default().trim();
        if given.is_empty() {
            return Ok(false);
        }
        if self.guesses.spent() {
            return Err((429, "too many wrong setup keys: try again in a minute".into()));
        }
        let right = same(&hex(&Sha256::digest(given)), &hex(&Sha256::digest(key)));
        if !right {
            self.guesses.wrong();
        }
        Ok(right)
    }

    /// Whether the request carries the secret of an account on this relay.
    /// An account holder may open channels without the setup key.
    fn account_given(&self, req: &Request) -> bool {
        req.header("X-Kast-Account")
            .and_then(|secret| channel_of(secret.trim()))
            .is_some_and(|id| self.accounts().join(id).is_dir())
    }

    fn accounts(&self) -> PathBuf {
        self.dir.join("accounts")
    }

    /// The account's directory, if the request proves it holds the secret.
    /// An account is named, like a channel, by the hash of its secret.
    fn account(&self, req: &Request, id: &str) -> Result<PathBuf, Reply> {
        let secret = req
            .header("Authorization")
            .and_then(|v| v.strip_prefix("Bearer ").map(str::trim))
            .ok_or((401, "account secret required".to_owned()))?;
        match channel_of(secret) {
            Some(opened) if same(&opened, id) => Ok(self.accounts().join(id)),
            _ => Err((403, "wrong account secret".into())),
        }
    }

    /// The same, for an account that must exist
    fn account_holder(&self, req: &Request, id: &str) -> Result<(), Reply> {
        match self.account(req, id)? {
            dir if dir.is_dir() => Ok(()),
            _ => Err((404, "no such account".into())),
        }
    }

    fn create_account(&self, req: &Request, id: &str) -> Reply {
        let dir = match self.account(req, id) {
            Ok(dir) => dir,
            Err(reply) => return reply,
        };
        if dir.is_dir() {
            return (200, "exists".into());
        }
        // An account can use the node and reach other relays in this one's
        // name: never open to whoever finds the address
        if self.setup_key.is_none() {
            return (403, "this relay takes no accounts: it has no setup key".into());
        }
        match self.setup_given(req) {
            Ok(true) => {}
            Ok(false) => {
                return (403, "this relay needs its setup key to create an account".into())
            }
            Err(reply) => return reply,
        }
        let count = fs::read_dir(self.accounts()).map(|d| d.count()).unwrap_or(0);
        if count >= self.max_accounts {
            return (507, "no room for another account".into());
        }
        match fs::create_dir_all(&dir) {
            Ok(()) => (201, "created".into()),
            Err(e) => (500, format!("could not create the account: {}", e.kind())),
        }
    }

    fn remove_account(&self, req: &Request, id: &str) -> Reply {
        if let Err(reply) = self.account_holder(req, id) {
            return reply;
        }
        let (forgetting, gone) = (self.node.clone(), id.to_owned());
        self.node.spawn(async move { forgetting.forget(&gone).await });
        hold(&self.lanes).remove(id);
        match fs::remove_dir_all(self.accounts().join(id)) {
            Ok(()) => (204, String::new()),
            Err(e) => (500, format!("could not remove the account: {}", e.kind())),
        }
    }

    fn remove_channel(&self, req: &Request, channel: &str) -> Reply {
        let dir = match self.authorized(req, channel) {
            Ok(dir) => dir,
            Err(reply) => return reply,
        };
        if !dir.is_dir() {
            return (404, "no such channel".into());
        }
        let freed = dir_size(&dir);
        match fs::remove_dir_all(&dir) {
            Ok(()) => {
                self.used
                    .fetch_sub(freed.min(self.used.load(Ordering::Relaxed)), Ordering::Relaxed);
                (204, String::new())
            }
            Err(e) => (500, format!("could not remove the channel: {}", e.kind())),
        }
    }

    fn put(self: &Arc<Self>, mut req: Request, channel: &str) -> Answer {
        let dir = match self.authorized(&req, channel) {
            Ok(dir) => dir,
            Err(reply) => return text(reply),
        };
        if !dir.is_dir() {
            return text((404, "no such channel".into()));
        }
        let Some(len) = req.length else {
            return text((411, "length required".into()));
        };
        if len == 0 {
            return text((400, "empty".into()));
        }
        if len > self.max {
            return text((413, "too large".into()));
        }
        if dir_size(&dir) + len > self.per_channel {
            return text((507, "channel full".into()));
        }
        // Reserved before writing, so parallel uploads cannot pass the quota
        if self.used.fetch_add(len, Ordering::Relaxed) + len > self.quota {
            self.used.fetch_sub(len, Ordering::Relaxed);
            return text((507, "relay full".into()));
        }
        let reserved = Reserved { relay: self.clone(), len, kept: false };
        // Received apart from the handlers: it takes as long as the client
        let receive = move |_turn| match write(&dir, &mut req.body, len) {
            Ok(id) => {
                reserved.keep();
                text((201, id))
            }
            Err(e) => {
                drop(reserved);
                text((400, format!("upload failed: {}", e.kind())))
            }
        };
        Answer::Slow(self.uploads.clone(), Box::new(receive))
    }

    /// The largest body a request may carry, by what it asks for. Only an
    /// upload and an operation for the node have one.
    fn body_limit(&self, method: &Method, path: &str) -> u64 {
        if method != Method::POST {
            return 0;
        }
        match account_target(path) {
            Some(Account::Node(_)) => MAX_NODE_REQUEST,
            Some(Account::Via(_, _, there)) => match target(there) {
                Some(Target::Blobs(_)) => self.max,
                _ => 0,
            },
            Some(_) => 0,
            None => match target(path) {
                Some(Target::Blobs(_)) => self.max,
                _ => 0,
            },
        }
    }

    /// The places for what an account asks for
    fn lanes(&self, account: &str) -> Lanes {
        let new = || Lanes {
            passing: Arc::new(Semaphore::new(LANE)),
            asking: Arc::new(Semaphore::new(OPS)),
        };
        hold(&self.lanes).entry(account.to_owned()).or_insert_with(new).clone()
    }

    fn remove_blob(&self, req: &Request, channel: &str, id: &str) -> Reply {
        let dir = match self.authorized(req, channel) {
            Ok(dir) => dir,
            Err(reply) => return reply,
        };
        let path = dir.join(id);
        let Ok(meta) = fs::metadata(&path) else {
            return (404, "not found".into());
        };
        match fs::remove_file(&path) {
            Ok(()) => {
                self.used.fetch_sub(
                    meta.len().min(self.used.load(Ordering::Relaxed)),
                    Ordering::Relaxed,
                );
                (204, String::new())
            }
            Err(e) => (500, format!("could not remove it: {}", e.kind())),
        }
    }
}

fn write(dir: &Path, body: &mut impl Read, len: u64) -> std::io::Result<String> {
    let id = new_id()?;
    let part = dir.join(format!("{id}.part"));
    let result = (|| {
        let mut file = fs::File::create(&part)?;
        let copied = std::io::copy(&mut body.take(len), &mut file)?;
        if copied != len {
            return Err(std::io::ErrorKind::UnexpectedEof.into());
        }
        file.flush()?;
        fs::rename(&part, dir.join(&id))
    })();
    if result.is_err() {
        let _ = fs::remove_file(&part);
    }
    result.map(|_| id)
}

fn text((code, body): Reply) -> Answer {
    Answer::Reply(Response::text(code, body))
}

/// What a path under /c/ names: a channel, its blobs, or one blob.
enum Target<'a> {
    Channel(&'a str),
    Blobs(&'a str),
    Blob(&'a str, &'a str),
    /// One connection of a voice call: the call, the side, and whether the
    /// side sends on it
    Call(&'a str, &'a str, u8, bool),
}

fn target(path: &str) -> Option<Target<'_>> {
    let mut parts = path.strip_prefix("/c/")?.split('/');
    let channel = parts.next().filter(|c| is_hex(c, 64))?;
    match (parts.next(), parts.next(), parts.next()) {
        (None, _, _) => Some(Target::Channel(channel)),
        (Some("b"), None, _) => Some(Target::Blobs(channel)),
        (Some("b"), Some(id), None) if is_hex(id, 32) => Some(Target::Blob(channel, id)),
        (Some("call"), Some(id), Some(side)) if is_hex(id, 32) => {
            let side = match side {
                "0" => 0,
                "1" => 1,
                _ => return None,
            };
            match (parts.next(), parts.next()) {
                (Some("up"), None) => Some(Target::Call(channel, id, side, true)),
                (Some("down"), None) => Some(Target::Call(channel, id, side, false)),
                _ => None,
            }
        }
        _ => None,
    }
}

/// What a path under /a/ names
#[derive(Debug, PartialEq)]
enum Account<'a> {
    Itself(&'a str),
    /// One operation for the node to do
    Node(&'a str),
    /// The connection on which the node tells the phone what happened
    Down(&'a str),
    /// A request to pass on to another relay: the relay, and the path there
    Via(&'a str, &'a str, &'a str),
}

fn account_target(path: &str) -> Option<Account<'_>> {
    let rest = path.strip_prefix("/a/")?;
    let (id, rest) = rest.split_once('/').unwrap_or((rest, ""));
    if !is_hex(id, 64) {
        return None;
    }
    match rest {
        "" => Some(Account::Itself(id)),
        "node" => Some(Account::Node(id)),
        "node/down" => Some(Account::Down(id)),
        _ => {
            let (origin, there) = rest.strip_prefix("via/")?.split_once('/')?;
            // Only what a Kast relay serves: its information, or a channel
            let there = &path[path.len() - there.len() - 1..];
            (there == "/" || target(there).is_some()).then_some(Account::Via(id, origin, there))
        }
    }
}

/// How often the node writes to an idle listening connection, as the phone
/// asked: often while someone is looking, rarely in the background
fn beat(query: &str) -> Duration {
    let asked = query
        .split('&')
        .find_map(|pair| pair.strip_prefix("beat="))
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(30);
    Duration::from_secs(asked.clamp(10, 600))
}

/// Requests under /a/: an account, its node, and what it passes on
fn handle_account(relay: &Arc<Relay>, req: Request, target: Account) -> Answer {
    let id = match target {
        Account::Itself(id) => {
            return text(match req.method {
                Method::PUT => relay.create_account(&req, id),
                Method::DELETE => relay.remove_account(&req, id),
                _ => (405, "method not allowed".into()),
            });
        }
        Account::Node(id) | Account::Down(id) | Account::Via(id, _, _) => id,
    };
    if let Err(reply) = relay.account_holder(&req, id) {
        return text(reply);
    }
    match (req.method.clone(), target) {
        (Method::POST, Account::Node(id)) => {
            // The request is read outside the handlers' threads, in one of
            // the account's own places: it takes as long as the client
            let (relay, id) = (relay.clone(), id.to_owned());
            let places = relay.lanes(&id).asking;
            Answer::Slow(places, Box::new(move |turn| ask_node(&relay, req, id, turn)))
        }
        (Method::GET, Account::Down(id)) => {
            let Some(key) = req.header("Sec-WebSocket-Key") else {
                return text((400, "a WebSocket connection is expected".into()));
            };
            let (node, id, beat) = (relay.node.clone(), id.to_owned(), beat(&req.query));
            let serve = move |mut stream: http::Stream| {
                // Nothing is read from it; a phone that takes nothing of
                // what is written for this long is gone
                stream.timeouts(None, Some(LISTEN_WRITE));
                stream.gone_after(LISTEN_GONE);
                node.listen(&id, beat, &mut stream, |s, line| {
                    call::write_frame(s, call::TEXT, line.as_bytes())
                });
                let _ = call::write_frame(&mut stream, 0x8, b"");
            };
            Answer::Upgrade(Upgrade {
                accept: call::accept_key(key),
                stack: 256 * 1024,
                serve: Box::new(serve),
            })
        }
        (_, Account::Via(id, origin, there)) => {
            let Some(origin) = via::Origin::parse(origin) else {
                return text((400, "not a relay's address".into()));
            };
            pass_on(relay, req, id, origin, there)
        }
        _ => text((405, "method not allowed".into())),
    }
}

/// One operation for the node, for an account. `turn` is the account's
/// place for it, kept until the node is done.
fn ask_node(relay: &Arc<Relay>, mut req: Request, id: String, turn: http::Turn) -> Answer {
    let mut body = Vec::new();
    match (&mut req.body).take(MAX_NODE_REQUEST + 1).read_to_end(&mut body) {
        Ok(_) if body.len() as u64 <= MAX_NODE_REQUEST => {}
        Err(e) if e.kind() == std::io::ErrorKind::TimedOut => {
            return text((408, "the request took too long".into()));
        }
        _ => return text((413, "too large".into())),
    }
    let Ok(request) = serde_json::from_slice::<serde_json::Value>(&body) else {
        return text((400, "not JSON".into()));
    };
    drop(body);
    // Done on the node's own threads, and answered when it is done: an
    // operation can take a minute, and no thread waits for it
    let (answer, answered) = tokio::sync::oneshot::channel();
    let doing = relay.node.clone();
    relay.node.spawn(async move {
        let _turn = turn;
        let reply = match doing.op(&id, &request).await {
            Ok(value) => serde_json::json!({ "ok": value }),
            Err(e) => serde_json::json!({ "err": e }),
        };
        let _ = answer.send(Response::json(reply.to_string()));
    });
    Answer::Later(answered)
}

/// Pass a request on to another relay and give its answer back. The
/// channel's secret comes in X-Kast-Auth, because Authorization holds the
/// account's. The other relay is waited for outside the handlers' threads,
/// in one of the account's own places.
fn pass_on(
    relay: &Arc<Relay>,
    mut req: Request,
    account: &str,
    origin: via::Origin,
    there: &str,
) -> Answer {
    let authorization = req.header("X-Kast-Auth").unwrap_or_default().to_owned();
    let private = relay.private_relays;
    if origin.is_onion() {
        // The app goes there itself, through its own Tor
        return text((502, "that relay is a Tor hidden service: the app reaches it itself".into()));
    }
    let there = there.to_owned();
    if let Some(Target::Call(_, _, _, up)) = target(&there) {
        let Some(key) = req.header("Sec-WebSocket-Key") else {
            return text((400, "a WebSocket connection is expected".into()));
        };
        let Some(passing) = relay.passing.take(account) else {
            return text((503, "too many calls on this relay right now".into()));
        };
        let accept = call::accept_key(key);
        let connect = move |_turn| match via::websocket(&origin, &there, &authorization, private) {
            Ok(mut far) => {
                let serve = move |mut near: http::Stream| {
                    let _passing = passing;
                    near.gone_after(call::GONE);
                    far.gone_after(call::GONE);
                    // A call's connection carries frames one way only. The
                    // side that is read sends all the time while the call
                    // lasts: the phone its sound, the other relay at least
                    // a ping.
                    if up {
                        near.timeouts(Some(call::SILENCE), Some(call::WRITE));
                        far.timeouts(None, Some(call::WRITE));
                        via::pipe(&mut near, &mut far);
                    } else {
                        near.timeouts(None, Some(call::WRITE));
                        far.timeouts(Some(call::SILENCE), Some(call::WRITE));
                        via::pipe(&mut far, &mut near);
                    }
                };
                Answer::Upgrade(Upgrade { accept, stack: 256 * 1024, serve: Box::new(serve) })
            }
            Err(e) => text((502, format!("the other relay did not answer: {e}"))),
        };
        return Answer::Slow(relay.lanes(account).passing, Box::new(connect));
    }
    let most = relay.max;
    let ask = move |_turn| {
        let addresses = match origin.addresses(private) {
            Ok(addresses) => addresses,
            Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
                return text((403, "that address is not reachable through this relay".into()));
            }
            Err(_) => return text((502, "the other relay was not found".into())),
        };
        // The addresses that were checked are the ones connected to
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(10))
            .timeout(Duration::from_secs(300))
            .redirects(0)
            .resolver(move |_: &str| Ok(addresses.clone()))
            .build();
        let out = agent
            .request(req.method.as_str(), &origin.url(&there))
            .set("Authorization", &authorization);
        let result = match (&req.method, req.length) {
            (&Method::POST, Some(len)) if len <= most => {
                out.set("Content-Length", &len.to_string()).send((&mut req.body).take(len))
            }
            (&Method::POST, _) => return text((413, "too large".into())),
            _ => out.call(),
        };
        let answer = match result {
            Ok(answer) | Err(ureq::Error::Status(_, answer)) => answer,
            Err(_) => return text((502, "the other relay did not answer".into())),
        };
        let status = answer.status();
        let length = answer.header("Content-Length").and_then(|l| l.parse::<u64>().ok());
        if length.is_some_and(|l| l > most + 1024) {
            return text((502, "the other relay's answer is too large".into()));
        }
        let kind = answer.content_type().to_owned();
        Answer::Reply(Response {
            status,
            headers: vec![("Content-Type", kind)],
            body: Content::Stream(Box::new(answer.into_reader().take(most + 1024)), length),
        })
    };
    Answer::Slow(relay.lanes(account).passing, Box::new(ask))
}

fn handle(relay: &Arc<Relay>, req: Request) -> Answer {
    let path = req.path.clone();
    if let Some(account) = account_target(&path) {
        return handle_account(relay, req, account);
    }
    let reply = match (&req.method, target(&path)) {
        (&Method::GET, None) if path == "/" => return Answer::Reply(Response::json(relay.info())),
        (_, None) => (404, "not found".into()),
        (&Method::PUT, Some(Target::Channel(c))) => relay.create(&req, c),
        (&Method::DELETE, Some(Target::Channel(c))) => relay.remove_channel(&req, c),
        (&Method::POST, Some(Target::Blobs(c))) => return relay.put(req, c),
        (&Method::DELETE, Some(Target::Blob(c, id))) => relay.remove_blob(&req, c, id),
        (&Method::GET, Some(Target::Blob(c, id))) => match relay.authorized(&req, c) {
            Err(reply) => reply,
            Ok(dir) => {
                let file = fs::File::open(dir.join(id));
                let Some((file, meta)) = file.ok().and_then(|f| f.metadata().ok().map(|m| (f, m)))
                else {
                    return text((404, "not found".into()));
                };
                // Sent with its length, so the client can tell how far along it is
                return Answer::Reply(Response {
                    status: 200,
                    headers: vec![("Content-Type", "application/octet-stream".to_owned())],
                    body: Content::Stream(Box::new(file), Some(meta.len())),
                });
            }
        },
        (&Method::GET, Some(Target::Call(c, id, side, up))) => {
            return call(relay, &req, c, id, side, up);
        }
        _ => (405, "method not allowed".into()),
    };
    text(reply)
}

/// Take over a connection for one direction of a voice call. The frames are
/// served on a thread of their own, so that calls do not use up the
/// handlers; how many there can be is limited for the relay and for each
/// channel.
fn call(relay: &Arc<Relay>, req: &Request, channel: &str, id: &str, side: u8, up: bool) -> Answer {
    match relay.authorized(req, channel) {
        Err(reply) => return text(reply),
        Ok(dir) if !dir.is_dir() => return text((404, "no such channel".into())),
        Ok(_) => {}
    }
    let Some(key) = req.header("Sec-WebSocket-Key") else {
        return text((400, "a WebSocket connection is expected".into()));
    };
    let full = || text((503, "too many calls on this relay right now".into()));
    let (channel, id) = (channel.to_owned(), id.to_owned());
    let serve: Box<dyn FnOnce(http::Stream) + Send> = if up {
        let Some(speaking) = relay.calls.speak(&channel) else {
            return full();
        };
        Box::new(move |mut stream| {
            // A phone in a call sends all the time, muted or not: one that
            // has sent nothing for this long is gone
            stream.timeouts(Some(call::SILENCE), Some(call::WRITE));
            stream.gone_after(call::GONE);
            speaking.serve((channel, id, 1 - side), &mut stream);
        })
    } else {
        let Some(listening) = relay.calls.listen((channel, id, side)) else {
            return full();
        };
        Box::new(move |mut stream| {
            stream.timeouts(None, Some(call::WRITE));
            stream.gone_after(call::GONE);
            listening.serve(&mut stream);
        })
    };
    // Small stacks: there are four of these threads to a call
    Answer::Upgrade(Upgrade { accept: call::accept_key(key), stack: 128 * 1024, serve })
}

/// The relay, as the HTTP server sees it
struct Service(Arc<Relay>);

impl http::App for Service {
    fn body_limit(&self, method: &Method, path: &str) -> u64 {
        self.0.body_limit(method, path)
    }

    fn handle(&self, request: Request) -> Answer {
        handle(&self.0, request)
    }
}

fn run(args: Args) -> Result<(), String> {
    let dir = args.dir.clone();
    fs::create_dir_all(&dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    let setup_key = args.setup_key.filter(|k| !k.trim().is_empty());
    if setup_key.is_none() {
        // An account can use the node, so it is never open to whoever finds
        // the relay
        println!("no setup key: nobody can open an account on this relay");
    }
    let onion_dir = args.onion_dir.unwrap_or_else(|| dir.join("tor"));
    let node_dir = args.node_dir.unwrap_or_else(|| dir.join("node"));
    fs::create_dir_all(&node_dir)
        .map_err(|e| format!("cannot create {}: {e}", node_dir.display()))?;
    println!("starting the Veilid node...");
    let node = node::Node::start(&node_dir)?;
    let relay = Arc::new(Relay {
        dir,
        setup_key,
        max: args.max_mb * MIB,
        ttl: Duration::from_secs(args.ttl_days * 86400),
        per_channel: args.channel_mb * MIB,
        quota: args.quota_mb * MIB,
        max_channels: args.max_channels,
        used: AtomicU64::new(0),
        max_calls: args.max_calls,
        calls: Arc::new(call::Calls::new(args.max_calls)),
        max_accounts: args.max_accounts,
        node,
        private_relays: args.allow_private_relays,
        // Two connections of a call are passed on for each side
        passing: Limit::new(args.max_calls * 2, PASSING_EACH),
        lanes: Mutex::default(),
        uploads: Arc::new(Semaphore::new(UPLOADS)),
        guesses: Guesses::new(GUESSES, GUESS_WINDOW),
    });
    relay.sweep();
    // A hidden service is handed its connections on a port of this machine
    // that nothing outside it can reach, unless an address was asked for
    let listen = args.listen.clone().unwrap_or_else(|| listen_default(args.onion).into());
    let cannot = |e: std::io::Error| format!("cannot listen on {listen}: {e}");
    let listener = std::net::TcpListener::bind(&listen).map_err(cannot)?;
    println!(
        "kast-relay {} (blobs up to {} MiB, kept {} days, {} of {} MiB in use, {})",
        if args.onion && args.listen.is_none() {
            "not listening on the network, a hidden service only".to_owned()
        } else {
            format!("listening on {listen}")
        },
        args.max_mb,
        args.ttl_days,
        relay.used.load(Ordering::Relaxed) / MIB,
        args.quota_mb,
        if relay.setup_key.is_some() {
            "channels need the setup key"
        } else {
            "anyone may create a channel"
        }
    );
    let limits = http::Limits {
        connections: args.max_connections.max(1),
        handlers: args.threads.max(1),
        ..Default::default()
    };
    let server =
        http::Server::start(listener, Arc::new(Service(relay.clone())), limits).map_err(cannot)?;
    if args.onion {
        onion::start(&onion_dir, server.addr())?;
    }
    loop {
        std::thread::sleep(Duration::from_secs(3600));
        relay.sweep();
    }
}

/// Where the relay listens when it was not told: on every address, or for
/// a hidden service on a port of this machine alone, chosen by the system
fn listen_default(onion: bool) -> &'static str {
    if onion {
        "127.0.0.1:0"
    } else {
        "0.0.0.0:8787"
    }
}

fn main() {
    if let Err(e) = run(Args::parse()) {
        eprintln!("{e}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_channel_is_the_hash_of_its_secret() {
        // SHA-256 of 32 zero bytes
        assert_eq!(
            channel_of(&"00".repeat(32)).as_deref(),
            Some("66687aadf862bd776c8fc18b8e9f8e20089714856ee233b3902a591d0d5f2925")
        );
        assert_eq!(channel_of("00"), None);
        assert_eq!(channel_of(&"zz".repeat(32)), None);
    }

    #[test]
    fn paths_name_channels_and_blobs_only() {
        let c = "a".repeat(64);
        let b = "b".repeat(32);
        assert!(matches!(target(&format!("/c/{c}")), Some(Target::Channel(_))));
        assert!(matches!(target(&format!("/c/{c}/b")), Some(Target::Blobs(_))));
        assert!(matches!(target(&format!("/c/{c}/b/{b}")), Some(Target::Blob(_, _))));
        assert!(target(&format!("/c/{c}/b/../{b}")).is_none());
        assert!(target(&format!("/c/{c}/b/{b}/x")).is_none());
        assert!(target("/c/short").is_none());
        assert!(target(&format!("/c/{}", "A".repeat(64))).is_none());
        assert!(target("/b/whatever").is_none());
    }

    #[test]
    fn paths_name_accounts_and_what_they_pass_on() {
        let a = "a".repeat(64);
        let c = "c".repeat(64);
        let b = "b".repeat(32);
        assert_eq!(account_target(&format!("/a/{a}")), Some(Account::Itself(&a)));
        assert_eq!(account_target(&format!("/a/{a}/node")), Some(Account::Node(&a)));
        assert_eq!(account_target(&format!("/a/{a}/node/down")), Some(Account::Down(&a)));
        let there = format!("/c/{c}/b/{b}");
        assert_eq!(
            account_target(&format!("/a/{a}/via/aHR0cHM6Ly94{there}")),
            Some(Account::Via(&a, "aHR0cHM6Ly94", &there))
        );
        assert_eq!(
            account_target(&format!("/a/{a}/via/aHR0cHM6Ly94/")),
            Some(Account::Via(&a, "aHR0cHM6Ly94", "/"))
        );
        // Nothing but a relay's own paths is passed on
        assert_eq!(account_target(&format!("/a/{a}/via/aHR0cHM6Ly94/admin")), None);
        assert_eq!(account_target(&format!("/a/{a}/via/aHR0cHM6Ly94/a/{a}/node")), None);
        assert_eq!(account_target(&format!("/a/{a}/other")), None);
        assert_eq!(account_target("/a/short"), None);
    }

    #[test]
    fn the_heartbeat_is_what_the_phone_asked_within_bounds() {
        assert_eq!(beat(""), Duration::from_secs(30));
        assert_eq!(beat("beat=240"), Duration::from_secs(240));
        assert_eq!(beat("x=1&beat=5"), Duration::from_secs(10));
        assert_eq!(beat("beat=100000"), Duration::from_secs(600));
        assert_eq!(beat("beat=soon"), Duration::from_secs(30));
    }

    #[test]
    fn a_hidden_service_alone_listens_on_this_machine_only() {
        let args = |line: &[&str]| Args::parse_from([&["kast-relay"], line].concat());
        assert_eq!(listen_default(false), "0.0.0.0:8787");
        let alone: std::net::SocketAddr = listen_default(true).parse().unwrap();
        assert!(alone.ip().is_loopback());
        assert_eq!(args(&[]).listen, None);
        assert_eq!(args(&["--onion"]).listen, None);
        assert_eq!(
            args(&["--onion", "--listen", "0.0.0.0:8787"]).listen.as_deref(),
            Some("0.0.0.0:8787")
        );
    }

    #[test]
    fn comparison_needs_equal_strings() {
        assert!(same("abc", "abc"));
        assert!(!same("abc", "abd"));
        assert!(!same("abc", "abcd"));
    }
}
