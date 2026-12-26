//! The relay's HTTP server.
//!
//! Connections are served by hyper (HTTP/1 only) on a small runtime of their
//! own. What a request asks for is decided by the relay's handlers, which are
//! ordinary blocking code and run on a limited number of threads. This layer
//! holds what must be true whatever a client sends and whatever a handler
//! does:
//!
//! - a request's head is limited in size and in the time it may take, and a
//!   connection that sends nothing is closed after the same time;
//! - a body is limited per path before any of it is read: a declared length
//!   above the limit is answered `413` at once, and what is read is counted
//!   against the limit as well. A body must come with its length: a request
//!   with `Transfer-Encoding` is refused, so that this server and a proxy in
//!   front of it can never disagree about where a request ends;
//! - a body that stalls, and a client that does not take what is written to
//!   it, are given up after a time. A body within its limit that no handler
//!   read (the request was refused for another reason) is read and thrown
//!   away before the answer goes out, within the same limits, so that a
//!   client still sending it gets to read the answer;
//! - connections are limited in number, those taken over for WebSockets
//!   included, and so are the handlers that run at once;
//! - a handler that panics costs its own request a `500` and nothing else.
//!
//! hyper itself refuses what is malformed (a bad `Content-Length`, a
//! `Transfer-Encoding` that is not chunked, a carriage return inside a
//! header) with `400`, and a head that is too large with `431`.

use std::convert::Infallible;
use std::future::Future;
use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use hyper::body::{Body, Buf, Bytes, Frame, Incoming, SizeHint};
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Method, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::sync::{mpsc, oneshot, OwnedSemaphorePermit, Semaphore};

/// What the server allows, whatever is asked of it
#[derive(Clone, Debug)]
pub struct Limits {
    /// Connections open at once, those taken over for WebSockets included
    pub connections: usize,
    /// Requests being handled at once
    pub handlers: usize,
    /// The request line and the headers together, in bytes
    pub head_bytes: usize,
    /// How many headers a request may have
    pub headers: usize,
    /// How long a request's head may take, counted from when the server
    /// starts to wait for it: so also how long a connection may be idle
    pub head: Duration,
    /// How long a body may send nothing before the request is given up
    pub body_stall: Duration,
    /// How long a whole body may take
    pub body: Duration,
    /// How long a client may take nothing of what is written to it
    pub write: Duration,
    /// How long a request may wait for a free handler
    pub queue: Duration,
    /// How long an answer that comes from elsewhere (the node) may take
    pub later: Duration,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            connections: 512,
            handlers: 8,
            head_bytes: 16 * 1024,
            headers: 64,
            // Longer than a client or a proxy keeps an idle connection (the
            // app 50 seconds, Caddy two minutes), so that it is always the
            // other end that closes one, and never while a request is on
            // its way
            head: Duration::from_secs(150),
            body_stall: Duration::from_secs(30),
            body: Duration::from_secs(300),
            write: Duration::from_secs(60),
            queue: Duration::from_secs(30),
            later: Duration::from_secs(300),
        }
    }
}

/// What answers the requests
pub trait App: Send + Sync + 'static {
    /// The largest body a request for this path may carry. Asked before
    /// anything else, with nothing of the body read.
    fn body_limit(&self, method: &Method, path: &str) -> u64;

    /// Answer one request. Runs on a thread that may block, one of
    /// `Limits::handlers`.
    fn handle(&self, request: Request) -> Answer;
}

/// A request as a handler sees it
pub struct Request {
    pub method: Method,
    pub path: String,
    pub query: String,
    headers: HeaderMap,
    /// The body's length, as the request declared it
    pub length: Option<u64>,
    /// The body. Reading it waits for the client, within limits.
    pub body: BodyReader,
}

impl Request {
    /// The value of a header, if the request has it and it is plain text
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).and_then(|v| v.to_str().ok())
    }
}

/// A request's body, for code that blocks. It gives at most what the path
/// allows, and an error when the client stalls or takes too long.
pub struct BodyReader {
    incoming: Option<Incoming>,
    rt: tokio::runtime::Handle,
    chunk: Bytes,
    /// What the path still allows
    left: u64,
    stall: Duration,
    until: Instant,
    /// Where a body that was not read to its end goes when the handler is
    /// done with the request
    back: Option<oneshot::Sender<Unread>>,
}

