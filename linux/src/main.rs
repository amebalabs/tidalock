mod audio;
#[cfg(test)]
mod bench;
mod capture;
mod clipboard;
mod control;
mod desktop;
mod display;
mod frame;
mod input;
mod output;
mod reverse;
mod share;
mod tiles;
mod trace;
mod transfer;
mod wire;
use output::Message;
use std::time::Instant;
use wire::Mode;

use anyhow::{Context, Result, anyhow, bail};
use frame::*;
use sdl2::{
    event::{Event, WindowEvent},
    mouse::{Cursor, SystemCursor},
    pixels::PixelFormatEnum,
    rect::Rect,
    video::FullscreenType,
};
use std::{env, path::PathBuf, sync::mpsc, thread, time::Duration};

enum Frame {
    Strips(Update),
    Tiles(tiles::Screen),
    Cursor(SystemCursor),
}

// Wire IDs from Sources/CursorShape.swift. SDL2 has no drag or menu cursors.
fn cursor_shape(packet: &[u8]) -> Result<SystemCursor> {
    let [b'C', b'U', b'R', b'S', id] = packet else {
        bail!("invalid cursor packet");
    };
    Ok(match *id {
        0 | 12 | 13 | 15 | 17 => SystemCursor::Arrow,
        1 | 16 => SystemCursor::IBeam,
        2..=4 => SystemCursor::Hand,
        5 => SystemCursor::Crosshair,
        6 | 8 | 9 => SystemCursor::SizeWE,
        7 | 10 | 11 => SystemCursor::SizeNS,
        14 => SystemCursor::No,
        _ => bail!("unknown cursor shape"),
    })
}

#[test]
fn cursor_records() {
    for id in 0..=17 {
        assert!(cursor_shape(&[b'C', b'U', b'R', b'S', id]).is_ok());
    }
    assert!(matches!(cursor_shape(b"CURS\x01"), Ok(SystemCursor::IBeam)));
    assert!(matches!(cursor_shape(b"CURS\x0c"), Ok(SystemCursor::Arrow)));
    for bad in [b"CURS".as_slice(), b"CURS\0\0", b"CURS\x12", b"CURL\0"] {
        assert!(cursor_shape(bad).is_err());
    }
}

