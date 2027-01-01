import AppKit
import ServiceManagement

extension Controller {
  var settingsState: SettingsState {
    SettingsState(
      role: role, paired: pairing != nil, blocked: blocked, choosing: choosing, idle: idle,
      viewing: viewer != nil, hostsBuiltIn: host?.session.nativeDisplay,
      linkedToOmarchy: desktopMenu.connected || request?.info.adaptive == true
        || active?.reverseControl != nil || active?.nativeDisplay == true)
  }

  @objc func showSettings() { openSettings(nil) }
  @objc func showScalePanel() { openSettings(.display) }
  @objc func showAudioPanel() { openSettings(.audio) }
  @objc func showSharingPanel() { openSettings(.sharing) }

  private func openSettings(_ tab: SettingsTab?) {
    if settings == nil {
      settings = SettingsWindow([
        GeneralPane(self), DisplayPane(scalePanel), AudioPane(self), KeyboardPane(self),
        SharingPane(self),
      ])
    }
    // While sharing, the person changing settings may only see the shared display.
    settings?.show(tab, on: host?.display ?? SettingsWindow.display(of: viewer?.win.screen))
  }
}

final class GeneralPane: SettingsPane {
  private unowned let app: Controller
  private let login = NSButton(checkboxWithTitle: "Open at Login", target: nil, action: nil)
  private let approve = NSButton(title: "Approve Login Item…", target: nil, action: nil)
  private let awake = NSButton(
    checkboxWithTitle: "Keep Awake on External Power", target: nil, action: nil)
  private lazy var awakeNote = note()
  private let automatic = NSButton(checkboxWithTitle: "Automatically Update", target: nil, action: nil)
  private let check = NSButton(title: "Check for Updates…", target: nil, action: nil)
  private lazy var updatesNote = note("Updates are only available in release builds.")

  init(_ app: Controller) {
    self.app = app
    super.init(.general)
  }
  required init?(coder: NSCoder) { nil }

  override func loadView() {
    super.loadView()
    login.target = self
    login.action = #selector(toggleLogin)
    approve.target = app
    approve.action = #selector(Controller.loginSettings)
    awake.target = app
    awake.action = #selector(Controller.toggleKeepAwake)
    for item in [login, approve, awake, awakeNote] { content.addArrangedSubview(item) }
    content.setCustomSpacing(3, after: awake)
    let divider = NSBox()
    divider.boxType = .separator
    content.addArrangedSubview(divider)
    divider.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
    automatic.target = self
    automatic.action = #selector(toggleUpdates)
    check.target = app.updates
    check.action = #selector(Updates.check)
    for item in [automatic, check, updatesNote] { content.addArrangedSubview(item) }
  }

  @objc private func toggleUpdates() {
    app.updates?.toggle()
    refresh()
  }
  @objc private func toggleLogin() {
    app.toggleLogin()
    refresh()
  }

  override func refresh() {
    let status = SMAppService.mainApp.status
    login.state = status == .enabled ? .on : .off
    approve.isHidden = status != .requiresApproval
    awake.state = UserDefaults.standard.bool(forKey: SharingPower.key) ? .on : .off
    awake.isEnabled = app.role == .secondary && app.pairing != nil
    awakeNote.stringValue = awake.isEnabled
      ? "Prevent idle sleep while ready to share. Wake the display for a paired virtual desktop."
      : "Available on the shared Mac once it’s paired."
    let updates = app.updates
    automatic.state = updates?.automatic == true ? .on : .off
    automatic.isEnabled = updates != nil && updates?.readyToInstall != true
    check.isEnabled = updates != nil
    check.title = updates?.checkTitle ?? "Check for Updates…"
    updatesNote.isHidden = updates != nil
  }
}

final class DisplayPane: SettingsPane {
  private let panel: ScalePanel

  init(_ panel: ScalePanel) {
    self.panel = panel
    super.init(.display)
  }
  required init?(coder: NSCoder) { nil }

