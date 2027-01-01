import AppKit
import Carbon.HIToolbox

// Register one chord, never a global keyboard listener. Only claim it while
// there is a desktop to switch to, and don't steal another app's shortcut.
final class ViewerShortcut {
  enum Choice: Int, CaseIterable {
    case off, controlOptionSpace, controlShiftSpace, commandOptionReturn
    static let preference = "switchViewerShortcut"

    var title: String {
      switch self {
      case .off: return "Off"
      case .controlOptionSpace: return "⌃⌥Space"
      case .controlShiftSpace: return "⌃⇧Space"
      case .commandOptionReturn: return "⌥⌘Return"
      }
    }

    var chord: (key: UInt32, modifiers: UInt32)? {
      switch self {
      case .off: return nil
      case .controlOptionSpace: return (UInt32(kVK_Space), UInt32(controlKey | optionKey))
      case .controlShiftSpace: return (UInt32(kVK_Space), UInt32(controlKey | shiftKey))
      case .commandOptionReturn: return (UInt32(kVK_Return), UInt32(cmdKey | optionKey))
      }
    }

    func matches(_ event: NSEvent) -> Bool {
      guard let chord, event.type == .keyDown || event.type == .keyUp,
        event.keyCode == chord.key else { return false }
      let flags = event.modifierFlags
      var modifiers = 0
      if flags.contains(.control) { modifiers |= controlKey }
      if flags.contains(.option) { modifiers |= optionKey }
      if flags.contains(.shift) { modifiers |= shiftKey }
      if flags.contains(.command) { modifiers |= cmdKey }
      return modifiers == chord.modifiers
    }

    static func selected(in defaults: UserDefaults) -> Self {
      Self(rawValue: defaults.integer(forKey: preference)) ?? .off
    }
  }

  private static let signature: OSType = 0x544C5357 // TLSW
  private var handler: EventHandlerRef?
  private var hotKey: EventHotKeyRef?
  private var choice = Choice.off
  private var held = false
  private let action: () -> Void
  var registered: Bool { hotKey != nil }
  var unavailable: Bool { choice != .off && !registered }

  // With symbolic shortcuts disabled for passthrough, the chord may arrive
  // as an ordinary key event. Handle it before the remote input queue.
  func consumeLocal(_ event: NSEvent) -> Bool {
    guard registered else { return false }
    // Modifiers may have been released first, or focus may have changed
    // between a Carbon press and an ordinary AppKit release.
    if held, event.type == .keyUp, UInt32(event.keyCode) == choice.chord?.key {
      held = false
      return true
    }
    guard choice.matches(event) else { return false }
    if event.type == .keyDown && !event.isARepeat && !held { action() }
    return true
  }

  init(action: @escaping () -> Void) { self.action = action }

  func update(_ next: Choice) {
    guard next != choice || unavailable else { return }
    if let hotKey { UnregisterEventHotKey(hotKey) }
    hotKey = nil
    held = false
    choice = next
    guard let chord = next.chord else { return }
    if handler == nil {
      var types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
        EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
      }
      InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        let owner = Unmanaged<ViewerShortcut>.fromOpaque(context).takeUnretainedValue()
        var id = EventHotKeyID()
        guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
          EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
          id.signature == ViewerShortcut.signature, id.id == owner.choice.rawValue, owner.hotKey != nil
        else { return OSStatus(eventNotHandledErr) }
        let down = GetEventKind(event) == kEventHotKeyPressed
        let fire = down && !owner.held
        owner.held = down
        if fire { owner.action() }
        return noErr
      }, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
    guard handler != nil else { return }
    let id = EventHotKeyID(signature: Self.signature, id: UInt32(next.rawValue))
    RegisterEventHotKey(chord.key, chord.modifiers, id, GetApplicationEventTarget(),
      OptionBits(kEventHotKeyExclusive), &hotKey)
  }

  deinit {
    if let hotKey { UnregisterEventHotKey(hotKey) }
    if let handler { RemoveEventHandler(handler) }
  }
}
