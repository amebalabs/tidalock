// Opt-in for a single AMD render node. A generic linear GBM allocation may
// be write-combined: the GPU writes quickly but CPU tile comparisons crawl.
// Request cacheable GTT memory, then export the linear plane to Wayland.
use super::{Capture, State};
use anyhow::{Context, Result, ensure};
use rustix::{
    event::{PollFd, PollFlags, Timespec, poll},
    fs::{OFlags, major, minor},
    io::Errno,
    ioctl::{Setter, Updater, ioctl, opcode},
};
use std::{
    fs,
    os::{
        fd::{AsFd, FromRawFd, OwnedFd},
        unix::fs::{FileTypeExt, MetadataExt},
    },
    time::{Duration, Instant},
};
use wayland_client::{
    Connection, Dispatch, QueueHandle, delegate_noop, event_created_child,
    protocol::{wl_buffer::WlBuffer, wl_shm::Format},
};
use wayland_protocols::wp::linux_dmabuf::zv1::client::zwp_linux_buffer_params_v1::{
    self as params, ZwpLinuxBufferParamsV1 as Params,
};

pub(super) use wayland_protocols::wp::linux_dmabuf::zv1::client::zwp_linux_dmabuf_v1::ZwpLinuxDmabufV1 as Manager;
delegate_noop!(State: ignore Manager);

impl Dispatch<Params, ()> for State {
    event_created_child!(State, Params, [params::EVT_CREATED_OPCODE => (WlBuffer, ())]);
    fn event(
        state: &mut Self,
        _: &Params,
        event: params::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        state.imported = Some(match event {
            params::Event::Created { buffer } => Ok(buffer),
            _ => Err(anyhow::anyhow!("Compositor rejected linear DMA-BUF")),
        });
    }
}

fn layout(fourcc: u32, width: u32, height: u32) -> Result<(Format, u32)> {
    ensure!(crate::display::valid(width, height), "Invalid DMA-BUF size");
    let format = match &fourcc.to_le_bytes() {
        b"XR24" => Format::Xrgb8888,
        b"AR24" => Format::Argb8888,
        b"XB24" => Format::Xbgr8888,
        b"AB24" => Format::Abgr8888,
        _ => anyhow::bail!("Unsupported DMA-BUF format"),
    };
    Ok((format, (width * 4).next_multiple_of(256)))
}

impl Capture {
    pub(super) fn prepare_dma(&mut self) -> Result<()> {
        let (fourcc, w, h) = self.state.dma_format.context("No DMA-BUF offer")?;
        let (format, pitch) = layout(fourcc, w, h)?;
        if let Some((_, _, old, ow, oh, _)) = &self.buffer {
            ensure!((*old, *ow, *oh) == (format, w, h), "DMA-BUF format changed");
            return self.linear.as_mut().unwrap().end_read();
        }
        let bytes = pitch as usize * h as usize;
        let linear = Linear::allocate(bytes)?;
        let params = self
            .dma
            .as_ref()
            .unwrap()
            .create_params(&self.queue.handle(), ());
        // One packed plane, offset zero, DRM_FORMAT_MOD_LINEAR. Use create,
        // not create_immed: unsupported imports must be recoverable.
        params.add(linear.fd.as_fd(), 0, 0, pitch, 0, 0);
        params.create(w as i32, h as i32, fourcc, params::Flags::empty());
        let imported = self.wait_for_import();
        params.destroy();
        let buffer = imported?;
        // SAFETY: the exported allocation is fixed size. The compositor may
        // write only outside the CPU read interval guarded by grab(&mut self).
        let map = unsafe { memmap2::MmapOptions::new().len(bytes).map(&linear.fd)? };
        self.buffer = Some((buffer, map, format, w, h, pitch));
        self.linear = Some(linear);
        Ok(())
    }

    fn wait_for_import(&mut self) -> Result<WlBuffer> {
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            if let Some(result) = self.state.imported.take() {
                return result;
            }
            ensure!(
                Instant::now() < deadline && self.dispatch(deadline)?,
                "DMA-BUF import timed out"
            );
        }
    }
}

pub(super) struct Linear {
    fd: OwnedFd,
    reading: bool,
}

impl Linear {
    fn allocate(bytes: usize) -> Result<Self> {
        // Do not guess which device is driving the compositor on hybrid systems.
        for entry in fs::read_dir("/dev/dri")? {
            let name = entry?.file_name();
            ensure!(
                !name.as_encoded_bytes().starts_with(b"renderD") || name == "renderD128",
                "Multiple or nonstandard render nodes"
            );
        }
        let node = fs::File::options()
            .read(true)
            .write(true)
            .open("/dev/dri/renderD128")?;
        let meta = node.metadata()?;
        ensure!(
            meta.file_type().is_char_device()
                && major(meta.rdev()) == 226
                && minor(meta.rdev()) == 128
                && fs::read_link("/sys/dev/char/226:128/device/driver")?.ends_with("amdgpu"),
            "Expected an AMD render node"
        );

        // Linux UAPI amdgpu_drm.h: drm_amdgpu_gem_create in/out union.
        // 4 KiB alignment, AMDGPU_GEM_DOMAIN_GTT, CPU_ACCESS_REQUIRED (not USWC).
        type Create = [u64; 4];
        const CREATE: rustix::ioctl::Opcode = opcode::read_write::<Create>(b'd', 0x40);
        let mut create: Create = [bytes as u64, 4096, 2, 1];
        // SAFETY: the opened device is amdgpu; the union is four aligned u64s.
        unsafe { ioctl(&node, Updater::<CREATE, _>::new(&mut create))? };
        // drm.h: drm_prime_handle { __u32 handle, flags; __s32 fd; }.
        type Prime = [u32; 3];
        const EXPORT: rustix::ioctl::Opcode = opcode::read_write::<Prime>(b'd', 0x2d);
        let mut prime: Prime = [
            create[0] as u32,
            (OFlags::CLOEXEC | OFlags::RDWR).bits(),
            u32::MAX,
        ];
        // SAFETY: PRIME_HANDLE_TO_FD returns a fresh owned descriptor on
        // success. Closing the private render node drops the GEM handle.
        unsafe { ioctl(&node, Updater::<EXPORT, _>::new(&mut prime))? };
        let fd = unsafe { OwnedFd::from_raw_fd(i32::try_from(prime[2])?) };
        Ok(Self { fd, reading: false })
    }

