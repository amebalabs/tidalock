use crate::{input::Input, wire::Channel};
use anyhow::{Result, anyhow};
use sdl2::event::Event;
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
    thread,
};

pub enum Message {
    Input(Event),
    Activity(bool),
    // Wakes the writer for a frame ACK. The count lives in Output::decoded.
    Wake,
}

// Frame ACKs overtake queued input. The sender may be waiting for one before
// it transmits the next frame, and handles each input event in between.
#[derive(Clone)]
pub struct Output {
    queue: mpsc::SyncSender<Message>,
    decoded: Arc<AtomicUsize>,
}
impl Output {
    pub fn send(&self, message: Message) -> Result<()> {
        self.queue
            .send(message)
            .map_err(|_| anyhow!("writer stopped"))
    }
    pub fn decoded(&self) -> Result<()> {
        self.decoded.fetch_add(1, Ordering::Release);
        // A full queue already has a message that will wake the writer.
        match self.queue.try_send(Message::Wake) {
            Err(mpsc::TrySendError::Disconnected(_)) => Err(anyhow!("writer stopped")),
            _ => Ok(()),
        }
    }
}

// Only consecutive motion with the same button state can merge. Clicks, keys
// and activity are ordering barriers.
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
fn write(
    queue: &mpsc::Receiver<Message>,
    decoded: &AtomicUsize,
    extent: (u32, u32),
    mut send: impl FnMut(&[u8]) -> Result<()>,
) -> Result<()> {
    let mut input = Input::new(extent);
    let mut pending = None;
    while let Some(mut msg) = pending.take().or_else(|| queue.recv().ok()) {
        if let Message::Input(e @ Event::MouseMotion { .. }) = &mut msg {
            for _ in 0..64 {
                let Ok(next) = queue.try_recv() else { break };
                match &next {
                    Message::Wake => {}
                    Message::Input(other) if merge(e, other) => {}
                    _ => {
                        pending = Some(next);
                        break;
                    }
                }
            }
        }
        // Every wake is preceded by its count, so none can be missed here.
        for _ in 0..decoded.swap(0, Ordering::Acquire) {
            send(&[0])?;
        }
        match msg {
            Message::Wake => {}
            Message::Activity(away) => send(&[if away { 2 } else { 1 }])?,
            Message::Input(e) => {
                if let Some(m) = input.translate(&e) {
                    send(&serde_json::to_vec(&m)?)?
                }
            }
        }
    }
    Ok(())
}
// A single writer owns the GCM counter.
pub fn start(mut tx: Channel, extent: (u32, u32)) -> Output {
    let (send, queue) = mpsc::sync_channel(256);
    let decoded = Arc::new(AtomicUsize::new(0));
    let output = Output {
        queue: send,
        decoded: decoded.clone(),
    };
    thread::spawn(move || {
        if let Err(err) = write(&queue, &decoded, extent, |data| tx.send(data)) {
            eprintln!("Input stream failed: {err}");
        }
        tx.close();
    });
    output
}

#[cfg(test)]
mod tests {
    use super::*;
    use sdl2::mouse::{MouseButton, MouseState};
    fn motion(x: i32, buttons: u32) -> Event {
        Event::MouseMotion {
            timestamp: 0,
            window_id: 1,
            which: 0,
            mousestate: MouseState::from_sdl_state(buttons),
            x,
            y: 1,
            xrel: 2,
            yrel: -1,
        }
    }
    fn click(down: bool) -> Event {
        let (timestamp, window_id, which, clicks, x, y) = (0, 1, 0, 1, 50, 50);
        let mouse_btn = MouseButton::Left;
        if down {
            Event::MouseButtonDown {
                timestamp,
                window_id,
                which,
                mouse_btn,
                clicks,
                x,
                y,
            }
        } else {
            Event::MouseButtonUp {
                timestamp,
                window_id,
                which,
                mouse_btn,
                clicks,
                x,
                y,
            }
        }
    }
    fn queue() -> (Output, mpsc::Receiver<Message>) {
        let (queue, messages) = mpsc::sync_channel(256);
        let decoded = Arc::default();
        (Output { queue, decoded }, messages)
    }
    fn label(data: &[u8]) -> String {
        match data {
            [0] => "ack".into(),
            [1] => "busy".into(),
            [2] => "away".into(),
            _ => {
                let v: serde_json::Value = serde_json::from_slice(data).unwrap();
                v["kind"].as_str().unwrap().into()
            }
        }
    }
    #[test]
    fn acks_overtake_input_without_reordering_it() {
        let (output, messages) = queue();
        output.send(Message::Input(click(true))).unwrap();
        output.send(Message::Input(motion(60, 1))).unwrap();
        output.send(Message::Activity(true)).unwrap();
        output.send(Message::Input(click(false))).unwrap();
        output.decoded().unwrap();
        output.decoded().unwrap();
        let decoded = output.decoded.clone();
        drop(output);
        let mut sent = Vec::new();
        write(&messages, &decoded, (100, 100), |data| {
            sent.push(label(data));
            Ok(())
        })
        .unwrap();
        assert_eq!(sent, ["ack", "ack", "down", "drag", "away", "up"]);
    }
    #[test]
    fn ack_arriving_mid_queue_is_sent_next() {
        let (output, messages) = queue();
        for down in [true, false, true, false] {
            output.send(Message::Input(click(down))).unwrap();
        }
        let decoded = output.decoded.clone();
        let mut output = Some(output);
        let mut sent = Vec::new();
        write(&messages, &decoded, (100, 100), |data| {
            sent.push(label(data));
            if sent.len() == 2 {
                output.take().unwrap().decoded().unwrap();
            }
            Ok(())
        })
        .unwrap();
        assert_eq!(sent, ["down", "up", "ack", "down", "up"]);
    }
    #[test]
    fn acks_neither_block_on_a_full_queue_nor_split_motion() {
        let (output, messages) = queue();
        output.send(Message::Input(motion(1, 0))).unwrap();
        output.decoded().unwrap();
        output.send(Message::Input(motion(3, 0))).unwrap();
        while output.queue.try_send(Message::Activity(false)).is_ok() {}
        output.decoded().unwrap();
        let decoded = output.decoded.clone();
        drop(output);
        let mut sent = Vec::new();
        write(&messages, &decoded, (100, 100), |data| {
            sent.push(label(data));
            Ok(())
        })
        .unwrap();
        assert_eq!(sent[..4], ["ack", "ack", "move", "busy"]);
        assert_eq!(sent.len(), 3 + 253);
    }
    #[test]
    fn ack_wakes_an_idle_writer() {
        let (output, messages) = queue();
        let decoded = output.decoded.clone();
        let (sent, received) = mpsc::channel();
        let writer = thread::spawn(move || {
            write(&messages, &decoded, (100, 100), |data| {
                sent.send(data.to_vec())?;
                Ok(())
            })
        });
        for _ in 0..3 {
            output.decoded().unwrap();
            let data = received.recv_timeout(std::time::Duration::from_secs(5));
            assert_eq!(data.unwrap(), [0]);
        }
        drop(output);
        writer.join().unwrap().unwrap();
    }
    #[test]
    fn coalesce_preserves_distance_and_button_boundaries() {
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
