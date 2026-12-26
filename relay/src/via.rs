//! Reaching another relay for an account holder.
//!
//! Someone with a personal relay never connects to a contact's relay
//! themselves: their own relay does it for them, so the other relay sees
//! this relay's address and not their phone's. Only requests to another
//! Kast relay's channels are passed on, with the channel's secret; what
//! goes through is as encrypted as when the phone sends it directly.
//!
//! A relay that is a Tor hidden service (an address ending in `.onion`) is
//! not reached from here: the app has Tor of its own and goes there itself,
//! which hides the phone as well as this relay would.

use std::io::{self, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::time::{Duration, Instant};

use data_encoding::BASE64URL_NOPAD;

/// How long the other relay may take to accept a connection
const CONNECT: Duration = Duration::from_secs(10);
/// How long it may take over each step of agreeing to a WebSocket, and over
/// all of them together
const AGREE: Duration = Duration::from_secs(15);

/// Another relay, as named in a request to pass on
#[derive(Debug, PartialEq)]
pub struct Origin {
    pub tls: bool,
    pub host: String,
    pub port: u16,
}

impl Origin {
    /// From the base64url form of `https://host[:port]`. Nothing but a
    /// scheme, a host and a port may be there.
    pub fn parse(encoded: &str) -> Option<Self> {
        let raw = BASE64URL_NOPAD.decode(encoded.as_bytes()).ok()?;
        let text = String::from_utf8(raw).ok()?;
        let (tls, rest) = match text.strip_prefix("https://") {
            Some(rest) => (true, rest),
            None => (false, text.strip_prefix("http://")?),
        };
        let (host, port) = match rest.rsplit_once(':') {
            // An IPv6 address in brackets has colons of its own
            Some((host, port)) if !port.contains(']') => (host, port.parse().ok()?),
            _ => (rest, if tls { 443 } else { 80 }),
        };
        let plain = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).unwrap_or(host);
        let fine = !plain.is_empty()
            && plain.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | ':'));
        fine.then(|| Self { tls, host: host.to_owned(), port })
    }

    pub fn url(&self, path: &str) -> String {
        format!("{}://{}:{}{path}", if self.tls { "https" } else { "http" }, self.host, self.port)
    }

    /// Whether the origin is a Tor hidden service, which only Tor reaches
    pub fn is_onion(&self) -> bool {
        self.host.to_ascii_lowercase().ends_with(".onion")
    }

    fn plain_host(&self) -> &str {
        self.host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).unwrap_or(&self.host)
    }

    /// The addresses to connect to. Unless `private` is allowed, an origin
    /// inside this machine or its own network is refused: an account holder
    /// must not be able to reach what only the relay's host can.
    pub fn addresses(&self, private: bool) -> io::Result<Vec<std::net::SocketAddr>> {
        let found: Vec<_> = (self.plain_host(), self.port).to_socket_addrs()?.collect();
        if found.is_empty() {
            return Err(io::Error::other("no address"));
        }
        if !private && found.iter().any(|a| is_private(a.ip())) {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "private address"));
        }
        Ok(found)
    }

    /// A connection to the origin, with TLS if it asks for it. Reading from
    /// it and writing to it give up after `AGREE`, until told otherwise.
    fn connect(&self, private: bool) -> io::Result<Far> {
        let addresses = self.addresses(private)?;
        let tcp = TcpStream::connect_timeout(&addresses[0], CONNECT)?;
        tcp.set_nodelay(true)?;
        tcp.set_read_timeout(Some(AGREE))?;
        tcp.set_write_timeout(Some(AGREE))?;
        let socket = tcp.try_clone()?;
        if !self.tls {
            return Ok(Far { stream: Box::new(tcp), socket });
        }
        let roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
        // Named, so that it does not depend on what else in the program
        // installs a provider
        #[allow(deprecated)]
        let config = rustls::ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .map_err(io::Error::other)?
        .with_root_certificates(roots)
        .with_no_client_auth();
        let name = rustls::pki_types::ServerName::try_from(self.plain_host().to_owned())
            .map_err(io::Error::other)?;
        let session =
            rustls::ClientConnection::new(Arc::new(config), name).map_err(io::Error::other)?;
        Ok(Far { stream: Box::new(rustls::StreamOwned::new(session, tcp)), socket })
    }
}

pub trait Stream: Read + Write + Send {}
impl<T: Read + Write + Send> Stream for T {}

/// A connection to another relay
pub struct Far {
    stream: Box<dyn Stream>,
    /// The connection underneath, to set its time limits
    socket: TcpStream,
}

