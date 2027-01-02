// Timing hooks for the codec and live capture. They print numbers and never
// assert on them. Run with
//   cargo test --release bench:: -- --ignored --nocapture --test-threads=1
use crate::{
    capture::{Capture, Image},
    frame::{HEIGHT, PITCH, WIDTH},
    reverse::{Encoder, Pacer},
    tiles::Screen,
};
use std::{
    hint::black_box,
    time::{Duration, Instant},
};

const W: usize = 128;
const H: usize = 64;
const COLS: usize = WIDTH as usize / W;
const ROWS: usize = HEIGHT as usize / H;

fn measure(name: &str, mut run: impl FnMut(usize)) {
    for i in 0..5 {
        run(i);
    }
    let mut times: Vec<_> = (0..60)
        .map(|i| {
            let start = Instant::now();
            run(i);
            start.elapsed()
        })
        .collect();
    times.sort();
    let ms = |d: Duration| d.as_secs_f64() * 1e3;
    println!(
        "{name:<28} p50 {:8.3} ms  p95 {:8.3} ms",
        ms(times[times.len() / 2]),
        ms(times[times.len() * 95 / 100])
    );
}

fn noise(seed: &mut u32) -> u32 {
    *seed ^= *seed << 13;
    *seed ^= *seed >> 17;
    *seed ^= *seed << 5;
    *seed
}

// Mostly flat rows with short runs of glyph-like detail.
fn desktop(seed: u32) -> Vec<u8> {
    let mut seed = seed | 1;
    let mut pixels = vec![0xf0; PITCH * HEIGHT as usize];
    for (i, row) in pixels.as_chunks_mut::<PITCH>().0.iter_mut().enumerate() {
        if i % 24 < 14 {
            for p in row.as_chunks_mut::<4>().0 {
                if noise(&mut seed).is_multiple_of(3) {
                    *p = [40, 44, 52, 255];
                }
            }
        }
    }
    pixels
}

fn image(pixels: &[u8]) -> Image<'_> {
    Image {
        pixels,
        width: WIDTH as usize,
        height: HEIGHT as usize,
        pitch: PITCH,
        red_first: false,
        damage: None,
    }
}

fn packet(size: u16, dy: i16, payload: &[u8]) -> Vec<u8> {
    let mut p = [0i16.to_le_bytes(), dy.to_le_bytes()].concat();
    for id in 0..(COLS * ROWS) as u16 {
        // The bottom row has no source for an upward shift.
        if size == 0 && usize::from(id) / COLS == ROWS - 1 {
            break;
        }
        p.extend(id.to_le_bytes());
        p.extend(size.to_le_bytes());
        p.extend([0, 0, W as u8, H as u8]);
        p.extend(payload);
    }
    p
}

#[test]
#[ignore = "benchmark"]
fn decode() {
    let mut screen = Screen::new((WIDTH, HEIGHT));
    let solid = packet(0xffff, 0, &[1, 2, 3, 255]);
    screen.decode(&solid).unwrap();
    // Nibble deltas for all three channels, the common case for antialiased text.
    let mut group = vec![0b01_01_01];
    for base in [128, 3, 7] {
        group.push(base);
        group.extend([0x21; 8]);
    }
    let rgb = group.repeat(W * H / 16);
    let image = desktop(7);
    let tile: Vec<u8> = (0..H)
        .flat_map(|y| image[y * PITCH..y * PITCH + W * 4].iter().copied())
        .collect();
    let lz4 = lz4_flex::block::compress(&tile);
    for (name, packet) in [
        ("decode solid 5K", solid),
        (
            "decode packed RGB 5K",
            packet(0x8000 + rgb.len() as u16, 0, &rgb),
        ),
        ("decode LZ4 5K", packet(lz4.len() as u16, 0, &lz4)),
        ("decode scroll 5K", packet(0, H as i16, &[])),
    ] {
        measure(name, |_| screen.decode(black_box(&packet)).unwrap());
    }
}

#[test]
#[ignore = "benchmark"]
fn encode() {
    let frames = [desktop(1), desktop(2)];
    let mut encoder = Encoder::default();
    measure("encode 5K, all changed", |i| {
        black_box(encoder.encode(&image(&frames[i % 2])));
    });
    let mut scrolled = frames[0].clone();
    scrolled.rotate_left(PITCH * 23);
    let scroll = [&frames[0], &scrolled];
    measure("encode 5K, 23 px scroll", |i| {
        black_box(encoder.encode(&image(scroll[i % 2])));
    });
    println!(
        "5K scroll packet: {} bytes",
        encoder.encode(&image(&frames[0])).len()
    );
    measure("encode 5K, unchanged", |_| {
        black_box(encoder.encode(&image(&frames[0])));
    });
    let mut caret = frames[0].clone();
    measure("encode 5K, caret", |i| {
        caret[PITCH * 1000 + 4000] = i as u8;
        black_box(encoder.encode(&image(&caret)));
    });
}

// Paced at 60 Hz like share(). Counts frames, not latency. On an idle desktop
// fewer frames are better.
#[test]
#[ignore = "requires the local Wayland desktop"]
fn capture() {
    for cursor in [true, false] {
        let mut capture = Capture::new().unwrap();
        let mut encoder = Encoder::default();
        let (mut frames, mut changed, mut busy) = (0, 0, Duration::ZERO);
        let (mut gap, mut partial) = (Duration::ZERO, 0);
        let start = Instant::now();
        let mut last = None;
        let mut pacer = Pacer(start);
        while start.elapsed() < Duration::from_secs(5) {
            let Some(image) = capture.grab(cursor, Duration::from_millis(50)).unwrap() else {
                continue;
            };
            let begin = Instant::now();
            frames += 1;
            partial += usize::from(image.damage.is_some());
            let update = encoder.encode(&image).len() > 4;
            busy += begin.elapsed();
            if update {
                changed += 1;
                gap = gap.max(last.map_or(Duration::ZERO, |t| begin - t));
                last = Some(begin);
            }
            std::thread::sleep(pacer.next(Instant::now(), Duration::from_secs(1) / 60));
        }
        println!(
            "capture 5 s, cursor {cursor:<5}  {frames} frames, {changed} changed, {partial} with damage, {:.1} ms encoding, longest gap {:.0} ms",
            busy.as_secs_f64() * 1e3,
            gap.as_secs_f64() * 1e3
        );
    }
}
