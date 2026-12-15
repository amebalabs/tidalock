use crate::{
    capture::{Capture, Image},
    control::Control,
    display::Mode,
    frame::{HEIGHT, WIDTH},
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

// Keep the original 40-column tile numbering for displays up to 5K.
#[derive(Default)]
struct Encoder {
    previous: Vec<u8>,
    packet: Vec<u8>,
}
impl Encoder {
    fn encode(&mut self, image: &Image<'_>) -> &[u8] {
        let Image {
            pixels,
            width,
            height,
            pitch,
        } = *image;
        let first = self.previous.is_empty();
        if first {
            self.previous.resize(pixels.len(), 0);
        }
        self.packet.clear();
        self.packet.extend([0; 4]);
        let mut tile = [0; W * H * 4];
        let columns = width.div_ceil(W).max(COLS);
        for y in (0..height).step_by(H) {
            let h = H.min(height - y);
            let range = y * pitch..(y + h) * pitch;
            let src = &pixels[range.clone()];
            let old = &mut self.previous[range];
            if !first && src == old {
                continue;
            }
            for x in (0..width).step_by(W) {
                let w = W.min(width - x);
                let line = |i: usize| i * pitch + x * 4..i * pitch + (x + w) * 4;
                if !first && (0..h).all(|i| src[line(i)] == old[line(i)]) {
                    continue;
                }
                let tile = &mut tile[..w * h * 4];
                for (i, dst) in tile.chunks_exact_mut(w * 4).enumerate() {
                    dst.copy_from_slice(&src[line(i)]);
                    old[line(i)].copy_from_slice(dst);
                }
                let compressed;
                let (size, bytes) = if tile[4..] == tile[..tile.len() - 4] {
                    (u16::MAX, &tile[..4])
                } else {
                    compressed = lz4_flex::block::compress(tile);
                    let payload = if compressed.len() < tile.len() {
                        &compressed[..]
                    } else {
                        &tile[..]
                    };
                    (payload.len() as u16, payload)
                };
                self.packet
                    .extend(((y / H * columns + x / W) as u16).to_le_bytes());
                self.packet.extend(size.to_le_bytes());
                self.packet.extend([0, 0, w as u8, h as u8]);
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
        display,
        max_hz,
        ..
    } = session;
    let capped = move |mut mode: Mode| {
        mode.hz = mode.hz.min(max_hz);
        mode
    };
    let display = display.map(capped);
    let mut virtual_output = display.map(Mode::configure).transpose()?.unwrap_or(false);
    let resize = std::sync::Arc::new(std::sync::Mutex::new(None));
    let pending = resize.clone();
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
                    [b'M', b'O', b'D', b'E', ..] if display.is_some() => {
                        *pending.lock().unwrap() = Some(capped(Mode::parse(&data)?));
                    }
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
    let mut requested = display;
    let mut size = None;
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
                if let Some((w, h)) = size {
                    eprintln!("Mac acknowledged decoding the first {w}×{h} frame");
                }
                first_ack = false;
            }
        }
        let next = resize.lock().unwrap().take();
        if let Some(mode) = next.filter(|m| Some(*m) != requested) {
            requested = Some(mode);
            if virtual_output {
                virtual_output = mode.configure()?;
                capture = Capture::new()?;
                size = None;
                encoder = Encoder::default();
            }
        }
        let image = capture.grab(!control)?;
        if size.is_none() {
            size = Some((image.width, image.height));
            if display.is_some() {
                let mut header = *b"SIZE0000";
                header[4..6].copy_from_slice(&(image.width as u16).to_be_bytes());
                header[6..].copy_from_slice(&(image.height as u16).to_be_bytes());
                tx.send(&header)?;
            } else {
                ensure!(
                    size == Some((WIDTH as usize, HEIGHT as usize)),
                    "Update the Mac app for non-5K sharing"
                );
            }
        }
        let packet = encoder.encode(&image);
        if packet.len() > 4 {
            for part in packet.chunks(CHUNK) {
                tx.send(part)?;
            }
            if packet.len().is_multiple_of(CHUNK) {
                tx.send(&[])?;
            }
            outstanding += 1;
        }
        let hz = requested.map_or(60, |m| m.hz);
        thread::sleep(Duration::from_secs_f64(1. / f64::from(hz)).saturating_sub(start.elapsed()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn clipped_tiles_and_padded_rows() {
        for (width, height) in [(2940, 1912), (1281, 769), (2560, 1664), (129, 65)] {
            let pitch = width * 4 + 24;
            let mut pixels = vec![0x9a; pitch * height];
            let mut encoder = Encoder::default();
            let mut decoder = crate::tiles::Screen::new((width as u32, height as u32));
            for n in 0..3 {
                pixels[(height - 1) * pitch + width * 4 - 1] = n;
                let image = Image {
                    pixels: &pixels,
                    width,
                    height,
                    pitch,
                };
                decoder.decode(encoder.encode(&image)).unwrap();
                for (i, row) in decoder.pixels.chunks_exact(width * 4).enumerate() {
                    assert_eq!(row, &pixels[i * pitch..i * pitch + width * 4]);
                }
                assert_eq!(encoder.encode(&image).len(), 4);
            }
        }
    }
    #[test]
    #[ignore = "requires the local 5K Wayland desktop"]
    fn capture() {
        let mut c = Capture::new().unwrap();
        let mut encoder = Encoder::default();
        let mut decoder = crate::tiles::Screen::new((WIDTH, HEIGHT));
        for _ in 0..3 {
            let p = c.grab(false).unwrap();
            assert!(p.pixels.iter().any(|&b| b != 0));
            let packet = encoder.encode(&p);
            decoder.decode(packet).unwrap();
            assert!(decoder.pixels == p.pixels);
        }
    }
}
