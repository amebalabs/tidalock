import AppKit

extension Controller {
  var canScale: Bool {
    role == .secondary && !blocked && !choosing && viewer == nil
      && (idle || host?.session.nativeDisplay == false)
  }

  @objc func showScalePanel() {
    guard canScale else { return }
    scalePanel.show()
  }
}

final class ScalePanel {
  private let panel = NSPanel(
    contentRect: NSRect(x: 0, y: 0, width: 526, height: 244),
    styleMask: [.titled, .closable], backing: .buffered, defer: true)
  private let detail = NSTextField(labelWithString: "")
  private let primary = NSButton(
    checkboxWithTitle: "Use Tidalock as main display", target: nil, action: nil)
  private let hint = NSTextField(labelWithString: "")
  private var extent: DesktopExtent {
    Controller.shared.host?.session.virtualExtent ?? VirtualScale.lastExtent
  }
  private lazy var picker = ScalePicker(selected: .standard) { [weak self] in self?.choose($0) }

  init() {
    panel.title = "Virtual Display Settings"
    panel.isReleasedWhenClosed = false
    panel.isRestorable = false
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
    let stack = NSStackView(views: [picker, detail, separator, option])
    stack.setCustomSpacing(15, after: detail)
    stack.setCustomSpacing(12, after: separator)
    stack.orientation = .vertical
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    let content = panel.contentView!
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      separator.widthAnchor.constraint(equalTo: picker.widthAnchor),
      option.widthAnchor.constraint(equalTo: picker.widthAnchor),
      stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
    ])
  }

  func show() {
    let host = Controller.shared.host
    update(host.flatMap { VirtualScale.current($0.display) } ?? .preference(for: extent), live: host != nil)
    NSApp.activate(ignoringOtherApps: true)
    position(on: host?.display)
    panel.makeKeyAndOrderFront(nil)
  }

  var isKeyWindow: Bool { panel.isKeyWindow }
  func close() { panel.close() }

  private func position(on display: CGDirectDisplayID?) {
    guard let display,
      let screen = NSScreen.screens.first(where: {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
          == display
      })
    else {
      panel.center()
      return
    }
    let frame = screen.visibleFrame
    panel.setFrameOrigin(
      NSPoint(
        x: frame.midX - panel.frame.width / 2,
        y: frame.midY - panel.frame.height / 2))
  }

  func mirrored(_ scale: VirtualScale) {
    update(scale, live: true)
    detail.stringValue = "Turn off display mirroring to change the workspace size."
  }

  func applied(_ scale: VirtualScale, display: CGDirectDisplayID, fallback: Bool) {
    guard panel.isVisible else { return }
    update(scale, live: true)
    position(on: display)
    if fallback {
      detail.stringValue = "That size was unavailable. Restored Default (2560 × 1440)."
    }
  }

  @objc private func toggleMainDisplay() {
    let app = Controller.shared
    guard app.canScale else { close(); return }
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
      close()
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
