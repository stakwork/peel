//! TCP inside the tunnel. One loop owns it all; each connection on 127.0.0.1
//! has two tasks that only move bytes, a few pieces at a time, so a slow
//! reader slows the server down and never fills our memory.

use std::net::{Ipv4Addr, SocketAddrV4};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result};
use smoltcp::iface::{Config, Interface, SocketHandle, SocketSet};
use smoltcp::socket::tcp;
use smoltcp::time::Instant;
use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc::error::{TryRecvError, TrySendError};
use tokio::sync::{Notify, mpsc};

use crate::wire::Card;

/// Clients keep idle ones for a while (Node 4 s), so this is well above what is
/// ever busy at once. The next waits for one to end. Below the 256 files a
/// program started by an app may have open.
const MOST: usize = 200;
const BUFFER: usize = 64 * 1024;
const PIECE: usize = 16 * 1024;
/// With no answer for this long, a connection is given up.
const SILENCE: smoltcp::time::Duration = smoltcp::time::Duration::from_secs(20);
/// An idle one is asked this often whether the server is still there. Without
/// it, `SILENCE` ends those too.
const ASK: smoltcp::time::Duration = smoltcp::time::Duration::from_secs(6);

struct Connection {
    socket: SocketHandle,
    /// From the local side. Closed: it has said everything.
    from: mpsc::Receiver<Vec<u8>>,
    left: Vec<u8>,
    /// To the local side. `None`: the server has said everything.
    to: Option<mpsc::Sender<Vec<u8>>>,
}

pub struct Stack {
    card: Card,
    interface: Interface,
    door: SocketAddrV4,
    from_tunnel: mpsc::Receiver<Vec<u8>>,
    to_tunnel: mpsc::Sender<Vec<u8>>,
}

impl Stack {
    pub fn new(
        address: Ipv4Addr,
        door: SocketAddrV4,
        from_tunnel: mpsc::Receiver<Vec<u8>>,
        to_tunnel: mpsc::Sender<Vec<u8>>,
    ) -> Result<Self> {
        let mut card = Card::default();
        let mut config = Config::new(HardwareAddress::Ip);
        config.random_seed = std::hash::BuildHasher::hash_one(&std::hash::RandomState::new(), 0);
        let mut interface = Interface::new(config, &mut card, Instant::now());
        interface.update_ip_addrs(|all| {
            let _ = all.push(IpCidr::new(IpAddress::Ipv4(address), 32));
        });
        interface
            .routes_mut()
            .add_default_ipv4_route(*door.ip())
            .ok()
            .context("no route")?;
        Ok(Self {
            card,
            interface,
            door,
            from_tunnel,
            to_tunnel,
        })
    }

    pub async fn run(mut self, listener: TcpListener) -> Result<()> {
        let mut sockets = SocketSet::new(Vec::new());
        let mut connections: Vec<Connection> = Vec::new();
        let moved = Arc::new(Notify::new());
        let mut port = 49152;
        loop {
            let wait = self.interface.poll_delay(Instant::now(), &sockets);
            let wait = wait.map_or(Duration::from_secs(3600), Duration::from);
            tokio::select! {
                packet = self.from_tunnel.recv() => {
                    self.card.received.push_back(packet.context("the tunnel closed")?);
                    while let Ok(packet) = self.from_tunnel.try_recv() {
                        self.card.received.push_back(packet);
                    }
                }
                accepted = listener.accept(), if connections.len() < MOST => {
                    // Such as one that went away before it was taken.
                    let Ok((local, _)) = accepted else { continue };
                    port = if port == u16::MAX { 49152 } else { port + 1 };
                    let buffer = || tcp::SocketBuffer::new(vec![0; BUFFER]);
                    let mut socket = tcp::Socket::new(buffer(), buffer());
                    socket.set_timeout(Some(SILENCE));
                    socket.set_keep_alive(Some(ASK));
                    socket.set_nagle_enabled(false);
                    let to = (IpAddress::Ipv4(*self.door.ip()), self.door.port());
                    socket.connect(self.interface.context(), to, port)?;
                    let (from, to) = carry(local, moved.clone());
                    connections.push(Connection { socket: sockets.add(socket), from, left: Vec::new(), to: Some(to) });
                }
                () = moved.notified() => {}
                () = tokio::time::sleep(wait) => {}
            }
            self.interface
                .poll(Instant::now(), &mut self.card, &mut sockets);
            connections.retain_mut(|c| {
                let going = c.step(sockets.get_mut(c.socket));
                if !going {
                    // What it has to say last, a reset among it, then it goes.
                    self.interface
                        .poll(Instant::now(), &mut self.card, &mut sockets);
                    sockets.remove(c.socket);
                }
                going
            });
            self.interface
                .poll(Instant::now(), &mut self.card, &mut sockets);
            while let Some(packet) = self.card.to_send.pop_front() {
                let _ = self.to_tunnel.try_send(packet);
            }
        }
    }
}

impl Connection {
    /// Moves what can be moved. `false`: it is over.
    fn step(&mut self, socket: &mut tcp::Socket) -> bool {
        while socket.can_send() {
            if self.left.is_empty() {
                match self.from.try_recv() {
                    Ok(piece) => self.left = piece,
                    Err(TryRecvError::Empty) => break,
                    Err(TryRecvError::Disconnected) => {
                        socket.close();
                        break;
                    }
                }
            }
            let sent = socket.send_slice(&self.left).unwrap_or(0);
            self.left.drain(..sent);
        }
        while let Some(to) = &self.to {
            if !socket.can_recv() {
                break;
            }
            match to.try_reserve() {
                Ok(room) => {
                    let taken = socket.recv(|bytes| {
                        let n = bytes.len().min(PIECE);
                        (n, bytes[..n].to_vec())
                    });
                    room.send(taken.unwrap_or_default());
                }
                Err(TrySendError::Full(())) => return true,
                // The local side went away with some left to read.
                Err(TrySendError::Closed(())) => {
                    socket.abort();
                    return false;
                }
            }
        }
        let started = !matches!(socket.state(), tcp::State::SynSent);
        if started && !socket.may_recv() && !socket.can_recv() {
            self.to = None;
        }
        // The server's end of it is done, and so is ours.
        !matches!(socket.state(), tcp::State::Closed | tcp::State::TimeWait)
    }
}

/// The two tasks of a local connection.
fn carry(local: TcpStream, moved: Arc<Notify>) -> (mpsc::Receiver<Vec<u8>>, mpsc::Sender<Vec<u8>>) {
    let _ = local.set_nodelay(true);
    let (mut reading, mut writing) = local.into_split();
    let (to_stack, from_local) = mpsc::channel(4);
    let (to_local, mut from_stack) = mpsc::channel::<Vec<u8>>(4);
    let told = moved.clone();
    tokio::spawn(async move {
        let mut piece = vec![0; PIECE];
        while let Ok(n @ 1..) = reading.read(&mut piece).await {
            if to_stack.send(piece[..n].to_vec()).await.is_err() {
                return;
            }
            told.notify_one();
        }
        drop(to_stack);
        told.notify_one();
    });
    tokio::spawn(async move {
        while let Some(piece) = from_stack.recv().await {
            // Room for one more.
            moved.notify_one();
            if writing.write_all(&piece).await.is_err() {
                break;
            }
        }
        let _ = writing.shutdown().await;
        drop(from_stack);
        moved.notify_one();
    });
    (from_local, to_local)
}
