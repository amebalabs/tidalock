use crate::{
    capture::Capture,
    control::Control,
    frame::{HEIGHT, PITCH, WIDTH},
    wire::Session,
};
use anyhow::{Context, Result, ensure};
use std::{
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

const W: usize = 128;
const H: usize = 64;
const COLS: usize = WIDTH as usize / W;
const ROWS: usize = HEIGHT as usize / H;

// The Mac's existing Metal receiver consumes 5K TIL1. Compare whole rows
// first, then encode only changed tiles. A motion vector of zero is valid.
#[derive(Default)]
struct Encoder {
    previous: Vec<u8>,
    packet: Vec<u8>,
}
impl Encoder {
    fn encode(&mut self, pixels: &[u8]) -> &[u8] {
        let first = self.previous.is_empty();
        if first {
            self.previous.resize(pixels.len(), 0);
        }
        self.packet.clear();
        self.packet.extend([0; 4]);
        let mut tile = [0; W * H * 4];
        for row in 0..ROWS {
            let start = row * H * PITCH;
            let src = &pixels[start..start + H * PITCH];
            let old = &mut self.previous[start..start + H * PITCH];
            if !first && src == old {
                continue;
            }
            for col in 0..COLS {
                let x = col * W * 4;
                if !first
                    && (0..H).all(|i| {
                        let p = i * PITCH + x;
                        src[p..p + W * 4] == old[p..p + W * 4]
                    })
                {
                    continue;
                }
                for i in 0..H {
                    let p = i * PITCH + x;
                    tile[i * W * 4..(i + 1) * W * 4].copy_from_slice(&src[p..p + W * 4]);
                    old[p..p + W * 4].copy_from_slice(&src[p..p + W * 4]);
                }
                let compressed;
                let (size, bytes) = if tile[4..] == tile[..tile.len() - 4] {
                    (u16::MAX, &tile[..4])
                } else {
                    compressed = lz4_flex::block::compress(&tile);
                    let payload = if compressed.len() < tile.len() {
                        &compressed[..]
                    } else {
                        &tile[..]
                    };
                    (payload.len() as u16, payload)
                };
                self.packet
                    .extend(((row * COLS + col) as u16).to_le_bytes());
                self.packet.extend(size.to_le_bytes());
                self.packet.extend([0, 0, W as u8, H as u8]);
                self.packet.extend_from_slice(bytes);
            }
        }
        &self.packet
    }
}
pub fn share(session: Session) -> Result<()> {
    let Session {
        mut rx,
        mut tx,
        control,
        ..
    } = session;
    let mut capture = Capture::new()?;
    let mut input = control.then(Control::new).transpose()?;
    let (send, acks) = mpsc::sync_channel(2);
    thread::spawn(move || {
        let mut receive = || -> Result<()> {
            loop {
                let data = rx.recv(2048)?;
                match data.as_slice() {
                    [0] => send.try_send(()).context("unexpected frame ACK")?,
                    [1] | [2] => {}
                    _ => {
                        if let Some(c) = input.as_mut() {
                            c.apply(&data)?
                        }
                    }
                }
            }
        };
        if let Err(e) = receive() {
            eprintln!("Mac viewer disconnected: {e}");
        }
        rx.close();
    });
    eprintln!(
        "Sharing the active Omarchy display with the paired Mac ({}). Ctrl+C stops sharing.",
        if control { "control" } else { "view only" }
    );
    let mut encoder = Encoder::default();
    let mut outstanding = 0;
    let mut first_ack = true;
    const CHUNK: usize = 512 * 1024;
    loop {
        let start = Instant::now();
        loop {
            let ack = if outstanding >= 2 {
                acks.recv_timeout(Duration::from_secs(12))
                    .context("Mac stopped decoding")?;
                true
            } else {
                match acks.try_recv() {
                    Ok(()) => true,
                    Err(mpsc::TryRecvError::Empty) => false,
                    Err(mpsc::TryRecvError::Disconnected) => anyhow::bail!("Mac disconnected"),
                }
            };
            if !ack {
                break;
            }
            ensure!(outstanding > 0, "unsolicited ACK");
            outstanding -= 1;
            if first_ack {
                crate::report_ready();
                eprintln!("Mac acknowledged decoding the first 5120×2880 frame");
                first_ack = false;
            }
        }
        let packet = encoder.encode(capture.grab(!control)?);
        if packet.len() > 4 {
            for part in packet.chunks(CHUNK) {
                tx.send(part)?;
            }
            if packet.len().is_multiple_of(CHUNK) {
                tx.send(&[])?;
            }
            outstanding += 1;
        }
        thread::sleep(Duration::from_secs_f64(1. / 60.).saturating_sub(start.elapsed()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    #[ignore = "requires the local 5K Wayland desktop"]
    fn capture() {
        let mut c = Capture::new().unwrap();
        let mut encoder = Encoder::default();
        let mut decoder = crate::tiles::Screen::new((WIDTH, HEIGHT));
        for _ in 0..3 {
            let p = c.grab(false).unwrap();
            assert!(p.iter().any(|&b| b != 0));
            let packet = encoder.encode(p);
            decoder.decode(packet).unwrap();
            assert!(decoder.pixels == p);
        }
    }
}
