// Clipboard and files, in either viewing direction. The Mac listens only while
// an option is on, so its settings decide what is shared.
use crate::{
    audio::run,
    clipboard::Clipboard,
    transfer::{Event, Files},
    wire::Peer,
};
use anyhow::{Context, Result, bail};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use std::{
    env, fs,
    io::{BufRead, BufReader, Read, Write},
    os::unix::{
        ffi::{OsStrExt, OsStringExt},
        net::{UnixListener, UnixStream},
    },
    path::PathBuf,
    process::{Command, Stdio},
    sync::{atomic::Ordering, mpsc::RecvTimeoutError},
    thread,
    time::Duration,
};

pub fn start(peer: Peer) -> Files {
    let files = Files::default();
    let (link, transfers) = (peer.clone(), files.clone());
    thread::spawn(move || {
        run("File transfer", || {
            let channel = link.open(b"DSF1", 49384)?;
            eprintln!("Ready to transfer files with the Mac");
            transfers.run(channel, downloads()?, |result| match result {
                Ok(label) => notify(&format!("Saved {label} in Downloads")),
                Err(reason) => notify(&format!("Couldn’t receive files. {reason}")),
            })
        })
    });
    let source = files.clone();
    thread::spawn(move || match Clipboard::new(source) {
        Ok(clipboard) => run("Clipboard", || clipboard.run(peer.open(b"DSC1", 49383)?)),
        Err(e) => eprintln!("Clipboard sharing unavailable: {e:#}"),
    });
    // Never send a paste destination to an old --send listener: it would
    // interpret the folder itself as an outgoing transfer.
    for command in [CommandKind::Send, CommandKind::Paste] {
        let commands = files.clone();
        thread::spawn(move || {
            if let Err(e) = listen(commands, command) {
                eprintln!("{} unavailable: {e:#}", command.socket());
            }
        });
    }
    files
}

impl Files {
    pub fn send_and_notify(&self, paths: Vec<PathBuf>) {
        let files = self.clone();
        thread::spawn(move || {
            let outcome = files.send(paths).and_then(|(events, _)| {
                for event in events {
                    if let Event::Finished(result) = event {
                        return result.map_err(anyhow::Error::msg);
                    }
                }
                bail!("Transfer stopped")
            });
            match outcome {
                Ok(label) => notify(&format!("Sent {label} to the Mac")),
                Err(e) => notify(&format!("Couldn’t send files. {e}")),
            }
        });
    }
}

fn notify(text: &str) {
    eprintln!("{text}");
    let _ = Command::new("notify-send")
        .args(["--app-name=Tidalock", "Tidalock", text])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

fn downloads() -> Result<PathBuf> {
    let home = PathBuf::from(env::var_os("HOME").context("missing home")?);
    let chosen = Command::new("xdg-user-dir")
        .arg("DOWNLOAD")
        .stderr(Stdio::null())
        .output()
        .ok()
        .map(|o| PathBuf::from(std::ffi::OsString::from_vec(o.stdout.trim_ascii().to_vec())))
        // It prints the home folder itself when none is configured.
        .filter(|p| p.is_absolute() && *p != home);
    Ok(chosen.unwrap_or_else(|| home.join("Downloads")))
}

#[derive(Clone, Copy)]
enum CommandKind {
    Send,
    Paste,
}
impl CommandKind {
    fn socket(self) -> &'static str {
        match self {
            Self::Send => "tidalock.send",
            Self::Paste => "tidalock.paste",
        }
    }
    fn endpoint(self) -> Result<PathBuf> {
        let runtime = env::var_os("XDG_RUNTIME_DIR").context("XDG_RUNTIME_DIR is not set")?;
        Ok(PathBuf::from(runtime).join(self.socket()))
    }
}

// Local requests from `tidalock --send`. The runtime folder is private to the user.
fn listen(files: Files, command: CommandKind) -> Result<()> {
    let path = command.endpoint()?;
    let _ = fs::remove_file(&path);
    for stream in UnixListener::bind(&path)?.incoming() {
        let (stream, files) = (stream?, files.clone());
        thread::spawn(move || {
            let _ = serve(stream, &files, command);
        });
    }
    Ok(())
}

