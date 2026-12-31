import AppKit
import Carbon.HIToolbox
import Metal
import OSLog
import QuartzCore

// The window title is hidden in full screen, so show some states over the video.
private final class Notice {
  private static let font = NSFont.systemFont(ofSize: 13, weight: .medium)
  private let layer = CATextLayer()
  private let offset: CGFloat
  private(set) var text: String?

  init(offset: CGFloat) {
    self.offset = offset
    layer.font = Self.font
    layer.fontSize = Self.font.pointSize
    layer.alignmentMode = .center
    layer.truncationMode = .middle
    layer.foregroundColor = NSColor.white.cgColor
    layer.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
    layer.cornerRadius = 6
  }

  func show(_ text: String?, in view: NSView, over parent: CALayer?) {
    guard self.text != text else { return }
    self.text = text
    guard text != nil, let parent else {
      layer.removeFromSuperlayer()
      return
    }
    if layer.superlayer !== parent { parent.addSublayer(layer) }
    layout(in: view)
  }

  func layout(in view: NSView) {
    guard let text else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.string = text
    layer.contentsScale = view.window?.backingScaleFactor ?? 2
    let size = (text as NSString).size(withAttributes: [.font: Self.font])
    let width = min(view.bounds.width, ceil(size.width) + 24)
    layer.frame = CGRect(
      x: (view.bounds.width - width) / 2, y: offset, width: width, height: ceil(size.height) + 4)
    CATransaction.commit()
  }
}

final class Surface: NSView {
  var presenter: Presenter?
  var session: Session!
  private(set) lazy var events: InputQueue = {
    let active = session!
    return InputQueue(send: active.send) { report(active, $0.localizedDescription) }
  }()
  var canControl = false
  let karabiner = Karabiner()
  var passthrough = false
  // The user asked for Mac shortcuts back. Lasts until they return to the
  // viewer, and never changes the saved passthrough preference.
  var keyboardReleased = false {
    didSet {
      releaseNotice.show(
        keyboardReleased ? "Keyboard released to this Mac · Click or press ⌃⌥Esc to resume" : nil,
        in: self, over: presenter?.layer)
    }
  }
  // Escape is still down after the chord. Its repeats and key-up stay local.
  private var releaseKeyHeld = false
  private let releaseNotice = Notice(offset: 24)
  private let transferNotice = Notice(offset: 52)
  private var keyboardRoute: Input.KeyboardRoute {
    if session.reverseControl == nil { return .mac }
    return passthrough ? .passthrough(karabiner: karabiner.active) : .omarchy
  }
  var heldKeys = Input.HeldKeys()
  var buttons = Set<Int>()
  var heldCommands = Set<UInt16>()
  var resuming = false
  var imageRect = CGRect.zero
  var extent = DesktopExtent.fiveK
  var adaptive = false
  var lastSize = CGSize.zero
  override var acceptsFirstResponder: Bool { true }
  override var isOpaque: Bool { true }

  override func resignFirstResponder() -> Bool {
    guard super.resignFirstResponder() else { return false }
    (window?.delegate as? Viewer)?.resignControl()
    return true
  }

  func setup() throws {
    let presenter = try Presenter { number, _ in
      if number == 0 { Logger().notice("First desktop frame presented") }
    }
    self.presenter = presenter
    wantsLayer = true
    layer = presenter.layer
    registerForDraggedTypes([.fileURL])
  }

