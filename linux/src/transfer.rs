// The file channel. The Mac app documents and implements the same records in
// Transfer.swift, so change both together.
use crate::wire::Channel;
use anyhow::{Context, Result, anyhow, bail, ensure};
use rustix::fs::{CWD, RenameFlags, renameat_with, statvfs};
use std::{
    collections::HashSet,
    fs::{self, File},
    io::{Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt, symlink},
    path::{Path, PathBuf},
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const CHUNK: usize = 1024 * 1024;
const LIMIT: usize = CHUNK + 1;
const STAGING: &str = ".tidalock-incoming";

#[derive(Clone, Debug, PartialEq)]
enum Record {
    Begin(u64, String),
    Folder(String),
    File {
        path: String,
        size: u64,
        modified: i64,
        executable: bool,
    },
    Link(String, String),
    Data(Vec<u8>),
    End,
    Cancel,
    Done,
    Failed(String),
    Cancelled,
}
impl Record {
    fn encode(&self) -> Vec<u8> {
        match self {
            Self::Begin(total, label) => {
                [&[1], total.to_be_bytes().as_slice(), label.as_bytes()].concat()
            }
            Self::Folder(path) => [&[2], path.as_bytes()].concat(),
            Self::File {
                path,
                size,
                modified,
                executable,
            } => [
                &[3],
                size.to_be_bytes().as_slice(),
                &modified.to_be_bytes(),
                &[u8::from(*executable)],
                path.as_bytes(),
            ]
            .concat(),
            Self::Link(path, target) => [
                &[4],
                (path.len() as u16).to_be_bytes().as_slice(),
                path.as_bytes(),
                target.as_bytes(),
            ]
            .concat(),
            Self::Data(data) => [&[5], data.as_slice()].concat(),
            Self::End => vec![6],
            Self::Cancel => vec![7],
            Self::Done => vec![8],
            Self::Failed(reason) => [&[9], reason.as_bytes()].concat(),
            Self::Cancelled => vec![10],
        }
    }
    fn decode(data: &[u8]) -> Result<Self> {
        let text = |b: &[u8]| String::from_utf8(b.to_vec()).context("invalid text");
        let (kind, rest) = data.split_first().context("empty transfer record")?;
        Ok(match kind {
            1 => {
                let (total, label) = rest.split_first_chunk().context("short record")?;
                Self::Begin(u64::from_be_bytes(*total), text(label)?)
            }
            2 => Self::Folder(text(rest)?),
            3 => {
                let (size, rest) = rest.split_first_chunk().context("short record")?;
                let (modified, rest) = rest.split_first_chunk().context("short record")?;
                let (executable, path) = rest.split_first().context("short record")?;
                Self::File {
                    path: text(path)?,
                    size: u64::from_be_bytes(*size),
                    modified: i64::from_be_bytes(*modified),
                    executable: *executable == 1,
                }
            }
            4 => {
                let (n, rest) = rest.split_first_chunk().context("short record")?;
                let n = u16::from_be_bytes(*n) as usize;
                ensure!(rest.len() >= n, "short record");
                Self::Link(text(&rest[..n])?, text(&rest[n..])?)
            }
            5 => Self::Data(rest.to_vec()),
            6 => Self::End,
            7 => Self::Cancel,
            8 => Self::Done,
            9 => Self::Failed(text(rest)?),
            10 => Self::Cancelled,
            _ => bail!("unknown transfer record"),
        })
    }
}

// Names come from the other computer and must stay below the staging folder.
fn safe(path: &str) -> bool {
    path.len() <= 4096
        && !path.contains('\0')
        && path.split('/').all(|p| !matches!(p, "" | "." | ".."))
}

// "photo.jpg", "photo 2.jpg", "photo 3.jpg"
fn numbered(name: &str, attempt: u32) -> String {
    if attempt < 2 {
        return name.into();
    }
    let path = Path::new(name);
    match (path.file_stem(), path.extension()) {
        (Some(stem), Some(ext)) => format!("{} {attempt}.{}", stem.display(), ext.display()),
        _ => format!("{name} {attempt}"),
    }
}

struct Manifest {
    items: Vec<(PathBuf, Record)>,
    total: u64,
    label: String,
}
impl Manifest {
    fn new(paths: &[PathBuf], check: &dyn Fn() -> Result<()>) -> Result<Self> {
        let mut manifest = Self {
            items: Vec::new(),
            total: 0,
            label: format!("{} items", paths.len()),
        };
        let mut used = HashSet::new();
        for path in paths {
            let name = path
                .file_name()
                .and_then(|n| n.to_str())
                .with_context(|| format!("{} has no usable name", path.display()))?;
            if paths.len() == 1 {
                manifest.label = name.into();
            }
            let mut attempt = 1;
            while !used.insert(numbered(name, attempt).to_lowercase()) {
                attempt += 1;
            }
            // Follow a link the user picked. Links inside folders stay links.
            let source = path
                .canonicalize()
                .with_context(|| path.display().to_string())?;
            manifest.add(source, numbered(name, attempt), check)?;
        }
        ensure!(!manifest.items.is_empty(), "Nothing to send");
        Ok(manifest)
    }
    fn add(&mut self, source: PathBuf, path: String, check: &dyn Fn() -> Result<()>) -> Result<()> {
        check()?;
        let info = fs::symlink_metadata(&source).with_context(|| path.clone())?;
        if info.is_dir() {
            self.items
                .push((source.clone(), Record::Folder(path.clone())));
            let mut children: Vec<_> = fs::read_dir(&source)
                .and_then(|d| d.map(|e| Ok(e?.file_name())).collect())
                .with_context(|| path.clone())?;
            children.sort();
            for child in children {
                let name = child
                    .to_str()
                    .with_context(|| format!("{path} contains a name that isn’t valid text"))?;
                self.add(source.join(name), format!("{path}/{name}"), check)?;
            }
        } else if info.is_file() {
            self.total += info.len();
            let record = Record::File {
                path,
                size: info.len(),
                modified: info.mtime(),
                executable: info.mode() & 0o100 != 0,
            };
            self.items.push((source, record));
        } else if info.is_symlink() {
            let target = fs::read_link(&source)?;
            let target = target.to_str().context("a link isn’t valid text")?.into();
            self.items.push((source, Record::Link(path, target)));
        } // Sockets, pipes and devices have no contents to copy.
        Ok(())
    }
}

// A malformed record. Everything else is a local problem to report.
#[derive(Debug)]
struct Invalid;
impl std::fmt::Display for Invalid {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "invalid file transfer")
    }
}
impl std::error::Error for Invalid {}

