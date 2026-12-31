use crate::{
    capture::{Capture, Damage, Image},
    control::Control,
    display::Mode,
    frame::{HEIGHT, WIDTH},
    wire::Session,
};
use anyhow::{Context, Result, ensure};
use lz4_flex::block::{CompressTable, compress_into_with_table, get_maximum_output_size};
use std::{
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

const W: usize = 128;
const H: usize = 64;
const COLS: usize = WIDTH as usize / W;

// Capture returns this often on a static desktop, so that ACKs, resize
// requests and disconnects are still handled.
const IDLE: Duration = Duration::from_millis(50);

// Tiles touched by damage, one word per tile row. Displays have at most 64
// columns and 128 rows.
fn mask(damage: Option<&[Damage]>) -> [u64; 128] {
    let Some(damage) = damage else {
        return [u64::MAX; 128];
    };
    let mut rows = [0; 128];
    for d in damage {
        let first = d.x as usize / W;
        let last = (d.x + d.width - 1) as usize / W;
        let bits = (u64::MAX >> (63 - (last - first))) << first;
        for row in &mut rows[d.y as usize / H..=(d.y + d.height - 1) as usize / H] {
            *row |= bits;
        }
    }
    rows
}

// Keep the original 40-column tile numbering for displays up to 5K.
pub struct Encoder {
    previous: Vec<u8>,
    packet: Vec<u8>,
    tile: Box<[u8; W * H * 4]>,
    compressed: Vec<u8>,
    table: CompressTable,
}
impl Default for Encoder {
    fn default() -> Self {
        Self {
            previous: Vec::new(),
            packet: Vec::new(),
            tile: Box::new([0; W * H * 4]),
            compressed: vec![0; get_maximum_output_size(W * H * 4)],
            table: CompressTable::small(),
        }
    }
}
impl Encoder {
    pub fn encode(&mut self, image: &Image<'_>) -> &[u8] {
        let Image {
            pixels,
            width,
            height,
            pitch,
            damage,
        } = *image;
        let first = self.previous.is_empty();
        if first {
            self.previous.resize(pixels.len(), 0);
        }
        self.packet.clear();
        self.packet.extend([0; 4]);
        let mask = mask(damage.filter(|_| !first));
        let columns = width.div_ceil(W).max(COLS);
        let all = u64::MAX >> (64 - width.div_ceil(W));
        for y in (0..height).step_by(H) {
            let dirty = mask[y / H] & all;
            if dirty == 0 {
                continue;
            }
            let h = H.min(height - y);
            let range = y * pitch..(y + h) * pitch;
            let src = &pixels[range.clone()];
            let old = &mut self.previous[range];
            if !first && dirty == all && src == old {
                continue;
            }
            for x in (0..width).step_by(W) {
                if dirty & (1 << (x / W)) == 0 {
                    continue;
                }
                let w = W.min(width - x);
                let line = |i: usize| i * pitch + x * 4..i * pitch + (x + w) * 4;
                if !first && (0..h).all(|i| src[line(i)] == old[line(i)]) {
                    continue;
                }
                let tile = &mut self.tile[..w * h * 4];
                for (i, dst) in tile.chunks_exact_mut(w * 4).enumerate() {
                    dst.copy_from_slice(&src[line(i)]);
                    old[line(i)].copy_from_slice(dst);
                }
                let (size, bytes) = if tile[4..] == tile[..tile.len() - 4] {
                    (u16::MAX, &tile[..4])
                } else {
                    let n = compress_into_with_table(tile, &mut self.compressed, &mut self.table)
                        .expect("sized for the largest tile");
                    let payload = if n < tile.len() {
                        &self.compressed[..n]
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

// Space requests on a fixed grid. Late wakeups would otherwise add up and
// periodically skip a display refresh.
pub struct Pacer(pub Instant);
impl Pacer {
    pub fn next(&mut self, now: Instant, interval: Duration) -> Duration {
        self.0 = (self.0 + interval).max(now);
        self.0 - now
    }
}

pub fn share(session: Session) -> Result<()> {
    let Session {
        mut rx,
        mut tx,
        control,
        display,
        max_hz,
        peer,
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
    // Cosmetic and Hyprland-only. Control still works with a second cursor.
    let _cursor = control
        .then(crate::display::HiddenCursor::new)
        .transpose()
        .unwrap_or_else(|e| {
            eprintln!("Could not hide the Omarchy cursor: {e}");
            None
        });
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
    if control {
        crate::share::start(peer.clone());
    }
    crate::audio::start(peer, control);
    let mut encoder = Encoder::default();
    let mut requested = display;
    let mut size = None;
    let mut outstanding = 0;
    let mut first_ack = true;
    let mut pacer = Pacer(Instant::now());
    const CHUNK: usize = 512 * 1024;
    loop {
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
        let Some(image) = capture.grab(!control, IDLE)? else {
            continue;
        };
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
        thread::sleep(pacer.next(Instant::now(), Duration::from_secs(1) / u32::from(hz)));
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
                    damage: None,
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
    fn reused_compressor_matches_a_fresh_one() {
        let (width, height, pitch) = (300, 130, 1200);
        let mut encoder = Encoder::default();
        let mut pixels = vec![0u8; pitch * height];
        for n in 0..4u32 {
            // Alternate repetitive and incompressible content.
            let mut seed = n + 1;
            for (i, p) in pixels.iter_mut().enumerate() {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                *p = if n % 2 == 0 {
                    (i / 7) as u8 ^ n as u8
                } else {
                    (seed >> 24) as u8
                };
            }
            let mut packet = encoder.encode(&Image {
                pixels: &pixels,
                width,
                height,
                pitch,
                damage: None,
            });
            packet = &packet[4..];
            let mut tiles = 0;
            while let [a, b, c, d, 0, 0, w, h, rest @ ..] = packet {
                let id = u16::from_le_bytes([*a, *b]) as usize;
                let size = u16::from_le_bytes([*c, *d]) as usize;
                let (x, y) = (id % COLS * W * 4, id / COLS * H);
                let tile: Vec<u8> = (y..y + *h as usize)
                    .flat_map(|y| &pixels[y * pitch + x..][..*w as usize * 4])
                    .copied()
                    .collect();
                let mut expected = lz4_flex::block::compress(&tile);
                if expected.len() >= tile.len() {
                    expected = tile;
                }
                assert_eq!(&rest[..size], expected);
                packet = &rest[size..];
                tiles += 1;
            }
            assert!(packet.is_empty());
            assert_eq!(tiles, 9);
        }
    }
    #[test]
    fn damage_limits_tiles_and_a_full_scan_repairs_the_rest() {
        let (width, height) = (8192, 4096);
        let pitch = width * 4;
        let mut pixels = vec![1; pitch * height];
        let mut encoder = Encoder::default();
        let ids = |packet: &[u8]| -> Vec<_> {
            packet[4..]
                .as_chunks::<12>()
                .0
                .iter()
                .map(|r| u16::from_le_bytes([r[0], r[1]]))
                .collect()
        };
        let damage = |x, y, width, height| Damage {
            x,
            y,
            width,
            height,
        };
        let run = |encoder: &mut Encoder, pixels: &[u8], damage: Option<&[Damage]>| {
            ids(encoder.encode(&Image {
                pixels,
                width,
                height,
                pitch,
                damage,
            }))
        };
        // The first frame ignores damage.
        let corner = [damage(8191, 4095, 1, 1)];
        assert_eq!(run(&mut encoder, &pixels, Some(&corner)).len(), 4096);
        pixels.fill(2);
        assert_eq!(run(&mut encoder, &pixels, Some(&corner)), [4095]);
        // Tile edges are exclusive.
        let edges = [damage(127, 63, 2, 2), damage(256, 0, 128, 64)];
        assert_eq!(run(&mut encoder, &pixels, Some(&edges)), [0, 1, 2, 64, 65]);
        let row = [damage(0, 128, 8192, 64)];
        assert_eq!(run(&mut encoder, &pixels, Some(&row)).len(), 64);
        assert_eq!(run(&mut encoder, &pixels, None).len(), 4096 - 70);
        assert!(run(&mut encoder, &pixels, None).is_empty());
    }
    #[test]
    fn pacing_does_not_drift_or_burst() {
        let ms = Duration::from_millis;
        let start = Instant::now();
        let mut pacer = Pacer(start);
        assert_eq!(pacer.next(start + ms(4), ms(10)), ms(6));
        // A late wakeup shortens the next wait.
        assert_eq!(pacer.next(start + ms(13), ms(10)), ms(7));
        // After an idle period the next request is immediate, without catching up.
        assert_eq!(pacer.next(start + ms(500), ms(10)), ms(0));
        assert_eq!(pacer.next(start + ms(502), ms(10)), ms(8));
    }
    #[test]
    #[ignore = "requires the local 5K Wayland desktop"]
    fn capture() {
        let mut c = Capture::new().unwrap();
        let mut encoder = Encoder::default();
        let mut decoder = crate::tiles::Screen::new((WIDTH, HEIGHT));
        for _ in 0..3 {
            let p = loop {
                if let Some(p) = c.grab(false, IDLE).unwrap() {
                    break p;
                }
            };
            assert!(p.pixels.iter().any(|&b| b != 0));
            let packet = encoder.encode(&p);
            decoder.decode(packet).unwrap();
            assert!(decoder.pixels == p.pixels);
        }
    }
}
