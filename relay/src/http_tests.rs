//! The relay as a client meets it: the real server on a port of this
//! machine, the relay's own handlers behind it, and a node that has no
//! network. Nothing here leaves the machine.

use super::*;
use crate::http::{App, Limits, Server};
use crate::node::fake::{keypair, record_key, Network};
use data_encoding::BASE64URL_NOPAD;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, ErrorKind};
use std::net::{Shutdown, SocketAddr, TcpStream};
use std::sync::atomic::AtomicUsize;
use std::time::Instant;

const SETUP: &str = "the setup key";
/// How long a test waits for what should happen at once
const PATIENCE: Duration = Duration::from_secs(20);

const BINARY: u8 = 0x2;
const CLOSE: u8 = 0x8;
const PING: u8 = 0x9;
const PONG: u8 = 0xA;

// ------------------------------------------------------------------ a relay

/// A relay that runs, and what stands behind it
struct Running {
    relay: Arc<Relay>,
    network: Network,
    server: Server,
    dir: PathBuf,
}

impl Running {
    fn start() -> Self {
        Self::with(Limits::default(), |_| {})
    }

    /// A relay as `run` makes it with nothing asked for, but for `change`
    fn with(limits: Limits, change: impl FnOnce(&mut Relay)) -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("kast-relay-test-{}-{n}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let (node, network) = node::Node::fake();
        let mut relay = Relay {
            dir: dir.clone(),
            setup_key: Some(SETUP.into()),
            max: 8 * MIB,
            ttl: Duration::from_secs(30 * 86400),
            per_channel: 256 * MIB,
            quota: 4096 * MIB,
            max_channels: 1000,
            used: AtomicU64::new(0),
            max_calls: 16,
            calls: Arc::new(call::Calls::new(16)),
            max_accounts: 4,
            node,
            private_relays: false,
            passing: Limit::new(32, PASSING_EACH),
            lanes: Mutex::default(),
            uploads: Arc::new(Semaphore::new(UPLOADS)),
            guesses: Guesses::new(GUESSES, GUESS_WINDOW),
        };
        change(&mut relay);
        let relay = Arc::new(relay);
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let server = Server::start(listener, Arc::new(Service(relay.clone())), limits).unwrap();
        Self { relay, network, server, dir }
    }

    fn addr(&self) -> SocketAddr {
        self.server.addr()
    }

    /// This relay as another one is told of it
    fn origin(&self) -> String {
        BASE64URL_NOPAD.encode(format!("http://127.0.0.1:{}", self.addr().port()).as_bytes())
    }

    /// Open the channel of secret `n`
    fn channel(&self, n: u8) -> String {
        let path = format!("/c/{}", channel(n));
        let got =
            ask(self.addr(), "PUT", &path, &[bearer(n), ("X-Kast-Setup", SETUP.into())], None);
        assert_eq!(got.status, 201, "{}", got.text());
        path
    }

    /// Open the account of secret `n`
    fn account(&self, n: u8) -> String {
        let path = format!("/a/{}", channel(n));
        let got =
            ask(self.addr(), "PUT", &path, &[bearer(n), ("X-Kast-Setup", SETUP.into())], None);
        assert_eq!(got.status, 201, "{}", got.text());
        path
    }

    /// One operation on the node for the account of secret `n`
    fn node(&self, n: u8, op: Value) -> Value {
        let path = format!("/a/{}/node", channel(n));
        let got = ask(self.addr(), "POST", &path, &[bearer(n)], Some(op.to_string().as_bytes()));
        assert_eq!(got.status, 200, "{}", got.text());
        assert_eq!(got.header("Content-Type"), Some("application/json"));
        serde_json::from_slice(&got.body).unwrap()
    }

