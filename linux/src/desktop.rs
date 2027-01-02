// Local automation for the same user services as the Omarchy widget. These
// commands never touch discovery, pairing data or a foreground viewer.
use anyhow::{Context, Result, bail};
use std::{env, fs, os::unix::process::CommandExt, path::PathBuf, process::Command};

const MODES: [(&str, &str); 4] = [
    ("control", "reverse"),
    ("view", "watch"),
    ("built-in", "native"),
    ("virtual", "virtual"),
];

fn action(args: &[&str]) -> Result<Vec<&'static str>> {
    match args {
        ["disconnect"] => Ok(vec!["stop"]),
        [verb @ ("connect" | "switch"), name] => {
            let (_, mode) = MODES
                .iter()
                .find(|(label, _)| label == name)
                .context("choose control, view, built-in or virtual")?;
            Ok(if *verb == "connect" {
                vec!["connect", mode]
            } else {
                vec![mode]
            })
        }
        _ => bail!("expected status [--json], connect MODE, switch MODE or disconnect"),
    }
}

fn status(state: &str, link: &str) -> Result<(Option<&'static str>, &'static str, &'static str)> {
    let link = match link.trim() {
        "linked" => "linked",
        "unpaired" => "unpaired",
        "offline" | "" => "offline",
        _ => bail!("unknown menu link state"),
    };
    let state = state.trim();
    if state.is_empty() || state == "idle" {
        return Ok((None, "idle", link));
    }
    let (mode, phase) = state.split_once(' ').context("invalid desktop state")?;
    let (name, _) = MODES
        .iter()
        .find(|(_, unit)| *unit == mode)
        .context("unknown desktop mode")?;
    let phase = ["waiting", "connecting", "live", "retry", "unpaired"]
        .into_iter()
        .find(|&p| p == phase)
        .context("unknown desktop phase")?;
    Ok((Some(name), phase, link))
}

pub fn run(args: &[&str]) -> Result<()> {
    if matches!(args, ["status"] | ["status", "--json"]) {
        let dir = PathBuf::from(env::var_os("XDG_RUNTIME_DIR").context("no user session")?);
        let read = |file| match fs::read_to_string(dir.join(file)) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(String::new()),
            other => other,
        };
        let (mode, phase, link) = status(&read("tidalock.state")?, &read("tidalock.link")?)?;
        if args.len() == 2 {
            println!(
                "{}",
                serde_json::json!({"mode":mode, "phase":phase, "link":link})
            );
        } else {
            println!(
                "{}{} · menu {link}",
                mode.map_or(String::new(), |m| format!("{m} ")),
                phase
            );
        }
        return Ok(());
    }
    let command = action(args)?;
    let controller = PathBuf::from(env::var_os("HOME").context("missing home")?)
        .join(".local/lib/tidalock/tidalockctl");
    // Preserve the controller's exit status for scripts, especially busy (75).
    Err(Command::new(controller).args(command).exec())
        .context("install the Tidalock desktop integration first")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_explicit_local_desktop_actions() {
        for (name, mode) in MODES {
            assert_eq!(action(&["connect", name]).unwrap(), ["connect", mode]);
            assert_eq!(action(&["switch", name]).unwrap(), [mode]);
            assert_eq!(
                status(&format!("{mode} live\n"), "linked\n").unwrap(),
                (Some(name), "live", "linked")
            );
        }
        assert_eq!(action(&["disconnect"]).unwrap(), ["stop"]);
        assert_eq!(status("", "").unwrap(), (None, "idle", "offline"));
        assert_eq!(
            status("watch retry", "offline").unwrap(),
            (Some("view"), "retry", "offline")
        );
        assert!(status("unknown live", "linked").is_err());
        assert!(action(&["switch", "forget"]).is_err());
        assert!(action(&["connect"]).is_err());
        assert!(action(&["disconnect", "extra"]).is_err());
    }
}
