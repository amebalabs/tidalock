import AppKit

func testShortcuts() throws {
  let suite = "Tidalock.Shortcuts.\(UUID().uuidString)"
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  precondition(defaults.forwardSystemShortcuts)
  defaults.forwardSystemShortcuts.toggle()
  let reconnected = UserDefaults(suiteName: suite)!
  precondition(!reconnected.forwardSystemShortcuts)
  reconnected.forwardSystemShortcuts.toggle()
  precondition(defaults.forwardSystemShortcuts)

  // Build local AppKit events only. Never post synthetic keys to the user.
  let encoder = JSONEncoder(), decoder = JSONDecoder()
  let cases: [(UInt16, String, NSEvent.ModifierFlags)] = [
    (13, "w", .command), (13, "W", [.command, .shift]), (12, "q", .command),
    (3, "f", [.command, .control]), (43, ",", .command), (8, "c", .command),
    (9, "v", .command), (48, "\t", .command), (49, " ", .command),
    (123, "\u{f702}", [.option, .shift]), (17, "t", [.command, .option]),
  ]
  for (key, text, modifiers) in cases {
    for type in [NSEvent.EventType.keyDown, .keyUp] {
      let event = NSEvent.keyEvent(
        with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
        context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
        keyCode: key)!
      precondition(Input.keyboard(event, focused: false, remoteMac: true) == nil)
      let shortcut = Input.keyboard(event, focused: true, remoteMac: true)!
      let received = try decoder.decode(Input.self, from: encoder.encode(shortcut))
      let rebuilt = received.event(in: .zero)!
      precondition(rebuilt.type == (type == .keyDown ? .keyDown : .keyUp))
      precondition(rebuilt.getIntegerValueField(.keyboardEventKeycode) == key)
      precondition(rebuilt.flags.rawValue == modifiers.rawValue)
      if [12, 13, 3].contains(key) {
        precondition(Input.keyboard(event, focused: true, remoteMac: false) == nil)
      }
    }
  }
  for flags: NSEvent.ModifierFlags in [.command, []] {
    let event = NSEvent.keyEvent(
      with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
      context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55)!
    let message = Input.keyboard(event, focused: true, remoteMac: true)!
    precondition(message.kind == .flags && message.key == 55 && message.flags == flags.rawValue)
    precondition(message.event(in: .zero)?.type == .flagsChanged)
  }
  var events: [CGEvent] = []
  let control = Control { events.append($0) }
  let command = CGEventFlags.maskCommand.rawValue
  control.apply(Input(kind: .flags, key: 55, flags: command), to: .zero)
  control.apply(Input(kind: .keyDown, key: 13, flags: command), to: .zero)
  precondition(control.hasHeldInput)
  control.apply(Input(kind: .release), to: .zero)
  precondition(!control.hasHeldInput)
  precondition(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
  precondition(events.last?.flags.rawValue == 0)
  control.release(.zero)
  precondition(events.count == 4)
  let shift = CGEventFlags.maskShift.rawValue
  for key: UInt16 in [56, 60, 60] {
    control.apply(Input(kind: .flags, key: key, flags: shift), to: .zero)
  }
  control.release(.zero)
  precondition(events.count == 8 && events.last?.getIntegerValueField(.keyboardEventKeycode) == 56)
  print("PASS focused shortcut routing, 11 key combinations, Command transitions and key releases")
}