impl Far {
    /// How long reading may wait for the other relay, and writing for it to
    /// take what is written. `None` waits for ever.
    pub fn timeouts(&self, read: Option<Duration>, write: Option<Duration>) {
        let _ = self.socket.set_read_timeout(read);
        let _ = self.socket.set_write_timeout(write);
    }

    /// Give the connection up when the other relay acknowledges nothing of
    /// what was written to it for this long
    pub fn gone_after(&self, limit: Duration) {
        crate::http::gone_after(&self.socket, limit);
    }
}

impl Read for Far {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.stream.read(buf)
    }
}

impl Write for Far {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.stream.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.stream.flush()
    }
}

/// Whether an address is one that only this machine or its own network
/// reaches, or that leads nowhere a relay can be: what an account holder
/// must not be able to reach through the relay
fn is_private(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => private_v4(v4),
        IpAddr::V6(v6) => private_v6(v6),
    }
}

fn private_v4(ip: Ipv4Addr) -> bool {
    let [a, b, c, _] = ip.octets();
    // 127.0.0.0/8; 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16; 169.254.0.0/16
    ip.is_loopback()
        || ip.is_private()
        || ip.is_link_local()
        // "This network", 0.0.0.0/8
        || a == 0
        // Carrier-grade NAT, 100.64.0.0/10
        || (a == 100 && b & 0xc0 == 64)
        // Protocol assignments, 192.0.0.0/24
        || (a == 192 && b == 0 && c == 0)
        // Documentation: 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24
        || (a == 192 && b == 0 && c == 2)
        || (a == 198 && b == 51 && c == 100)
        || (a == 203 && b == 0 && c == 113)
        // Benchmarking, 198.18.0.0/15
        || (a == 198 && b & 0xfe == 18)
        // Multicast 224.0.0.0/4, reserved 240.0.0.0/4, broadcast
        || a >= 224
}

fn private_v6(ip: Ipv6Addr) -> bool {
    let s = ip.segments();
    let o = ip.octets();
    let v4 = |at: [usize; 4]| Ipv4Addr::new(o[at[0]], o[at[1]], o[at[2]], o[at[3]]);
    // ::1, ::, and the addresses that were IPv4 ones written as IPv6, ::/96
    s[..6] == [0; 6]
        || ip.is_multicast()
        // Unique local fc00::/7 and link local fe80::/10
        || s[0] & 0xfe00 == 0xfc00
        || s[0] & 0xffc0 == 0xfe80
        // An IPv4 address in IPv6 form, ::ffff:0:0/96: judged as that address
        || ip.to_ipv4_mapped().is_some_and(private_v4)
        // NAT64, 64:ff9b::/96: leads to the IPv4 address in its last 32 bits
        || (s[..6] == [0x64, 0xff9b, 0, 0, 0, 0] && private_v4(v4([12, 13, 14, 15])))
        // NAT64 of a network's own, 64:ff9b:1::/48: the address is in the
        // last 32 bits as a rule, and after 48, 56 or 64 bits if the network
        // set it up so (RFC 6052). Refused if any of these is an address
        // that would be; in the three unusual places zeros are no address
        // (0.0.0.0/8 leads nowhere), as they are what is there as a rule.
        || (s[..3] == [0x64, 0xff9b, 1]
            && (private_v4(v4([12, 13, 14, 15]))
                || [[6, 7, 9, 10], [7, 9, 10, 11], [9, 10, 11, 12]]
                    .into_iter()
                    .any(|at| o[at[0]] != 0 && private_v4(v4(at)))))
        // 6to4, 2002::/16: leads to the IPv4 address that follows
        || (s[0] == 0x2002 && private_v4(v4([2, 3, 4, 5])))
        // Teredo, 2001::/32, and documentation, 2001:db8::/32
        || (s[0] == 0x2001 && (s[1] == 0 || s[1] == 0xdb8))
}

