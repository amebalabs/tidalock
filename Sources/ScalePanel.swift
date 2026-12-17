import AppKit

extension Controller: NSMenuItemValidation {
  var canScale: Bool {
    role == .secondary && !blocked && !choosing && viewer == nil
      && (idle || host?.session.nativeDisplay == false)
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    item.action != #selector(showScalePanel) || canScale
  }

  @objc func showScalePanel() {
    guard canScale else { return }
    scalePanel.show()
  }
}

final class ScalePanel {
  private let panel = NSPanel(
    contentRect: NSRect(x: 0, y: 0, width: 526, height: 166),
    styleMask: [.titled, .closable], backing: .buffered, defer: true)
  private let detail = NSTextField(labelWithString: "")
  private lazy var picker = ScalePicker(selected: .standard) { [weak self] in self?.choose($0) }

  init() {
    panel.title = "Virtual Display Scaling"
    panel.isReleasedWhenClosed = false
    panel.isRestorable = false
    detail.textColor = .secondaryLabelColor
    detail.font = .systemFont(ofSize: 12)
    let stack = NSStackView(views: [picker, detail])
    stack.orientation = .vertical
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    let content = panel.contentView!
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
    ])
  }

  func show() {
    let host = Controller.shared.host
    update(host.flatMap { VirtualScale.current($0.display) } ?? .preference(), live: host != nil)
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

  func applied(_ scale: VirtualScale, display: CGDirectDisplayID, fallback: Bool) {
    guard panel.isVisible else { return }
    update(scale, live: true)
    position(on: display)
    if fallback {
      detail.stringValue = "That size was unavailable. Restored Default (2560 × 1440)."
    }
  }

  private func update(_ scale: VirtualScale, live: Bool) {
    picker.selected = scale
    detail.stringValue =
      "Looks like \(scale.width) × \(scale.height)"
      + (live ? "  ·  Tidalock 5K" : "  ·  Applies next time you share Tidalock 5K")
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
      UserDefaults.standard.set(scale.width, forKey: VirtualScale.key)
      update(scale, live: false)
    }
  }
}
