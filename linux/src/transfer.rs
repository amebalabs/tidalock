// The file channel. The Mac app documents and implements the same records in
// Transfer.swift, so change both together.
use crate::wire::Channel;
use anyhow::{Context, Result, anyhow, bail, ensure};
use rustix::fs::{CWD, RenameFlags, renameat_with, statvfs};
use std::{
    collections::HashSet,
    fs::{self, File},
    io::{Read, Write},
    os::unix::{
        ffi::OsStrExt,
        fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt, symlink},
        io::AsRawFd,
    },
    path::{Path, PathBuf},
    sync::{
        Arc, Condvar, Mutex, OnceLock,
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
    Offer(u64),
    Request(u64),
    Expired(u64),
    Paste(u64, u64, String),
    EnableSource,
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
            Self::EnableSource => vec![15],
            Self::End => vec![6],
            Self::Cancel => vec![7],
            Self::Done => vec![8],
            Self::Failed(reason) => [&[9], reason.as_bytes()].concat(),
            Self::Cancelled => vec![10],
            Self::Offer(id) => [&[11], id.to_be_bytes().as_slice()].concat(),
            Self::Request(id) => [&[12], id.to_be_bytes().as_slice()].concat(),
            Self::Expired(id) => [&[13], id.to_be_bytes().as_slice()].concat(),
            Self::Paste(id, total, label) => [
                &[14],
                id.to_be_bytes().as_slice(),
                &total.to_be_bytes(),
                label.as_bytes(),
            ]
            .concat(),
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
            15 if rest.is_empty() => Self::EnableSource,
            11..=14 => {
                let (id, rest) = rest.split_first_chunk().context("short paste record")?;
                let id = u64::from_be_bytes(*id);
                ensure!(id != 0 || *kind == 11, Invalid);
                match kind {
                    11 if rest.is_empty() => Self::Offer(id),
                    12 if rest.is_empty() => Self::Request(id),
                    13 if rest.is_empty() => Self::Expired(id),
                    14 => {
                        let (total, label) =
                            rest.split_first_chunk().context("short paste record")?;
                        Self::Paste(id, u64::from_be_bytes(*total), text(label)?)
                    }
                    _ => bail!(Invalid),
                }
            }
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

// Compare the opened descriptor, not another lookup of the name. Never block
// opening a FIFO substituted between the directory walk and the read.
#[derive(PartialEq)]
struct Identity {
    device: u64,
    inode: u64,
    size: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}
impl Identity {
    fn of(info: &fs::Metadata) -> Self {
        Self {
            device: info.dev(),
            inode: info.ino(),
            size: info.len(),
            modified: (info.mtime(), info.mtime_nsec()),
            changed: (info.ctime(), info.ctime_nsec()),
        }
    }
    fn open(&self, source: &Path) -> Result<File> {
        use rustix::fs::{Mode, OFlags, open};
        let flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK;
        let file = File::from(open(source, flags, Mode::empty())?);
        let info = file.metadata()?;
        ensure!(
            info.is_file() && Self::of(&info) == *self,
            "source file changed"
        );
        Ok(file)
    }
}

struct Manifest {
    items: Vec<(PathBuf, Record, Option<Identity>)>,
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
            check()?;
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
                .push((source.clone(), Record::Folder(path.clone()), None));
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
            self.total = self
                .total
                .checked_add(info.len())
                .context("batch too large")?;
            let record = Record::File {
                path,
                size: info.len(),
                modified: info.mtime(),
                executable: info.mode() & 0o100 != 0,
            };
            self.items.push((source, record, Some(Identity::of(&info))));
        } else if info.is_symlink() {
            let target = fs::read_link(&source)?;
            let target = target.to_str().context("a link isn’t valid text")?.into();
            self.items.push((source, Record::Link(path, target), None));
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

// Only desktop startup installs a journal. Unit receivers never use the user's state.
static INCOMING: OnceLock<File> = OnceLock::new();
const SUFFIX: usize = 16;

fn directory(path: &Path) -> Result<File> {
    use rustix::fs::{Mode, OFlags, ResolveFlags, openat2};
    Ok(File::from(openat2(
        CWD,
        path,
        OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::RDONLY,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )?))
}

fn pinned(dir: &File) -> PathBuf {
    PathBuf::from(format!("/proc/self/fd/{}", dir.as_raw_fd()))
}

fn journal(path: &Path) -> Result<File> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)?;
    let dir = directory(path)?;
    let info = dir.metadata()?;
    ensure!(
        info.uid() == fs::metadata("/proc/self")?.uid() && info.mode() & 0o077 == 0,
        "incoming journal isn't private"
    );
    Ok(dir)
}

