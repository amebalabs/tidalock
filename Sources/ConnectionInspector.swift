import AppKit

// The controller owns this panel for at most one session. It samples from
// the existing UI timer, never from the capture, input or rendering queues.
final class ConnectionInspector {
  private let panel = NSPanel(contentRect: .zero,
    styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
    backing: .buffered, defer: false)
  private weak var viewer: Viewer?
  private let values: [NSTextField]
  private let copyButton = NSButton(title: "Copy Report", target: nil, action: nil)
  private var previous: ConnectionStats
  private(set) var report = ""
  var visible: Bool { panel.isVisible }

  init(_ initial: ConnectionStats, viewer: Viewer?) {
    previous = initial
    self.viewer = viewer
    let rows = initial.rows(since: nil)
    values = rows.map { _ in NSTextField(labelWithString: "") }
    panel.title = "Connection Inspector"
    panel.isReleasedWhenClosed = false
    panel.isFloatingPanel = true
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 12
    let grid = NSGridView(views: zip(rows, values).map { row, field -> [NSView] in
      let name = NSTextField(labelWithString: row.0)
      name.textColor = .secondaryLabelColor
      name.font = .systemFont(ofSize: 12)
      field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
      field.alignment = .right
      field.setAccessibilityLabel(row.0)
      return [name, field]
    })
    grid.rowSpacing = 7
    grid.columnSpacing = 16
    grid.column(at: 1).xPlacement = .fill
    grid.rowAlignment = .firstBaseline
    stack.addArrangedSubview(grid)
    func note(_ text: String) {
      let label = NSTextField(wrappingLabelWithString: text)
      label.textColor = .secondaryLabelColor
      label.font = .systemFont(ofSize: 11)
      stack.addArrangedSubview(label)
      label.widthAnchor.constraint(equalToConstant: 310).isActive = true
    }
    note("Still desktops can show 0 fps. TCP round trip measures the connection, not input lag.")
    if let policy = viewer?.resolution?.policy {
      let modes = NSPopUpButton(frame: .zero, pullsDown: false)
      let mac = viewer?.surface.session?.liveMac == true
      for choice in ViewerResolution.Policy.choices(mac: mac) {
        modes.addItem(withTitle: choice.title)
        modes.lastItem?.tag = choice.rawValue
      }
      modes.selectItem(withTag: policy.rawValue)
      let title = mac ? "Stream resolution" : "Omarchy resolution"
      modes.setAccessibilityLabel(title)
      modes.target = self
      modes.action = #selector(selectResolution(_:))
      stack.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: title + ":"), modes]))
      note(mac ? "Only the picture changes size. The other Mac’s workspace stays in place."
        : "1× keeps the workspace size with less detail and less work per frame. Physical monitors keep their own resolution.")
    }
    if let presenter = viewer?.surface.presenter {
      let button = NSButton(checkboxWithTitle: "Reduce Display Latency", target: self,
                            action: #selector(changeDisplaySync(_:)))
      button.state = presenter.layer.displaySyncEnabled ? .off : .on
      stack.addArrangedSubview(button)
      note("Turns off display sync for this session. Motion may look uneven or tear. Metal can present more frames than the screen shows.")
    }
    copyButton.target = self
    copyButton.action = #selector(copyReport)
    stack.addArrangedSubview(copyButton)
    guard let content = panel.contentView else { return }
    stack.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      grid.widthAnchor.constraint(equalToConstant: 310),
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
      stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
      stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
    ])
    display(rows)
    panel.setContentSize(content.fittingSize)
    panel.center()
  }

  func show(_ sample: ConnectionStats) {
    if !visible {
      previous = sample
      display(sample.rows(since: nil))
      if let screen = viewer?.win.screen {
        let area = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - panel.frame.width, y: area.maxY))
      }
    }
    panel.orderFrontRegardless()
  }

  func close() { panel.close() }

  func refresh(_ sample: ConnectionStats) {
    display(sample.rows(since: previous))
    previous = sample
  }

  func due(at time: TimeInterval) -> Bool { visible && time - previous.time >= 1 }

  private func display(_ rows: [(String, String)]) {
    for (field, row) in zip(values, rows) where field.stringValue != row.1 { field.stringValue = row.1 }
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
    report = (["Tidalock \(version)"] + rows.map { "\($0.0): \($0.1)" }).joined(separator: "\n")
    if let presenter = viewer?.surface.presenter {
      report += "\nDisplay sync: " + (presenter.layer.displaySyncEnabled ? "On" : "Off")
    }
  }

  @objc private func changeDisplaySync(_ sender: NSButton) {
    guard let viewer, let presenter = viewer.surface.presenter else { return }
    presenter.layer.displaySyncEnabled = sender.state != .on
    // Restart the interval rather than mix timings from both presentation modes.
    if let sample = viewer.statistics(at: FrameRate.time) {
      previous = sample
      display(sample.rows(since: nil))
    }
  }

  @objc private func selectResolution(_ sender: NSPopUpButton) {
    guard let tag = sender.selectedItem?.tag, let policy = ViewerResolution.Policy(rawValue: tag) else { return }
    viewer?.setResolution(policy)
  }

  func copy(to board: NSPasteboard) {
    // A local diagnostic copy must not be forwarded by Share Clipboard.
    board.prepareForNewContents(with: .currentHostOnly)
    board.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
    board.setString(report, forType: .string)
  }

  @objc private func copyReport() { copy(to: .general) }
}

extension Controller {
  private func connectionStats(at now: TimeInterval) -> ConnectionStats? {
    guard !waiting, !sleeping, !sessionInactive else { return nil }
    return viewer?.statistics(at: now) ?? host?.statistics(at: now)
  }

  @objc func showInspector() {
    guard let stats = connectionStats(at: FrameRate.time) else { return }
    if inspector == nil { inspector = ConnectionInspector(stats, viewer: viewer) }
    inspector?.show(stats)
  }

  func refreshInspector() {
    guard let inspector, inspector.visible else { return }
    let now = FrameRate.time
    guard inspector.due(at: now) else { return }
    if let stats = connectionStats(at: now) { inspector.refresh(stats) }
    else { inspector.close() }
  }
}
