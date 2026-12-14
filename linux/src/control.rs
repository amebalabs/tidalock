use crate::capture::State;
use anyhow::{Context, Result, bail, ensure};
use evdev::{AttributeSet, KeyCode, KeyEvent, uinput::VirtualDevice};
use serde_json::Value;
use std::{collections::BTreeSet, time::Instant};
use wayland_client::{
    Connection, delegate_noop,
    globals::registry_queue_init,
    protocol::wl_pointer::{Axis, ButtonState},
};
use wayland_protocols_wlr::virtual_pointer::v1::client::{
    zwlr_virtual_pointer_manager_v1::ZwlrVirtualPointerManagerV1 as Manager,
    zwlr_virtual_pointer_v1::ZwlrVirtualPointerV1 as Pointer,
};
delegate_noop!(State: ignore Manager);
delegate_noop!(State: ignore Pointer);

// macOS physical key codes to Linux evdev. Modifiers come from the flags
// snapshot so an omitted key-up on a focus transition cannot stick.
fn keycode(mac: u64) -> Option<u16> {
    let code = match mac {
        i @ 0..=53 => [
            30, 31, 32, 33, 35, 34, 44, 45, 46, 47, 86, 48, 16, 17, 18, 19, 21, 20, 2, 3, 4, 5, 7,
            6, 13, 10, 8, 12, 9, 11, 27, 24, 22, 26, 23, 25, 28, 38, 36, 40, 37, 39, 43, 51, 53,
            49, 50, 52, 15, 57, 41, 14, 0, 1,
        ][i as usize],
        65 => 83,
        67 => 55,
        69 => 78,
        71 => 69,
        75 => 98,
        76 => 96,
        78 => 74,
        81 => 117,
        i @ 82..=92 => [82, 79, 80, 81, 75, 76, 77, 71, 0, 72, 73][i as usize - 82],
        i @ 96..=126 => [
            63, 64, 65, 61, 66, 67, 0, 87, 0, 0, 0, 0, 0, 68, 0, 88, 0, 0, 110, 102, 104, 111, 62,
            107, 60, 109, 59, 105, 106, 108, 103,
        ][i as usize - 96],
        _ => 0,
    };
    (code != 0).then_some(code)
}
pub struct Control {
    conn: Connection,
    pointer: Pointer,
    keyboard: VirtualDevice,
    keys: BTreeSet<u16>,
    buttons: BTreeSet<u32>,
    start: Instant,
}
impl Control {
    pub fn new() -> Result<Self> {
        let conn = Connection::connect_to_env()?;
        let (globals, mut queue) = registry_queue_init::<State>(&conn)?;
        let q = queue.handle();
        let manager: Manager = globals.bind(&q, 1..=2, ())?;
        let pointer = manager.create_virtual_pointer(None, &q, ());
        queue.roundtrip(&mut State::default())?;
        let mut keys = AttributeSet::new();
        for k in 1..=127 {
            keys.insert(KeyCode(k));
        }
        let keyboard = VirtualDevice::builder()
            .context(
                "Keyboard control requires /dev/uinput access. Use --reverse-view-only without it",
            )?
            .name("DSS Mac keyboard")
            .with_keys(&keys)?
            .build()?;
        Ok(Self {
            conn,
            pointer,
            keyboard,
            keys: BTreeSet::new(),
            buttons: BTreeSet::new(),
            start: Instant::now(),
        })
    }
    fn key(&mut self, k: u16, down: bool) -> Result<()> {
        let changed = if down {
            self.keys.insert(k)
        } else {
            self.keys.remove(&k)
        };
        if changed {
            self.keyboard
                .emit(&[*KeyEvent::new(KeyCode(k), down.into())])?;
        }
        Ok(())
    }
    fn release(&mut self) -> Result<()> {
        let time = self.start.elapsed().as_millis() as u32;
        for b in std::mem::take(&mut self.buttons) {
            self.pointer.button(time, b, ButtonState::Released);
        }
        self.pointer.frame();
        self.conn.flush()?;
        while let Some(&k) = self.keys.first() {
            self.key(k, false)?;
        }
        Ok(())
    }
    pub fn apply(&mut self, data: &[u8]) -> Result<()> {
        let m: Value = serde_json::from_slice(data)?;
        let kind = m["kind"].as_str().context("missing event kind")?;
        if kind == "release" {
            return self.release();
        }
        let flags = m["flags"].as_u64().context("missing flags")?;
        for (bit, key) in [(17, 42), (18, 29), (19, 56), (20, 125)] {
            self.key(key, flags & (1 << bit) != 0)?;
        }
        let time = self.start.elapsed().as_millis() as u32;
        match kind {
            "flags" => {
                if m["key"] == 57 {
                    self.key(58, true)?;
                    self.key(58, false)?;
                }
            }
            "keyDown" | "keyUp" => {
                if let Some(k) = m["key"].as_u64().and_then(keycode) {
                    self.key(k, kind == "keyDown")?;
                }
            }
            "down" | "up" | "move" | "drag" | "scroll" => {
                let position = |k: &str| -> Result<u32> {
                    let v = m[k].as_f64().context("missing position")?;
                    ensure!((0.0..=1.0).contains(&v), "invalid pointer position");
                    Ok((v * 65535.) as u32)
                };
                self.pointer
                    .motion_absolute(time, position("x")?, position("y")?, 65536, 65536);
                if matches!(kind, "down" | "up") {
                    let b = m["button"].as_u64().context("missing button")?;
                    ensure!(b <= 4, "unsupported pointer button");
                    let code = 272 + b as u32;
                    let state = if kind == "down" {
                        self.buttons.insert(code);
                        ButtonState::Pressed
                    } else {
                        self.buttons.remove(&code);
                        ButtonState::Released
                    };
                    self.pointer.button(time, code, state);
                }
                if kind == "scroll" {
                    for (name, axis) in
                        [("dy", Axis::VerticalScroll), ("dx", Axis::HorizontalScroll)]
                    {
                        let v = m[name].as_f64().context("invalid scroll")?;
                        ensure!(v.abs() <= 65536., "excessive scroll");
                        if v != 0. {
                            self.pointer.axis(time, axis, -v);
                        }
                    }
                }
                self.pointer.frame();
                self.conn.flush()?;
            }
            _ => bail!("unknown input event"),
        }
        Ok(())
    }
}
impl Drop for Control {
    fn drop(&mut self) {
        let _ = self.release();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn key_positions() {
        assert_eq!(keycode(0), Some(30));
        assert_eq!(keycode(123), Some(105));
        assert_eq!(keycode(65535), None);
    }
    #[test]
    #[ignore = "requires Hyprland virtual pointer and uinput"]
    fn devices() {
        let mut control = Control::new().unwrap();
        control.apply(br#"{"kind":"release"}"#).unwrap();
    }
}
