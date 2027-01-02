import AppKit

// The raw values are the desktop commands understood by the Omarchy menu link.
// Zero is reserved for Disconnect and is never a selectable desktop.
enum DesktopMode: Int, CaseIterable {
  case builtIn = 1, virtual = 2, control = 3, viewOnly = 4
}

extension NSMenu {
  func submenu(_ title: String) -> NSMenu {
    let child = NSMenu(title: title)
    addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = child
    return child
  }

  @discardableResult
  func command(_ title: String, _ target: AnyObject, _ action: Selector, key: String = "") -> NSMenuItem {
    let item = addItem(withTitle: title, action: action, keyEquivalent: key)
    item.target = target
    return item
  }

  func separate() {
    if items.last?.isSeparatorItem == false { addItem(.separator()) }
  }

  // Establishing a session should never require navigating a submenu.
  func desktopChoices(current: DesktopMode?, pending: Bool, configuring: Bool,
                      target: AnyObject, action: Selector) -> NSMenu {
    let choices = current == nil ? self : submenu("Switch Desktop")
    func add(_ title: String, _ mode: DesktopMode) {
      let local = mode == .builtIn || mode == .virtual
      let enabled = !pending && current != mode && !(local && configuring)
      let item = choices.addItem(withTitle: title, action: enabled ? action : nil, keyEquivalent: "")
      item.target = target
      item.tag = mode.rawValue
      item.isEnabled = enabled
      item.state = current == mode ? .on : .off
    }
    if current != nil { choices.addItem(.sectionHeader(title: "Omarchy")) }
    add(current == nil ? "Control Omarchy" : "Control Desktop", .control)
    add(current == nil ? "View Omarchy" : "View Only", .viewOnly)
    choices.separate()
    if current != nil { choices.addItem(.sectionHeader(title: "This Mac")) }
    add("Share Built-in Display", .builtIn)
    add("Share Virtual 5K Display", .virtual)
    return choices
  }
}