fn disconnected(stream: &UnixStream) -> bool {
    // The CLI half-closes its write side to terminate the request. Only
    // hangup/error, not readable EOF, means it stopped waiting for a reply.
    let mut fds = [PollFd::new(stream, PollFlags::empty())];
    let ready = rustix::io::retry_on_intr(|| poll(&mut fds, Some(&Timespec::default())));
    !matches!(ready, Ok(0))
}

fn serve(mut stream: UnixStream, files: &Files, command: CommandKind) -> Result<()> {
    let mut request = Vec::new();
    stream.read_to_end(&mut request)?;
    let paths = request
        .split(|b| *b == 0)
        .filter(|p| !p.is_empty())
        .map(|p| std::ffi::OsString::from_vec(p.to_vec()).into())
        .collect();
    let job = match command {
        CommandKind::Send => files.send(paths),
        CommandKind::Paste => match paths.as_slice() {
            [folder] => {
                let client = stream.try_clone()?;
                files.paste(folder.clone(), move || disconnected(&client))
            }
            _ => bail!("expected one destination folder"),
        },
    };
    let (events, cancel) = match job {
        Ok(job) => job,
        Err(e) => return Ok(writeln!(stream, "error {e}")?),
    };
    loop {
        let event = match events.recv_timeout(Duration::from_millis(100)) {
            Ok(event) => event,
            Err(RecvTimeoutError::Disconnected) => break,
            Err(RecvTimeoutError::Timeout) => {
                if disconnected(&stream) {
                    cancel.store(true, Ordering::Relaxed);
                    break;
                }
                continue;
            }
        };
        let sent = match event {
            Event::Progress(done, total) => writeln!(stream, "progress {done} {total}"),
            Event::Finished(Ok(label)) => writeln!(stream, "sent {label}"),
            Event::Finished(Err(reason)) => writeln!(stream, "error {reason}"),
        };
        // Ctrl+C in the terminal cancels the transfer.
        if sent.is_err() {
            cancel.store(true, Ordering::Relaxed);
            break;
        }
    }
    Ok(())
}

pub fn send(paths: Vec<PathBuf>) -> Result<()> {
    if paths.is_empty() {
        bail!("missing file to send");
    }
    request(CommandKind::Send, paths)
}

pub fn paste(folder: PathBuf) -> Result<()> {
    request(
        CommandKind::Paste,
        vec![folder.canonicalize().context("Invalid paste destination")?],
    )
}

fn request(command: CommandKind, paths: Vec<PathBuf>) -> Result<()> {
    let mut stream = UnixStream::connect(command.endpoint()?).context(
        "Tidalock isn’t connected with control. Choose a desktop in the Tidalock menu first",
    )?;
    for path in paths {
        let path = std::path::absolute(path)?;
        stream.write_all(path.as_os_str().as_bytes())?;
        stream.write_all(&[0])?;
    }
    stream.shutdown(std::net::Shutdown::Write)?;
    for line in BufReader::new(stream).lines() {
        let line = line?;
        match line.split_once(' ') {
            Some(("progress", value)) => {
                let mut numbers = value.split(' ').filter_map(|n| n.parse::<u64>().ok());
                if let (Some(done), Some(total)) = (numbers.next(), numbers.next()) {
                    eprint!("\r{}%", done * 100 / total.max(1));
                }
            }
            Some(("sent", label)) => {
                let verb = match command {
                    CommandKind::Send => "Sent",
                    CommandKind::Paste => "Pasted",
                };
                eprintln!("\r{verb} {label}");
                return Ok(());
            }
            Some(("error", reason)) => bail!("{reason}"),
            _ => {}
        }
    }
    bail!("Tidalock stopped before the transfer finished")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_eof_is_not_cancellation() {
        let (client, server) = UnixStream::pair().unwrap();
        client.shutdown(std::net::Shutdown::Write).unwrap();
        assert!(!disconnected(&server));
        drop(client);
        assert!(disconnected(&server));
    }
}