    /// Files in a channel that are not blobs: uploads that were not finished
    fn leftovers(&self, n: u8) -> usize {
        let dir = self.dir.join(channel(n));
        let files = fs::read_dir(dir).unwrap().flatten();
        files.filter(|f| !is_hex(&f.file_name().to_string_lossy(), 32)).count()
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn secret(n: u8) -> String {
    hex(&[n; 32])
}

/// The channel, or the account, that secret `n` opens
fn channel(n: u8) -> String {
    channel_of(&secret(n)).unwrap()
}

fn bearer(n: u8) -> (&'static str, String) {
    ("Authorization", format!("Bearer {}", secret(n)))
}

fn eventually(what: &str, mut holds: impl FnMut() -> bool) {
    let started = Instant::now();
    while !holds() {
        assert!(started.elapsed() < PATIENCE, "never happened: {what}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

// ----------------------------------------------------------------- a client

/// An answer as it came over the connection
#[derive(Debug)]
struct Got {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Got {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(n, _)| n.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }

    fn text(&self) -> String {
        String::from_utf8_lossy(&self.body).into_owned()
    }
}

/// One connection to the relay, which sends exactly the bytes it is given
#[derive(Debug)]
struct Client(BufReader<TcpStream>);

impl Client {
    fn connect(addr: SocketAddr) -> Self {
        let tcp = TcpStream::connect(addr).unwrap();
        tcp.set_read_timeout(Some(PATIENCE)).unwrap();
        tcp.set_write_timeout(Some(PATIENCE)).unwrap();
        tcp.set_nodelay(true).unwrap();
        Self(BufReader::new(tcp))
    }

    /// Send bytes as they are. The relay may have closed the connection
    /// already: what it answered is what counts.
    fn send(&mut self, bytes: impl AsRef<[u8]>) -> &mut Self {
        let _ = self.0.get_mut().write_all(bytes.as_ref());
        self
    }

    /// Send a request as a well-behaved client does
    fn request(
        &mut self,
        method: &str,
        path: &str,
        headers: &[(&str, String)],
        body: Option<&[u8]>,
    ) -> &mut Self {
        let mut head = format!("{method} {path} HTTP/1.1\r\nHost: relay\r\n");
        for (name, value) in headers {
            head += &format!("{name}: {value}\r\n");
        }
        if let Some(body) = body {
            head += &format!("Content-Length: {}\r\n", body.len());
        }
        self.send(head + "\r\n");
        self.send(body.unwrap_or_default())
    }

    /// The next answer, or `None` if the connection ends without one
    fn answer(&mut self) -> Option<Got> {
        let mut line = String::new();
        self.0.read_line(&mut line).ok().filter(|n| *n > 0)?;
        let status = line.strip_prefix("HTTP/1.1 ")?.split(' ').next()?.parse().ok()?;
        let mut headers = Vec::new();
        loop {
            line.clear();
            self.0.read_line(&mut line).ok().filter(|n| *n > 0)?;
            let Some((name, value)) = line.trim_end().split_once(':') else {
                break;
            };
            headers.push((name.to_owned(), value.trim().to_owned()));
        }
        let mut got = Got { status, headers, body: Vec::new() };
        if let Some(length) = got.header("Content-Length") {
            got.body = vec![0; length.parse().ok()?];
            self.0.read_exact(&mut got.body).ok()?;
        } else if got.header("Transfer-Encoding").is_some() {
            loop {
                line.clear();
                self.0.read_line(&mut line).ok()?;
                let size = usize::from_str_radix(line.trim(), 16).ok()?;
                let mut chunk = vec![0; size + 2];
                self.0.read_exact(&mut chunk).ok()?;
                if size == 0 {
                    break;
                }
                got.body.extend_from_slice(&chunk[..size]);
            }
        } else if status >= 200 && status != 204 {
            self.0.read_to_end(&mut got.body).ok()?;
        }
        Some(got)
    }

    /// Whether the relay has said anything that was not read yet
    fn has_word(&self) -> bool {
        let tcp = self.0.get_ref();
        tcp.set_nonblocking(true).unwrap();
        let waiting = tcp.peek(&mut [0u8; 1]);
        tcp.set_nonblocking(false).unwrap();
        !self.0.buffer().is_empty() || waiting.is_ok_and(|n| n > 0)
    }

    /// Whether the relay has closed the connection without another word
    fn closed(&mut self) -> bool {
        let mut rest = Vec::new();
        let ended = match self.0.read_to_end(&mut rest) {
            Ok(_) => true,
            Err(e) => {
                matches!(e.kind(), ErrorKind::ConnectionReset | ErrorKind::ConnectionAborted)
            }
        };
        ended && rest.is_empty()
    }

    /// The next frame the relay sends that is not a ping
    fn frame(&mut self) -> std::io::Result<(u8, Vec<u8>)> {
        loop {
            let mut head = [0u8; 2];
            self.0.read_exact(&mut head)?;
            assert_eq!(head[1] & 0x80, 0, "a server does not mask its frames");
            let len = match head[1] & 0x7f {
                126 => {
                    let mut l = [0u8; 2];
                    self.0.read_exact(&mut l)?;
                    u16::from_be_bytes(l) as usize
                }
                127 => {
                    let mut l = [0u8; 8];
                    self.0.read_exact(&mut l)?;
                    u64::from_be_bytes(l) as usize
                }
                l => l as usize,
            };
            let mut payload = vec![0; len];
            self.0.read_exact(&mut payload)?;
            if head[0] & 0x0f != PING {
                return Ok((head[0] & 0x0f, payload));
            }
        }
    }

    /// The next frame, which is text, as JSON
    fn told(&mut self) -> Value {
        let (kind, payload) = self.frame().unwrap();
        assert_eq!(kind, call::TEXT);
        serde_json::from_slice(&payload).unwrap()
    }
}

/// One request on a connection of its own, and its answer
fn ask(
    addr: SocketAddr,
    method: &str,
    path: &str,
    headers: &[(&str, String)],
    body: Option<&[u8]>,
) -> Got {
    Client::connect(addr).request(method, path, headers, body).answer().expect("an answer")
}

/// Send bytes that are no proper request. The relay must refuse them, close
/// the connection, and answer nothing else that was sent along. Returns the
/// status it refused with.
fn refused(addr: SocketAddr, bytes: impl AsRef<[u8]>) -> u16 {
    let text = String::from_utf8_lossy(bytes.as_ref()).into_owned();
    let mut client = Client::connect(addr);
    let got = client.send(bytes).answer().unwrap_or_else(|| panic!("no answer to {text:?}"));
    assert!((400..500).contains(&got.status), "{} to {text:?}", got.status);
    assert_eq!(got.header("Connection"), Some("close"), "{text:?}");
    assert!(client.closed(), "something more was answered to {text:?}");
    got.status
}

/// Ask for a WebSocket: the connection once the relay agreed, or its answer
fn websocket(addr: SocketAddr, path: &str, headers: &[(&str, String)]) -> Result<Client, Got> {
    let mut all = vec![
        ("Upgrade", "websocket".to_owned()),
        ("Connection", "Upgrade".to_owned()),
        // The example of RFC 6455
        ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==".to_owned()),
        ("Sec-WebSocket-Version", "13".to_owned()),
    ];
    all.extend_from_slice(headers);
    let mut client = Client::connect(addr);
    let got = client.request("GET", path, &all, None).answer().expect("an answer");
    if got.status != 101 {
        return Err(got);
    }
    assert_eq!(got.header("Sec-WebSocket-Accept"), Some("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="));
    assert!(got.header("Upgrade").is_some_and(|u| u.eq_ignore_ascii_case("websocket")));
    assert!(got.header("Connection").is_some_and(|c| c.eq_ignore_ascii_case("upgrade")));
    Ok(client)
}

/// A client's frame: masked, as the protocol requires
fn masked(opcode: u8, payload: &[u8]) -> Vec<u8> {
    let mask = [7u8, 99, 250, 31];
    let mut f = vec![0x80 | opcode];
    if payload.len() < 126 {
        f.push(0x80 | payload.len() as u8);
    } else {
        f.push(0x80 | 126);
        f.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    }
    f.extend_from_slice(&mask);
    f.extend(payload.iter().enumerate().map(|(i, b)| b ^ mask[i % 4]));
    f
}

/// Bytes that are not all the same
fn noise(len: usize) -> Vec<u8> {
    (0..len).map(|i| (i * 31 % 251) as u8).collect()
}

// ----------------------------------------------- what the relay always did

#[test]
fn channels_and_blobs_are_kept_as_before() {
    let relay = Running::start();
    let addr = relay.addr();
    let setup = ("X-Kast-Setup", SETUP.to_owned());

    let got = ask(addr, "GET", "/", &[], None);
    assert_eq!(got.status, 200);
    assert_eq!(got.header("Content-Type"), Some("application/json"));
    let info: Value = serde_json::from_slice(&got.body).unwrap();
    assert_eq!(info["kast_relay"], 1);
    assert_eq!(info["max_bytes"], 8 * MIB);
    assert_eq!(info["setup_key"], true);
    assert_eq!(info["calls"], true);
    assert_eq!(info["node"], true);

    // A channel: its secret, and the relay's setup key the first time
    let c = format!("/c/{}", channel(1));
    let got = ask(addr, "PUT", &c, &[], None);
    assert_eq!((got.status, got.text().as_str()), (401, "channel secret required"));
    assert_eq!(got.header("Content-Type"), Some("text/plain; charset=UTF-8"));
    assert_eq!(ask(addr, "PUT", &c, &[bearer(2)], None).status, 403);
    let got = ask(addr, "PUT", &c, &[bearer(1)], None);
    assert_eq!(got.status, 403);
    assert_eq!(got.text(), "this relay needs its setup key to create a channel");
    let wrong = ("X-Kast-Setup", "not it".to_owned());
    assert_eq!(ask(addr, "PUT", &c, &[bearer(1), wrong], None).status, 403);
    let got = ask(addr, "PUT", &c, &[bearer(1), setup.clone()], None);
    assert_eq!((got.status, got.text().as_str()), (201, "created"));
    let got = ask(addr, "PUT", &c, &[bearer(1)], None);
    assert_eq!((got.status, got.text().as_str()), (200, "exists"));

    // A blob goes in and comes out as it went in
    let blobs = format!("{c}/b");
    let got = ask(addr, "POST", &blobs, &[bearer(1)], Some(b"hello"));
    assert_eq!(got.status, 201);
    let small = got.text();
    assert!(is_hex(&small, 32), "{small}");
    let got = ask(addr, "GET", &format!("{blobs}/{small}"), &[bearer(1)], None);
    assert_eq!((got.status, got.body.as_slice()), (200, &b"hello"[..]));
    assert_eq!(got.header("Content-Length"), Some("5"));
    assert_eq!(got.header("Content-Type"), Some("application/octet-stream"));
    // One that takes many reads and many writes
    let large = noise(3 * 1024 * 1024 + 17);
    let got = ask(addr, "POST", &blobs, &[bearer(1)], Some(&large));
    assert_eq!(got.status, 201);
    let id = got.text();
    let got = ask(addr, "GET", &format!("{blobs}/{id}"), &[bearer(1)], None);
    assert_eq!(got.status, 200);
    assert_eq!(got.header("Content-Length"), Some(large.len().to_string().as_str()));
    assert!(got.body == large);
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), 5 + large.len() as u64);
    assert_eq!(relay.leftovers(1), 0);

    // Only for who holds the channel's secret
    let blob = format!("{blobs}/{small}");
    assert_eq!(ask(addr, "GET", &blob, &[], None).status, 401);
    assert_eq!(ask(addr, "GET", &blob, &[bearer(2)], None).status, 403);
    assert_eq!(ask(addr, "DELETE", &blob, &[bearer(2)], None).status, 403);
    assert_eq!(ask(addr, "POST", &blobs, &[bearer(2)], Some(b"x")).status, 403);
    assert_eq!(ask(addr, "POST", &blobs, &[], Some(b"x")).status, 401);

    // What is not an upload
    let got = ask(addr, "POST", &blobs, &[bearer(1)], Some(b""));
    assert_eq!((got.status, got.text().as_str()), (400, "empty"));
    let got = ask(addr, "POST", &blobs, &[bearer(1)], None);
    assert_eq!((got.status, got.text().as_str()), (411, "length required"));
    let nowhere = format!("/c/{}/b", channel(2));
    let got = ask(addr, "POST", &nowhere, &[bearer(2)], Some(b"x"));
    assert_eq!((got.status, got.text().as_str()), (404, "no such channel"));

    // What the relay does not serve
    assert_eq!(ask(addr, "GET", "/nope", &[], None).status, 404);
    assert_eq!(ask(addr, "GET", &format!("{blobs}/../x"), &[bearer(1)], None).status, 404);
    assert_eq!(ask(addr, "GET", &c, &[bearer(1)], None).status, 405);
    assert_eq!(ask(addr, "PATCH", &c, &[bearer(1)], None).status, 405);
    assert_eq!(ask(addr, "PUT", &blob, &[bearer(1)], None).status, 405);

    // Gone when deleted
    let got = ask(addr, "DELETE", &blob, &[bearer(1)], None);
    assert_eq!((got.status, got.body.len()), (204, 0));
    assert_eq!(ask(addr, "GET", &blob, &[bearer(1)], None).status, 404);
    assert_eq!(ask(addr, "DELETE", &blob, &[bearer(1)], None).status, 404);
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), large.len() as u64);
    assert_eq!(ask(addr, "DELETE", &c, &[bearer(2)], None).status, 403);
    assert_eq!(ask(addr, "DELETE", &c, &[bearer(1)], None).status, 204);
    assert_eq!(ask(addr, "DELETE", &c, &[bearer(1)], None).status, 404);
    assert_eq!(ask(addr, "GET", &format!("{blobs}/{id}"), &[bearer(1)], None).status, 404);
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), 0);
}

#[test]
fn one_connection_serves_many_requests() {
    let relay = Running::start();
    let c = relay.channel(1);
    // As the app does it: a connection that is kept, a request after the
    // other, whatever the answers are
    let mut client = Client::connect(relay.addr());
    let mut ids = Vec::new();
    for n in 0..20usize {
        let body = noise(1000 + n);
        let got = client.request("POST", &format!("{c}/b"), &[bearer(1)], Some(&body)).answer();
        let got = got.expect("an answer");
        assert_eq!(got.status, 201);
        assert_eq!(got.header("Connection"), None);
        ids.push((got.text(), body));
        let got = client.request("GET", "/nope", &[], None).answer().unwrap();
        assert_eq!(got.status, 404);
    }
    for (id, body) in &ids {
        let got = client.request("GET", &format!("{c}/b/{id}"), &[bearer(1)], None).answer();
        assert!(got.is_some_and(|got| got.status == 200 && got.body == *body));
        let got = client.request("DELETE", &format!("{c}/b/{id}"), &[bearer(1)], None).answer();
        assert_eq!(got.unwrap().status, 204);
    }
    // Two requests sent at once are answered in their order
    let two = "GET / HTTP/1.1\r\nHost: relay\r\n\r\nGET /nope HTTP/1.1\r\nHost: relay\r\n\r\n";
    client.send(two);
    assert_eq!(client.answer().unwrap().status, 200);
    assert_eq!(client.answer().unwrap().status, 404);
}

