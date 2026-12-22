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

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{sync_channel, RecvTimeoutError, SyncSender};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use sha1::{Digest, Sha1};

/// Largest frame forwarded. A 20 ms audio frame is under 200 bytes.
pub const MAX_FRAME: usize = 1200;
/// Frames waiting for a slow receiver before new ones are dropped: a second
/// of audio. Late audio is worse than missing audio.
const QUEUE: usize = 50;
/// A call is cut after this long
const MAX_CALL: Duration = Duration::from_secs(4 * 3600);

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

#[derive(Default)]
pub struct Calls {
    down: Mutex<HashMap<Side, Listener>>,
    next: AtomicU64,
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
    /// How many "down" connections are open: two per call in progress
    pub fn open(&self) -> usize {
        self.down.lock().unwrap().len()
    }

    /// Serve a side's "up" connection: pass each frame to the other side,
    /// if it is listening and keeping up. Returns when the client closes.
    pub fn up<S: Read + Write>(&self, to: Side, stream: &mut S) {
        let started = Instant::now();
        while started.elapsed() < MAX_CALL {
            match read_frame(stream) {
                Ok((BINARY, payload)) => {
                    let other = self.down.lock().unwrap().get(&to).map(|(_, tx)| tx.clone());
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

    /// Serve a side's "down" connection: write what the other side sends.
    /// Returns when the client is gone, or opened a newer connection.
    pub fn down<S: Read + Write>(&self, side: Side, stream: &mut S) {
        let (tx, rx) = sync_channel(QUEUE);
        let mine = self.next.fetch_add(1, Ordering::Relaxed);
        self.down.lock().unwrap().insert(side.clone(), (mine, tx));
        let started = Instant::now();
        while started.elapsed() < MAX_CALL {
            let sent = match rx.recv_timeout(Duration::from_secs(10)) {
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
        let mut down = self.down.lock().unwrap();
        if down.get(&side).is_some_and(|(id, _)| *id == mine) {
            down.remove(&side);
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
        let calls = Arc::new(Calls::default());
        let side = |n| ("c".to_string(), "call".to_string(), n);
        // Side 1 listens; its "down" ends when a newer one replaces it
        let listener = {
            let calls = calls.clone();
            std::thread::spawn(move || {
                let mut s = Pipe(Cursor::new(vec![]), vec![]);
                calls.down(side(1), &mut s);
                s.1
            })
        };
        while calls.open() == 0 {
            std::thread::yield_now();
        }
        // Side 0 speaks: two frames, then closes
        let mut input = masked(BINARY, b"one");
        input.extend(masked(BINARY, b"two"));
        input.extend(masked(CLOSE, b""));
        calls.up(side(1), &mut Pipe(Cursor::new(input), vec![]));
        // Something for a side nobody listens on goes nowhere
        calls.up(side(0), &mut Pipe(Cursor::new(masked(BINARY, b"lost")), vec![]));
        std::thread::sleep(Duration::from_millis(100));
        // Replacing side 1's connection ends the first
        let replaced = {
            let calls = calls.clone();
            std::thread::spawn(move || calls.down(side(1), &mut Pipe(Cursor::new(vec![]), vec![])))
        };
        let written = listener.join().unwrap();
        let mut expected = Vec::new();
        write_frame(&mut expected, BINARY, b"one").unwrap();
        write_frame(&mut expected, BINARY, b"two").unwrap();
        write_frame(&mut expected, CLOSE, b"").unwrap();
        assert_eq!(written, expected);
        assert_eq!(calls.open(), 1);
        drop(replaced);
    }
}
