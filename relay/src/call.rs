//! Voice calls between the two sides of a channel.
//!
//! Each side of a call opens two WebSocket connections: one it only writes
//! to ("up") and one it only reads from ("down"). A frame that arrives on
//! one side's "up" is written to the other side's "down", unchanged. Frames
//! are encrypted by the phones with a key the relay never sees; it learns
//! that the two sides are talking, for how long, and how much.
//!
//! Two connections, because a connection taken over from the HTTP server
//! cannot be split: with one, the thread waiting to read from a phone would
//! hold what the other phone's thread needs to write to it.
//!
//! Each connection has a thread, so their number is limited: for the relay
//! by the calls it takes at once, and for each channel, so that whoever
//! holds one channel cannot take every place.

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use sha1::{Digest, Sha1};

use crate::{hold, Limit, Place};

/// Largest frame forwarded. A 20 ms audio frame is under 200 bytes.
pub const MAX_FRAME: usize = 1200;
/// Frames waiting for a slow receiver before new ones are dropped: a second
/// of audio. Late audio is worse than missing audio.
const QUEUE: usize = 50;
/// A call is cut after this long
pub const MAX_CALL: Duration = Duration::from_secs(4 * 3600);
/// Connections of each kind (to speak, to listen) that one channel may have.
/// A call has two of each; the rest is for those of the call before, which
/// can linger when a phone vanished.
const PER_CHANNEL: usize = 4;
/// How long a connection that carries a call's frames may carry nothing
/// before it is closed. A phone in a call sends a frame every 20 ms, muted
/// or not, and a relay that has nothing to pass on sends a ping.
pub const SILENCE: Duration = Duration::from_secs(60);
/// How long a client may take to accept a frame
pub const WRITE: Duration = Duration::from_secs(10);
/// How long a client may leave what was sent to it unacknowledged before it
/// is taken for gone. The app itself ends a call that was silent for 25
/// seconds.
pub const GONE: Duration = Duration::from_secs(30);
/// How often a listener that is sent nothing is sent a ping
const PING_EVERY: Duration = Duration::from_secs(10);

/// A frame of text: what the node tells a phone
pub const TEXT: u8 = 0x1;
const BINARY: u8 = 0x2;
const CLOSE: u8 = 0x8;
const PING: u8 = 0x9;
const PONG: u8 = 0xA;

/// Channel, call and side (0 or 1)
pub type Side = (String, String, u8);

/// A listening connection: which one it is, and where its frames are put
type Listener = (u64, SyncSender<Vec<u8>>);

pub struct Calls {
    down: Mutex<HashMap<Side, Listener>>,
    next: AtomicU64,
    /// Listening connections the relay takes: two for a call
    most: usize,
    /// Places for the connections that speak, counted by channel
    up: Arc<Limit>,
}

/// A place among the listeners. It is taken when the request arrives, before
/// the connection is handed over, and given back when dropped.
pub struct Listening {
    calls: Arc<Calls>,
    side: Side,
    mine: u64,
    frames: Receiver<Vec<u8>>,
}

/// A place among the connections that speak
pub struct Speaking {
    calls: Arc<Calls>,
    _place: Place,
}

fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let n = chunk.iter().fold(0u32, |n, b| n << 8 | *b as u32) << (8 * (3 - chunk.len()));
        for i in 0..4 {
            if i <= chunk.len() {
                out.push(ALPHABET[(n >> (18 - 6 * i) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// What a WebSocket server answers to the key a client sent
pub fn accept_key(key: &str) -> String {
    let mut h = Sha1::new();
    h.update(key.trim().as_bytes());
    h.update(b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    base64(&h.finalize())
}

/// Read one frame from a client: its kind and its content. Clients mask
/// what they send; a frame that is too long or split in parts is an error.
pub fn read_frame(r: &mut impl Read) -> io::Result<(u8, Vec<u8>)> {
    let bad = |what| io::Error::new(io::ErrorKind::InvalidData, what);
    let mut head = [0u8; 2];
    r.read_exact(&mut head)?;
    if head[0] & 0x80 == 0 {
        return Err(bad("frame in parts"));
    }
    let opcode = head[0] & 0x0f;
    if head[1] & 0x80 == 0 {
        return Err(bad("frame not masked"));
    }
    let len = match head[1] & 0x7f {
        126 => {
            let mut l = [0u8; 2];
            r.read_exact(&mut l)?;
            u16::from_be_bytes(l) as usize
        }
        127 => return Err(bad("frame too long")),
        l => l as usize,
    };
    if len > MAX_FRAME {
        return Err(bad("frame too long"));
    }
    let mut mask = [0u8; 4];
    r.read_exact(&mut mask)?;
    let mut payload = vec![0u8; len];
    r.read_exact(&mut payload)?;
    for (i, b) in payload.iter_mut().enumerate() {
        *b ^= mask[i % 4];
    }
    Ok((opcode, payload))
}

/// Write one frame to a client, and send it now
pub fn write_frame(w: &mut impl Write, opcode: u8, payload: &[u8]) -> io::Result<()> {
    let mut frame = Vec::with_capacity(payload.len() + 4);
    frame.push(0x80 | opcode);
    if payload.len() < 126 {
        frame.push(payload.len() as u8);
    } else if payload.len() <= u16::MAX as usize {
        frame.push(126);
        frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    } else {
        frame.push(127);
        frame.extend_from_slice(&(payload.len() as u64).to_be_bytes());
    }
    frame.extend_from_slice(payload);
    w.write_all(&frame)?;
    w.flush()
}

impl Calls {
    /// For a relay that takes `max_calls` calls at once; none if that is 0
    pub fn new(max_calls: usize) -> Self {
        Self {
            down: Mutex::default(),
            next: AtomicU64::new(0),
            most: max_calls * 2,
            up: Limit::new(max_calls * 2, PER_CHANNEL),
        }
    }

    /// How many "down" connections are open: two per call in progress
    #[cfg(test)]
    pub fn open(&self) -> usize {
        hold(&self.down).len()
    }

    /// Take a place to listen as one side of a call. `None` when the relay
    /// has as many listeners as it takes. A side has one listener: a newer
    /// one ends the one before. A channel has `PER_CHANNEL`: when another
    /// comes, its oldest gives way, since that one's call is over or its
    /// phone is gone.
    pub fn listen(self: &Arc<Self>, side: Side) -> Option<Listening> {
        let (tx, frames) = sync_channel(QUEUE);
        let mine = self.next.fetch_add(1, Ordering::Relaxed);
        let mut down = hold(&self.down);
        if !down.contains_key(&side) {
            let of_channel: Vec<(u64, Side)> = down
                .iter()
                .filter(|(other, _)| other.0 == side.0)
                .map(|(other, (n, _))| (*n, other.clone()))
                .collect();
            if of_channel.len() >= PER_CHANNEL {
                if let Some((_, oldest)) = of_channel.into_iter().min_by_key(|(n, _)| *n) {
                    down.remove(&oldest);
                }
            } else if down.len() >= self.most {
                return None;
            }
        }
        down.insert(side.clone(), (mine, tx));
        Some(Listening { calls: self.clone(), side, mine, frames })
    }

    /// Take a place to speak in a channel. `None` when the relay or the
    /// channel has as many as it takes.
    pub fn speak(self: &Arc<Self>, channel: &str) -> Option<Speaking> {
        let place = self.up.take(channel)?;
        Some(Speaking { calls: self.clone(), _place: place })
    }
}

impl Speaking {
    /// Serve a side's "up" connection: pass each frame to the other side,
    /// if it is listening and keeping up. Returns when the client closes,
    /// or when reading from it fails: the connection is given a time after
    /// which a client that sends nothing is taken for gone.
    pub fn serve<S: Read + Write>(self, to: Side, stream: &mut S) {
        let started = Instant::now();
        while started.elapsed() < MAX_CALL {
            match read_frame(stream) {
                Ok((BINARY, payload)) => {
                    let other = hold(&self.calls.down).get(&to).map(|(_, tx)| tx.clone());
                    if let Some(tx) = other {
                        // Full or gone: the frame is dropped
                        let _ = tx.try_send(payload);
                    }
                }
                Ok((PING, payload)) => {
                    if write_frame(stream, PONG, &payload).is_err() {
                        break;
                    }
                }
                Ok((CLOSE, _)) | Err(_) => break,
                Ok(_) => {}
            }
        }
    }
}

impl Listening {
    /// Serve a side's "down" connection: write what the other side sends.
    /// Returns when the client is gone, or opened a newer connection.
    pub fn serve<S: Read + Write>(self, stream: &mut S) {
        let started = Instant::now();
        while started.elapsed() < MAX_CALL {
            let sent = match self.frames.recv_timeout(PING_EVERY) {
                Ok(payload) => write_frame(stream, BINARY, &payload),
                // Also how a client that vanished is noticed
                Err(RecvTimeoutError::Timeout) => write_frame(stream, PING, b""),
                Err(RecvTimeoutError::Disconnected) => break,
            };
            if sent.is_err() {
                break;
            }
        }
        let _ = write_frame(stream, CLOSE, b"");
    }
}

impl Drop for Listening {
    fn drop(&mut self) {
        let mut down = hold(&self.calls.down);
        if down.get(&self.side).is_some_and(|(id, _)| *id == self.mine) {
            down.remove(&self.side);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use std::sync::Arc;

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

    #[test]
    fn handshake_answer() {
        // The example of RFC 6455
        assert_eq!(accept_key("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
    }

    #[test]
    fn frames_round_trip() {
        for len in [0, 1, 125, 126, 700, MAX_FRAME] {
            let payload: Vec<u8> = (0..len).map(|i| i as u8).collect();
            let (op, got) = read_frame(&mut Cursor::new(masked(BINARY, &payload))).unwrap();
            assert_eq!((op, got), (BINARY, payload.clone()));
            let mut out = Vec::new();
            write_frame(&mut out, BINARY, &payload).unwrap();
            assert_eq!(&out[out.len() - len..], &payload[..]);
        }
        assert!(read_frame(&mut Cursor::new(masked(BINARY, &vec![0; MAX_FRAME + 1]))).is_err());
        // Not masked
        assert!(read_frame(&mut Cursor::new(vec![0x82, 1, 5])).is_err());
    }

    /// Reads from one buffer and writes to another, like a connection
    struct Pipe(Cursor<Vec<u8>>, Vec<u8>);
    impl Read for Pipe {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            self.0.read(buf)
        }
    }
    impl Write for Pipe {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            self.1.write(buf)
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn one_side_reaches_only_the_other() {
        let calls = Arc::new(Calls::new(4));
        let side = |n| ("c".to_string(), "call".to_string(), n);
        // Side 1 listens; its "down" ends when a newer one replaces it
        let listening = calls.listen(side(1)).unwrap();
        let listener = std::thread::spawn(move || {
            let mut s = Pipe(Cursor::new(vec![]), vec![]);
            listening.serve(&mut s);
            s.1
        });
        assert_eq!(calls.open(), 1);
        // Side 0 speaks: two frames, then closes
        let mut input = masked(BINARY, b"one");
        input.extend(masked(BINARY, b"two"));
        input.extend(masked(CLOSE, b""));
        calls.speak("c").unwrap().serve(side(1), &mut Pipe(Cursor::new(input), vec![]));
        // Something for a side nobody listens on goes nowhere
        let lost = masked(BINARY, b"lost");
        calls.speak("c").unwrap().serve(side(0), &mut Pipe(Cursor::new(lost), vec![]));
        // Replacing side 1's connection ends the first
        let replaced = calls.listen(side(1)).unwrap();
        let written = listener.join().unwrap();
        let mut expected = Vec::new();
        write_frame(&mut expected, BINARY, b"one").unwrap();
        write_frame(&mut expected, BINARY, b"two").unwrap();
        write_frame(&mut expected, CLOSE, b"").unwrap();
        assert_eq!(written, expected);
        assert_eq!(calls.open(), 1);
        // A place that is given back is free again
        drop(replaced);
        assert_eq!(calls.open(), 0);
    }

    #[test]
    fn one_channel_cannot_take_every_place_to_listen() {
        // Two calls at once: four listeners in all
        let calls = Arc::new(Calls::new(2));
        let side = |channel: &str, call: usize| (channel.to_string(), format!("call{call}"), 0);
        // One channel opens call after call: it never holds more than its
        // share, the oldest giving way
        let mut greedy: Vec<Listening> =
            (0..10).filter_map(|n| calls.listen(side("a", n))).collect();
        assert_eq!(greedy.len(), 10);
        assert_eq!(calls.open(), PER_CHANNEL);
        // The ones that gave way are told so: their queues are closed
        assert!(greedy[0].frames.recv().is_err());
        assert!(greedy[9]
            .frames
            .try_recv()
            .is_err_and(|e| e == std::sync::mpsc::TryRecvError::Empty));
        // The relay is full now, for a channel that holds no place...
        assert!(calls.listen(side("b", 0)).is_none());
        // ...and the greedy channel still gets a newer connection, at the
        // cost of its own oldest
        greedy.push(calls.listen(side("a", 10)).unwrap());
        assert_eq!(calls.open(), PER_CHANNEL);
        // Dropping one that already gave way frees nothing that is in use
        drop(greedy.remove(0));
        assert_eq!(calls.open(), PER_CHANNEL);
        // When the greedy one lets go, the other channel gets in
        drop(greedy);
        assert_eq!(calls.open(), 0);
        assert!(calls.listen(side("b", 0)).is_some());
    }

    #[test]
    fn connections_that_speak_are_limited_for_the_relay_and_for_a_channel() {
        let calls = Arc::new(Calls::new(3));
        let a: Vec<Speaking> = (0..10).filter_map(|_| calls.speak("a")).collect();
        assert_eq!(a.len(), PER_CHANNEL);
        // Another channel is not kept out by the first, up to what the relay
        // takes: six in all
        let b: Vec<Speaking> = (0..10).filter_map(|_| calls.speak("b")).collect();
        assert_eq!(b.len(), 2);
        assert!(calls.speak("c").is_none());
        drop(a);
        assert!(calls.speak("c").is_some());
        // A relay with calls turned off takes none
        let off = Arc::new(Calls::new(0));
        assert!(off.speak("a").is_none());
        assert!(off.listen(("a".into(), "call".into(), 0)).is_none());
    }

    /// A connection on which nothing arrives: reading fails after a while,
    /// as it does on a socket with a time limit
    struct Silent;
    impl Read for Silent {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            std::thread::sleep(Duration::from_millis(20));
            Err(io::ErrorKind::WouldBlock.into())
        }
    }
    impl Write for Silent {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            Ok(buf.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn a_side_that_sends_nothing_gives_its_place_back() {
        let calls = Arc::new(Calls::new(1));
        let speaking = calls.speak("c").unwrap();
        speaking.serve(("c".into(), "call".into(), 0), &mut Silent);
        // Both places are free again
        assert!(calls.speak("c").is_some());
        assert!(calls.speak("c").is_some());
    }
}
