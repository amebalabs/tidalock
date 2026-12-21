// DSS4 TIL1, matching Sources/Tiles.c. One complete BGRA reference is
// circulated between the decoder and the texture uploader.
use crate::frame::{HEIGHT, PITCH, WIDTH, take};
use anyhow::{Result, bail, ensure};
use sdl2::rect::Rect;
use std::ops::Range;

const W: usize = 128;
const H: usize = 64;
const COLS: usize = WIDTH as usize / W;
const ROWS: usize = HEIGHT as usize / H;
const PIXELS: usize = PITCH * HEIGHT as usize;
pub const LIMIT: usize = 4 + PIXELS + 8 * COLS * ROWS;

fn channel(data: &mut &[u8], mode: u8) -> Result<[u8; 16]> {
    let mut v = [0; 16];
    match mode {
        0 => v.fill(take(data, 1)?[0]),
        1 => {
            let block = take(data, 9)?;
            for i in 0..8 {
                v[i] = block[0].wrapping_add(block[i + 1] & 15);
                v[i + 8] = block[0].wrapping_add(block[i + 1] >> 4);
            }
        }
        2 => v.copy_from_slice(take(data, 16)?),
        _ => bail!("invalid RGB channel"),
    }
    Ok(v)
}
fn unpack(mut data: &[u8], out: &mut [u8]) -> Result<()> {
    ensure!(out.len().is_multiple_of(64), "partial RGB group");
    for group in out.as_chunks_mut::<64>().0 {
        let tag = take(&mut data, 1)?[0];
        let green = channel(&mut data, tag & 3)?;
        let blue = channel(&mut data, (tag >> 2) & 3)?;
        let red = channel(&mut data, tag >> 4)?;
        for i in 0..16 {
            let base = green[i].wrapping_sub(128);
            group[4 * i..4 * i + 4].copy_from_slice(&[
                blue[i].wrapping_add(base),
                green[i],
                red[i].wrapping_add(base),
                255,
            ]);
        }
    }
    ensure!(data.is_empty(), "trailing RGB data");
    Ok(())
}

