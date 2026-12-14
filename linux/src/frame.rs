use anyhow::{Context, Result, bail, ensure};
pub const WIDTH: u32 = 5120;
pub const HEIGHT: u32 = 2880;
pub const ROWS: u32 = 60;
pub const PITCH: usize = WIDTH as usize * 4;
const BAND: usize = PITCH * ROWS as usize;
const COUNT: usize = (HEIGHT / ROWS) as usize;
pub const LIMIT: usize = COUNT * (4 + BAND);
pub type Update = Vec<(u32, Vec<u8>)>;

pub(crate) fn take<'a>(data: &mut &'a [u8], n: usize) -> Result<&'a [u8]> {
    let (head, tail) = data.split_at_checked(n).context("truncated frame")?;
    *data = tail;
    Ok(head)
}
fn length(data: &mut &[u8]) -> Result<usize> {
    Ok(u32::from_le_bytes(take(data, 4)?.try_into()?) as usize)
}

// Apple COMPRESSION_LZ4 uses framed blocks with a rolling 64 KiB dictionary.
fn expand(mut data: &[u8], size: usize) -> Result<Vec<u8>> {
    let mut out = vec![0; size];
    let mut pos = 0;
    loop {
        let magic = take(&mut data, 4)?;
        if magic == b"bv4$" {
            ensure!(data.is_empty() && pos == size, "bad LZ4 terminator");
            return Ok(out);
        }
        let n = length(&mut data)?;
        ensure!(n > 0 && n <= size - pos, "invalid block size");
        let (prefix, rest) = out.split_at_mut(pos);
        match magic {
            b"bv4-" => rest[..n].copy_from_slice(take(&mut data, n)?),
            b"bv41" => {
                let compressed = length(&mut data)?;
                let dict = &prefix[pos.saturating_sub(65536)..];
                let actual = lz4_flex::block::decompress_into_with_dict(
                    take(&mut data, compressed)?,
                    &mut rest[..n],
                    dict,
                )?;
                ensure!(actual == n, "short LZ4 output");
            }
            _ => bail!("unknown LZ4 block"),
        }
        pos += n;
    }
}

pub fn decode(mut packet: &[u8], first: bool) -> Result<Update> {
    let mut changes = Vec::new();
    for index in 0..COUNT {
        let n = length(&mut packet)?;
        ensure!(n <= BAND && (!first || n != 0), "invalid strip {index}");
        if n == 0 {
            continue;
        }
        let data = take(&mut packet, n)?;
        let pixels = if n == BAND {
            data.to_vec()
        } else {
            expand(data, BAND)?
        };
        changes.push((index as u32 * ROWS, pixels));
    }
    ensure!(packet.is_empty(), "trailing frame data");
    Ok(changes)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reuse_only_after_first() {
        let empty = [0; COUNT * 4];
        assert!(decode(&empty, true).is_err());
        assert!(decode(&empty, false).unwrap().is_empty());
        assert!(decode(&empty[1..], false).is_err());
        assert!(decode(&[0; COUNT * 4 + 1], false).is_err());
    }
    #[test]
    fn apple_stream() {
        let bytes = b"bv4-\x03\0\0\0abcbv41\x0c\0\0\0\x09\0\0\0\x03\x03\0\x50defghbv4$";
        assert_eq!(expand(bytes, 15).unwrap(), b"abcabcabcadefgh");
        assert!(expand(bytes, 14).is_err());
        assert!(expand(&bytes[..bytes.len() - 1], 15).is_err());
    }
}
