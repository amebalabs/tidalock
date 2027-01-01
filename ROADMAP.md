# Tidalock roadmap

Two computers, one workstation, one cable. Keep the direct connection, local pairing and no-account setup. These are milestones, not release numbers. Ship finished pieces together when they’re ready.

## 1. Move work between computers

**Goal:** take a screenshot, switch computers, paste it into an app and get back to work without managing a connection.

- [x] Copy a remote screenshot at the stream’s original resolution in the Mac viewer.
- [x] Share clipboard images by mutual opt-in between Macs.
- [x] Share PNG images with Omarchy and verify both directions over a physical cable.
- [x] Switch between the Mac viewer and the previous local app with one configurable shortcut.
- [ ] Check switching with physical keys in full screen and with keyboard passthrough on. Check screenshot sharing with an older peer and a disconnect mid-copy.
- [x] Copy in Finder and transfer only on explicit paste to a folder on another Mac or Omarchy. Keep Send to Downloads separate, with cancellation, repeat paste and Show Received Files on Mac.
- [x] Export local Wayland file selections on explicit paste, recheck source identity, and support opt-in Option-drops into Finder with Downloads fallback.
- [ ] Verify Finder’s Quick Action and Accessibility drop targeting on two installed Macs. Explore native ⌘V only if a clipboard manager reading the board cannot trigger a transfer.

## 2. Make the desk predictable

**Goal:** move the viewer between displays, sleep, wake and reconnect without rearranging the workspace or guessing what went wrong.

- [x] Let headless Omarchy follow the viewing display or window, or keep its current mode without reconnecting.
- [x] Adapt Mac-to-Mac streams without reconnecting or changing the logical workspace. Keep a fixed mode.
- [x] Pair Mac mouse presses, drags and releases. Show common Mac cursor shapes on Mac and Linux viewers while keeping pointer movement local.
- [x] Show connection diagnostics and a copyable, privacy-safe report. Distinguish delivered frame rate, transport round trip and local presentation delay.
- [x] Offer lock on disconnect and an explicit pause for clipboard sharing. Recheck the selected microphone and recover from capture interruptions.
- [ ] Verify physical microphone interruption, lock behavior and live resizing across two installed Macs.
- [x] Add an offline visual benchmark and bounded, opt-in frame tracing.
- [ ] Repeat the 4K60 transfer test over longer intervals, then measure 5K60 and 4K120 and compare ScreenCaptureKit cadence before tuning.
- [ ] Remember multiple trusted peers with separate settings. Keep one active peer at a time and test switching, forgetting and reconnecting without leaking data across peers.

**Transfer pacing decision:** keep the sender unthrottled. In short 4K60 Thunderbolt trials with headless Sway, a browser workload and repeated 256 MiB copies to Mac, one six-second loaded sample showed five freezes. Two clean repeats sustained 54–55 decoded marker changes/s with no freezes at 820–824 MiB/s. A paced trial delivered 55 changes/s at 472 MiB/s. The first outlier remains unexplained. These samples measure decoded Metal textures, not display presentation or input latency.

## 3. Use both physical monitors

**Goal:** control either computer with one keyboard and pointer, without streaming video when both screens are in front of you.

- [ ] Allow audio and input independently of video. Keep each permission explicit and bound to the active paired computer.
- [ ] Start with shortcut-based switching and an always-local escape. Release held keys and buttons on focus changes, disconnect, sleep and crashes.
- [ ] Add pointer edge crossing and monitor arrangement, first for Mac and Omarchy. Keep explicit switching available.
- [ ] Exercise mixed scaling, remapped keyboards, wake, unplug and version compatibility on real hardware before calling this stable.

## Later, if useful

Explore Open on Other Computer, Shortcuts and CLI actions, camera forwarding and individual remote windows. Keep cloud accounts, internet relays and concurrent multi-peer streaming out of scope.