#[test]
fn a_refused_upload_is_read_to_its_end() {
    let relay = Running::start();
    let c = relay.channel(1);
    let nowhere = format!("/c/{}/b", channel(2));
    let mut client = Client::connect(relay.addr());
    // Refused for what its head says. The client is still sending the body:
    // it gets its answer all the same, and the connection goes on.
    let body = noise(2 * 1024 * 1024);
    for _ in 0..3 {
        let got = client.request("POST", &format!("{c}/b"), &[bearer(2)], Some(&body)).answer();
        assert_eq!(got.expect("an answer").status, 403);
        let got = client.request("POST", &format!("{c}/b"), &[], Some(&body)).answer();
        assert_eq!(got.expect("an answer").status, 401);
        let got = client.request("POST", &nowhere, &[bearer(2)], Some(&body)).answer();
        assert_eq!(got.expect("an answer").status, 404);
    }
    let got = client.request("POST", &format!("{c}/b"), &[bearer(1)], Some(b"kept")).answer();
    assert_eq!(got.unwrap().status, 201);
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), 4);
    assert_eq!(relay.leftovers(1), 0);

    // A client that waits to be told to send its body is told no at once,
    // and nothing is read
    let waiting = "POST /c/x/b HTTP/1.1\r\nHost: relay\r\nContent-Length: 1000\r\n\
                   Expect: 100-continue\r\n\r\n";
    let mut client = Client::connect(relay.addr());
    let got = client.send(waiting.replace("/c/x/b", &nowhere)).answer().unwrap();
    assert_eq!(got.status, 401);
    assert!(client.closed());
}

#[test]
fn blobs_are_limited_in_size_and_in_all() {
    let relay = Running::with(Limits::default(), |relay| {
        relay.max = 1000;
        relay.per_channel = 2500;
        relay.quota = 4000;
    });
    let addr = relay.addr();
    let (one, two) = (relay.channel(1), relay.channel(2));
    let full = noise(1000);
    let post = |path: &str, n: u8, body: &[u8]| {
        let got = ask(addr, "POST", &format!("{path}/b"), &[bearer(n)], Some(body));
        (got.status, got.text())
    };
    // Too large is too large, whoever asks
    assert_eq!(post(&one, 1, &noise(1001)), (413, "too large".into()));
    assert_eq!(post(&one, 9, &noise(1001)), (413, "too large".into()));
    assert_eq!(post(&one, 1, &full).0, 201);
    assert_eq!(post(&one, 1, &full).0, 201);
    assert_eq!(post(&one, 1, &full), (507, "channel full".into()));
    assert_eq!(post(&two, 2, &full).0, 201);
    assert_eq!(post(&two, 2, &full).0, 201);
    assert_eq!(post(&two, 2, &noise(1)), (507, "relay full".into()));
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), 4000);
    // No more channels than the relay takes
    let relay = Running::with(Limits::default(), |relay| relay.max_channels = 1);
    relay.channel(1);
    let setup = ("X-Kast-Setup", SETUP.to_owned());
    let got = ask(relay.addr(), "PUT", &format!("/c/{}", channel(2)), &[bearer(2), setup], None);
    assert_eq!((got.status, got.text().as_str()), (507, "relay full"));
}

#[test]
fn an_account_asks_the_node_and_listens_to_it() {
    let relay = Running::start();
    let addr = relay.addr();
    let setup = ("X-Kast-Setup", SETUP.to_owned());
    let a = format!("/a/{}", channel(7));

    // An account needs the setup key
    let got = ask(addr, "PUT", &a, &[bearer(7)], None);
    assert_eq!(got.status, 403);
    assert_eq!(got.text(), "this relay needs its setup key to create an account");
    assert_eq!(ask(addr, "PUT", &a, &[], None).status, 401);
    assert_eq!(ask(addr, "PUT", &a, &[bearer(8), setup.clone()], None).status, 403);
    // Not there yet: nothing of it is served
    let state = json!({ "op": "state" }).to_string();
    let got = ask(addr, "POST", &format!("{a}/node"), &[bearer(7)], Some(state.as_bytes()));
    assert_eq!((got.status, got.text().as_str()), (404, "no such account"));
    let got = ask(addr, "PUT", &a, &[bearer(7), setup.clone()], None);
    assert_eq!((got.status, got.text().as_str()), (201, "created"));
    assert_eq!(ask(addr, "PUT", &a, &[bearer(7)], None).status, 200);

    // The node does what it is asked
    let answer = relay.node(7, json!({ "op": "state" }));
    assert_eq!(answer["ok"]["attached"], true);
    assert!(!answer["ok"]["boot"].is_null());
    let (key, writer) = (record_key(1, 1), keypair(1));
    let opened = relay.node(7, json!({ "op": "open", "key": key, "writer": writer }));
    assert!(opened["ok"]["key"].is_string(), "{opened}");
    let set =
        json!({ "op": "set", "key": key, "subkey": 3, "data": BASE64URL_NOPAD.encode(b"a value") });
    assert_eq!(relay.node(7, set), json!({ "ok": null }));
    let written = relay.network.state().written.clone();
    assert_eq!(written.len(), 1);
    assert_eq!((written[0].1, written[0].2.as_slice()), (3, &b"a value"[..]));
    let got = relay.node(7, json!({ "op": "get", "key": key, "subkey": 3, "force": false }));
    assert_eq!(got["ok"]["data"], BASE64URL_NOPAD.encode(b"a value"));
    // What it cannot do comes back as an error, in an answer that is fine
    let unknown = relay.node(7, json!({ "op": "nothing" }));
    assert!(unknown["err"].is_object(), "{unknown}");
    let unopened =
        relay.node(7, json!({ "op": "get", "key": record_key(2, 2), "subkey": 0, "force": false }));
    assert!(unopened["err"].is_object(), "{unopened}");
    // A value as large as a record holds, in base64 with its envelope
    let big = json!({ "op": "set", "key": key, "subkey": 4, "data": BASE64URL_NOPAD.encode(&noise(MIB as usize)) });
    assert_eq!(relay.node(7, big), json!({ "ok": null }));

    // What is not a request to the node
    let node = format!("{a}/node");
    let got = ask(addr, "POST", &node, &[bearer(7)], Some(b"{not json"));
    assert_eq!((got.status, got.text().as_str()), (400, "not JSON"));
    assert_eq!(ask(addr, "POST", &node, &[bearer(8)], Some(state.as_bytes())).status, 403);
    assert_eq!(ask(addr, "POST", &node, &[], Some(state.as_bytes())).status, 401);
    assert_eq!(ask(addr, "GET", &node, &[bearer(7)], None).status, 405);
    let too_large = vec![b' '; MAX_NODE_REQUEST as usize + 1];
    let mut client = Client::connect(addr);
    let got = client.request("POST", &node, &[bearer(7)], Some(&too_large)).answer().unwrap();
    assert_eq!(got.status, 413);

    // The connection on which the node says what happened
    let down = format!("{node}/down?beat=10");
    assert_eq!(websocket(addr, &down, &[bearer(8)]).unwrap_err().status, 403);
    assert_eq!(websocket(addr, &down, &[]).unwrap_err().status, 401);
    let got = ask(addr, "GET", &down, &[bearer(7)], None);
    assert_eq!((got.status, got.text().as_str()), (400, "a WebSocket connection is expected"));
    let mut listening = websocket(addr, &down, &[bearer(7)]).unwrap();
    let hello = listening.told();
    assert_eq!(hello["hello"]["records"], 1);
    assert_eq!(hello["hello"]["attached"], true);
    // Another account on the relay writes the record this one holds
    relay.account(8);
    let other = keypair(2);
    relay.node(8, json!({ "op": "open", "key": key, "writer": other }));
    let set = json!({ "op": "set", "key": key, "subkey": 5, "data": "" });
    assert_eq!(relay.node(8, set), json!({ "ok": null }));
    let told = listening.told();
    assert_eq!(told["ev"]["kind"], "ValueChange");
    assert_eq!(told["ev"]["key"], json!(key));

    // An account holder opens channels without the setup key
    let c = format!("/c/{}", channel(1));
    let holder = ("X-Kast-Account", secret(7));
    assert_eq!(ask(addr, "PUT", &c, &[bearer(1), holder], None).status, 201);
    let stranger = ("X-Kast-Account", secret(9));
    let c = format!("/c/{}", channel(2));
    assert_eq!(ask(addr, "PUT", &c, &[bearer(2), stranger], None).status, 403);

    // No more accounts than the relay takes
    relay.account(9);
    relay.account(10);
    let fifth = format!("/a/{}", channel(11));
    let got = ask(addr, "PUT", &fifth, &[bearer(11), setup], None);
    assert_eq!((got.status, got.text().as_str()), (507, "no room for another account"));

    // Deleted: the node lets go of what the account held, the listening
    // connection ends, and nothing of it is served
    assert_eq!(ask(addr, "DELETE", &a, &[bearer(8)], None).status, 403);
    let got = ask(addr, "DELETE", &a, &[bearer(7)], None);
    assert_eq!((got.status, got.body.len()), (204, 0));
    assert_eq!(listening.frame().unwrap().0, CLOSE);
    assert!(listening.closed());
    assert_eq!(ask(addr, "POST", &node, &[bearer(7)], Some(state.as_bytes())).status, 404);
    assert_eq!(ask(addr, "DELETE", &a, &[bearer(7)], None).status, 404);
    // The other account still holds the record, and writes it
    let set = json!({ "op": "set", "key": key, "subkey": 6, "data": "" });
    assert_eq!(relay.node(8, set), json!({ "ok": null }));
    assert_eq!(relay.network.state().written.last().unwrap().3, other.to_string());
}

