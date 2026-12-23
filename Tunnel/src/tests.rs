//! Through a real tunnel, both ends in this process: at the far one a door
//! that sends back what it gets.

use std::net::SocketAddr;
use std::time::{Duration, Instant as Clock};

use base64::Engine;
use gotatun::device::{Device, DeviceBuilder, Peer};
use gotatun::udp::socket::UdpSocketFactory;
use gotatun::x25519::{PublicKey, StaticSecret};
use smoltcp::iface::{Config, Interface, SocketSet};
use smoltcp::socket::tcp;
use smoltcp::time::Instant;
use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tokio::time::timeout;

use crate::{Settings, Tunnel, wire};

const MAC: [u8; 32] = [7; 32];
const SERVER: [u8; 32] = [9; 32];

fn public(secret: [u8; 32]) -> PublicKey {
    PublicKey::from(&StaticSecret::from(secret))
}

fn text(key: &[u8; 32]) -> String {
    base64::engine::general_purpose::STANDARD.encode(key)
}

/// A server that lets in `mac`, with room for `most` connections at once.
async fn server(
    mac: PublicKey,
    port: u16,
    most: usize,
) -> Device<(UdpSocketFactory, wire::In, wire::Out)> {
    let (into_us, mut packets) = mpsc::channel(wire::QUEUE);
    let (to_tunnel, out_of_us) = mpsc::channel(wire::QUEUE);
    let device = DeviceBuilder::new()
        .with_default_udp()
        .with_listen_port(port)
        .with_ip_pair(wire::In(into_us), wire::Out::new(out_of_us))
        .with_private_key(StaticSecret::from(SERVER))
        .with_peer(Peer::new(mac).with_allowed_ip("10.77.0.2/32".parse().unwrap()))
        .build()
        .await
        .unwrap();
    tokio::spawn(async move {
        let mut card = wire::Card::default();
        let mut interface =
            Interface::new(Config::new(HardwareAddress::Ip), &mut card, Instant::now());
        interface.update_ip_addrs(|all| {
            all.push(IpCidr::new(IpAddress::v4(10, 77, 0, 1), 24))
                .unwrap()
        });
        let mut sockets = SocketSet::new(Vec::new());
        let new = || {
            let buffer = || tcp::SocketBuffer::new(vec![0; 64 * 1024]);
            let mut socket = tcp::Socket::new(buffer(), buffer());
            socket.listen(8080).unwrap();
            socket
        };
        let all: Vec<_> = (0..most).map(|_| sockets.add(new())).collect();
        loop {
            if let Ok(packet) = timeout(Duration::from_millis(2), packets.recv()).await {
                let Some(packet) = packet else { return };
                card.received.push_back(packet);
            }
            interface.poll(Instant::now(), &mut card, &mut sockets);
            for &one in &all {
                let socket = sockets.get_mut::<tcp::Socket>(one);
                while socket.can_recv() && socket.can_send() {
                    let room = socket.send_capacity() - socket.send_queue();
                    let bytes = socket
                        .recv(|b| {
                            let n = b.len().min(room);
                            (n, b[..n].to_vec())
                        })
                        .unwrap();
                    socket.send_slice(&bytes).unwrap();
                }
                if socket.state() == tcp::State::CloseWait && !socket.can_recv() {
                    socket.close();
                }
                if matches!(socket.state(), tcp::State::Closed | tcp::State::TimeWait) {
                    *socket = new();
                }
            }
            interface.poll(Instant::now(), &mut card, &mut sockets);
            while let Some(packet) = card.to_send.pop_front() {
                let _ = to_tunnel.try_send(packet);
            }
        }
    });
    device
}

async fn mac(endpoint: String) -> SocketAddr {
    let settings = Settings {
        private_key: text(&MAC),
        address: "10.77.0.2".parse().unwrap(),
        peer: text(public(SERVER).as_bytes()),
        endpoint,
        door: "10.77.0.1:8080".parse().unwrap(),
    };
    let tunnel = Tunnel::open(settings).await.unwrap();
    let at = SocketAddr::from(([127, 0, 0, 1], tunnel.port));
    tokio::spawn(tunnel.run());
    at
}

