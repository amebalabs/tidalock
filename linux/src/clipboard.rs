// Plain text only, and only text copied while the Mac has the clipboard channel
// open. The same format as the Mac app's ClipboardSync.
use crate::wire::Channel;
use anyhow::{Context, Result, bail};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use std::{
    collections::HashMap,
    fs::File,
    io::{Read, Write},
    os::fd::{AsFd, OwnedFd},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use wayland_client::{
    Connection, Dispatch, EventQueue, Proxy, QueueHandle,
    backend::ObjectId,
    delegate_noop, event_created_child,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{wl_registry, wl_seat::WlSeat},
};
use wayland_protocols_wlr::data_control::v1::client::{
    zwlr_data_control_device_v1::{self as device, ZwlrDataControlDeviceV1 as Device},
    zwlr_data_control_manager_v1::ZwlrDataControlManagerV1 as Manager,
    zwlr_data_control_offer_v1::{self as offer, ZwlrDataControlOfferV1 as Offer},
    zwlr_data_control_source_v1::{self as source, ZwlrDataControlSourceV1 as Source},
};

const LIMIT: usize = 8 * 1024 * 1024;
const TEXT: u8 = 1;
const TYPES: [&str; 3] = ["text/plain;charset=utf-8", "UTF8_STRING", "text/plain"];
// Marks text that came from the Mac, so it is never sent back.
const OWN: &str = "application/x-tidalock";
// Offered by password managers.
const SECRET: &str = "x-kde-passwordManagerHint";
// Copied files can also offer their paths as text.
const FILES: &str = "text/uri-list";

#[derive(Default)]
struct Shared {
    channel: Option<Channel>,
    // Clipboard managers can copy text again as they store it. One on each
    // computer would otherwise pass the same text back and forth forever.
    last: Vec<u8>,
}

struct State {
    conn: Connection,
    shared: Arc<Mutex<Shared>>,
    offers: HashMap<ObjectId, (Offer, Vec<String>)>,
    // Only the newest copy matters if an app is slow to provide an older one.
    copies: Arc<AtomicU64>,
}

fn choose(types: &[String]) -> Option<&'static str> {
    if types
        .iter()
        .any(|t| [OWN, SECRET, FILES].contains(&t.as_str()))
    {
        return None;
    }
    TYPES.into_iter().find(|t| types.iter().any(|o| o == t))
}

// The app that owns the selection may be slow, or never close its end.
fn read(pipe: OwnedFd) -> Result<Vec<u8>> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut file = File::from(pipe);
    let mut data = vec![TEXT];
    let mut part = [0; 65536];
    loop {
        let left = Timespec::try_from(deadline.saturating_duration_since(Instant::now()))?;
        if poll(&mut [PollFd::new(&file, PollFlags::IN)], Some(&left))? == 0 {
            bail!("the app holding the clipboard did not respond");
        }
        let n = file.read(&mut part)?;
        if n == 0 {
            return Ok(data);
        }
        data.extend_from_slice(&part[..n]);
        if data.len() > LIMIT + 1 {
            bail!("copied text is too large to share");
        }
    }
}

impl State {
    fn selected(&mut self, id: Option<Offer>) {
        let copy = self.copies.fetch_add(1, Ordering::SeqCst) + 1;
        let selected = id.and_then(|o| self.offers.remove(&o.id()));
        for (_, (old, _)) in self.offers.drain() {
            old.destroy();
        }
        let Some((offer, types)) = selected else {
            return;
        };
        if let Some(kind) = choose(&types) {
            if let Ok((reader, writer)) = rustix::pipe::pipe() {
                offer.receive(kind.into(), writer.as_fd());
                let _ = self.conn.flush();
                drop(writer);
                let (shared, copies) = (self.shared.clone(), self.copies.clone());
                thread::spawn(move || match read(reader) {
                    Ok(data) if data.len() > 1 && std::str::from_utf8(&data[1..]).is_ok() => {
                        let mut shared = shared.lock().unwrap();
                        if copies.load(Ordering::SeqCst) != copy || shared.last == data {
                            return;
                        }
                        let Some(channel) = &mut shared.channel else {
                            return;
                        };
                        if channel.send(&data).is_ok() {
                            shared.last = data;
                        } else {
                            channel.close();
                        }
                    }
                    Ok(_) => {}
                    Err(e) => eprintln!("Clipboard not shared: {e}"),
                });
            }
        } else if !types.iter().any(|t| t == OWN) {
            self.shared.lock().unwrap().last.clear();
        }
        offer.destroy();
    }
}

impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        _: &mut Self,
        _: &wl_registry::WlRegistry,
        _: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}
delegate_noop!(State: ignore WlSeat);
delegate_noop!(State: ignore Manager);
impl Dispatch<Device, ()> for State {
    fn event(
        s: &mut Self,
        _: &Device,
        event: device::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            device::Event::DataOffer { id } => {
                s.offers.insert(id.id(), (id, Vec::new()));
            }
            device::Event::Selection { id } => s.selected(id),
            device::Event::PrimarySelection { id: Some(id) } => {
                s.offers.remove(&id.id());
                id.destroy();
            }
            _ => {}
        }
    }
    event_created_child!(State, Device, [device::EVT_DATA_OFFER_OPCODE => (Offer, ())]);
}
impl Dispatch<Offer, ()> for State {
    fn event(
        s: &mut Self,
        offer: &Offer,
        event: offer::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let offer::Event::Offer { mime_type } = event
            && let Some((_, types)) = s.offers.get_mut(&offer.id())
        {
            types.push(mime_type);
        }
    }
}
impl Dispatch<Source, Arc<[u8]>> for State {
    fn event(
        _: &mut Self,
        source: &Source,
        event: source::Event,
        text: &Arc<[u8]>,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            source::Event::Send { mime_type, fd } if mime_type != OWN => {
                let text = text.clone();
                // A slow reader must not hold up the clipboard for everyone else.
                thread::spawn(move || File::from(fd).write_all(&text));
            }
            source::Event::Cancelled => source.destroy(),
            _ => {}
        }
    }
}