#[test]
fn an_account_does_not_write_as_another_one_over_http() {
    let relay = Running::start();
    let (key, a, b) = (record_key(1, 1), keypair(1), keypair(2));
    relay.account(1);
    relay.account(2);
    relay.account(3);
    let set = |data: &[u8]| json!({ "op": "set", "key": key, "subkey": 0, "data": BASE64URL_NOPAD.encode(data) });
    // Two people in one conversation, on one relay: the first writes the
    // record, the second knows its key and gives no writer
    relay.node(1, json!({ "op": "open", "key": key, "writer": a }));
    relay.node(2, json!({ "op": "open", "key": key, "writer": null }));
    let refused = relay.node(2, set(b"as the first"));
    assert!(refused["err"].to_string().contains("not writable"), "{refused}");
    assert!(relay.network.state().written.is_empty());
    assert_eq!(relay.node(1, set(b"mine")), json!({ "ok": null }));
    // With a writer of its own it writes as itself, and the first still as
    // itself after it
    relay.node(2, json!({ "op": "open", "key": key, "writer": b }));
    assert_eq!(relay.node(2, set(b"theirs")), json!({ "ok": null }));
    assert_eq!(relay.node(1, set(b"mine again")), json!({ "ok": null }));
    let writers: Vec<String> = relay.network.state().written.iter().map(|w| w.3.clone()).collect();
    assert_eq!(writers, [a.to_string(), b.to_string(), a.to_string()]);
    // The record under another encryption key is not opened over theirs
    let other = record_key(1, 2);
    let refused = relay.node(3, json!({ "op": "open", "key": other, "writer": null }));
    assert!(refused["err"].to_string().contains("another key"), "{refused}");
    // Nor is a call answered by an account it did not come to
    let reply = json!({ "op": "reply", "call": "7", "message": "" });
    assert_eq!(relay.node(3, reply), json!({ "ok": null }));
    assert!(relay.network.state().replies.is_empty());
}

#[test]
fn wrong_setup_keys_are_counted_for_everybody() {
    let relay = Running::with(Limits::default(), |relay| {
        relay.guesses = Guesses::new(5, Duration::from_secs(600));
    });
    let addr = relay.addr();
    relay.account(7);
    let right = || ("X-Kast-Setup", SETUP.to_owned());
    let guess = |n: usize| ("X-Kast-Setup", format!("guess {n}"));
    let account = |n: u8| format!("/a/{}", channel(n));
    let c = |n: u8| format!("/c/{}", channel(n));
    // No key at all is not a guess
    for _ in 0..20 {
        assert_eq!(ask(addr, "PUT", &c(1), &[bearer(1)], None).status, 403);
        assert_eq!(ask(addr, "PUT", &account(8), &[bearer(8)], None).status, 403);
    }
    assert_eq!(ask(addr, "PUT", &c(1), &[bearer(1), right()], None).status, 201);
    // Wrong keys are, whether for a channel or for an account: each new
    // connection could be anybody
    for n in 0..5 {
        let path = if n % 2 == 0 { c(2) } else { account(8) };
        let secret = if n % 2 == 0 { bearer(2) } else { bearer(8) };
        let got = ask(addr, "PUT", &path, &[secret, guess(n)], None);
        assert_eq!(got.status, 403, "guess {n}");
    }
    // After that not even the right key is looked at
    for _ in 0..3 {
        let got = ask(addr, "PUT", &account(8), &[bearer(8), right()], None);
        assert_eq!(got.status, 429);
        assert_eq!(got.text(), "too many wrong setup keys: try again in a minute");
        assert_eq!(ask(addr, "PUT", &c(2), &[bearer(2), right()], None).status, 429);
        assert_eq!(ask(addr, "PUT", &c(2), &[bearer(2), guess(99)], None).status, 429);
    }
    assert!(!relay.dir.join(channel(2)).exists());
    assert!(!relay.dir.join("accounts").join(channel(8)).exists());
    // What needs no setup key goes on: what exists, and an account holder
    assert_eq!(ask(addr, "PUT", &c(1), &[bearer(1), guess(100)], None).status, 200);
    assert_eq!(ask(addr, "PUT", &account(7), &[bearer(7)], None).status, 200);
    let holder = ("X-Kast-Account", secret(7));
    assert_eq!(ask(addr, "PUT", &c(3), &[bearer(3), holder], None).status, 201);
    assert_eq!(ask(addr, "GET", "/", &[], None).status, 200);
}

#[test]
fn wrong_setup_keys_are_forgotten_after_a_while() {
    let guesses = Guesses::new(2, Duration::from_secs(1));
    assert!(!guesses.spent());
    guesses.wrong();
    assert!(!guesses.spent());
    guesses.wrong();
    assert!(guesses.spent());
    std::thread::sleep(Duration::from_millis(1100));
    assert!(!guesses.spent());
    // And counted from nothing again
    guesses.wrong();
    assert!(!guesses.spent());
    guesses.wrong();
    assert!(guesses.spent());
}

#[test]
fn places_are_limited_in_all_and_for_each_holder() {
    let limit = Limit::new(5, 2);
    let a: Vec<Place> = (0..9).filter_map(|_| limit.take("a")).collect();
    assert_eq!(a.len(), 2);
    let b: Vec<Place> = (0..9).filter_map(|_| limit.take("b")).collect();
    assert_eq!(b.len(), 2);
    let c: Vec<Place> = (0..9).filter_map(|_| limit.take("c")).collect();
    assert_eq!(c.len(), 1);
    drop(a);
    assert!(limit.take("c").is_some());
    drop((b, c));
    assert!(hold(&limit.taken).is_empty());
}

// -------------------------------------------------------------------- calls

/// The four connections of a call, as the app opens them
fn call_path(channel: &str, side: u8, way: &str) -> String {
    format!("{channel}/call/{}/{side}/{way}", "ab".repeat(16))
}

#[test]
fn a_call_passes_between_its_two_sides() {
    let relay = Running::start();
    let addr = relay.addr();
    let c = relay.channel(1);
    let auth = [bearer(1)];
    let mut down0 = websocket(addr, &call_path(&c, 0, "down"), &auth).unwrap();
    let mut up0 = websocket(addr, &call_path(&c, 0, "up"), &auth).unwrap();
    let mut down1 = websocket(addr, &call_path(&c, 1, "down"), &auth).unwrap();
    let mut up1 = websocket(addr, &call_path(&c, 1, "up"), &auth).unwrap();
    assert_eq!(relay.relay.calls.open(), 2);

    // What one side sends, the other receives, unchanged and in order
    for n in 0..50u8 {
        let frame = noise(100 + n as usize);
        up0.send(masked(BINARY, &frame));
        assert_eq!(down1.frame().unwrap(), (BINARY, frame));
        let frame = vec![n; call::MAX_FRAME];
        up1.send(masked(BINARY, &frame));
        assert_eq!(down0.frame().unwrap(), (BINARY, frame));
    }
    // A ping is answered
    up0.send(masked(PING, b"still there?"));
    assert_eq!(up0.frame().unwrap(), (PONG, b"still there?".to_vec()));

    // A frame longer than a call's frames are ends the connection that
    // sent it, whatever length it claims, and nothing of it is passed on
    up0.send(masked(BINARY, &vec![1; call::MAX_FRAME + 1]));
    assert!(up0.closed());
    let mut up0 = websocket(addr, &call_path(&c, 0, "up"), &auth).unwrap();
    let mut huge = vec![0x80 | BINARY, 0x80 | 127];
    huge.extend_from_slice(&u64::MAX.to_be_bytes());
    up0.send(huge);
    assert!(up0.closed());
    // The call goes on
    let mut up0 = websocket(addr, &call_path(&c, 0, "up"), &auth).unwrap();
    up0.send(masked(BINARY, b"after that"));
    assert_eq!(down1.frame().unwrap(), (BINARY, b"after that".to_vec()));

    // A side that listens again takes the place of its connection before
    let mut again = websocket(addr, &call_path(&c, 1, "down"), &auth).unwrap();
    assert_eq!(down1.frame().unwrap().0, CLOSE);
    assert!(down1.closed());
    up0.send(masked(BINARY, b"to the new one"));
    assert_eq!(again.frame().unwrap(), (BINARY, b"to the new one".to_vec()));

    // Hanging up
    up1.send(masked(CLOSE, b""));
    assert!(up1.closed());
    drop((down0, up0, again));

    // Only for who holds the channel, and only as a WebSocket
    let path = call_path(&c, 0, "up");
    assert_eq!(websocket(addr, &path, &[]).unwrap_err().status, 401);
    assert_eq!(websocket(addr, &path, &[bearer(2)]).unwrap_err().status, 403);
    let nowhere = call_path(&format!("/c/{}", channel(2)), 0, "up");
    assert_eq!(websocket(addr, &nowhere, &[bearer(2)]).unwrap_err().status, 404);
    let got = ask(addr, "GET", &path, &auth, None);
    assert_eq!((got.status, got.text().as_str()), (400, "a WebSocket connection is expected"));
    let keyed = ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==".to_owned());
    let got = ask(addr, "GET", &path, &[bearer(1), keyed], None);
    assert_eq!((got.status, got.text().as_str()), (400, "a WebSocket connection is expected"));
    assert_eq!(ask(addr, "POST", &path, &auth, None).status, 405);
    assert_eq!(ask(addr, "GET", &format!("{c}/call/short/0/up"), &auth, None).status, 404);
}

