# Tidalock

Connect two Macs, use your Mac from Omarchy, or bring Omarchy into a Mac window over a direct Thunderbolt or USB4 connection. For Mac–Omarchy sessions, switch direction from either menu bar. Video and input stay on the cable.

| From the Omarchy menu | Result |
| --- | --- |
| **Built-in display** | Work in the MacBook’s existing Spaces. |
| **Virtual 5K display** | Add a separate 5120 × 2880 desktop to the Mac. |
| **Share with control** | Use the Mac keyboard and pointer on Omarchy. |
| **Share view only** | Show Omarchy without accepting remote input. |

The Mac menu also offers full screen and disconnect. Once paired, the Mac can start viewing or controlling Omarchy immediately over the authenticated menu link. Pair only with a Mac you trust. The menu link starts at login on Omarchy. Video starts on request and reconnects after link loss until you disconnect.

## Requirements

- Apple silicon running macOS 14 or later with Xcode Command Line Tools.
- For Mac–Omarchy sessions, Omarchy with the Quickshell bar, Rust stable, pkgconf, OpenSSL and SDL2 compatibility libraries.
- A direct Thunderbolt or USB4 networking connection with IPv4 configured on both ends.

**Current capture limit** — sharing Omarchy requires a single 5120 × 2880 Wayland output with wlr-screencopy v3. Control also needs virtual pointer support and access to `/dev/uinput`. Viewing the Mac works independently of this restriction. Mac capture supports up to 5120 × 2880 and negotiates up to 120 Hz. Omarchy capture targets 60 Hz.

## Install

Clone this repository on each machine and run the commands from its root.

### Mac

```sh
make test
make install
open ~/Applications/Tidalock.app
```

Choose **Secondary Mac** to connect to Omarchy in either direction. Allow Local Network and Screen Recording for initial Mac sharing, plus Accessibility for remote input. Viewing an already paired Omarchy machine does not require Mac capture permission. Local builds are ad hoc signed. macOS may ask again after a rebuild. Use `make package` to create a local app archive.

### Mac to Mac

Install Tidalock on both Macs. Choose **Main Mac** on the viewing computer and **Secondary Mac** on the computer you want to control. Connect the cable, allow Local Network on both Macs and grant Screen Recording on the Secondary Mac. For remote input, also grant Accessibility there. Click **Connect** on the Main Mac and **Pair & Allow** on the Secondary Mac.

The Main Mac displays a virtual 5K desktop from the Secondary Mac. Paired Macs reconnect automatically. Use **Pause** to suspend sharing. Each installation remembers one peer, so switching an existing pairing requires **Forget Computer**.

### Omarchy

```sh
./linux/desktop/install.sh
```

Connect the cable, then click the monitor beside the network icon and choose **Built-in display**. Confirm **Pair & Allow** on the Mac. Use a trusted cable for this first exchange. Discovery is unauthenticated. Later connections verify pinned keys and encrypt traffic.

See the [Linux guide](linux/README.md) for interface configuration, firewall rules, keyboard mapping, command-line options and testing.

## Compatibility and privacy

The Mac app reuses the Direct Screen Sharing Keychain pairing to support existing installations. Forgetting it affects both apps. Run only one at a time. Linux stores its private pairing in `~/.local/state/tidalock/pair`. Never publish this file. The protocol uses UDP 49378 for discovery and TCP 49379 and 49380 for video and menu commands.

## Releases

Download the [latest release](https://github.com/amebalabs/tidalock/releases/latest) when available. Release builds use Developer ID signing, Apple notarization and signed Sparkle updates. See the [release guide](Release/README.md) for beta builds and signing checks.

## Credits

Based on [Direct Screen Sharing](https://github.com/jaytel0/direct-screen-sharing/tree/5e29b5fcdfb80ffe6e96e00c006fada37d942c40). The original copyright notice is preserved in the [MIT license](LICENSE).