fn free_port() -> u16 {
    std::net::UdpSocket::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

/// Sends it all, says it is done, and gives what came back.
async fn echo(at: SocketAddr, bytes: Vec<u8>) -> Vec<u8> {
    let (mut reading, mut writing) = TcpStream::connect(at).await.unwrap().into_split();
    let sending = tokio::spawn(async move {
        writing.write_all(&bytes).await.unwrap();
        writing.shutdown().await.unwrap();
    });
    let mut back = Vec::new();
    reading.read_to_end(&mut back).await.unwrap();
    sending.await.unwrap();
    back
}

fn noise(len: usize, seed: u8) -> Vec<u8> {
    let mut x = u64::from(seed) + 1;
    (0..len)
        .map(|_| {
            x = x
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (x >> 56) as u8
        })
        .collect()
}

#[tokio::test]
async fn it_carries_every_byte_both_ways() {
    let port = free_port();
    let _server = server(public(MAC), port, 100).await;
    let at = mac(format!("127.0.0.1:{port}")).await;
    let big = noise(5_000_000, 0);
    assert!(echo(at, big.clone()).await == big);
    assert_eq!(echo(at, Vec::new()).await, b"");
    // More at once than any page asks for.
    let began = Clock::now();
    let all: Vec<_> = (1..=100)
        .map(|n| {
            tokio::spawn(async move {
                let bytes = noise(20_000, n);
                assert!(echo(at, bytes.clone()).await == bytes);
            })
        })
        .collect();
    for one in all {
        one.await.unwrap();
    }
    assert!(
        began.elapsed() < Duration::from_secs(3),
        "{:?}",
        began.elapsed()
    );
}

#[tokio::test]
async fn idle_connections_hold_nobody_up() {
    let port = free_port();
    let _server = server(public(MAC), port, 150).await;
    let at = mac(format!("127.0.0.1:{port}")).await;
    let mut idle = Vec::new();
    for _ in 0..120 {
        idle.push(TcpStream::connect(at).await.unwrap());
    }
    let one = timeout(Duration::from_secs(2), echo(at, b"hello".to_vec())).await;
    assert_eq!(one.unwrap(), b"hello");
}

/// Longer than a silent server is waited for: a slow answer, a quiet stream.
#[tokio::test]
async fn an_idle_connection_stays() {
    let port = free_port();
    let _server = server(public(MAC), port, 4).await;
    let at = mac(format!("127.0.0.1:{port}")).await;
    let mut one = TcpStream::connect(at).await.unwrap();
    let mut back = [0; 5];
    for _ in 0..2 {
        one.write_all(b"hello").await.unwrap();
        one.read_exact(&mut back).await.unwrap();
        assert_eq!(&back, b"hello");
        let quiet = timeout(Duration::from_secs(24), one.read(&mut back)).await;
        assert!(quiet.is_err(), "it was cut");
    }
}

#[tokio::test]
async fn a_server_that_does_not_know_us_says_nothing() {
    let port = free_port();
    let _server = server(public([3; 32]), port, 4).await;
    let at = mac(format!("127.0.0.1:{port}")).await;
    assert!(
        timeout(Duration::from_secs(3), echo(at, b"hello".to_vec()))
            .await
            .is_err()
    );
}

/// The server starts after us, as when a Mac wakes before its network does.
#[tokio::test]
async fn it_gets_there_once_the_server_does() {
    let port = free_port();
    let at = mac(format!("127.0.0.1:{port}")).await;
    let asked = tokio::spawn(echo(at, b"hello".to_vec()));
    tokio::time::sleep(Duration::from_secs(1)).await;
    let _server = server(public(MAC), port, 4).await;
    assert_eq!(
        timeout(Duration::from_secs(12), asked)
            .await
            .unwrap()
            .unwrap(),
        b"hello"
    );
}

#[tokio::test]
async fn bad_settings_open_nothing() {
    let good = || Settings {
        private_key: text(&MAC),
        address: "10.77.0.2".parse().unwrap(),
        peer: text(&SERVER),
        endpoint: "127.0.0.1:9".into(),
        door: "10.77.0.1:8080".parse().unwrap(),
    };
    for bad in [
        Settings {
            private_key: "short".into(),
            ..good()
        },
        Settings {
            peer: String::new(),
            ..good()
        },
    ] {
        let said = Tunnel::open(bad).await.err().unwrap().to_string();
        assert_eq!(said, "not a WireGuard key");
    }
}
