## v0.12.0-beta.1

This beta focuses on scrolling, small screen updates and latency when using a headless Omarchy desktop from a Mac. The stream stays lossless.

- Omarchy reuses unchanged pixels during vertical scrolling and splits large updates across CPU cores. A fully hidden viewer gets fewer preview updates until it becomes visible again.
- The Mac reuses more recent frame buffers and does less work for small updates such as a blinking caret.
- In **Window → Connection Inspector**, choose **Match Display at 1×** for a headless Omarchy desktop to keep the same workspace with less detail. Retina resolution remains the default.
- Try **Reduce Display Latency** in the inspector to turn off display synchronization for this session. If you see tearing or uneven motion, turn it back off.
- On Omarchy, use `tidalock status --json`, `connect`, `switch` and `disconnect` to automate desktop selection. `connect` refuses to replace an active desktop.

### Try the beta

Download **Tidalock.zip** below for Mac. On Omarchy, extract the [beta source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.12.0-beta.1.tar.gz) and run `./linux/desktop/install.sh` from its root. Update both computers for all improvements. Existing pairings keep working.

The experimental [AMD capture path](https://github.com/amebalabs/tidalock/blob/v0.12.0-beta.1/linux/README.md) is off by default. It requires a compatible GPU, driver and compositor. Neither that option nor the Mac display setting is required to use the beta.


## v0.11.0

Switch between computers with a shortcut, copy a remote screenshot at full resolution, and paste files into a folder you choose on the other computer.

### A shorter Mac menu

- Choose a desktop directly from the menu bar when disconnected. During a session, use **Switch Desktop** to change direction or switch between control and view only.
- **Copy Screenshot**, **Send Files…** and **Disconnect** stay within reach. Clipboard options and file paste now live under **Clipboard**.
- To stop the session and prevent reconnection, choose **Switch Desktop → Pause Automatic Connections**.
- Open **Settings → Keyboard & Gestures** to turn on keyboard passthrough or set a shortcut to switch between the viewer and your last local app. When passthrough is active, **⌃⌥Esc** still releases the keyboard to your Mac.

### Clipboard and files

- Copy a screenshot even in view-only mode. To share clipboard images, enable **Include Images** in **Settings → Clipboard & Files**. Pause text and image sharing without stopping file transfers.
- Enable **Transfer Files** and **Share Copied Files** to copy in Finder or a compatible Wayland file manager. Choose **Paste Here with Tidalock** on a Finder folder, paste from the Mac’s **Clipboard** submenu, or run `tidalock --paste` on Omarchy. Only a paste request starts the transfer. Ordinary ⌘V stays local.
- On Macs that allow it, Option-drag files into a remote Finder folder. If Tidalock can’t identify the folder, files go to Downloads.

### Display and controls

- Open **Window → Connection Inspector** for frame rates, bandwidth and timing. Match the viewing display or window, or keep the current resolution. On a shared Mac this changes the stream without rearranging the workspace.
- Common Mac cursor shapes follow the remote app. Mouse presses, drags and releases stay paired.
- If your selected microphone disappears, Tidalock pauses instead of switching to a different input. On supported Macs, **Lock This Mac on Disconnect** can request a screen lock when sharing ends. It’s off by default.

### Upgrade

Update both computers for the new sharing features. Existing pairings keep working. On Mac, check for updates or download **Tidalock.zip** below. On Omarchy, extract the [v0.11.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.11.0.tar.gz) and run `./linux/desktop/install.sh` from its root.


## v0.11.0-beta.1

Copy a remote screenshot, switch back to a local app with one shortcut, and paste files into a folder on either computer. This beta also lets you change stream resolution without reconnecting.

### Move work between computers

- Choose **Window → Copy Remote Screenshot** on the Mac. It copies the full stream resolution, even in a small window or a view-only session.
- Choose **Switch to and from Remote Desktop** in **Settings → Keyboard & Gestures** to switch between the viewer and your last local app.
- In **Settings → Clipboard & Files**, turn on **Include Images** to share images with the clipboard. You can pause text and image sharing from the menu bar without stopping file transfers.
- Turn on **Transfer Files** and **Share Copied Files** to copy files in Finder or a compatible Wayland file manager. On the other computer, choose **Paste Here with Tidalock** on a Finder folder, use the Mac menu bar, or run `tidalock --paste` in an Omarchy directory. Files transfer only when requested. Ordinary ⌘V stays local.
- When controlling another Mac, Option-drag files onto a Finder folder if the receiving Mac allows it. If Tidalock can’t identify the folder, check Downloads.

### Display and controls

- Open **Window → Connection Inspector** for frame rates, bandwidth, timing and resolution controls. Match the display or window, or keep the current resolution. On a shared Mac this changes the stream, not the workspace layout.
- Common Mac pointer shapes now follow the remote app. Mouse presses, drags and releases stay paired, even when several buttons are down.
- An explicitly selected microphone pauses if it disappears instead of switching to another input.
- **Lock This Mac on Disconnect** is off by default. On supported Macs it requests a lock when a shared desktop session ends, including Pause and Quit. Keep your normal automatic lock policy enabled.

### Try the beta

Update both computers for the new sharing features. On Mac, download **Tidalock.zip** below. On Omarchy, extract the [beta source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.11.0-beta.1.tar.gz) and run `./linux/desktop/install.sh` from its root. Existing pairings keep working.

This is a test release. We tested transfers and resizing over Thunderbolt between a Mac and Linux. Two-Mac Finder targeting, physical microphone interruptions and screen locking still need live testing.


## v0.10.0

Copy and paste text between your computers, and send files of any size over the same cable.

### Clipboard

- Turn on **Share Clipboard** in **Settings… → Clipboard & Files**, then copy text on one computer and paste it on the other.
- Text that a password manager marks as private isn’t sent.
- If macOS asks for access on every copy, allow Tidalock in **System Settings → Privacy & Security → Paste from Other Apps**.

### Files

- Turn on **Transfer Files** in the same place, then drop files or folders on the remote desktop.
- On a Mac, right-click files in Finder and choose **Send with Tidalock**, or choose **Send Files…** from the Tidalock menu. Finder may put its command under **Services** or **Quick Actions**.
- On Omarchy, run `tidalock --send FILE...`.
- Files arrive in the other computer’s **Downloads** folder and never replace anything there. Transfers don’t resume if the connection drops.
- The menu bar icon on a Mac shows when files are being transferred.

Both are off until you turn them on, and neither works in view-only sessions. With two Macs, turn them on in both.

### Upgrade

Install v0.10.0 on both computers. On Omarchy, extract the [v0.10.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.10.0.tar.gz) and run `./linux/desktop/install.sh` from its root. Existing pairings keep working.


## v0.10.0-beta.1

Copy and paste text between your computers, and send files of any size over the same cable.

This is a beta. It has passed automated tests, including transfers between the Mac and Linux code, but hasn’t been tried between two computers over Thunderbolt yet.

### Clipboard

- Turn on **Share Clipboard** in **Settings… → Clipboard & Files**, then copy text on one computer and paste it on the other.
- Text that a password manager marks as private isn’t sent.
- If macOS asks for access on every copy, allow Tidalock in **System Settings → Privacy & Security → Paste from Other Apps**.

### Files

- Turn on **Transfer Files** in the same place, then drop files or folders on the remote desktop.
- You can also choose **Send Files…** from the Tidalock menu on a Mac, or run `tidalock --send FILE...` on Omarchy.
- Files arrive in the other computer’s **Downloads** folder and never replace anything there. Transfers don’t resume if the connection drops.

Both are off until you turn them on, and neither works in view-only sessions. With two Macs, turn them on in both.

### Upgrade

Install this beta on both computers. On a Mac, download Tidalock.zip below. On Omarchy, extract the [v0.10.0-beta.1 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.10.0-beta.1.tar.gz) and run `./linux/desktop/install.sh` from its root. Existing pairings keep working.


## v0.9.1

See what Tidalock is doing from its menu bar icon.

### Menu bar

- Each state has its own icon: controlling, viewing, keyboard released, sharing this Mac’s screen, sending the microphone, connecting, paused and needs attention.
- The “Omarchy”, “Sharing” and “Mic On” labels are gone. Point at the icon for details.

### Sound

- If this Mac can’t play remote sound, **Settings… → Audio** now tells you to check its sound output instead of only saying audio was interrupted.

### Upgrade

Update the Mac. Omarchy works the same in v0.9.0 and v0.9.1, so you don’t need to update it.


## v0.9.0

Hear Omarchy on your Mac and use your Mac’s microphone there, over the same cable.

### Sound and microphone with Omarchy

- Turn on **Play Remote Audio** to hear Omarchy on your Mac while you view or control it.
- Turn on **Send Microphone** to use your Mac’s microphone in Omarchy apps. It appears there as **Tidalock Microphone**, with no driver to install, and needs **Control Omarchy**.
- Omarchy returns to its previous input when the microphone stops, and keeps your choice if you pick a different one.
- Find both under **Settings… → Audio** on the Mac, or use the new buttons in the viewer’s title bar. They are off until you turn them on.

Use headphones for calls so the microphone doesn’t pick up Omarchy’s sound.

### Upgrade

Install v0.9.0 on both computers. On Omarchy, extract the [v0.9.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.9.0.tar.gz) and run `./linux/desktop/install.sh` from its root. Existing pairings keep working.


## v0.8.1

Fixes disconnects, pairing recovery and a duplicate cursor when you use Omarchy from a Mac.

### Omarchy

- Extra mouse buttons no longer end the session. Left, right, middle, back and forward work as before, and other buttons are ignored.
- Omarchy’s own cursor is hidden while the Mac controls it, so you see one pointer. View-only sharing still shows it.
- If the Mac’s fixed Thunderbolt address stops answering, Tidalock finds the Mac again and still requires its saved key.
- When the Mac no longer accepts the pairing, Tidalock stops retrying and offers **Forget Mac and pair again** in the bar menu.

### Mac

- A Main Mac connected to Omarchy now explains that Omarchy needs a Secondary Mac and offers **Change Role…**.

### Upgrade

Install v0.8.1 on Omarchy to get these fixes. Extract the [v0.8.1 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.8.1.tar.gz) and run `./linux/desktop/install.sh` from its root. Existing pairings keep working.


## v0.8.0

Get your Mac shortcuts back with one key combination while controlling Omarchy, and choose which way your mouse and trackpad scroll there.

### Release the keyboard

- Press **⌃⌥Esc** to use Mac shortcuts such as ⌃← and ⌃→ without turning off Keyboard Passthrough to Omarchy. The same command is in the menu bar menu.
- Click the viewer, return to it from another app, or press **⌃⌥Esc** again to resume. A notice stays over the desktop while the keyboard is released.

### Scroll direction in Omarchy

- Reverse the mouse wheel, or the trackpad and Magic Mouse, under **Settings… → Keyboard & Gestures**. Scrolling on your Mac doesn’t change.

### Upgrade

Only the Mac viewing Omarchy needs this version for the new controls.


## v0.7.0

Tidalock now keeps its preferences in one Settings window. Open it with **⌘,** or choose **Settings…** from the menu bar icon. This release also fixes a display picker that could open with all its sizes collapsed in the corner.

### Settings

- Find everything under four tabs: **General**, **Display**, **Audio** and **Keyboard & Gestures**.
- Settings that don’t apply right now stay visible and explain why, such as display size on the viewing Mac.
- Open at Login, Automatically Update, swipe forwarding, Shared Mac Shortcuts and Karabiner setup have moved from the menus to Settings.
- Keep Awake, Send System Shortcuts and Keyboard Passthrough to Omarchy are also still in the menu bar menu.
- The **Audio…** and **Display Settings…** buttons open the matching tab.
- Check for updates from **General** or the Tidalock menu. Automatic updates wait to restart Tidalock while Settings is open.

### Display picker

- Fix the workspace sizes stacking on top of each other after switching between 4K and 5K streams.

### Mac menus and Dock

- Show the Dock icon only while a Tidalock window is open. The menu bar icon is always available, including during sharing.
- Add the standard About, Hide, Hide Others, Show All and Minimize commands.


## v0.6.1

This patch release removes a thin white separator that could remain across the full-screen Mac viewer after the title bar retracts.

Thank you to Kirill Chufarov (@kireal) for diagnosing and fixing the AppKit title-bar separator in [PR #7](https://github.com/amebalabs/tidalock/pull/7).

### Full-screen viewer

- Hide the AppKit title-bar separator over the viewer video.
- Keep the existing title-bar controls and video layout unchanged.


## v0.6.0

Forward a microphone from the viewing Mac to the shared Mac, with a virtual Tidalock Microphone that remote apps can use for dictation, calls and voice input. This release also brings the recent Linux capture and decode latency improvements to the stable builds.

Thank you to Kirill Chufarov (@kireal) for contributing microphone forwarding, the unified Audio Settings window, input recovery and the viewer controls in [PR #6](https://github.com/amebalabs/tidalock/pull/6).

### Microphone forwarding between Macs

- Open **Tidalock → Audio Settings…** on either Mac to configure microphone and system audio.
- Install the bundled `TidalockMicrophone.driver` on the shared Mac once, then enable **Use Remote Microphone**.
- Choose **System Default** or a specific input on the viewing Mac and turn on **Send Microphone**.
- Tidalock restores the previous input when forwarding stops and remembers explicit input choices across reconnects.
- The viewer shows **Mic On**, **Stop Mic** and the current input route while forwarding.

Microphone forwarding is opt-in, encrypted and available for Mac-to-Mac display sessions. Existing system audio and display sessions remain compatible.

### Faster Omarchy sessions

Linux controlled sessions now use damage-aware capture, reusable codec buffers, prioritized frame acknowledgements and fixed-grid pacing. The wire format remains compatible with earlier releases. The Omarchy installer also supports an optional `--native` build for local CPU tuning.

### Upgrade

Install v0.6.0 on both Macs for microphone forwarding. Tidalock requires Apple silicon and macOS 14 or later.

- **Mac** — Choose **Check for Updates**, run `brew upgrade --cask melonamin/formulae/tidalock`, or [download Tidalock.zip](https://github.com/amebalabs/tidalock/releases/download/v0.6.0/Tidalock.zip).
- **Omarchy** — Existing connections remain compatible. For a fresh install, extract the [v0.6.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.6.0.tar.gz) and run `./linux/desktop/install.sh` from its root.


## v0.5.0

Keep a paired Mac available over Thunderbolt while it is plugged in, then wake its virtual display automatically when a viewer connects.

Thank you to Kirill Chufarov (@kireal) for contributing the external-power availability and virtual-display wake support in [PR #4](https://github.com/amebalabs/tidalock/pull/4).

### Keep a shared Mac available

On a paired Secondary Mac, choose **Keep Awake on External Power** from the Tidalock menu bar icon. While enabled and plugged in, Tidalock prevents idle system sleep before a cable connection arrives. The display may still sleep while waiting.

After a virtual desktop session is approved, Tidalock requests a display wake. It renews that request after a surviving system wake and releases it when the viewer reports that it is away, disconnects, pauses, or the Mac switches to battery power.

### Upgrade

Install v0.5.0 on the Mac that will share its display. Tidalock requires Apple silicon and macOS 14 or later.

- **Mac** — Choose **Check for Updates**, run `brew upgrade --cask melonamin/formulae/tidalock`, or [download Tidalock.zip](https://github.com/amebalabs/tidalock/releases/download/v0.5.0/Tidalock.zip).
- **Omarchy** — Existing connections remain compatible. For a fresh install, extract the [v0.5.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.5.0.tar.gz) and run `./linux/desktop/install.sh` from its root.


## v0.4.0

Get sharper text on a 4K display and hear the shared Mac’s audio through the viewing Mac over the same cable.

Thank you to Kirill Chufarov (@kireal) for contributing native 4K streaming and lossless stereo audio in [PR #3](https://github.com/amebalabs/tidalock/pull/3).

### Native 4K Retina

When the viewing Mac renders at 3840 × 2160, open **Virtual Display Settings** on the shared Mac and choose **Larger Text** for a pixel-perfect 1920 × 1080 workspace at 2×. Tidalock remembers separate 4K and 5K settings. Other display modes and earlier versions of Tidalock keep the 5K stream.

### Mac-to-Mac audio

Turn on **Audio → Share System Audio** on the shared Mac and **Audio → Play Remote Audio** on the viewer. Tidalock remembers both settings. Choose **Mute This Mac While Streaming** to hear sound only on the viewer.

Audio includes app sounds and notifications, with no microphone capture. Stereo travels as uncompressed 32-bit PCM. Audio stays connected during display resizing and recovers automatically after interruptions.

### Upgrade

Install v0.4.0 on both Macs for these features. Tidalock requires Apple silicon and macOS 14 or later. Sharing system audio requires macOS 14.2 or later on the shared Mac.

- **Mac** — Choose **Check for Updates**, run `brew upgrade --cask melonamin/formulae/tidalock`, or [download Tidalock.zip](https://github.com/amebalabs/tidalock/releases/download/v0.4.0/Tidalock.zip).
- **Omarchy** — Existing connections remain compatible. For a fresh install, extract the [v0.4.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.4.0.tar.gz) and run `./linux/desktop/install.sh` from its root.


## v0.3.0

Choose how much desktop space you see on a shared Mac, switch its Spaces with a trackpad swipe, and use your Omarchy keyboard shortcuts from the Mac viewer.

### Mac-to-Mac display and controls

Thank you to Kirill Chufarov (@kireal) for contributing the display settings, remote shortcuts and gestures, recovery improvements, and [visual guide](https://github.com/amebalabs/tidalock/blob/v0.3.0/README.md#mac-to-mac-display-and-controls) in [PR #1](https://github.com/amebalabs/tidalock/pull/1).

- On the shared Mac, open **Virtual Display Settings** to choose from five Retina sizes while streaming at 5K. You can also make Tidalock the main display while connected.
- On the viewing Mac, use **Remote Desktops** to open Mission Control or switch Spaces. Turn on **With ⌘ Held** to send Command-swipes to the shared Mac and keep plain swipes local.
- Click inside the viewer to send shortcuts such as ⌘W to the shared Mac. Accessibility permission enables supported system shortcuts and remote swipes.
- Tidalock recovers more reliably after sleep, display changes, and stalled connections.

### Mac controlling Omarchy

Enable **Keyboard Passthrough to Omarchy** in the Mac menu to send shortcuts such as ⌘W and ⌘Q to Linux while the viewer has focus. Switch to another app to restore Mac shortcuts.

If Caps Lock is Hyper on your Mac and Super on Omarchy, use **Set Up Karabiner…** with Karabiner-Elements 16 or later. Put the Tidalock rule first in Complex Modifications so Linux can handle the key press and release. The rule reserves F20 while active. Simple Modifications still apply. See the [keyboard setup guide](https://github.com/amebalabs/tidalock/blob/v0.3.0/README.md#use-omarchy-keyboard-shortcuts-from-the-mac).

### Upgrade both computers

- **Mac** — Choose **Check for Updates** in the signed app, run `brew upgrade --cask melonamin/formulae/tidalock`, or [download Tidalock.zip](https://github.com/amebalabs/tidalock/releases/download/v0.3.0/Tidalock.zip). Requires Apple silicon and macOS 14 or later.
- **Omarchy** — Extract the [v0.3.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.3.0.tar.gz) and run `./linux/desktop/install.sh` from its root.


## v0.2.0

Use your Mac as the only display for a logged-in Omarchy desktop. Connect over Thunderbolt or USB4, then start viewing or controlling Omarchy from the Mac menu.

- Added a virtual Hyprland display that follows the Mac viewer’s screen resolution, Retina scale and refresh rate up to 120 Hz.
- Kept windows and workspaces available across cable disconnects. Plugging a monitor back into the PC retires the virtual display.
- Added support for sharing a single physical Omarchy display at its current resolution, including non-5K modes.

### Upgrade both computers

- **Mac** — Use Check for Updates in the signed app, run `brew upgrade --cask melonamin/formulae/tidalock`, or [download Tidalock.zip](https://github.com/amebalabs/tidalock/releases/download/v0.2.0/Tidalock.zip). Quit any development copy first.
- **Omarchy** — Extract the [v0.2.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.2.0.tar.gz) and run `./linux/desktop/install.sh` from the project root.

Headless sharing requires a running Hyprland session with the Lua API. It cannot sign in or unlock your PC. See the [setup guide](https://github.com/amebalabs/tidalock/blob/v0.2.0/README.md#use-omarchy-without-a-monitor) for details.


## v0.1.0

Tidalock lets you share a desktop over a direct Thunderbolt or USB4 cable. Connect two Macs, control a Mac from Omarchy, or open Omarchy in a Mac window.

## What you can do

- Follow the MacBook’s existing Spaces or add a separate virtual 5K display.
- Switch between view-only access and remote control of Omarchy from either menu bar.
- Reconnect automatically after a cable interruption. Choose **Disconnect** to stop retries.
- Receive signed updates through Sparkle on macOS.

**Pair only with a Mac you trust.** Once paired, the Mac can view and control Omarchy over the authenticated link without another confirmation.

## Install

- **Mac** — Download [Tidalock.zip](https://github.com/amebalabs/tidalock/releases/download/v0.1.0/Tidalock.zip), unzip it and move Tidalock to Applications. Requires Apple silicon and macOS 14 or later. Quit any older development copy before opening the signed and notarized app.
- **Omarchy** — Extract the [v0.1.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.1.0.tar.gz) and run `./linux/desktop/install.sh` from the project root. Choose **Secondary Mac** on the Mac for either direction.

Sharing Omarchy currently requires a single 5120 × 2880 Wayland output. Viewing a Mac from Omarchy works at other local display resolutions.

See the [setup guide](https://github.com/amebalabs/tidalock/blob/v0.1.0/README.md) for dependencies, pairing and Mac-to-Mac setup.