/// A body the handler left unread, and how much of it the path still allows
type Unread = (Incoming, u64);

impl BodyReader {
    fn next(&mut self) -> io::Result<Option<Bytes>> {
        let Some(incoming) = self.incoming.as_mut() else {
            return Ok(None);
        };
        let wait = self.stall.min(self.until.saturating_duration_since(Instant::now()));
        let next = self.rt.block_on(async {
            let frame = std::future::poll_fn(|cx| Pin::new(&mut *incoming).poll_frame(cx));
            tokio::time::timeout(wait, frame).await
        });
        let frame = match next {
            Ok(Some(Ok(frame))) => frame,
            Ok(None) => {
                self.incoming = None;
                return Ok(None);
            }
            Ok(Some(Err(e))) => {
                self.incoming = None;
                return Err(io::Error::other(e));
            }
            Err(_) => {
                self.incoming = None;
                return Err(io::ErrorKind::TimedOut.into());
            }
        };
        // Anything but data (trailers) is of no use here
        let data = frame.into_data().unwrap_or_default();
        if data.len() as u64 > self.left {
            self.incoming = None;
            return Err(io::Error::new(io::ErrorKind::InvalidData, "body too large"));
        }
        self.left -= data.len() as u64;
        Ok(Some(data))
    }
}

impl Drop for BodyReader {
    fn drop(&mut self) {
        if let (Some(incoming), Some(back)) = (self.incoming.take(), self.back.take()) {
            let _ = back.send((incoming, self.left));
        }
    }
}

impl Read for BodyReader {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        while self.chunk.is_empty() {
            match self.next()? {
                Some(data) => self.chunk = data,
                None => return Ok(0),
            }
        }
        let n = out.len().min(self.chunk.len());
        self.chunk.copy_to_slice(&mut out[..n]);
        Ok(n)
    }
}

/// An answer's status, headers and body
pub struct Response {
    pub status: u16,
    pub headers: Vec<(&'static str, String)>,
    pub body: Content,
}

pub enum Content {
    Bytes(Vec<u8>),
    /// Read from something that may block, with its length if that is
    /// known: the client can then tell how far along it is
    Stream(Box<dyn Read + Send>, Option<u64>),
}

impl Response {
    pub fn text(status: u16, body: impl Into<String>) -> Self {
        let body: String = body.into();
        let headers = if body.is_empty() {
            vec![]
        } else {
            vec![("Content-Type", "text/plain; charset=UTF-8".to_owned())]
        };
        Self { status, headers, body: Content::Bytes(body.into_bytes()) }
    }

    pub fn json(body: String) -> Self {
        Self {
            status: 200,
            headers: vec![("Content-Type", "application/json".to_owned())],
            body: Content::Bytes(body.into_bytes()),
        }
    }

    pub fn with_header(mut self, name: &'static str, value: impl Into<String>) -> Self {
        self.headers.push((name, value.into()));
        self
    }
}

/// What a handler decided
pub enum Answer {
    Reply(Response),
    /// The answer comes later, from something that runs elsewhere. No
    /// thread waits for it.
    Later(oneshot::Receiver<Response>),
    /// Switch to WebSocket and give the connection to a thread of its own
    Upgrade(Upgrade),
    /// More to do that may take long (it waits for a client or for another
    /// server). It runs outside the handlers' threads, once the semaphore
    /// has a place: what is slow is limited apart from what is quick, and
    /// cannot hold it up. It is given its turn, to keep for as long as
    /// what it started lasts.
    Slow(Arc<Semaphore>, Box<dyn FnOnce(Turn) -> Answer + Send>),
}

/// A place taken from an `Answer::Slow`'s semaphore, free again when dropped
pub type Turn = OwnedSemaphorePermit;

pub struct Upgrade {
    /// The answer to the client's `Sec-WebSocket-Key`
    pub accept: String,
    /// Stack of the thread that serves the connection, in bytes
    pub stack: usize,
    pub serve: Box<dyn FnOnce(Stream) + Send>,
}

/// A connection taken over from the server, for code that blocks. It still
/// counts as one of the server's connections until it is dropped.
pub struct Stream {
    /// What the client had already sent after its request
    head: Bytes,
    tcp: TcpStream,
    _slot: Arc<OwnedSemaphorePermit>,
}

impl Stream {
    /// How long reading may wait for the client, and writing for the client
    /// to take it. `None` waits for ever.
    pub fn timeouts(&self, read: Option<Duration>, write: Option<Duration>) {
        let _ = self.tcp.set_read_timeout(read);
        let _ = self.tcp.set_write_timeout(write);
    }

