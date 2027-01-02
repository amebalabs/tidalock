# Tidalock on Omarchy

Install from the [project root](../README.md) with `./linux/desktop/install.sh`. The installer builds the Rust binary in `~/.cargo/bin`, installs the Omarchy plugin and adds the monitor to the right of the bar. Use **Built-in display** for the Mac’s existing Spaces or **Virtual 5K display** to add a separate screen. The two sharing options send Omarchy to the Mac. **Disconnect** cancels retries.

Only the paired menu link starts at login. To turn it off, disconnect the video and run `systemctl --user disable --now tidalock-menu.path tidalock-menu.service`. Reinstall to re-enable it. Run `journalctl --user -u 'tidalock-*' -n 50` for recent events.

## Connection settings

The menu remembers the last authenticated Mac address. Video discovers the Mac on each connection. After pairing, you can set a fixed Thunderbolt Bridge address or change the interface in `~/.config/tidalock/connection`. Omit either line to use its default.

```ini
TIDALOCK_INTERFACE=thunderbolt0
TIDALOCK_PEER=169.254.10.2
```

Disconnect and run `systemctl --user restart tidalock-menu` after edits. Pin an address only when the Mac’s Thunderbolt Bridge uses a manual IPv4 address. Self-assigned `169.254.x.x` addresses can change when the cable is reconnected. If the fixed address stops answering, Tidalock rediscovers the Mac and still requires its saved key. Initial pairing always uses discovery.

### Reset pairing

Choosing a new role or **Forget Computer** on the Mac discards its pairing. Omarchy then reports that the Mac no longer accepts this PC and stops retrying. Choose **Forget Mac and pair again** in the Tidalock menu, or run `~/.local/lib/tidalock/tidalockctl forget`. Then choose **Built-in display** and confirm **Pair & Allow** on the Mac.

## Automate the Omarchy menu

With the desktop integration installed, use these commands in your logged-in user session. They manage the same services as the menu; they do not control manual foreground processes.

```sh
tidalock status                 # control live · menu linked
tidalock status --json          # mode, phase and link; no names, keys or addresses
tidalock connect control        # only if no desktop is active or retrying
tidalock switch view            # replace the current desktop, including retries
tidalock disconnect             # stop the desktop and retries; keep the menu link
```

Choose `control` or `view` to share Omarchy with the paired Mac, or `built-in` or `virtual` to view the Mac. `connect` exits with status 75 if a managed desktop is busy. Starting a service is not confirmation of video: wait for `phase` to become `live`. Status reads the widget’s last reported state. `mode` is null when idle. `link` describes the separate menu connection.

## Choose a direction

If macOS blocks broadcast discovery, add `--peer 169.254.10.2` to any command below, substituting the current Thunderbolt Bridge IPv4 address. This requires a saved pairing and the Tidalock Mac app. The client sends its identity directly and authenticates the Mac against the saved public key.

| Linux command | What appears |
|---|---|
| `tidalock` | The MacBook's current display and Spaces with Tidalock, or the virtual display with upstream |
| `tidalock --native` | Require the built-in screen, without creating a virtual display |
| `tidalock --virtual` | A separate 5120 × 2880 Retina desktop |
| `tidalock --reverse` | Omarchy in a Mac window with keyboard and pointer control |
| `tidalock --reverse-view-only` | Omarchy in a Mac window without remote input |

Close the current viewer before changing directions. Keep the MacBook open for native capture. The encoder accepts backing resolutions up to 5120 × 2880. Reconnect after changing display modes. Tidalock can retain the virtual display briefly for reconnection. Switching to native or reverse releases it.

### Headless Omarchy

With current builds on both ends, use either reverse mode from a paired Mac while Omarchy is logged in. With no active monitor, Tidalock uses Hyprland’s runtime Lua API (`hyprctl eval`, tested on 0.57.2) to create a headless output named `TIDALOCK`. It leaves your configuration files alone. The output survives disconnects and follows the viewer’s screen, including Retina backing scale. A monitor hotplug retires the virtual output and the menu service retries the connection. A Hyprland config reload can clear runtime rules. Reconnect to reapply them.

**Match Display at 1×** in the Mac’s Connection Inspector keeps the same logical workspace on a Retina display while reducing the pixel count. When the Mac reports that the viewer is fully obscured, the Linux host limits preview updates to about five per second. It returns to normal on a visibility report, or after 12 seconds without another hidden report.

