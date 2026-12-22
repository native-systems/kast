//! Private relay for Kast.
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
//! It speaks plain HTTP: put it behind a reverse proxy for HTTPS.

use clap::Parser;
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, SystemTime};
use tiny_http::{Header, Method, Request, Response, Server, StatusCode};

mod call;

#[derive(Parser)]
#[command(version, about = "Private relay for Kast")]
struct Args {
    /// Address and port to listen on
    #[arg(long, default_value = "0.0.0.0:8787")]
    listen: String,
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
    /// Worker threads
    #[arg(long, default_value_t = 8)]
    threads: usize,

    /// Voice calls that can run at once; 0 turns calls off
    #[arg(long, default_value_t = 16)]
    max_calls: usize,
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
}

const MIB: u64 = 1024 * 1024;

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

fn header_value(req: &Request, name: &str) -> Option<String> {
    req.headers()
        .iter()
        .find(|h| h.field.as_str().as_str().eq_ignore_ascii_case(name))
        .map(|h| h.value.as_str().to_owned())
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
            "{{\"kast_relay\":1,\"max_bytes\":{},\"ttl_days\":{},\"channel_bytes\":{},\"setup_key\":{},\"calls\":{}}}",
            self.max,
            self.ttl.as_secs() / 86400,
            self.per_channel,
            self.setup_key.is_some(),
            self.max_calls > 0
        )
    }

    /// The channel's directory, if the request proves it holds the secret.
    fn authorized(&self, req: &Request, channel: &str) -> Result<PathBuf, Reply> {
        let secret = header_value(req, "Authorization")
            .and_then(|v| v.strip_prefix("Bearer ").map(|s| s.trim().to_owned()))
            .ok_or((401, "channel secret required".to_owned()))?;
        match channel_of(&secret) {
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
        if let Some(key) = &self.setup_key {
            let given = header_value(req, "X-Kast-Setup").unwrap_or_default();
            if !same(&hex(&Sha256::digest(given.trim())), &hex(&Sha256::digest(key))) {
                return (403, "this relay needs its setup key to create a channel".into());
            }
        }
        let count = fs::read_dir(&self.dir).map(|d| d.count()).unwrap_or(0);
        if count >= self.max_channels {
            return (507, "relay full".into());
        }
        match fs::create_dir(&dir) {
            Ok(()) => (201, "created".into()),
            Err(e) => (500, format!("could not create the channel: {}", e.kind())),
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

    fn put(&self, req: &mut Request, channel: &str) -> Reply {
        let dir = match self.authorized(req, channel) {
            Ok(dir) => dir,
            Err(reply) => return reply,
        };
        if !dir.is_dir() {
            return (404, "no such channel".into());
        }
        let Some(len) = req.body_length().map(|l| l as u64) else {
            return (411, "length required".into());
        };
        if len == 0 {
            return (400, "empty".into());
        }
        if len > self.max {
            return (413, "too large".into());
        }
        if dir_size(&dir) + len > self.per_channel {
            return (507, "channel full".into());
        }
        // Reserved before writing, so parallel uploads cannot pass the quota
        if self.used.fetch_add(len, Ordering::Relaxed) + len > self.quota {
            self.used.fetch_sub(len, Ordering::Relaxed);
            return (507, "relay full".into());
        }
        match write(&dir, req, len) {
            Ok(id) => (201, id),
            Err(e) => {
                self.used.fetch_sub(len, Ordering::Relaxed);
                (400, format!("upload failed: {}", e.kind()))
            }
        }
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

fn write(dir: &Path, req: &mut Request, len: u64) -> std::io::Result<String> {
    let id = new_id()?;
    let part = dir.join(format!("{id}.part"));
    let result = (|| {
        let mut file = fs::File::create(&part)?;
        let copied = std::io::copy(&mut req.as_reader().take(len), &mut file)?;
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

fn header(name: &str, value: &str) -> Header {
    Header::from_bytes(name.as_bytes(), value.as_bytes()).expect("static header")
}

fn text((code, body): Reply) -> Response<std::io::Cursor<Vec<u8>>> {
    Response::from_string(body).with_status_code(code)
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

fn handle(relay: &Relay, mut req: Request) {
    let url = req.url().split('?').next().unwrap_or("").to_string();
    let method = req.method().clone();
    let result = match (&method, target(&url)) {
        (Method::Get, None) if url == "/" => req.respond(
            text((200, relay.info())).with_header(header("Content-Type", "application/json")),
        ),
        (_, None) => req.respond(text((404, "not found".into()))),
        (Method::Put, Some(Target::Channel(c))) => {
            let reply = relay.create(&req, c);
            req.respond(text(reply))
        }
        (Method::Delete, Some(Target::Channel(c))) => {
            let reply = relay.remove_channel(&req, c);
            req.respond(text(reply))
        }
        (Method::Post, Some(Target::Blobs(c))) => {
            let reply = relay.put(&mut req, c);
            req.respond(text(reply))
        }
        (Method::Delete, Some(Target::Blob(c, id))) => {
            let reply = relay.remove_blob(&req, c, id);
            req.respond(text(reply))
        }
        (Method::Get, Some(Target::Blob(c, id))) => match relay.authorized(&req, c) {
            Err(reply) => req.respond(text(reply)),
            Ok(dir) => match fs::File::open(dir.join(id)) {
                Ok(file) => req.respond(
                    // Sent with its length, so the client can tell how far along it is
                    Response::from_file(file)
                        .with_chunked_threshold(usize::MAX)
                        .with_header(header("Content-Type", "application/octet-stream")),
                ),
                Err(_) => req.respond(text((404, "not found".into()))),
            },
        },
        (Method::Get, Some(Target::Call(c, id, side, up))) => {
            return call(relay, req, c, id, side, up);
        }
        _ => req.respond(text((405, "method not allowed".into()))),
    };
    // A client that went away mid-reply is not worth a log line
    let _ = result;
}

/// Take over a connection for one direction of a voice call. The frames are
/// served on a thread of their own, so that calls do not use up the workers.
fn call(relay: &Relay, req: Request, channel: &str, id: &str, side: u8, up: bool) {
    let refuse = |req: Request, reply: Reply| {
        let _ = req.respond(text(reply));
    };
    match relay.authorized(&req, channel) {
        Err(reply) => return refuse(req, reply),
        Ok(dir) if !dir.is_dir() => return refuse(req, (404, "no such channel".into())),
        Ok(_) => {}
    }
    let Some(key) = header_value(&req, "Sec-WebSocket-Key") else {
        return refuse(req, (400, "a WebSocket connection is expected".into()));
    };
    // Two connections listen in each call
    if !up && relay.calls.open() >= relay.max_calls * 2 {
        return refuse(req, (503, "too many calls on this relay right now".into()));
    }
    let response = Response::empty(StatusCode(101))
        .with_header(header("Upgrade", "websocket"))
        .with_header(header("Connection", "Upgrade"))
        .with_header(header("Sec-WebSocket-Accept", &call::accept_key(&key)));
    let mut stream = req.upgrade("websocket", response);
    let calls = relay.calls.clone();
    let (channel, id) = (channel.to_owned(), id.to_owned());
    let serve = move || {
        if up {
            calls.up((channel, id, 1 - side), &mut stream);
        } else {
            calls.down((channel, id, side), &mut stream);
        }
    };
    // Small stacks: a phone that vanishes without closing leaves its "up"
    // thread waiting until the relay restarts
    let _ = std::thread::Builder::new().stack_size(128 * 1024).spawn(serve);
}

fn run(args: Args) -> Result<(), String> {
    let dir = args.dir.clone();
    fs::create_dir_all(&dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    let relay = Arc::new(Relay {
        dir,
        setup_key: args.setup_key.filter(|k| !k.trim().is_empty()),
        max: args.max_mb * MIB,
        ttl: Duration::from_secs(args.ttl_days * 86400),
        per_channel: args.channel_mb * MIB,
        quota: args.quota_mb * MIB,
        max_channels: args.max_channels,
        used: AtomicU64::new(0),
        max_calls: args.max_calls,
        calls: Arc::default(),
    });
    relay.sweep();
    let server = Arc::new(
        Server::http(&args.listen).map_err(|e| format!("cannot listen on {}: {e}", args.listen))?,
    );
    println!(
        "kast-relay listening on {} (blobs up to {} MiB, kept {} days, {} of {} MiB in use, {})",
        args.listen,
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
    for _ in 0..args.threads.max(1) {
        let (server, relay) = (server.clone(), relay.clone());
        std::thread::spawn(move || {
            while let Ok(req) = server.recv() {
                handle(&relay, req);
            }
        });
    }
    loop {
        std::thread::sleep(Duration::from_secs(3600));
        relay.sweep();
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
    fn comparison_needs_equal_strings() {
        assert!(same("abc", "abc"));
        assert!(!same("abc", "abd"));
        assert!(!same("abc", "abcd"));
    }
}
