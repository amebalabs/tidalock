use crate::{input::Input, wire::Channel};
use anyhow::Result;
use sdl2::event::Event;
use std::{sync::mpsc, thread};

pub enum Message {
    Input(Event),
    Decoded,
    Activity(bool),
}

// A single writer owns the GCM counter. Only consecutive motion with the
// same button state can merge; clicks, keys and ACKs are ordering barriers.
fn merge(a: &mut Event, b: &Event) -> bool {
    if let (
        Event::MouseMotion {
            x,
            y,
            xrel,
            yrel,
            mousestate,
            ..
        },
        Event::MouseMotion {
            x: nx,
            y: ny,
            xrel: dx,
            yrel: dy,
            mousestate: state,
            ..
        },
    ) = (a, b)
        && mousestate.to_sdl_state() == state.to_sdl_state()
    {
        *x = *nx;
        *y = *ny;
        *xrel = xrel.saturating_add(*dx);
        *yrel = yrel.saturating_add(*dy);
        return true;
    }
    false
}
pub fn start(mut tx: Channel, extent: (u32, u32)) -> mpsc::SyncSender<Message> {
    let (send, queue) = mpsc::sync_channel(256);
    thread::spawn(move || {
        let mut input = Input::new(extent);
        let mut pending = None;
        let mut run = || -> Result<()> {
            while let Some(msg) = pending.take().or_else(|| queue.recv().ok()) {
                match msg {
                    Message::Decoded => tx.send(&[0])?,
                    Message::Activity(away) => tx.send(&[if away { 2 } else { 1 }])?,
                    Message::Input(mut e) => {
                        if matches!(e, Event::MouseMotion { .. }) {
                            for _ in 0..64 {
                                let Ok(next) = queue.try_recv() else { break };
                                if let Message::Input(other) = &next
                                    && merge(&mut e, other)
                                {
                                    continue;
                                }
                                pending = Some(next);
                                break;
                            }
                        }
                        if let Some(m) = input.translate(&e) {
                            tx.send(&serde_json::to_vec(&m)?)?
                        }
                    }
                }
            }
            Ok(())
        };
        if let Err(err) = run() {
            eprintln!("Input stream failed: {err}");
        }
        tx.close();
    });
    send
}

#[cfg(test)]
mod tests {
    use super::*;
    use sdl2::mouse::MouseState;
    #[test]
    fn coalesce_preserves_distance_and_button_boundaries() {
        let motion = |x, buttons| Event::MouseMotion {
            timestamp: 0,
            window_id: 1,
            which: 0,
            mousestate: MouseState::from_sdl_state(buttons),
            x,
            y: 1,
            xrel: 2,
            yrel: -1,
        };
        let mut first = motion(1, 0);
        assert!(merge(&mut first, &motion(3, 0)));
        assert!(matches!(
            first,
            Event::MouseMotion {
                x: 3,
                xrel: 4,
                yrel: -2,
                ..
            }
        ));
        assert!(!merge(&mut first, &motion(5, 1)));
        assert!(!merge(&mut first, &Event::Quit { timestamp: 0 }));
    }
}