#[derive(Clone)]
pub struct Clipboard {
    conn: Connection,
    queue: QueueHandle<State>,
    manager: Manager,
    device: Device,
    shared: Arc<Mutex<Shared>>,
    copies: Arc<AtomicU64>,
}
impl Clipboard {
    pub fn new() -> Result<Self> {
        let (clipboard, mut events, mut state) = Self::with(Connection::connect_to_env()?)?;
        thread::spawn(move || {
            loop {
                if let Err(e) = events.blocking_dispatch(&mut state) {
                    eprintln!("Clipboard sharing stopped: {e}");
                    return;
                }
            }
        });
        Ok(clipboard)
    }
    fn with(conn: Connection) -> Result<(Self, EventQueue<State>, State)> {
        let (globals, mut events) = registry_queue_init::<State>(&conn)?;
        let queue = events.handle();
        let seat: WlSeat = globals.bind(&queue, 1..=1, ())?;
        let manager: Manager = globals
            .bind(&queue, 1..=2, ())
            .context("the compositor doesn’t support wlr-data-control")?;
        let device = manager.get_data_device(&seat, &queue, ());
        let shared = Arc::new(Mutex::new(Shared::default()));
        let mut state = State {
            conn: conn.clone(),
            shared: shared.clone(),
            offers: HashMap::new(),
            copies: Arc::default(),
        };
        // Receives the current selection, which is not shared.
        events.roundtrip(&mut state)?;
        let clipboard = Self {
            conn,
            queue,
            manager,
            device,
            shared,
            copies: state.copies.clone(),
        };
        Ok((clipboard, events, state))
    }
    fn set(&self, record: Vec<u8>) -> Result<()> {
        let source = self
            .manager
            .create_data_source(&self.queue, Arc::from(&record[1..]));
        for kind in TYPES.into_iter().chain(["STRING", "TEXT", OWN]) {
            source.offer(kind.into());
        }
        self.shared.lock().unwrap().last = record;
        self.device.set_selection(Some(&source));
        Ok(self.conn.flush()?)
    }
    pub fn run(&self, (mut rx, tx): (Channel, Channel)) -> Result<()> {
        rx.patient()?;
        {
            let mut shared = self.shared.lock().unwrap();
            // An app may still be providing text copied before this connection.
            self.copies.fetch_add(1, Ordering::SeqCst);
            shared.channel = Some(tx);
        }
        eprintln!("Sharing the clipboard with the Mac");
        let mut receive = || -> Result<()> {
            loop {
                let record = rx.recv(LIMIT + 1)?;
                match record.first() {
                    Some(&TEXT) => {
                        std::str::from_utf8(&record[1..]).context("invalid clipboard text")?;
                        self.set(record)?;
                    }
                    // Later versions can add formats.
                    Some(_) => {}
                    None => bail!("empty clipboard record"),
                }
            }
        };
        let result = receive();
        self.shared.lock().unwrap().channel = None;
        rx.close();
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wire::tests::pair;
    use std::process::{Command, Stdio};

    #[test]
    fn only_shareable_text_is_chosen() {
        let pick =
            |types: &[&str]| choose(&types.iter().map(|t| t.to_string()).collect::<Vec<_>>());
        assert_eq!(pick(&["text/html", "text/plain", TYPES[0]]), Some(TYPES[0]));
        assert_eq!(pick(&["text/plain"]), Some("text/plain"));
        assert_eq!(pick(&["image/png"]), None);
        assert_eq!(pick(&["text/plain", OWN]), None);
        assert_eq!(pick(&["text/plain", SECRET]), None);
        assert_eq!(pick(&["text/plain", "text/uri-list"]), None);
    }

    fn copy(args: &[&str], text: &str) {
        let mut child = Command::new("wl-copy")
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            // It stays in the background to serve the copy.
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut input = child.stdin.take().unwrap();
        input.write_all(text.as_bytes()).unwrap();
        drop(input);
        assert!(child.wait().unwrap().success());
    }
    fn paste() -> String {
        let out = Command::new("wl-paste").arg("-n").output().unwrap();
        String::from_utf8(out.stdout).unwrap()
    }

    #[test]
    #[ignore = "replaces the clipboard, requires a disposable Wayland session and wl-clipboard"]
    fn round_trip() {
        copy(&[], "before connecting");
        let clipboard = Clipboard::new().unwrap();
        let (linux, (mut rx, mut tx)) = pair(b"DSC1", b"DSC1", [7; 64], [7; 64]).unwrap();
        let running = clipboard.clone();
        let thread = thread::spawn(move || running.run(linux));
        while clipboard.shared.lock().unwrap().channel.is_none() {
            thread::sleep(Duration::from_millis(1));
        }
        copy(&[], "héllo");
        assert_eq!(rx.recv(LIMIT).unwrap(), "\x01héllo".as_bytes());
        // Larger than a pipe, so both ends must keep reading.
        let large = "0123456789abcdef".repeat(200_000);
        tx.send(&[&[TEXT], large.as_bytes()].concat()).unwrap();
        thread::sleep(Duration::from_millis(500));
        assert!(paste() == large);
        // Not sent: what the Mac just copied, files, and secrets.
        copy(&[], &large);
        copy(&["-t", "text/uri-list"], "file:///tmp/x");
        copy(&["-t", SECRET], "secret");
        thread::sleep(Duration::from_millis(500));
        copy(&[], &large);
        assert!(rx.recv(LIMIT + 1).unwrap()[1..] == *large.as_bytes());
        copy(&[], "last");
        assert_eq!(rx.recv(LIMIT).unwrap(), b"\x01last");
        rx.close();
        assert!(thread.join().unwrap().is_err());
        assert_eq!(paste(), "last");
    }
}
