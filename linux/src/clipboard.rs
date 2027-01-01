// Only new copies while connected. Like the other side channels, the Mac's
// settings decide whether to include images. Old peers never send an offer.
use crate::{transfer::Files, wire::Channel};
use anyhow::{Context, Result, bail, ensure};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use std::{
    collections::HashMap,
    fs::File,
    io::{Read, Write},
    os::fd::{AsFd, OwnedFd},
    path::PathBuf,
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
const PNG: u8 = 2;
const OFFER: u8 = 3;
const IMAGE_LIMIT: usize = 32 * 1024 * 1024;
const IMAGE: &str = "image/png";
const TYPES: [&str; 3] = ["text/plain;charset=utf-8", "UTF8_STRING", "text/plain"];
// Marks a copy that came from the Mac, so it is never sent back.
const OWN: &str = "application/x-tidalock";
// Offered by password managers.
const SECRET: &str = "x-kde-passwordManagerHint";
// Copied files can also offer their paths as text.
const FILES: &str = "text/uri-list";

#[derive(Default)]
struct Shared {
    channel: Option<Channel>,
    images: bool,
    // Clipboard managers can store a copy again without the OWN marker.
    last: Vec<u8>,
}

struct State {
    conn: Connection,
    files: Files,
    shared: Arc<Mutex<Shared>>,
    offers: HashMap<ObjectId, (Offer, Vec<String>)>,
    // Only the newest copy matters if an app is slow to provide an older one.
    copies: Arc<AtomicU64>,
}

fn choose(types: &[String], images: bool) -> Option<&'static str> {
    if types
        .iter()
        .any(|t| [OWN, SECRET, FILES].contains(&t.as_str()))
    {
        return None;
    }
    // Prefer editable text over a spreadsheet or rich text preview.
    TYPES
        .into_iter()
        .find(|t| types.iter().any(|o| o == t))
        .or_else(|| (images && types.iter().any(|t| t == IMAGE)).then_some(IMAGE))
}

// Validate without allocating a full decoded 5K frame. Keep the original
// bytes so clipboard managers that re-offer the PNG don't cause an echo.
fn validate_png(data: &[u8]) -> Result<()> {
    ensure!(data.len() <= IMAGE_LIMIT, "clipboard PNG is too large");
    let mut decoder = png::Decoder::new(std::io::Cursor::new(data));
    decoder.set_limits(png::Limits { bytes: IMAGE_LIMIT });
    decoder.set_ignore_text_chunk(true);
    decoder.set_ignore_iccp_chunk(true);
    let mut reader = decoder.read_info()?;
    let info = reader.info();
    ensure!(
        info.animation_control.is_none()
            && info.width <= 8192
            && info.height <= 8192
            && info.width * info.height <= 33_554_432,
        "unsupported clipboard PNG"
    );
    while reader.next_row()?.is_some() {}
    reader.finish()?;
    Ok(())
}

// Keep the Wayland object alive only while this selection can be requested.
struct FileOffer(Offer);
impl Drop for FileOffer {
    fn drop(&mut self) {
        self.0.destroy();
    }
}

fn share_files(types: &[String]) -> bool {
    types.iter().any(|t| t == FILES) && !types.iter().any(|t| t == SECRET || t == OWN)
}

// Reject the whole list rather than silently pasting a subset. Decode once,
// after separating lines and checking the authority. '+' is a literal plus.
fn uri_paths(list: &str) -> Result<Vec<PathBuf>> {
    let mut paths = Vec::new();
    for line in list
        .lines()
        .filter(|s| !s.is_empty() && !s.starts_with('#'))
    {
        ensure!(paths.len() < 4096, "too many copied files");
        let uri = line.strip_prefix("file:").context("not a file URI")?;
        let path = if let Some(rest) = uri.strip_prefix("//") {
            let slash = rest.find('/').context("missing path")?;
            let host = &rest[..slash];
            ensure!(
                host.is_empty() || host.eq_ignore_ascii_case("localhost"),
                "remote file URI"
            );
            &rest[slash..]
        } else {
            uri
        };
        ensure!(
            path.starts_with('/') && !path.starts_with("//"),
            "not a local path"
        );
        let mut bytes = path.bytes();
        let mut decoded = Vec::new();
        while let Some(byte) = bytes.next() {
            match byte {
                b'%' => {
                    let mut digit = || {
                        bytes
                            .next()
                            .and_then(|b| (b as char).to_digit(16))
                            .context("invalid escape")
                    };
                    let value = (digit()? * 16 + digit()?) as u8;
                    ensure!(value != b'/', "encoded separator");
                    decoded.push(value);
                }
                b'?' | b'#' | 0..=31 | 127 => bail!("invalid file URI"),
                _ => decoded.push(byte),
            }
        }
        let path = String::from_utf8(decoded)?;
        ensure!(
            path.len() <= 4096
                && !path.contains('\0')
                && !path.split('/').any(|part| matches!(part, "." | "..")),
            "invalid file path"
        );
        let path = PathBuf::from(path);
        ensure!(path.file_name().is_some(), "missing file name");
        paths.push(path);
    }
    ensure!(!paths.is_empty(), "empty file selection");
    Ok(paths)
}