/// Ask the origin to take a WebSocket connection on `path`. Returns the
/// connection once the origin agreed; from then on it carries frames.
pub fn websocket(
    origin: &Origin,
    path: &str,
    authorization: &str,
    private: bool,
) -> io::Result<Far> {
    let started = Instant::now();
    let mut stream = origin.connect(private)?;
    let mut key = [0u8; 16];
    getrandom::getrandom(&mut key).map_err(|e| io::Error::other(e.to_string()))?;
    let request = format!(
        "GET {path} HTTP/1.1\r\nHost: {}:{}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
         Sec-WebSocket-Key: {}\r\nSec-WebSocket-Version: 13\r\nAuthorization: {authorization}\r\n\r\n",
        origin.host,
        origin.port,
        data_encoding::BASE64.encode(&key),
    );
    stream.write_all(request.as_bytes())?;
    stream.flush()?;
    // The answer's head, a byte at a time so that no frame is swallowed
    let mut head = Vec::new();
    let mut byte = [0u8; 1];
    while !head.ends_with(b"\r\n\r\n") {
        if head.len() > 8192 {
            return Err(io::Error::other("answer too long"));
        }
        // A byte now and then is not an answer
        if started.elapsed() > CONNECT + AGREE {
            return Err(io::ErrorKind::TimedOut.into());
        }
        stream.read_exact(&mut byte)?;
        head.push(byte[0]);
    }
    let status = String::from_utf8_lossy(&head);
    let agreed = status.split_whitespace().nth(1) == Some("101");
    if !agreed {
        let line = status.lines().next().unwrap_or("").to_owned();
        return Err(io::Error::new(io::ErrorKind::ConnectionRefused, line));
    }
    Ok(stream)
}