#[derive(PartialEq)]
enum Phase {
    Idle,
    Receiving,
    Discarding,
}
struct Receiver {
    folder: PathBuf,
    staged: PathBuf,
    phase: Phase,
    output: Option<(File, SystemTime)>,
    left: u64,
    unclaimed: u64,
    links: Vec<(String, String)>,
    top: Vec<String>,
    label: String,
}
impl Drop for Receiver {
    fn drop(&mut self) {
        self.abort();
    }
}
impl Receiver {
    fn new(folder: PathBuf) -> Self {
        Self {
            staged: folder.join(STAGING),
            folder,
            phase: Phase::Idle,
            output: None,
            left: 0,
            unclaimed: 0,
            links: Vec::new(),
            top: Vec::new(),
            label: String::new(),
        }
    }
    fn abort(&mut self) {
        self.output = None;
        if self.phase == Phase::Receiving {
            let _ = fs::remove_dir_all(&self.staged);
        }
        self.phase = Phase::Idle;
    }
    fn handle(&mut self, record: Record) -> Result<Option<Record>> {
        let last = matches!(record, Record::End | Record::Cancel);
        if self.phase == Phase::Discarding {
            ensure!(!matches!(record, Record::Begin(..)), Invalid);
            if last {
                self.phase = Phase::Idle;
            }
            return Ok(None);
        }
        if record == Record::Cancel && self.phase == Phase::Receiving {
            self.abort();
            return Ok(Some(Record::Cancelled));
        }
        match self.step(record) {
            Ok(done) => Ok(done.then_some(Record::Done)),
            Err(e) => {
                self.abort();
                if e.is::<Invalid>() {
                    return Err(e);
                }
                if !last {
                    self.phase = Phase::Discarding;
                }
                Ok(Some(Record::Failed(format!("{e:#}"))))
            }
        }
    }
    fn step(&mut self, record: Record) -> Result<bool> {
        if let Record::Begin(total, label) = record {
            ensure!(self.phase == Phase::Idle, Invalid);
            self.label = label;
            self.unclaimed = total;
            self.left = 0;
            self.links.clear();
            self.top.clear();
            fs::create_dir_all(&self.folder)?;
            // Left over if Tidalock stopped during an earlier transfer.
            let _ = fs::remove_dir_all(&self.staged);
            fs::create_dir(&self.staged)?;
            self.phase = Phase::Receiving;
            let disk = statvfs(&self.folder)?;
            ensure!(
                total <= disk.f_bavail.saturating_mul(disk.f_frsize),
                "Not enough free space on the other computer."
            );
            return Ok(false);
        }
        ensure!(self.phase == Phase::Receiving, Invalid);
        if let Record::Data(data) = record {
            let (file, _) = self.output.as_mut().context(Invalid)?;
            ensure!(!data.is_empty() && data.len() as u64 <= self.left, Invalid);
            file.write_all(&data)?;
            self.left -= data.len() as u64;
            if self.left == 0 {
                self.finish_file();
            }
            return Ok(false);
        }
        // Every other record needs the previous file to be complete.
        ensure!(self.output.is_none(), Invalid);
        match record {
            Record::Folder(path) => fs::create_dir(self.destination(&path)?).context(path)?,
            Record::File {
                path,
                size,
                modified,
                executable,
            } => {
                ensure!(size <= self.unclaimed, Invalid);
                self.unclaimed -= size;
                let file = fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(if executable { 0o777 } else { 0o666 })
                    .open(self.destination(&path)?)
                    .context(path)?;
                let time = UNIX_EPOCH + Duration::from_secs(modified.max(0) as u64);
                self.output = Some((file, time));
                self.left = size;
                if size == 0 {
                    self.finish_file();
                }
            }
            Record::Link(path, target) => {
                ensure!(!target.is_empty() && !target.contains('\0'), Invalid);
                self.destination(&path)?;
                self.links.push((path, target));
            }
            Record::End => {
                self.finish()?;
                return Ok(true);
            }
            _ => bail!(Invalid),
        }
        Ok(false)
    }
    fn destination(&mut self, path: &str) -> Result<PathBuf> {
        ensure!(safe(path), Invalid);
        if !path.contains('/') {
            self.top.push(path.into());
        }
        Ok(self.staged.join(path))
    }
    fn finish_file(&mut self) {
        if let Some((file, time)) = self.output.take() {
            let _ = file.set_modified(time);
        }
    }
    fn finish(&mut self) -> Result<()> {
        // Links are created last, so nothing can be written through one.
        for (path, target) in &self.links {
            let mut parent = self.staged.clone();
            for part in Path::new(path).parent().into_iter().flatten() {
                parent.push(part);
                let real = fs::symlink_metadata(&parent).is_ok_and(|m| m.is_dir());
                ensure!(real, Invalid);
            }
            symlink(target, self.staged.join(path)).with_context(|| path.clone())?;
        }
        for name in &self.top {
            let mut attempt = 1;
            loop {
                let to = self.folder.join(numbered(name, attempt));
                // Fails instead of replacing something that appeared meanwhile.
                match renameat_with(CWD, self.staged.join(name), CWD, to, RenameFlags::NOREPLACE) {
                    Ok(()) => break,
                    Err(rustix::io::Errno::EXIST) if attempt < 10_000 => attempt += 1,
                    Err(e) => return Err(anyhow!(e).context(name.clone())),
                }
            }
        }
        let _ = fs::remove_dir_all(&self.staged);
        self.phase = Phase::Idle;
        Ok(())
    }
}