  override func loadView() {
    super.loadView()
    content.alignment = .centerX
    content.addArrangedSubview(panel.view)
  }
  override var live: Bool { true }
  override func reload() { panel.reload() }
  override func refresh() { panel.refresh() }
}

final class AudioPane: SettingsPane {
  private unowned let app: Controller
  private var panel: AudioPanel?
  private lazy var setup = note("Finish setting up Tidalock first.")

  init(_ app: Controller) {
    self.app = app
    super.init(.audio)
  }
  required init?(coder: NSCoder) { nil }

  override func loadView() {
    super.loadView()
    content.addArrangedSubview(setup)
  }

  override var live: Bool { true }

  // Rebuild on appearance to notice a newly installed microphone driver.
  override func reload() {
    clear()
    refresh()
  }
  override func refresh() {
    let role = app.settingsState.audioRole
    if panel?.role != role { clear() }
    if panel == nil, let role {
      let created = AudioPanel(app, role: role)
      panel = created
      content.addArrangedSubview(created.view)
    }
    setup.isHidden = panel != nil
    panel?.refresh()
  }
  // Stop observing input devices once the window is closed.
  override func windowClosed() { clear() }

  private func clear() {
    panel?.view.removeFromSuperview()
    panel = nil
  }
}

final class KeyboardPane: SettingsPane {
  private unowned let app: Controller
  private let switching = NSPopUpButton(frame: .zero, pullsDown: false)
  private lazy var switchingNote = note()
  private let shortcuts = NSButton(
    checkboxWithTitle: "Send System Shortcuts to Remote Mac", target: nil, action: nil)
  private let swipes = NSPopUpButton(frame: .zero, pullsDown: false)
  private let bindings: [(DesktopBinding, NSButton)] = [
    (.f12, NSButton(checkboxWithTitle: "F12 for Mission Control", target: nil, action: nil)),
    (.option, NSButton(checkboxWithTitle: "⌃⌥← and ⌃⌥→ for Desktops", target: nil, action: nil)),
  ]
  private lazy var macNote = note()
  private let passthrough = NSButton(
    checkboxWithTitle: "Keyboard Passthrough to Omarchy", target: nil, action: nil)
  private let karabiner = NSButton(title: "Set Up Karabiner…", target: nil, action: nil)
  private lazy var omarchyNote = note()
  private let scrolling: [(ScrollReversal, NSButton)] = [
    (.wheel, NSButton(checkboxWithTitle: "Reverse mouse wheel in Omarchy", target: nil, action: nil)),
    (.trackpad, NSButton(
      checkboxWithTitle: "Reverse trackpad and Magic Mouse in Omarchy", target: nil, action: nil)),
  ]
  private let access = NSButton(title: "Allow Accessibility on This Mac…", target: nil, action: nil)

  init(_ app: Controller) {
    self.app = app
    super.init(.keyboard)
  }
  required init?(coder: NSCoder) { nil }

