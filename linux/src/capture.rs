// Native Hyprland screencopy. Keep a single compositor buffer and only read
// it between the ready event and the next copy request.
use anyhow::{Context, Result, ensure};
use std::os::fd::AsFd;
use wayland_client::{
    Connection, Dispatch, EventQueue, QueueHandle, WEnum, delegate_noop,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{wl_buffer, wl_output, wl_registry, wl_shm, wl_shm_pool},
};
use wayland_protocols_wlr::screencopy::v1::client::{
    zwlr_screencopy_frame_v1::{self as frame, ZwlrScreencopyFrameV1 as Frame},
    zwlr_screencopy_manager_v1::ZwlrScreencopyManagerV1 as Manager,
};

#[derive(Default)]
pub struct State {
    output_id: u32,
    format: Option<(wl_shm::Format, u32, u32, u32)>,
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
            state.failed = true;
        }
    }
}
delegate_noop!(State: ignore wl_output::WlOutput);
delegate_noop!(State: ignore wl_shm::WlShm);
delegate_noop!(State: ignore wl_shm_pool::WlShmPool);
delegate_noop!(State: ignore wl_buffer::WlBuffer);
delegate_noop!(State: ignore Manager);
impl Dispatch<Frame, ()> for State {
    fn event(
        s: &mut Self,
        _: &Frame,
        event: frame::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            frame::Event::Buffer {
                format: WEnum::Value(f),
                width,
                height,
                stride,
            } => s.format = Some((f, width, height, stride)),
            frame::Event::BufferDone => s.done = true,
            frame::Event::Ready { .. } => s.ready = true,
            frame::Event::Failed => s.failed = true,
            frame::Event::Flags {
                flags: WEnum::Value(f),
            } => s.inverted = f.contains(frame::Flags::YInvert),
            _ => {}
        }
    }
}
pub struct Capture {
    output_id: u32,
    queue: EventQueue<State>,
    output: wl_output::WlOutput,
    manager: Manager,
    shm: wl_shm::WlShm,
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
        let conn = Connection::connect_to_env()?;
        let (globals, queue) = registry_queue_init::<State>(&conn)?;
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
        Ok(Self {
            output_id: outputs[0].name,
            queue,
            output,
            manager,
            shm,
            buffer: None,
        })
    }
    pub fn grab(&mut self, cursor: bool) -> Result<Image<'_>> {
        let q = self.queue.handle();
        let frame = self
            .manager
            .capture_output(cursor.into(), &self.output, &q, ());
        let mut s = State {
            output_id: self.output_id,
            ..State::default()
        };
        while !s.done && !s.failed {
            self.queue.blocking_dispatch(&mut s)?;
        }
        let (format, w, h, stride) = s
            .format
            .context("Compositor did not offer shared-memory capture")?;
        ensure!(
            !s.failed && crate::display::valid(w, h) && stride >= w * 4 && stride <= w * 4 + 16384,
            "Invalid capture {w}×{h} stride {stride}"
        );
        ensure!(
            matches!(format, wl_shm::Format::Argb8888 | wl_shm::Format::Xrgb8888),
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
        let (buffer, map, old, ow, oh, os) = self.buffer.as_ref().unwrap();
        ensure!(
            (*old, *ow, *oh, *os) == (format, w, h, stride),
            "Display format changed"
        );
        frame.copy(buffer);
        while !s.ready && !s.failed {
            self.queue.blocking_dispatch(&mut s)?;
        }
        frame.destroy();
        ensure!(
            !s.failed && s.ready && !s.inverted,
            "Screen capture failed or inverted"
        );
        Ok(Image {
            pixels: map,
            width: w as usize,
            height: h as usize,
            pitch: stride as usize,
        })
    }
}

pub struct Image<'a> {
    pub pixels: &'a [u8],
    pub width: usize,
    pub height: usize,
    pub pitch: usize,
}
