// Sound and microphone for a Mac viewing Omarchy. The Mac listens only while
// an option is on, so a refused connection means "off". Both channels use the
// Mac-to-Mac format and are bound to the current video session.
use crate::wire::{Channel, Peer};
use anyhow::{Context, Result, ensure};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use std::{
    fs::File,
    io::{ErrorKind, Read, Write},
    os::fd::OwnedFd,
    process::{Child, Command, Stdio},
    thread,
    time::Duration,
};

const RATE: u32 = 48_000;
// 10 ms of Float32, as stereo sound and as a mono microphone.
const SOUND: usize = 480 * 8;
const MICROPHONE: usize = 480 * 4;
const NODE: &str = "tidalock_microphone";

pub fn start(peer: Peer, control: bool) {
    let mic = peer.clone();
    thread::spawn(move || run("Sound", || send_sound(peer.open(b"DSA1", 49381)?, capture)));
    // A microphone is input, so view-only sharing never accepts one.
    if control {
        thread::spawn(move || {
            run("Microphone", || {
                receive_microphone(mic.open(b"DSI1", 49382)?, virtual_microphone)
            })
        });
    }
}

pub fn run(name: &str, channel: impl Fn() -> Result<()>) {
    let mut last = String::new();
    loop {
        if let Err(e) = channel() {
            let off = e
                .downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == ErrorKind::ConnectionRefused);
            let message = if off { String::new() } else { format!("{e:#}") };
            if !message.is_empty() && message != last {
                eprintln!("{name} stopped: {message}");
            }
            last = message;
        }
        thread::sleep(Duration::from_secs(1));
    }
}

