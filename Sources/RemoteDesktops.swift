import AppKit

// Installed on the main run loop only for a focused, controlling Mac viewer.
// Only Dock controls and companion gestures, never keys, clicks or scrolling.
final class DesktopSwipeTap {
  private var port: CFMachPort?
  private var source: CFRunLoopSource?
  private weak var viewer: Viewer?
  private var swipe = DesktopSwipe()
  var running: Bool {
    guard let port else { return false }
    return CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
  }

  func start(_ viewer: Viewer) {
    guard !running else { return }
    stop()
    self.viewer = viewer
    guard let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
      eventsOfInterest: DesktopSwipe.mask,
      callback: { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let owner = Unmanaged<DesktopSwipeTap>.fromOpaque(context).takeUnretainedValue()
        return owner.consume(type, event) ? nil : Unmanaged.passUnretained(event)
      }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    else { return }
    guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
      CFMachPortInvalidate(tap)
      return
    }
    port = tap
    self.source = source
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
  }

  private func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      swipe = DesktopSwipe()
      if let port, viewer?.surface.hasKeyboardFocus == true, AXIsProcessTrusted() {
        CGEvent.tapEnable(tap: port, enable: true)
      }
      return false
    }
    guard let viewer else { return false }
    switch swipe.route(
      event, eligible: viewer.acceptsDesktopSwipe,
      commandHeld: CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand),
      requireCommand: UserDefaults.standard.bool(forKey: DesktopSwipe.requireCommand)
    ) {
    case .local: return false
    case .consume: return true
    case .send(let action):
      viewer.sendDesktopAction(action)
      return true
    }
  }

  func stop() {
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    if let port { CFMachPortInvalidate(port) }
    port = nil
    source = nil
    viewer = nil
    swipe = DesktopSwipe()
  }
  deinit { stop() }
}

extension Viewer {
  var canSendDesktopAction: Bool {
    let app = Controller.shared
    return controlsMac && app.viewer === self && app.active === surface.session
      && !app.waiting && !app.sleeping && !app.sessionInactive && surface.buttons.isEmpty
      && surface.heldCommands.count < 2
      && CGEventSource.flagsState(.combinedSessionState).intersection(DesktopSwipe.conflicts).isEmpty
  }

  var acceptsDesktopSwipe: Bool {
    guard canSendDesktopAction, surface.hasKeyboardFocus else { return false }
    let point = surface.convert(win.mouseLocationOutsideOfEventStream, from: nil)
    return surface.imageRect.contains(point)
  }

  func sendDesktopAction(_ action: RemoteDesktopAction) {
    guard canSendDesktopAction else { return }
    // Position the pointer in the remote Spaces bar for the Add (+) button.
    if action == .missionControl { surface.send(Input(kind: .move, x: 0.5, y: 0.01)) }
    for input in action.inputs(using: .standard, heldCommand: surface.heldCommands.first) {
      surface.send(input)
    }
  }
}

extension Controller {
  func installRemoteDesktops(in bar: NSMenu) {
    remoteDesktopsMenu.delegate = self
    remoteDesktopsItem.submenu = remoteDesktopsMenu
    remoteDesktopsItem.isHidden = viewer?.controlsMac != true
    bar.addItem(remoteDesktopsItem)
  }

  func populateRemoteDesktops(_ menu: NSMenu, viewer: Viewer) {
    let defaults = UserDefaults.standard
    for (title, symbol, action): (String, String, RemoteDesktopAction) in [
      ("Previous Desktop", "chevron.left", .previous),
      ("Next Desktop", "chevron.right", .next),
      ("Mission Control", "rectangle.3.group", .missionControl),
      ("App Exposé", "macwindow.on.rectangle", .appExpose),
    ] {
      let item = menu.command(title, self, #selector(remoteDesktopAction(_:)))
      item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      item.tag = action.rawValue
      if action == .missionControl { item.toolTip = "Click + in the Spaces bar to add a desktop." }
    }

    menu.addItem(.separator())
    menu.addItem(.sectionHeader(title: "Send Swipes to Remote Mac"))
    let current = SwipeMode.selected(in: defaults)
    for mode in SwipeMode.allCases {
      let item = menu.command(mode.rawValue, self, #selector(selectSwipeMode(_:)))
      item.representedObject = mode
      item.state = mode == current ? .on : .off
    }
    menu.addItem(.separator())
    if current != .never {
      if !AXIsProcessTrusted() {
        menu.command(accessibilityTitle, self, #selector(enableSystemShortcuts))
      } else if !viewer.desktopSwipes.running {
        menu.command("Focus Remote Desktop", self, #selector(showApp))
      }
    }
    let shortcuts = menu.submenu("Shared Mac Shortcuts")
    for (title, binding): (String, DesktopBinding) in [
      ("F12 for Mission Control", .f12), ("⌃⌥← and ⌃⌥→ for Desktops", .option),
    ] {
      let item = shortcuts.command(title, self, #selector(toggleDesktopBinding(_:)))
      item.representedObject = binding
      item.state = defaults.bool(forKey: binding.rawValue) ? .on : .off
    }
  }

  @objc func toggleDesktopBinding(_ sender: NSMenuItem) {
    guard viewer?.controlsMac == true, let binding = sender.representedObject as? DesktopBinding
    else { return }
    let defaults = UserDefaults.standard
    defaults.set(!defaults.bool(forKey: binding.rawValue), forKey: binding.rawValue)
  }

  @objc func selectSwipeMode(_ sender: NSMenuItem) {
    guard let viewer, viewer.controlsMac, let mode = sender.representedObject as? SwipeMode
    else { return }
    mode.save(in: .standard)
    if mode != .never && !AXIsProcessTrusted() { enableSystemShortcuts() }
    viewer.updateShortcuts()
  }

  @objc func remoteDesktopAction(_ sender: NSMenuItem) {
    guard let action = RemoteDesktopAction(rawValue: sender.tag), let viewer, viewer.canSendDesktopAction
    else { return }
    showApp()
    viewer.sendDesktopAction(action)
  }
}
