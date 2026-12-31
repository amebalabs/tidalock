import AppKit

enum SettingsTab: String, CaseIterable {
  case general, display, audio, keyboard, sharing
  static let key = "settingsTab"

  var title: String {
    switch self {
    case .general: return "General"
    case .display: return "Display"
    case .audio: return "Audio"
    case .keyboard: return "Keyboard & Gestures"
    case .sharing: return "Clipboard & Files"
    }
  }
  var symbol: String {
    switch self {
    case .general: return "gearshape"
    case .display: return "display"
    case .audio: return "speaker.wave.2"
    case .keyboard: return "keyboard"
    case .sharing: return "doc.on.clipboard"
    }
  }
}

// Decide what can be changed right now, and say why when it can't.
struct SettingsState {
  var role: Role?
  var paired = false
  var blocked = false
  var choosing = false
  var idle = true
  var viewing = false
  // nil without a host, otherwise whether it shares the built-in display.
  var hostsBuiltIn: Bool?
  var linkedToOmarchy = false

  private var setupReason: String? {
    if blocked { return "Unlock your pairing in the Tidalock window first." }
    return role == nil || choosing ? "Finish setting up Tidalock first." : nil
  }

  var displayReason: String? {
    if let setupReason { return setupReason }
    if role == .main { return "Display size is set on the shared Mac." }
    if viewing { return "Not available while viewing Omarchy." }
    if idle || hostsBuiltIn == false { return nil }
    return hostsBuiltIn == true ? "Not available while sharing the built-in display." : "Connecting…"
  }

  var audioReason: String? {
    if let setupReason { return setupReason }
    return paired ? nil : "Pair with another computer to change audio settings."
  }

  var sharingReason: String? {
    if let setupReason { return setupReason }
    return paired ? nil : "Pair with another computer to share the clipboard and files."
  }

  // Audio follows the person. A Secondary Mac linked to Omarchy is the one
  // they sit at when viewing it.
  var audioRole: Role? { linkedToOmarchy && role == .secondary ? .main : role }
}

class SettingsPane: NSViewController {
  static let width: CGFloat = 526
  static let contentWidth: CGFloat = 482
  let tab: SettingsTab
  let content = NSStackView()

  init(_ tab: SettingsTab) {
    self.tab = tab
    super.init(nibName: nil, bundle: nil)
    title = tab.title
  }
  required init?(coder: NSCoder) { nil }

  override func loadView() {
    view = NSView()
    content.orientation = .vertical
    content.alignment = .leading
    content.spacing = 9
    content.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(content)
    NSLayoutConstraint.activate([
      view.widthAnchor.constraint(equalToConstant: Self.width),
      content.widthAnchor.constraint(equalToConstant: Self.contentWidth),
      content.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      content.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
      content.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
    ])
  }
  override func viewWillAppear() {
    super.viewWillAppear()
    reload()
  }

  // Panes showing session status update continuously while visible.
  var live: Bool { false }

  // Called when the pane appears.
  func reload() { refresh() }
  func refresh() {}
  func windowClosed() {}

  func note(_ text: String = "") -> NSTextField {
    let field = NSTextField(wrappingLabelWithString: text)
    field.font = .systemFont(ofSize: 12)
    field.textColor = .secondaryLabelColor
    field.preferredMaxLayoutWidth = Self.contentWidth
    return field
  }
}

private final class SettingsTabs: NSTabViewController {
  var selected: (() -> Void)?
  override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
    super.tabView(tabView, didSelect: item)
    selected?()
  }
}

final class SettingsWindow: NSObject, NSWindowDelegate {
  let window: NSWindow
  private let tabs = SettingsTabs()
  private let panes: [SettingsPane]
  private let defaults: UserDefaults
  private var openedOn: CGDirectDisplayID?

  init(_ panes: [SettingsPane], defaults: UserDefaults = .standard) {
    self.panes = panes
    self.defaults = defaults
    tabs.tabStyle = .toolbar
    tabs.transitionOptions = []
    for pane in panes {
      let item = NSTabViewItem(viewController: pane)
      item.label = pane.tab.title
      item.image = NSImage(systemSymbolName: pane.tab.symbol, accessibilityDescription: nil)
      tabs.addTabViewItem(item)
    }
    window = NSWindow(contentViewController: tabs)
    super.init()
    window.styleMask = [.titled, .closable]
    window.toolbarStyle = .preference
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    // Open over a full-screen viewer instead of switching Spaces.
    window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
    window.delegate = self
    let saved = defaults.string(forKey: SettingsTab.key).flatMap(SettingsTab.init(rawValue:))
    select(saved ?? .general)
    tabs.selected = { [weak self] in self?.tabChanged() }
    tabChanged()
  }

  var selectedPane: SettingsPane { panes[tabs.selectedTabViewItemIndex] }

  func select(_ tab: SettingsTab) {
    guard let index = panes.firstIndex(where: { $0.tab == tab }) else { return }
    tabs.selectedTabViewItemIndex = index
  }

  private func tabChanged() {
    defaults.set(selectedPane.tab.rawValue, forKey: SettingsTab.key)
    window.title = selectedPane.tab.title
    fit()
  }

  // Keep the title bar still while the height follows the selected pane.
  func fit() {
    let size = selectedPane.view.fittingSize
    var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
    frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
    if frame != window.frame { window.setFrame(frame, display: true) }
  }

  func refresh() {
    guard window.isVisible else { return }
    selectedPane.refresh()
    fit()
  }

  func tick() {
    if window.isVisible && selectedPane.live { refresh() }
  }

  func show(_ tab: SettingsTab?, on display: CGDirectDisplayID?) {
    if let tab { select(tab) }
    selectedPane.reload()
    fit()
    let current = window.isVisible ? Self.display(of: window.screen) : nil
    if current == nil || (display != nil && current != display) { center(on: display) }
    openedOn = display
    DockIcon.activate(NSApp)
    window.makeKeyAndOrderFront(nil)
  }

  // A mode change can push the window off the virtual display it was opened on.
  func displayChanged(_ display: CGDirectDisplayID) {
    guard window.isVisible, openedOn == display else { return }
    center(on: display)
  }

  private func center(on display: CGDirectDisplayID?) {
    guard let display, let screen = NSScreen.screens.first(where: { Self.display(of: $0) == display })
    else {
      window.center()
      return
    }
    let frame = screen.visibleFrame
    window.setFrameOrigin(
      NSPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
  }

  static func display(of screen: NSScreen?) -> CGDirectDisplayID? {
    (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }

  func windowWillClose(_ note: Notification) { panes.forEach { $0.windowClosed() } }
}
