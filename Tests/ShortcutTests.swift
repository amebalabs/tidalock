import AppKit

func testShortcuts() throws {
  let suite = "Tidalock.Shortcuts.\(UUID().uuidString)"
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  precondition(defaults.forwardSystemShortcuts && !defaults.omarchyPassthrough)
  defaults.omarchyPassthrough = true
  defaults.forwardSystemShortcuts.toggle()
  let reconnected = UserDefaults(suiteName: suite)!
  precondition(!reconnected.forwardSystemShortcuts && reconnected.omarchyPassthrough)
  typealias Choice = ViewerShortcut.Choice
  precondition(Choice.selected(in: defaults) == .off)
  for (choice, key, flags): (Choice, UInt16, NSEvent.ModifierFlags) in [
    (.controlOptionSpace, 49, [.control, .option]), (.controlShiftSpace, 49, [.control, .shift]),
    (.commandOptionReturn, 36, [.command, .option]),
  ] {
    defaults.set(choice.rawValue, forKey: Choice.preference)
    precondition(Choice.selected(in: reconnected) == choice)
    for type in [NSEvent.EventType.keyDown, .keyUp] {
      func event(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
          windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
          isARepeat: false, keyCode: code)!
      }
      let chord = event(key, flags.union(.capsLock))
      precondition(Choice.allCases.filter { $0.matches(chord) } == [choice])
      precondition(!choice.matches(event(key, flags.union([.command, .control]))))
      precondition(!choice.matches(event(53, flags))) // Never steal ⌃⌥Esc.
      precondition(!choice.matches(event(key, [])))
    }
  }
  defaults.set(-1, forKey: Choice.preference)
  precondition(Choice.selected(in: defaults) == .off)
  print("PASS opt-in viewer switch bindings, persistence and passthrough conflicts")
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
      precondition(Input.keyboard(event, focused: false, route: .mac) == nil)
      for bridge in [false, true] {
        let route = Input.KeyboardRoute.passthrough(karabiner: bridge)
        precondition(Input.keyboard(event, focused: false, route: route) == nil)
        let forwarded = Input.keyboard(event, focused: true, route: route)!
        precondition(forwarded.key == key && forwarded.flags == modifiers.rawValue)
        precondition(forwarded.kind == (type == .keyDown ? .keyDown : .keyUp))
      }
      let shortcut = Input.keyboard(event, focused: true, route: .mac)!
      let received = try decoder.decode(Input.self, from: encoder.encode(shortcut))
      let rebuilt = received.event(in: .zero)!
      precondition(rebuilt.type == (type == .keyDown ? .keyDown : .keyUp))
      precondition(rebuilt.getIntegerValueField(.keyboardEventKeycode) == key)
      precondition(rebuilt.flags.rawValue == modifiers.rawValue)
      if [12, 13, 3].contains(key) {
        precondition(Input.keyboard(event, focused: true, route: .omarchy) == nil)
      }
    }
  }
  for flags: NSEvent.ModifierFlags in [.command, []] {
    let event = NSEvent.keyEvent(
      with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
      context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55)!
    let message = Input.keyboard(event, focused: true, route: .mac)!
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
  events.removeAll()
  for (kind, button): (Input.Kind, UInt32) in [(.down, 0), (.down, 1), (.drag, 0), (.up, 0), (.drag, 1)] {
    control.apply(Input(kind: kind, button: button), to: .zero)
  }
  control.release(.zero)
  control.apply(Input(kind: .up, button: 1), to: .zero) // Stale release.
  control.apply(Input(kind: .down, clicks: 2), to: .zero)
  control.release(.zero)
  let numbers = events.map { $0.getIntegerValueField(.mouseEventNumber) }
  let a = numbers[0], b = numbers[1], c = numbers[6]
  precondition(numbers == [a, b, a, a, b, b, c, c] && Set([a, b, c]).count == 3)
  precondition(!numbers.contains(0) && !control.hasHeldInput)
  print("PASS overlapping mouse presses, drag identity, stale up and forced release")
}