pub enum Event {
    Progress(u64, u64),
    Finished(Result<String, String>),
}
struct Job {
    paths: Vec<PathBuf>,
    cancelled: Arc<AtomicBool>,
    events: mpsc::Sender<Event>,
}
#[derive(Default)]
struct State {
    open: bool,
    jobs: Vec<Job>,
    replies: Vec<Record>,
    answer: Option<Record>,
    waiting: bool,
}
// The reader only queues replies and one writer sends everything. Otherwise two
// computers sending at once could each wait for the other to read.
#[derive(Clone, Default)]
pub struct Files(Arc<(Mutex<State>, Condvar)>);

#[derive(Debug)]
struct Stop;
impl std::fmt::Display for Stop {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Transfer cancelled.")
    }
}
impl std::error::Error for Stop {}

const LOST: &str = "The connection was lost. Send the files again.";

impl Files {
    // Setting the flag cancels the transfer.
    pub fn send(&self, paths: Vec<PathBuf>) -> Result<(mpsc::Receiver<Event>, Arc<AtomicBool>)> {
        let mut state = self.0.0.lock().unwrap();
        ensure!(
            state.open,
            "Not connected. On the Mac, turn on Transfer Files in Settings → Clipboard & Files."
        );
        let (events, receiver) = mpsc::channel();
        let cancelled = Arc::new(AtomicBool::new(false));
        state.jobs.push(Job {
            paths,
            cancelled: cancelled.clone(),
            events,
        });
        self.0.1.notify_all();
        Ok((receiver, cancelled))
    }