    pub(super) fn begin_read(&mut self) -> Result<()> {
        // DMA_BUF_IOCTL_SYNC handles CPU coherency, not outstanding GPU writes.
        let mut fence = PollFd::new(&self.fd, PollFlags::IN);
        let deadline = Instant::now() + Duration::from_millis(250);
        loop {
            let timeout = Timespec::try_from(deadline.saturating_duration_since(Instant::now()))?;
            match poll(std::slice::from_mut(&mut fence), Some(&timeout)) {
                Err(Errno::INTR) if Instant::now() < deadline => continue,
                result => {
                    result?;
                    break;
                }
            }
        }
        ensure!(fence.revents() == PollFlags::IN, "DMA-BUF not ready");
        self.sync(1)?; // DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ
        self.reading = true;
        Ok(())
    }

    fn end_read(&mut self) -> Result<()> {
        if self.reading {
            self.sync(1 | 4)?; // DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ
            self.reading = false;
        }
        Ok(())
    }

    fn sync(&self, flags: u64) -> Result<()> {
        const SYNC: rustix::ioctl::Opcode = opcode::write::<u64>(b'b', 0);
        let deadline = Instant::now() + Duration::from_millis(250);
        loop {
            // SAFETY: linux/dma-buf.h defines dma_buf_sync as one u64 flags word.
            match unsafe { ioctl(&self.fd, Setter::<SYNC, _>::new(flags)) } {
                Err(Errno::INTR | Errno::AGAIN) if Instant::now() < deadline => continue,
                result => return Ok(result?),
            }
        }
    }
}

impl Drop for Linear {
    fn drop(&mut self) {
        let _ = self.end_read();
    }
}

#[test]
#[ignore = "requires a static disposable AMD Wayland desktop with both capture formats"]
fn same_visible_pixels() {
    let mut shm = Capture::with(&Connection::connect_to_env().unwrap(), false).unwrap();
    let mut dma = Capture::with(&Connection::connect_to_env().unwrap(), true).unwrap();
    let wait = Duration::from_secs(2);
    let a = shm.grab(false, wait).unwrap().unwrap();
    let b = dma.grab(false, wait).unwrap().unwrap();
    assert_eq!((a.width, a.height), (b.width, b.height));
    // XRGB's fourth byte and row padding are not visible pixels.
    for y in 0..a.height {
        let left = &a.pixels[y * a.pitch..][..a.width * 4];
        let right = &b.pixels[y * b.pitch..][..b.width * 4];
        for (x, (p, q)) in left
            .as_chunks::<4>()
            .0
            .iter()
            .zip(right.as_chunks::<4>().0)
            .enumerate()
        {
            let mut rgb = [q[0], q[1], q[2]];
            if a.red_first != b.red_first {
                rgb.swap(0, 2);
            }
            assert_eq!(p[..3], rgb, "pixel {x},{y}");
        }
    }
    assert!(dma.linear.is_some(), "DMA-BUF fell back to shared memory");
}

#[test]
#[ignore = "requires disposable GPU-backed Wayland output and AMD capture"]
fn sync_failure_restarts_on_shared_memory() {
    let mut capture = Capture::new().unwrap();
    let wait = Duration::from_secs(2);
    assert!(capture.grab(true, wait).unwrap().is_some());
    let output = capture.state.output_id;
    let linear = capture.linear.as_mut().expect("DMA-BUF required");
    linear.end_read().unwrap();
    // Leave the compositor buffer intact, but force the next CPU access
    // ioctl to fail. No pixels from the unsynchronized map may be returned.
    let _held = std::mem::replace(&mut linear.fd, tempfile::tempfile().unwrap().into());
    assert!(capture.grab(true, wait).unwrap().unwrap().damage.is_none());
    assert_eq!(capture.state.output_id, output);
    assert!(capture.dma.is_none() && capture.linear.is_none());
    assert!(capture.grab(true, wait).unwrap().is_some());
}

#[test]
fn packed_linear_layout() {
    let check = |tag, w, h| layout(u32::from_le_bytes(tag), w, h);
    assert_eq!(
        check(*b"AR24", 5120, 2880).unwrap(),
        (Format::Argb8888, 20480)
    );
    assert_eq!(check(*b"XB24", 129, 65).unwrap(), (Format::Xbgr8888, 768));
    assert!(check(*b"NV12", 5120, 2880).is_err());
    assert!(check(*b"XR24", u32::MAX, 1).is_err());
}
