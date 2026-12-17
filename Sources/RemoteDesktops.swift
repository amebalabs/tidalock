import AppKit

// Installed on the main run loop only for a focused, controlling Mac viewer.
// Only Dock controls and companion gestures, never keys, clicks or scrolling.
final class DesktopSwipeTap {
  private var port: CFMachPort?
  private var source: CFRunLoopSource?
  private weak var viewer: Viewer?
  private var swipe = DesktopSwipe()
  private(set) var unavailable = false
  private(set) var lastAction: RemoteDesktopAction?
  var running: Bool {
    guard let port else { return false }
    return CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
  }

  func start(_ viewer: Viewer) {
    guard !running else { return }
    stop()
    self.viewer = viewer
    unavailable = true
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
    unavailable = !running
  }

  private func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      swipe = DesktopSwipe()
      if let port, viewer?.surface.hasKeyboardFocus == true, AXIsProcessTrusted() {
        CGEvent.tapEnable(tap: port, enable: true)
      }
      unavailable = !running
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
      lastAction = action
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
  var acceptsDesktopSwipe: Bool {
    let app = Controller.shared
    guard controlsMac, app.viewer === self, app.active === surface.session,
      surface.hasKeyboardFocus, surface.buttons.isEmpty else { return false }
    let point = surface.convert(win.mouseLocationOutsideOfEventStream, from: nil)
    return surface.imageRect.contains(point)
  }

  func sendDesktopAction(_ action: RemoteDesktopAction) {
    let app = Controller.shared
    guard controlsMac, app.viewer === self, app.active === surface.session, !app.waiting,
      !app.sleeping, !app.sessionInactive, surface.buttons.isEmpty else { return }
    // Position the pointer in the remote Spaces bar for the Add (+) button.
    if action == .missionControl { surface.send(Input(kind: .move, x: 0.5, y: 0.01)) }
    for input in action.inputs(using: .standard, heldCommand: surface.heldCommand) {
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

  func addRemoteDesktops(to menu: NSMenu, viewer: Viewer) {
    let root = menu.addItem(withTitle: "Remote Desktops", action: nil, keyEquivalent: "")
    let controls = NSMenu(title: root.title)
    root.submenu = controls
    populateRemoteDesktops(controls, viewer: viewer)
  }

  func populateRemoteDesktops(_ controls: NSMenu, viewer: Viewer) {
    func item(_ label: String, _ action: Selector) -> NSMenuItem {
      let entry = controls.addItem(withTitle: label, action: action, keyEquivalent: "")
      entry.target = self
      return entry
    }
    let toggle = item("Swipe Between Remote Desktops", #selector(toggleDesktopSwipes))
    let enabled = UserDefaults.standard.bool(forKey: DesktopSwipe.preference)
    toggle.state = enabled ? .on : .off
    func hint(_ label: String) {
      controls.addItem(withTitle: label, action: nil, keyEquivalent: "")
    }
    if enabled {
      let requireCommand = UserDefaults.standard.bool(forKey: DesktopSwipe.requireCommand)
      let mode = item("Require ⌘ for Remote Swipes", #selector(toggleSwipeCommand))
      mode.state = requireCommand ? .on : .off
      if !AXIsProcessTrusted() {
        _ = item("Allow Accessibility on This Mac…", #selector(enableSystemShortcuts))
      } else if viewer.desktopSwipes.unavailable {
        hint("Swipes unavailable. Click the viewer to retry.")
      } else if !viewer.desktopSwipes.running {
        hint("Click the remote desktop to activate swipes")
      } else {
        hint(requireCommand
          ? "Listening for ⌘ swipes · Plain swipes stay local"
          : "Listening for swipes · Hold ⌘ for this Mac")
      }
      switch viewer.desktopSwipes.lastAction {
      case .missionControl: hint("Last swipe sent to Mission Control")
      case .appExpose: hint("Last swipe sent to App Exposé")
      case .previous: hint("Last swipe sent to Previous Desktop")
      case .next: hint("Last swipe sent to Next Desktop")
      case nil: break
      }
    } else {
      hint("Swipes stay on this Mac")
    }
    controls.addItem(.separator())
    for (title, action): (String, RemoteDesktopAction) in [
      ("Add Desktop in Mission Control…", .missionControl),
      ("Previous Desktop", .previous), ("Next Desktop", .next),
    ] {
      item(title, #selector(remoteDesktopAction(_:))).tag = action.rawValue
    }
    controls.addItem(.separator())
    let shortcuts = NSMenu(title: "Shared Mac Shortcuts")
    controls.addItem(withTitle: shortcuts.title, action: nil, keyEquivalent: "").submenu = shortcuts
    for binding in DesktopBinding.allCases {
      let entry = shortcuts.addItem(
        withTitle: binding.title, action: #selector(toggleDesktopBinding(_:)), keyEquivalent: "")
      entry.target = self
      entry.representedObject = binding.rawValue
      entry.state = UserDefaults.standard.bool(forKey: binding.rawValue) ? .on : .off
    }
  }

  @objc func toggleDesktopBinding(_ sender: NSMenuItem) {
    guard viewer?.controlsMac == true, let key = sender.representedObject as? String,
      let binding = DesktopBinding(rawValue: key) else { return }
    let defaults = UserDefaults.standard
    defaults.set(!defaults.bool(forKey: binding.rawValue), forKey: binding.rawValue)
  }

  @objc func toggleSwipeCommand() {
    let defaults = UserDefaults.standard
    guard viewer?.controlsMac == true, defaults.bool(forKey: DesktopSwipe.preference) else { return }
    defaults.set(!defaults.bool(forKey: DesktopSwipe.requireCommand), forKey: DesktopSwipe.requireCommand)
  }

  @objc func toggleDesktopSwipes() {
    guard let viewer, viewer.controlsMac else { return }
    let enabled = !UserDefaults.standard.bool(forKey: DesktopSwipe.preference)
    UserDefaults.standard.set(enabled, forKey: DesktopSwipe.preference)
    if enabled {
      showApp()
      if !AXIsProcessTrusted() {
        enableSystemShortcuts()
        return
      }
    }
    viewer.updateShortcuts()
  }

  @objc func remoteDesktopAction(_ sender: NSMenuItem) {
    guard let action = RemoteDesktopAction(rawValue: sender.tag), let viewer, viewer.controlsMac
    else { return }
    showApp()
    viewer.sendDesktopAction(action)
  }
}