#[test]
fn calls_are_limited_for_the_relay_and_for_a_channel() {
    // One call at once: two connections that speak, two that listen
    let relay = Running::with(Limits::default(), |relay| {
        relay.max_calls = 1;
        relay.calls = Arc::new(call::Calls::new(1));
    });
    let addr = relay.addr();
    let (one, two) = (relay.channel(1), relay.channel(2));
    let full = |refused: Got| {
        assert_eq!(refused.status, 503);
        assert_eq!(refused.text(), "too many calls on this relay right now");
    };
    let up0 = websocket(addr, &call_path(&one, 0, "up"), &[bearer(1)]).unwrap();
    let up1 = websocket(addr, &call_path(&one, 1, "up"), &[bearer(1)]).unwrap();
    full(websocket(addr, &call_path(&one, 0, "up"), &[bearer(1)]).unwrap_err());
    full(websocket(addr, &call_path(&two, 0, "up"), &[bearer(2)]).unwrap_err());
    let down0 = websocket(addr, &call_path(&one, 0, "down"), &[bearer(1)]).unwrap();
    let _down1 = websocket(addr, &call_path(&one, 1, "down"), &[bearer(1)]).unwrap();
    full(websocket(addr, &call_path(&two, 0, "down"), &[bearer(2)]).unwrap_err());
    // The relay goes on answering
    assert_eq!(ask(addr, "GET", "/", &[], None).status, 200);
    // A connection that is closed gives its place back
    drop((up0, down0));
    eventually("a place to speak is free", || {
        websocket(addr, &call_path(&two, 0, "up"), &[bearer(2)]).is_ok()
    });
    drop(up1);

    // A relay with room for many calls: one channel still gets only its
    // share of the connections that speak
    let relay = Running::start();
    let addr = relay.addr();
    let (one, two) = (relay.channel(1), relay.channel(2));
    let mut held = Vec::new();
    let mut refused = 0;
    for _ in 0..12 {
        match websocket(addr, &call_path(&one, 0, "up"), &[bearer(1)]) {
            Ok(up) => held.push(up),
            Err(got) => {
                full(got);
                refused += 1;
            }
        }
    }
    assert_eq!((held.len(), refused), (4, 8));
    assert!(websocket(addr, &call_path(&two, 0, "up"), &[bearer(2)]).is_ok());

    // Calls turned off
    let relay = Running::with(Limits::default(), |relay| {
        relay.max_calls = 0;
        relay.calls = Arc::new(call::Calls::new(0));
    });
    let c = relay.channel(1);
    let info: Value =
        serde_json::from_slice(&ask(relay.addr(), "GET", "/", &[], None).body).unwrap();
    assert_eq!(info["calls"], false);
    full(websocket(relay.addr(), &call_path(&c, 0, "up"), &[bearer(1)]).unwrap_err());
    full(websocket(relay.addr(), &call_path(&c, 0, "down"), &[bearer(1)]).unwrap_err());
}

// ------------------------------------------------------- through a relay

/// A contact's relay, and one's own with an account on it that may reach
/// relays on this machine. Returns them with the path that leads from the
/// second to the first.
fn two_relays() -> (Running, Running, String) {
    let far = Running::start();
    let near = Running::with(Limits::default(), |relay| relay.private_relays = true);
    near.account(7);
    let via = format!("/a/{}/via/{}", channel(7), far.origin());
    (far, near, via)
}

#[test]
fn requests_are_passed_on_to_another_relay() {
    let (far, near, via) = two_relays();
    let addr = near.addr();
    // The account's secret opens the way, the channel's is passed on
    let auth = [bearer(7), ("X-Kast-Auth", format!("Bearer {}", secret(1)))];
    let c = far.channel(1);

    let got = ask(addr, "GET", &format!("{via}/"), &auth, None);
    assert_eq!(got.status, 200);
    assert_eq!(got.header("Content-Type"), Some("application/json"));
    let info: Value = serde_json::from_slice(&got.body).unwrap();
    assert_eq!(info["kast_relay"], 1);

    let got = ask(addr, "PUT", &format!("{via}{c}"), &auth, None);
    assert_eq!((got.status, got.text().as_str()), (200, "exists"));
    let body = noise(700_000);
    let got = ask(addr, "POST", &format!("{via}{c}/b"), &auth, Some(&body));
    assert_eq!(got.status, 201, "{}", got.text());
    let id = got.text();
    assert_eq!(far.relay.used.load(Ordering::Relaxed), body.len() as u64);
    assert_eq!(near.relay.used.load(Ordering::Relaxed), 0);
    let got = ask(addr, "GET", &format!("{via}{c}/b/{id}"), &auth, None);
    assert_eq!(got.status, 200);
    assert_eq!(got.header("Content-Length"), Some("700000"));
    assert!(got.body == body);
    // The other relay's refusals come back as they are
    let wrong = [bearer(7), ("X-Kast-Auth", format!("Bearer {}", secret(2)))];
    assert_eq!(ask(addr, "GET", &format!("{via}{c}/b/{id}"), &wrong, None).status, 403);
    assert_eq!(ask(addr, "GET", &format!("{via}{c}/b/{id}"), &[bearer(7)], None).status, 401);
    let got = ask(addr, "POST", &format!("{via}{c}/b"), &wrong, Some(&body));
    assert_eq!(got.status, 403);
    let got = ask(addr, "DELETE", &format!("{via}{c}/b/{id}"), &auth, None);
    assert_eq!((got.status, got.body.len()), (204, 0));
    assert_eq!(ask(addr, "GET", &format!("{via}{c}/b/{id}"), &auth, None).status, 404);

    // Only for the account's holder, and only to a relay's own paths
    let stranger = [bearer(8), ("X-Kast-Auth", format!("Bearer {}", secret(1)))];
    assert_eq!(ask(addr, "GET", &format!("{via}/"), &stranger, None).status, 403);
    assert_eq!(ask(addr, "GET", &format!("{via}/a/{}/node", channel(7)), &auth, None).status, 404);
    // Too large for this relay is not sent on
    let mut client = Client::connect(addr);
    let too_large = vec![0u8; 8 * MIB as usize + 1];
    let got = client.request("POST", &format!("{via}{c}/b"), &auth, Some(&too_large)).answer();
    assert_eq!(got.unwrap().status, 413);
    // A relay that is not there, one that is a hidden service, and what is
    // no address
    let nowhere = {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        BASE64URL_NOPAD.encode(format!("http://{}", listener.local_addr().unwrap()).as_bytes())
    };
    let path = format!("/a/{}/via/{nowhere}/", channel(7));
    assert_eq!(ask(addr, "GET", &path, &auth, None).status, 502);
    let onion = BASE64URL_NOPAD.encode(format!("http://{}.onion", "a".repeat(56)).as_bytes());
    let path = format!("/a/{}/via/{onion}/", channel(7));
    assert_eq!(ask(addr, "GET", &path, &auth, None).status, 502);
    let path = format!("/a/{}/via/{}/", channel(7), BASE64URL_NOPAD.encode(b"gopher://x"));
    assert_eq!(ask(addr, "GET", &path, &auth, None).status, 400);
    assert_eq!(near.relay.lanes(&channel(7)).passing.available_permits(), LANE);

    // A relay that was not told so does not reach into its own machine
    let strict = Running::start();
    strict.account(7);
    let got = ask(strict.addr(), "GET", &format!("{via}/"), &auth, None);
    assert_eq!(got.status, 403);
    assert_eq!(got.text(), "that address is not reachable through this relay");
    let path = call_path(&format!("{via}{c}"), 0, "up");
    assert_eq!(websocket(strict.addr(), &path, &auth).unwrap_err().status, 502);
}

#[test]
fn a_call_is_passed_on_to_another_relay() {
    let (far, near, via) = two_relays();
    let c = far.channel(1);
    let auth = [bearer(7), ("X-Kast-Auth", format!("Bearer {}", secret(1)))];
    // One side has a relay of its own and reaches the call through it; the
    // other is on the channel's relay
    let through = format!("{via}{c}");
    let mut down0 = websocket(near.addr(), &call_path(&through, 0, "down"), &auth).unwrap();
    let mut up0 = websocket(near.addr(), &call_path(&through, 0, "up"), &auth).unwrap();
    let mut down1 = websocket(far.addr(), &call_path(&c, 1, "down"), &[bearer(1)]).unwrap();
    let mut up1 = websocket(far.addr(), &call_path(&c, 1, "up"), &[bearer(1)]).unwrap();
    for n in 0..20u8 {
        up0.send(masked(BINARY, &[n; 160]));
        assert_eq!(down1.frame().unwrap(), (BINARY, vec![n; 160]));
        up1.send(masked(BINARY, &[n; 90]));
        assert_eq!(down0.frame().unwrap(), (BINARY, vec![n; 90]));
    }
    // The other relay's refusal is told
    let wrong = [bearer(7), ("X-Kast-Auth", format!("Bearer {}", secret(2)))];
    let refused = websocket(near.addr(), &call_path(&through, 0, "up"), &wrong).unwrap_err();
    assert_eq!(refused.status, 502);
    assert!(refused.text().contains("403"), "{}", refused.text());
    // When the phone hangs up, so does its relay, at the other one
    let taken = || hold(&near.relay.passing.taken).get(&channel(7)).copied().unwrap_or(0);
    assert_eq!(taken(), 2);
    up0.send(masked(CLOSE, b""));
    drop(up0);
    eventually("the connection that spoke is no longer passed on", || taken() == 1);

    // An account passes on only so many call connections at once
    let mut held: Vec<Client> = (1..PASSING_EACH)
        .map(|_| websocket(near.addr(), &call_path(&through, 0, "up"), &auth).unwrap())
        .collect();
    assert_eq!(taken(), PASSING_EACH);
    let refused = websocket(near.addr(), &call_path(&through, 0, "up"), &auth).unwrap_err();
    assert_eq!(refused.status, 503);
    assert_eq!(refused.text(), "too many calls on this relay right now");
    // What else the account asks for is not held up by them
    assert_eq!(ask(near.addr(), "GET", &format!("{via}/"), &auth, None).status, 200);
    for up in &mut held {
        up.send(masked(CLOSE, b""));
    }
    drop(held);
    eventually("the account's places are free again", || taken() == 1);
    drop(down0);
}

// ------------------------------------------- what the server must withstand

