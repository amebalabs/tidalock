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
        // Momentary Caps from the Karabiner bridge. Let keyd map it like a local key.
        57 => 58,
        64 => 187, // F17
        65 => 83,
        67 => 55,
        69 => 78,
        71 => 69,
        75 => 98,
        76 => 96,
        78 => 74,
        79 => 188, // F18
        80 => 189, // F19
        81 => 117,
        i @ 82..=92 => [82, 79, 80, 81, 75, 76, 77, 71, 190, 72, 73][i as usize - 82],
        93 => 124, // JIS Yen
        94 => 89,  // JIS Ro
        95 => 121, // JIS keypad comma
        i @ 96..=126 => [
            63, 64, 65, 61, 66, 67, 0, 87, 0, 183, 186, 184, 0, 68, 0, 88, 0, 185, 110, 102, 104,
            111, 62, 107, 60, 109, 59, 105, 106, 108, 103,
        ][i as usize - 96],
        _ => 0,
    };
    (code != 0).then_some(code)
}

// Left, right, middle, back and forward. Mice can have more buttons with no
// agreed meaning, so ignore those instead of ending the session.
fn button(mac: u64) -> Option<u32> {
    (mac <= 4).then(|| 272 + mac as u32)
}

// Only passthrough opts into NX_DEVICE* bits. Pointer events may only carry
// the aggregate flag, so preserve the last known side(s) until release.
fn modifiers(flags: u64, physical: bool, held: &BTreeSet<u16>) -> [(u16, bool); 8] {
    let mut keys = [(0, false); 8];
    for (i, (left, right, lmask, rmask)) in [
        (42, 54, 0x02u64, 0x04u64), // Shift
        (29, 97, 0x01, 0x2000),     // Control
        (56, 100, 0x20, 0x40),      // Option
        (125, 126, 0x08, 0x10),     // Command
    ]
    .into_iter()
    .enumerate()
    {
        let down = flags & (1 << (17 + i)) != 0;
        let (l, r) = if !down || !physical {
            (down, false)
        } else if flags & (lmask | rmask) != 0 {
            (flags & lmask != 0, flags & rmask != 0)
        } else {
            let was_right = held.contains(&right);
            (!was_right || held.contains(&left), was_right)
        };
        keys[2 * i] = (left, l);
        keys[2 * i + 1] = (right, r);
    }
    keys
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
        for k in (1..=127).chain(183..=190) {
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
        for (key, down) in modifiers(flags, m["physicalKeys"] == true, &self.keys) {
            self.key(key, down)?;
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
                    if let Some(code) = button(b) {
                        let state = if kind == "down" {
                            self.buttons.insert(code);
                            ButtonState::Pressed
                        } else {
                            self.buttons.remove(&code);
                            ButtonState::Released
                        };
                        self.pointer.button(time, code, state);
                    }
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
        assert_eq!(keycode(57), Some(58));
        assert_eq!(keycode(123), Some(105));
        for (index, mac) in [105, 107, 113, 106, 64, 79, 80, 90].into_iter().enumerate() {
            assert_eq!(keycode(mac), Some(183 + index as u16));
        }
        assert_eq!(keycode(65535), None);
    }
    #[test]
    fn extra_buttons_are_ignored() {
        assert_eq!(button(0), Some(272));
        assert_eq!(button(4), Some(276));
        for extra in [5, 31, u64::MAX] {
            assert_eq!(button(extra), None);
        }
    }
    #[test]
    fn modifier_snapshots() {
        let held = |flags, physical, previous: &[u16]| {
            modifiers(flags, physical, &previous.iter().copied().collect())
                .into_iter()
                .filter_map(|(key, down)| down.then_some(key))
                .collect::<Vec<_>>()
        };
        assert_eq!(held(0x1e2054, false, &[]), [42, 29, 56, 125]);
        assert_eq!(held(0x1e2054, true, &[]), [54, 97, 100, 126]);
        assert_eq!(held(0x20006, true, &[]), [42, 54]);
        assert_eq!(held(0x20004, true, &[42, 54]), [54]);
        assert_eq!(held(0x80000, true, &[100]), [100]);
        assert_eq!(held(0x80000, true, &[56, 100]), [56, 100]);
        assert_eq!(held(0x80000, true, &[]), [56]);
        assert_eq!(held(0x80000, false, &[100]), [56]);
        assert!(held(0x2004, true, &[54, 97]).is_empty());
    }
    #[test]
    #[ignore = "emits Caps Lock and Shift on the active Hyprland session"]
    fn held_caps() {
        let mut control = Control::new().unwrap();
        // Allow the compositor and keyd to attach to the new uinput device.
        std::thread::sleep(std::time::Duration::from_millis(400));
        let down = br#"{"kind":"keyDown","key":57,"flags":0,"physicalKeys":true}"#;
        control.apply(down).unwrap();
        control.apply(down).unwrap();
        control
            .apply(br#"{"kind":"flags","key":60,"flags":131076,"physicalKeys":true}"#)
            .unwrap();
        assert_eq!(control.keys, BTreeSet::from([54, 58]));
        control
            .apply(br#"{"kind":"keyUp","key":57,"flags":131076,"physicalKeys":true}"#)
            .unwrap();
        assert_eq!(control.keys, BTreeSet::from([54]));
        control.apply(down).unwrap();
        control.apply(br#"{"kind":"release"}"#).unwrap();
        assert!(control.keys.is_empty());
    }
    #[test]
    #[ignore = "requires Hyprland virtual pointer and uinput"]
    fn devices() {
        let mut control = Control::new().unwrap();
        control.apply(br#"{"kind":"release"}"#).unwrap();
    }
}