    pub fn run(
        &self,
        (mut rx, tx): (Channel, Channel),
        folder: PathBuf,
        received: impl Fn(Result<&str, &str>),
    ) -> Result<()> {
        rx.patient()?;
        *self.0.0.lock().unwrap() = State {
            open: true,
            ..State::default()
        };
        let files = self.clone();
        let writer = thread::spawn(move || {
            let mut tx = tx;
            let result = files.write(&mut tx);
            tx.close();
            result
        });
        let mut receiver = Receiver::new(folder);
        let mut read = || -> Result<()> {
            loop {
                let record = Record::decode(&rx.recv(LIMIT)?)?;
                let (lock, wake) = &*self.0;
                if matches!(record, Record::Done | Record::Failed(_) | Record::Cancelled) {
                    let mut state = lock.lock().unwrap();
                    ensure!(state.waiting, Invalid);
                    state.waiting = false;
                    state.answer = Some(record);
                    wake.notify_all();
                } else if let Some(reply) = receiver.handle(record)? {
                    match &reply {
                        Record::Done => received(Ok(&receiver.label)),
                        Record::Failed(reason) => received(Err(reason)),
                        _ => {}
                    }
                    lock.lock().unwrap().replies.push(reply);
                    wake.notify_all();
                }
            }
        };
        let result = read();
        rx.close();
        {
            let mut state = self.0.0.lock().unwrap();
            state.open = false;
            for job in state.jobs.drain(..) {
                let _ = job.events.send(Event::Finished(Err(LOST.into())));
            }
            self.0.1.notify_all();
        }
        let _ = writer.join();
        result
    }

    fn write(&self, tx: &mut Channel) -> Result<()> {
        let (lock, wake) = &*self.0;
        loop {
            let job = {
                let mut state = wake
                    .wait_while(lock.lock().unwrap(), |s| {
                        s.open && s.jobs.is_empty() && s.replies.is_empty()
                    })
                    .unwrap();
                if !state.open {
                    return Ok(());
                }
                if state.replies.is_empty() {
                    state.answer = None;
                    Some(state.jobs.remove(0))
                } else {
                    None
                }
            };
            self.flush(tx)?;
            let Some(job) = job else { continue };
            let result = self.deliver(&job, tx);
            let lost = result.is_err();
            let outcome = match &result {
                Ok(outcome) => outcome.clone(),
                Err(_) => Err(LOST.into()),
            };
            let _ = job.events.send(Event::Finished(outcome));
            if lost {
                return result.map(|_| ());
            }
        }
    }

    fn flush(&self, tx: &mut Channel) -> Result<()> {
        let replies = std::mem::take(&mut self.0.0.lock().unwrap().replies);
        for reply in replies {
            tx.send(&reply.encode())?;
        }
        Ok(())
    }