#[test]
fn a_length_no_body_can_have_is_refused_at_once() {
    let limits = Limits { handlers: 4, ..Limits::default() };
    let relay = Running::with(limits, |_| {});
    let addr = relay.addr();
    let c = relay.channel(1);
    relay.account(7);
    let blobs = format!("{c}/b");
    let node = format!("/a/{}/node", channel(7));
    // 2^63, which made the old server's thread panic, and a tebibyte, which
    // made the process stop. Many times more than there are handlers, on
    // paths that need no secret and on those that take a body.
    for round in 0..12 {
        for length in ["9223372036854775808", "1099511627776", "18446744073709551613"] {
            for path in ["/nope", "/", &blobs, &node] {
                for method in ["GET", "POST", "PUT", "DELETE"] {
                    let request = format!(
                        "{method} {path} HTTP/1.1\r\nHost: relay\r\nContent-Length: {length}\r\n\r\n"
                    );
                    assert_eq!(refused(addr, &request), 413, "round {round}: {request}");
                    // With the secret, and with the start of a body
                    let request = format!(
                        "{method} {path} HTTP/1.1\r\nHost: relay\r\nAuthorization: Bearer {}\r\n\
                         Content-Length: {length}\r\n\r\nsome of it",
                        secret(if path == node { 7 } else { 1 })
                    );
                    assert_eq!(refused(addr, &request), 413, "round {round}: {request}");
                }
            }
        }
    }
    // The two largest numbers there are mean something else to hyper, which
    // refuses them itself
    for length in ["18446744073709551614", "18446744073709551615"] {
        let request =
            format!("GET /nope HTTP/1.1\r\nHost: relay\r\nContent-Length: {length}\r\n\r\n");
        assert_eq!(refused(addr, &request), 431, "{request}");
    }
    // A length that is no length
    for length in ["18446744073709551616", "-1", "+5", "5, 6", "0x10", "ten", "1e3", ""] {
        let request =
            format!("POST {blobs} HTTP/1.1\r\nHost: relay\r\nContent-Length: {length}\r\n\r\n");
        assert_eq!(refused(addr, &request), 400, "{request}");
    }
    let twice = format!(
        "POST {blobs} HTTP/1.1\r\nHost: relay\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello!"
    );
    assert_eq!(refused(addr, &twice), 400);
    // One byte more than a blob may have is refused before the secret is
    // looked at; a body on a path that takes none as well
    let over =
        format!("POST {blobs} HTTP/1.1\r\nHost: relay\r\nContent-Length: {}\r\n\r\n", 8 * MIB + 1);
    assert_eq!(refused(addr, &over), 413);
    assert_eq!(refused(addr, "GET / HTTP/1.1\r\nHost: relay\r\nContent-Length: 1\r\n\r\nx"), 413);
    let over = format!(
        "POST {node} HTTP/1.1\r\nHost: relay\r\nContent-Length: {}\r\n\r\n",
        MAX_NODE_REQUEST + 1
    );
    assert_eq!(refused(addr, &over), 413);

    // The relay answers as if nothing had happened, on every handler
    let asking: Vec<_> = (0..16)
        .map(|_| std::thread::spawn(move || ask(addr, "GET", "/", &[], None).status))
        .collect();
    for asked in asking {
        assert_eq!(asked.join().unwrap(), 200);
    }
    let got = ask(addr, "POST", &blobs, &[bearer(1)], Some(b"still here"));
    assert_eq!(got.status, 201);
    assert_eq!(relay.node(7, json!({ "op": "state" }))["ok"]["attached"], true);
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), 10);
    assert_eq!(relay.leftovers(1), 0);
}

#[test]
fn a_body_must_come_with_its_length() {
    let relay = Running::start();
    let addr = relay.addr();
    let c = relay.channel(1);
    let head =
        format!("POST {c}/b HTTP/1.1\r\nHost: relay\r\nAuthorization: Bearer {}\r\n", secret(1));
    let chunked = "5\r\nhello\r\n0\r\n\r\n";
    // What a second request would look like, hidden behind the first
    let hidden = format!(
        "DELETE {c} HTTP/1.1\r\nHost: relay\r\nAuthorization: Bearer {}\r\n\r\n",
        secret(1)
    );

    // An encoding that is not chunked: the old server took it for chunked
    let gzip = format!("{head}Transfer-Encoding: gzip\r\n\r\n{chunked}{hidden}");
    assert_eq!(refused(addr, &gzip), 400);
    let gzip = format!("{head}Transfer-Encoding: gzip\r\nContent-Length: 5\r\n\r\nhello{hidden}");
    assert_eq!(refused(addr, &gzip), 400);
    for encoding in ["identity", "chunked, gzip", "xchunked", "chunked;q=1", "\"chunked\""] {
        let request = format!("{head}Transfer-Encoding: {encoding}\r\n\r\n{chunked}{hidden}");
        assert_eq!(refused(addr, &request), 400, "{encoding}");
    }
    // Both an encoding and a length, in either order: a proxy that goes by
    // the one and a server that goes by the other see two different requests
    let both =
        format!("{head}Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n{chunked}{hidden}");
    assert_eq!(refused(addr, &both), 411);
    let both =
        format!("{head}Transfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n{chunked}{hidden}");
    assert_eq!(refused(addr, &both), 411);
    let both =
        format!("{head}Content-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n{hidden}");
    assert_eq!(refused(addr, &both), 411);
    // Chunked alone is well formed, and refused all the same: no client of
    // the relay's sends it, and then the two can never be at odds
    for encoding in ["chunked", "Chunked", "gzip, chunked", " chunked "] {
        let request = format!("{head}Transfer-Encoding: {encoding}\r\n\r\n{chunked}{hidden}");
        assert_eq!(refused(addr, &request), 411, "{encoding}");
    }
    let twice = format!(
        "{head}Transfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n{chunked}{hidden}"
    );
    assert_eq!(refused(addr, &twice), 411);
    // On a request that has no body as well
    let get = "GET / HTTP/1.1\r\nHost: relay\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n";
    assert_eq!(refused(addr, get), 411);
    // And in the old protocol, where there is no such thing
    let old = format!(
        "POST {c}/b HTTP/1.0\r\nAuthorization: Bearer {}\r\nTransfer-Encoding: chunked\r\n\r\n{chunked}",
        secret(1)
    );
    assert_eq!(refused(addr, &old), 400);

    // Nothing was stored, and what was hidden behind was not done
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), 0);
    assert_eq!(fs::read_dir(relay.dir.join(channel(1))).unwrap().count(), 0);
    assert_eq!(ask(addr, "PUT", &c, &[bearer(1)], None).status, 200);
    assert_eq!(ask(addr, "POST", &format!("{c}/b"), &[bearer(1)], Some(b"hello")).status, 201);
}

