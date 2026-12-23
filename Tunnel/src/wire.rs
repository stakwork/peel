//! The two ends GotaTun hands IP packets through, and smoltcp's side of them.

use std::collections::VecDeque;
use std::{io, iter};

use gotatun::packet::{Ip, Packet, PacketBufPool};
use gotatun::tun::{IpRecv, IpSend, MtuWatcher};
use smoltcp::phy::{self, DeviceCapabilities, Medium};
use smoltcp::time::Instant;
use tokio::sync::mpsc;

/// WireGuard's usual: it fits every network, IPv6 ones included.
pub const MTU: usize = 1420;
/// Packets that may wait each way. One more is dropped, as on any network,
/// and TCP sends it again.
pub const QUEUE: usize = 1024;

/// What came out of the tunnel, on its way to us.
#[derive(Clone)]
pub struct In(pub mpsc::Sender<Vec<u8>>);

impl IpSend for In {
    async fn send(&mut self, packet: Packet<Ip>) -> io::Result<()> {
        let _ = self.0.try_send(packet.into_bytes().to_vec());
        Ok(())
    }
}

/// What we send into the tunnel.
pub struct Out(mpsc::Receiver<Vec<u8>>, MtuWatcher);

impl Out {
    pub fn new(packets: mpsc::Receiver<Vec<u8>>) -> Self {
        Self(packets, MtuWatcher::new(MTU as u16))
    }
}

impl IpRecv for Out {
    async fn recv<'a>(
        &'a mut self,
        _: &mut PacketBufPool,
    ) -> io::Result<impl Iterator<Item = Packet<Ip>> + Send + 'a> {
        loop {
            let bytes = self.0.recv().await.ok_or(io::ErrorKind::UnexpectedEof)?;
            if let Ok(packet) = Packet::from_bytes(bytes.as_slice().into()).try_into_ip() {
                return Ok(iter::once(packet));
            }
        }
    }

    fn mtu(&self) -> MtuWatcher {
        self.1.clone()
    }
}

/// smoltcp's network card: two queues.
#[derive(Default)]
pub struct Card {
    pub received: VecDeque<Vec<u8>>,
    pub to_send: VecDeque<Vec<u8>>,
}

pub struct Rx(Vec<u8>);
pub struct Tx<'a>(&'a mut VecDeque<Vec<u8>>);

impl phy::RxToken for Rx {
    fn consume<R, F: FnOnce(&[u8]) -> R>(self, f: F) -> R {
        f(&self.0)
    }
}

impl phy::TxToken for Tx<'_> {
    fn consume<R, F: FnOnce(&mut [u8]) -> R>(self, len: usize, f: F) -> R {
        let mut packet = vec![0; len];
        let result = f(&mut packet);
        self.0.push_back(packet);
        result
    }
}

impl phy::Device for Card {
    type RxToken<'a> = Rx;
    type TxToken<'a> = Tx<'a>;

    fn receive(&mut self, _: Instant) -> Option<(Rx, Tx<'_>)> {
        let packet = self.received.pop_front()?;
        Some((Rx(packet), Tx(&mut self.to_send)))
    }

    fn transmit(&mut self, _: Instant) -> Option<Tx<'_>> {
        Some(Tx(&mut self.to_send))
    }

    fn capabilities(&self) -> DeviceCapabilities {
        let mut card = DeviceCapabilities::default();
        card.medium = Medium::Ip;
        card.max_transmission_unit = MTU;
        card
    }
}
