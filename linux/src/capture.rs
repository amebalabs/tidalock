// Native Hyprland screencopy. Keep a single compositor buffer and only read
// it between the ready event and the next copy request.
//
// A plain copy makes Hyprland repaint the whole output. copy_with_damage waits
// for a real change instead, so a request can stay pending across grabs.
use anyhow::{Context, Result, ensure};
use rustix::{
    event::{PollFd, PollFlags, Timespec, poll},
    io::Errno,
};
use std::{
    os::fd::AsFd,
    time::{Duration, Instant},
};
use wayland_client::{
    Connection, Dispatch, EventQueue, QueueHandle, WEnum,
    backend::WaylandError,
    delegate_noop,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{wl_buffer, wl_output, wl_registry, wl_shm, wl_shm_pool},
};
use wayland_protocols_wlr::screencopy::v1::client::{
    zwlr_screencopy_frame_v1::{self as frame, ZwlrScreencopyFrameV1 as Frame},
    zwlr_screencopy_manager_v1::ZwlrScreencopyManagerV1 as Manager,
};

mod amd;

// Bound how long missing or incomplete damage can leave the viewer stale. Stay
// below the 500 ms after which Hyprland announces that sharing has stopped.
const RESCAN: Duration = Duration::from_millis(400);

// In physical pixels of the captured image.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Damage {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

#[derive(Default)]
pub struct State {
    output_id: u32,
    removed: bool,
    // Events of a cancelled request may already be queued. Ignore them.
    request: u64,
    damage: Vec<Damage>,
    format: Option<(wl_shm::Format, u32, u32, u32)>,
    dma_format: Option<(u32, u32, u32)>,
    imported: Option<Result<wl_buffer::WlBuffer>>,
    done: bool,
    ready: bool,
    failed: bool,
    inverted: bool,
}
impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        state: &mut Self,
        _: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if matches!(event, wl_registry::Event::GlobalRemove { name } if name == state.output_id) {
            state.removed = true;
        }
    }
}
delegate_noop!(State: ignore wl_output::WlOutput);
delegate_noop!(State: ignore wl_shm::WlShm);
delegate_noop!(State: ignore wl_shm_pool::WlShmPool);
delegate_noop!(State: ignore wl_buffer::WlBuffer);
delegate_noop!(State: ignore Manager);
impl Dispatch<Frame, u64> for State {
    fn event(
        s: &mut Self,
        _: &Frame,
        event: frame::Event,
        request: &u64,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if *request != s.request {
            return;
        }
        match event {
            frame::Event::Buffer {
                format: WEnum::Value(f),
                width,
                height,
                stride,
            } => s.format = Some((f, width, height, stride)),
            frame::Event::LinuxDmabuf {
                format,
                width,
                height,
            } => {
                s.dma_format = Some((format, width, height));
            }
            frame::Event::BufferDone => s.done = true,
            frame::Event::Ready { .. } => s.ready = true,
            frame::Event::Failed => s.failed = true,
            frame::Event::Flags {
                flags: WEnum::Value(f),
            } => s.inverted = f.contains(frame::Flags::YInvert),
            frame::Event::Damage {
                x,
                y,
                width,
                height,
            } => s.damage.push(Damage {
                x,
                y,
                width,
                height,
            }),
            _ => {}
        }
    }
}
struct Pending {
    frame: Frame,
    with_damage: bool,
}
pub struct Capture {
    state: State,
    pending: Option<Pending>,
    // Damage is relative to an earlier copy, so the first one must be complete.
    primed: bool,
    damage_works: bool,
    // Include encoding, pacing and hidden-preview waits in the idle budget.
    last_ready: Instant,
    scanned: Instant,
    queue: EventQueue<State>,
    output: wl_output::WlOutput,
    manager: Manager,
    shm: wl_shm::WlShm,
    dma: Option<amd::Manager>,
    linear: Option<amd::Linear>,
    buffer: Option<(
        wl_buffer::WlBuffer,
        memmap2::Mmap,
        wl_shm::Format,
        u32,
        u32,
        u32,
    )>,
}
impl Capture {
    pub fn new() -> Result<Self> {
        let amd = std::env::var_os("TIDALOCK_AMD_CAPTURE").is_some_and(|v| v == "1");
        Self::with(&Connection::connect_to_env()?, amd)
    }
    fn with(conn: &Connection, amd: bool) -> Result<Self> {
        let (globals, queue) = registry_queue_init::<State>(conn)?;
        let q = queue.handle();
        let outputs: Vec<_> = globals
            .contents()
            .clone_list()
            .into_iter()
            .filter(|g| g.interface == "wl_output")
            .collect();
        ensure!(
            outputs.len() == 1,
            "Reverse sharing requires one active Wayland output"
        );
        let output = globals
            .registry()
            .bind(outputs[0].name, outputs[0].version.min(4), &q, ());
        let manager = globals
            .bind(&q, 3..=3, ())
            .context("Wayland screencopy v3 required")?;
        let shm = globals.bind(&q, 1..=1, ())?;
        let dma = if amd {
            globals.bind(&q, 3..=3, ()).ok()
        } else {
            None
        };
        Ok(Self {
            state: State {
                output_id: outputs[0].name,
                ..State::default()
            },
            pending: None,
            primed: false,
            damage_works: true,
            last_ready: Instant::now(),
            scanned: Instant::now(),
            queue,
            output,
            manager,
            shm,
            dma,
            linear: None,
            buffer: None,
        })
    }