struct Record {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    size: u16,
    // Position in the packet.
    data: Range<usize>,
}
pub struct Screen {
    pub pixels: Vec<u8>,
    pub dirty: Vec<Rect>,
    first: bool,
    width: usize,
    height: usize,
    // Only allocations carry over between packets. A 5K scroll snapshots most
    // of the screen, and faulting in fresh pages would dominate the copy.
    records: Vec<Record>,
    motion: Vec<u8>,
    scratch: Box<[u8; W * H * 4]>,
}
impl Screen {
    pub fn new((w, h): (u32, u32)) -> Self {
        let (width, height) = (w as usize, h as usize);
        Self {
            width,
            height,
            pixels: vec![0; width * height * 4],
            dirty: Vec::new(),
            first: true,
            records: Vec::new(),
            motion: Vec::new(),
            scratch: Box::new([0; W * H * 4]),
        }
    }
    pub fn decode(&mut self, bytes: &[u8]) -> Result<()> {
        ensure!(bytes.len() <= LIMIT, "oversized tile packet");
        let mut packet = bytes;
        let dx = i16::from_le_bytes(take(&mut packet, 2)?.try_into()?) as isize;
        let dy = i16::from_le_bytes(take(&mut packet, 2)?.try_into()?) as isize;
        let pitch = self.width * 4;
        let cols = self.width.div_ceil(W);
        let rows = self.height.div_ceil(H);
        self.records.clear();
        self.motion.clear();
        let mut spans = [(WIDTH as usize, 0usize); ROWS];
        let mut next = 0;
        while !packet.is_empty() {
            let header = take(&mut packet, 8)?;
            let id = u16::from_le_bytes([header[0], header[1]]) as usize;
            let size = u16::from_le_bytes([header[2], header[3]]);
            let [left, top, w, h] = [header[4], header[5], header[6], header[7]].map(usize::from);
            ensure!(
                id >= next
                    && id / COLS < rows
                    && id % COLS < cols
                    && w > 0
                    && h > 0
                    && left + w <= W
                    && top + h <= H,
                "invalid tile geometry or order"
            );
            let tw = W.min(self.width - id % COLS * W);
            let th = H.min(self.height - id / COLS * H);
            ensure!(left + w <= tw && top + h <= th, "tile beyond desktop");
            ensure!(
                !self.first || (id == next && w == tw && h == th && size != 0),
                "incomplete keyframe"
            );
            next = if id % COLS + 1 == cols {
                (id / COLS + 1) * COLS
            } else {
                id + 1
            };
            let x = id % COLS * W + left;
            let y = id / COLS * H + top;
            let n = match size {
                0xffff => 4,
                0x8001.. => size as usize - 0x8000,
                _ => size as usize,
            };
            ensure!(n <= w * h * 4, "invalid tile length");
            let start = bytes.len() - packet.len();
            take(&mut packet, n)?;
            // Motion sources may overlap earlier destinations. Snapshot all of them
            // before changing the reference, including across tile boundaries.
            if size == 0 {
                let sx = x as isize + dx;
                let sy = y as isize + dy;
                ensure!(
                    sx >= 0
                        && sy >= 0
                        && sx + w as isize <= self.width as isize
                        && sy + h as isize <= self.height as isize,
                    "motion outside frame"
                );
                for row in 0..h {
                    let start = (sy as usize + row) * pitch + sx as usize * 4;
                    self.motion
                        .extend_from_slice(&self.pixels[start..start + w * 4]);
                }
            }
            let span = &mut spans[id / COLS];
            span.0 = span.0.min(x);
            span.1 = span.1.max(x + w);
            self.records.push(Record {
                x,
                y,
                w,
                h,
                size,
                data: start..start + n,
            });
        }
        ensure!(!self.first || next == rows * COLS, "missing initial tiles");
        let mut moves = self.motion.as_slice();
        for &Record {
            x,
            y,
            w,
            h,
            size,
            ref data,
        } in &self.records
        {
            let len = w * h * 4;
            let data = &bytes[data.clone()];
            let dst = &mut self.scratch[..len];
            let src = match size {
                0 => take(&mut moves, len)?,
                0xffff => {
                    let color = [data[0], data[1], data[2], data[3]];
                    for row in y..y + h {
                        let start = row * pitch + x * 4;
                        let line = &mut self.pixels[start..start + w * 4];
                        line.as_chunks_mut().0.fill(color);
                    }
                    continue;
                }
                0x8001.. => {
                    unpack(data, dst)?;
                    dst
                }
                _ if data.len() == len => data,
                _ => {
                    ensure!(
                        lz4_flex::block::decompress_into(data, dst)? == len,
                        "short raw LZ4 tile"
                    );
                    dst
                }
            };
            for (row, line) in src.chunks_exact(w * 4).enumerate() {
                let start = (y + row) * pitch + x * 4;
                self.pixels[start..start + line.len()].copy_from_slice(line);
            }
        }
        self.dirty.clear();
        for (row, (x, end)) in spans.into_iter().enumerate() {
            if end <= x {
                continue;
            }
            let rect = Rect::new(
                x as i32,
                (row * H) as i32,
                (end - x) as u32,
                H.min(self.height - row * H) as u32,
            );
            if let Some(last) = self.dirty.last_mut()
                && last.bottom() == rect.y()
                && last.x() == rect.x()
                && last.width() == rect.width()
            {
                last.set_height(last.height() + rect.height());
            } else {
                self.dirty.push(rect)
            }
        }
        self.first = false;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn packed_color_modes() {
        let mut out = [0; 64];
        let mut block = vec![0b10_01_00, 128, 250];
        block.extend([0x21; 8]);
        block.extend(0..16);
        unpack(&block, &mut out).unwrap();
        assert_eq!(&out[..4], &[251, 128, 0, 255]);
        assert_eq!(&out[60..], &[252, 128, 15, 255]);
        assert!(unpack(&block[..24], &mut out).is_err());
        assert!(unpack(&[3], &mut out).is_err());
    }
    #[test]
    fn overlapping_motion_reads_original_pixels() {
        let mut s = Screen::new((WIDTH, HEIGHT));
        assert!(s.decode(&[0; 4]).is_err());
        s.first = false;
        s.pixels[508..512].copy_from_slice(&[4, 3, 2, 1]);
        // First replace x=127, then copy its old value to x=128.
        s.decode(&[
            255, 255, 0, 0, 0, 0, 255, 255, 127, 0, 1, 1, 8, 7, 6, 5, 1, 0, 0, 0, 0, 0, 1, 1,
        ])
        .unwrap();
        assert_eq!(&s.pixels[508..516], &[8, 7, 6, 5, 4, 3, 2, 1]);
        assert!(s.decode(&[255, 255, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1]).is_err());
        assert!(
            s.decode(&[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 1, 1])
                .is_err()
        );
    }
    #[test]
    fn reused_buffers_do_not_leak_between_packets() {
        let mut reused = Screen::new((WIDTH, HEIGHT));
        reused.first = false;
        for (i, p) in reused.pixels.iter_mut().enumerate() {
            *p = (i / 4 % 251) as u8;
        }
        let record = |id: u16, size: u16, w: u8, h: u8, data: &[u8]| {
            let mut r = [id.to_le_bytes(), size.to_le_bytes()].concat();
            r.extend([0, 0, w, h]);
            r.extend(data);
            r
        };
        let lz4 = lz4_flex::block::compress(&[9; 64]);
        // Shrinking moves, compressed tiles and a rejected packet in between.
        let packets = [
            [
                vec![3, 0, 1, 0],
                record(0, 0, 128, 64, &[]),
                record(1, 0, 128, 64, &[]),
            ]
            .concat(),
            [
                vec![1, 0, 0, 0],
                record(0, 0, 128, 64, &[]),
                record(1, 0, 0, 1, &[]),
            ]
            .concat(),
            [
                vec![1, 0, 0, 0],
                record(2, lz4.len() as u16, 8, 2, &lz4),
                record(3, 0, 2, 2, &[]),
            ]
            .concat(),
            [
                vec![0; 4],
                record(5, 0xffff, 3, 5, &[1, 2, 3, 4]),
                record(6, 8, 2, 1, &[7; 8]),
            ]
            .concat(),
        ];
        for packet in packets {
            let mut fresh = Screen::new((WIDTH, HEIGHT));
            fresh.first = false;
            fresh.pixels.copy_from_slice(&reused.pixels);
            assert_eq!(
                fresh.decode(&packet).is_ok(),
                reused.decode(&packet).is_ok()
            );
            assert!(fresh.pixels == reused.pixels);
        }
    }
    #[test]
    fn raw_lz4_at_bottom_right() {
        let mut s = Screen::new((WIDTH, HEIGHT));
        s.first = false;
        let pixels = [42; 512];
        let data = lz4_flex::block::compress(&pixels);
        let mut packet = vec![0, 0, 0, 0, 7, 7];
        packet.extend((data.len() as u16).to_le_bytes());
        packet.extend([0, 63, 128, 1]);
        packet.extend(data);
        s.decode(&packet).unwrap();
        assert_eq!(&s.pixels[PIXELS - 512..], &pixels);
        assert_eq!(s.dirty, [Rect::new(4992, 2816, 128, 64)]);
    }
}

#[cfg(test)]
#[test]
fn native_clips_both_edges_and_honors_id_stride() {
    let mut s = Screen::new((130, 65));
    let mut p = vec![0; 4];
    for (id, w, h) in [(0, 128, 64), (1, 2, 64), (40, 128, 1), (41, 2, 1)] {
        p.extend([id, 0, 255, 255, 0, 0, w, h, id, 0, 0, 255]);
    }
    s.decode(&p).unwrap();
    assert_eq!(s.dirty, [Rect::new(0, 0, 130, 65)]);
    assert_eq!(&s.pixels[130 * 65 * 4 - 4..], &[41, 0, 0, 255]);
    assert!(
        s.decode(&[0, 0, 0, 0, 41, 0, 255, 255, 0, 0, 3, 1, 1, 2, 3, 4])
            .is_err()
    );
}

#[cfg(test)]
#[test]
#[ignore = "requires native packets from the C encoder"]
fn c_encoder_fixture() {
    let data = std::fs::read(std::env::var("DSS_FIXTURE").unwrap()).unwrap();
    let mut input = data.as_slice();
    let mut screen = Screen::new((2940, 1912));
    for i in 0..3 {
        let n = u64::from_le_bytes(take(&mut input, 8).unwrap().try_into().unwrap()) as usize;
        screen.decode(take(&mut input, n).unwrap()).unwrap();
        for (index, p) in screen.pixels.as_chunks::<4>().0.iter().enumerate() {
            let x = index % 2940;
            let y = index / 2940;
            let blue = if i > 0 && x == 2939 && y == 1911 {
                99
            } else {
                x as u8
            };
            assert_eq!(*p, [blue, y as u8, (x + y) as u8, 255]);
        }
    }
    assert!(input.is_empty());
}