fn view(session: wire::Session, windowed: bool) -> Result<()> {
    let wire::Session {
        mut rx,
        tx,
        control,
        tiled,
        extent,
        peer,
        ..
    } = session;
    // A view-only session can neither read nor change anything on the Mac.
    let files = control.then(|| share::start(peer));
    let (width, height) = extent;
    let pitch = width as usize * 4;
    if env::var_os("WAYLAND_DISPLAY").is_some() && env::var_os("SDL_VIDEODRIVER").is_none() {
        sdl2::hint::set("SDL_VIDEODRIVER", "wayland,x11");
    }
    let sdl = sdl2::init().map_err(|e| anyhow!(e))?;
    let video = sdl.video().map_err(|e| anyhow!(e))?;
    let mut builder = video.window("Tidalock", 1280, (1280 * height / width).clamp(1, 1440));
    builder.allow_highdpi().resizable();
    if !windowed {
        builder.fullscreen_desktop();
    }
    let mut canvas = builder.build()?.into_canvas().accelerated().build()?;
    eprintln!(
        "{} / {} / {}",
        video.current_video_driver(),
        canvas.info().name,
        if control { "control" } else { "view only" }
    );
    canvas.set_logical_size(width, height)?;
    let factory = canvas.texture_creator();
    let mut texture = factory.create_texture_streaming(PixelFormatEnum::ARGB8888, width, height)?;
    let mut events = sdl.event_pump().map_err(|e| anyhow!(e))?;
    let (send, frames) = mpsc::sync_channel(1);
    let (recycle, buffers) = mpsc::sync_channel(1);
    let output = output::start(tx, extent);
    let ack = output.clone();
    struct Wake;
    let subsystem = sdl.event().map_err(|e| anyhow!(e))?;
    subsystem
        .register_custom_event::<Wake>()
        .map_err(|e| anyhow!(e))?;
    let wake = subsystem.event_sender();
    thread::spawn(move || {
        let mut first = true;
        let mut screen = tiled.then(|| tiles::Screen::new(extent));
        loop {
            let frame = if tiled {
                rx.tile_packet().and_then(|packet| {
                    // Cursor records neither borrow the tile reference nor earn an ACK.
                    if packet.starts_with(b"CURS") {
                        anyhow::ensure!(control && !first, "unexpected cursor packet");
                        return cursor_shape(&packet).map(Frame::Cursor);
                    }
                    let mut dst = match screen.take() {
                        Some(s) => s,
                        None => buffers.recv().context("viewer closed")?,
                    };
                    dst.decode(&packet)?;
                    ack.decoded()?;
                    Ok(Frame::Tiles(dst))
                })
            } else {
                rx.recv(LIMIT)
                    .and_then(|p| decode(&p, first))
                    .map(Frame::Strips)
            };
            let failed = frame.is_err();
            if send.send(frame).is_err() {
                break;
            }
            let _ = wake.push_custom_event(Wake);
            if failed {
                break;
            }
            first = false;
        }
    });
    // SDL borrows the active cursor until it is replaced.
    let mut _cursor = None;
    let mut ready = false;
    let mut last = Instant::now();
    let mut away = false;
    if tiled {
        output.send(Message::Activity(false))?;
    }
    loop {
        let mut redraw = false;
        let event = events.wait_event_timeout(50);
        for e in event.into_iter().chain(events.poll_iter()) {
            if e.as_user_event_type::<Wake>().is_some() {
                continue;
            }
            if tiled
                && let Event::Window {
                    win_event: focus @ (WindowEvent::FocusLost | WindowEvent::FocusGained),
                    ..
                } = e
            {
                away = focus == WindowEvent::FocusLost;
                output.send(Message::Activity(away))?;
                last = Instant::now();
            }
            match e {
                Event::Quit { .. }
                | Event::Window {
                    win_event: WindowEvent::Close,
                    ..
                } => return Ok(()),
                Event::Window {
                    win_event: WindowEvent::Exposed | WindowEvent::SizeChanged(..),
                    ..
                } => redraw = true,
                Event::KeyDown {
                    scancode: Some(sdl2::keyboard::Scancode::F11),
                    repeat: false,
                    ..
                } => {
                    let mode = if canvas.window().fullscreen_state() == FullscreenType::Off {
                        FullscreenType::Desktop
                    } else {
                        FullscreenType::Off
                    };
                    canvas
                        .window_mut()
                        .set_fullscreen(mode)
                        .map_err(|e| anyhow!(e))?;
                }
                Event::KeyUp {
                    scancode: Some(sdl2::keyboard::Scancode::F11),
                    ..
                }
                | Event::KeyDown {
                    scancode: Some(sdl2::keyboard::Scancode::F11),
                    ..
                } => {}
                Event::DropFile { filename, .. } => {
                    if let Some(files) = &files {
                        files.send_and_notify(vec![filename.into()]);
                    }
                }
                _ if control && ready => {
                    output.send(Message::Input(e))?;
                }
                _ => {}
            }
        }
        if tiled && last.elapsed() >= Duration::from_secs(5) {
            output.send(Message::Activity(away))?;
            last = Instant::now();
        }
        match frames.try_recv() {
            Ok(frame) => {
                let updated = match frame? {
                    Frame::Cursor(shape) => {
                        let cursor = Cursor::from_system(shape)
                            .or_else(|_| Cursor::from_system(SystemCursor::Arrow))
                            .ok();
                        if let Some(c) = &cursor {
                            c.set();
                        }
                        _cursor = cursor;
                        false
                    }
                    Frame::Strips(changes) => {
                        for (y, pixels) in changes {
                            texture.update(Rect::new(0, y as i32, WIDTH, ROWS), &pixels, PITCH)?;
                        }
                        true
                    }
                    Frame::Tiles(screen) => {
                        for rect in &screen.dirty {
                            let start = rect.y() as usize * pitch + rect.x() as usize * 4;
                            texture.update(*rect, &screen.pixels[start..], pitch)?;
                        }
                        let _ = recycle.send(screen);
                        true
                    }
                };
                if updated && !ready {
                    report_ready();
                    eprintln!("Received first {width}×{height} frame");
                }
                ready |= updated;
                redraw |= updated;
            }
            Err(mpsc::TryRecvError::Disconnected) => bail!("receiver stopped"),
            Err(mpsc::TryRecvError::Empty) => {}
        }
        if ready && redraw {
            canvas.clear();
            canvas.copy(&texture, None, None).map_err(|e| anyhow!(e))?;
            canvas.present();
        }
    }
}
fn main() -> std::process::ExitCode {
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("Error: {e:?}");
            // tidalockctl and the units treat 3 as "pairing must be reset".
            std::process::ExitCode::from(if e.is::<wire::Rejected>() { 3 } else { 1 })
        }
    }
}
fn run() -> Result<()> {
    let mut device = "thunderbolt0".to_string();
    let mut windowed = false;
    let mut menu = false;
    let mut peer = None;
    let mut mode = Mode::Auto;
    let mut rate = Some(120u8);
    let mut args = env::args().skip(1).peekable();
    if matches!(
        args.peek().map(String::as_str),
        Some("status" | "connect" | "switch" | "disconnect")
    ) {
        let args: Vec<_> = args.collect();
        return desktop::run(&args.iter().map(String::as_str).collect::<Vec<_>>());
    }
    while let Some(arg) = args.next() {
        if matches!(
            arg.as_str(),
            "--native" | "--virtual" | "--reverse" | "--reverse-view-only"
        ) {
            anyhow::ensure!(mode == Mode::Auto, "choose one screen sharing mode");
        }
        match arg.as_str() {
            "--send" => return share::send(args.map(PathBuf::from).collect()),
            "--paste" => {
                let folder = args.next().unwrap_or_else(|| ".".into());
                anyhow::ensure!(args.next().is_none(), "expected one destination folder");
                return share::paste(PathBuf::from(folder));
            }
            "--menu-link" => menu = true,
            "--native" => mode = Mode::Native,
            "--virtual" => mode = Mode::Virtual,
            "--reverse" => mode = Mode::Reverse(true),
            "--reverse-view-only" => mode = Mode::Reverse(false),
            "--peer" => peer = Some(args.next().context("missing Mac IPv4 address")?.parse()?),
            "--interface" => device = args.next().context("missing interface name")?,
            "--legacy" => rate = None,
            "--hz" => {
                let hz = args.next().context("missing refresh rate")?.parse::<u8>()?;
                anyhow::ensure!((60..=120).contains(&hz), "expected 60–120 Hz");
                rate = Some(hz);
            }
            "--windowed" => windowed = true,
            "--help" | "-h" => {
                println!(
                    "tidalock [--interface thunderbolt0] [--peer IPv4] [--native | --virtual | --reverse | --reverse-view-only] [--windowed] [--hz 60..120 | --legacy]\ntidalock status [--json]  Show desktop and menu link state\ntidalock connect MODE     Start control, view, built-in or virtual when idle\ntidalock switch MODE      Replace the current desktop\ntidalock disconnect       Stop the managed desktop and retries\ntidalock --send FILE...  Send files or folders to the connected Mac\ntidalock --paste [DIR]  Paste files copied in Finder into DIR (default: current directory)\nF11 toggles fullscreen. Close the window to disconnect."
                );
                return Ok(());
            }
            _ => bail!("unknown option {arg}"),
        }
    }
    let dir = env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(env::var_os("HOME").unwrap()).join(".local/state"))
        .join("tidalock");
    if menu {
        return wire::menu(&device, &dir, peer);
    }
    transfer::recover_incoming(dir.join("incoming"));
    let session = wire::connect(&device, &dir, rate, mode, peer)?;
    if matches!(mode, Mode::Reverse(_)) {
        reverse::share(session)
    } else {
        view(session, windowed)
    }
}

fn report_ready() {
    if let Ok(path) = env::var("DSS_STATUS_FILE")
        && let Ok(mode) = env::var("DSS_MODE")
    {
        let _ = std::fs::write(path, format!("{mode} live\n"));
    }
}
