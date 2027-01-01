import AppKit
import CoreMedia
import OSLog
import ScreenCaptureKit

func makeDisplay(_ rate: UInt32) -> CGDirectDisplayID {
  let widths = VirtualScale.modeWidths
  return makeVirtualDisplay(rate, widths, widths.count)
}

final class Host: NSObject, SCStreamOutput, SCStreamDelegate {
  let session: Session
  let controlEnabled: Bool
  let control = Control()
  var viewerActivity = ViewerActivity()
  private(set) var display: CGDirectDisplayID = 0
  private var captureTask: Task<Void, Never>?
  private var recovery = DisplayRecovery()
  private var scale: VirtualScale
  private var mainDisplay = MainDisplay()
  private var layout = DisplayLayout()
  private(set) var mainDisplayFailed = false
  private var fellBack = false
  private var pixelWidth: Int
  private var pixelHeight: Int
  // Keep the viewer's target across workspace scale changes. A smaller
  // backing surface limits the current capture, not the next one.
  private var requestedSize: DesktopExtent?
  private var backingWidth: Int?
  private var resizing = false
  private var cursorTimer: Timer?
  private var sentCursor = CursorShape.arrow
  private var cursorPending = false
  private var lastPointer = 0.0
  // Only the serial sender advances the wire geometry. An old capture may
  // still be encoding when the next capture configuration takes effect.
  private var encodedSize: DesktopExtent
  private var startedTransmission = false
  private var stream: SCStream?
  private lazy var legacy = Encoder()
  private var tiles: TileEncoder?
  private var reference: CVPixelBuffer?
  private let mailbox: CaptureMailbox<CVPixelBuffer>
  var readyForAudio: Bool { mailbox.readyForInput }
  var stalled: Bool { mailbox.stalled() }
  private let sender = DispatchQueue(label: "display.send", qos: .userInteractive)
  // Written exclusively on the serial capture callback queue.
  private weak var captureStream: SCStream?
  private var scaled = false
  private var firstFrame = true
  private var compareAll = true
  private var lastScan = 0.0
  private let captureRate = FrameRate("Capture")
  private let transmitRate = FrameRate("Encode and send")
  private let roundTrip = FrameRate("Capture to decode reply")

