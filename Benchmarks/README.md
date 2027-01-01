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

The marker samples one region, not whole-frame consistency or text quality. A valid but wrong marker can still pass. Browser scheduling can skip ticks; recording adds load and quantizes timing. This is neither input latency nor a measurement of real OS window dragging. For a separate input test, film a physical click and the viewer’s **Click Response** patch together with a high-speed camera. The patch toggles on pointer down.

## Comparing runs

Record the same workload at 4K60, 5K60 and, where supported, 4K120. Compare steady state with a large file copy, audio and microphone enabled, and a separate resize run. Compare text against a matching source screenshot, not a later frame of the recording. Keep inspector statistics alongside the recording: a decoded or presented frame is not necessarily a visible change.

For a static typography reference, reload the workload with `#text` appended. Capture the same settled canvas on the host and viewer at 1:1, save lossless PNGs, and remove any borders without resizing. Inspect the 10–29 px rows side by side. To quantify differences, compare the two equally sized crops with `ffmpeg -i host.png -i viewer.png -lavfi ssim -f null -`. SSIM measures image similarity, not legibility; even small alignment or color-space differences affect it.

For per-stage timing, launch the Mac executable with `TIDALOCK_TRACE_DIR` set to an existing writable directory. Each process writes a private `frames-*.csv` with monotonic seconds, stage, byte count, elapsed seconds and optional sequence. Clocks are local to each machine. Writing is asynchronous and bounded; rows can be lost under load or on abnormal exit. Leave the variable unset for baseline runs.