The target is 24–120 Hz, capped by `--hz`. Actual frame rate depends on capture, encoding and link speed. Mac modes over 8192 pixels per axis or 33,554,432 pixels total are scaled down proportionally. An existing physical monitor keeps its own mode and must fit those limits. With a v0.1.0 peer, reverse requires a 5120 × 2880 output and targets 60 Hz.

Reverse requires one Wayland output with wlr-screencopy v3 and 32-bit BGRA or BGRX. Control requires the Wayland virtual pointer protocol and user access to /dev/uinput. Command sends Meta and Option sends Alt before Linux remapping. Passthrough preserves left and right modifiers, so Right Option can act as AltGr. With passthrough off, both sides use the left modifier. See [keyboard passthrough](../README.md#use-omarchy-keyboard-shortcuts-from-the-mac) to use Omarchy’s shortcuts with Karabiner-Elements. Only start reverse control with a trusted paired Mac. Close the Mac viewer or press Ctrl+C in the Linux terminal to stop sharing. [Sound and microphone](../README.md#hear-omarchy-and-use-your-macs-microphone-there) use `pw-record`, `pw-cat` and `pactl` from PipeWire and libpulse. Omarchy connects out to TCP 49381 and 49382 on the Mac, which listens only while an option is on. No extra inbound firewall rule is needed.

## Clipboard and files

[Both](../README.md#share-the-clipboard-and-files) work in either direction while the session has control. The Mac’s settings decide what is on. Omarchy connects out to TCP 49383 and 49384, so no extra inbound firewall rule is needed.

The clipboard needs a compositor with wlr-data-control, such as Hyprland. Copies from the Mac stay available until Tidalock disconnects, or longer if you run a clipboard manager. Copies offering `x-kde-passwordManagerHint` are never sent.

With **Include Images** enabled on the Mac, Tidalock also shares still images offered as `image/png` (v0.11.0 or later). Both ends must support images. File selections, including image files, still use file transfer.

To paste files from the Mac (v0.11.0 or later), enable **Transfer Files** and **Share Copied Files** on the Mac, then copy in Finder while connected. Run `tidalock --paste` in the destination directory or `tidalock --paste DIR` with an existing directory. Only the paste starts the transfer. Repeat to retry. This requires the updated desktop session as well as the updated CLI.

To paste in the other direction (v0.11.0 or later), enable the same two options on an updated Mac. Copy files or folders in a Wayland file manager that offers `text/uri-list`, then request the paste on the Mac. Text clipboard sharing can stay off. Only new copies while connected are eligible. Tidalock sends a random ID, not paths or names. It asks the file manager for the list and opens files only on paste. Only local `file:` URLs are supported. Copy again if the selection changes or you reconnect.

Drop files on the viewer, or run `tidalock --send FILE...` while connected. Ctrl+C cancels. Received files go to the folder `xdg-user-dir DOWNLOAD` reports, or `~/Downloads`.

## Connect

1. Connect the computers directly with a Thunderbolt 4 or USB4 data cable. Use a trusted direct link for first pairing. Discovery is unauthenticated.
2. Open the Mac app, select **Secondary Mac**, and allow Screen Recording, Local Network and, for control, Accessibility. Leave Thunderbolt Bridge enabled.
3. On Linux run `ip -br -4 address`. Both ends need IPv4 on the same subnet. If the Mac has a self-assigned 169.254 address and Linux has no address on the new interface, use NetworkManager's IPv4 **Link-Local Only** method. For a new profile, substituting the actual interface name, run
   ```sh
   nmcli connection add type ethernet ifname thunderbolt0 con-name dss-link ipv4.method link-local ipv4.never-default yes ipv6.method disabled
   nmcli connection up dss-link
   ```
   If the interface is missing, check the cable and `sudo modprobe thunderbolt_net`. Discovery uses UDP 49378 in both directions. The viewer opens TCP 49379 to the Mac.
4. Launch `tidalock` from the desired Hyprland workspace. Override the device with `--interface thunderbolt1` or start with `--windowed`. Approve **Omarchy** on the Mac with **Pair & Allow**. A Mac already paired with a different viewer must first forget that pairing.
5. F11 toggles fullscreen. Close the window to disconnect. Relaunch after a dropped connection. Physical keys follow the Mac layout. Super sends Command when Hyprland passes it through. Compositor shortcuts remain local.

The viewer pins one Mac public key alongside its own private key in `$XDG_STATE_HOME/tidalock/pair` (default `~/.local/state/tidalock/pair`, mode 0600). To replace the Mac, verify the change first, forget the pairing on the Mac and move that file aside. Keep the file private.

## Build and verify

From this directory with Rust, pkg-config, OpenSSL and SDL2 development files installed (Arch provides SDL2 via sdl2-compat), run

```sh
cargo install --locked --path .
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test --locked --release
bash tests/smoke.sh
DSS_LEGACY=1 bash tests/smoke.sh
DSS_NATIVE=1 bash tests/smoke.sh
DSS_REVERSE=1 bash tests/smoke.sh
DSS_WAYLAND_TEST=1 bash tests/smoke.sh
```

`./desktop/install.sh --native` builds the installed binary for the CPU of this computer. On a Ryzen AI Max+ 395 (AVX-512) this shortens decoding of packed color tiles by about a third and leaves other paths unchanged. The default build runs on any x86-64 computer.

To time the codec and local capture, run

```sh
cargo test --release bench:: -- --ignored --nocapture --test-threads=1
RUSTFLAGS="-C target-cpu=native" cargo test --release bench:: -- --ignored --nocapture --test-threads=1
```

Reverse capture accepts 8-bit XRGB/ARGB and XBGR/ABGR Wayland buffers, including GPU-backed Sway outputs. The encoder converts red-first pixels only in outgoing tile payloads; it does not convert an entire frame for each small update.

On an AMD Linux host with a single AMD GPU at `/dev/dri/renderD128`, try `TIDALOCK_AMD_CAPTURE=1 tidalock --reverse` for a session. This experimental path requests a linear DMA-BUF in CPU-cacheable system memory instead of compositor readback into shared memory. It works with either reverse mode. Look for `Using cacheable AMD DMA-BUF capture` on stderr. Missing support, rejected imports or synchronization failures fall back to shared memory on the same output. Omit the variable to use the default shared-memory path. No additional privileges are needed; do not change device permissions. Test on a disposable desktop first: compositor, driver and memory placement affect performance.

For a dedicated headless Sway session, set `TIDALOCK_SWAY_HEADLESS=1` when starting reverse mode. This requires `swaymsg`, `SWAYSOCK` and exactly one active output named `HEADLESS-1`. It changes that output’s mode and scale; it does not create an output or take over physical monitors. In an isolated session with that topology you can run `TIDALOCK_SWAY_HEADLESS=1 DSS_HEADLESS=1 DSS_REVERSE=1 bash tests/smoke.sh`.

In a disposable Wayland session with wl-clipboard, `cargo test --release clipboard:: -- --ignored` checks the clipboard against the real compositor. It replaces the clipboard contents.

Smoke tests use isolated network namespaces, Node, Xvfb, xauth, xdotool, ImageMagick, iproute2 and a writable TMPDIR. The reverse test captures a real 5K Wayland frame and sends it to a local disposable peer. The Wayland viewer test briefly opens a window. Forward tests deliberately corrupt the final record to check authentication.

Only in a disposable Hyprland session with no active monitor except FALLBACK or TIDALOCK, run `DSS_HEADLESS=1 DSS_REVERSE=1 bash tests/smoke.sh`. It creates a virtual display and verifies five authenticated keyframes through 6K, including switching from 2× to 1× and back on one connection.

For a cross-platform codec check, build linux/tests/native.c on the Mac with `clang -O2 -I Sources Sources/Tiles.c linux/tests/native.c -lcompression -o build/native-fixture`. Save its binary stdout to a file and pass the file path on Linux as `DSS_FIXTURE=/path/to/frames cargo test --release c_encoder_fixture -- --ignored`.

## Refresh rate and Spaces

By default the viewer offers TIL1 at 120 Hz. The sender may select a lower rate, and the panel sets the visible refresh limit. Input is event-driven and uses a dedicated writer. Adjacent pointer moves can merge while the writer is busy. Use `tidalock --hz 60` to reduce capture load while keeping tiles or `tidalock --legacy` for the 48-strip format. Older senders fall back to strips automatically.

On UFW systems with link-local addressing, allow the Mac's broadcasts on the direct link only, adjusting the interface name if needed.

```sh
sudo ufw allow in on thunderbolt0 proto udp from 169.254.0.0/16 port 49378 to 255.255.255.255 port 49378
```
