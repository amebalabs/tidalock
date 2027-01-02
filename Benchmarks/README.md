# Visual benchmark (macOS and Linux)

This measures what survives to a **viewer recording**. Unlike `Drag.swift`, it needs no Tidalock build, instrumentation or special endpoint. The workload is a local browser file; analysis uses Node.js 20+ and FFmpeg 6+ on PATH. No npm packages or network access required.

1. Open `Benchmarks/workload.html` locally on the host in a foreground browser. Use a 16:9 viewport if possible. The fixed 1920×1080 canvas stretches to the viewport. A scrolling station log and a simulated dragged panel are deterministic functions of a 60 Hz clock (append `#120` to the file URL for a 120 Hz clock). The top stripe encodes the visible frame number; it must stay unobscured.
2. View the host through Tidalock. For comparable runs, hold host/browser, viewport, viewer scale, refresh rates, network and recording settings constant. Allow warmup, then supply a 30–60 s viewer recording at the chosen clock rate or faster, including repeated frames. Use a trusted local file. This tool does not record the screen or send input.
3. The first video stream must show **only the full canvas**, edge to edge, at least 480 pixels wide. Trim out setup, browser chrome, borders and letterboxing before analysis. For example, from the repository root (replace crop dimensions and offsets in recorded pixels):

```sh
ffmpeg -i viewer.mov -vf crop=1920:1080:32:80 -an -fps_mode passthrough -c:v ffv1 canvas.mkv
node Benchmarks/analyze.cjs canvas.mkv
node --test Benchmarks/visual.test.cjs
```

Tests use the host's marker drawing code and an in-memory synthetic YUV4MPEG recording. Without FFmpeg, run just the metric and validation cases with `node --test --test-name-pattern='completed|nearest|reject' Benchmarks/visual.test.cjs`.

## Reading the JSON

- `changesPerSecond` counts ID transitions per elapsed recording second, not decoded video FPS. `skippedTicks` sums missing clock ticks between observations. It cannot attribute loss to the host renderer, transport, viewer or recorder. Compare against a direct host recording under matching conditions.
- `intervalMs` gives nearest-rank p50/p95/p99 between changes, counting from the first sample. `trailingHoldMs` has no closing transition, so it is excluded from percentiles. `freezes` counts holds ≥250 ms, including a qualifying trailing hold; `frozenMs` sums their entire observed durations. Boundary holds are lower bounds. Use long enough runs for meaningful tails (at least hundreds of changes).
- Analysis preserves presentation timestamps and fails the run on missing/ambiguous markers, sync or complement mismatch, reversed IDs, missing or non-increasing timestamps, sample gaps over 100 ms, less than one second, or no motion. A static clip cannot distinguish a total freeze from a paused source. Avoid variable-rate recorders that omit unchanged frames, frame interpolation, cuts, reloads and crossing the 20-bit counter wrap (~4 h 51 min at 60 Hz, half that at 120 Hz). Short clips only: the analyzer buffers marker rows and FFmpeg diagnostics with a 64 MiB limit.

The marker samples one region, not whole-frame consistency or text quality. A valid but wrong marker can still pass. Browser scheduling can skip ticks; recording adds load and quantizes timing. This is neither input latency nor a measurement of real OS window dragging. For a separate input test, film a physical click and the viewer’s **Click Response** patch together with a high-speed camera. The patch toggles on pointer down. For an idle-desktop comparison, append `#click` to the workload URL. Only the patch redraws on input, without an animation loop. This mode has no moving marker and is not input to `analyze.cjs`.

## Comparing runs

Record the same workload at 4K60, 5K60 and, where supported, 4K120. Compare steady state with a large file copy, audio and microphone enabled, and a separate resize run. Compare text against a matching source screenshot, not a later frame of the recording. Keep inspector statistics alongside the recording: a decoded or presented frame is not necessarily a visible change.

For a static typography reference, reload the workload with `#text` appended. Capture the same settled canvas on the host and viewer at 1:1, save lossless PNGs, and remove any borders without resizing. Inspect the 10–29 px rows side by side. To quantify differences, compare the two equally sized crops with `ffmpeg -i host.png -i viewer.png -lavfi ssim -f null -`. SSIM measures image similarity, not legibility; even small alignment or color-space differences affect it.

## Isolate the Linux encoder

From `linux/`, run `cargo test --release --locked bench::encode -- --ignored --nocapture --test-threads=1`. This needs no compositor or peer. It times alternating 5K images, a 23-pixel scroll in both directions, an unchanged desktop and a small caret edit. The scroll packet includes the newly exposed edge. Compare an optimized build against the same workload on the same machine; times vary with CPU contention. A shorter encode time does not guarantee more frames reach the viewer.

## Separate capture cadence from transport

On an **isolated** Wayland desktop, show the motion workload full-screen and run `cargo test --release --locked bench::capture -- --ignored --nocapture --test-threads=1` from `linux/`. It samples five seconds each with and without the compositor cursor, paced at 60 Hz. The cursor-off run corresponds to controlled sessions. Divide **changed**, not total captures, by five. The longest gap measures time between changed captures. This benchmark reads the active output and runs the encoder; it has no socket, viewer or display timing.

When comparing headless Sway renderers, keep the application renderer fixed as well. Record the output size and refresh, `WLR_RENDERER`, and whether the browser was launched with `--disable-gpu`. A 60 Hz moving chart may produce far fewer than 60 distinct images per second. Check `reverse::tests::capture` with `--ignored` on a 5120 × 2880 test output for a pixel comparison, including red-first shared-memory buffers.

### AMD capture comparison

On a disposable GPU-backed Wayland session with one AMD render node, compare the same workload with `TIDALOCK_AMD_CAPTURE` unset and set to `1`. Alternate the order and confirm the DMA-BUF run actually logs `Using cacheable AMD DMA-BUF capture` with no subsequent fallback. Compare frame gaps and encoding time as well as counts. For a pixel check, leave `workload.html#text` still and unobstructed, with no clock, notifications or animations. Run from `linux/`:

```sh
cargo test --release --locked same_visible_pixels -- --ignored --nocapture
TIDALOCK_AMD_CAPTURE=1 cargo test --release --locked sync_failure_restarts -- --ignored --nocapture
```

The first compares all visible color channels across two sequential captures, ignoring non-image padding and unused alpha. The second forces a CPU synchronization failure after a successful DMA capture and checks that the same output continues through shared memory.

## Frame traces

For per-stage timing, launch the Mac executable or Linux reverse host with `TIDALOCK_TRACE_DIR` set to an existing absolute writable directory. Each process writes a private `frames-*.csv` with monotonic seconds, stage, byte count, elapsed seconds and optional sequence. Writing is asynchronous and bounded; rows can be lost under load or on exit. Leave the variable unset for baseline runs.

```sh
node Benchmarks/trace.cjs /path/to/frames.csv
node --test Benchmarks/trace.test.cjs
```

Analyze one local trace at a time. The Linux clock starts at trace creation; never subtract timestamps across computers. The Linux trace covers transmitted frames only. `Encode` includes tile comparison and compression; `Send` includes encryption and socket writes. They report the same packet bytes, so don’t add them. `encodeStartToDecodeAckMs` pairs the start of encoding with receipt of the corresponding authenticated decode acknowledgement. It excludes compositor and capture time, presentation and physical input latency. Intervals include genuine desktop inactivity and time away from the viewer; long intervals alone don’t prove a stall.
