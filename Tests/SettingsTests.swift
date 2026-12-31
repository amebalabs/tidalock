import AppKit

private final class SizedPane: SettingsPane {
  let height: NSLayoutConstraint
  var closed = 0
  init(_ tab: SettingsTab, height: CGFloat) {
    let box = NSView()
    self.height = box.heightAnchor.constraint(equalToConstant: height)
    super.init(tab)
    self.height.isActive = true
    content.addArrangedSubview(box)
  }
  required init?(coder: NSCoder) { nil }
  override func windowClosed() { closed += 1 }
}

func testSettings() throws {
  // Every state either allows the change or explains why it can't happen.
  var state = SettingsState()
  precondition(state.displayReason != nil && state.audioReason != nil && state.sharingReason != nil)
  state.role = .secondary
  precondition(state.displayReason == nil)
  precondition(state.audioReason != nil && state.sharingReason != nil)
  state.paired = true
  precondition(state.audioReason == nil && state.sharingReason == nil)
  state.idle = false
  precondition(state.displayReason == "Connecting…")
  state.hostsBuiltIn = false
  precondition(state.displayReason == nil)
  state.hostsBuiltIn = true
  precondition(state.audioRole == .secondary)
  state.linkedToOmarchy = true
  precondition(state.displayReason != nil && state.audioReason == nil && state.audioRole == .main)
  state = SettingsState(role: .secondary, paired: true, viewing: true)
  precondition(state.displayReason != nil)
  state = SettingsState(role: .main, paired: true)
  precondition(state.displayReason != nil && state.audioReason == nil && state.audioRole == .main)
  for blocked in [true, false] {
    state = SettingsState(role: .secondary, paired: true, blocked: blocked, choosing: !blocked)
    precondition(state.displayReason != nil && state.audioReason != nil && state.sharingReason != nil)
  }

  let suite = "tidalock.settings.tests.\(UUID().uuidString)"
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  let panes = SettingsTab.allCases.enumerated().map { SizedPane($1, height: 80 + CGFloat($0) * 60) }
  let settings = SettingsWindow(panes, defaults: defaults)
  let window = settings.window
  precondition(settings.selectedPane.tab == .general)
  precondition(window.toolbar?.items.count == SettingsTab.allCases.count)
  let top = window.frame.maxY
  for pane in panes.reversed() {
    settings.select(pane.tab)
    window.layoutIfNeeded()
    precondition(settings.selectedPane === pane && window.title == pane.tab.title)
    precondition(window.contentLayoutRect.size == NSSize(width: 526, height: pane.height.constant + 40))
    precondition(abs(window.frame.maxY - top) < 1)
  }
  settings.select(.audio)
  let audio = panes[2]
  audio.height.constant += 40
  settings.fit()
  precondition(window.contentLayoutRect.height == audio.height.constant + 40)
  precondition(SettingsWindow(panes.map { SizedPane($0.tab, height: 80) }, defaults: defaults)
    .selectedPane.tab == .audio)
  window.close()
  precondition(panes.allSatisfy { $0.closed == 1 })
  print("PASS settings availability, tab memory, sizing and cleanup on close")
}