  func statistics(at time: TimeInterval) -> ConnectionStats {
    ConnectionStats(role: .host, width: pixelWidth, height: pixelHeight,
      localRefresh: display == 0 ? nil : CGDisplayCopyDisplayMode(display)?.refreshRate,
      control: controlEnabled,
      tiled: session.tileRate != nil, video: transmitRate.totals, feedback: roundTrip.totals,
      tcpMilliseconds: session.wire.tcpRoundTrip, time: time)
  }
  let captureQueue = DispatchQueue(label: "capture", qos: .userInteractive)
  private var packed: UnsafeMutableRawPointer?
  init(session: Session, control: Bool) {
    self.session = session
    let extent = session.virtualExtent
    scale = VirtualScale.preference(for: extent)
    pixelWidth = extent.w
    pixelHeight = extent.h
    encodedSize = extent
    requestedSize = session.liveMac ? extent : nil
    controlEnabled = control
    mailbox = CaptureMailbox(limited: session.tileRate != nil)
    if session.nativeDisplay {
      var ids = [CGDirectDisplayID](repeating: 0, count: 32)
      var count: UInt32 = 0
      if CGGetActiveDisplayList(32, &ids, &count) == .success {
        display = ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 } ?? 0
      } else { display = 0 }
    }
    super.init()
  }
  deinit { packed?.deallocate() }
  func run() {
    if session.nativeDisplay && display == 0 {
      report(session, "Open the MacBook display to share it.")
      return
    }
    beginCapture()
    DispatchQueue.global(qos: .userInteractive).async { self.inputs() }
  }

  private func trackCursor() {
    lastPointer = FrameRate.time
    guard cursorTimer == nil else { return }
    let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.sampleCursor() }
    RunLoop.main.add(timer, forMode: .common)
    cursorTimer = timer
  }

  private func sampleCursor() {
    if cursorTimer != nil && FrameRate.time - lastPointer >= 2 {
      cursorTimer?.invalidate()
      cursorTimer = nil
    }
    guard !cursorPending, lastPointer > 0, mailbox.readyForInput,
      !Controller.shared.sleeping, !Controller.shared.sessionInactive,
      viewerActivity.reportedAway != true else { return }
    let inside = CGEvent(source: nil).map { CGDisplayBounds(display).contains($0.location) } ?? false
    let shape: CursorShape = inside ? .current() : .arrow
    guard shape != sentCursor else { return }
    cursorPending = true
    sender.async {
      do { try self.session.send(shape.packet) } catch { self.session.wire.stop() }
      DispatchQueue.main.async {
        self.sentCursor = shape
        self.cursorPending = false
      }
    }
  }

  private func beginCapture(coalesce: Bool = false) {
    captureTask = Task { @MainActor in
      guard !Task.isCancelled, Controller.shared.host === self else { return }
      do {
        // Avoid submitting every intermediate mode to WindowServer when
        // the user clicks through several sizes in quick succession.
        if coalesce { try await Task.sleep(nanoseconds: 150_000_000) }
        guard let screen = try await self.readyScreen(), !Task.isCancelled else { return }
        try await self.start(screen)
      } catch {
        self.captureFailed(error, current: !Task.isCancelled)
      }
    }
  }

  // Keep the authenticated connection, encoder reference and outstanding
  // acknowledgements. Only the SCStream is specific to this display layout.
  func restartVirtualCapture() {
    guard !session.nativeDisplay, Controller.shared.host === self else { return }
    stopCapture()
    beginCapture()
  }

  func selectScale(_ requested: VirtualScale) {
    guard !session.nativeDisplay, Controller.shared.host === self else { return }
    let mode = VirtualScale.liveMode(display)
    if mode.isMirrored {
      Controller.shared.scalePanel.mirrored(mode.scale ?? scale)
      return
    }
    if requested == scale, mode.scale == scale, mailbox.readyForInput {
      Controller.shared.scalePanel.applied(scale, display: display, fallback: false)
      return
    }
    scale = requested
    fellBack = false
    stopCapture()
    beginCapture(coalesce: true)
  }

  func displayLayoutChanged() {
    if !session.nativeDisplay { layout.changed(at: FrameRate.time) }
  }

  func checkCapture() {
    // A stationary pointer can change shape as content moves underneath it.
    // Use the existing 300 ms tick while idle rather than a permanent 30 Hz timer.
    if cursorTimer == nil && lastPointer > 0 { sampleCursor() }
    let now = FrameRate.time
    guard !session.nativeDisplay, !Controller.shared.sleeping else { return }
    if stream != nil, layout.needsCheck(at: now), let screens = DisplayLayout.active() {
      let missing = !screens.contains(display)
      let changed = layout.topologyChanged(screens)
      let current = CGMainDisplayID()
      if !missing && !changed { mainDisplay.observe(virtual: display, current: current) }
      let restoreMain = changed && mainDisplay.wantsMain && current != display
        && UserDefaults.standard.bool(forKey: MainDisplay.key)
      if missing || (CGDisplayIsInMirrorSet(display) == 0
        && (VirtualScale.current(display) != scale || restoreMain))
      {
        restartVirtualCapture()
        return
      }
      layout.record(screens)
    }
    if let request = requestedSize, let stream, !resizing, mailbox.readyForInput,
      !control.hasHeldInput, !Controller.shared.sessionInactive {
      let size = request.limitedToBacking(backingWidth)
      if size.w != pixelWidth || size.h != pixelHeight { resize(size, stream: stream) }
    }
    guard recovery.frameOverdue(at: now) else { return }
    // A capture timeout alone says nothing about mode support. Only fall
    // back if the live display is still in a different mode.
    if VirtualScale.liveMode(display).shouldTryDefault(for: scale) {
      scale = .standard
      fellBack = true
      restartVirtualCapture()
      return
    }
    Logger().notice("Virtual capture timed out waiting for a usable frame")
    retryCapture("Screen capture produced no frames.")
  }

  private func retryCapture(_ reason: String) {
    // screenAwake starts a fresh stream when the display becomes available.
    if !session.nativeDisplay && Controller.shared.sleeping { return }
    guard !session.nativeDisplay, recovery.retry(at: FrameRate.time) else {
      report(session, reason)
      return
    }
    Logger().notice("Retrying virtual display capture")
    restartVirtualCapture()
  }

  private func captureFailed(_ error: Error, current: Bool) {
    let app = Controller.shared
    guard app.host === self else { return }
    // A user can stop sharing in macOS just as the stream is replaced.
    // Their decision applies to this host, even for a retired stream.
    switch DisplayRecovery.action(for: error, current: current) {
    case .pause:
      app.setPaused(true)
      app.end(nil)
    case .retry: retryCapture(error.localizedDescription)
    case .ignore: break
    }
  }

  // A retained display can be captured immediately. On first use, wait for
  // the new Retina mode to be visible to both WindowServer and ScreenCaptureKit.
  @MainActor private func readyScreen() async throws -> SCDisplay? {
    if session.nativeDisplay {
      guard let mode = CGDisplayCopyDisplayMode(display),
        (1...width).contains(mode.pixelWidth), (1...height).contains(mode.pixelHeight)
      else { throw Fault.unavailable }
      let content = try await SCShareableContent.excludingDesktopWindows(
        false, onScreenWindowsOnly: true)
      guard !Task.isCancelled, Controller.shared.active === session else { return nil }
      guard let screen = content.displays.first(where: { $0.displayID == display })
      else { throw Fault.unavailable }
      pixelWidth = mode.pixelWidth
      pixelHeight = mode.pixelHeight
      let extent = [UInt16(pixelWidth).bigEndian, UInt16(pixelHeight).bigEndian]
      try session.send(extent.withUnsafeBytes { Data($0) })
      return screen
    }
    let app = Controller.shared
    var transition = ScaleTransition(scale)
    var arrangementAttempts = 0
    recovery.starting(at: FrameRate.time)
    var nextCreation = display == 0 ? 0 : FrameRate.time + 3
    while !Task.isCancelled && app.host === self {
      let now = FrameRate.time
      // A sleeping WindowServer defers hotplugs. Destroying and recreating
      // the display now collides with the old display's still-live identity.
      guard app.displayWake.canConfigure(at: now, sleeping: app.sleeping) else {
        recovery.starting(at: now)
        try await Task.sleep(nanoseconds: 200_000_000)
        continue
      }
      if now >= nextCreation && (display == 0 || CGDisplayIsOnline(display) == 0) {
        display = makeDisplay(UInt32(session.tileRate ?? 60))
        transition = ScaleTransition(scale)
        arrangementAttempts = 0
        nextCreation = now + (display == 0 ? 1 : 3)
      }
      let mode = VirtualScale.liveMode(display)
      // Mirroring may have started during a restart. Keep the live mode
      // without replacing the user's preferred independent workspace.
      if mode.isMirrored, let current = mode.scale, current != scale {
        scale = current
        fellBack = false
        transition = ScaleTransition(scale)
      }
      if display != 0, CGDisplayIsActive(display) != 0,
        transition.ready(current: mode.scale, request: { scale.apply(to: display) })
      {
        let content = try await SCShareableContent.excludingDesktopWindows(
          false, onScreenWindowsOnly: true)
        guard !Task.isCancelled, app.host === self else { return nil }
        if !app.sleeping, let screen = content.displays.first(where: { $0.displayID == display }),
          screen.width == scale.width, screen.height == scale.height,
          VirtualScale.current(display) == scale
        {
          // WindowServer can report an active display before it accepts
          // origin changes. Wait for the selected mode, then retry briefly.
          let enabled = UserDefaults.standard.bool(forKey: MainDisplay.key)
          let screens = DisplayLayout.active()
          let changed = screens.map(layout.topologyChanged) ?? false
          let before = CGMainDisplayID()
          mainDisplayFailed = !mainDisplay.update(
            enabled: enabled, virtual: display, current: before, topologyChanged: changed,
            activate: MainDisplay.activate)
          if mainDisplayFailed {
            arrangementAttempts += 1
            if arrangementAttempts < 4 {
              try await Task.sleep(nanoseconds: 200_000_000)
              continue
            }
            // A mirrored or unavailable layout must not prevent streaming.
            Logger().notice("Could not change the main display")
          }
          if let screens { layout.record(screens) }
          if CGMainDisplayID() != before {
            // WindowServer can refresh both mode and coordinates on a main
            // display switch. Fetch a fresh SCDisplay after it settles.
            transition = ScaleTransition(scale)
            try await Task.sleep(nanoseconds: 100_000_000)
            continue
          }
          return screen
        }
      }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    return nil
  }
  // Leave WindowServer and the user's logical workspace alone. Reject late
  // buffers from the old configuration, but preserve their FIFO ACK credits.
  private func resize(_ size: DesktopExtent, stream: SCStream) {
    resizing = true
    recovery.starting(at: FrameRate.time)
    let resampled = backingWidth != size.w
    captureQueue.sync {
      // This is only an output resample. The logical input coordinate space
      // is unchanged, so keep accepting keystrokes and finish queued frames.
      pixelWidth = size.w
      pixelHeight = size.h
      firstFrame = true
      compareAll = true
      scaled = resampled
    }
    captureTask = Task { @MainActor in
      guard self.stream === stream, !Task.isCancelled else { return }
      defer { if self.stream === stream { self.resizing = false } }
      do {
        try await stream.updateConfiguration(self.configuration())
      } catch {
        self.captureFailed(error, current: self.stream === stream && !Task.isCancelled)
      }
    }
  }

  private func configuration() -> SCStreamConfiguration {
    let c = SCStreamConfiguration()
    c.width = pixelWidth
    c.height = pixelHeight
    if !session.nativeDisplay {
      // Resample once at capture, directly into the negotiated stream size.
      c.scalesToFit = true
      c.destinationRect = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
    }
    c.pixelFormat = kCVPixelFormatType_32BGRA
    c.colorSpaceName = CGColorSpace.displayP3
    c.showsCursor = !controlEnabled
    // Use the actual display cadence. The two extra surfaces cover
    // our immutable reference and the one waiting capture.
    c.minimumFrameInterval = session.nativeDisplay
      ? CMTime(value: 1, timescale: CMTimeScale(session.tileRate ?? 60)) : .zero
    c.queueDepth = session.tileRate == nil ? 3 : 5
    return c
  }

  @MainActor private func start(_ screen: SCDisplay) async throws {
    backingWidth = CGDisplayCopyDisplayMode(display)?.pixelWidth
    if let size = requestedSize?.limitedToBacking(backingWidth) {
      pixelWidth = size.w
      pixelHeight = size.h
    }
    let filter = SCContentFilter(display: screen, excludingWindows: [])
    let stream = SCStream(filter: filter, configuration: configuration(), delegate: self)
    self.stream = stream
    let resampling = !session.nativeDisplay && backingWidth != pixelWidth
    captureQueue.sync {
      captureStream = stream
      scaled = resampling
      firstFrame = true
      compareAll = true
    }
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
    try await stream.startCapture()
    guard !Task.isCancelled, self.stream === stream else {
      try? await stream.stopCapture()
      return
    }
    let mode = CGDisplayCopyDisplayMode(display)
    let hz = mode?.refreshRate ?? 0
    Logger().notice("Backing \(mode?.pixelWidth ?? 0, privacy: .public) × \(mode?.pixelHeight ?? 0, privacy: .public), stream \(self.pixelWidth, privacy: .public) × \(self.pixelHeight, privacy: .public)")
    Logger().notice(
      "Display capture active at \(hz, privacy: .public) Hz, tiles \(self.session.tileRate != nil,privacy:.public)"
    )
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    DispatchQueue.main.async {
      let current = self.stream === stream
      if current { self.stream = nil }
      self.captureFailed(error, current: current)
    }
  }
  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard stream === captureStream else { return }
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
      as? [[SCStreamFrameInfo: Any]]
    let a = attachments?.first ?? [:]
    let status = (a[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
    if status == .idle { return }
    if status == .stopped {
      captureStream = nil
      mailbox.resetCapture()
      // Let the delegate distinguish an intentional stop from an interruption.
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        guard self.stream === stream else { return }
        self.retryCapture("Screen capture stopped.")
      }
      return
    }
    if status == .started { compareAll = true }
    if session.liveMac, let image = sample.imageBuffer,
      CVPixelBufferGetWidth(image) != pixelWidth || CVPixelBufferGetHeight(image) != pixelHeight {
      return
    }
    guard status == .complete || status == .started, sample.isValid, let b = sample.imageBuffer,
      CVPixelBufferGetWidth(b) == pixelWidth, CVPixelBufferGetHeight(b) == pixelHeight,
      CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_32BGRA
    else {
      // Blank, suspended and malformed samples can all be the last
      // callback. Stop accepting input until a usable frame is delivered.
      compareAll = true
      guard !session.nativeDisplay, !firstFrame else { return }
      firstFrame = true
      mailbox.resetCapture()
      DispatchQueue.main.async {
        guard self.stream === stream else { return }
        self.releaseInput()
        self.recovery.interrupted(at: FrameRate.time)
        Logger().notice("Virtual capture interrupted, frame status \(status?.rawValue ?? -1, privacy: .public)")
      }
      return
    }

    if firstFrame {
      firstFrame = false
      DispatchQueue.main.async {
        guard self.stream === stream, !self.session.nativeDisplay else { return }
        self.recovery.receivedFrame()
        if CGDisplayIsInMirrorSet(self.display) == 0 {
          self.scale.save(for: self.session.virtualExtent)
        }
        Controller.shared.scalePanel.applied(self.scale, display: self.display, fallback: self.fellBack)
        self.fellBack = false
      }
    }
    let now = FrameRate.time
    let displayTime = (a[.displayTime] as? UInt64).map {
      CMClockMakeHostTimeFromSystemUnits($0).seconds
    }
    let origin = displayTime.flatMap { $0 > 0 && $0 <= now ? $0 : nil } ?? now
    captureRate.mark(at: now, started: origin)
    let damage: Damage
    // A scaled frame's dirty rectangles may describe source pixels.
    let resampled = (a[.contentScale] as? NSNumber).map { $0.doubleValue != 1 } ?? false
    if compareAll || scaled || resampled || now - lastScan >= 1 {
      damage = .full
      lastScan = now
      compareAll = false
    } else {
      damage = Damage(rects: a[.dirtyRects] as? [CGRect])
    }
    if mailbox.offer(b, damage: damage, capturedAt: origin) { scheduleSend() }
  }

  private func scheduleSend() {
    sender.async { [weak self] in
      guard let self else { return }
      do {
        guard let update = self.mailbox.take() else { return }
        try autoreleasepool { try self.transmit(update) }
        // Yield between complete frames. The mailbox keeps the writer slot
        // until the next take, so cursor records cannot starve or split tiles.
        self.scheduleSend()
      } catch {
        self.mailbox.stop()
        report(self.session, error.localizedDescription)
      }
    }
  }

  private func beginTransmission() -> Bool {
    if !startedTransmission { startedTransmission = mailbox.beginTransmission() }
    return startedTransmission
  }

  private func transmit(_ update: CaptureMailbox<CVPixelBuffer>.Update) throws {
    let start = FrameRate.time
    let image = update.image
    let pixelWidth = CVPixelBufferGetWidth(image), pixelHeight = CVPixelBufferGetHeight(image)
    if session.liveMac, pixelWidth != encodedSize.w || pixelHeight != encodedSize.h {
      guard let next = DesktopExtent.fittingMacWindow(CGSize(width: pixelWidth, height: pixelHeight)),
        next.w == pixelWidth, next.h == pixelHeight else { throw Fault.invalid }
      reference = nil
      tiles = nil
      try session.send(next.header)
      encodedSize = next
    }
    guard session.tileRate != nil else {
      let packet = try image.withPixels(pixelWidth, pixelHeight) { src -> Data in
        guard let base = src.pixels else { throw Fault.invalid }
        if src.pitch == strideBytes { return legacy.encode(base) }
        let buffer = packed ?? .allocate(byteCount: frameBytes, alignment: 64)
        packed = buffer
        for y in 0..<height {
          memcpy(buffer + y * strideBytes, base + y * src.pitch, strideBytes)
        }
        return legacy.encode(buffer)
      }
      guard beginTransmission() else { return }
      try session.send(packet)
      mailbox.legacySent(update)
      transmitRate.mark(size: packet.count, started: start)
      return
    }
    if tiles == nil { tiles = try TileEncoder(pixelWidth: pixelWidth, pixelHeight: pixelHeight) }
    guard let tiles else { throw Fault.unavailable }
    let packet = try image.withPixels(pixelWidth, pixelHeight) { src in
      guard let reference else {
        return try tiles.encode(src, previous: nil, damage: .full)
      }
      return try reference.withPixels(pixelWidth, pixelHeight) { old in
        try tiles.encode(src, previous: old, damage: update.damage)
      }
    }
    // Unlock both IOSurfaces before any blocking I/O. Only successfully
    // encoded images become references. A send error tears down the session.
    reference = image
    guard beginTransmission() else { return }
    try session.sendFrame(packet)
    transmitRate.mark(size: packet.count, started: start)
  }
  func inputs() {
    let decoder = JSONDecoder()
    do {
      while true {
        let packet = try session.receive(limit: 2048)
        if session.tileRate != nil, packet == Session.decoded {
          let now = FrameRate.time
          let ack = try mailbox.acknowledge(at: now)
          if ack.resume { scheduleSend() }
          roundTrip.mark(at: now, started: ack.capturedAt)
          continue
        }
        if session.tileRate != nil, packet == ViewerActivity.busy || packet == ViewerActivity.away {
          let now = ProcessInfo.processInfo.systemUptime
          DispatchQueue.main.async {
            _ = self.viewerActivity.receive(packet, at: now)
          }
          continue
        }
        if session.liveMac && packet.starts(with: "SIZE".utf8) {
          let size = try DesktopExtent(macHeader: packet)
          DispatchQueue.main.sync { self.requestedSize = size }
          continue
        }
        guard controlEnabled else { continue }
        let m = try decoder.decode(Input.self, from: packet)
        guard m.valid else { throw Fault.invalid }
        DispatchQueue.main.sync {
          guard Controller.shared.active === self.session, self.stream != nil,
            !Controller.shared.sleeping, !Controller.shared.sessionInactive,
            self.mailbox.readyForInput, AXIsProcessTrusted(),
            CGDisplayIsActive(self.display) != 0
          else { return }
          if self.session.tileRate != nil, self.session.liveMac || m.cursorShapes == true,
            [.move, .down, .drag, .up].contains(m.kind) {
            self.trackCursor()
          }
          self.control.apply(m, to: CGDisplayBounds(self.display))
        }
      }
    } catch { report(self.session, error.localizedDescription) }
  }
  func releaseInput() {
    if display != 0 { control.release(CGDisplayBounds(display)) }
  }

  private func stopCapture() {
    captureTask?.cancel()
    captureTask = nil
    resizing = false
    recovery.receivedFrame()
    releaseInput()
    captureQueue.sync { captureStream = nil }
    mailbox.resetCapture()
    let old = stream
    stream = nil
    old?.stopCapture(completionHandler: nil)
  }
  @discardableResult func stop(keepDisplay: Bool = false) -> Bool {
    cursorTimer?.invalidate()
    cursorTimer = nil
    mailbox.stop()
    session.wire.stop()
    stopCapture()
    // The virtual screen may stay alive for two minutes after disconnect.
    // Return the menu bar immediately while that screen is unreachable.
    let restored = session.nativeDisplay || display == 0
      || mainDisplay.restore(virtual: display, current: CGMainDisplayID())
    let retain = keepDisplay && restored && !session.nativeDisplay
    if !retain { releaseDisplay() }
    DisconnectLock.finish(delivered: mailbox.sharedFrame, active: !Controller.shared.sessionInactive)
    return retain
  }
}

extension CVPixelBuffer {
  fileprivate func withPixels<Result>(
    _ w: Int, _ h: Int, _ body: (DSSImage) throws -> Result
  ) throws -> Result {
    guard CVPixelBufferLockBaseAddress(self, .readOnly) == kCVReturnSuccess else {
      throw Fault.unavailable
    }
    defer { CVPixelBufferUnlockBaseAddress(self, .readOnly) }
    let pitch = CVPixelBufferGetBytesPerRow(self)
    guard let p = CVPixelBufferGetBaseAddress(self), pitch >= w * 4,
      CVPixelBufferGetDataSize(self) >= pitch * h
    else { throw Fault.invalid }
    return try body(DSSImage(pixels: p, pitch: pitch))
  }
}