/// Copy what one side sends to the other until either is gone, sending on
/// each piece at once: this carries sound. It ends as well when reading or
/// writing fails, which on connections with time limits is what happens
/// when a side stalls; and a call is cut after `MAX_CALL` here too.
pub fn pipe(from: &mut impl Read, to: &mut impl Write) {
    let mut buffer = [0u8; 4096];
    let started = Instant::now();
    while started.elapsed() < crate::call::MAX_CALL {
        match from.read(&mut buffer) {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                if to.write_all(&buffer[..n]).and_then(|_| to.flush()).is_err() {
                    break;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn origin(url: &str) -> Option<Origin> {
        Origin::parse(&BASE64URL_NOPAD.encode(url.as_bytes()))
    }

    #[test]
    fn an_origin_is_a_scheme_a_host_and_a_port() {
        assert_eq!(
            origin("https://relay.example.org"),
            Some(Origin { tls: true, host: "relay.example.org".into(), port: 443 })
        );
        assert_eq!(
            origin("http://10.0.0.5:8787"),
            Some(Origin { tls: false, host: "10.0.0.5".into(), port: 8787 })
        );
        assert_eq!(origin("https://[2001:db8::1]:8443").map(|o| o.port), Some(8443));
        assert_eq!(origin("https://[2001:db8::1]").map(|o| o.port), Some(443));
        assert_eq!(origin("https://relay.example.org/path"), None);
        assert_eq!(origin("https://user@relay.example.org"), None);
        assert_eq!(origin("https://relay.example.org?x=1"), None);
        assert_eq!(origin("ftp://relay.example.org"), None);
        assert_eq!(origin("https://"), None);
        assert_eq!(Origin::parse("not base64 !"), None);
    }

    #[test]
    fn a_hidden_service_is_known_by_its_name() {
        assert!(origin("http://kastrelayabcdefgh.onion").unwrap().is_onion());
        assert!(origin("https://KASTRELAY.ONION:8787").unwrap().is_onion());
        assert!(!origin("https://onion.example.org").unwrap().is_onion());
    }

    #[test]
    fn an_origin_inside_is_refused_unless_allowed() {
        let inside = origin("http://127.0.0.1:8787").unwrap();
        assert_eq!(inside.addresses(false).unwrap_err().kind(), io::ErrorKind::PermissionDenied);
        assert!(inside.addresses(true).is_ok());
        for ip in ["10.1.2.3", "192.168.1.1", "172.16.0.1", "169.254.1.1", "100.64.0.1", "0.0.0.0"]
        {
            assert!(is_private(ip.parse().unwrap()), "{ip}");
        }
        for ip in ["::1", "fc00::1", "fe80::1", "::ffff:10.0.0.1"] {
            assert!(is_private(ip.parse().unwrap()), "{ip}");
        }
        for ip in ["8.8.8.8", "100.128.0.1", "2606:4700:4700::1111"] {
            assert!(!is_private(ip.parse().unwrap()), "{ip}");
        }
    }

    #[test]
    fn reserved_addresses_are_refused() {
        let inside = [
            // "This network"
            "0.0.0.0",
            "0.1.2.3",
            "0.255.255.255",
            // Loopback, private, link local, carrier-grade NAT
            "127.0.0.1",
            "127.255.255.254",
            "10.0.0.0",
            "172.31.255.255",
            "192.168.0.1",
            "169.254.169.254",
            "100.64.0.0",
            "100.127.255.255",
            // Protocol assignments
            "192.0.0.0",
            "192.0.0.8",
            "192.0.0.255",
            // Documentation
            "192.0.2.1",
            "198.51.100.7",
            "203.0.113.255",
            // Benchmarking
            "198.18.0.1",
            "198.19.255.255",
            // Multicast, reserved, broadcast
            "224.0.0.1",
            "239.255.255.255",
            "240.0.0.1",
            "255.255.255.254",
            "255.255.255.255",
            // IPv6: unspecified, loopback, IPv4 written as IPv6
            "::",
            "::1",
            "::10.0.0.1",
            "::8.8.8.8",
            // Multicast, unique local, link local
            "ff02::1",
            "ff0e::1",
            "fd12:3456::1",
            "febf::1",
            // An IPv4 address inside: mapped, NAT64, 6to4
            "::ffff:127.0.0.1",
            "::ffff:192.0.2.1",
            "64:ff9b::10.0.0.1",
            "64:ff9b::7f00:1",
            "64:ff9b::169.254.169.254",
            "2002:a00:1::1",
            "2002:7f00:1::",
            "2002:c0a8:101:1::5",
            "2002:e000::1",
            // NAT64 of a network's own, with the address in each place it
            // can be: after 48, 56, 64 and 96 bits (10.0.0.1), and with a
            // public address at the end to hide the one that counts
            "64:ff9b:1:a00:0:100::",
            "64:ff9b:1:a:0:1::",
            "64:ff9b:1:0:a:0:100:0",
            "64:ff9b:1::10.0.0.1",
            "64:ff9b:1:abcd::192.168.1.1",
            "64:ff9b:1:7f00:0:100:808:808",
            "64:ff9b:1:a9:fe:a9fe:808:808",
            // Teredo, documentation
            "2001::1",
            "2001:0:4136:e378:8000:63bf:3fff:fdd2",
            "2001:db8::1",
            "2001:db8:ffff::1",
        ];
        for ip in inside {
            assert!(is_private(ip.parse().unwrap()), "{ip} should be refused");
        }
        let outside = [
            "1.1.1.1",
            "8.8.8.8",
            "100.63.255.255",
            "100.128.0.1",
            "172.15.255.255",
            "172.32.0.1",
            "192.0.1.1",
            "192.0.3.1",
            "192.88.99.1",
            "198.17.255.255",
            "198.20.0.1",
            "198.51.99.1",
            "203.0.112.1",
            "223.255.255.255",
            "2606:4700:4700::1111",
            "2a01:4f8::1",
            "2001:4860:4860::8888",
            "2001:1::1",
            "2001:db9::1",
            "2003::1",
            "fbff::1",
            "fec0::1",
            // An IPv4 address inside that is a public one
            "::ffff:8.8.8.8",
            "64:ff9b::8.8.8.8",
            "64:ff9b:1::8.8.8.8",
            "64:ff9b:1:abcd::8.8.8.8",
            "2002:808:808::1",
            // Not NAT64: the prefix is longer than it looks
            "64:ff9b:2::10.0.0.1",
        ];
        for ip in outside {
            assert!(!is_private(ip.parse().unwrap()), "{ip} should be allowed");
        }
    }

    #[test]
    fn the_machines_own_network_is_reached_only_when_allowed() {
        for inside in
            ["http://127.0.0.1:1", "http://[::1]:1", "http://0.0.0.0:1", "http://10.1.2.3"]
        {
            let inside = origin(inside).unwrap();
            assert_eq!(
                inside.addresses(false).unwrap_err().kind(),
                io::ErrorKind::PermissionDenied
            );
            assert!(inside.addresses(true).is_ok());
        }
    }

    /// Reads what it was given and then fails, like a peer that stalled on a
    /// connection with a time limit; keeps what is written to it
    struct Stalling(io::Cursor<Vec<u8>>, Vec<u8>);
    impl Read for Stalling {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            match self.0.read(buf)? {
                0 => Err(io::ErrorKind::WouldBlock.into()),
                n => Ok(n),
            }
        }
    }
    impl Write for Stalling {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            self.1.write(buf)
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn a_pipe_ends_when_a_side_stalls() {
        let mut from = Stalling(io::Cursor::new(b"frames".to_vec()), vec![]);
        let mut to = Stalling(io::Cursor::new(vec![]), vec![]);
        // Returns: it would wait for ever on a side that never fails
        pipe(&mut from, &mut to);
        assert_eq!(to.1, b"frames");
    }
}
