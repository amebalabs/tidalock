import AppKit

extension Controller {
  var canScale: Bool { settingsState.displayReason == nil }
}

final class ScalePanel {
  // Update only when these change, so progress messages stay visible.
  private struct Shown: Equatable {
    let reason: String?
    let host: ObjectIdentifier?
    let extent: DesktopExtent
  }
  private var shown: Shown?
  let view: NSStackView
  private let detail = NSTextField(labelWithString: "")
  private let primary = NSButton(
    checkboxWithTitle: "Use Tidalock as main display", target: nil, action: nil)
  private let hint = NSTextField(labelWithString: "")
  private var extent: DesktopExtent {
    Controller.shared.host?.session.virtualExtent ?? VirtualScale.lastExtent
  }
  private lazy var picker = ScalePicker(selected: .standard) { [weak self] in self?.choose($0) }

  init() {
    view = NSStackView()
    detail.textColor = .secondaryLabelColor
    detail.font = .systemFont(ofSize: 12)
    primary.target = self
    primary.action = #selector(toggleMainDisplay)
    hint.font = .systemFont(ofSize: 12)
    let separator = NSBox()
    separator.boxType = .separator
    let option = NSStackView(views: [primary, hint])
    option.orientation = .vertical
    option.alignment = .leading
    option.spacing = 3
    for item in [picker, detail, separator, option] { view.addArrangedSubview(item) }
    view.setCustomSpacing(15, after: detail)
    view.setCustomSpacing(12, after: separator)
    view.orientation = .vertical
    view.spacing = 10
    NSLayoutConstraint.activate([
      separator.widthAnchor.constraint(equalTo: picker.widthAnchor),
      option.widthAnchor.constraint(equalTo: picker.widthAnchor),
    ])
  }

  func reload() {
    shown = nil
    refresh()
  }

  func refresh() {
    let app = Controller.shared
    let host = app.host
    let state = Shown(
      reason: app.settingsState.displayReason, host: host.map(ObjectIdentifier.init), extent: extent)
    guard state != shown else { return }
    shown = state
    update(host.flatMap { VirtualScale.current($0.display) } ?? .preference(for: extent), live: host != nil)
    picker.isEnabled = state.reason == nil
    primary.isEnabled = state.reason == nil
    if let reason = state.reason { detail.stringValue = reason }
  }

  func mirrored(_ scale: VirtualScale) {
    update(scale, live: true)
    detail.stringValue = "Turn off display mirroring to change the workspace size."
  }

  func applied(_ scale: VirtualScale, display: CGDirectDisplayID, fallback: Bool) {
    guard view.window?.isVisible == true else { return }
    refresh()
    update(scale, live: true)
    Controller.shared.settings?.displayChanged(display)
    if fallback {
      detail.stringValue = "That size was unavailable. Restored Default (2560 × 1440)."
    }
  }

  @objc private func toggleMainDisplay() {
    let app = Controller.shared
    guard app.canScale else { reload(); return }
    UserDefaults.standard.set(primary.state == .on, forKey: MainDisplay.key)
    if let host = app.host {
      hint.textColor = .secondaryLabelColor
      hint.stringValue = "Updating the display arrangement…"
      host.restartVirtualCapture()
    }
  }

  private func update(_ scale: VirtualScale, live: Bool) {
    primary.state = UserDefaults.standard.bool(forKey: MainDisplay.key) ? .on : .off
    let failed = Controller.shared.host?.mainDisplayFailed == true
    hint.textColor = failed ? .systemOrange : .secondaryLabelColor
    hint.stringValue = failed
      ? "macOS couldn’t switch displays. Check for mirroring and try again."
      : "While sharing, use the virtual screen as this Mac’s primary desktop."
    picker.configure(for: extent)
    picker.selected = scale
    detail.stringValue =
      "Looks like \(scale.width) × \(scale.height)"
      + "  ·  \(extent.streamName) stream"
      + (scale.width * 2 == extent.w ? "  ·  Native 2×" : "")
      + (live ? "" : "  ·  Next connection")
  }

  private func choose(_ scale: VirtualScale) {
    let app = Controller.shared
    guard app.canScale else {
      reload()
      return
    }
    if let host = app.host {
      detail.stringValue = "Switching to \(scale.width) × \(scale.height)…"
      host.selectScale(scale)
    } else {
      scale.save(for: extent)
      update(scale, live: false)
    }
  }
}