    // The outer error means the channel failed, the inner one only this batch.
    fn deliver(&self, job: &Job, tx: &mut Channel) -> Result<Result<String, String>> {
        let stopped = || -> Result<()> {
            ensure!(!job.cancelled.load(Ordering::Relaxed), Stop);
            Ok(())
        };
        let manifest = match Manifest::new(&job.paths, &stopped) {
            Ok(m) => m,
            Err(e) => return Ok(Err(format!("{e:#}"))),
        };
        self.0.0.lock().unwrap().waiting = true;
        tx.send(&Record::Begin(manifest.total, manifest.label.clone()).encode())?;
        let mut done = 0;
        let mut percent = None;
        for (source, record) in &manifest.items {
            let mut file = None;
            let mut left = 0;
            if let Record::File { path, size, .. } = record {
                match File::open(source) {
                    Ok(f) => file = Some(f),
                    Err(e) => return self.abandon(tx, format!("{path}: {e}")),
                }
                left = *size;
            }
            let mut begun = false;
            while !begun || left > 0 {
                self.flush(tx)?;
                if stopped().is_err() {
                    return self.abandon(tx, Stop.to_string());
                }
                if self.0.0.lock().unwrap().answer.is_some() {
                    // The Mac has already replied. This ends the batch.
                    tx.send(&Record::Cancel.encode())?;
                    return self.reply(tx, &manifest.label);
                }
                if !begun {
                    tx.send(&record.encode())?;
                    begun = true;
                    continue;
                }
                let mut data = vec![5; 1 + left.min(CHUNK as u64) as usize];
                let read = file
                    .as_mut()
                    .context("missing source")?
                    .read_exact(&mut data[1..]);
                if read.is_err() {
                    let name = source.file_name().unwrap_or_default().display().to_string();
                    return self.abandon(tx, format!("{name} changed while it was being sent."));
                }
                tx.send(&data)?;
                let n = data.len() as u64 - 1;
                left -= n;
                done += n;
                let now = done * 100 / manifest.total.max(1);
                if percent.replace(now) != Some(now) {
                    let _ = job.events.send(Event::Progress(done, manifest.total));
                }
            }
        }
        tx.send(&Record::End.encode())?;
        self.reply(tx, &manifest.label)
    }

    fn abandon(&self, tx: &mut Channel, reason: String) -> Result<Result<String, String>> {
        tx.send(&Record::Cancel.encode())?;
        // Wait, so this batch's answer can't be taken for the next one's.
        let _ = self.reply(tx, "")?;
        Ok(Err(reason))
    }