    /// Returns None if nothing changed within the wait. The request stays with
    /// the compositor and the next call picks it up.
    pub fn grab(&mut self, cursor: bool, wait: Duration) -> Result<Option<Image<'_>>> {
        let deadline = Instant::now() + wait;
        let ready = match self.wait_for_copy(cursor, deadline) {
            Err(e) if self.dma.is_some() && !self.state.removed => {
                // Keep the authenticated session on the exact same output. A
                // lost compositor connection or unplug still ends the stream.
                eprintln!("AMD capture unavailable: {e}. Using shared memory.");
                self.finish();
                self.linear = None;
                if let Some((buffer, ..)) = self.buffer.take() {
                    buffer.destroy();
                }
                self.dma.take().unwrap().destroy();
                self.primed = false;
                self.damage_works = true;
                self.wait_for_copy(cursor, deadline)?
            }
            result => result?,
        };
        if !ready {
            return Ok(None);
        }
        let with_damage = self.finish().is_some_and(|p| p.with_damage);
        self.primed = true;
        self.last_ready = Instant::now();
        Ok(Some(self.image(with_damage)))
    }

    fn wait_for_copy(&mut self, cursor: bool, deadline: Instant) -> Result<bool> {
        // Moving a hardware cursor changes the captured image without damage.
        let with_damage =
            !cursor && self.primed && self.damage_works && self.last_ready.elapsed() < RESCAN;
        if self
            .pending
            .as_ref()
            .is_some_and(|p| p.with_damage && !with_damage)
        {
            self.finish();
        }
        if self.pending.is_none() {
            self.request(cursor, with_damage)?;
        }
        while !self.state.ready {
            ensure!(!self.state.removed, "The shared output was removed");
            if self.state.failed {
                let failed = self.finish();
                ensure!(
                    failed.is_some_and(|p| p.with_damage),
                    "Screen capture failed"
                );
                eprintln!("Damage-aware capture failed. Using full copies.");
                self.damage_works = false;
                self.request(cursor, false)?;
            }
            if !self.dispatch(deadline)? {
                return Ok(false);
            }
        }
        ensure!(!self.state.inverted, "Screen capture inverted");
        if let Some(linear) = self.linear.as_mut() {
            linear.begin_read()?;
            if !self.primed {
                eprintln!("Using cacheable AMD DMA-BUF capture");
            }
        }
        Ok(true)
    }

    fn image(&mut self, with_damage: bool) -> Image<'_> {
        let (_, map, format, w, h, stride) = self.buffer.as_ref().unwrap();
        let partial = with_damage
            && self.scanned.elapsed() < RESCAN
            && !self.state.damage.is_empty()
            && self.state.damage.iter().all(|d| {
                d.width > 0
                    && d.height > 0
                    && d.x.checked_add(d.width).is_some_and(|end| end <= *w)
                    && d.y.checked_add(d.height).is_some_and(|end| end <= *h)
            });
        if !partial {
            self.scanned = Instant::now();
        }
        Image {
            pixels: map,
            red_first: matches!(format, wl_shm::Format::Xbgr8888 | wl_shm::Format::Abgr8888),
            width: *w as usize,
            height: *h as usize,
            pitch: *stride as usize,
            damage: partial.then_some(&self.state.damage),
        }
    }

    fn finish(&mut self) -> Option<Pending> {
        let pending = self.pending.take();
        if let Some(p) = &pending {
            p.frame.destroy();
        }
        pending
    }

    fn request(&mut self, cursor: bool, with_damage: bool) -> Result<()> {
        let q = self.queue.handle();
        let mut damage = std::mem::take(&mut self.state.damage);
        damage.clear();
        self.state = State {
            output_id: self.state.output_id,
            removed: self.state.removed,
            request: self.state.request + 1,
            damage,
            ..State::default()
        };
        let frame =
            self.manager
                .capture_output(cursor.into(), &self.output, &q, self.state.request);
        let deadline = Instant::now() + Duration::from_secs(2);
        while !self.state.done && !self.state.failed && !self.state.removed {
            if Instant::now() >= deadline || !self.dispatch(deadline)? {
                frame.destroy();
                anyhow::bail!("Capture format negotiation timed out");
            }
        }
        if self.state.failed || self.state.removed {
            frame.destroy();
            anyhow::bail!("The shared output is unavailable");
        }
        let prepared = if self.dma.is_some() {
            self.prepare_dma()
        } else {
            self.prepare_shm()
        };
        if let Err(e) = prepared {
            frame.destroy();
            return Err(e);
        }
        let buffer = &self.buffer.as_ref().unwrap().0;
        if with_damage {
            frame.copy_with_damage(buffer);
        } else {
            frame.copy(buffer);
        }
        self.pending = Some(Pending { frame, with_damage });
        Ok(())
    }

    fn prepare_shm(&mut self) -> Result<()> {
        let q = self.queue.handle();
        let (format, w, h, stride) = self
            .state
            .format
            .context("Compositor did not offer shared-memory capture")?;
        ensure!(
            crate::display::valid(w, h) && stride >= w * 4 && stride <= w * 4 + 16384,
            "Invalid capture {w}×{h} stride {stride}"
        );
        ensure!(
            matches!(
                format,
                wl_shm::Format::Argb8888
                    | wl_shm::Format::Xrgb8888
                    | wl_shm::Format::Abgr8888
                    | wl_shm::Format::Xbgr8888
            ),
            "Unsupported frame format {format:?}"
        );
        if self.buffer.is_none() {
            let file = tempfile::tempfile()?;
            let size = stride as usize * h as usize;
            file.set_len(size as u64)?;
            let pool = self.shm.create_pool(file.as_fd(), size as i32, &q, ());
            let buffer = pool.create_buffer(0, w as i32, h as i32, stride as i32, format, &q, ());
            pool.destroy();
            // SAFETY: private file of fixed size. Wayland owns writes only until ready.
            let map = unsafe { memmap2::Mmap::map(&file)? };
            self.buffer = Some((buffer, map, format, w, h, stride));
        }
        let (_, _, old, ow, oh, os) = self.buffer.as_ref().unwrap();
        ensure!(
            (*old, *ow, *oh, *os) == (format, w, h, stride),
            "Display format changed"
        );
        Ok(())
    }

    // Dispatch once. False means the deadline passed without any event.
    fn dispatch(&mut self, deadline: Instant) -> Result<bool> {
        if self.queue.dispatch_pending(&mut self.state)? > 0 {
            return Ok(true);
        }
        self.queue.flush()?;
        let Some(guard) = self.queue.prepare_read() else {
            return Ok(true);
        };
        let left = deadline.saturating_duration_since(Instant::now());
        let timeout = Timespec::try_from(left)?;
        let fd = guard.connection_fd();
        match poll(&mut [PollFd::new(&fd, PollFlags::IN)], Some(&timeout)) {
            Ok(0) => return Ok(false),
            Ok(_) => {}
            Err(Errno::INTR) => return Ok(true),
            Err(e) => return Err(e.into()),
        }
        match guard.read() {
            Err(WaylandError::Io(e)) if e.kind() == std::io::ErrorKind::WouldBlock => {}
            result => {
                result?;
            }
        }
        self.queue.dispatch_pending(&mut self.state)?;
        Ok(true)
    }
}