// The app that owns the selection may be slow, or never close its end.
fn read(pipe: OwnedFd, kind: &str, check: &dyn Fn() -> Result<()>) -> Result<Vec<u8>> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut file = File::from(pipe);
    let (tag, limit) = if kind == IMAGE {
        (PNG, IMAGE_LIMIT)
    } else {
        (TEXT, LIMIT)
    };
    let mut data = vec![tag];
    let mut part = [0; 65536];
    loop {
        check()?;
        let left = deadline.saturating_duration_since(Instant::now());
        ensure!(
            !left.is_zero(),
            "the app holding the clipboard did not respond"
        );
        let timeout = Timespec::try_from(left.min(Duration::from_millis(100)))?;
        if poll(&mut [PollFd::new(&file, PollFlags::IN)], Some(&timeout))? == 0 {
            continue;
        }
        let n = file.read(&mut part)?;
        if n == 0 {
            if tag == PNG {
                validate_png(&data[1..])?;
            } else {
                std::str::from_utf8(&data[1..]).context("invalid clipboard text")?;
            }
            return Ok(data);
        }
        data.extend_from_slice(&part[..n]);
        if data.len() > limit + 1 {
            bail!("clipboard item is too large to share");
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
            self.files.offer(None);
            return;
        };
        if share_files(&types) {
            let conn = self.conn.clone();
            let selection = FileOffer(offer);
            self.files.offer(Some(Arc::new(move |check| {
                check()?;
                let (reader, writer) = rustix::pipe::pipe()?;
                selection.0.receive(FILES.into(), writer.as_fd());
                conn.flush()?;
                drop(writer);
                let data = read(reader, FILES, check)?;
                check()?;
                uri_paths(std::str::from_utf8(&data[1..])?)
            })));
            self.shared.lock().unwrap().last.clear();
            return;
        }
        self.files.offer(None);
        let images = {
            let shared = self.shared.lock().unwrap();
            if shared.channel.is_none() {
                offer.destroy();
                return;
            }
            shared.images
        };
        if let Some(kind) = choose(&types, images) {
            if let Ok((reader, writer)) = rustix::pipe::pipe() {
                offer.receive(kind.into(), writer.as_fd());
                let _ = self.conn.flush();
                drop(writer);
                let (shared, copies) = (self.shared.clone(), self.copies.clone());
                thread::spawn(move || match read(reader, kind, &|| Ok(())) {
                    Ok(data) if data.len() > 1 => {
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
            device::Event::Finished => s.selected(None),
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
        content: &Arc<[u8]>,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            source::Event::Send { mime_type, fd } if mime_type != OWN => {
                let content = content.clone();
                // A slow reader must not hold up the clipboard for everyone else.
                thread::spawn(move || File::from(fd).write_all(&content));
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
    pub fn new(files: Files) -> Result<Self> {
        let (clipboard, mut events, mut state) = Self::with(Connection::connect_to_env()?)?;
        state.files = files;
        thread::spawn(move || {
            loop {
                if let Err(e) = events.blocking_dispatch(&mut state) {
                    state.files.offer(None);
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
            files: Files::default(),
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
        if record[0] == PNG {
            source.offer(IMAGE.into());
        } else {
            for kind in TYPES.into_iter().chain(["STRING", "TEXT"]) {
                source.offer(kind.into());
            }
        }
        source.offer(OWN.into());
        self.shared.lock().unwrap().last = record;
        self.device.set_selection(Some(&source));
        Ok(self.conn.flush()?)
    }
    pub fn run(&self, (mut rx, tx): (Channel, Channel)) -> Result<()> {
        rx.patient()?;
        {
            let mut shared = self.shared.lock().unwrap();
            // An app may still be providing data copied before this connection.
            self.copies.fetch_add(1, Ordering::SeqCst);
            *shared = Shared {
                channel: Some(tx),
                ..Shared::default()
            };
        }
        eprintln!("Sharing the clipboard with the Mac");
        let mut receive = || -> Result<()> {
            let mut images = false;
            loop {
                let limit = if images { IMAGE_LIMIT } else { LIMIT };
                let record = rx.recv(limit + 1)?;
                match record.first() {
                    Some(&OFFER) if record.len() == 1 && !images => {
                        let mut shared = self.shared.lock().unwrap();
                        shared.channel.as_mut().unwrap().send(&[OFFER])?;
                        shared.images = true;
                        images = true;
                    }
                    Some(&PNG) if images => {
                        validate_png(&record[1..])?;
                        self.set(record)?;
                    }
                    Some(&TEXT) => {
                        ensure!(record.len() <= LIMIT + 1, "clipboard text too large");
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
        *self.shared.lock().unwrap() = Shared::default();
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
    fn file_selections_are_private_and_local_only() {
        assert!(share_files(&[FILES.into(), TYPES[0].into()]));
        assert!(!share_files(&[TYPES[0].into()]));
        for excluded in [OWN, SECRET] {
            assert!(!share_files(&[FILES.into(), excluded.into()]));
        }
        let list = "# note\r\nfile:///a%20b+%23%C3%A9\r\n\nfile://localhost/b/\nfile:/%2520";
        assert_eq!(
            uri_paths(list).unwrap(),
            ["/a b+#é", "/b", "/%20"].map(PathBuf::from)
        );
        for invalid in [
            "# empty",
            "file:///",
            "file://host/path",
            "file:relative",
            "file:////server/share",
            "file:///ok\nhttps://example.org/",
            "file:///a%",
            "file:///a%xy",
            "file:///a%FF",
            "file:///a%00b",
            "file:///a%2Fb",
            "file:///a/%2e%2e/b",
            "file:///a?query",
            "file:///a#fragment",
        ] {
            assert!(uri_paths(invalid).is_err(), "{invalid}");
        }
    }

    #[test]
    fn slow_selection_read_stops_when_revoked() {
        let (reader, _writer) = rustix::pipe::pipe().unwrap();
        let first = std::cell::Cell::new(true);
        let error = read(reader, FILES, &|| {
            ensure!(first.replace(false), "revoked");
            Ok(())
        })
        .unwrap_err();
        assert_eq!(error.to_string(), "revoked");
    }

    #[test]
    fn only_shareable_text_is_chosen() {
        let pick = |types: &[&str]| {
            choose(
                &types.iter().map(|t| t.to_string()).collect::<Vec<_>>(),
                false,
            )
        };
        assert_eq!(pick(&["text/html", "text/plain", TYPES[0]]), Some(TYPES[0]));
        assert_eq!(pick(&["text/plain"]), Some("text/plain"));
        assert_eq!(pick(&["image/png"]), None);
        assert_eq!(pick(&["text/plain", OWN]), None);
        assert_eq!(pick(&["text/plain", SECRET]), None);
        assert_eq!(pick(&["text/plain", "text/uri-list"]), None);
    }

    fn image(width: u32) -> Vec<u8> {
        let mut bytes = Vec::new();
        let mut writer = png::Encoder::new(&mut bytes, width, 1)
            .write_header()
            .unwrap();
        writer.write_image_data(&vec![127; width as usize]).unwrap();
        writer.finish().unwrap();
        bytes
    }

    #[test]
    fn images_respect_format_privacy_and_size_limits() {
        let mut types = vec![IMAGE.to_string(), TYPES[0].to_string()];
        assert_eq!(choose(&types, false), Some(TYPES[0]));
        assert_eq!(choose(&types, true), Some(TYPES[0]));
        assert_eq!(choose(&[IMAGE.into()], true), Some(IMAGE));
        assert_eq!(choose(&[IMAGE.into()], false), None);
        for excluded in [SECRET, FILES, OWN] {
            types.push(excluded.into());
            assert_eq!(choose(&types, true), None);
            types.pop();
        }
        let good = image(8192);
        validate_png(&good).unwrap();
        assert!(validate_png(&good[..good.len() / 2]).is_err());
        assert!(validate_png(&image(8193)).is_err());
        assert!(validate_png(b"not png").is_err());
    }

    fn copy(args: &[&str], text: &str) {
        copy_bytes(args, text.as_bytes());
    }
    fn copy_bytes(args: &[&str], bytes: &[u8]) {
        let mut child = Command::new("wl-copy")
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            // It stays in the background to serve the copy.
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut input = child.stdin.take().unwrap();
        input.write_all(bytes).unwrap();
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
        let clipboard = Clipboard::new(Files::default()).unwrap();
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
        // A text-only Mac never gets an image. Opt-in applies only to future copies.
        copy_bytes(&["-t", IMAGE], &image(2));
        thread::sleep(Duration::from_millis(100));
        tx.send(&[OFFER]).unwrap();
        assert_eq!(rx.recv(1).unwrap(), [OFFER]);
        copy_bytes(&["-t", IMAGE], &image(3));
        assert_eq!(rx.recv(LIMIT).unwrap(), [&[PNG][..], &image(3)].concat());
        tx.send(&[&[PNG][..], &image(4)].concat()).unwrap();
        thread::sleep(Duration::from_millis(200));
        let pasted = Command::new("wl-paste")
            .args(["-n", "-t", IMAGE])
            .output()
            .unwrap();
        assert!(pasted.status.success());
        assert_eq!(pasted.stdout, image(4));
        copy_bytes(&["-t", IMAGE], &image(4)); // Clipboard manager echo.
        thread::sleep(Duration::from_millis(100));
        copy(&[], "last");
        assert_eq!(rx.recv(LIMIT).unwrap(), b"\x01last");
        rx.close();
        assert!(thread.join().unwrap().is_err());
        assert_eq!(paste(), "last");
    }
}