#[test]
fn a_line_break_inside_a_header_is_refused() {
    let (server, _) = faulty(Limits::default());
    let addr = server.addr();
    let with = |header: &str| format!("GET /echo HTTP/1.1\r\nHost: relay\r\n{header}\r\n\r\n");
    // As it should be
    let got = Client::connect(addr).send(with("X-One: a b")).answer().unwrap();
    assert_eq!((got.status, got.text().as_str()), (200, r#"["a b",null]"#));
    // A carriage return, a line feed, a continuation line, a zero byte
    let broken = [
        "X-One: a\rb",
        "X-One: a\rX-Two: b",
        "X-One: a\r\rX-Two: b",
        "X-One: a\nb",
        "X-One: a\n\rb",
        "X-One: a\r\n b",
        "X-One: a\r\n\tb",
        "X-One: a\0b",
        "X-One: a\x7fb",
        "X-One : a",
        "X One: a",
        "X-One\r\n: a",
        ": a",
    ];
    for header in broken {
        assert_eq!(refused(addr, with(header)), 400, "{header:?}");
    }
    // In the request line as well
    assert_eq!(refused(addr, "GET /echo\r\nX: y HTTP/1.1\r\nHost: relay\r\n\r\n"), 400);
    assert_eq!(refused(addr, "GET /ec\rho HTTP/1.1\r\nHost: relay\r\n\r\n"), 400);
    // A line feed alone ends a line, as it may (RFC 9112, 2.2). What comes
    // after it is then a header of its own, or the request is refused; in
    // no case does a value carry it.
    let got = Client::connect(addr).send(with("X-One: a\nX-Two: b")).answer().unwrap();
    assert_eq!((got.status, got.text().as_str()), (200, r#"["a","b"]"#));
    // The relay still answers
    let got = Client::connect(addr).send(with("X-Two: fine")).answer().unwrap();
    assert_eq!((got.status, got.text().as_str()), (200, r#"[null,"fine"]"#));
}

#[test]
fn a_head_that_is_too_large_is_refused() {
    let relay = Running::start();
    let addr = relay.addr();
    let limits = Limits::default();
    let with = |headers: &str| format!("GET / HTTP/1.1\r\nHost: relay\r\n{headers}\r\n");
    // Within the limits
    let fine = with(&format!("X-Filler: {}\r\n", "x".repeat(limits.head_bytes / 2)));
    assert_eq!(Client::connect(addr).send(fine).answer().unwrap().status, 200);
    let many: String = (0..limits.headers - 2).map(|n| format!("X-{n}: y\r\n")).collect();
    assert_eq!(Client::connect(addr).send(with(&many)).answer().unwrap().status, 200);
    // One header that is too long, too many of them, and all of them
    // together too long
    let long = with(&format!("X-Filler: {}\r\n", "x".repeat(limits.head_bytes)));
    assert_eq!(refused(addr, long), 431);
    let many: String = (0..limits.headers + 1).map(|n| format!("X-{n}: y\r\n")).collect();
    assert_eq!(refused(addr, with(&many)), 431);
    let filler = format!("X-Filler: {}\r\n", "x".repeat(1000));
    assert_eq!(refused(addr, with(&filler.repeat(limits.head_bytes / 1000 + 1))), 431);
    // A path that is too long
    let path = format!("GET /{} HTTP/1.1\r\nHost: relay\r\n\r\n", "p".repeat(limits.head_bytes));
    assert!([414, 431].contains(&refused(addr, path)));
    // A head that never ends: megabytes of it are not kept, nor waited for
    let endless = format!("GET / HTTP/1.1\r\nHost: relay\r\n{}", filler.repeat(4096));
    assert_eq!(refused(addr, endless), 431);
    assert_eq!(ask(addr, "GET", "/", &[], None).status, 200);
}

#[test]
fn a_body_that_never_comes_is_given_up() {
    let stall = Duration::from_secs(5);
    let limits = Limits { handlers: 2, body_stall: stall, ..Limits::default() };
    let relay = Running::with(limits, |_| {});
    let addr = relay.addr();
    let c = relay.channel(1);
    relay.account(7);
    let upload = format!(
        "POST {c}/b HTTP/1.1\r\nHost: relay\r\nAuthorization: Bearer {}\r\nContent-Length: 5000\r\n\r\n",
        secret(1)
    );
    let op = format!(
        "POST /a/{}/node HTTP/1.1\r\nHost: relay\r\nAuthorization: Bearer {}\r\nContent-Length: 5000\r\n\r\n",
        channel(7),
        secret(7)
    );
    // Bodies that are announced and do not come, or only begin: several
    // times more of them than there are handlers
    let started = Instant::now();
    let mut uploads: Vec<Client> = Vec::new();
    let mut ops: Vec<Client> = Vec::new();
    for n in 0..6 {
        let mut client = Client::connect(addr);
        client.send(&upload).send(if n % 2 == 0 { "" } else { "the start of it" });
        uploads.push(client);
        let mut client = Client::connect(addr);
        client.send(&op).send(if n % 2 == 0 { "" } else { "{\"op\":" });
        ops.push(client);
    }
    // No handler waits for them: the relay answers meanwhile, before any of
    // them has been given up
    assert_eq!(ask(addr, "GET", "/", &[], None).status, 200);
    assert_eq!(ask(addr, "PUT", &c, &[bearer(1)], None).status, 200);
    for client in uploads.iter().chain(&ops) {
        assert!(!client.has_word(), "the relay answered only once a body was given up");
    }
    // Each is given up after the time a body may stall, told so, and its
    // connection closed
    for mut client in uploads {
        let got = client.answer().expect("an answer");
        assert_eq!((got.status, got.text().as_str()), (400, "upload failed: timed out"));
        assert!(client.closed());
    }
    for mut client in ops {
        let got = client.answer().expect("an answer");
        assert_eq!((got.status, got.text().as_str()), (408, "the request took too long"));
        assert!(client.closed());
    }
    assert!(started.elapsed() >= stall);
    // Nothing of them is left: no file, no space taken, no place held
    assert_eq!(relay.leftovers(1), 0);
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), 0);
    eventually("the places for uploads are free", || {
        relay.relay.uploads.available_permits() == UPLOADS
    });
    eventually("the account's places are free", || {
        relay.relay.lanes(&channel(7)).asking.available_permits() == OPS
    });

    // A client that goes away in the middle of its body
    let mut client = Client::connect(addr);
    client.send(&upload).send("the start of it");
    client.0.get_ref().shutdown(Shutdown::Write).unwrap();
    let got = client.answer().expect("an answer");
    assert_eq!(got.status, 400);
    assert!(got.text().starts_with("upload failed"), "{}", got.text());
    assert_eq!(relay.leftovers(1), 0);
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), 0);
    let got = ask(addr, "POST", &format!("{c}/b"), &[bearer(1)], Some(b"a whole one"));
    assert_eq!(got.status, 201);
}

#[test]
fn a_body_that_trickles_is_cut_when_its_time_is_over() {
    // It never stalls for as long as a body may: only the time for all of
    // it can end it
    let limits = Limits {
        body_stall: Duration::from_secs(10),
        body: Duration::from_millis(1200),
        ..Limits::default()
    };
    let relay = Running::with(limits, |_| {});
    let c = relay.channel(1);
    let mut client = Client::connect(relay.addr());
    client.send(format!(
        "POST {c}/b HTTP/1.1\r\nHost: relay\r\nAuthorization: Bearer {}\r\nContent-Length: 100000\r\n\r\n",
        secret(1)
    ));
    // A byte every so often: it never stalls for long, and never ends
    let trickle = client.0.get_ref().try_clone().unwrap();
    let trickling = std::thread::spawn(move || {
        let started = Instant::now();
        while started.elapsed() < PATIENCE && (&trickle).write_all(b"x").is_ok() {
            std::thread::sleep(Duration::from_millis(20));
        }
    });
    let got = client.answer().expect("an answer");
    assert_eq!((got.status, got.text().as_str()), (400, "upload failed: timed out"));
    assert!(client.closed());
    trickling.join().unwrap();
    assert_eq!(relay.leftovers(1), 0);
    assert_eq!(relay.relay.used.load(Ordering::Relaxed), 0);
}

#[test]
fn a_connection_that_says_nothing_is_closed() {
    let head = Duration::from_millis(800);
    let relay = Running::with(Limits { head, ..Limits::default() }, |_| {});
    let addr = relay.addr();
    let started = Instant::now();
    // Nothing at all, half a request line, a head without its end
    let mut silent = Client::connect(addr);
    let mut begun = Client::connect(addr);
    begun.send("GET / HT");
    let mut unfinished = Client::connect(addr);
    unfinished.send("GET / HTTP/1.1\r\nHost: relay\r\nX-More: to come\r\n");
    // A head that comes a byte at a time, without end
    let mut trickling = Client::connect(addr);
    trickling.send("GET / HTTP/1.1\r\n");
    let trickle = trickling.0.get_ref().try_clone().unwrap();
    let writer = std::thread::spawn(move || {
        let started = Instant::now();
        while started.elapsed() < PATIENCE && (&trickle).write_all(b"X-A: b\r\n").is_ok() {
            std::thread::sleep(Duration::from_millis(20));
        }
        started.elapsed()
    });
    // A connection that was used, and then left open
    let mut idle = Client::connect(addr);
    assert_eq!(idle.request("GET", "/", &[], None).answer().unwrap().status, 200);

    for (what, client) in [
        ("silent", &mut silent),
        ("begun", &mut begun),
        ("unfinished", &mut unfinished),
        ("trickling", &mut trickling),
        ("idle", &mut idle),
    ] {
        // Closed, with at most a word about why
        let last = client.answer();
        assert!(last.is_none_or(|got| got.status == 408), "{what}");
        assert!(client.closed(), "{what}");
    }
    assert!(started.elapsed() >= head);
    assert!(writer.join().unwrap() < PATIENCE);
    assert_eq!(ask(addr, "GET", "/", &[], None).status, 200);
}

#[test]
fn connections_are_limited_and_their_places_come_back() {
    let head = Duration::from_millis(1500);
    let limits = Limits { connections: 3, head, ..Limits::default() };
    let relay = Running::with(limits, |_| {});
    let addr = relay.addr();
    // As many connections as the relay takes, all of them silent
    let started = Instant::now();
    let mut silent: Vec<Client> = (0..3).map(|_| Client::connect(addr)).collect();
    // One more is not served while they last, and is when one is closed:
    // not before the time a silent connection is given
    let got = ask(addr, "GET", "/", &[], None);
    assert_eq!(got.status, 200);
    let waited = started.elapsed();
    assert!(waited >= head, "served after {waited:?}, beside the others");
    for client in &mut silent {
        assert!(client.closed());
    }
    // A WebSocket counts as a connection for as long as it lasts
    let c = relay.channel(1);
    let calls: Vec<Client> = ["up", "down"]
        .iter()
        .map(|way| websocket(addr, &call_path(&c, 0, way), &[bearer(1)]).unwrap())
        .chain([websocket(addr, &call_path(&c, 1, "down"), &[bearer(1)]).unwrap()])
        .collect();
    let mut fourth = Client::connect(addr);
    fourth.request("GET", "/", &[], None);
    fourth.0.get_ref().set_read_timeout(Some(Duration::from_millis(700))).unwrap();
    assert!(fourth.answer().is_none(), "served beside three connections that are open");
    drop(calls);
    fourth.0.get_ref().set_read_timeout(Some(PATIENCE)).unwrap();
    assert_eq!(fourth.answer().expect("an answer").status, 200);
}

// --------------------------------------------- handlers that go wrong

/// Handlers that go wrong in the ways handlers can
struct Faulty {
    /// One place for what is slow
    slow: Arc<Semaphore>,
    /// Answers that are never given
    never: Mutex<Vec<tokio::sync::oneshot::Sender<Response>>>,
    handled: AtomicUsize,
    /// Whether what waits may go on
    released: Arc<std::sync::atomic::AtomicBool>,
}

impl Faulty {
    /// Keep a handler busy until the test lets go
    fn wait(&self) {
        while !self.released.load(Ordering::Relaxed) {
            std::thread::sleep(Duration::from_millis(5));
        }
    }
}

/// Unwind as a panic does, without the report on the test's output
fn fail() -> ! {
    std::panic::resume_unwind(Box::new("a handler went wrong"))
}

impl App for Faulty {
    fn body_limit(&self, _: &Method, _: &str) -> u64 {
        1000
    }

    fn handle(&self, mut request: Request) -> Answer {
        self.handled.fetch_add(1, Ordering::Relaxed);
        let number = |name: &str| -> u64 {
            let pairs = request.query.split('&');
            pairs.filter_map(|p| p.strip_prefix(name)).find_map(|v| v.parse().ok()).unwrap_or(0)
        };
        let (tx, rx) = tokio::sync::oneshot::channel();
        let key = request.header("Sec-WebSocket-Key").unwrap_or_default().to_owned();
        let upgrade = |serve: Box<dyn FnOnce(http::Stream) + Send>| {
            Answer::Upgrade(Upgrade { accept: call::accept_key(&key), stack: 128 * 1024, serve })
        };
        match request.path.as_str() {
            "/ok" => text((200, "fine".into())),
            "/echo" => {
                let seen = json!([request.header("X-One"), request.header("X-Two")]);
                text((200, seen.to_string()))
            }
            "/panic" => fail(),
            "/panic-reading" => {
                let mut body = Vec::new();
                let _ = request.body.read_to_end(&mut body);
                fail()
            }
            "/slow-panic" => Answer::Slow(self.slow.clone(), Box::new(|_| fail())),
            "/slow" => {
                let waits = number("wait=") == 1;
                let released = self.released.clone();
                let work = move |_turn| {
                    while waits && !released.load(Ordering::Relaxed) {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    text((200, "slow".into()))
                };
                Answer::Slow(self.slow.clone(), Box::new(work))
            }
            "/wait" => {
                self.wait();
                text((200, "waited".into()))
            }
            "/later-dropped" => Answer::Later(rx),
            "/later-never" => {
                hold(&self.never).push(tx);
                Answer::Later(rx)
            }
            "/upgrade-panic" => upgrade(Box::new(|_| fail())),
            "/upgrade-echo" => upgrade(Box::new(|mut stream| {
                // What the client sent along with its request is not lost
                let mut bytes = [0u8; 5];
                if stream.read_exact(&mut bytes).is_ok() {
                    let _ = stream.write_all(&bytes);
                }
            })),
            "/flood" => {
                let bytes = number("bytes=");
                let from = Box::new(std::io::repeat(7).take(bytes));
                Answer::Reply(Response {
                    status: 200,
                    headers: vec![],
                    body: Content::Stream(from, Some(bytes)),
                })
            }
            "/short" => {
                // Announces more than there is
                let from = Box::new(std::io::repeat(7).take(10));
                Answer::Reply(Response {
                    status: 200,
                    headers: vec![],
                    body: Content::Stream(from, Some(100)),
                })
            }
            "/unknown-length" => {
                let from = Box::new(std::io::repeat(7).take(200_000));
                Answer::Reply(Response {
                    status: 200,
                    headers: vec![],
                    body: Content::Stream(from, None),
                })
            }
            "/informational" => text((100, "not a handler's to send".into())),
            "/no-such-status" => text((1000, "nor this".into())),
            "/bad-header" => Answer::Reply(
                Response::text(200, "fine").with_header("X-Bad", "a\r\nX-Injected: yes"),
            ),
            _ => text((404, "not found".into())),
        }
    }
}

fn faulty(limits: Limits) -> (Server, Arc<Faulty>) {
    let app = Arc::new(Faulty {
        slow: Arc::new(Semaphore::new(1)),
        never: Mutex::default(),
        handled: AtomicUsize::new(0),
        released: Arc::default(),
    });
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    (Server::start(listener, app.clone(), limits).unwrap(), app)
}

#[test]
fn a_handler_that_panics_costs_one_request() {
    let limits = Limits { handlers: 2, later: Duration::from_millis(300), ..Limits::default() };
    let (server, app) = faulty(limits);
    let addr = server.addr();
    let failed = |got: Got| {
        assert_eq!((got.status, got.text().as_str()), (500, "internal error"));
    };
    // Many times more than there are handlers, and places for slow work
    for _ in 0..10 {
        failed(ask(addr, "GET", "/panic", &[], None));
        failed(ask(addr, "POST", "/panic-reading", &[], Some(b"a body")));
        failed(ask(addr, "GET", "/slow-panic", &[], None));
        failed(ask(addr, "GET", "/later-dropped", &[], None));
        // A WebSocket whose thread panics is a connection that closes
        let mut socket = websocket(addr, "/upgrade-panic", &[]).unwrap();
        assert!(socket.closed());
        assert_eq!(ask(addr, "GET", "/ok", &[], None).status, 200);
        assert_eq!(ask(addr, "GET", "/slow", &[], None).status, 200);
    }
    // On one connection: it survives its handler
    let mut client = Client::connect(addr);
    for _ in 0..5 {
        failed(client.request("GET", "/panic", &[], None).answer().unwrap());
        assert_eq!(client.request("GET", "/ok", &[], None).answer().unwrap().status, 200);
    }
    // An answer that never comes is not waited for for ever
    let got = ask(addr, "GET", "/later-never", &[], None);
    assert_eq!((got.status, got.text().as_str()), (504, "timed out"));
    assert_eq!(hold(&app.never).len(), 1);

    // What a handler must not be able to send
    assert_eq!(ask(addr, "GET", "/informational", &[], None).status, 502);
    assert_eq!(ask(addr, "GET", "/no-such-status", &[], None).status, 502);
    let got = ask(addr, "GET", "/bad-header", &[], None);
    assert_eq!(got.status, 200);
    assert!(got.header("X-Bad").is_none() && got.header("X-Injected").is_none());
    // An answer that announces more than it has is cut off, not padded
    let mut client = Client::connect(addr);
    assert!(client.request("GET", "/short", &[], None).answer().is_none());
    // One whose length is not known ends where it ends
    let got = ask(addr, "GET", "/unknown-length", &[], None);
    assert_eq!((got.status, got.body.len()), (200, 200_000));
    // A WebSocket keeps what came right behind the request
    let mut client = Client::connect(addr);
    client.send(
        "GET /upgrade-echo HTTP/1.1\r\nHost: relay\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
         Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\nhello",
    );
    assert_eq!(client.answer().unwrap().status, 101);
    let mut echoed = [0u8; 5];
    client.0.read_exact(&mut echoed).unwrap();
    assert_eq!(&echoed, b"hello");
    // One that was not asked for is not given
    let got = ask(addr, "GET", "/upgrade-echo", &[], None);
    assert_eq!((got.status, got.text().as_str()), (400, "a WebSocket connection is expected"));
}

#[test]
fn handlers_that_are_all_busy_are_not_waited_for_for_ever() {
    let limits = Limits { handlers: 2, queue: Duration::from_millis(300), ..Limits::default() };
    let (server, app) = faulty(limits);
    let addr = server.addr();
    // Both handlers are taken until the test lets them go
    let busy: Vec<_> = (0..2)
        .map(|_| std::thread::spawn(move || ask(addr, "GET", "/wait", &[], None).status))
        .collect();
    eventually("both handlers are busy", || app.handled.load(Ordering::Relaxed) == 2);
    for _ in 0..3 {
        let got = ask(addr, "GET", "/ok", &[], None);
        assert_eq!((got.status, got.text().as_str()), (503, "busy"));
        assert_eq!(got.header("Connection"), Some("close"));
    }
    assert_eq!(app.handled.load(Ordering::Relaxed), 2);
    app.released.store(true, Ordering::Relaxed);
    for asked in busy {
        assert_eq!(asked.join().unwrap(), 200);
    }
    assert_eq!(ask(addr, "GET", "/ok", &[], None).status, 200);

    // The same for slow work, which has one place here: the handlers stay
    // free meanwhile
    app.released.store(false, Ordering::Relaxed);
    let slow = std::thread::spawn(move || ask(addr, "GET", "/slow?wait=1", &[], None).status);
    eventually("the place is taken", || app.slow.available_permits() == 0);
    assert_eq!(ask(addr, "GET", "/ok", &[], None).status, 200);
    let got = ask(addr, "GET", "/slow", &[], None);
    assert_eq!((got.status, got.text().as_str()), (503, "busy"));
    assert_eq!(ask(addr, "GET", "/ok", &[], None).status, 200);
    app.released.store(true, Ordering::Relaxed);
    assert_eq!(slow.join().unwrap(), 200);
    assert_eq!(ask(addr, "GET", "/slow", &[], None).status, 200);
}

#[test]
fn a_client_that_takes_nothing_is_dropped() {
    let write = Duration::from_millis(500);
    let limits = Limits { connections: 1, write, ..Limits::default() };
    let (server, _) = faulty(limits);
    let addr = server.addr();
    // More than the system keeps for a connection, asked for and not read
    let bytes: u64 = 256 * MIB;
    let mut greedy = Client::connect(addr);
    greedy.request("GET", &format!("/flood?bytes={bytes}"), &[], None);
    // It holds the relay's only connection, until the relay gives it up
    let got = ask(addr, "GET", "/ok", &[], None);
    assert_eq!(got.status, 200);
    // What it finds when it reads at last: a part, and the end
    let mut taken = 0u64;
    let mut buffer = vec![0u8; 1 << 16];
    loop {
        match greedy.0.read(&mut buffer) {
            Ok(0) | Err(_) => break,
            Ok(n) => taken += n as u64,
        }
    }
    assert!(taken < bytes, "all {taken} bytes were sent");
    // One that reads gets all of it
    let mut client = Client::connect(addr);
    let got = client.request("GET", "/flood?bytes=5000000", &[], None).answer().unwrap();
    assert_eq!((got.status, got.body.len()), (200, 5_000_000));
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[test]
fn a_connection_is_told_how_long_to_wait_for_a_client_that_vanished() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let tcp = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
    let unset = socket2::SockRef::from(&tcp).tcp_user_timeout().unwrap();
    assert_eq!(unset, None);
    http::gone_after(&tcp, call::GONE);
    let set = socket2::SockRef::from(&tcp).tcp_user_timeout().unwrap();
    assert_eq!(set, Some(call::GONE));
}

#[test]
fn writing_that_stalls_is_given_up() {
    use tokio::io::AsyncWrite;
    /// Takes nothing, like a client whose window is full
    struct Full;
    impl AsyncWrite for Full {
        fn poll_write(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
            _: &[u8],
        ) -> std::task::Poll<std::io::Result<usize>> {
            std::task::Poll::Pending
        }
        fn poll_flush(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Pending
        }
        fn poll_shutdown(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Pending
        }
    }
    let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    rt.block_on(async {
        let limit = Duration::from_millis(100);
        let mut timed = http::timed(Full, limit);
        let started = Instant::now();
        let written =
            std::future::poll_fn(|cx| std::pin::Pin::new(&mut timed).poll_write(cx, b"x")).await;
        assert_eq!(written.unwrap_err().kind(), ErrorKind::TimedOut);
        assert!(started.elapsed() >= limit);
        // Each wait is counted from its own start
        let started = Instant::now();
        let flushed =
            std::future::poll_fn(|cx| std::pin::Pin::new(&mut timed).poll_flush(cx)).await;
        assert_eq!(flushed.unwrap_err().kind(), ErrorKind::TimedOut);
        assert!(started.elapsed() >= limit);
        let closed =
            std::future::poll_fn(|cx| std::pin::Pin::new(&mut timed).poll_shutdown(cx)).await;
        assert_eq!(closed.unwrap_err().kind(), ErrorKind::TimedOut);
    });
}
