// Only authenticated reverse sessions may request a mode. Hyprland's FALLBACK
// is its emergency output when no real connector is active.
use anyhow::{Context, Result, bail, ensure};
use std::{process::Command, thread, time::Duration};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Mode {
    pub width: u32,
    pub height: u32,
    pub scale: u8,
    pub hz: u8,
}

pub fn valid(width: u32, height: u32) -> bool {
    (1..=8192).contains(&width) && (1..=8192).contains(&height) && width * height <= 33_554_432
}

impl Mode {
    pub fn parse(packet: &[u8]) -> Result<Self> {
        let [b'M', b'O', b'D', b'E', a, b, c, d, scale, hz] = *packet else {
            bail!("invalid Mac display request");
        };
        let width = u16::from_be_bytes([a, b]) as u32;
        let height = u16::from_be_bytes([c, d]) as u32;
        ensure!(
            valid(width, height)
                && width >= 320
                && height >= 320
                && (1..=3).contains(&scale)
                && (24..=120).contains(&hz)
                && width.is_multiple_of(scale.into())
                && height.is_multiple_of(scale.into()),
            "unsupported Mac display mode"
        );
        Ok(Self {
            width,
            height,
            scale,
            hz,
        })
    }

    pub fn configure(self) -> Result<bool> {
        if std::env::var_os("HYPRLAND_INSTANCE_SIGNATURE").is_none() {
            return Ok(false);
        }
        let monitors = read_monitors()?;
        if monitors
            .iter()
            .any(|m| !matches!(m["name"].as_str(), Some("FALLBACK" | "TIDALOCK")))
        {
            if monitors.iter().any(|m| m["name"] == "TIDALOCK") {
                hypr(&["output", "remove", "TIDALOCK"])?;
                thread::sleep(Duration::from_millis(150));
            }
            return Ok(false);
        }
        if !monitors.iter().any(|m| m["name"] == "TIDALOCK") {
            hypr(&["output", "create", "headless", "TIDALOCK"])?;
        }
        // Use a runtime rule only. Keep the virtual monitor alive on disconnect
        // so windows and workspaces have somewhere to stay, even without a cable.
        let lua = format!(
            r#"
          hl.monitor({{ output="TIDALOCK", mode="{}x{}@{}", scale={}, position="auto" }})
          if not tidalock_hotplug then
            tidalock_hotplug = true
            hl.on("monitor.added", function(m)
              if m.name == "TIDALOCK" or m.name == "FALLBACK" then return end
              hl.timer(function()
                local real, virtual = false, false
                for _, output in ipairs(hl.get_monitors()) do
                  if output.name == "TIDALOCK" then virtual = true
                  elseif output.name ~= "FALLBACK" then real = true end
                end
                if real and virtual then hl.exec_cmd("hyprctl output remove TIDALOCK") end
              end, {{type="oneshot",timeout=250}})
            end)
          end"#,
            self.width, self.height, self.hz, self.scale
        );
        hypr(&["eval", &lua])?;
        for _ in 0..25 {
            thread::sleep(Duration::from_millis(80));
            let outputs = read_monitors()?;
            if outputs.len() == 1
                && outputs[0]["name"] == "TIDALOCK"
                && outputs[0]["width"] == self.width
                && outputs[0]["height"] == self.height
                && outputs[0]["refreshRate"]
                    .as_f64()
                    .is_some_and(|hz| (hz - self.hz as f64).abs() < 1.0)
                && outputs[0]["scale"].as_f64() == Some(self.scale as f64)
            {
                return Ok(true);
            }
        }
        bail!("Hyprland did not apply {self:?}")
    }
}

// Hyprland composites software cursors into screencopy frames even when the
// client asks for none, and headless outputs always use one. While the Mac
// controls Omarchy it draws its own pointer, so hide Hyprland's to avoid a
// second, delayed cursor. tidalockctl restores the recorded value if this
// process is killed before Drop runs.
pub struct HiddenCursor {
    previous: bool,
    marker: Option<std::path::PathBuf>,
}
impl HiddenCursor {
    pub fn new() -> Result<Self> {
        let marker = std::env::var_os("XDG_RUNTIME_DIR")
            .map(|dir| std::path::PathBuf::from(dir).join("tidalock.cursor"));
        // A leftover marker holds the user's value from an unclean exit.
        let previous = match marker
            .as_ref()
            .and_then(|m| std::fs::read_to_string(m).ok())
        {
            Some(saved) => saved.trim() == "true",
            None => {
                let option: serde_json::Value =
                    serde_json::from_str(&hypr(&["getoption", "cursor:invisible", "-j"])?)?;
                option["bool"]
                    .as_bool()
                    .context("missing cursor:invisible")?
            }
        };
        if let Some(m) = &marker {
            std::fs::write(m, previous.to_string())?;
        }
        set_invisible(true)?;
        Ok(Self { previous, marker })
    }
}
impl Drop for HiddenCursor {
    fn drop(&mut self) {
        if let Err(e) = set_invisible(self.previous) {
            eprintln!("Could not restore the Omarchy cursor: {e}");
            return;
        }
        if let Some(m) = &self.marker {
            let _ = std::fs::remove_file(m);
        }
    }
}
fn set_invisible(hidden: bool) -> Result<()> {
    hypr(&[
        "eval",
        &format!("hl.config({{ cursor = {{ invisible = {hidden} }} }})"),
    ])
    .map(drop)
}

fn hypr(args: &[&str]) -> Result<String> {
    let output = Command::new("hyprctl")
        .args(args)
        .output()
        .context("running hyprctl")?;
    let reply = String::from_utf8(output.stdout)?;
    ensure!(
        output.status.success()
            && (matches!(args[0], "monitors" | "getoption") || reply.trim() == "ok"),
        "hyprctl: {reply}"
    );
    Ok(reply)
}

fn read_monitors() -> Result<Vec<serde_json::Value>> {
    Ok(serde_json::from_str(&hypr(&["monitors", "-j"])?)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validate_requests() {
        assert_eq!(
            Mode::parse(b"MODE\x0b\x7c\x07\x78\x02\x3c").unwrap().width,
            2940
        );
        for invalid in [
            b"MODE\x00\x00\x07\x78\x02\x3c",
            b"MODE\x0b\x7d\x07\x78\x02\x3c",
            b"MODE\x20\x00\x20\x00\x01\x3c",
            b"MODE\x0b\x7c\x07\x78\x00\x00",
        ] {
            assert!(Mode::parse(invalid).is_err());
        }
    }
}