pub fn recover_incoming(path: PathBuf) {
    match journal(&path) {
        Ok(dir) => {
            recover(&dir);
            let _ = INCOMING.set(dir);
        }
        Err(e) => eprintln!("File transfer recovery unavailable: {e:#}"),
    }
}

struct Staging {
    device: u64,
    inode: u64,
    entry: Option<(PathBuf, File)>,
}
impl Staging {
    fn track(path: &Path, journal: Option<&File>) -> Result<Self> {
        let info = directory(path)?.metadata()?;
        let mut stage = Self {
            device: info.dev(),
            inode: info.ino(),
            entry: None,
        };
        if let Some(dir) = journal {
            let entry = pinned(dir).join(path.file_name().context("missing staging name")?);
            // Publish only complete, already locked records. Keep the lock through cleanup.
            let mut record = tempfile::NamedTempFile::new_in(pinned(dir))?;
            record.as_file().try_lock()?;
            record.write_all(&stage.device.to_le_bytes())?;
            record.write_all(&stage.inode.to_le_bytes())?;
            record.write_all(path.as_os_str().as_bytes())?;
            let lock = record.persist_noclobber(&entry)?;
            stage.entry = Some((entry, lock));
        }
        Ok(stage)
    }

    fn remove(self, path: &Path) -> Result<()> {
        use rustix::fs::{AtFlags, unlinkat};
        let parent = directory(path.parent().context("missing staging parent")?)?;
        let name = path.file_name().context("missing staging name")?;
        let dir = directory(path)?;
        let info = dir.metadata()?;
        ensure!(
            (info.dev(), info.ino()) == (self.device, self.inode),
            "staging directory changed"
        );
        // Recurse only through the verified descriptor, even if the name is swapped.
        for child in fs::read_dir(pinned(&dir))? {
            let child = child?;
            if child.file_type()?.is_dir() {
                fs::remove_dir_all(child.path())?;
            } else {
                fs::remove_file(child.path())?;
            }
        }
        let current = fs::symlink_metadata(pinned(&parent).join(name))?;
        ensure!(
            (current.dev(), current.ino()) == (self.device, self.inode),
            "staging directory changed"
        );
        unlinkat(&parent, name, AtFlags::REMOVEDIR)?;
        if let Some((entry, lock)) = self.entry {
            let current = fs::symlink_metadata(&entry)?;
            let record = lock.metadata()?;
            if (current.dev(), current.ino()) == (record.dev(), record.ino()) {
                fs::remove_file(entry)?;
            }
        }
        Ok(())
    }
}

fn recover(dir: &File) {
    let Ok(entries) = fs::read_dir(pinned(dir)) else {
        return;
    };
    for entry in entries.flatten() {
        let _ = recover_one(&entry.path());
    }
}

fn recover_one(entry: &Path) -> Result<()> {
    use rustix::fs::{Mode, OFlags, open};
    let name = entry.file_name().context("missing journal name")?;
    let suffix = name
        .as_bytes()
        .strip_prefix(STAGING.as_bytes())
        .context("not a staging record")?;
    ensure!(suffix.len() == SUFFIX && suffix.iter().all(u8::is_ascii_alphanumeric));
    let mut lock = File::from(open(
        entry,
        OFlags::RDWR | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK,
        Mode::empty(),
    )?);
    let info = lock.metadata()?;
    ensure!(
        info.is_file()
            && info.len() <= 16 + 4096
            && info.mode() & 0o077 == 0
            && info.uid() == fs::metadata("/proc/self")?.uid()
    );
    lock.try_lock()?;
    let mut device = [0; 8];
    let mut inode = [0; 8];
    lock.read_exact(&mut device)?;
    lock.read_exact(&mut inode)?;
    let mut bytes = Vec::new();
    Read::by_ref(&mut lock).take(4097).read_to_end(&mut bytes)?;
    let path = Path::new(std::ffi::OsStr::from_bytes(&bytes));
    ensure!(bytes.len() <= 4096 && path.is_absolute() && path.file_name() == Some(name));
    Staging {
        device: u64::from_le_bytes(device),
        inode: u64::from_le_bytes(inode),
        entry: Some((entry.into(), lock)),
    }
    .remove(path)
}

