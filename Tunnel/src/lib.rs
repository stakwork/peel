//! A WireGuard tunnel that ends in this process. Whoever connects to its port
//! on 127.0.0.1 reaches the one address behind the tunnel, and that is all it
//! does: no network interface, no route, no rights, nothing for a VPN to clash
//! with.
//!
//! ```text
//! 127.0.0.1:port ── a task each ── stack (smoltcp) ── GotaTun ── UDP ── server
//! ```

mod stack;
mod wire;

use std::net::{SocketAddr, SocketAddrV4};
use std::time::Duration;

use anyhow::{Context, Result};
use base64::Engine;
use gotatun::device::{Device, DeviceBuilder, Peer};
use gotatun::udp::socket::UdpSocketFactory;
use gotatun::x25519::{PublicKey, StaticSecret};
use serde::Deserialize;
use tokio::net::TcpListener;
use tokio::sync::mpsc;

/// What a server's `mac add` said, and this Mac's own key.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Settings {
    /// This Mac's WireGuard key, base64.
    pub private_key: String,
    /// This Mac's address in the tunnel.
    pub address: std::net::Ipv4Addr,
    /// The server's public key, base64.
    pub peer: String,
    /// Where the server is: `host:port`.
    pub endpoint: String,
    /// What to reach behind it.
    pub door: SocketAddrV4,
}

/// How often a server's name is looked up again, for one whose address moved.
const LOOK_UP: Duration = Duration::from_secs(120);

pub struct Tunnel {
    pub port: u16,
    listener: TcpListener,
    stack: stack::Stack,
    device: Device<(UdpSocketFactory, wire::In, wire::Out)>,
    peer: PublicKey,
    endpoint: String,
    at: Option<SocketAddr>,
}

fn key(text: &str) -> Result<[u8; 32]> {
    let bytes = base64::engine::general_purpose::STANDARD.decode(text.trim());
    bytes
        .ok()
        .and_then(|b| b.try_into().ok())
        .context("not a WireGuard key")
}

async fn look_up(endpoint: &str) -> Option<SocketAddr> {
    let all: Vec<_> = tokio::net::lookup_host(endpoint).await.ok()?.collect();
    // A server's Docker often publishes IPv4 alone.
    all.iter().find(|a| a.is_ipv4()).or(all.first()).copied()
}

impl Tunnel {
    pub async fn open(settings: Settings) -> Result<Self> {
        let peer = PublicKey::from(key(&settings.peer)?);
        let own = StaticSecret::from(key(&settings.private_key)?);
        // Offline now is no reason to stop: it is looked up again.
        let at = look_up(&settings.endpoint).await;
        let (into_us, from_tunnel) = mpsc::channel(wire::QUEUE);
        let (to_tunnel, out_of_us) = mpsc::channel(wire::QUEUE);
        let mut entry =
            Peer::new(peer).with_allowed_ip(format!("{}/32", settings.door.ip()).parse()?);
        entry.endpoint = at;
        let device = DeviceBuilder::new()
            .with_default_udp()
            .with_ip_pair(wire::In(into_us), wire::Out::new(out_of_us))
            .with_private_key(own)
            .with_peer(entry)
            .build()
            .await
            .map_err(|e| anyhow::anyhow!("the tunnel did not open: {e}"))?;
        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        Ok(Self {
            port: listener.local_addr()?.port(),
            listener,
            stack: stack::Stack::new(settings.address, settings.door, from_tunnel, to_tunnel)?,
            device,
            peer,
            endpoint: settings.endpoint,
            at,
        })
    }

    pub async fn run(self) -> Result<()> {
        let Self {
            listener,
            stack,
            device,
            peer,
            endpoint,
            mut at,
            ..
        } = self;
        let follow = async {
            loop {
                // Often until there is an address at all.
                let wait = if at.is_some() {
                    LOOK_UP
                } else {
                    Duration::from_secs(5)
                };
                tokio::time::sleep(wait).await;
                let found = look_up(&endpoint).await;
                if found.is_some() && found != at {
                    at = found;
                    let moved = device.write(async |d| {
                        d.modify_peer(&peer, |p| p.set_endpoint(found)).await;
                    });
                    let _ = moved.await;
                }
            }
        };
        tokio::select! {
            done = stack.run(listener) => done,
            () = follow => Ok(()),
        }
    }
}

#[cfg(test)]
mod tests;