func testPassthrough() throws {
  typealias Object = [String: Any]
  let asset = try JSONSerialization.jsonObject(with: Data(Karabiner.rule.utf8)) as! Object
  let rule = (asset["rules"] as! [Object])[0]
  let bindings = rule["manipulators"] as! [Object]
  precondition(bindings.count == 2)
  for binding in bindings {
    let conditions = binding["conditions"] as! [Object]
    let bundle = (conditions[0]["bundle_identifiers"] as! [String])[0]
    precondition("com.melonamin.tidalock".range(of: bundle, options: .regularExpression) != nil)
    precondition("com.melonamin.tidalock.test".range(of: bundle, options: .regularExpression) == nil)
    precondition(conditions[1]["name"] as? String == "tidalock_omarchy")
    precondition(conditions[1]["value"] as? Int == 1)
    let modifiers = (binding["from"] as! Object)["modifiers"] as! Object
    precondition(modifiers["optional"] as? [String] == ["any"])
  }
  precondition((bindings[0]["from"] as! Object)["key_code"] as? String == "caps_lock")
  precondition((bindings[0]["to"] as! [Object])[0]["key_code"] as? String == "f20")
  precondition((bindings[1]["from"] as! Object)["any"] as? String == "key_code")
  precondition((bindings[1]["to"] as! [Object])[0]["from_event"] as? Bool == true)
  func active(_ rules: [Object], selected: Bool = true) -> Bool {
    let profile: Object = ["selected": selected, "complex_modifications": ["rules": rules]]
    let data = try! JSONSerialization.data(withJSONObject: ["profiles": [profile]])
    return Karabiner.enabled(in: data)
  }
  precondition(active([rule]) && !active([rule], selected: false))
  precondition(!active([["description": "Hyper"], rule]))
  var stale = rule
  var changed = bindings
  changed[0]["to"] = [["key_code": "f18"]]
  stale["manipulators"] = changed
  precondition(!active([stale]))
  var disabled = rule
  disabled["enabled"] = false
  precondition(!active([disabled]) && active([disabled, rule]))
  precondition(!Karabiner.enabled(in: Data(Karabiner.rule.utf8)))
  for type in [NSEvent.EventType.keyDown, .keyUp] {
    let f20 = NSEvent.keyEvent(
      with: type, location: .zero, modifierFlags: [.shift], timestamp: 0, windowNumber: 0,
      context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 90)!
    for route: Input.KeyboardRoute in [.mac, .omarchy, .passthrough(karabiner: false)] {
      precondition(Input.keyboard(f20, focused: true, route: route)?.key == 90)
    }
    let caps = Input.keyboard(f20, focused: true, route: .passthrough(karabiner: true))!
    precondition(caps.key == 57 && caps.kind == (type == .keyDown ? .keyDown : .keyUp))
    precondition(caps.flags == NSEvent.ModifierFlags.shift.rawValue)
  }
  func releases(
    _ flags: NSEvent.ModifierFlags, type: NSEvent.EventType = .keyDown, key: UInt16 = 53
  ) -> Bool {
    Input.togglesRelease(NSEvent.keyEvent(
      with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
      context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
      keyCode: key)!)
  }
  precondition(releases([.control, .option]) && releases([.control, .option, .capsLock]))
  for flags: NSEvent.ModifierFlags in [
    [], .control, .option, .command, [.control, .option, .shift], [.control, .option, .command],
  ] { precondition(!releases(flags)) }
  precondition(!releases([.control, .option], type: .keyUp) && !releases([.control, .option], key: 49))
  var held = Input.HeldKeys()
  var down = Input(kind: .keyDown, key: 90)
  held.track(&down, physical: 90)
  var repeated = Input(kind: .keyDown, key: 57, repeated: true)
  held.track(&repeated, physical: 90)
  var up = Input(kind: .keyUp, key: 57)
  held.track(&up, physical: 90)
  precondition(repeated.key == 90 && up.key == 90)
  var next = Input(kind: .keyDown, key: 57)
  held.track(&next, physical: 90)
  precondition(next.key == 57)
  print("PASS Omarchy keyboard passthrough, scoped Karabiner rule and momentary Caps Lock")
}
