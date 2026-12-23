//! The relay as a Tor hidden service, with a Tor of its own.
//!
//! With `--onion` the relay joins the Tor network by itself (Arti, the Tor
//! Project's Tor in Rust, is built in) and publishes a hidden service whose
//! port 80 leads to the port the relay listens on. Its address ends in
//! `.onion`; the key behind it is kept under the data directory, so the
//! address stays the same from one start to the next. Nothing else on the
//! machine is needed: no Tor to install, no domain name, no certificate and
//! no port to open.
//!
//! This hides nothing about where the relay is: its Veilid node talks to
//! that network directly. What the hidden service gives is a way in.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::time::Duration;

use arti_client::config::TorClientConfigBuilder;
use arti_client::TorClient;
use futures::StreamExt;
use safelog::DisplayRedacted;
use tor_hsrproxy::config::{
    Encapsulation, ProxyAction, ProxyConfigBuilder, ProxyPattern, ProxyRule, TargetAddr,
};
use tor_hsrproxy::OnionServiceReverseProxy;
use tor_hsservice::config::OnionServiceConfigBuilder;
use tor_hsservice::status::State;
use tor_hsservice::HsNickname;

/// The port of the hidden service: what `http://….onion` means without one
const PORT: u16 = 80;

/// The name its keys are kept under
const NICKNAME: &str = "kast-relay";

/// How long to wait before trying to join Tor again
const AGAIN: Duration = Duration::from_secs(60);

/// Where a connection from Tor is sent: the address the relay listens on,
/// or this machine itself when it listens on every address
pub fn target(listening: SocketAddr) -> SocketAddr {
    let ip = match listening.ip() {
        IpAddr::V4(ip) if ip.is_unspecified() => IpAddr::V4(Ipv4Addr::LOCALHOST),
        IpAddr::V6(ip) if ip.is_unspecified() => IpAddr::V6(Ipv6Addr::LOCALHOST),
        ip => ip,
    };
    SocketAddr::new(ip, listening.port())
}

/// Start the hidden service on threads of its own. The relay goes on
/// without it when Tor cannot be reached, and it is tried again.
pub fn start(dir: &Path, listening: SocketAddr) -> Result<(), String> {
    let dir = dir.to_path_buf();
    let to = target(listening);
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("tor")
        .enable_all()
        .build()
        .map_err(|e| format!("cannot start Tor: {e}"))?;
    std::thread::Builder::new()
        .name("tor".into())
        .spawn(move || {
            rt.block_on(async move {
                loop {
                    if let Err(e) = serve(&dir, to).await {
                        eprintln!("hidden service: {e}; trying again in a minute");
                    }
                    tokio::time::sleep(AGAIN).await;
                }
            });
        })
        .map_err(|e| format!("cannot start Tor: {e}"))?;
    Ok(())
}

/// Join Tor, publish the service and pass its connections on, until it
/// stops
async fn serve(dir: &PathBuf, to: SocketAddr) -> Result<(), String> {
    let config = TorClientConfigBuilder::from_directories(dir.join("state"), dir.join("cache"))
        .build()
        .map_err(|e| format!("Tor's settings: {e}"))?;
    let client = TorClient::builder()
        .config(config)
        .create_unbootstrapped()
        .map_err(|e| format!("cannot start Tor: {e}"))?;
    println!("joining the Tor network...");
    client.bootstrap().await.map_err(|e| format!("cannot join the Tor network: {e}"))?;

    let nickname: HsNickname = NICKNAME.parse().map_err(|e| format!("{e}"))?;
    let service = OnionServiceConfigBuilder::default()
        .nickname(nickname.clone())
        .build()
        .map_err(|e| format!("the service's settings: {e}"))?;
    let (running, requests) = client
        .launch_onion_service(service)
        .map_err(|e| format!("cannot start the service: {e}"))?
        .ok_or("the service is turned off")?;
    let address = running.onion_address().ok_or("the service has no address")?;
    println!(
        "hidden service: http://{} (being announced; this takes a minute or two)",
        address.display_unredacted()
    );

    let mut proxy = ProxyConfigBuilder::default();
    proxy.proxy_ports().push(ProxyRule::new(
        ProxyPattern::one_port(PORT).map_err(|e| format!("{e}"))?,
        ProxyAction::Forward(Encapsulation::Simple, TargetAddr::Inet(to)),
    ));
    let proxy = OnionServiceReverseProxy::new(
        proxy.build().map_err(|e| format!("the service's settings: {e}"))?,
    );

    // Say when it can be reached, and when that changes
    let mut events = running.status_events();
    tokio::spawn(async move {
        let mut reachable = false;
        while let Some(status) = events.next().await {
            let now = matches!(status.state(), State::Running | State::DegradedReachable);
            if now != reachable {
                reachable = now;
                if now {
                    println!("hidden service: reachable through Tor");
                } else {
                    println!("hidden service: not reachable ({:?})", status.state());
                }
            }
        }
    });

    proxy
        .handle_requests(client.runtime().clone(), nickname, requests)
        .await
        .map_err(|e| format!("{e}"))?;
    // Held until here: dropping it ends the service
    drop(running);
    Err("the service stopped".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_relay_listening_everywhere_is_reached_on_this_machine() {
        let to = |s: &str| target(s.parse().unwrap()).to_string();
        assert_eq!(to("0.0.0.0:8787"), "127.0.0.1:8787");
        assert_eq!(to("[::]:9000"), "[::1]:9000");
        assert_eq!(to("127.0.0.1:8787"), "127.0.0.1:8787");
        assert_eq!(to("192.168.1.20:8787"), "192.168.1.20:8787");
    }
}