    fn reply(&self, tx: &mut Channel, label: &str) -> Result<Result<String, String>> {
        let (lock, wake) = &*self.0;
        loop {
            self.flush(tx)?;
            let state = wake
                .wait_while(lock.lock().unwrap(), |s| {
                    s.open && s.answer.is_none() && s.replies.is_empty()
                })
                .unwrap();
            match &state.answer {
                Some(Record::Failed(reason)) => return Ok(Err(reason.clone())),
                Some(_) => return Ok(Ok(label.into())),
                None => ensure!(state.open, "file channel closed"),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wire::tests::pair;

    fn bytes(n: usize) -> Vec<u8> {
        let mut data = vec![0; n];
        openssl::rand::rand_bytes(&mut data).unwrap();
        data
    }
    fn file(path: &str, size: u64) -> Record {
        Record::File {
            path: path.into(),
            size,
            modified: 0,
            executable: false,
        }
    }
    fn wait(events: mpsc::Receiver<Event>) -> Result<String, String> {
        loop {
            match events.recv_timeout(Duration::from_secs(60)).unwrap() {
                Event::Progress(..) => {}
                Event::Finished(result) => return result,
            }
        }
    }

    // Produced by the Mac app's TransferRecord.
    #[test]
    fn records_match_the_mac() {
        let cases: [(Record, &[u8]); 4] = [
            (
                Record::Begin(258, "é".into()),
                b"\x01\0\0\0\0\0\0\x01\x02\xc3\xa9",
            ),
            (
                Record::File {
                    path: "a/b".into(),
                    size: 5,
                    modified: -3,
                    executable: true,
                },
                b"\x03\0\0\0\0\0\0\0\x05\xff\xff\xff\xff\xff\xff\xff\xfd\x01a/b",
            ),
            (
                Record::Link("a/l".into(), "../b".into()),
                b"\x04\0\x03a/l../b",
            ),
            (Record::Failed("full".into()), b"\x09full"),
        ];
        for (record, wire) in cases {
            assert_eq!(record.encode(), wire);
            assert_eq!(Record::decode(wire).unwrap(), record);
        }
        for bad in [
            &b""[..],
            b"\0",
            b"\x01\0",
            b"\x04\0\x09a",
            b"\x02\xff",
            b"\x0b",
        ] {
            assert!(Record::decode(bad).is_err());
        }
    }

    #[test]
    fn unsafe_names_and_claims_are_rejected() {
        let root = tempfile::tempdir().unwrap();
        let folder = root.path().join("in");
        for path in ["", "/etc/x", "../x", "a/../../x", "a//b", "a/", ".", "a\0b"] {
            let mut r = Receiver::new(folder.clone());
            r.handle(Record::Begin(0, String::new())).unwrap();
            assert!(r.handle(file(path, 0)).is_err(), "{path:?}");
        }
        let link = |p: &str| Record::Link(p.into(), root.path().to_str().unwrap().into());
        let mut r = Receiver::new(folder.clone());
        r.handle(Record::Begin(0, String::new())).unwrap();
        r.handle(link("l")).unwrap();
        r.handle(link("l/escaped")).unwrap();
        assert!(r.handle(Record::End).is_err());
        r.handle(Record::Begin(0, String::new())).unwrap();
        r.handle(link("l")).unwrap();
        // The folder for this file was never created.
        assert!(matches!(
            r.handle(file("l/escaped", 0)).unwrap(),
            Some(Record::Failed(_))
        ));
        assert_eq!(r.handle(Record::End).unwrap(), None);
        r.handle(Record::Begin(4, String::new())).unwrap();
        assert!(r.handle(file("a", 5)).is_err());
        assert!(matches!(
            r.handle(Record::Begin(u64::MAX, String::new())).unwrap(),
            Some(Record::Failed(_))
        ));
        drop(r);
        assert_eq!(fs::read_dir(&folder).unwrap().count(), 0);
        assert!(!root.path().join("escaped").exists());
    }

    #[test]
    fn both_directions_cancel_and_disconnect() {
        let root = tempfile::tempdir().unwrap();
        let source = root.path().join("source");
        fs::create_dir_all(source.join("app/bin/empty")).unwrap();
        let data = bytes(9 * CHUNK + 7);
        fs::write(source.join("photo.jpg"), &data).unwrap();
        fs::write(source.join("app/bin/tool"), "x").unwrap();
        let mode = std::os::unix::fs::PermissionsExt::from_mode(0o755);
        fs::set_permissions(source.join("app/bin/tool"), mode).unwrap();
        symlink("bin/tool", source.join("app/run")).unwrap();
        let (a, b) = (Files::default(), Files::default());
        let (one, two) = pair(b"DSF1", b"DSF1", [7; 64], [7; 64]).unwrap();
        let threads: Vec<_> = [(a.clone(), one, "a"), (b.clone(), two, "b")]
            .into_iter()
            .map(|(files, link, name)| {
                let folder = root.path().join(name);
                thread::spawn(move || files.run(link, folder, |_| {}))
            })
            .collect();
        while !(a.0.0.lock().unwrap().open && b.0.0.lock().unwrap().open) {
            thread::sleep(Duration::from_millis(1));
        }
        let items = vec![source.join("photo.jpg"), source.join("app")];
        for _ in 0..2 {
            let first = a.send(items.clone()).unwrap().0;
            let second = b.send(items.clone()).unwrap().0;
            assert_eq!(wait(first).unwrap(), "2 items");
            assert_eq!(wait(second).unwrap(), "2 items");
        }
        for folder in ["a", "b"].map(|n| root.path().join(n)) {
            for name in ["photo.jpg", "photo 2.jpg"] {
                assert!(fs::read(folder.join(name)).unwrap() == data);
            }
            let app = folder.join("app 2");
            assert_eq!(
                fs::read_link(app.join("run")).unwrap(),
                Path::new("bin/tool")
            );
            assert!(fs::metadata(app.join("run")).unwrap().mode() & 0o100 != 0);
            assert!(app.join("bin/empty").is_dir());
        }
        let huge = source.join("huge");
        File::create(&huge).unwrap().set_len(8 << 30).unwrap();
        let before = fs::read_dir(root.path().join("b")).unwrap().count();
        let (events, cancel) = a.send(vec![huge.clone()]).unwrap();
        assert!(matches!(events.recv().unwrap(), Event::Progress(..)));
        cancel.store(true, Ordering::Relaxed);
        assert_eq!(wait(events), Err(Stop.to_string()));
        assert!(wait(a.send(vec![source.join("missing")]).unwrap().0).is_err());
        assert_eq!(
            wait(a.send(vec![source.join("app/bin/tool")]).unwrap().0).unwrap(),
            "tool"
        );
        let (events, _) = a.send(vec![huge]).unwrap();
        assert!(matches!(events.recv().unwrap(), Event::Progress(..)));
        // Any malformed record closes the channel.
        b.0.0.lock().unwrap().replies.push(Record::Data(vec![1]));
        b.0.1.notify_all();
        assert_eq!(wait(events), Err(LOST.into()));
        for t in threads {
            assert!(t.join().unwrap().is_err());
        }
        assert!(a.send(items).is_err());
        assert_eq!(
            fs::read_dir(root.path().join("b")).unwrap().count(),
            before + 1
        );
    }
}