  func showTransfer(_ text: String?) {
    transferNotice.show(text, in: self, over: presenter?.layer)
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    let files = Controller.shared.files
    guard files.ready else {
      files.explainDrop()
      return []
    }
    return sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
  }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    let urls = sender.draggingPasteboard.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    return Controller.shared.files.send(urls)
  }

  override func layout() {
    super.layout()
    guard let presenter else { return }
    let size = convertToBacking(bounds).size
    guard size.width > 0, size.height > 0 else {
      presenter.resize(nil)
      return
    }
    presenter.layer.contentsScale = window?.backingScaleFactor ?? 2
    presenter.layer.drawableSize = size
    let scale = min(bounds.width / CGFloat(extent.w), bounds.height / CGFloat(extent.h))
    let w = CGFloat(extent.w) * scale
    let h = CGFloat(extent.h) * scale
    imageRect = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    releaseNotice.layout(in: self)
    transferNotice.layout(in: self)
    if size != lastSize {
      Logger().notice(
        "Viewer backing \(Int(size.width), privacy:.public) × \(Int(size.height), privacy:.public)")
      lastSize = size
    }
    updateViewport()
  }

  // AppKit can bring a window back without changing its size. Re-publish
  // the viewport so Metal draws the cached frame even on a still desktop.
  func refreshDisplay() {
    needsLayout = true
    layoutSubtreeIfNeeded()
  }

  func updateViewport() {
    guard let window, window.isVisible, !window.isMiniaturized, !imageRect.isEmpty
    else {
      presenter?.resize(nil)
      return
    }
    let r = convertToBacking(imageRect)
    presenter?.resize(
      MTLViewport(
        originX: r.minX, originY: r.minY, width: r.width, height: r.height, znear: 0, zfar: 1))
  }

  func start() {
    guard let presenter, let session else { return }
    let adaptive = self.adaptive
    let receiver = VideoReceiver(session: session, presenter: presenter, events: events)
    DispatchQueue.global(qos: .userInteractive).async { [weak self] in
      do {
        try receiver.receive(adaptive: adaptive, resized: { [weak self] extent in
          guard adaptive else { return }
          DispatchQueue.main.async { [weak self] in
            guard let self, Controller.shared.active === session else { return }
            self.extent = extent
            self.window?.contentAspectRatio = NSSize(width: CGFloat(extent.w), height: CGFloat(extent.h))
            self.refreshDisplay()
          }
        }) {
          DispatchQueue.main.async { [weak self] in
            guard let self, Controller.shared.active === session else { return }
            Controller.shared.waiting = false
            Controller.shared.recovery.connected()
            Controller.shared.window.orderOut(nil)
            let state = Controller.shared.relaunch
            Controller.shared.relaunch = nil
            if !Controller.shared.hiddenViewer {
              if !self.resuming {
                if state?.background == true {
                  self.window?.orderFront(nil)
                } else {
                  self.window?.makeKeyAndOrderFront(nil)
                }
              }
              self.window?.makeFirstResponder(self)
              Controller.shared.viewer?.updateShortcuts()
              self.refreshDisplay()
              if !self.resuming && state?.background != true {
                DockIcon.activate(NSApp)
              }
              Controller.shared.viewerMode.restore()
              Controller.shared.restoreViewerMode()
            }
          }
        }
      } catch { report(session, error.localizedDescription) }
    }
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  func send(_ m: Input) {
    guard canControl else { return }
    var message = m
    if passthrough { message.physicalKeys = true }
    events.submit(message)
  }
  var hasKeyboardFocus: Bool {
    let app = Controller.shared
    guard canControl, !keyboardReleased, !app.waiting, !app.sleeping, !app.sessionInactive,
      let window, NSApp.isActive, window.isKeyWindow, window.isVisible,
      window.firstResponder === self, window.attachedSheet == nil, NSApp.modalWindow == nil
    else { return false }
    return true
  }

  func input(_ e: NSEvent) -> NSEvent? {
    guard canControl, let window else { return e }
    var m = Input(kind: .move)
    switch e.type {
    case .keyDown, .keyUp, .flagsChanged:
      if passthrough || keyboardReleased, window.isKeyWindow,
        e.window == window || e.windowNumber <= 0
      {
        if releaseKeyHeld && e.type != .flagsChanged && e.keyCode == 53 {
          if e.type == .keyUp || !e.isARepeat { releaseKeyHeld = false }
          if e.type == .keyUp || e.isARepeat { return nil }
        }
        if Input.togglesRelease(e) {
          if !e.isARepeat {
            releaseKeyHeld = true
            (window.delegate as? Viewer)?.toggleKeyboardRelease()
          }
          return nil
        }
        // Keep Mac menu shortcuts, but don't beep for keys nothing handles.
        if keyboardReleased {
          return e.type == .keyDown && !e.modifierFlags.contains(.command) ? nil : e
        }
      }
      guard e.window == window || e.windowNumber <= 0,
        var key = Input.keyboard(e, focused: hasKeyboardFocus, route: keyboardRoute)
      else { return e }
      if passthrough { heldKeys.track(&key, physical: e.keyCode) }
      if key.kind == .flags && (key.key == 54 || key.key == 55) {
        if !e.modifierFlags.contains(.command) { heldCommands.removeAll() }
        else if !heldCommands.insert(key.key).inserted { heldCommands.remove(key.key) }
      }
      send(key)
      return nil
    case .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
      .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
      .scrollWheel:
      guard e.window == window else { return e }
      // Include the title bar and the bars around the image.
      if keyboardReleased && [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(e.type) {
        keyboardReleased = false
        (window.delegate as? Viewer)?.updateShortcuts()
      }
      let p = convert(e.locationInWindow, from: nil)
      guard imageRect.width > 0, imageRect.height > 0 else { return e }
      let scrolling = e.type == .scrollWheel
      let button = scrolling ? 0 : e.buttonNumber
      guard imageRect.contains(p) || buttons.contains(button) else { return e }
      m.x = min(1, max(0, (p.x - imageRect.minX) / imageRect.width))
      m.y = min(1, max(0, 1 - (p.y - imageRect.minY) / imageRect.height))
      m.button = UInt32(clamping: button)
      if scrolling {
        m.readScroll(e, reversed: session.reverseControl != nil && ScrollReversal.applies(
          gesture: !e.phase.isEmpty || !e.momentumPhase.isEmpty, in: .standard))
      } else {
        m.dx = e.deltaX
        m.dy = e.deltaY
        switch e.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
          window.makeKeyAndOrderFront(nil)
          window.makeFirstResponder(self)
          (window.delegate as? Viewer)?.updateShortcuts()
          buttons.insert(button)
          m.kind = .down
          m.clicks = min(32, e.clickCount)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
          buttons.remove(button)
          m.kind = .up
          m.clicks = min(32, e.clickCount)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: m.kind = .drag
        default: break
        }
      }
    default: return e
    }
    // A background mouse move must not re-press modifiers after focus loss.
    if session.reverseControl == nil || hasKeyboardFocus {
      m.flags = UInt64(e.modifierFlags.rawValue)
    }
    if m.valid { send(m) }
    return nil
  }
}
final class Viewer: NSObject, NSWindowDelegate {
  static var targetScreen: NSScreen? {
    NSScreen.screens.first(where: { $0.localizedName.contains("Studio Display") }) ?? NSScreen.main
  }
  static func screenID(_ screen: NSScreen?) -> CGDirectDisplayID? {
    (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }
  static func prefers4K(_ screen: NSScreen?) -> Bool {
    guard let screen else { return false }
    return DesktopExtent.matches4K(points: screen.frame.size, scale: screen.backingScaleFactor)
  }
  // Use backing pixels for the current scaled mode, not the panel's EDID size.
  static func displayMode(_ screen: NSScreen?) -> Data? {
    guard let screen else { return nil }
    let scale = max(1, min(3, Int(screen.backingScaleFactor)))
    let points = screen.frame.size
    let factor = min(1.0, 8192 / max(points.width, points.height) / CGFloat(scale),
                     sqrt(33_554_432 / (points.width * points.height)) / CGFloat(scale))
    let w = Int(points.width * factor) * scale
    let h = Int(points.height * factor) * scale
    guard w >= 320, h >= 320 else { return nil }
    let refresh = screenID(screen).flatMap { CGDisplayCopyDisplayMode($0)?.refreshRate } ?? 0
    let rate = refresh > 0 ? Int(refresh.rounded()) : screen.maximumFramesPerSecond
    return Data("MODE".utf8) + Data([UInt8(w >> 8), UInt8(w & 255), UInt8(h >> 8),
      UInt8(h & 255), UInt8(scale), UInt8(rate > 0 ? min(120, max(24, rate)) : 60)])
  }
  private var lastMode: Data?
  private var monitor: Any?
  private var stopped = false
  let supportsPassthrough: Bool
  private var hotKeyMode: UnsafeMutableRawPointer?
  let desktopSwipes = DesktopSwipeTap()
  private(set) var changingMode = false
  private var reportedAway: Bool?
  private var lastReport: TimeInterval = 0
  let win: NSWindow
  private var microphoneButton: NSButton?
  private var audioAccessory: NSTitlebarAccessoryViewController?
  private var micIcon: String?
  let surface = Surface(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
  init(_ session: Session, control: Bool, reusing window: NSWindow? = nil, displayMode: Data? = nil,
       physicalKeys: Bool = false, screenID: CGDirectDisplayID? = nil) throws {
    supportsPassthrough = control && session.reverseControl == true && physicalKeys
    let target = screenID.flatMap { id in NSScreen.screens.first { Self.screenID($0) == id } }
    win =
      window
      ?? NSWindow(
        contentRect: surface.bounds, styleMask: [.titled, .closable, .resizable, .miniaturizable],
        backing: .buffered, defer: false,
        screen: target ?? Self.targetScreen)
    super.init()
    try surface.setup()
    surface.resuming = window != nil
    lastMode = displayMode
    surface.adaptive = displayMode != nil
    surface.extent = session.virtualExtent
    surface.session = session
    surface.canControl = control
    win.title = control ? "Tidalock" : "Tidalock — View Only"
    win.collectionBehavior = .fullScreenPrimary
    // With title-bar accessories, AppKit can leave the separator over the full-screen video.
    win.titlebarSeparatorStyle = .none
    win.contentView = surface
    win.contentAspectRatio = NSSize(width: 16, height: 9)
    win.isReleasedWhenClosed = false
    win.delegate = self
    win.acceptsMouseMovedEvents = true
    if window == nil { win.center() }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] e in
      guard let self else { return e }
      return self.surface.input(e)
    }
    surface.start()
  }
  // Use native title-bar controls so clicks never land on the remote surface.
  func installAudioButtons(_ app: Controller) {
    if let name = app.request?.info.name { win.title += " · Viewing " + name }
    let mic = NSButton(title: "Send Mic", target: app, action: #selector(Controller.toggleViewerMic))
    let audio = NSButton(title: "Audio…", target: app, action: #selector(Controller.showAudioPanel))
    for button in [mic, audio] {
      button.bezelStyle = .accessoryBarAction
      button.controlSize = .small
    }
    mic.widthAnchor.constraint(equalToConstant: 90).isActive = true
    let stack = NSStackView(views: [mic, audio])
    stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 8)
    stack.setFrameSize(stack.fittingSize)
    let accessory = NSTitlebarAccessoryViewController()
    accessory.layoutAttribute = .right
    accessory.view = stack
    audioAccessory = accessory
    win.addTitlebarAccessoryViewController(accessory)
    microphoneButton = mic
    // View-only sharing never accepts a microphone.
    mic.isHidden = !surface.canControl && surface.session?.reverseControl != nil
    updateAudioButtons(app)
  }

  func updateTransferNotice(_ text: String?) { surface.showTransfer(text) }

  func updateAudioButtons(_ app: Controller) {
    guard let button = microphoneButton else { return }
    let enabled = app.microphone.advertise(.main)
    let title = enabled ? "Stop Mic" : "Send Mic"
    let live: Bool
    if case .sending = app.microphone.status { live = true } else { live = false }
    let icon = live ? "mic.fill" : "mic.slash"
    guard button.title != title || micIcon != icon else { return }
    micIcon = icon
    button.title = title
    button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
    button.imagePosition = .imageLeading
    button.toolTip = enabled ? "Stop sending this microphone" : "Send this Mac’s microphone to the remote computer"
  }

  // Use the foreground application's symbolic hotkey mode. There is no
  // system-wide keyboard listener. Ordinary app shortcuts need no extra grant.
  var controlsMac: Bool {
    !stopped && surface.canControl && surface.session?.reverseControl == nil
  }

  private var lastShortcutCheck: TimeInterval = 0
  func checkShortcutAccess() {
    // An Accessibility grant can arrive after the viewer regained focus.
    let now = ProcessInfo.processInfo.systemUptime
    guard now - lastShortcutCheck >= 2 else { return }
    lastShortcutCheck = now
    updateShortcuts()
  }

  func toggleKeyboardRelease() {
    guard surface.keyboardReleased || surface.passthrough else { return }
    surface.keyboardReleased.toggle()
    updateShortcuts()
  }

  func updateShortcuts(suspend: Bool = false) {
    if !supportsPassthrough || !UserDefaults.standard.omarchyPassthrough {
      surface.keyboardReleased = false
    }
    let focused = !suspend && !stopped && surface.hasKeyboardFocus
    let passthrough = focused && supportsPassthrough && UserDefaults.standard.omarchyPassthrough
    if surface.passthrough != passthrough {
      if !suspend { releaseInput() }
      surface.passthrough = passthrough
      surface.karabiner.capture(passthrough)
    }
    let allowed = focused && (controlsMac || passthrough) && AXIsProcessTrusted()
    if allowed && controlsMac && UserDefaults.standard.bool(forKey: DesktopSwipe.preference) {
      desktopSwipes.start(self)
    } else {
      desktopSwipes.stop()
    }
    if allowed && (passthrough || UserDefaults.standard.forwardSystemShortcuts) {
      if hotKeyMode == nil {
        hotKeyMode = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabled))
      }
    } else if let hotKeyMode {
      PopSymbolicHotKeyMode(hotKeyMode)
      self.hotKeyMode = nil
    }
  }

  func resignControl() {
    updateShortcuts(suspend: true)
    releaseInput()
  }

  private func releaseInput() {
    surface.heldKeys = Input.HeldKeys()
    surface.buttons.removeAll()
    surface.heldCommands.removeAll()
    surface.send(Input(kind: .release))
  }

  func windowDidBecomeKey(_ note: Notification) {
    if win.attachedSheet == nil { win.makeFirstResponder(surface) }
    surface.keyboardReleased = false
    updateShortcuts()
  }
  func windowDidResignKey(_ note: Notification) { resignControl() }
  func windowWillEnterFullScreen(_ note: Notification) { changingMode = true }
  func windowWillExitFullScreen(_ note: Notification) { changingMode = true }
  func windowDidFailToEnterFullScreen(_ window: NSWindow) { changingMode = false }
  func windowDidFailToExitFullScreen(_ window: NSWindow) { changingMode = false }
  func windowDidEnterFullScreen(_ note: Notification) { finishedMode(true) }
  func windowDidExitFullScreen(_ note: Notification) { finishedMode(false) }
  private func finishedMode(_ fullscreen: Bool) {
    changingMode = false
    let app = Controller.shared
    guard app.viewer === self, !app.hiddenViewer, win.isVisible else { return }
    surface.refreshDisplay()
    app.viewerMode.completed(fullscreen: fullscreen)
  }
  func windowDidMiniaturize(_ note: Notification) { surface.presenter?.resize(nil) }
  func windowDidDeminiaturize(_ note: Notification) { surface.refreshDisplay() }
  func windowDidChangeScreen(_ note: Notification) { surface.refreshDisplay() }
  func windowDidChangeBackingProperties(_ note: Notification) { surface.refreshDisplay() }
  func windowDidChangeOcclusionState(_ note: Notification) {
    if win.occlusionState.contains(.visible) {
      surface.refreshDisplay()
    } else {
      surface.presenter?.resize(nil)
    }
  }
  func reportActivity(away: Bool) {
    guard let session = surface.session, session.tileRate != nil else { return }
    // Called by the controller timer, including while the desktop is static.
    if lastMode != nil, !changingMode, let mode = Self.displayMode(win.screen), mode != lastMode {
      lastMode = mode
      surface.events.submit(mode)
    }
    let now = ProcessInfo.processInfo.systemUptime
    guard reportedAway != away || now - lastReport >= 5 else { return }
    lastReport = now
    reportedAway = away
    surface.events.submit(away ? ViewerActivity.away : ViewerActivity.busy)
  }
  func stop(keepingWindow: Bool = false) {
    // The window may already belong to a replacement viewer.
    guard !stopped else { return }
    stopped = true
    updateShortcuts(suspend: true)
    if let monitor {
      self.monitor = nil
      NSEvent.removeMonitor(monitor)
    }
    if let audioAccessory, let index = win.titlebarAccessoryViewControllers.firstIndex(of: audioAccessory) {
      win.removeTitlebarAccessoryViewController(at: index)
    }
    win.delegate = nil
    surface.presenter?.stop()
    win.contentView = nil
    if !keepingWindow { win.close() }
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if surface.session?.reverseControl != nil {
      Controller.shared.desktopMenu.send(0)
      DispatchQueue.main.async { [weak self] in
        if let self, Controller.shared.viewer === self { Controller.shared.end(nil) }
      }
      return false
    }
    Controller.shared.hiddenViewer = true
    surface.presenter?.resize(nil)
    sender.orderOut(nil)
    return false
  }
}
