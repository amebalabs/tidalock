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
- [x] Add an offline visual benchmark, an idle click workload and bounded, opt-in frame tracing on Mac and Linux.
- [x] Compare reverse streaming at 4K60, 5K60 and 4K120 over Thunderbolt. Test lossless scroll copies, partial updates and parallel encoding against the same moving workload.
- [x] Offer 1× rendering on headless Omarchy without reducing the logical workspace and slow the preview when the Mac viewer is hidden.
- [x] Expose the managed Omarchy desktop through `tidalock status`, `connect`, `switch` and `disconnect`.
- [ ] Repeat under native headless Hyprland with concurrent transfers and audio. Compare capture cadence with ScreenCaptureKit and measure physical input to screen before claiming local-equivalent latency.
- [ ] Remember multiple trusted peers with separate settings. Keep one active peer at a time and test switching, forgetting and reconnecting without leaking data across peers.

**Transfer pacing decision:** keep the sender unthrottled. In short 4K60 Thunderbolt trials with headless Sway, a browser workload and repeated 256 MiB copies to Mac, one six-second loaded sample showed five freezes. Two clean repeats sustained 54–55 decoded marker changes/s with no freezes at 820–824 MiB/s. A paced trial delivered 55 changes/s at 472 MiB/s. The first outlier remains unexplained. These samples measure decoded Metal textures, not display presentation or input latency.

### Headless measurements after 0.11.0

The Linux encoder now verifies vertical scroll copies against the previous complete image, trims unchanged scanlines, and uses up to six workers only above a 4K frame’s worth of dirty tiles. In a synthetic 5K test on Deimos, a 23 px scroll fell from 11,447,516 to 299,398 bytes, median encode time from 51.1 to 7.3 ms. Full changes went from 48.8 to 13.6 ms. These are codec timings, not interactive latency.

A separate Thunderbolt test alternated the original and candidate encoder within a 72 s session per mode, discarding the first second of each six-second block. Chromium ran the motion workload in disposable headless Sway with software rendering on Deimos. Titan decoded to shared Metal buffers. The click column measures a test pointer event injected **on Deimos** to the returning decode ACK for the changed patch. It excludes physical input, Mac event delivery and display presentation.

| Requested | Marker changes/s, old → new | Payload MiB/s | Median click → ACK (ms) |
|---|---:|---:|---:|
| 4K60 | 49.9 → 48.6 | 43.7 → 13.7 | 89 → 80 |
| 5K60 | 28.4 → 32.3 | 37.6 → 39.9 | 150 → 101 |
| 4K120 | 47.3 → 42.5 | 43.2 → 14.6 | 83 → 85 |

These are individual runs, not guarantees. Host load varied considerably. The 5K gain did not hold in every loaded trial; 4K120 delivery remains a concern. A separate local Linux view-only test at a fixed 2560 × 1440 logical workspace measured 26–31 transmitted frames/s at 2× versus 64–76 at 1×, with hidden previews below 5 frames/s. This test used a local authenticated receiver, not the Mac viewer. Keep 2× as the default for text clarity.

### Isolating capture and decode

The current desk uses 5K at 60 Hz on both ends (16.7 ms per refresh). A negotiated 120 Hz ceiling does not mean the display refreshes at that rate. The following follow-up tests isolate stages; they are **not** another cable or input-to-display measurement.

- Titan replayed 96 Deimos packets per mode (4K60, 4K120, 5K60) into shared Metal buffers. All 288 frame hashes matched the round-robin decoder. Reusing the freshest available non-reference buffer and decoding single-row repairs inline reduced mean 5K motion decode from 0.75–0.77 to 0.69 ms. With three synthetic single-pixel edits after each moving frame, mean decode fell from 0.58 to 0.30 ms. Median isolated caret updates fell from 0.09 to 0.014 ms. These replays do not model GPU contention or presentation. Keep four slots for outstanding draws and screenshots.
- On Deimos, alternating encoder worker counts under software-rendered Sway shortened encoding but increased time waiting for the next capture. At 4K120, four workers lowered median encode from 5.64 to 2.63 ms while marker changes fell from 47 to 45/s. A second capture buffer and early requests did not consistently improve cadence. Keep the single-buffer path. On Titan, caching packet storage and batching horizontal stale repairs also showed no repeatable improvement.
- At 5K60 on Deimos, `bench::capture` (cursor off, five seconds, two runs per configuration in reverse order) measured 33.8–34.0 changed frames/s with Pixman and Chromium `--disable-gpu`, 34.0–34.2 with Pixman and Chromium GL, 33.4–33.8 with GLES2 and `--disable-gpu`, and 57.2–58.2 with GLES2 and Chromium GL. Both rendering choices mattered. The GLES2 output offered XBGR8888, previously rejected; the new encoder converts only outgoing tile pixels. This enables that configuration, not a 70% speedup on an already accelerated desktop.

### Latency experiments: AMD capture and Mac presentation

- Deimos, disposable GLES2 Sway and Chromium GL, 5K60. Generic linear GBM buffers were a regression: CPU read and encode took about 54 ms. Cacheable AMD GTT buffers avoided that penalty. In two alternating runs per path (shared, DMA, DMA, shared), median time from Sway's frame timestamp to the end of encoding fell from 7.3–10.3 to 4.6–4.9 ms with control, and from 10.4–10.5 to 7.0–7.6 ms with the cursor composited. With control, p95 gaps between distinct encoded markers fell from 31.9–32.7 to 20.8–22.8 ms. These are steady-state samples, excluding the first second after the first frame; host load varied and some runs took seconds to start. This clock comparison is specific to Sway on this machine, not a portable Wayland clock guarantee. Keep `TIDALOCK_AMD_CAPTURE=1` opt-in until tested on native Hyprland.
- Titan, 5120 × 2880 Metal drawable in a small test window, alternating sync on/off/off/on. At 60 submissions/s, median submit-to-window-capture time for a numbered marker went from 32–33 to 8–9 ms. ScreenCaptureKit saw seven gaps above 23 ms per unsynchronized trial versus none with sync. For intermittent updates, medians were 12–15 vs 5–8 ms. A captured window is not the physical panel: the unsynchronized layer can publish multiple frames per refresh. Keep sync on by default. A third drawable and display-link scheduling did not improve the baseline consistently.
- Next: test both options independently and together on the installed Titan–Deimos path. Check for visible tearing, sustained frame pacing, CPU load, first frame after idle, and physical input-to-screen latency. Do not add results from separate stage tests.

## 3. Use both physical monitors

**Goal:** control either computer with one keyboard and pointer, without streaming video when both screens are in front of you.

- [ ] Allow audio and input independently of video. Keep each permission explicit and bound to the active paired computer.
- [ ] Start with shortcut-based switching and an always-local escape. Release held keys and buttons on focus changes, disconnect, sleep and crashes.
- [ ] Add pointer edge crossing and monitor arrangement, first for Mac and Omarchy. Keep explicit switching available.
- [ ] Exercise mixed scaling, remapped keyboards, wake, unplug and version compatibility on real hardware before calling this stable.

## Later, if useful

Explore Open on Other Computer, Mac Shortcuts and CLI actions, camera forwarding and individual remote windows. Keep cloud accounts, internet relays and concurrent multi-peer streaming out of scope.