#[derive(PartialEq)]
enum Phase {
    Idle,
    Receiving,
    Discarding,
}
struct Receiver {
    folder: PathBuf,
    paste: Option<Paste>,
    staged: PathBuf,
    staging: Option<Staging>,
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
            staged: PathBuf::new(),
            staging: None,
            paste: None,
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
        if let Some(staging) = self.staging.take() {
            let _ = staging.remove(&self.staged);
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
        if let Some(job) = &self.paste {
            ensure!(!job.cancelled.load(Ordering::Relaxed), Stop);
        }
        if let Record::Begin(total, label) = record {
            ensure!(self.phase == Phase::Idle, Invalid);
            self.label = label;
            self.unclaimed = total;
            self.left = 0;
            self.links.clear();
            self.top.clear();
            if let Some(job) = &self.paste {
                ensure!(!(job.disconnected)(), Stop);
            } else {
                fs::create_dir_all(&self.folder)?;
            }
            // A selected destination may contain a user-owned .tidalock-incoming.
            let temp = tempfile::Builder::new()
                .prefix(STAGING)
                .rand_bytes(SUFFIX)
                .permissions(fs::Permissions::from_mode(0o700))
                .tempdir_in(self.folder.canonicalize()?)?;
            self.staging = Some(Staging::track(temp.path(), INCOMING.get())?);
            self.staged = temp.keep();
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
        // A whole paste can finish between CLI checks, even without any Data.
        if let Some(job) = &self.paste {
            ensure!(
                !job.cancelled.load(Ordering::Relaxed) && !(job.disconnected)(),
                Stop
            );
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
        self.abort();
        Ok(())
    }
}

pub enum Event {
    Progress(u64, u64),
    Finished(Result<String, String>),
}
pub type Selection = Arc<dyn Fn(&dyn Fn() -> Result<()>) -> Result<Vec<PathBuf>> + Send + Sync>;

enum Job {
    Send {
        paths: Vec<PathBuf>,
        cancelled: Arc<AtomicBool>,
        events: mpsc::Sender<Event>,
    },
    Requested(u64),
}
struct Paste {
    id: u64,
    disconnected: Box<dyn Fn() -> bool + Send>,
    folder: PathBuf,
    events: mpsc::Sender<Event>,
    cancelled: Arc<AtomicBool>,
}
#[derive(Default)]
struct State {
    open: bool,
    offer: Option<u64>,
    source_enabled: bool,
    selection: Option<(u64, Selection)>,
    requested: Option<u64>,
    pending: Option<Paste>,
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
    // Activation is per file channel, independent of text clipboard sharing.
    // Discard selections made before activation; never replay them on reconnect.
    pub fn offer(&self, selection: Option<Selection>) {
        let mut state = self.0.0.lock().unwrap();
        if !state.open || !state.source_enabled {
            return;
        }
        let next = selection.and_then(|read| {
            let mut bytes = [0; 8];
            openssl::rand::rand_bytes(&mut bytes).ok()?;
            let id = u64::from_be_bytes(bytes);
            (id != 0).then_some((id, read))
        });
        if next.is_none() && state.selection.is_none() {
            return;
        }
        let id = next.as_ref().map_or(0, |(id, _)| *id);
        state.selection = next;
        state.replies.push(Record::Offer(id));
        self.0.1.notify_all();
    }

    // Setting the flag cancels the transfer.
    pub fn send(&self, paths: Vec<PathBuf>) -> Result<(mpsc::Receiver<Event>, Arc<AtomicBool>)> {
        let mut state = self.0.0.lock().unwrap();
        ensure!(
            state.open,
            "Not connected. On the Mac, turn on Transfer Files in Settings → Clipboard & Files."
        );
        let (events, receiver) = mpsc::channel();
        let cancelled = Arc::new(AtomicBool::new(false));
        state.jobs.push(Job::Send {
            paths,
            cancelled: cancelled.clone(),
            events,
        });
        self.0.1.notify_all();
        Ok((receiver, cancelled))
    }

    pub fn paste(
        &self,
        folder: PathBuf,
        disconnected: impl Fn() -> bool + Send + 'static,
    ) -> Result<(mpsc::Receiver<Event>, Arc<AtomicBool>)> {
        ensure!(
            folder.is_absolute() && folder.is_dir(),
            "Select an existing destination folder."
        );
        let mut state = self.0.0.lock().unwrap();
        ensure!(
            state.open,
            "Turn on Transfer Files on the Mac and connect first."
        );
        ensure!(state.pending.is_none(), "Already waiting for a paste.");
        let id = state
            .offer
            .context("Turn on Share Copied Files on the Mac and copy in Finder first.")?;
        let (events, receiver) = mpsc::channel();
        let cancelled = Arc::new(AtomicBool::new(false));
        state.pending = Some(Paste {
            id,
            disconnected: Box::new(disconnected),
            folder,
            events,
            cancelled: cancelled.clone(),
        });
        state.replies.push(Record::Request(id));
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
        let result = self.read(&mut rx, &folder, received);
        rx.close();
        {
            let mut state = self.0.0.lock().unwrap();
            state.open = false;
            state.source_enabled = false;
            state.offer = None;
            state.pending = None;
            state.selection = None;
            state.requested = None;
            for job in state.jobs.drain(..) {
                if let Job::Send { events, .. } = job {
                    let _ = events.send(Event::Finished(Err(LOST.into())));
                }
            }
            self.0.1.notify_all();
        }
        let _ = writer.join();
        result
    }

    fn read(
        &self,
        rx: &mut Channel,
        downloads: &Path,
        received: impl Fn(Result<&str, &str>),
    ) -> Result<()> {
        let (lock, wake) = &*self.0;
        let mut receiver = Receiver::new(downloads.into());
        let mut done = 0;
        let mut size = 0;
        loop {
            let record = match Record::decode(&rx.recv(LIMIT)?)? {
                Record::Offer(id) => {
                    lock.lock().unwrap().offer = (id != 0).then_some(id);
                    continue;
                }
                Record::Expired(id) => {
                    let mut state = lock.lock().unwrap();
                    let job = state.pending.take().context(Invalid)?;
                    ensure!(job.id == id, Invalid);
                    if state.offer == Some(id) {
                        state.offer = None;
                    }
                    let _ = job.events.send(Event::Finished(Err(
                        "Copy the files again on the Mac.".into(),
                    )));
                    continue;
                }
                Record::Paste(id, total, label) => {
                    ensure!(receiver.phase == Phase::Idle, Invalid);
                    let job = lock.lock().unwrap().pending.take().context(Invalid)?;
                    ensure!(job.id == id, Invalid);
                    receiver = Receiver::new(job.folder.clone());
                    receiver.paste = Some(job);
                    done = 0;
                    size = total;
                    Record::Begin(total, label)
                }
                record @ Record::Begin(..) => {
                    ensure!(receiver.phase == Phase::Idle, Invalid);
                    receiver = Receiver::new(downloads.into());
                    record
                }
                record @ (Record::Done | Record::Failed(_) | Record::Cancelled) => {
                    let mut state = lock.lock().unwrap();
                    ensure!(state.waiting, Invalid);
                    state.waiting = false;
                    state.answer = Some(record);
                    wake.notify_all();
                    continue;
                }
                Record::EnableSource => {
                    lock.lock().unwrap().source_enabled = true;
                    continue;
                }
                Record::Request(id) => {
                    let mut state = lock.lock().unwrap();
                    ensure!(state.source_enabled && state.requested.is_none(), Invalid);
                    state.requested = Some(id);
                    wake.notify_all();
                    continue;
                }
                record => record,
            };
            if let (Some(job), Record::Data(data)) = (&receiver.paste, &record) {
                done += data.len() as u64;
                let _ = job.events.send(Event::Progress(done, size));
            }
            if let Some(reply) = receiver.handle(record)? {
                if let Some(job) = receiver.paste.take() {
                    let result = match &reply {
                        Record::Done => Ok(receiver.label.clone()),
                        Record::Failed(reason) => Err(reason.clone()),
                        _ => Err(Stop.to_string()),
                    };
                    let _ = job.events.send(Event::Finished(result));
                } else {
                    match &reply {
                        Record::Done => received(Ok(&receiver.label)),
                        Record::Failed(reason) => received(Err(reason)),
                        _ => {}
                    }
                }
                lock.lock().unwrap().replies.push(reply);
                wake.notify_all();
            }
        }
    }

    fn write(&self, tx: &mut Channel) -> Result<()> {
        let (lock, wake) = &*self.0;
        loop {
            let job = {
                let mut state = wake
                    .wait_while(lock.lock().unwrap(), |s| {
                        s.open && s.jobs.is_empty() && s.requested.is_none() && s.replies.is_empty()
                    })
                    .unwrap();
                if !state.open {
                    return Ok(());
                }
                if state.replies.is_empty() {
                    state.answer = None;
                    Some(match state.requested.take() {
                        Some(id) => Job::Requested(id),
                        None => state.jobs.remove(0),
                    })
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
            if let Job::Send { events, .. } = job {
                let _ = events.send(Event::Finished(outcome));
            }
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
        let check = |state: &State, preparing: bool| -> Result<()> {
            ensure!(state.open, Stop);
            match job {
                Job::Send { cancelled, .. } => ensure!(!cancelled.load(Ordering::Relaxed), Stop),
                Job::Requested(id) if preparing => {
                    ensure!(state.selection.as_ref().is_some_and(|(n, _)| n == id), Stop);
                }
                // A later copy retires the offer, not an accepted transfer.
                // Opting out closes the file channel and stops both.
                Job::Requested(_) => ensure!(state.source_enabled, Stop),
            }
            Ok(())
        };
        let prepare = || -> Result<Manifest> {
            let stopped = || check(&self.0.0.lock().unwrap(), true);
            let copied;
            let paths = match job {
                Job::Send { paths, .. } => paths,
                Job::Requested(_) => {
                    let read = {
                        let state = self.0.0.lock().unwrap();
                        check(&state, true)?;
                        state.selection.as_ref().context(Stop)?.1.clone()
                    };
                    copied = read(&stopped)?;
                    &copied
                }
            };
            let manifest = Manifest::new(paths, &stopped)?;
            // Commit to Paste only if this is still the current selection. From
            // here on cancellation ends the batch with Cancel, not Expired.
            let mut state = self.0.0.lock().unwrap();
            check(&state, true)?;
            state.waiting = true;
            Ok(manifest)
        };
        let manifest = match prepare() {
            Ok(m) => m,
            Err(e) => {
                if let Job::Requested(id) = job {
                    tx.send(&Record::Expired(*id).encode())?;
                }
                return Ok(Err(format!("{e:#}")));
            }
        };
        let start = match job {
            Job::Send { .. } => Record::Begin(manifest.total, manifest.label.clone()),
            Job::Requested(id) => Record::Paste(*id, manifest.total, manifest.label.clone()),
        };
        tx.send(&start.encode())?;
        let stopped = || check(&self.0.0.lock().unwrap(), false);
        let mut done = 0;
        let mut percent = None;
        for (source, record, identity) in &manifest.items {
            if stopped().is_err() {
                return self.abandon(tx, Stop.to_string());
            }
            let mut file = None;
            let mut left = 0;
            if let Record::File { path, size, .. } = record {
                let identity = identity.as_ref().context("missing file identity")?;
                match identity.open(source) {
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
                if stopped().is_err() {
                    return self.abandon(tx, Stop.to_string());
                }
                tx.send(&data)?;
                let n = data.len() as u64 - 1;
                left -= n;
                done += n;
                let now = u128::from(done) * 100 / u128::from(manifest.total.max(1));
                if percent.replace(now) != Some(now)
                    && let Job::Send { events, .. } = job
                {
                    let _ = events.send(Event::Progress(done, manifest.total));
                }
            }
        }
        if stopped().is_err() {
            return self.abandon(tx, Stop.to_string());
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
                Some(Record::Cancelled) => return Ok(Err(Stop.to_string())),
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
        let cases: [(Record, &[u8]); 9] = [
            (Record::EnableSource, b"\x0f"),
            (Record::Offer(0), b"\x0b\0\0\0\0\0\0\0\0"),
            (Record::Request(1), b"\x0c\0\0\0\0\0\0\0\x01"),
            (Record::Expired(2), b"\x0d\0\0\0\0\0\0\0\x02"),
            (
                Record::Paste(3, 258, "é".into()),
                b"\x0e\0\0\0\0\0\0\0\x03\0\0\0\0\0\0\x01\x02\xc3\xa9",
            ),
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
            b"\x0f\0",
        ] {
            assert!(Record::decode(bad).is_err());
        }
    }

    #[test]
    fn manifest_rejects_replaced_and_changed_files() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("file");
        let moved = dir.path().join("original");
        fs::write(&path, b"abc").unwrap();
        let snapshot = || {
            let mut manifest = Manifest::new(std::slice::from_ref(&path), &|| Ok(())).unwrap();
            manifest.items.pop().unwrap().2.unwrap()
        };
        let original = snapshot();
        original.open(&path).unwrap();
        fs::rename(&path, &moved).unwrap();
        fs::write(&path, b"xyz").unwrap();
        assert!(original.open(&path).is_err());
        let replacement = snapshot();
        fs::write(&path, b"changed").unwrap();
        assert!(replacement.open(&path).is_err());
        fs::remove_file(&path).unwrap();
        symlink(&moved, &path).unwrap();
        let target = Identity::of(&fs::metadata(&moved).unwrap());
        assert!(target.open(&path).is_err());
    }

    #[test]
    fn recovery_only_removes_abandoned_staging() {
        let root = tempfile::tempdir().unwrap();
        let dir = journal(&root.path().join("incoming")).unwrap();
        let target = root.path().join(std::ffi::OsStr::from_bytes(b"dest\xff"));
        fs::create_dir(&target).unwrap();
        let make = || {
            tempfile::Builder::new()
                .prefix(STAGING)
                .rand_bytes(SUFFIX)
                .tempdir_in(&target)
                .unwrap()
                .keep()
        };
        let lookalike = make();
        let active = make();
        let partial = active.join("partial");
        fs::write(&partial, b"data").unwrap();
        let lock = Staging::track(&active, Some(&dir)).unwrap();
        recover(&dir);
        assert!(partial.exists());
        drop(lock); // Process exit releases the lock without running Receiver::abort.
        recover(&dir);
        assert!(!active.exists());
        assert!(lookalike.is_dir());
        assert_eq!(fs::read_dir(pinned(&dir)).unwrap().count(), 0);

        let normal = make();
        Staging::track(&normal, Some(&dir))
            .unwrap()
            .remove(&normal)
            .unwrap();
        assert!(!normal.exists());
        assert_eq!(fs::read_dir(pinned(&dir)).unwrap().count(), 0);
    }

    #[test]
    fn recovery_rejects_substituted_directories_and_symlinks() {
        let root = tempfile::tempdir().unwrap();
        let dir = journal(&root.path().join("incoming")).unwrap();
        let stage = tempfile::Builder::new()
            .prefix(STAGING)
            .rand_bytes(SUFFIX)
            .tempdir_in(root.path())
            .unwrap()
            .keep();
        drop(Staging::track(&stage, Some(&dir)).unwrap());
        let original = root.path().join("original");
        fs::rename(&stage, &original).unwrap();
        fs::create_dir(&stage).unwrap();
        fs::write(stage.join("mine"), b"keep").unwrap();
        recover(&dir);
        assert_eq!(fs::read(stage.join("mine")).unwrap(), b"keep");
        fs::rename(&stage, root.path().join("replacement")).unwrap();
        symlink(&original, &stage).unwrap();
        fs::write(original.join("partial"), b"keep").unwrap();
        recover(&dir);
        assert!(stage.is_symlink());
        assert!(original.join("partial").exists());
    }

    #[test]
    fn source_requires_activation_and_a_current_request() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("private-name");
        let files = Files::default();
        let (linux, (mut rx, mut tx)) = pair(b"DSF1", b"DSF1", [7; 64], [7; 64]).unwrap();
        let worker = files.clone();
        let folder = root.path().join("downloads");
        let running = thread::spawn(move || worker.run(linux, folder, |_| {}));
        let receive = |rx: &mut Channel| Record::decode(&rx.recv(LIMIT).unwrap()).unwrap();
        let offer_id = |rx: &mut Channel| match receive(rx) {
            Record::Offer(id) if id != 0 => id,
            other => panic!("expected opaque offer, got {other:?}"),
        };
        let wait_for = |ready: fn(&State) -> bool| {
            for _ in 0..1000 {
                if ready(&files.0.0.lock().unwrap()) {
                    return;
                }
                thread::sleep(Duration::from_millis(1));
            }
            panic!("file channel not ready");
        };
        wait_for(|s| s.open);
        let read = Arc::new(AtomicBool::new(false));
        let selection: Selection = {
            let read = read.clone();
            let path = path.clone();
            Arc::new(move |_| {
                read.store(true, Ordering::SeqCst);
                Ok(vec![path.clone()])
            })
        };
        files.offer(Some(selection.clone()));
        tx.send(&[15]).unwrap();
        wait_for(|s| s.source_enabled);
        assert!(files.0.0.lock().unwrap().selection.is_none());
        files.offer(Some(selection.clone()));
        let stale = offer_id(&mut rx);
        files.offer(Some(selection));
        let id = offer_id(&mut rx);
        assert_ne!(stale, id);
        tx.send(&Record::Request(stale).encode()).unwrap();
        assert_eq!(receive(&mut rx), Record::Expired(stale));
        assert!(!read.load(Ordering::SeqCst));
        // Not even a manifest can have been built before this point.
        fs::write(&path, b"abc").unwrap();
        tx.send(&Record::Request(id).encode()).unwrap();
        assert_eq!(
            receive(&mut rx),
            Record::Paste(id, 3, "private-name".into())
        );
        assert!(read.load(Ordering::SeqCst));
        assert!(matches!(receive(&mut rx), Record::File { size: 3, .. }));
        assert_eq!(receive(&mut rx), Record::Data(b"abc".to_vec()));
        assert_eq!(receive(&mut rx), Record::End);
        tx.send(&Record::Done.encode()).unwrap();

        // A failed preflight has no Begin/Paste or Cancel, and must leave the
        // channel usable for subsequent requests.
        fs::remove_file(&path).unwrap();
        tx.send(&Record::Request(id).encode()).unwrap();
        assert_eq!(receive(&mut rx), Record::Expired(id));
        files.offer(None);
        assert_eq!(receive(&mut rx), Record::Offer(0));
        tx.send(&Record::Request(id).encode()).unwrap();
        assert_eq!(receive(&mut rx), Record::Expired(id));

        // Exceed socket buffering so the new offer arrives before End. Replacing
        // the clipboard after Paste must not cancel the accepted transfer.
        let size = 32 * CHUNK as u64;
        File::create(&path).unwrap().set_len(size).unwrap();
        files.offer(Some(Arc::new(move |_| Ok(vec![path.clone()]))));
        let id = offer_id(&mut rx);
        tx.send(&Record::Request(id).encode()).unwrap();
        assert_eq!(
            receive(&mut rx),
            Record::Paste(id, size, "private-name".into())
        );
        files.offer(None);
        let mut replaced = false;
        let mut received = 0;
        loop {
            match receive(&mut rx) {
                Record::Offer(0) => replaced = true,
                Record::File { size: n, .. } => assert_eq!(n, size),
                Record::Data(data) => received += data.len() as u64,
                Record::End => break,
                other => panic!("unexpected response after clipboard replacement: {other:?}"),
            }
        }
        assert!(replaced);
        assert_eq!(received, size);
        tx.send(&Record::Done.encode()).unwrap();

        // A copy replaced while the selection owner is responding must expire.
        let (started, reading) = mpsc::channel();
        let slow: Selection = Arc::new(move |check| {
            started.send(()).unwrap();
            loop {
                check()?;
                thread::sleep(Duration::from_millis(1));
            }
        });
        files.offer(Some(slow.clone()));
        let id = offer_id(&mut rx);
        tx.send(&Record::Request(id).encode()).unwrap();
        reading.recv_timeout(Duration::from_secs(5)).unwrap();
        files.offer(None);
        assert_eq!(receive(&mut rx), Record::Expired(id));
        assert_eq!(receive(&mut rx), Record::Offer(0));
        files.offer(Some(slow));
        let id = offer_id(&mut rx);
        tx.send(&Record::Request(id).encode()).unwrap();
        reading.recv_timeout(Duration::from_secs(5)).unwrap();
        rx.close();
        assert!(running.join().unwrap().is_err());
        let state = files.0.0.lock().unwrap();
        assert!(!state.source_enabled && state.selection.is_none());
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
    fn paste_checks_client_before_commit_without_waiting_for_progress() {
        let root = tempfile::tempdir().unwrap();
        for (size, entry) in [
            (0, Record::Folder("folder".into())),
            (0, file("empty", 0)),
            (1, file("regular", 1)),
        ] {
            let closed = Arc::new(AtomicBool::new(false));
            let client = closed.clone();
            let mut receiver = Receiver::new(root.path().into());
            receiver.paste = Some(Paste {
                id: 1,
                folder: root.path().into(),
                events: mpsc::channel().0,
                cancelled: Arc::new(AtomicBool::new(false)),
                disconnected: Box::new(move || client.load(Ordering::Relaxed)),
            });
            assert_eq!(
                receiver.handle(Record::Begin(size, "test".into())).unwrap(),
                None
            );
            assert_eq!(receiver.handle(entry).unwrap(), None);
            if size != 0 {
                assert_eq!(receiver.handle(Record::Data(vec![1])).unwrap(), None);
            }
            closed.store(true, Ordering::Relaxed);
            assert_eq!(
                receiver.handle(Record::End).unwrap(),
                Some(Record::Failed(Stop.to_string()))
            );
            assert_eq!(fs::read_dir(root.path()).unwrap().count(), 0);
        }
    }

    #[test]
    fn paste_requires_a_matching_local_request() {
        let root = tempfile::tempdir().unwrap();
        let target = root.path().join("chosen");
        fs::create_dir(&target).unwrap();
        fs::write(target.join(STAGING), "keep").unwrap();
        let downloads = root.path().join("Downloads");
        let files = Files::default();
        let (linux, (mut rx, mut tx)) = pair(b"DSF1", b"DSF1", [7; 64], [7; 64]).unwrap();
        let worker = files.clone();
        let folder = downloads.clone();
        let running = thread::spawn(move || worker.run(linux, folder, |_| {}));
        let send = |tx: &mut Channel, record: Record| tx.send(&record.encode()).unwrap();
        let receive = |rx: &mut Channel| Record::decode(&rx.recv(LIMIT).unwrap()).unwrap();
        let paste = || files.paste(target.clone(), || false);
        assert!(paste().is_err());
        send(&mut tx, Record::Offer(42));
        for _ in 0..1000 {
            if files.0.0.lock().unwrap().offer == Some(42) {
                break;
            }
            thread::sleep(Duration::from_millis(1));
        }
        let (events, _) = paste().unwrap();
        assert_eq!(receive(&mut rx), Record::Request(42));
        assert!(paste().is_err());
        send(&mut tx, Record::Begin(0, "normal".into()));
        send(&mut tx, file("normal", 0));
        send(&mut tx, Record::End);
        assert_eq!(receive(&mut rx), Record::Done);
        assert!(downloads.join("normal").exists() && !target.join("normal").exists());
        send(&mut tx, Record::Paste(42, 3, "test".into()));
        send(&mut tx, file("test", 3));
        send(&mut tx, Record::Data(b"abc".to_vec()));
        send(&mut tx, Record::End);
        assert_eq!(receive(&mut rx), Record::Done);
        assert_eq!(wait(events).unwrap(), "test");
        assert_eq!(fs::read(target.join("test")).unwrap(), b"abc");
        assert_eq!(fs::read(target.join(STAGING)).unwrap(), b"keep");
        let (events, cancel) = paste().unwrap();
        assert_eq!(receive(&mut rx), Record::Request(42));
        cancel.store(true, Ordering::Relaxed);
        send(&mut tx, Record::Paste(42, 0, "cancel".into()));
        assert!(matches!(receive(&mut rx), Record::Failed(_)));
        send(&mut tx, Record::Cancel);
        assert!(wait(events).is_err());
        let (events, _) = paste().unwrap();
        assert_eq!(receive(&mut rx), Record::Request(42));
        let moved = root.path().join("moved");
        fs::rename(&target, &moved).unwrap();
        send(&mut tx, Record::Paste(42, 0, "missing".into()));
        send(&mut tx, file("missing", 0));
        send(&mut tx, Record::End);
        assert!(matches!(receive(&mut rx), Record::Failed(_)));
        assert!(wait(events).is_err());
        assert!(!target.exists());
        fs::rename(moved, &target).unwrap();
        let (events, _) = paste().unwrap();
        assert_eq!(receive(&mut rx), Record::Request(42));
        send(&mut tx, Record::Expired(42));
        assert!(wait(events).is_err());
        assert!(paste().is_err());
        send(&mut tx, Record::Paste(42, 0, "stale".into()));
        assert!(running.join().unwrap().is_err());
        assert_eq!(fs::read_dir(target).unwrap().count(), 2);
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