// PipeWire's own tools follow device changes. Kill them with the channel so
// the virtual microphone never outlives it.
struct Tool(Child);
impl Drop for Tool {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn pipewire(program: &str, channels: &str, args: &[&str]) -> Command {
    let mut c = Command::new(program);
    c.args(["--raw", "--format", "f32", "--rate", "48000", "--channels"])
        .args([channels, "--latency", "10ms"])
        .args(args)
        .arg("-");
    c
}

// A passive stream lets an idle sound card suspend.
fn capture() -> Result<(Tool, File)> {
    let mut child = pipewire(
        "pw-record",
        "2",
        &[
            "-P",
            r#"{ stream.capture.sink=true node.passive=true node.name=tidalock_sound node.description="Tidalock Sound" }"#,
        ],
    )
    .stdin(Stdio::null())
    .stdout(Stdio::piped())
    .spawn()
    .context("starting pw-record")?;
    let out = OwnedFd::from(child.stdout.take().context("missing pw-record output")?);
    let tool = Tool(child);
    // Bound stale sound if the Mac falls behind.
    rustix::pipe::fcntl_setpipe_size(&out, 4 * 4096)?;
    Ok((tool, out.into()))
}

fn virtual_microphone() -> Result<(Tool, File)> {
    let properties = format!(
        r#"{{ media.class=Audio/Source node.name={NODE} node.description="Tidalock Microphone" }}"#
    );
    let mut child = pipewire("pw-cat", "1", &["-p", "--target", "0", "-P", &properties])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .spawn()
        .context("starting pw-cat")?;
    let input = OwnedFd::from(child.stdin.take().context("missing pw-cat input")?);
    let tool = Tool(child);
    rustix::pipe::fcntl_setpipe_size(&input, 2 * 4096)?;
    rustix::io::ioctl_fionbio(&input, true)?;
    thread::spawn(select_once);
    Ok((tool, input.into()))
}

// WirePlumber returns to the previous input when this one disappears and to
// this one when it comes back. Select it once per login, so a different
// choice made later survives reconnects.
fn select_once() {
    let Some(dir) = std::env::var_os("XDG_RUNTIME_DIR") else {
        return;
    };
    let marker = std::path::Path::new(&dir).join("tidalock.microphone");
    if marker.exists() {
        return;
    }
    for _ in 0..20 {
        thread::sleep(Duration::from_millis(100));
        if Command::new("pactl")
            .args(["set-default-source", NODE])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
        {
            let _ = std::fs::write(marker, "");
            return;
        }
    }
    eprintln!("Choose Tidalock Microphone as the input to use the Mac's microphone.");
}

fn send_sound<T>(
    (mut rx, mut tx): (Channel, Channel),
    open: impl FnOnce() -> Result<(T, File)>,
) -> Result<()> {
    tx.send(&[b"PCM1".as_slice(), &RATE.to_be_bytes()].concat())?;
    ensure!(rx.recv(1)? == [0], "Mac could not play sound");
    rx.timeout(Duration::from_secs(2))?;
    let (_tool, mut source) = open()?;
    eprintln!("Sending Omarchy sound to the Mac");
    let mut packet = [0; SOUND];
    let mut filled = 0;
    let mut pending = 0;
    loop {
        let mut ready = [PollFd::new(&source, PollFlags::IN)];
        let quiet = Timespec {
            tv_sec: 0,
            tv_nsec: 200_000_000,
        };
        if poll(&mut ready, Some(&quiet))? == 0 {
            // An idle sound card sends nothing. The Mac expects a record.
            filled = 0;
            tx.send(&[])?;
        } else {
            let n = source.read(&mut packet[filled..])?;
            ensure!(n > 0, "PipeWire stopped capturing");
            filled += n;
            if filled < SOUND {
                continue;
            }
            filled = 0;
            tx.send(&packet)?;
        }
        pending += 1;
        // Acknowledgements limit the amount of stale sound in the TCP buffer.
        if pending >= 4 {
            ensure!(rx.recv(1)? == [0], "invalid sound acknowledgement");
            pending -= 1;
        }
    }
}

fn receive_microphone<T>(
    (mut rx, mut tx): (Channel, Channel),
    open: impl FnOnce() -> Result<(T, File)>,
) -> Result<()> {
    ensure!(
        rx.recv(8)? == [b"MIC1".as_slice(), &RATE.to_be_bytes()].concat(),
        "unsupported microphone format"
    );
    let (_tool, mut sink) = open()?;
    // A headset can take a few seconds to start after this acknowledgement.
    rx.timeout(Duration::from_secs(5))?;
    tx.send(&[0])?;
    let mut started = false;
    loop {
        let packet = rx.recv(MICROPHONE)?;
        ensure!(
            packet.len() == MICROPHONE
                && packet
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .all(|s| f32::from_le_bytes(*s).is_finite()),
            "invalid microphone audio"
        );
        if !started {
            rx.timeout(Duration::from_secs(2))?;
            eprintln!("Receiving the Mac microphone");
            started = true;
        }
        // A packet fits a pipe write whole or not at all. Drop it while no app
        // listens, so a new listener starts with live audio.
        match sink.write(&packet) {
            Ok(n) => ensure!(n == packet.len(), "partial microphone write"),
            Err(e) if e.kind() == ErrorKind::WouldBlock => {}
            Err(e) => return Err(e).context("PipeWire closed the microphone"),
        }
        tx.send(&[0])?;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wire::tests::pair;
    use std::os::fd::AsFd;

    fn pipe() -> (File, File) {
        let (r, w) = rustix::pipe::pipe().unwrap();
        (r.into(), w.into())
    }

    #[test]
    fn sound_is_exact_and_silence_keeps_the_channel_open() {
        let (linux, (mut rx, mut tx)) = pair(b"DSA1", b"DSA1", [7; 64], [7; 64]).unwrap();
        let (source, mut feed) = pipe();
        let sender = thread::spawn(move || send_sound(linux, || Ok(((), source))));
        assert_eq!(rx.recv(8).unwrap(), b"PCM1\x00\x00\xbb\x80");
        tx.send(&[0]).unwrap();
        let samples: Vec<u8> = (0..SOUND * 3).map(|i| (i % 251) as u8).collect();
        // Split writes must not split records.
        for part in samples.chunks(1000) {
            feed.write_all(part).unwrap();
        }
        let mut got = Vec::new();
        while got.len() < samples.len() {
            got.extend(rx.recv(SOUND).unwrap());
            tx.send(&[0]).unwrap();
        }
        assert_eq!(got, samples);
        for _ in 0..5 {
            assert!(rx.recv(SOUND).unwrap().is_empty());
            tx.send(&[0]).unwrap();
        }
        drop(feed);
        assert!(sender.join().unwrap().is_err());
    }

    #[test]
    fn microphone_drops_stale_audio_and_rejects_bad_samples() {
        let (linux, (mut rx, mut tx)) = pair(b"DSI1", b"DSI1", [7; 64], [7; 64]).unwrap();
        let (mut heard, sink) = pipe();
        rustix::pipe::fcntl_setpipe_size(sink.as_fd(), 2 * 4096).unwrap();
        rustix::io::ioctl_fionbio(&sink, true).unwrap();
        let receiver = thread::spawn(move || receive_microphone(linux, || Ok(((), sink))));
        tx.send(b"MIC1\x00\x00\xbb\x80").unwrap();
        assert_eq!(rx.recv(1).unwrap(), [0]);
        // Nothing reads the pipe. Every packet is still acknowledged.
        for n in 0..50u32 {
            tx.send(&(n as f32).to_le_bytes().repeat(480)).unwrap();
            assert_eq!(rx.recv(1).unwrap(), [0]);
        }
        let mut first = [0; MICROPHONE];
        heard.read_exact(&mut first).unwrap();
        assert_eq!(first.to_vec(), 0f32.to_le_bytes().repeat(480));
        tx.send(&f32::NAN.to_le_bytes().repeat(480)).unwrap();
        assert!(receiver.join().unwrap().is_err());
        let mut rest = Vec::new();
        heard.read_to_end(&mut rest).unwrap();
        assert!(rest.len() < 8 * MICROPHONE && rest.len() % MICROPHONE == 0);
    }

    #[test]
    fn audio_is_bound_to_its_channel_and_video_session() {
        assert!(pair(b"DSA1", b"DSI1", [7; 64], [7; 64]).is_err());
        assert!(pair(b"DSI1", b"DSI1", [7; 64], [8; 64]).is_err());
    }

    // Run in a private PipeWire instance, never against the user's devices.
    #[test]
    #[ignore = "requires a disposable PipeWire session"]
    fn pipewire_round_trip() {
        let sources = || {
            let o = Command::new("pactl")
                .args(["list", "short", "sources"])
                .output()
                .unwrap();
            String::from_utf8(o.stdout).unwrap()
        };
        let default = || {
            let o = Command::new("pactl")
                .arg("get-default-source")
                .output()
                .unwrap();
            String::from_utf8(o.stdout).unwrap().trim().to_string()
        };
        let before = default();
        let feed = |ms: u64, mut listener: Option<File>| {
            let (tool, mut mic) = virtual_microphone().unwrap();
            let start = std::time::Instant::now();
            let mut heard = Vec::new();
            for n in 0..ms / 10 {
                // A ramp makes any lost or repeated sample visible.
                let block: Vec<u8> = (0..480u64)
                    .flat_map(|i| (((n * 480 + i) % 48000 + 1) as f32 / 48000.).to_le_bytes())
                    .collect();
                let _ = mic.write(&block);
                if let Some(l) = &mut listener {
                    let mut b = [0; 65536];
                    if let Ok(k) = l.read(&mut b) {
                        heard.extend_from_slice(&b[..k]);
                    }
                }
                let next = start + Duration::from_millis(10 * (n + 1));
                thread::sleep(next.saturating_duration_since(std::time::Instant::now()));
            }
            let selected = default();
            drop(tool);
            (heard, selected)
        };
        let mut rec = pipewire("pw-record", "1", &["--target", NODE])
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let out = File::from(OwnedFd::from(rec.stdout.take().unwrap()));
        rustix::io::ioctl_fionbio(&out, true).unwrap();
        let _rec = Tool(rec);
        let (heard, selected) = feed(4000, Some(out));
        assert_eq!(selected, NODE);
        let samples: Vec<i64> = heard
            .as_chunks::<4>()
            .0
            .iter()
            .map(|s| (f32::from_le_bytes(*s) * 48000.).round() as i64)
            .filter(|s| *s != 0)
            .collect();
        let breaks = samples
            .windows(2)
            .filter(|w| w[1] - w[0] != 1 && w[1] - w[0] != -47999)
            .count();
        eprintln!("{} samples, {breaks} breaks", samples.len());
        assert!(samples.len() > 48000 && breaks < 10);
        thread::sleep(Duration::from_millis(500));
        assert!(!sources().contains(NODE));
        assert_eq!(default(), before);
        // Selected again after a reconnect, unless the user chose another input.
        assert_eq!(feed(800, None).1, NODE);
        thread::sleep(Duration::from_millis(300));
        Command::new("pactl")
            .args(["set-default-source", &before])
            .status()
            .unwrap();
        assert_eq!(feed(800, None).1, before);

        // An idle output sends nothing, then playback arrives.
        let (_tool, mut sound) = capture().unwrap();
        thread::sleep(Duration::from_millis(500));
        let mut play = pipewire("pw-cat", "2", &["-p"])
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        let mut input = play.stdin.take().unwrap();
        let _play = Tool(play);
        thread::spawn(move || {
            let tone = 0.5f32.to_le_bytes().repeat(96000);
            let _ = input.write_all(&tone);
        });
        let mut loud = 0;
        let mut b = [0; SOUND];
        for _ in 0..100 {
            sound.read_exact(&mut b).unwrap();
            loud += b
                .as_chunks::<4>()
                .0
                .iter()
                .filter(|s| (f32::from_le_bytes(**s) - 0.5).abs() < 0.01)
                .count();
        }
        eprintln!("{loud} of 96000 samples captured");
        assert!(loud > 40000);
    }
}
