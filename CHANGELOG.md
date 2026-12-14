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


