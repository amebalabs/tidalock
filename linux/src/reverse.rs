use crate::{
    capture::{Capture, Damage, Image},
    control::Control,
    display::Mode,
    frame::{HEIGHT, WIDTH},
    wire::Session,
};
use anyhow::{Context, Result, ensure};
use lz4_flex::block::{CompressTable, compress_into_with_table, get_maximum_output_size};
use rayon::prelude::*;
use std::{
    sync::{Arc, Condvar, Mutex, mpsc},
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

// TIL1 already supports a translation from the previous complete frame.
// Vote on a few changed, textured spans. This is only a hint: every byte
// of a proposed copy is checked before any worker updates the reference.
fn scroll(image: &Image<'_>, previous: &[u8], dirty: &[u64], work: u32) -> i16 {
    const LIMIT: usize = 256;
    const SPAN: usize = 32;
    let pitch = image.pitch;
    if image.width * 4 < SPAN {
        return 0;
    }
    let mut votes = [0u8; 2 * LIMIT + 1];
    let mut probes = 0;
    // Sample the dirty tiles, not the screen. Scrolling one terminal on a
    // large desktop should get as many chances as scrolling a full window.
    let columns = image.width.div_ceil(W);
    let tiles = dirty.iter().enumerate().flat_map(|(row, &bits)| {
        (0..columns)
            .filter(move |col| bits & (1u64 << col) != 0)
            .map(move |col| (row, col))
    });
    // Visit spatially separated samples first. Probing the top edge alone
    // would miss downward scrolling, where those pixels are all new.
    let mut samples = tiles.step_by(work.div_ceil(128) as usize);
    let points: [_; 128] = std::array::from_fn(|_| samples.next());
    for i in 0..128 {
        let Some((row, col)) = points[i * 53 % 128] else {
            continue;
        };
        let y = (row * H + i * 29 % H).min(image.height - 1);
        let x = (col * W + i * 37 % (W - SPAN / 4 + 1)).min(image.width - SPAN / 4) * 4;
        let line = |y| y * pitch + x..y * pitch + x + SPAN;
        let sample = &image.pixels[line(y)];
        if sample == &previous[line(y)] || sample[4..] == sample[..SPAN - 4] {
            continue;
        }
        for distance in 1..=LIMIT {
            let found = [y.wrapping_sub(distance), y + distance]
                .into_iter()
                .find(|&other| other < image.height && sample == &previous[line(other)]);
            if let Some(other) = found {
                let count = &mut votes[LIMIT + other - y];
                *count += 1;
                if *count >= 3 {
                    return other as i16 - y as i16;
                }
                break;
            }
        }
        probes += 1;
        if probes == 12 {
            break;
        }
    }
    0
}

fn workers() -> Option<rayon::ThreadPool> {
    let threads = thread::available_parallelism().ok()?.get().min(6);
    if threads == 1 {
        return None;
    }
    rayon::ThreadPoolBuilder::new()
        .num_threads(threads)
        .build()
        .ok()
}

// Each row owns its scratch space and updates a disjoint strip of the
// reference. Joining in row order keeps the wire image deterministic.
#[derive(Default)]
pub struct Encoder {
    // Falling back from DMA-BUF can change stride and channel order at
    // the same resolution. Never reuse a reference in another layout.
    layout: Option<(usize, usize, usize, bool)>,
    previous: Vec<u8>,
    packet: Vec<u8>,
    rows: Vec<Row>,
    pool: std::sync::OnceLock<Option<rayon::ThreadPool>>,
}
struct Row {
    packet: Vec<u8>,
    copies: u64,
    tile: Box<[u8; W * H * 4]>,
    compressed: Vec<u8>,
    table: CompressTable,
}
impl Default for Row {
    fn default() -> Self {
        Self {
            packet: Vec::new(),
            copies: 0,
            tile: Box::new([0; W * H * 4]),
            compressed: vec![0; get_maximum_output_size(W * H * 4)],
            table: CompressTable::small(),
        }
    }
}
impl Encoder {
    pub fn encode(&mut self, image: &Image<'_>) -> &[u8] {
        let layout = (image.width, image.height, image.pitch, image.red_first);
        let first = self.layout != Some(layout);
        if first {
            self.layout = Some(layout);
            self.previous.resize(image.pixels.len(), 0);
            self.rows
                .resize_with(image.height.div_ceil(H), Row::default);
        }
        let mut damage = mask(image.damage.filter(|_| !first));
        let mask = &mut damage[..self.rows.len()];
        let all = u64::MAX >> (64 - image.width.div_ceil(W));
        let mut work = 0;
        for row in mask.iter_mut() {
            *row &= all;
            work += row.count_ones();
        }
        // Waking a pool for smaller updates can delay the compositor even
        // when compression itself is faster. Reserve it for >4K of damage.
        let pool = if work >= 1024 {
            self.pool.get_or_init(workers).as_ref()
        } else {
            None
        };
        let dy = if !first && work >= 64 {
            scroll(image, &self.previous, mask, work)
        } else {
            0
        };
        if dy != 0 {
            let check = |(i, row): (usize, &mut Row)| {
                row.copies = matching_tiles(image, &self.previous, i, mask[i], dy);
            };
            if let Some(pool) = pool {
                pool.install(|| self.rows.par_iter_mut().enumerate().for_each(check));
            } else {
                self.rows.iter_mut().enumerate().for_each(check);
            }
        }
        let stride = H * image.pitch;
        let run = |(i, (row, old)): (usize, (&mut Row, &mut [u8]))| {
            let src = &image.pixels[i * stride..][..old.len()];
            row.packet.clear();
            if dy == 0 {
                row.copies = 0;
            }
            let dirty = mask[i];
            if dirty != 0 && (first || dirty != all || src != old) {
                row.encode(i, image, old, dirty, first);
            }
        };
        if let Some(pool) = pool {
            pool.install(|| {
                self.rows
                    .par_iter_mut()
                    .zip(self.previous.par_chunks_mut(stride))
                    .enumerate()
                    .for_each(run)
            });
        } else {
            self.rows
                .iter_mut()
                .zip(self.previous.chunks_mut(stride))
                .enumerate()
                .for_each(run);
        }
        self.packet.clear();
        self.packet.extend([0; 2]);
        self.packet.extend(dy.to_le_bytes());
        for row in &self.rows {
            self.packet.extend_from_slice(&row.packet);
        }
        &self.packet
    }
}
fn matching_tiles(image: &Image<'_>, previous: &[u8], row: usize, mut dirty: u64, dy: i16) -> u64 {
    let y = row * H;
    let h = H.min(image.height - y);
    let Some(source) = y
        .checked_add_signed(dy as isize)
        .filter(|&s| s + h <= image.height)
    else {
        return 0;
    };
    let mut copies = 0;
    while dirty != 0 {
        let col = dirty.trailing_zeros() as usize;
        dirty &= dirty - 1;
        let x = col * W;
        let line = |i| i * image.pitch + x * 4..i * image.pitch + (x + W).min(image.width) * 4;
        if (0..h).all(|i| image.pixels[line(y + i)] == previous[line(source + i)]) {
            copies |= 1 << col;
        }
    }
    copies
}

impl Row {
    fn encode(&mut self, index: usize, image: &Image<'_>, old: &mut [u8], dirty: u64, first: bool) {
        let (width, pitch) = (image.width, image.pitch);
        let y = index * H;
        let h = H.min(image.height - y);
        let src = &image.pixels[y * pitch..][..old.len()];
        // Keep the original 40-column tile numbering for displays up to 5K.
        let columns = width.div_ceil(W).max(COLS);
        for x in (0..width).step_by(W) {
            if dirty & (1 << (x / W)) == 0 {
                continue;
            }
            let w = W.min(width - x);
            let line = |i: usize| i * pitch + x * 4..i * pitch + (x + w) * 4;
            let id = (index * columns + x / W) as u16;
            let changed = |i: &usize| src[line(*i)] != old[line(*i)];
            let top = if first {
                0
            } else if let Some(i) = (0..h).find(changed) {
                i
            } else {
                continue;
            };
            self.packet.extend(id.to_le_bytes());
            if self.copies & (1 << (x / W)) != 0 {
                self.packet.extend([0, 0, 0, 0, w as u8, h as u8]);
                for i in top..h {
                    old[line(i)].copy_from_slice(&src[line(i)]);
                }
                continue;
            }
            let bottom = if first {
                h
            } else {
                (top + 1..h).rfind(changed).unwrap_or(top) + 1
            };
            let tile = &mut self.tile[..w * (bottom - top) * 4];
            for (i, dst) in (top..bottom).zip(tile.chunks_exact_mut(w * 4)) {
                dst.copy_from_slice(&src[line(i)]);
                old[line(i)].copy_from_slice(dst);
            }
            // Keep comparisons and motion in compositor order. Only pixels
            // actually sent need conversion to the viewer's BGRA layout.
            if image.red_first {
                for pixel in tile.as_chunks_mut::<4>().0 {
                    pixel.swap(0, 2);
                }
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
            self.packet.extend(size.to_le_bytes());
            self.packet
                .extend([0, top as u8, w as u8, (bottom - top) as u8]);
            self.packet.extend_from_slice(bytes);
        }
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

// The Mac reports occlusion every five seconds, not just focus loss. Keep
// a preview current, but never wait out its frame interval after a return.
#[derive(Default)]
struct Activity {
    away: Mutex<Option<Instant>>,
    wake: Condvar,
}
impl Activity {
    fn report(&self, away: bool) {
        *self.away.lock().unwrap() = away.then(Instant::now);
        if !away {
            self.wake.notify_one();
        }
    }

    fn hidden(since: Option<Instant>, now: Instant) -> bool {
        since.is_some_and(|t| now.duration_since(t) < Duration::from_secs(12))
    }

    fn wait(&self) {
        drop(
            self.wake
                .wait_timeout_while(
                    self.away.lock().unwrap(),
                    Duration::from_millis(200),
                    |since| Self::hidden(*since, Instant::now()),
                )
                .unwrap(),
        );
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
    let resize = Arc::new(Mutex::new(None));
    let activity = Arc::new(Activity::default());
    let viewer = activity.clone();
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
    let trace = crate::trace::Trace::start();
    let replies = trace.clone();
    thread::spawn(move || {
        // One ordered ACK per transmitted frame, including across MODE changes.
        let mut number = 0;
        let mut receive = || -> Result<()> {
            loop {
                let data = rx.recv(2048)?;
                match data.as_slice() {
                    [0] => {
                        send.try_send(()).context("unexpected frame ACK")?;
                        if let Some(trace) = &replies {
                            trace.mark("Decode ACK", number, 0, None);
                            number += 1;
                        }
                    }
                    [1] => viewer.report(false),
                    [2] => viewer.report(true),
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
        viewer.report(false);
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
    let mut sequence = 0;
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
        if let Some(expected) = size {
            ensure!(
                expected == (image.width, image.height),
                "Display size changed"
            );
        } else {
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
        let ready = trace.as_ref().map(|_| Instant::now());
        let packet = encoder.encode(&image);
        if packet.len() > 4 {
            let sending = trace.as_ref().map(|trace| {
                trace.mark("Encode", sequence, packet.len(), ready);
                Instant::now()
            });
            for part in packet.chunks(CHUNK) {
                tx.send(part)?;
            }
            if packet.len().is_multiple_of(CHUNK) {
                tx.send(&[])?;
            }
            outstanding += 1;
            if let Some(trace) = &trace {
                trace.mark("Send", sequence, packet.len(), sending);
                sequence += 1;
            }
        }
        let hz = requested.map_or(60, |m| m.hz);
        thread::sleep(pacer.next(Instant::now(), Duration::from_secs(1) / u32::from(hz)));
        activity.wait();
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
                    red_first: false,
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
    fn red_first_capture_matches_blue_first_wire() {
        let (width, height) = (1025, 513);
        let pitch = width * 4 + 12;
        let mut pixels = vec![0; height * pitch];
        let mut red = Encoder::default();
        let mut blue = Encoder::default();
        for (i, pixel) in pixels.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            *pixel = [i as u8, (i >> 8) as u8, 185, 255];
        }
        for shift in [0, 13, 0] {
            pixels.rotate_left(shift * pitch);
            pixels[7 * pitch + 4] ^= 1;
            let image = Image {
                pixels: &pixels,
                red_first: true,
                width,
                height,
                pitch,
                damage: None,
            };
            let mut bgra = pixels.clone();
            for pixel in bgra.as_chunks_mut::<4>().0 {
                pixel.swap(0, 2);
            }
            let packet = red.encode(&image);
            assert_eq!(i16::from_le_bytes([packet[2], packet[3]]), shift as i16);
            assert_eq!(
                packet,
                blue.encode(&Image {
                    pixels: &bgra,
                    red_first: false,
                    ..image
                })
            );
            assert_eq!(red.encode(&image).len(), 4);
        }
    }

    #[test]
    fn fallback_resets_native_reference_without_a_resize() {
        let (width, height) = (129, 65);
        let mut encoder = Encoder::default();
        let mut decoder = crate::tiles::Screen::new((width as u32, height as u32));
        for (pitch, red_first) in [(768, true), (768, false), (516, false)] {
            let pixels = [10, 20, 30, 255].repeat(pitch * height / 4);
            let packet = encoder.encode(&Image {
                pixels: &pixels,
                width,
                height,
                pitch,
                red_first,
                damage: Some(&[]),
            });
            assert_eq!(packet.len(), 4 + 4 * 12);
            decoder.decode(packet).unwrap();
            let expected = if red_first {
                [30, 20, 10, 255]
            } else {
                [10, 20, 30, 255]
            };
            assert_eq!(decoder.pixels, expected.repeat(width * height));
        }
    }

    #[test]
    fn a_scrolling_pane_gets_its_own_motion_probes() {
        let (width, height) = (3840, 2160);
        let pitch = width * 4;
        let mut pixels = vec![0; pitch * height];
        for y in 0..512 {
            for x in 0..1024 {
                let offset = y * pitch + x * 4;
                pixels[offset..offset + 4].copy_from_slice(&((y * width + x) as u32).to_le_bytes());
            }
        }
        let mut encoder = Encoder::default();
        let damage = [Damage {
            x: 0,
            y: 0,
            width: 1024,
            height: 512,
        }];
        encoder.encode(&Image {
            pixels: &pixels,
            red_first: false,
            width,
            height,
            pitch,
            damage: None,
        });
        for y in 0..503 {
            pixels.copy_within((y + 9) * pitch..(y + 9) * pitch + 4096, y * pitch);
        }
        let packet = encoder.encode(&Image {
            pixels: &pixels,
            red_first: false,
            width,
            height,
            pitch,
            damage: Some(&damage),
        });
        assert_eq!(packet[..4], [0, 0, 9, 0]);
        assert_eq!(encoder.previous, pixels);
    }

    #[test]
    fn scroll_in_both_directions_with_overlays_and_padded_edges() {
        let (width, height) = (1281, 769);
        let pitch = width * 4 + 20;
        let mut pixels = vec![0u8; pitch * height];
        let mut seed = 5u32;
        for p in &mut pixels {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            *p = (seed >> 24) as u8;
        }
        let mut encoder = Encoder::default();
        let mut decoder = crate::tiles::Screen::new((width as u32, height as u32));
        for dy in [0i16, 17, -23, 128, -256, 0] {
            pixels.rotate_left(dy.rem_euclid(height as i16) as usize * pitch);
            // A single different byte inside a matching tile must prevent copying it.
            pixels[333 * pitch + 77] ^= 1;
            let packet = encoder.encode(&Image {
                pixels: &pixels,
                red_first: false,
                width,
                height,
                pitch,
                damage: None,
            });
            assert_eq!(i16::from_le_bytes(packet[2..4].try_into().unwrap()), dy);
            if dy != 0 {
                assert!(packet.len() < pixels.len() / 2);
            }
            decoder.decode(packet).unwrap();
            for (i, row) in decoder.pixels.chunks_exact(width * 4).enumerate() {
                assert_eq!(row, &pixels[i * pitch..i * pitch + width * 4]);
            }
        }
        // The last update is just one scanline. No stale motion bit may survive it.
        assert_eq!(&encoder.packet[8..12], &[0, 13, 128, 1]);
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
                red_first: false,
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
                red_first: false,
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
    fn hidden_preview_requires_recent_reports() {
        let activity = Activity::default();
        activity.report(true);
        let since = *activity.away.lock().unwrap();
        let now = since.unwrap();
        assert!(Activity::hidden(since, now + Duration::from_secs(11)));
        assert!(!Activity::hidden(since, now + Duration::from_secs(12)));
        activity.report(false);
        assert!(!Activity::hidden(
            *activity.away.lock().unwrap(),
            Instant::now()
        ));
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
            for (y, row) in decoder.pixels.chunks_exact(p.width * 4).enumerate() {
                let source = &p.pixels[y * p.pitch..][..row.len()];
                if p.red_first {
                    let bgra = source
                        .as_chunks::<4>()
                        .0
                        .iter()
                        .map(|&[r, g, b, a]| [b, g, r, a]);
                    assert!(row.as_chunks::<4>().0.iter().copied().eq(bgra));
                } else {
                    assert!(row == source);
                }
            }
        }
    }
}
