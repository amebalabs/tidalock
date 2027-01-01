import AppKit
import CryptoKit
import OSLog
import ServiceManagement

func log(_ text: String) { NSLog("%@", text) }
func report(_ session: Session, _ message: String) {
  DispatchQueue.main.async {
    let c = Controller.shared
    if c.active === session { c.end(message) }
  }
}

// A restrained diagram of the two endpoints, with system colors for light and dark.
final class Devices: NSView {
  let model: String
  let linked: Bool
  init(_ model: String, linked: Bool) {
    self.model = model
    self.linked = linked
    super.init(frame: .zero)
    for (x, symbol) in [(CGFloat(2), "laptopcomputer"), (CGFloat(132), model)] {
      let v = NSImageView(frame: NSRect(x: x, y: 8, width: 76, height: 64))
      v.image =
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        ?? NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
      v.symbolConfiguration = .init(pointSize: 46, weight: .light)
      v.contentTintColor = .labelColor
      v.imageScaling = .scaleProportionallyDown
      addSubview(v)
    }
  }
  required init?(coder: NSCoder) { nil }
  override var intrinsicContentSize: NSSize { NSSize(width: 210, height: 82) }
  override func draw(_ dirtyRect: NSRect) {
    let tint = linked ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor
    let line = NSBezierPath()
    line.move(to: NSPoint(x: 79, y: 35))
    line.line(to: NSPoint(x: 131, y: 35))
    line.lineWidth = 2
    tint.withAlphaComponent(0.42).setStroke()
    line.stroke()
    let dot = NSBezierPath(ovalIn: NSRect(x: 91, y: 21, width: 28, height: 28))
    tint.setFill()
    dot.fill()
    let bolt = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)!
      .withSymbolConfiguration(.init(paletteColors: [.white]))
    bolt?.draw(in: NSRect(x: 99, y: 26, width: 12, height: 18))
  }
}

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate {
  static let shared = Controller()
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 462, height: 402),
    styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered,
    defer: false)
  let stack = NSStackView()
  let discovery = Discovery()
  var sharingPower: SharingPower?
  let audio = AudioLink(.system)
  let microphone = AudioLink(.microphone)
  let clipboard = ClipboardLink()
  let files = FilesLink()
  let desktopMenu = DesktopMenu()
  let scalePanel = ScalePanel()
  var settings: SettingsWindow?
  var role = UserDefaults.standard.string(forKey: "role").flatMap(Role.init(rawValue:))
  var choosing = false
  var viewOnly = UserDefaults.standard.bool(forKey: "viewOnly") {
    didSet { UserDefaults.standard.set(viewOnly, forKey: "viewOnly") }
  }
  var lastStep: SetupStep?
  var permissionAttempt: SetupStep?
  var checkedAt = Date.distantPast
  var setupStep: SetupStep {
    guard role == .secondary else { return role == nil ? .choose : .main }
    let screen = CGPreflightScreenCaptureAccess()
    return SetupStep.resolve(
      role: role, viewOnly: viewOnly, screen: screen,
      input: screen && !viewOnly && AXIsProcessTrusted())
  }
  var active: Session?
  var copyingScreenshot = false
  let remoteDesktopsMenu = NSMenu(title: "Remote Desktops")
  let remoteDesktopsItem = NSMenuItem()
  lazy var viewerShortcut = ViewerShortcut { [weak self] in self?.switchDesktop() }
  private var previousApp: NSRunningApplication?
  var viewer: Viewer? {
    didSet {
      remoteDesktopsItem.isHidden = viewer?.controlsMac != true
      updateViewerShortcut()
    }
  }
  var host: Host?
  var inspector: ConnectionInspector?
  var generation = 0
  var idle = true
  var previous: Peer?
  var hadLink = false
  var request: Peer?
  let store = PairStore()
  var pairing: Pairing?
  var blocked = false
  var recovery = Recovery()
  var statusItem: NSStatusItem?
  var updates: Updates?
  var relaunch = RelaunchState.consume()
  var sleeping = false { didSet { updateViewerShortcut() } }
  var sessionInactive = false { didSet { updateViewerShortcut() } }
  var displayWake = DisplayWake()
  var reconnectWindow: NSWindow?
  var reconnectDeadline: TimeInterval?
  var displayDeadline: TimeInterval?
  var sessionActivity: NSObjectProtocol?
  var hiddenViewer = false {
    didSet {
      // Close hides the window but keeps the display session connected.
      if microphoneSuspended { microphone.stop() }
    }
  }
  var microphoneSuspended: Bool { role == .main && hiddenViewer }
  var viewerMode = ViewerMode()
  var control = NSButton(checkboxWithTitle: "Allow keyboard and mouse", target: nil, action: nil)
  var alertText: String?
  var configuring = false

  var started = Date()
  var waiting = false { didSet { updateViewerShortcut() } }
  func applicationDidFinishLaunching(_ notification: Notification) {
    Karabiner().capture(false)
    let bar = NSMenu()
    let main = bar.submenu("Tidalock")
    main.addItem(
      withTitle: "About Tidalock", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
      keyEquivalent: "")
    main.addItem(.separator())
    updates = Updates(
      canRestart: { [weak self] in self?.safeToRestart ?? false },
      saveState: { [weak self] in self?.prepareForUpdate() })
    updates?.changed = { [weak self] in self?.settings?.refresh() }
    updates?.addItems(to: main)
    if updates != nil { main.addItem(.separator()) }
    main.command("Settings…", self, #selector(showSettings), key: ",")
    main.addItem(.separator())
    main.command("Change Mac Role…", self, #selector(choose))
    main.command("Forget Computer…", self, #selector(forget))
    main.addItem(.separator())
    main.addItem(
      withTitle: "Hide Tidalock", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    main.addItem(
      withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
      keyEquivalent: "h"
    ).keyEquivalentModifierMask = [.command, .option]
    main.addItem(
      withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)),
      keyEquivalent: "")
    main.addItem(.separator())
    main.addItem(
      withTitle: "Quit Tidalock", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
    let view = bar.submenu("Window")
    view.addItem(
      withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    view.addItem(
      withTitle: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)),
      keyEquivalent: "f"
    ).keyEquivalentModifierMask = [.command, .control]
    view.addItem(
      withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    view.addItem(.separator())
    view.command("Copy Remote Screenshot", self, #selector(copyRemoteScreenshot))
    view.command("Connection Inspector", self, #selector(showInspector))
    installRemoteDesktops(in: bar)
    NSApp.mainMenu = bar
    window.title = "Tidalock"
    window.isRestorable = false
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.center()
    window.isMovableByWindowBackground = true
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 14
    stack.translatesAutoresizingMaskIntoConstraints = false
    let content = window.contentView!
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: 5),
      stack.widthAnchor.constraint(equalToConstant: 402),
    ])
    installMenu()
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appActivated(_:)),
      name: NSWorkspace.didActivateApplicationNotification, object: nil)
    NSApp.servicesProvider = self
    restorePairing()
    if pairing != nil {
      hiddenViewer = relaunch?.hidden ?? false
      viewerMode = ViewerMode(restoring: relaunch?.fullscreen)
    }
    if CommandLine.arguments.contains("--window") { viewerMode = ViewerMode(restoring: false) }
    if !blocked {
      registerLogin()
      if role == nil { choose() } else { home() }
      if pairing == nil || configuring || (relaunch == nil && NSApp.isActive) { showApp() }
    }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(screenAsleep), name: NSWorkspace.screensDidSleepNotification,
      object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(screenAwake), name: NSWorkspace.screensDidWakeNotification,
      object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(sessionInactiveNow),
      name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(sessionAvailable),
      name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in self?.tick() }
    RunLoop.main.add(timer, forMode: .common)

  }
  func reset() {
    window.defaultButtonCell = nil
    for v in stack.arrangedSubviews {
      stack.removeArrangedSubview(v)
      v.removeFromSuperview()
    }
  }
  func label(_ text: String, size: CGFloat = 14, bold: Bool = false) -> NSTextField {
    let field = NSTextField(wrappingLabelWithString: text)
    field.preferredMaxLayoutWidth = 360
    field.alignment = .center
    field.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    field.textColor = bold ? .labelColor : .secondaryLabelColor
    field.widthAnchor.constraint(equalToConstant: 360).isActive = true
    stack.addArrangedSubview(field)
    return field
  }
  func heading(_ title: String, _ detail: String, model: String? = nil, linked: Bool = true) {
    reset()
    if let model { stack.addArrangedSubview(Devices(model, linked: linked)) }
    let h = label(title, size: 25, bold: true)
    h.maximumNumberOfLines = 2
    h.lineBreakMode = .byTruncatingTail
    stack.setCustomSpacing(7, after: h)
    let info = label(detail)
    stack.setCustomSpacing(22, after: info)
  }
  @discardableResult func button(_ title: String, _ action: Selector, primary: Bool = false)
    -> NSButton
  {
    let b = NSButton(title: title, target: self, action: action)
    b.bezelStyle = .rounded
    b.controlSize = .large
    if primary {
      b.keyEquivalent = "\r"
      b.widthAnchor.constraint(greaterThanOrEqualToConstant: 172).isActive = true
    }
    return b
  }
  func row(_ buttons: [NSButton]) {
    let r = NSStackView(views: buttons)
    r.spacing = 10
    stack.addArrangedSubview(r)
  }
  func link(_ title: String, _ action: Selector) {
    let b = button(title, action)
    b.isBordered = false
    b.contentTintColor = .linkColor
    b.font = .systemFont(ofSize: 13)
    stack.addArrangedSubview(b)
  }
  @objc func choose() {
    guard idle else { return }
    if pairing != nil {
      forget()
      guard pairing == nil else { return }
    }
    permissionAttempt = nil
    discovery.reset()
    choosing = true
    configuring = false
    heading("Set up Tidalock", "Choose Main Mac to view another Mac. Choose Secondary Mac to share with a Mac or connect to Omarchy.")
    stack.addArrangedSubview(RoleButton(.main, target: self, action: #selector(selectRole(_:))))
    stack.addArrangedSubview(
      RoleButton(.secondary, target: self, action: #selector(selectRole(_:))))
  }
  @objc func selectRole(_ sender: RoleButton) {
    role = sender.role
    viewOnly = false
    UserDefaults.standard.set(sender.role.rawValue, forKey: "role")
    UserDefaults.standard.synchronize()
    registerLogin()
    home()
  }
  @objc func home() {
    defer { settings?.refresh() }
    idle = true
    configuring = false
    alertText = nil
    waiting = false
    choosing = false
    guard let role else {
      choose()
      return
    }
    previous = discovery.peer
    hadLink = discovery.available
    let step = setupStep
    lastStep = step
    Logger().notice("Setup step: \(step.rawValue,privacy:.public)")
    if step == .screen || step == .input {
      configuring = true
      drawPermissions(step)
      return
    }
    permissionAttempt = nil
    if let pairing {
      if recovery.paused {
        heading(
          "Sharing paused", "This Mac is still paired.",
          model: previous?.info.model ?? "desktopcomputer", linked: false)
        row([button("Resume", #selector(togglePause), primary: true)])
      } else if let peer = previous, peer.info.key != pairing.remoteKey {
        heading(
          "Different Mac detected",
          "The connected Mac doesn’t match the saved pairing. To switch Macs, forget the old pairing first.",
          model: peer.info.model, linked: false)
      } else {
        heading(
          previous?.info.name ?? "Waiting for your computer",
          previous == nil
            ? "Sharing resumes automatically when both computers are connected."
            : role == .main
              ? (previous?.info.ready == true
                ? "Reconnecting over Thunderbolt…" : "Waiting for the Secondary Mac…")
              : "Paired. This Mac is ready to share.",
          model: previous?.info.model ?? "desktopcomputer", linked: previous != nil)
        row([button("Pause", #selector(togglePause))])
      }
      if canConfigureAudio { link("Audio Settings…", #selector(showAudioPanel)) }
      link("Forget Computer…", #selector(forget))
      return
    }
    // Omarchy always announces itself as Main, in both directions.
    if let peer = previous, peer.info.adaptive == true, role == .main {
      heading(
        "Omarchy needs a Secondary Mac",
        "Choose Secondary Mac on this Mac to view or control Omarchy.",
        model: peer.info.model)
      row([button("Change Role…", #selector(choose), primary: true)])
    } else if let peer = previous, peer.info.role == role {
      heading(
        "Both Macs are set as " + role.title,
        "Change the role on one Mac. The Main Mac controls the Secondary Mac.",
        model: peer.info.model)
    } else if role == .main {
      if let peer = previous {
        if peer.info.ready {
          heading(
            peer.info.name, "Pair once to connect automatically over Thunderbolt.",
            model: peer.info.model)
          row([button("Connect", #selector(join), primary: true)])
        } else {
          heading(
            "Finish setup on the other Mac",
            "Allow screen sharing on " + peer.info.name
              + ". This window will update automatically.", model: peer.info.model)
        }
      } else {
        heading(
          hadLink ? "Looking for your other Mac…" : "Connect your Macs",
          hadLink
            ? "Open Tidalock on the other Mac and choose Secondary Mac."
            : "Connect both Macs with a Thunderbolt cable.", model: "desktopcomputer", linked: false
        )
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        stack.addArrangedSubview(spinner)
      }
    } else {
      heading(
        "Ready to share",
        previous == nil
          ? "Start Tidalock on Omarchy or choose Main Mac on another Mac."
          : "Click Connect on " + previous!.info.name + " to view this screen.",
        model: previous?.info.model ?? "laptopcomputer", linked: previous != nil)

      if viewOnly { link("Enable keyboard and mouse", #selector(enableControl)) }
    }
    link(role.title + "  ·  Change Role…", #selector(choose))
  }
  @objc func enableControl() {
    viewOnly = false
    home()
  }
  @objc func onlyView() {
    viewOnly = true
    home()
  }
  func drawPermissions(_ step: SetupStep) {
    let isScreen = step == .screen
    let attempted = permissionAttempt == step
    let headingText = isScreen ? "Share this screen" : "Use your keyboard and mouse"
    let detail =
      isScreen
      ? "Allow Screen Recording so the paired computer can see this desktop."
      : "Allow Accessibility so you can click, scroll and type from the paired computer."
    let symbol = isScreen ? "rectangle.on.rectangle" : "keyboard"
    reset()
    let image = NSImageView()
    image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    image.symbolConfiguration = .init(pointSize: 42, weight: .regular)
    image.contentTintColor = .controlAccentColor
    stack.addArrangedSubview(image)
    _ = label(headingText, size: 22, bold: true)
    let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Tidalock"
    let help = label(
      attempted
        ? "Turn on \(appName) in System Settings. If macOS asks, choose Quit & Reopen. We’ll pick up here."
        : detail)
    stack.setCustomSpacing(20, after: help)
    let title =
      attempted
      ? "Open System Settings" : (isScreen ? "Allow Screen Recording" : "Allow Accessibility")
    row([button(title, #selector(requestPermission), primary: true)])
    if !isScreen && pairing == nil { link("View only instead", #selector(onlyView)) }
    link("Secondary Mac  ·  Change Role…", #selector(choose))
  }
  @objc func requestPermission() {
    let step = setupStep
    guard configuring, step == .screen || step == .input else {
      home()
      return
    }
    requestAccess(step)
    refreshAccess()
  }
  func requestAccess(_ step: SetupStep) {
    if permissionAttempt == step {
      let pane = step == .screen ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
      NSWorkspace.shared.open(
        URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)!)
      return
    }
    permissionAttempt = step
    if viewer == nil { drawPermissions(step) }
    // Let macOS show its consent dialog. Opening another pane at the same
    // time can cover that dialog on a headless Mac.
    if step == .screen {
      _ = CGRequestScreenCaptureAccess()
    } else {
      _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
  }
  func refreshAccess() {
    guard !blocked, idle, !choosing, role == .secondary else { return }
    checkedAt = Date()
    let current = setupStep
    if current != lastStep {
      permissionAttempt = nil
      home()
      if configuring && pairing != nil { window.makeKeyAndOrderFront(nil) }
    }
  }
  func updateViewerShortcut() {
    let available = viewer != nil && !waiting && !sleeping && !sessionInactive
    viewerShortcut.update(available ? .selected(in: .standard) : .off)
    if viewerShortcut.registered { rememberLocalApp(NSWorkspace.shared.frontmostApplication) }
    else { previousApp = nil }
  }

  private func rememberLocalApp(_ app: NSRunningApplication?) {
    guard let app, app.activationPolicy == .regular, app != .current else { return }
    previousApp = app
  }

  @objc private func appActivated(_ note: Notification) {
    guard viewerShortcut.registered else { return }
    rememberLocalApp(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
  }

  private func switchDesktop() {
    guard let viewer, !waiting, !sleeping, !sessionInactive, !viewer.changingMode,
      NSApp.modalWindow == nil, viewer.win.attachedSheet == nil else { return }
    if NSApp.isActive && viewer.win.isKeyWindow {
      // Let windowDidResignKey release remote keys and passthrough as usual.
      // Closing the window would instead tear down an Omarchy connection.
      if let previousApp, !previousApp.isTerminated {
        NSApp.yieldActivation(to: previousApp)
        if previousApp.activate(from: .current, options: []) { return }
      }
      NSApp.hide(nil)
    } else {
      rememberLocalApp(NSWorkspace.shared.frontmostApplication)
      showApp()
    }
  }

  func applicationDidBecomeActive(_ note: Notification) {
    // Pasting right after switching to the viewer should use the latest copy.
    clipboard.sendChanges()
    refreshAccess()
    viewer?.updateShortcuts()
    settings?.refresh()
  }
  func applicationWillResignActive(_ note: Notification) { viewer?.resignControl() }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    DockIcon.activate(sender)
    relaunch = nil
    hiddenViewer = false
    if let viewer, !waiting {
      if viewer.win.isMiniaturized { viewer.win.deminiaturize(nil) }
      viewer.win.makeKeyAndOrderFront(nil)
      viewer.win.makeFirstResponder(viewer.surface)
      viewer.surface.refreshDisplay()
      viewerMode.restore()
      restoreViewerMode()
    } else if let reconnectWindow {
      reconnectWindow.makeKeyAndOrderFront(nil)
    } else {
      refreshAccess()
      window.makeKeyAndOrderFront(nil)
    }
    return false
  }
  func applicationDidChangeScreenParameters(_ notification: Notification) {
    host?.displayLayoutChanged()
  }
  @objc func sessionInactiveNow() {
    sessionInactive = true
    sharingPower = nil
    audio.stop()
    microphone.stop()
    clipboard.stop()
    files.stop()
    host?.releaseInput()
    viewer?.resignControl()
  }
  @objc func sessionAvailable() {
    sessionInactive = false
    viewer?.updateShortcuts()
    if blocked { retryKey() } else { refreshAccess() }
  }
  private var streamingVirtualDisplay: Bool {
    guard !waiting, let active, !active.nativeDisplay, active.reverseControl == nil else {
      return false
    }
    return host != nil || viewer != nil
  }

  @objc func wake() {
    discovery.reset()
    sharingPower?.refreshPowerSource()
    if blocked {
      retryKey()
      return
    }
    if streamingVirtualDisplay {
      Logger().notice("Keeping virtual display session across system wake")
      // A surviving host can still be in DarkWake. Renew the request once,
      // leaving capture gated on the actual display wake notification.
      if sleeping { updateSharingPower(afterSystemWake: true) }
      if displayWake.canConfigure(at: FrameRate.time, sleeping: sleeping) { refreshAfterWake() }
    } else if !idle {
      end(nil)
    }
    recovery.connected()
  }
  func updateSharingPower(afterSystemWake: Bool = false) {
    // Host is created only after pair verification, permission checks and
    // approval. Neither discovery nor an incoming socket can wake a display.
    guard role == .secondary, pairing != nil, !recovery.paused, !blocked, !choosing,
      !configuring, !sessionInactive, viewer == nil, UserDefaults.standard.bool(forKey: SharingPower.key)
    else {
      sharingPower = nil
      return
    }
    if sharingPower == nil { sharingPower = SharingPower() }
    guard let sharingPower else { return }
    let mode = SharingPower.desiredMode(
      virtualHost: host?.session.nativeDisplay == false,
      viewerAway: host?.viewerActivity.reportedAway == true, onAC: sharingPower.onAC)
    sharingPower.set(mode, afterSystemWake: afterSystemWake)
  }
  func tick() {
    DockIcon.update(NSApp)
    updateSharingPower()
    desktopMenu.poll(blocked || choosing ? nil : pairing)
    updateAudioControls()
    expireReconnectState()
    guard !blocked, !choosing, let role else { return }
    if Date().timeIntervalSince(checkedAt) > 0.75 { refreshAccess() }
    let wasAvailable = discovery.available
    let ready = !configuring && !recovery.paused
    let canShare = pairing != nil && ready && !sessionInactive
    let canStream = canShare && !sleeping
    let offers = Offers(
      audio: canStream && audio.advertise(role),
      microphone: canStream && !microphoneSuspended && microphone.advertise(role),
      clipboard: canShare && clipboard.enabled && !clipboard.paused, files: canShare && files.enabled)
    do {
      try discovery.poll(role, ready: ready, offers: offers)
    } catch {
      discovery.reset()
      // Discovery finds new peers. A bridge address or listener can be
      // temporarily unavailable while the bound TCP stream is still healthy.
      if wasAvailable && streamingVirtualDisplay {
        Logger().notice("Discovery interrupted during virtual sharing, monitoring active socket")
      }
      if !idle && !streamingVirtualDisplay {
        end("Thunderbolt disconnected.")
        return
      }
    }
    if !idle {
      restoreViewerMode()
      host?.checkCapture()
      audio.poll(self)
      if !microphoneSuspended { microphone.poll(self) }
      clipboard.poll(self)
      files.poll(self)
      viewer?.updateTransferNotice(files.notice)
      viewer?.checkShortcutAccess()
      viewer?.reportActivity(away: viewerAway)
      refreshInspector()
      // TCP keepalives detect a lost cable even when the desktop is still.
      // Discovery packets can be delayed while either app is in the background.
      if host?.stalled == true {
        Logger().notice("Ending session after missing frame acknowledgements")
        end("The viewer stopped responding.")
        return
      }
      if waiting && Date().timeIntervalSince(started) > (pairing == nil ? 120 : 20) {
        end("The request timed out.")
      }
      return
    }
    // A paired peer can offer its own screen without recording this Mac.
    // ask() still checks both local grants before starting a Mac host.
    if (configuring && pairing == nil) || recovery.paused {
      _ = discovery.incoming()
      return
    }
    if role == .secondary, let (wire, peer) = discovery.incoming(), peer.info.role == .main {
      if let pairing, !pairing.matches(peer.info.key, role: role) {
        wire.stop()
        return
      }
      begin(peer, incoming: wire)
      return
    }
    if role == .main, recovery.shouldResume(pair: pairing, peer: discovery.peer, at: Date()),
      let current = discovery.peer
    {
      begin(current, incoming: nil)
      return
    }
    if alertText == nil && (previous != discovery.peer || hadLink != discovery.available) { home() }
  }
  @objc func join() {
    guard idle, pairing == nil, let peer = discovery.peer, role?.canView(peer.info.role) == true,
      peer.info.ready
    else {
      home()
      return
    }
    begin(peer, incoming: nil)
  }
  func begin(_ peer: Peer, incoming: Wire?) {
    idle = false
    waiting = true
    started = Date()
    sessionActivity = ProcessInfo.processInfo.beginActivity(
      options: .userInitiatedAllowingIdleSystemSleep, reason: "Tidalock session")
    request = peer
    generation += 1
    let token = generation
    let identity = discovery.identity
    let screen = incoming == nil ? (reconnectWindow?.screen ?? Viewer.targetScreen) : nil
    // Pairing can outlast a change of focus. Keep the display we negotiated.
    let screenID = Viewer.screenID(screen)
    let rate = incoming == nil ? screen?.maximumFramesPerSecond ?? 60 : 120
    let offer4K = peer.info.uhd == true && (incoming != nil || Viewer.prefers4K(screen))
    let offer = peer.info.tiles == 1 ? rate : nil
    if incoming == nil {
      heading("Connecting…", peer.info.name, model: peer.info.model)
      row([button("Cancel", #selector(cancel))])
    }
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let wire = try incoming ?? Wire.connect(peer.ip, listen: false)
        let session = try Session(
          wire, identity: identity, peer: peer.info.key, host: incoming != nil, offerRate: offer,
          offer4K: offer4K, offerLiveMac: peer.info.liveMac == true)
        DispatchQueue.main.async {
          guard self.generation == token else {
            wire.stop()
            return
          }
          self.active = session
          if incoming != nil {
            self.ask(peer, session)
          } else {
            self.waitForApproval(peer, session, screenID: screenID)
          }
        }
      } catch {
        DispatchQueue.main.async {
          if self.generation == token { self.end("Couldn’t verify the other Mac. Try again.") }
        }
      }
    }
  }
  func ask(_ peer: Peer, _ session: Session) {
    if let control = session.reverseControl {
      // Only a previously paired Linux machine may offer its own desktop.
      guard pairing?.matches(peer.info.key, role: .secondary) == true else {
        end("Pair in the normal direction before sharing Omarchy.")
        return
      }
      discardReconnectState()
      hiddenViewer = false
      window.orderOut(nil)
      do {
        var approval = Data([control ? 1 : 0])
        let mode = peer.info.adaptive == true ? Viewer.displayMode(Viewer.targetScreen) : nil
        if let mode { approval.append(mode) }
        try session.send(approval)
        viewer = try Viewer(
          session, control: control, displayMode: mode, physicalKeys: peer.info.physicalKeys == true)
        viewer?.installAudioButtons(self)
      } catch { end(error.localizedDescription) }
      return
    }
    if let pairing {
      guard pairing.matches(peer.info.key, role: .secondary), CGPreflightScreenCaptureAccess(),
        !pairing.control || (!viewOnly && AXIsProcessTrusted())
      else {
        end(nil)
        return
      }
      startSharing(session, control: pairing.control)
      return
    }
    window.makeKeyAndOrderFront(nil)
    DockIcon.activate(NSApp)
    heading(
      "Pair with this computer?",
      "\(peer.info.name) will be able to reconnect and access this Mac automatically whenever both apps are running over Thunderbolt."
    )
    control.state = viewOnly ? .off : .on
    control.isEnabled = !viewOnly
    stack.addArrangedSubview(control)
    row([button("Decline", #selector(cancel)), button("Pair & Allow", #selector(allow))])
  }
  @objc func allow() {
    guard let session = active, let peer = request, waiting else { return }
    let enabled = control.state == .on
    guard CGPreflightScreenCaptureAccess(), !enabled || AXIsProcessTrusted() else {
      end("Set up permissions on this Mac, then reconnect.")
      home()
      return
    }
    guard savePair(peer, control: enabled) else { return }
    if !enabled { viewOnly = true }
    startSharing(session, control: enabled)
  }
  func startSharing(_ session: Session, control: Bool) {
    waiting = false
    recovery.connected()
    heading(
      control ? "Sharing with control" : "Sharing for viewing",
      session.nativeDisplay ? "Sharing your built-in display." : "Sharing Tidalock (\(session.virtualExtent.streamName)).",
      model: request?.info.model)
    var buttons = [button("Pause Sharing", #selector(togglePause))]
    if !session.nativeDisplay {
      buttons.append(button("Display Settings…", #selector(showScalePanel)))
      if canConfigureAudio, settingsState.audioRole == .secondary { buttons.append(button("Audio…", #selector(showAudioPanel))) }
    }
    row(buttons)
    window.orderOut(nil)
    do { try session.send(Data([control ? 1 : 0])) } catch {
      end("The viewer disconnected.")
      return
    }
    if session.nativeDisplay { discardReconnectState() }
    displayDeadline = nil
    host = Host(session: session, control: control)
    updateSharingPower()
    host?.run()
  }
  func waitForApproval(_ peer: Peer, _ session: Session, screenID: CGDirectDisplayID?) {
    heading(
      pairing == nil ? "Waiting for approval" : "Reconnecting…",
      pairing == nil ? "Click Pair & Allow on \(peer.info.name)." : peer.info.name,
      model: peer.info.model)
    row([button("Cancel", #selector(cancel))])
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let answer = try session.receive(limit: 1)
        guard answer == Data([0]) || answer == Data([1]) else { throw Fault.invalid }
        DispatchQueue.main.async {
          guard self.active === session else { return }
          guard self.savePair(peer, control: answer == Data([1])) else { return }
          self.heading("Opening display…", peer.info.name, model: peer.info.model)
          self.row([self.button("Cancel", #selector(self.cancel))])
          do {
            self.viewer = try Viewer(
              session, control: answer == Data([1]), reusing: self.reconnectWindow,
              screenID: screenID)
            if self.canConfigureAudio { self.viewer?.installAudioButtons(self) }
            self.reconnectWindow = nil
            self.reconnectDeadline = nil
          } catch {
            self.end(error.localizedDescription)
          }
        }
      } catch {
        report(session, "The other Mac ended the request. Check sharing permissions and try again.")
      }
    }
  }
  @objc func cancel() {
    if pairing != nil { setPaused(true) }
    end(nil)
  }
  func end(_ message: String?) {
    generation += 1
    if let sessionActivity { ProcessInfo.processInfo.endActivity(sessionActivity) }
    sessionActivity = nil
    let old = active
    inspector?.close()
    inspector = nil
    audio.stop()
    microphone.stop(resetRoute: true)
    clipboard.stop()
    files.stop()
    active = nil
    old?.wire.stop()
    let reconnecting = pairing != nil && !recovery.paused
    if old != nil {
      Logger().notice(
        "Session ended, paired retry \(reconnecting, privacy: .public), reason \(message ?? "local stop", privacy: .private)"
      )
    }
    if let host {
      if host.stop(keepDisplay: reconnecting) {
        displayDeadline = ProcessInfo.processInfo.systemUptime + Self.reconnectGrace
      }
    }
    host = nil
    updateSharingPower()
    if let viewer, old?.reverseControl == nil, reconnecting, viewer.win.isVisible, !hiddenViewer {
      keepWindow(viewer)
    } else {
      viewer?.stop()
    }
    viewer = nil
    request = nil
    if pairing != nil {
      recovery.retry(after: Date())
      home()
      if configuring, old?.reverseControl == nil { window.makeKeyAndOrderFront(nil) }
      return
    }
    home()
    if let message {
      alertText = message
      heading("Disconnected", message, model: "desktopcomputer", linked: false)
      row([button("Done", #selector(home), primary: true)])
    }
    window.makeKeyAndOrderFront(nil)
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if sender === reconnectWindow {
      hiddenViewer = true
    }
    if waiting && pairing == nil { cancel() }
    sender.orderOut(nil)
    return false
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func applicationWillTerminate(_ note: Notification) {
    sharingPower = nil
    audio.stop()
    microphone.stop()
    clipboard.stop()
    files.stop()
    desktopMenu.reset()
    generation += 1
    active?.wire.stop()
    host?.stop()
    viewer?.stop()
    Karabiner.finishUpdates()
    discardReconnectState()
  }
}
@main struct App {
  static func main() {
    let app = NSApplication.shared
    app.delegate = Controller.shared
    app.run()
  }
}