  override func loadView() {
    super.loadView()
    func bind(_ control: NSControl, _ action: Selector) {
      control.target = self
      control.action = action
    }
    bind(switching, #selector(selectSwitchShortcut))
    switching.addItems(withTitles: ViewerShortcut.Choice.allCases.map(\.title))
    switching.setAccessibilityLabel("Switch to and from Remote Desktop")
    let switchRow = NSStackView(views: [NSTextField(labelWithString: "Switch to and from Remote Desktop:"), switching])
    content.addArrangedSubview(switchRow)
    content.addArrangedSubview(switchingNote)
    bind(shortcuts, #selector(toggleShortcuts))
    bind(swipes, #selector(selectSwipes))
    bind(passthrough, #selector(togglePassthrough))
    bind(karabiner, #selector(setUpKarabiner))
    bind(access, #selector(allowAccess))
    swipes.addItems(withTitles: SwipeMode.allCases.map(\.rawValue))
    swipes.setAccessibilityLabel("Send Swipes to Remote Mac")
    let row = NSStackView(views: [NSTextField(labelWithString: "Send Swipes to Remote Mac:"), swipes])
    let heading = NSTextField(labelWithString: "Shared Mac uses:")
    for item in [shortcuts, row, heading] as [NSView] { content.addArrangedSubview(item) }
    for (_, button) in bindings {
      bind(button, #selector(toggleBinding(_:)))
      content.addArrangedSubview(button)
    }
    content.addArrangedSubview(macNote)
    let divider = NSBox()
    divider.boxType = .separator
    content.addArrangedSubview(divider)
    divider.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
    for item in [passthrough, karabiner, omarchyNote] { content.addArrangedSubview(item) }
    for (_, button) in scrolling {
      bind(button, #selector(toggleScrolling(_:)))
      content.addArrangedSubview(button)
    }
    content.addArrangedSubview(access)
  }

  override func refresh() {
    let defaults = UserDefaults.standard
    let main = app.role == .main
    let secondary = app.role == .secondary
    switching.selectItem(at: ViewerShortcut.Choice.selected(in: defaults).rawValue)
    switchingNote.stringValue = app.viewerShortcut.unavailable
      ? "This shortcut is unavailable. Choose another combination."
      : "While connected, switch between the viewer and your last local app."
    let mode = SwipeMode.selected(in: defaults)
    shortcuts.state = defaults.forwardSystemShortcuts ? .on : .off
    swipes.selectItem(withTitle: mode.rawValue)
    for (binding, button) in bindings {
      button.state = defaults.bool(forKey: binding.rawValue) ? .on : .off
      button.isEnabled = main
    }
    shortcuts.isEnabled = main
    swipes.isEnabled = main
    macNote.stringValue = main
      ? "Match the shortcuts chosen in the shared Mac’s Keyboard settings."
      : "Set these on the viewing Mac."
    passthrough.state = defaults.omarchyPassthrough ? .on : .off
    passthrough.isEnabled = secondary
    karabiner.isHidden = !(secondary && defaults.omarchyPassthrough && Karabiner.available
      && !Karabiner.configured)
    omarchyNote.stringValue = secondary
      ? "Send keys to Omarchy while its desktop is focused. Press ⌃⌥Esc to use Mac shortcuts."
      : "Available on a Secondary Mac connected to Omarchy."
    for (reversal, button) in scrolling {
      button.state = defaults.bool(forKey: reversal.rawValue) ? .on : .off
      button.isEnabled = secondary
    }
    let needsAccess = main && (defaults.forwardSystemShortcuts || mode != .never)
      || secondary && defaults.omarchyPassthrough
    access.isHidden = !needsAccess || AXIsProcessTrusted()
  }

  private func changed() {
    app.viewer?.updateShortcuts()
    app.settings?.refresh()
  }
  @objc private func selectSwitchShortcut() {
    UserDefaults.standard.set(switching.indexOfSelectedItem, forKey: ViewerShortcut.Choice.preference)
    app.updateViewerShortcut()
    refresh()
  }
  @objc private func toggleShortcuts() {
    UserDefaults.standard.forwardSystemShortcuts = shortcuts.state == .on
    changed()
  }
  @objc private func selectSwipes() {
    SwipeMode.allCases[swipes.indexOfSelectedItem].save(in: .standard)
    changed()
  }
  @objc private func toggleBinding(_ sender: NSButton) {
    guard let binding = bindings.first(where: { $0.1 === sender })?.0 else { return }
    UserDefaults.standard.set(sender.state == .on, forKey: binding.rawValue)
  }
  @objc private func toggleScrolling(_ sender: NSButton) {
    guard let reversal = scrolling.first(where: { $0.1 === sender })?.0 else { return }
    UserDefaults.standard.set(sender.state == .on, forKey: reversal.rawValue)
  }
  @objc private func togglePassthrough() {
    UserDefaults.standard.omarchyPassthrough = passthrough.state == .on
    changed()
  }
  @objc private func setUpKarabiner() {
    app.setupKarabiner()
    changed()
  }
  @objc private func allowAccess() {
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
  }
}
