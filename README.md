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

When the viewer has keyboard focus and control is enabled, shortcuts such as **⌘W**, **⌘Q** and **⌃⌘F** go to the shared Mac. Click outside the viewer to return keyboard control to the viewing Mac. In full screen, move the pointer to the top edge to reveal the menu bar or use the Dock to switch apps. To close the viewer locally, use **Window → Close** or the red window button. Use **Tidalock → Quit Tidalock** to quit locally.

For shortcuts handled by macOS, choose **Enable Remote System Shortcuts…** from the Tidalock menu bar icon on the viewing Mac and allow Accessibility. With permission, **Send System Shortcuts to Remote Mac** is on by default for each connection. Turn it off in the same menu to keep system shortcuts local. macOS can still reserve some key combinations. View-only sessions keep the keyboard local.

### Switch desktops with the trackpad

With the viewer focused, open **Remote Desktops** next to **Window** on the viewing Mac. In full screen, hold the pointer against the top edge to reveal the local menu bar. The same commands are under the viewing Mac’s Tidalock menu bar icon. The **Sharing** icon belongs to the other Mac.

1. Choose **Add Desktop in Mission Control…** and click **+** in the Spaces bar on the shared display. These are [regular macOS desktops](https://support.apple.com/guide/mac-help/mh14112/mac).
2. Check **Swipe Between Remote Desktops** and allow Accessibility on the viewing Mac. The setting starts off and is remembered between sessions.
3. Focus the viewer and keep the pointer over the remote image. Swipe up with three or four fingers for Mission Control, then click **+** to create a Space. Swipe horizontally to switch one Space at a time. A downward App Exposé gesture sends **Control-↓**. By default, hold **⌘** before starting the swipe to switch Spaces on the viewing Mac instead. Turn on **Require ⌘ for Remote Swipes** to reverse this behavior. Plain swipes then stay local and only **⌘** swipes go to the shared Mac.

Swipe forwarding is experimental. It uses undocumented Dock events and requires the corresponding gestures under **Trackpad → More Gestures** on the viewing Mac. The menu shows permission and focus hints and the last swipe sent. **Previous Desktop** and **Next Desktop** also work from the menu with forwarding off. The default bindings are **Control-↑**, **Control-←**, **Control-→** and **Control-↓**. If the shared Mac uses **F12** for Mission Control or **Control-Option-←/→** for Spaces, select the matching options under **Remote Desktops → Shared Mac Shortcuts** on the viewer. They apply to both swipes and menu commands. Forgetting the pairing clears the overrides.

### Adjust the virtual desktop

On the **Secondary Mac**, choose **Tidalock → Virtual Display Settings…** in the app or its menu bar icon. You can also choose **Display Settings…** in the sharing window. Pick a size before connecting or while sharing. Tidalock remembers the selection on that Mac.

<img src="docs/virtual-scaling.png" width="526" alt="Five display sizes and the Use Tidalock as main display checkbox">

Turn on **Use Tidalock as main display** to make the shared desktop the Secondary Mac’s primary display while connected. The Mac roles stay the same. Turning it off or ending sharing restores the previous main display if it’s still available. This option is off by default. It leaves mirrored arrangements alone.

The five sizes are 2048 × 1152, **2560 × 1440 (Default)**, 2880 × 1620, 3200 × 1800 and 3840 × 2160. Hover over a size to see its dimensions.

Tidalock reapplies the chosen size when a display is connected or removed. Use the Tidalock picker to change this size. A manual main-display change in System Settings takes precedence for the rest of the session.

The virtual Mac desktop changes its Retina workspace. The viewer continues to receive 5120 × 2880 frames. Default gives a direct pixel match. Other sizes require resampling and may use more resources. This setting only affects Tidalock’s virtual display. It leaves built-in display sharing and viewing Omarchy unchanged.

If the screen sleeps, wake the sharing Mac to resume. You may need to open the lid or unlock the Mac locally. Tidalock waits for macOS to finish reconfiguring displays before restarting capture. A brief interruption to discovery or screen capture can recover without closing the video connection. If the virtual display cannot switch to the selected size, Tidalock tries Default. A blank or suspended capture retries at the current size after four seconds.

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
