//! Store-and-fetch server for Kast.
//!
//! Clients upload a blob they have already encrypted and get back a random
//! id; whoever knows the id can fetch the blob until it expires. The server
//! never sees keys or names, and it does not log addresses.
//!
//!   POST /b        body = blob        -> 201, body = id
//!   GET  /b/<id>                      -> 200, body = blob
//!   GET  /                            -> limits, as JSON
//!
//! It speaks plain HTTP: put it behind a reverse proxy for HTTPS.

use clap::Parser;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, SystemTime};
use tiny_http::{Header, Method, Request, Response, Server};

#[derive(Parser)]
#[command(about = "Store-and-fetch server for Kast")]
struct Args {
    /// Address and port to listen on
    #[arg(long, default_value = "0.0.0.0:8787")]
    listen: String,
    /// Directory the blobs are kept in
    #[arg(long, default_value = "kast-store-data")]
    dir: PathBuf,
    /// Largest blob accepted, in MiB
    #[arg(long, default_value_t = 8)]
    max_mb: u64,
    /// Days a blob is kept
    #[arg(long, default_value_t = 30)]
    ttl_days: u64,
    /// Disk space all blobs together may use, in MiB
    #[arg(long, default_value_t = 1024)]
    quota_mb: u64,
    /// Worker threads
    #[arg(long, default_value_t = 8)]
    threads: usize,
}

struct Store {
    dir: PathBuf,
    max: u64,
    ttl: Duration,
    quota: u64,
    used: AtomicU64,
}

const MIB: u64 = 1024 * 1024;

fn is_id(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn new_id() -> std::io::Result<String> {
    let mut raw = [0u8; 16];
    getrandom::getrandom(&mut raw).map_err(|e| std::io::Error::other(e.to_string()))?;
    Ok(raw.iter().map(|b| format!("{b:02x}")).collect())
}

impl Store {
    /// Delete expired blobs and leftovers of interrupted uploads, and count
    /// what remains.
    fn sweep(&self) {
        let mut used = 0;
        let mut removed = 0;
        let Ok(entries) = fs::read_dir(&self.dir) else {
            return;
        };
        for e in entries.flatten() {
            let Ok(meta) = e.metadata() else { continue };
            let age = meta
                .modified()
                .ok()
                .and_then(|m| SystemTime::now().duration_since(m).ok())
                .unwrap_or_default();
            let name = e.file_name();
            let name = name.to_string_lossy();
            let stale_upload = name.ends_with(".part") && age > Duration::from_secs(3600);
            if (is_id(&name) && age > self.ttl) || stale_upload {
                if fs::remove_file(e.path()).is_ok() {
                    removed += 1;
                }
            } else if is_id(&name) {
                used += meta.len();
            }
        }
        self.used.store(used, Ordering::Relaxed);
        if removed > 0 {
            println!("removed {removed} expired, {} MiB in use", used / MIB);
        }
    }

    fn info(&self) -> String {
        format!(
            "{{\"kast_store\":1,\"max_bytes\":{},\"ttl_days\":{}}}",
            self.max,
            self.ttl.as_secs() / 86400
        )
    }

    fn put(&self, req: &mut Request) -> (u16, String) {
        let Some(len) = req.body_length().map(|l| l as u64) else {
            return (411, "length required".into());
        };
        if len == 0 {
            return (400, "empty".into());
        }
        if len > self.max {
            return (413, "too large".into());
        }
        // Reserved before writing, so parallel uploads cannot pass the quota
        if self.used.fetch_add(len, Ordering::Relaxed) + len > self.quota {
            self.used.fetch_sub(len, Ordering::Relaxed);
            return (507, "server full".into());
        }
        match self.write(req, len) {
            Ok(id) => (201, id),
            Err(e) => {
                self.used.fetch_sub(len, Ordering::Relaxed);
                (400, format!("upload failed: {}", e.kind()))
            }
        }
    }

    fn write(&self, req: &mut Request, len: u64) -> std::io::Result<String> {
        let id = new_id()?;
        let part = self.dir.join(format!("{id}.part"));
        let result = (|| {
            let mut file = fs::File::create(&part)?;
            let copied = std::io::copy(&mut req.as_reader().take(len), &mut file)?;
            if copied != len {
                return Err(std::io::ErrorKind::UnexpectedEof.into());
            }
            file.flush()?;
            fs::rename(&part, self.dir.join(&id))
        })();
        if result.is_err() {
            let _ = fs::remove_file(&part);
        }
        result.map(|_| id)
    }
}

fn header(name: &str, value: &str) -> Header {
    Header::from_bytes(name.as_bytes(), value.as_bytes()).expect("static header")
}

fn text(code: u16, body: String) -> Response<std::io::Cursor<Vec<u8>>> {
    Response::from_string(body).with_status_code(code)
}

fn handle(store: &Store, mut req: Request) {
    let url = req.url().split('?').next().unwrap_or("").to_string();
    let result = match (req.method(), url.as_str()) {
        (Method::Get, "/") => req.respond(
            text(200, store.info()).with_header(header("Content-Type", "application/json")),
        ),
        (Method::Post, "/b") => {
            let (code, body) = store.put(&mut req);
            req.respond(text(code, body))
        }
        (Method::Get, path) => match path.strip_prefix("/b/").filter(|id| is_id(id)) {
            Some(id) => match fs::File::open(store.dir.join(id)) {
                Ok(file) => req.respond(
                    // Sent with its length, so the client can tell how far along it is
                    Response::from_file(file)
                        .with_chunked_threshold(usize::MAX)
                        .with_header(header("Content-Type", "application/octet-stream")),
                ),
                Err(_) => req.respond(text(404, "not found".into())),
            },
            None => req.respond(text(404, "not found".into())),
        },
        _ => req.respond(text(405, "method not allowed".into())),
    };
    // A client that went away mid-reply is not worth a log line
    let _ = result;
}

fn run(args: Args, dir: &Path) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    let store = Arc::new(Store {
        dir: dir.to_path_buf(),
        max: args.max_mb * MIB,
        ttl: Duration::from_secs(args.ttl_days * 86400),
        quota: args.quota_mb * MIB,
        used: AtomicU64::new(0),
    });
    store.sweep();
    let server = Arc::new(
        Server::http(&args.listen).map_err(|e| format!("cannot listen on {}: {e}", args.listen))?,
    );
    println!(
        "kast-store listening on {} (blobs up to {} MiB, kept {} days, {} of {} MiB in use)",
        args.listen,
        args.max_mb,
        args.ttl_days,
        store.used.load(Ordering::Relaxed) / MIB,
        args.quota_mb
    );
    for _ in 0..args.threads.max(1) {
        let (server, store) = (server.clone(), store.clone());
        std::thread::spawn(move || {
            while let Ok(req) = server.recv() {
                handle(&store, req);
            }
        });
    }
    loop {
        std::thread::sleep(Duration::from_secs(3600));
        store.sweep();
    }
}

fn main() {
    let args = Args::parse();
    let dir = args.dir.clone();
    if let Err(e) = run(args, &dir) {
        eprintln!("{e}");
        std::process::exit(1);
    }
}
