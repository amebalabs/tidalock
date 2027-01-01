use sdl2::{
    event::{Event, WindowEvent},
    keyboard::{Mod, Scancode},
    mouse::{MouseButton, MouseWheelDirection},
};
use serde_json::{Value, json};

// SDL physical scancodes (USB HID) to macOS virtual key codes.
pub fn mac(s: Scancode) -> Option<u8> {
    let code = match s as usize {
        i @ 4..=29 => [
            0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7,
            16, 6,
        ][i - 4],
        i @ 30..=57 => [
            18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 36, 53, 51, 48, 49, 27, 24, 33, 30, 42, 42, 41,
            39, 50, 43, 47, 44, 57,
        ][i - 30],
        i @ 58..=69 => [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111][i - 58],
        i @ 73..=99 => [
            114, 115, 116, 117, 119, 121, 124, 123, 125, 126, 71, 75, 67, 78, 69, 76, 83, 84, 85,
            86, 87, 88, 89, 91, 92, 82, 65,
        ][i - 73],
        100 => 10,
        103 => 81,
        i @ 224..=231 => [59, 56, 58, 55, 62, 60, 61, 54][i - 224],
        _ => return None,
    };
    Some(code)
}
fn flags(m: Mod) -> u32 {
    let mut f = 0;
    for (i, mask) in [
        Mod::CAPSMOD,
        Mod::LSHIFTMOD | Mod::RSHIFTMOD,
        Mod::LCTRLMOD | Mod::RCTRLMOD,
        Mod::LALTMOD | Mod::RALTMOD,
        Mod::LGUIMOD | Mod::RGUIMOD,
    ]
    .into_iter()
    .enumerate()
    {
        if m.intersects(mask) {
            f |= 1 << (16 + i)
        }
    }
    f
}
fn button(b: MouseButton) -> Option<u8> {
    Some(match b {
        MouseButton::Left => 0,
        MouseButton::Right => 1,
        MouseButton::Middle => 2,
        MouseButton::X1 => 3,
        MouseButton::X2 => 4,
        _ => return None,
    })
}

pub struct Input {
    extent: (u32, u32),
    x: f64,
    y: f64,
    mods: u32,
}
impl Input {
    pub fn new(extent: (u32, u32)) -> Self {
        Self {
            extent,
            x: 0.,
            y: 0.,
            mods: 0,
        }
    }
    pub fn translate(&mut self, e: &Event) -> Option<Value> {
        let mut m = json!({"kind":"move","x":0,"y":0,"button":0,"clicks":0,"key":0,"flags":0,"dx":0,"dy":0,"phase":0,"momentum":0,"repeated":false});
        let kind = match *e {
            Event::Window {
                win_event: WindowEvent::FocusLost,
                ..
            } => {
                self.mods = 0;
                "release"
            }
            Event::KeyDown {
                scancode: Some(s),
                keymod,
                repeat,
                ..
            }
            | Event::KeyUp {
                scancode: Some(s),
                keymod,
                repeat,
                ..
            } => {
                self.mods = flags(keymod);
                m["key"] = json!(mac(s)?);
                m["repeated"] = json!(repeat);
                if (224..=231).contains(&(s as i32)) || s == Scancode::CapsLock {
                    "flags"
                } else if matches!(e, Event::KeyDown { .. }) {
                    "keyDown"
                } else {
                    "keyUp"
                }
            }
            Event::MouseMotion {
                x,
                y,
                xrel,
                yrel,
                mousestate,
                ..
            } => {
                self.position(x, y);
                m["dx"] = json!(xrel);
                m["dy"] = json!(yrel);
                if let Some(b) = mousestate.pressed_mouse_buttons().find_map(button) {
                    m["button"] = json!(b);
                    "drag"
                } else {
                    m["cursorShapes"] = json!(true);
                    "move"
                }
            }
            Event::MouseButtonDown {
                x,
                y,
                mouse_btn,
                clicks,
                ..
            }
            | Event::MouseButtonUp {
                x,
                y,
                mouse_btn,
                clicks,
                ..
            } => {
                self.position(x, y);
                m["button"] = json!(button(mouse_btn)?);
                m["clicks"] = json!(clicks);
                if matches!(e, Event::MouseButtonDown { .. }) {
                    "down"
                } else {
                    "up"
                }
            }
            Event::MouseWheel {
                precise_x,
                precise_y,
                direction,
                ..
            } => {
                let scale = if direction == MouseWheelDirection::Flipped {
                    -30.0
                } else {
                    30.0
                };
                m["dx"] = json!(-precise_x * scale);
                m["dy"] = json!(precise_y * scale);
                "scroll"
            }
            _ => return None,
        };
        m["kind"] = json!(kind);
        m["flags"] = json!(self.mods);
        m["x"] = json!(self.x);
        m["y"] = json!(self.y);
        Some(m)
    }
    fn position(&mut self, x: i32, y: i32) {
        self.x = (x as f64 / self.extent.0 as f64).clamp(0., 1.);
        self.y = (y as f64 / self.extent.1 as f64).clamp(0., 1.);
    }
}

#[test]
fn only_ordinary_motion_opts_into_cursor_shapes() {
    let mut input = Input::new((100, 100));
    let motion = |buttons| Event::MouseMotion {
        timestamp: 0,
        window_id: 1,
        which: 0,
        mousestate: sdl2::mouse::MouseState::from_sdl_state(buttons),
        x: 50,
        y: 25,
        xrel: 1,
        yrel: 0,
    };
    let moved = input.translate(&motion(0)).unwrap();
    assert_eq!(moved["kind"], "move");
    assert_eq!(moved["cursorShapes"], true);
    let dragged = input.translate(&motion(1)).unwrap();
    assert_eq!(dragged["kind"], "drag");
    assert!(dragged.get("cursorShapes").is_none());
}