    /// Give the connection up when the client acknowledges nothing of what
    /// was written to it for this long: see `gone_after`
    pub fn gone_after(&self, limit: Duration) {
        gone_after(&self.tcp, limit);
    }
}

/// Have the system give a connection up when what was written to it stays
/// unacknowledged for `limit`. A time limit on writing does not do this: a
/// few bytes written to a client that vanished go into the system's buffer
/// at once, and the system itself tries for a quarter of an hour before it
/// says so. Nothing is sent for it, so a phone that is there and idle is not
/// woken. On Linux; elsewhere the system's own patience applies.
pub fn gone_after(tcp: &TcpStream, limit: Duration) {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let _ = socket2::SockRef::from(tcp).set_tcp_user_timeout(Some(limit));
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let _ = (tcp, limit);
}

impl Read for Stream {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if self.head.is_empty() {
            return self.tcp.read(out);
        }
        let n = out.len().min(self.head.len());
        self.head.copy_to_slice(&mut out[..n]);
        Ok(n)
    }
}

impl Write for Stream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.tcp.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.tcp.flush()
    }
}

/// A connection that gives up when the client takes nothing of what is
/// written to it for too long. Reading is limited elsewhere: a head by
/// hyper's own timer, a body where it is read.
struct Timed<S> {
    inner: S,
    limit: Duration,
    stalled: Option<Pin<Box<tokio::time::Sleep>>>,
}

impl<S> Timed<S> {
    fn timed<T>(&mut self, cx: &mut Context<'_>, done: Poll<io::Result<T>>) -> Poll<io::Result<T>> {
        if done.is_ready() {
            self.stalled = None;
            return done;
        }
        let limit = self.limit;
        let timer = self.stalled.get_or_insert_with(|| Box::pin(tokio::time::sleep(limit)));
        if timer.as_mut().poll(cx).is_ready() {
            self.stalled = None;
            return Poll::Ready(Err(io::ErrorKind::TimedOut.into()));
        }
        Poll::Pending
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for Timed<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_read(cx, buf)
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for Timed<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        let done = Pin::new(&mut this.inner).poll_write(cx, buf);
        this.timed(cx, done)
    }

    fn poll_write_vectored(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bufs: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        let done = Pin::new(&mut this.inner).poll_write_vectored(cx, bufs);
        this.timed(cx, done)
    }

    fn is_write_vectored(&self) -> bool {
        self.inner.is_write_vectored()
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        let done = Pin::new(&mut this.inner).poll_flush(cx);
        this.timed(cx, done)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        let done = Pin::new(&mut this.inner).poll_shutdown(cx);
        this.timed(cx, done)
    }
}

/// Something to write to with a time limit on it, for the tests
#[cfg(test)]
pub fn timed<S: AsyncWrite + Unpin>(inner: S, limit: Duration) -> impl AsyncWrite + Unpin {
    Timed { inner, limit, stalled: None }
}

type Connection = TokioIo<Timed<tokio::net::TcpStream>>;

/// An answer's body as hyper sends it
enum Outgoing {
    Whole(Option<Bytes>),
    Parts(mpsc::Receiver<io::Result<Bytes>>, Option<u64>),
}

impl Body for Outgoing {
    type Data = Bytes;
    type Error = io::Error;

