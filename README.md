# Tidalock

Connect two Macs, use your Mac from Omarchy, or bring Omarchy into a Mac window over a direct Thunderbolt or USB4 connection. For Mac–Omarchy sessions, switch direction from either menu bar. Video and input stay on the cable.

| From the Omarchy menu | Result |
| --- | --- |
| **Built-in display** | Work in the MacBook’s existing Spaces. |
| **Virtual 5K display** | Add a separate 5120 × 2880 desktop to the Mac. |
| **Share with control** | Use the Mac keyboard and pointer on Omarchy. |
| **Share view only** | Show Omarchy without accepting remote input. |

The Mac menu also offers full screen and disconnect. Once paired, the Mac can start viewing or controlling Omarchy immediately over the authenticated menu link. Pair only with a Mac you trust. The menu link starts at login on Omarchy. Video starts on request and reconnects after link loss until you disconnect.

## Install

Connect the computers directly with a Thunderbolt or USB4 data cable. Both ends need IPv4 on the cable interface.

### macOS

Tidalock requires Apple silicon and macOS 14 or later. Install from [our Homebrew tap](https://github.com/melonamin/homebrew-formulae) with one command.

```sh
brew install --cask melonamin/formulae/tidalock
```

Or [download Tidalock.zip](https://github.com/amebalabs/tidalock/releases/latest/download/Tidalock.zip), unzip it and drag **Tidalock.app** into Applications. The release is signed with Developer ID and notarized by Apple. Quit any development build before launching the installed app.

### Omarchy

You’ll need the Quickshell bar, Rust stable, pkgconf, OpenSSL and SDL2 compatibility libraries. Extract the [v0.2.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.2.0.tar.gz) and run the installer from its root.

```sh
./linux/desktop/install.sh
```

The installer builds the Rust client, adds the monitor icon beside the network indicator and sets up the menu connection at login. Screen sharing starts only on request.

### Use Omarchy without a monitor

Install v0.2.0 or later on both computers. The v0.1.0 release requires one 5120 × 2880 output when sharing Omarchy.

Pair the computers and leave your Omarchy desktop logged in. With the PC monitor unplugged, start viewing or controlling Omarchy from the Mac menu. Tidalock creates a virtual Hyprland display that follows the Mac screen hosting the viewer. Move the window to another screen or change macOS display scaling to update the desktop. Full screen gives you the closest pixel match.

The virtual display stays active across disconnects to keep your windows and workspaces available. Connecting a physical monitor retires the virtual display. Tidalock then shares the physical monitor at its current resolution. This requires a running Hyprland session and does not sign you in or unlock the PC.

Sharing requires one active output, wlr-screencopy v3 and, for control, virtual pointer support and access to `/dev/uinput`. See [display limits and testing](linux/README.md#headless-omarchy) for details. Mac capture still supports up to 5120 × 2880 at up to 120 Hz.

## Pair the computers

Use a trusted cable for the first exchange. Discovery is unauthenticated. Later connections verify pinned keys and encrypt traffic. Each installation remembers one peer. Choose **Forget Computer** before switching to a different peer.

### Mac and Omarchy

1. Choose **Secondary Mac** on the Mac for either direction. Allow Local Network and Screen Recording for initial sharing, plus Accessibility for remote input.
2. On Omarchy, click the monitor icon and choose **Built-in display**. Confirm **Pair & Allow** on the Mac.
3. Switch directions from either menu. Viewing an already paired Omarchy machine does not require Mac capture permission.

See the [Linux guide](linux/README.md) for network configuration, firewall rules, keyboard mapping and command-line options.

### Two Macs

Install Tidalock on both Macs. Choose **Main Mac** on the viewing computer and **Secondary Mac** on the computer you want to control. Allow Local Network on both Macs and Screen Recording on the Secondary Mac. For remote input, also grant Accessibility there. Click **Connect** on the Main Mac and **Pair & Allow** on the Secondary Mac.

The Main Mac displays a virtual 5K desktop from the Secondary Mac. Paired Macs reconnect automatically. Use **Pause** to suspend sharing.

### Send shortcuts to the shared Mac

Click the remote image to send shortcuts like **⌘W** and **⌘Q** to the shared Mac. Click outside to return control to the viewing Mac. In full screen, move the pointer to the top edge to reveal the local menu bar. Use **Window → Close** or **Tidalock → Quit Tidalock** to close the viewer locally.

For system shortcuts, choose **Allow Accessibility on This Mac…** from the viewer’s Tidalock menu bar icon. With permission, **Send System Shortcuts to Remote Mac** starts on for each connection. You can turn it off there. macOS reserves some combinations. View-only sessions keep input local.

### Switch desktops with the trackpad

On the viewing Mac, open **Remote Desktops** beside **Window** or under the Tidalock menu bar icon. Choose **Mission Control** and click **+** on the shared screen to [add a desktop](https://support.apple.com/guide/mac-help/mh14112/mac). The menu commands also work with swipe forwarding off.

<img src="docs/remote-desktops.png" width="268" alt="Remote Desktops menu set to forward swipes while Command is held">

Under **Send Swipes to Remote Mac**, choose **Never** (default), **With ⌘ Held**, or **Without ⌘ Held**. Allow Accessibility on the viewer. Keep the pointer over the focused remote image and hold or release ⌘ before starting the swipe. Swipe sideways for adjacent desktops, up for Mission Control, or down for App Exposé.

Swipe forwarding uses undocumented macOS events. Enable the corresponding gestures in **Trackpad → More Gestures**. If the shared Mac uses F12 for Mission Control or Control-Option-←/→ for Spaces, select those overrides under **Shared Mac Shortcuts**. Otherwise Tidalock sends Control-arrow shortcuts.

### Adjust the virtual desktop

On the **Secondary Mac**, open **Tidalock → Virtual Display Settings…** or **Display Settings…** in the sharing window. Choose a size before or during sharing. Hover over a size to see its dimensions.

<img src="docs/virtual-scaling.gif" width="526" alt="Switching between five Retina workspace sizes with the main display option enabled">

**Use Tidalock as main display** makes the virtual display primary while connected. On disconnect, Tidalock restores the previous primary display when available. Manual changes in System Settings take precedence for the session. Mirrored layouts stay unchanged.

Tidalock remembers both settings. The five sizes range from 2048 × 1152 to 3840 × 2160. The stream stays at 5120 × 2880. **Default** (2560 × 1440) gives a direct pixel match. Other sizes require resampling. If a size is unavailable, Tidalock tries Default.

After sleep, wake or unlock the sharing Mac. Tidalock waits for display changes to settle and retries interrupted capture. A brief discovery outage can leave a healthy connection running.

## Build on macOS

With Xcode Command Line Tools installed, run these commands from the repository root.

```sh
make test
make install
open ~/Applications/Tidalock.app
```

Local builds are ad hoc signed. macOS may request permissions again after a rebuild. Use `make package` for a local archive.

## Compatibility and privacy

The Mac app reuses the Direct Screen Sharing Keychain pairing to support existing installations. Forgetting it affects both apps. Run only one at a time. Linux stores its private pairing in `~/.local/state/tidalock/pair`. Never publish this file. The protocol uses UDP 49378 for discovery and TCP 49379 and 49380 for video and menu commands.

## Releases

[Release builds](https://github.com/amebalabs/tidalock/releases/latest) receive signed updates through Sparkle. See the [release guide](Release/README.md) for beta builds and signing checks.

## Credits

Based on [Direct Screen Sharing](https://github.com/jaytel0/direct-screen-sharing/tree/5e29b5fcdfb80ffe6e96e00c006fada37d942c40). The original copyright notice is preserved in the [MIT license](LICENSE).
