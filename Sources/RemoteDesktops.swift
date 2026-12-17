import AppKit

// Installed on the main run loop only for a focused, controlling Mac viewer.
// The mask excludes keyboard events, ordinary scrolls, clicks and raw touches.
final class DesktopSwipeTap {
  private var port: CFMachPort?
  private var source: CFRunLoopSource?
  private weak var viewer: Viewer?
  private var swipe = DesktopSwipe()
  private(set) var unavailable = false

  func start(_ viewer: Viewer) {
    guard port == nil else { return }
    self.viewer = viewer
    unavailable = true
    guard let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
      eventsOfInterest: CGEventMask(1) << DesktopSwipe.eventType,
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
    unavailable = false
  }

  private func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      swipe = DesktopSwipe()
      if let port, viewer?.surface.hasKeyboardFocus == true {
        CGEvent.tapEnable(tap: port, enable: true)
      }
      return false
    }
    guard let viewer, viewer.controlsMac, viewer.surface.hasKeyboardFocus else { return false }
    let surface = viewer.surface
    let pointer = surface.convert(viewer.win.mouseLocationOutsideOfEventStream, from: nil)
    let eligible = surface.buttons.isEmpty && surface.imageRect.contains(pointer)
    switch swipe.route(
      event, eligible: eligible,
      commandHeld: CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand)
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
  func sendDesktopAction(_ action: RemoteDesktopAction) {
    let app = Controller.shared
    guard controlsMac, app.viewer === self, app.active === surface.session, !app.waiting,
      !app.sleeping, !app.sessionInactive, surface.buttons.isEmpty else { return }
    // Position the pointer in the remote Spaces bar for the Add (+) button.
    if action == .missionControl { surface.send(Input(kind: .move, x: 0.5, y: 0.01)) }
    for input in action.inputs { surface.send(input) }
  }
}

extension Controller {
  func addRemoteDesktops(to menu: NSMenu, viewer: Viewer) {
    let root = menu.addItem(withTitle: "Remote Desktops", action: nil, keyEquivalent: "")
    let controls = NSMenu(title: root.title)
    root.submenu = controls
    func item(_ label: String, _ action: Selector) -> NSMenuItem {
      let entry = controls.addItem(withTitle: label, action: action, keyEquivalent: "")
      entry.target = self
      return entry
    }
    let toggle = item("Swipe Between Remote Desktops", #selector(toggleDesktopSwipes))
    let enabled = UserDefaults.standard.bool(forKey: DesktopSwipe.preference)
    toggle.state = enabled ? .on : .off
    let hint = enabled && (!AXIsProcessTrusted() || viewer.desktopSwipes.unavailable)
      ? "Allow Accessibility on this Mac to use swipes"
      : "Hold ⌘ while swiping to switch on this Mac"
    controls.addItem(withTitle: hint, action: nil, keyEquivalent: "")
    controls.addItem(.separator())
    for (title, action): (String, RemoteDesktopAction) in [
      ("Add Desktop in Mission Control…", .missionControl),
      ("Previous Desktop", .previous), ("Next Desktop", .next),
    ] {
      item(title, #selector(remoteDesktopAction(_:))).tag = action.rawValue
    }
  }

  @objc func toggleDesktopSwipes() {
    guard let viewer, viewer.controlsMac else { return }
    let enabled = !UserDefaults.standard.bool(forKey: DesktopSwipe.preference)
    UserDefaults.standard.set(enabled, forKey: DesktopSwipe.preference)
    if enabled && !AXIsProcessTrusted() {
      _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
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
