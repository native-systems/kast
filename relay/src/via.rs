//! Reaching another relay for an account holder.
//!
//! Someone with a personal relay never connects to a contact's relay
//! themselves: their own relay does it for them, so the other relay sees
//! this relay's address and not their phone's. Only requests to another
//! Kast relay's channels are passed on, with the channel's secret; what
//! goes through is as encrypted as when the phone sends it directly.
//!
//! A relay that is a Tor hidden service (an address ending in `.onion`) is
//! reached through a Tor client on this machine, if the relay was told of
//! one with `--tor`.

use std::io::{self, Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::time::Duration;

use data_encoding::BASE64URL_NOPAD;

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

    /// A connection to the origin, with TLS if it asks for it. A hidden
    /// service is reached through `tor`, the SOCKS port of a Tor client,
    /// which is given the name: it is never looked up here.
    pub fn connect(&self, private: bool, tor: Option<SocketAddr>) -> io::Result<Box<dyn Stream>> {
        let tcp = if self.is_onion() {
            let tor = tor.ok_or_else(no_tor)?;
            socks::Socks5Stream::connect(tor, (self.host.as_str(), self.port))?.into_inner()
        } else {
            let addresses = self.addresses(private)?;
            TcpStream::connect_timeout(&addresses[0], Duration::from_secs(10))?
        };
        tcp.set_nodelay(true)?;
        if !self.tls {
            return Ok(Box::new(tcp));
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
        Ok(Box::new(rustls::StreamOwned::new(session, tcp)))
    }
}

/// What is answered for a hidden service when the relay has no Tor
pub fn no_tor() -> io::Error {
    io::Error::new(io::ErrorKind::Unsupported, "this relay was not started with --tor")
}

pub trait Stream: Read + Write + Send {}
impl<T: Read + Write + Send> Stream for T {}

fn is_private(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || v4.is_unspecified()
                || v4.is_broadcast()
                // Carrier-grade NAT, 100.64.0.0/10
                || (v4.octets()[0] == 100 && v4.octets()[1] & 0xc0 == 64)
        }
        IpAddr::V6(v6) => {
            v6.is_loopback()
                || v6.is_unspecified()
                // Unique local fc00::/7 and link local fe80::/10
                || v6.segments()[0] & 0xfe00 == 0xfc00
                || v6.segments()[0] & 0xffc0 == 0xfe80
                || v6.to_ipv4_mapped().is_some_and(|v4| is_private(IpAddr::V4(v4)))
        }
    }
}

/// Ask the origin to take a WebSocket connection on `path`. Returns the
/// connection once the origin agreed; from then on it carries frames.
pub fn websocket(
    origin: &Origin,
    path: &str,
    authorization: &str,
    private: bool,
    tor: Option<SocketAddr>,
) -> io::Result<Box<dyn Stream>> {
    let mut stream = origin.connect(private, tor)?;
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
/// each piece at once: this carries sound.
pub fn pipe(from: &mut impl Read, to: &mut impl Write) {
    let mut buffer = [0u8; 4096];
    loop {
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
    fn a_hidden_service_is_reached_through_tor_or_not_at_all() {
        let onion = origin("http://kastrelayabcdefgh.onion").unwrap();
        assert!(onion.is_onion());
        assert_eq!(onion.port, 80);
        assert!(!origin("https://onion.example.org").unwrap().is_onion());
        // Never looked up here, and refused without Tor
        let refused = onion.connect(true, None).err().unwrap();
        assert_eq!(refused.kind(), io::ErrorKind::Unsupported);
    }

    #[test]
    fn tor_is_given_the_name_of_a_hidden_service() {
        // Stands in for Tor: answers the greeting, notes what is asked
        // for, and then is the service itself
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let tor = listener.local_addr().unwrap();
        let served = std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let mut hello = [0u8; 3];
            s.read_exact(&mut hello).unwrap();
            s.write_all(&[5, 0]).unwrap();
            let mut head = [0u8; 5];
            s.read_exact(&mut head).unwrap();
            let mut name = vec![0u8; head[4] as usize + 2];
            s.read_exact(&mut name).unwrap();
            s.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
            let mut request = [0u8; 4];
            s.read_exact(&mut request).unwrap();
            s.write_all(b"pong").unwrap();
            (head[3], String::from_utf8_lossy(&name[..name.len() - 2]).into_owned(), request)
        });
        let onion = origin("http://kastrelayabcdefgh.onion:8787").unwrap();
        let mut stream = onion.connect(false, Some(tor)).unwrap();
        stream.write_all(b"ping").unwrap();
        let mut answer = [0u8; 4];
        stream.read_exact(&mut answer).unwrap();
        assert_eq!(&answer, b"pong");
        let (kind, name, request) = served.join().unwrap();
        // 3: a name, not an address
        assert_eq!(kind, 3);
        assert_eq!(name, "kastrelayabcdefgh.onion");
        assert_eq!(&request, b"ping");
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
        for ip in ["8.8.8.8", "100.128.0.1", "2001:db8::1"] {
            assert!(!is_private(ip.parse().unwrap()), "{ip}");
        }
    }
}