    fn poll_frame(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, io::Error>>> {
        match self.get_mut() {
            Outgoing::Whole(bytes) => {
                Poll::Ready(bytes.take().filter(|b| !b.is_empty()).map(|b| Ok(Frame::data(b))))
            }
            Outgoing::Parts(parts, left) => parts.poll_recv(cx).map(|part| {
                part.map(|part| {
                    part.map(|bytes| {
                        if let Some(left) = left {
                            *left = left.saturating_sub(bytes.len() as u64);
                        }
                        Frame::data(bytes)
                    })
                })
            }),
        }
    }

    fn is_end_stream(&self) -> bool {
        match self {
            Outgoing::Whole(bytes) => bytes.as_ref().is_none_or(|b| b.is_empty()),
            Outgoing::Parts(_, left) => *left == Some(0),
        }
    }

    fn size_hint(&self) -> SizeHint {
        match self {
            Outgoing::Whole(bytes) => {
                SizeHint::with_exact(bytes.as_ref().map_or(0, |b| b.len() as u64))
            }
            Outgoing::Parts(_, Some(left)) => SizeHint::with_exact(*left),
            Outgoing::Parts(_, None) => SizeHint::default(),
        }
    }
}

/// How much of a streamed answer is read and sent at a time
const PART: usize = 64 * 1024;

/// Read an answer's body on a thread that may block, and hand it to hyper a
/// part at a time. The thread ends when the body does or the client is gone.
fn stream(mut from: Box<dyn Read + Send>, length: Option<u64>) -> Outgoing {
    let (tx, rx) = mpsc::channel(2);
    tokio::task::spawn_blocking(move || {
        let mut left = length;
        loop {
            // Never more than was announced
            let want = left.map_or(PART, |l| l.min(PART as u64) as usize);
            if want == 0 {
                break;
            }
            let mut part = vec![0u8; want];
            let sent = match from.read(&mut part) {
                Ok(0) if left.is_some() => Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(0) => break,
                Ok(n) => {
                    part.truncate(n);
                    if let Some(left) = left.as_mut() {
                        *left -= n as u64;
                    }
                    Ok(Bytes::from(part))
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => Err(e),
            };
            let failed = sent.is_err();
            if tx.blocking_send(sent).is_err() || failed {
                break;
            }
        }
    });
    Outgoing::Parts(rx, length)
}

fn reply(response: Response) -> hyper::Response<Outgoing> {
    let body = match response.body {
        Content::Bytes(bytes) => Outgoing::Whole(Some(Bytes::from(bytes))),
        Content::Stream(from, length) => stream(from, length),
    };
    let mut out = hyper::Response::new(body);
    // 1xx is hyper's to send, not a handler's (nor another relay's)
    *out.status_mut() = StatusCode::from_u16(response.status)
        .ok()
        .filter(|s| !s.is_informational())
        .unwrap_or(StatusCode::BAD_GATEWAY);
    for (name, value) in response.headers {
        if let (Ok(name), Ok(value)) =
            (HeaderName::from_bytes(name.as_bytes()), HeaderValue::from_str(&value))
        {
            out.headers_mut().insert(name, value);
        }
    }
    out
}

/// Refuse a request without having read its body: the connection cannot be
/// used for another request after that
fn refuse(status: u16, why: &str) -> hyper::Response<Outgoing> {
    reply(Response::text(status, why).with_header("Connection", "close"))
}

fn switching(accept: &str) -> hyper::Response<Outgoing> {
    let mut out = hyper::Response::new(Outgoing::Whole(None));
    let Ok(accept) = HeaderValue::from_str(accept) else {
        return reply(Response::text(500, "internal error"));
    };
    *out.status_mut() = StatusCode::SWITCHING_PROTOCOLS;
    out.headers_mut().insert(header::UPGRADE, HeaderValue::from_static("websocket"));
    out.headers_mut().insert(header::CONNECTION, HeaderValue::from_static("Upgrade"));
    out.headers_mut().insert(header::SEC_WEBSOCKET_ACCEPT, accept);
    out
}

/// The length a request declares for its body. hyper has checked that it is
/// a number and that the request does not give two different ones.
fn declared(headers: &HeaderMap) -> Result<Option<u64>, ()> {
    match headers.get(header::CONTENT_LENGTH) {
        None => Ok(None),
        Some(value) => value.to_str().ok().and_then(|v| v.parse().ok()).map(Some).ok_or(()),
    }
}

struct Shared {
    app: Arc<dyn App>,
    limits: Limits,
    handlers: Arc<Semaphore>,
}

/// Run something that may block or panic. `None` if it panicked.
async fn blocking<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(work).await.ok()
}

/// Read what is left of a body that no handler wanted, up to what its path
/// allows and within the time a body may take. A client that is still
/// sending it would otherwise find the connection closed under it, and
/// never see the answer.
async fn drain(mut incoming: Incoming, mut left: u64, stall: Duration, until: Instant) {
    loop {
        let wait = stall.min(until.saturating_duration_since(Instant::now()));
        let frame = std::future::poll_fn(|cx| Pin::new(&mut incoming).poll_frame(cx));
        let Ok(Some(Ok(frame))) = tokio::time::timeout(wait, frame).await else {
            // Its end, or the client stalled: hyper closes the connection
            // after the answer if the body is not at its end
            return;
        };
        let more = frame.data_ref().map_or(0, |data| data.len() as u64);
        if more > left {
            return;
        }
        left -= more;
    }
}

async fn answer(
    shared: Arc<Shared>,
    slot: Arc<OwnedSemaphorePermit>,
    mut req: hyper::Request<Incoming>,
) -> hyper::Response<Outgoing> {
    let limits = &shared.limits;
    // Before any handler: how the body is framed, and how large it may be
    if req.headers().contains_key(header::TRANSFER_ENCODING) {
        return refuse(411, "length required");
    }
    let Ok(length) = declared(req.headers()) else {
        return refuse(400, "bad length");
    };
    let path = req.uri().path().to_owned();
    let allowed = shared.app.body_limit(req.method(), &path);
    if length.unwrap_or(0) > allowed {
        return refuse(413, "too large");
    }
    let websocket = req
        .headers()
        .get(header::UPGRADE)
        .is_some_and(|v| v.as_bytes().eq_ignore_ascii_case(b"websocket"));
    let upgrade = websocket.then(|| hyper::upgrade::on(&mut req));
    // A client that waits to be told to send its body has not sent it
    let waits = req.headers().contains_key(header::EXPECT);
    let (parts, incoming) = req.into_parts();
    let (back, mut unread) = oneshot::channel();
    let until = Instant::now() + limits.body;
    let request = Request {
        method: parts.method,
        query: parts.uri.query().unwrap_or("").to_owned(),
        path,
        headers: parts.headers,
        length,
        body: BodyReader {
            incoming: Some(incoming),
            rt: tokio::runtime::Handle::current(),
            chunk: Bytes::new(),
            left: allowed,
            stall: limits.body_stall,
            until,
            back: Some(back),
        },
    };
    let out = decide(&shared, slot, request, upgrade).await;
    // The request is dropped by now, wherever it went
    if let (Ok((incoming, left)), false) = (unread.try_recv(), waits) {
        drain(incoming, left, limits.body_stall, until).await;
    }
    out
}

/// Have the request answered by the relay's handlers
async fn decide(
    shared: &Arc<Shared>,
    slot: Arc<OwnedSemaphorePermit>,
    request: Request,
    mut upgrade: Option<hyper::upgrade::OnUpgrade>,
) -> hyper::Response<Outgoing> {
    let limits = &shared.limits;
    let failed = || reply(Response::text(500, "internal error"));
    let turn = shared.handlers.clone().acquire_owned();
    let Ok(Ok(turn)) = tokio::time::timeout(limits.queue, turn).await else {
        return refuse(503, "busy");
    };
    let app = shared.app.clone();
    let handled = blocking(move || {
        let _turn = turn;
        app.handle(request)
    });
    let Some(mut answer) = handled.await else {
        return failed();
    };
    loop {
        answer = match answer {
            Answer::Reply(response) => return reply(response),
            Answer::Slow(places, work) => {
                let place = tokio::time::timeout(limits.queue, places.acquire_owned());
                let Ok(Ok(place)) = place.await else {
                    return refuse(503, "busy");
                };
                let worked = blocking(move || work(place));
                match worked.await {
                    Some(answer) => answer,
                    None => return failed(),
                }
            }
            Answer::Later(coming) => {
                return match tokio::time::timeout(limits.later, coming).await {
                    Ok(Ok(response)) => reply(response),
                    // Whatever was to answer is gone: it panicked
                    Ok(Err(_)) => failed(),
                    Err(_) => reply(Response::text(504, "timed out")),
                };
            }
            Answer::Upgrade(to) => {
                let Some(upgraded) = upgrade.take() else {
                    return reply(Response::text(400, "a WebSocket connection is expected"));
                };
                let out = switching(&to.accept);
                let slot = slot.clone();
                tokio::spawn(async move {
                    // Resolves once hyper has written the answer
                    let Ok(upgraded) = upgraded.await else {
                        return;
                    };
                    let Ok(parts) = upgraded.downcast::<Connection>() else {
                        return;
                    };
                    let Ok(tcp) = parts.io.into_inner().inner.into_std() else {
                        return;
                    };
                    if tcp.set_nonblocking(false).is_err() {
                        return;
                    }
                    let stream = Stream { head: parts.read_buf, tcp, _slot: slot };
                    let serve = to.serve;
                    let _ = std::thread::Builder::new()
                        .name("websocket".into())
                        .stack_size(to.stack)
                        .spawn(move || serve(stream));
                });
                return out;
            }
        };
    }
}

async fn connection(tcp: tokio::net::TcpStream, slot: OwnedSemaphorePermit, shared: Arc<Shared>) {
    let _ = tcp.set_nodelay(true);
    let slot = Arc::new(slot);
    let limits = &shared.limits;
    let io = TokioIo::new(Timed { inner: tcp, limit: limits.write, stalled: None });
    let service = service_fn(|req| {
        let (shared, slot) = (shared.clone(), slot.clone());
        async move { Ok::<_, Infallible>(answer(shared, slot, req).await) }
    });
    let mut http = http1::Builder::new();
    http.timer(TokioTimer::new())
        .header_read_timeout(limits.head)
        .max_header_size(limits.head_bytes)
        // hyper's least; a head that never ends is cut here
        .max_buf_size((4 * limits.head_bytes).max(8192))
        .max_headers(limits.headers)
        .title_case_headers(true);
    // A connection that ends badly is not worth a log line
    let _ = http.serve_connection(io, service).with_upgrades().await;
}

/// The running server. Dropping it stops it.
pub struct Server {
    addr: SocketAddr,
    rt: Option<tokio::runtime::Runtime>,
}

impl Server {
    /// Serve the connections that arrive on `listener`, on threads of the
    /// server's own
    pub fn start(listener: TcpListener, app: Arc<dyn App>, limits: Limits) -> io::Result<Self> {
        let addr = listener.local_addr()?;
        listener.set_nonblocking(true)?;
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            // A connection has one request at a time, which keeps at most
            // two threads busy: one that works on it and one that reads
            // what is sent back. There is always one for a handler.
            .max_blocking_threads(2 * limits.connections.max(1) + limits.handlers.max(1))
            .thread_name("http")
            .enable_all()
            .build()?;
        let listener = {
            let _in = rt.enter();
            tokio::net::TcpListener::from_std(listener)?
        };
        let slots = Arc::new(Semaphore::new(limits.connections.max(1)));
        let handlers = Arc::new(Semaphore::new(limits.handlers.max(1)));
        let shared = Arc::new(Shared { app, limits, handlers });
        rt.spawn(async move {
            loop {
                // A connection is taken only when there is room for it: the
                // others wait where the system keeps them
                let Ok(slot) = slots.clone().acquire_owned().await else {
                    return;
                };
                match listener.accept().await {
                    Ok((tcp, _)) => {
                        tokio::spawn(connection(tcp, slot, shared.clone()));
                    }
                    // Out of file descriptors, most likely: not for ever
                    Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
                }
            }
        });
        Ok(Self { addr, rt: Some(rt) })
    }

    pub fn addr(&self) -> SocketAddr {
        self.addr
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        if let Some(rt) = self.rt.take() {
            rt.shutdown_background();
        }
    }
}
