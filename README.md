# Tidalock

Connect two Macs, use your Mac from Omarchy, or bring Omarchy into a Mac window over a direct Thunderbolt or USB4 connection. For Mac–Omarchy sessions, switch direction from either menu bar. Video and input stay on the cable.

Using two Macs? Set up [native 4K Retina streaming](#mac-to-mac-display-and-controls), [stereo audio](#listen-to-the-shared-mac) and [microphone forwarding](#use-your-microphone-on-the-shared-mac) over the same cable.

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

You’ll need the Quickshell bar, Rust stable, pkgconf, OpenSSL and SDL2 compatibility libraries. Extract the [v0.6.0 source archive](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.6.0.tar.gz) and run the installer from its root.

```sh
./linux/desktop/install.sh
```

The installer builds the Rust client, adds the monitor icon beside the network indicator and sets up the menu connection at login. Screen sharing starts only on request.

### Use Omarchy without a monitor

Install v0.2.0 or later on both computers. The v0.1.0 release requires one 5120 × 2880 output when sharing Omarchy.

Pair the computers and leave your Omarchy desktop logged in. With the PC monitor unplugged, start viewing or controlling Omarchy from the Mac menu. Tidalock creates a virtual Hyprland display that follows the Mac screen hosting the viewer. Move the window to another screen or change macOS display scaling to update the desktop. Full screen gives you the closest pixel match.

The virtual display stays active across disconnects to keep your windows and workspaces available. Connecting a physical monitor retires the virtual display. Tidalock then shares the physical monitor at its current resolution. This requires a running Hyprland session and does not sign you in or unlock the PC.

Sharing requires one active output, wlr-screencopy v3 and, for control, virtual pointer support and access to `/dev/uinput`. See [display limits and testing](linux/README.md#headless-omarchy) for details. Mac capture still supports up to 5120 × 2880 at up to 120 Hz.

### Use Omarchy keyboard shortcuts from the Mac

With v0.3.0 or later on both computers, choose **Control Omarchy** and enable **Keyboard Passthrough to Omarchy** in Tidalock’s Mac menu or in **Settings… → Keyboard & Gestures**. The setting persists across reconnects. When the viewer has focus, ⌘W, ⌘Q and ⌃⌘F go to Linux. Grant Accessibility from the same menu to forward supported macOS system shortcuts. macOS can still reserve some shortcuts and media keys.

Click another app to get your Mac shortcuts back. In full screen, move the pointer to the top of the screen to reach the menu and turn passthrough off. Losing focus releases held keys on Linux. View-only and Mac-to-Mac sessions keep their own behavior.

If you use Karabiner-Elements 16 or later, do this once to bypass its Complex Modifications while controlling Omarchy.

1. Choose **Set Up Karabiner…** in **Settings… → Keyboard & Gestures**. This adds a rule to Karabiner’s library and leaves your active profile untouched.
2. In **Complex Modifications → Add predefined rule**, enable **Tidalock: keyboard passthrough to Omarchy**. Drag it to the top of your active profile.
3. Return to the viewer. If your Mac maps Caps Lock to Hyper and Omarchy’s `keyd` maps `capslock = leftmeta`, hold Caps Lock and press 1 to switch to workspace 1. Switch to a Mac app to use Hyper again.

Linux receives key positions on the virtual `DSS Mac keyboard`. Your Linux remapper must include that keyboard. The rule reserves F20 to carry Caps Lock presses and releases because macOS normally reports Caps Lock as a toggle. Karabiner [Simple Modifications run earlier](https://karabiner-elements.pqrs.org/docs/json/complex-modifications-manipulator-definition/to/from-event/) and still apply. To bypass one, move it into a Complex Modification below Tidalock’s rule.

## Pair the computers

Use a trusted cable for the first exchange. Discovery is unauthenticated. Later connections verify pinned keys and encrypt traffic. Each installation remembers one peer. Choose **Forget Computer** before switching to a different peer.

### Mac and Omarchy

1. Choose **Secondary Mac** on the Mac for either direction. Allow Local Network and Screen Recording for initial sharing, plus Accessibility for remote input.
2. On Omarchy, click the monitor icon and choose **Built-in display**. Confirm **Pair & Allow** on the Mac.
3. Switch directions from either menu. Viewing an already paired Omarchy machine does not require Mac capture permission.

See the [Linux guide](linux/README.md) for network configuration, firewall rules, keyboard mapping and command-line options.

### Two Macs

Install Tidalock on both Macs. Choose **Main Mac** on the viewing computer and **Secondary Mac** on the computer you want to control. Allow Local Network on both Macs and Screen Recording on the Secondary Mac. For remote input, also grant Accessibility there. Click **Connect** on the Main Mac and **Pair & Allow** on the Secondary Mac.

The Main Mac displays a virtual desktop from the Secondary Mac. Paired Macs reconnect automatically. Use **Pause** to suspend sharing.

### Keep a shared Mac available

On the paired **Secondary Mac**, choose **Keep Awake on External Power** from the Tidalock menu bar icon or in **Settings… → General**. This option is off by default. When enabled, Tidalock prevents idle system sleep while the Mac is plugged in and ready to share, even before you connect the cable. The display can still sleep while waiting.

When a paired viewer connects to a virtual desktop or returns to it, Tidalock asks macOS to wake the display. This can also keep a physical screen on and delay automatic locking. The display can sleep again when the viewer reports it is away or disconnects.

Pausing sharing, quitting Tidalock or switching to battery releases both power requests. **Forget Computer** resets the option.

Closing the lid can still put a MacBook to sleep. If macOS suspends the Mac completely, Tidalock cannot receive a connection until the Mac wakes. Tidalock cannot sign in or unlock the Mac.

## Mac-to-Mac display and controls

### On the shared Mac (Secondary Mac)

Open **Tidalock → Settings… → Display** (⌘,) and choose one of five Retina sizes, from **Larger Text** to **More Space**. For the sharpest text in full screen, choose the size marked **Native 2×**.

When both Macs support 4K streaming and the viewer’s current display mode renders at 3840 × 2160, **Larger Text** gives you a 1920 × 1080 workspace at 2×. Other modes and older peers use the 5K stream. Tidalock remembers the size separately for each stream. Reconnect after changing the viewing display to renegotiate the resolution.

Turn on **Use Tidalock as main display** to make the virtual desktop primary while connected. Tidalock restores the previous main display on disconnect when available.

<img src="docs/virtual-scaling.gif" width="526" alt="The five Retina sizes change the desktop workspace while the main display option stays on">

### On the viewing Mac (Main Mac)

Click inside the viewer to send shortcuts like **⌘W** to the shared Mac. Open **Remote Desktops → Mission Control** and click **+** to add a desktop.

<img src="docs/remote-desktops.png" width="268" alt="Remote Desktops menu set to send swipes while Command is held">

Remote swipes are off by default. In **Settings… → Keyboard & Gestures**, set **Send Swipes to Remote Mac** to **With ⌘ Held** and allow Accessibility. Keep the pointer over the viewer and hold ⌘ before swiping.

| Gesture | On the shared Mac |
| --- | --- |
| ⌘ + swipe left or right | Switch desktops |
| ⌘ + swipe up | Open Mission Control |
| ⌘ + swipe down | Show the current app’s windows |

Plain swipes stay local. Choose **Without ⌘ Held** to reverse this, or **Never** to keep all swipes local.

<details>
<summary>Shortcut, gesture and display tips</summary>

- In full screen, move the pointer to the top edge to reveal the viewer’s menu bar. Use **Window → Close** to close the viewer locally. View-only sessions keep input local.
- The viewing Mac needs Accessibility for system shortcuts and remote swipes. Toggle **Send System Shortcuts to Remote Mac** from the Tidalock menu bar icon or in **Settings… → Keyboard & Gestures**. macOS reserves some shortcuts.
- Enable the gestures in **Trackpad → More Gestures**. Swipe forwarding uses undocumented macOS events. The menu commands work even with swipes off.
- Swipes send Control-arrow shortcuts. If the shared Mac uses F12 for Mission Control or Control-Option-←/→ for Spaces, select the matching options on the viewing Mac under **Settings… → Keyboard & Gestures**.
- **Native 2×** matches the stream pixel for pixel at **Larger Text** (1920 × 1080) on 4K and **Default** (2560 × 1440) on 5K. If a size is unavailable, Tidalock tries Default. Manual display changes take precedence for the session. Mirrored layouts stay unchanged.
- After sleep, wake or unlock the shared Mac. Tidalock waits for the displays to settle and retries interrupted capture.

</details>

### Listen to the shared Mac

Audio is off by default. Open **Tidalock → Settings… → Audio** on either Mac. You can also click **Audio…** in the viewer’s title bar. In full screen, move the pointer to the top edge to reveal the local controls. Tidalock remembers your settings across reconnects.

Older versions (v0.4.0 and later) have the system audio controls in the **Audio** submenu.

1. On the shared Mac (macOS 14.2 or later), enable **Share System Audio**. Allow system audio capture if prompted.
2. On the viewing Mac, turn on **Play Remote Audio**. Sound plays through the default output.
3. To hear sound only on the viewing Mac, enable **Mute This Mac While Streaming** on the shared Mac.

Sharing includes app sounds and notifications. The microphone stays off. Turn off either audio switch to stop sound without closing the desktop.

Audio travels as encrypted, uncompressed 32-bit stereo PCM in 10 ms packets (about 3.1 Mbps at 48 kHz). The viewer can resample during playback to match its output device and keep the two clocks in sync.

### Use your microphone on the shared Mac

Both Macs need a version of Tidalock with microphone forwarding. The two microphone switches are off by default and work independently of system audio.

<img src="docs/audio-settings.gif" width="424" alt="Audio Settings on both Macs showing how to send an Elgato Wave:3 to Tidalock Microphone and play remote audio">

1. On the shared Mac, choose **Tidalock → Settings… → Audio → Set Up Tidalock Microphone…**. In Finder, copy the bundled `TidalockMicrophone.driver` (⌘C) and paste it (⌘V) into `/Library/Audio/Plug-Ins/HAL`. Approve the copy as an administrator and restart that Mac once.
2. On the shared Mac, turn on **Settings… → Audio → Use Remote Microphone**.
3. On the viewing Mac, click **Audio…** in the local viewer’s title bar and choose **System Default** or a specific microphone under **Input**. Turn on **Send Microphone** and allow microphone access. You can also click **Send Mic** in the title bar to use the saved input. A disconnected explicit selection pauses forwarding until that device returns or you choose another.
4. Start voice input in the remote app. Tidalock selects **Tidalock Microphone** as the shared Mac’s default input when samples arrive. If the app remembers a separate device, select **Tidalock Microphone** in that app and grant it microphone access.

The viewing Mac shows **Mic On** in the menu bar while forwarding. Open **Settings… → Audio** to see the microphone and destination. Closing the remote desktop pauses forwarding until you reopen it. Minimizing the window or switching apps keeps the microphone live during the current session. If an update reopens Tidalock with the desktop hidden, show the desktop to resume forwarding. Click **Stop Mic** in the title bar or **Stop Sending Microphone** in the menu bar to turn forwarding off across reconnects.

Forwarding sends encrypted 48 kHz mono audio continuously during approved Mac display sessions, even when the remote app is idle. Any app with microphone access on the shared Mac can use the virtual input. On the shared Mac, **Settings… → Audio** shows whether Tidalock Microphone is the default. Tidalock respects a manual input change across microphone retries. Choose **Use Tidalock Microphone as Default** to switch back. When forwarding stops, Tidalock restores the previous input if it’s available and Tidalock Microphone is still the default. After an unexpected quit it tries again at the next launch.

The system-wide driver stays installed and supplies silence without a feed. To uninstall, turn off **Use Remote Microphone**, remove only `TidalockMicrophone.driver` from the HAL folder and restart the shared Mac.

## Build on macOS

With Xcode Command Line Tools installed, run these commands from the repository root.

```sh
make test
make install
open ~/Applications/Tidalock.app
```

Local builds automatically use a valid **Apple Development** certificate and its private key from your Keychain. The first time the signed build requests access to **Tidalock pairing**, choose **Always Allow** if you trust the build. Rebuilding with the same identity lets Keychain recognize it. Switching between development and release builds can prompt again.

If you don’t have a development certificate, create one in **Xcode → Settings → Accounts → Manage Certificates**. Without one, builds fall back to ad hoc signing and may prompt again after each change.

When several identities are available, Tidalock checks them in fingerprint order and selects the first that passes macOS code signing and revocation checks. If macOS cannot confirm any candidate’s status, the build stops. Check your network connection and certificate validity before retrying.

To pin an identity, run `security find-identity -v -p codesigning` and set `TIDALOCK_SIGN_IDENTITY` to the 40-character fingerprint of the Apple Development entry. Pinned identities must pass the same checks. Set it to `-` for ad hoc signing. The next `make install` picks up changes without a clean build. Use `make package` for a local archive.

## Compatibility and privacy

The Mac app reuses the Direct Screen Sharing Keychain pairing to support existing installations. Forgetting it affects both apps. Run only one at a time. Linux stores its private pairing in `~/.local/state/tidalock/pair`. Never publish this file. The protocol uses UDP 49378 for discovery and TCP 49379 and 49380 for video and menu commands. Optional Mac-to-Mac system audio uses TCP 49381 and microphone forwarding uses TCP 49382 on the Thunderbolt Bridge.

## Releases

[Release builds](https://github.com/amebalabs/tidalock/releases/latest) receive signed updates through Sparkle. See the [release guide](Release/README.md) for beta builds and signing checks.

## Credits

Based on [Direct Screen Sharing](https://github.com/jaytel0/direct-screen-sharing/tree/5e29b5fcdfb80ffe6e96e00c006fada37d942c40). The original copyright notice is preserved in the [MIT license](LICENSE).