pub struct Image<'a> {
    pub pixels: &'a [u8],
    /// X/ABGR8888 stores red first on little-endian hosts. The format is
    /// fixed for the lifetime of the capture and its encoder reference.
    pub red_first: bool,
    pub width: usize,
    pub height: usize,
    pub pitch: usize,
    /// None compares the whole image.
    pub damage: Option<&'a [Damage]>,
}

// A scripted compositor. It covers replies that a healthy desktop never sends.
#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        os::unix::net::UnixStream,
        sync::{Arc, Mutex},
        thread,
    };
    use wayland_protocols_wlr::screencopy::v1::server::{
        zwlr_screencopy_frame_v1::{self as frame, ZwlrScreencopyFrameV1 as Frame},
        zwlr_screencopy_manager_v1::{self as manager, ZwlrScreencopyManagerV1 as Manager},
    };
    use wayland_server::{
        Client, DataInit, Dispatch, Display, DisplayHandle, GlobalDispatch, New, Resource,
        backend::ClientData,
        protocol::{wl_buffer, wl_output, wl_shm, wl_shm_pool},
    };

    #[derive(Clone)]
    enum Reply {
        Wait,
        Fail,
        Damage(Vec<[u32; 4]>),
    }
    struct Server {
        reply: Reply,
        log: Arc<Mutex<Vec<&'static str>>>,
    }
    struct Peer;
    impl ClientData for Peer {}

    macro_rules! global {
        ($type:ty) => {
            impl GlobalDispatch<$type, ()> for Server {
                fn bind(
                    _: &mut Self,
                    _: &DisplayHandle,
                    _: &Client,
                    new: New<$type>,
                    _: &(),
                    init: &mut DataInit<'_, Self>,
                ) {
                    init.init(new, ());
                }
            }
        };
    }
    macro_rules! requests {
        ($type:ty, |$server:ident, $object:ident, $request:ident, $init:ident| $body:expr) => {
            impl Dispatch<$type, ()> for Server {
                fn request(
                    $server: &mut Self,
                    _: &Client,
                    $object: &$type,
                    $request: <$type as Resource>::Request,
                    _: &(),
                    _: &DisplayHandle,
                    $init: &mut DataInit<'_, Self>,
                ) {
                    $body
                }
            }
        };
    }
    global!(wl_output::WlOutput);
    global!(wl_shm::WlShm);
    global!(Manager);
    requests!(wl_output::WlOutput, |_s, _o, _r, _i| {});
    requests!(wl_buffer::WlBuffer, |_s, _o, _r, _i| {});
    requests!(wl_shm::WlShm, |_s, _o, request, init| {
        if let wl_shm::Request::CreatePool { id, .. } = request {
            init.init(id, ());
        }
    });
    requests!(wl_shm_pool::WlShmPool, |_s, _o, request, init| {
        if let wl_shm_pool::Request::CreateBuffer { id, .. } = request {
            init.init(id, ());
        }
    });
    requests!(Manager, |_s, _o, request, init| {
        if let manager::Request::CaptureOutput { frame, .. } = request {
            let frame = init.init(frame, ());
            frame.buffer(wl_shm::Format::Xrgb8888, 256, 128, 1024);
            frame.buffer_done();
        }
    });
    requests!(Frame, |server, frame, request, _i| {
        match request {
            frame::Request::Copy { .. } => {
                server.log.lock().unwrap().push("copy");
                frame.flags(frame::Flags::empty());
                frame.ready(0, 0, 0);
            }
            frame::Request::CopyWithDamage { .. } => {
                server.log.lock().unwrap().push("damage");
                match &server.reply {
                    Reply::Wait => {}
                    Reply::Fail => frame.failed(),
                    Reply::Damage(rects) => {
                        frame.flags(frame::Flags::empty());
                        for [x, y, w, h] in rects {
                            frame.damage(*x, *y, *w, *h);
                        }
                        frame.ready(0, 0, 0);
                    }
                }
            }
            _ => {}
        }
    });

    fn capture(reply: Reply) -> (Capture, Arc<Mutex<Vec<&'static str>>>) {
        let (client, stream) = UnixStream::pair().unwrap();
        let log = Arc::new(Mutex::new(Vec::new()));
        let mut server = Server {
            reply,
            log: log.clone(),
        };
        thread::spawn(move || {
            let mut display = Display::<Server>::new().unwrap();
            let mut handle = display.handle();
            handle.create_global::<Server, wl_output::WlOutput, ()>(4, ());
            handle.create_global::<Server, wl_shm::WlShm, ()>(1, ());
            handle.create_global::<Server, Manager, ()>(3, ());
            let peer = handle.insert_client(stream, Arc::new(Peer)).unwrap();
            while handle.backend_handle().get_client_data(peer.id()).is_ok() {
                display.dispatch_clients(&mut server).unwrap();
                display.flush_clients().unwrap();
                thread::sleep(Duration::from_millis(1));
            }
        });
        let conn = Connection::from_socket(client).unwrap();
        (Capture::with(&conn, false).unwrap(), log)
    }
    const LONG: Duration = Duration::from_secs(5);
    const SHORT: Duration = Duration::from_millis(20);

    #[test]
    fn static_screen_returns_and_is_rescanned() {
        let (mut capture, log) = capture(Reply::Wait);
        assert!(capture.grab(false, LONG).unwrap().is_some());
        let idle = Instant::now();
        for _ in 0..3 {
            assert!(capture.grab(false, SHORT).unwrap().is_none());
        }
        assert!(idle.elapsed() >= SHORT * 3);
        // Later calls resume the same request.
        assert_eq!(*log.lock().unwrap(), ["copy", "damage"]);
        thread::sleep(RESCAN);
        let image = capture.grab(false, LONG).unwrap().unwrap();
        assert!(image.damage.is_none());
        assert_eq!(*log.lock().unwrap(), ["copy", "damage", "copy"]);
        assert!(capture.grab(false, SHORT).unwrap().is_none());
    }
    #[test]
    fn hidden_preview_wait_counts_toward_rescan() {
        let (mut capture, log) = capture(Reply::Wait);
        assert!(capture.grab(false, LONG).unwrap().is_some());
        capture.last_ready -= Duration::from_millis(200);
        assert!(capture.grab(false, SHORT).unwrap().is_none());
        capture.last_ready -= Duration::from_millis(200);
        assert!(capture.grab(false, LONG).unwrap().is_some());
        assert_eq!(*log.lock().unwrap(), ["copy", "damage", "copy"]);
    }
    #[test]
    fn rejected_damage_falls_back_to_copies() {
        let (mut capture, log) = capture(Reply::Fail);
        for _ in 0..4 {
            let image = capture.grab(false, LONG).unwrap().unwrap();
            assert!(image.damage.is_none());
        }
        assert_eq!(
            *log.lock().unwrap(),
            ["copy", "damage", "copy", "copy", "copy"]
        );
    }
    #[test]
    fn only_valid_damage_limits_comparison() {
        let damage = |rects: &[[u32; 4]]| {
            let (mut capture, _) = capture(Reply::Damage(rects.to_vec()));
            // The first copy has no damage to report.
            let first = capture.grab(false, LONG).unwrap().unwrap();
            assert!(first.damage.is_none());
            let image = capture.grab(false, LONG).unwrap().unwrap();
            image.damage.map(<[_]>::len)
        };
        assert_eq!(damage(&[[0, 0, 1, 1], [128, 64, 128, 64]]), Some(2));
        assert_eq!(damage(&[]), None);
        assert_eq!(damage(&[[0, 0, 1, 1], [0, 0, 0, 1]]), None);
        assert_eq!(damage(&[[0, 0, 257, 1]]), None);
        assert_eq!(damage(&[[u32::MAX, 0, 2, 1]]), None);
    }
    #[test]
    fn composited_cursor_uses_copies() {
        let (mut capture, log) = capture(Reply::Wait);
        for _ in 0..3 {
            assert!(capture.grab(true, LONG).unwrap().is_some());
        }
        assert_eq!(*log.lock().unwrap(), ["copy"; 3]);
    }
}
