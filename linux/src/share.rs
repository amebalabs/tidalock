// Clipboard and files, in either viewing direction. The Mac listens only while
// an option is on, so its settings decide what is shared.
use crate::{
    audio::run,
    clipboard::Clipboard,
    transfer::{Event, Files},
    wire::Peer,
};
use anyhow::{Context, Result, bail};
use std::{
    env, fs,
    io::{BufRead, BufReader, Read, Write},
    os::unix::{
        ffi::{OsStrExt, OsStringExt},
        net::{UnixListener, UnixStream},
    },
    path::PathBuf,
    process::{Command, Stdio},
    sync::atomic::Ordering,
    thread,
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
    thread::spawn(move || match Clipboard::new() {
        Ok(clipboard) => run("Clipboard", || clipboard.run(peer.open(b"DSC1", 49383)?)),
        Err(e) => eprintln!("Clipboard sharing unavailable: {e:#}"),
    });
    let commands = files.clone();
    thread::spawn(move || {
        if let Err(e) = listen(commands) {
            eprintln!("tidalock --send unavailable: {e:#}");
        }
    });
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

fn endpoint() -> Result<PathBuf> {
    let runtime = env::var_os("XDG_RUNTIME_DIR").context("XDG_RUNTIME_DIR is not set")?;
    Ok(PathBuf::from(runtime).join("tidalock.send"))
}

// Local requests from `tidalock --send`. The runtime folder is private to the user.
fn listen(files: Files) -> Result<()> {
    let path = endpoint()?;
    let _ = fs::remove_file(&path);
    for stream in UnixListener::bind(&path)?.incoming() {
        let (stream, files) = (stream?, files.clone());
        thread::spawn(move || {
            let _ = serve(stream, &files);
        });
    }
    Ok(())
}

fn serve(mut stream: UnixStream, files: &Files) -> Result<()> {
    let mut request = Vec::new();
    stream.read_to_end(&mut request)?;
    let paths = request
        .split(|b| *b == 0)
        .filter(|p| !p.is_empty())
        .map(|p| std::ffi::OsString::from_vec(p.to_vec()).into())
        .collect();
    let (events, cancel) = match files.send(paths) {
        Ok(job) => job,
        Err(e) => return Ok(writeln!(stream, "error {e}")?),
    };
    for event in events {
        let sent = match event {
            Event::Progress(done, total) => writeln!(stream, "progress {done} {total}"),
            Event::Finished(Ok(label)) => writeln!(stream, "sent {label}"),
            Event::Finished(Err(reason)) => writeln!(stream, "error {reason}"),
        };
        // Ctrl+C in the terminal cancels the transfer.
        if sent.is_err() {
            cancel.store(true, Ordering::Relaxed);
        }
    }
    Ok(())
}

pub fn send(paths: Vec<PathBuf>) -> Result<()> {
    if paths.is_empty() {
        bail!("missing file to send");
    }
    let mut stream = UnixStream::connect(endpoint()?).context(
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
                eprintln!("\rSent {label}");
                return Ok(());
            }
            Some(("error", reason)) => bail!("{reason}"),
            _ => {}
        }
    }
    bail!("Tidalock stopped before the transfer finished")
}
