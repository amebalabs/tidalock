import AppKit

final class ScalePicker: NSView {
  private let onSelect: (VirtualScale) -> Void
  private var extent: DesktopExtent?
  var selected: VirtualScale {
    didSet {
      for case let button as ScaleButton in subviews {
        button.state = button.scale == selected ? .on : .off
      }
    }
  }

  var isEnabled = true {
    didSet {
      alphaValue = isEnabled ? 1 : 0.4
      for case let button as ScaleButton in subviews { button.isEnabled = isEnabled }
    }
  }

  init(selected: VirtualScale, onSelect: @escaping (VirtualScale) -> Void) {
    self.selected = selected
    self.onSelect = onSelect
    super.init(frame: .zero)
    setAccessibilityElement(true)
    setAccessibilityRole(.radioGroup)
    setAccessibilityLabel("Virtual display scale")
  }
  func configure(for extent: DesktopExtent) {
    guard self.extent != extent else { return }
    self.extent = extent
    subviews.forEach { $0.removeFromSuperview() }
    for (index, scale) in extent.presets.enumerated() {
      let button = ScaleButton(scale, index: index)
      button.target = self
      button.action = #selector(choose(_:))
      button.state = scale == selected ? .on : .off
      button.isEnabled = isEnabled
      addSubview(button)
    }
    // The picker keeps its size when the presets change, so AppKit won't lay
    // out the replacement buttons on its own.
    needsLayout = true
    needsDisplay = true
  }
  required init?(coder: NSCoder) { nil }

  @objc private func choose(_ button: ScaleButton) {
    selected = button.scale
    onSelect(selected)
  }

  override var intrinsicContentSize: NSSize { NSSize(width: 486, height: 108) }
  override func layout() {
    super.layout()
    let area = bounds.insetBy(dx: 5, dy: 8)
    guard !subviews.isEmpty else { return }
    let width = area.width / CGFloat(subviews.count)
    for (index, button) in subviews.enumerated() {
      button.frame = NSRect(
        x: area.minX + CGFloat(index) * width, y: area.midY - 44, width: width, height: 88)
    }
  }

  override func draw(_ dirtyRect: NSRect) {
    let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
    NSColor.labelColor.withAlphaComponent(0.025).setFill()
    box.fill()
    NSColor.labelColor.withAlphaComponent(0.065).setStroke()
    box.stroke()
    let step = (bounds.width - 10) / 5
    NSColor.separatorColor.setFill()
    let start = extent == .fourK ? step / 2 : -step / 2
    NSRect(x: bounds.midX + start, y: bounds.midY - 28, width: step * 1.5 - start, height: 0.5).fill()
  }
}

private final class ScaleButton: NSButton {
  let scale: VirtualScale
  private let size: CGFloat
  private let caption: String

  init(_ scale: VirtualScale, index: Int) {
    self.scale = scale
    size = [12, 10, 8.5, 6, 4.5][index]
    caption = scale == .standard ? "Default" : ["Larger Text", "", "", "", "More Space"][index]
    super.init(frame: .zero)
    setButtonType(.radio)
    isBordered = false
    let resolution = "\(scale.width) × \(scale.height)"
    title = caption.isEmpty ? resolution : "\(caption), \(resolution)"
    toolTip = "Looks like \(resolution)"
    cell?.setAccessibilityLabel(title)
  }
  required init?(coder: NSCoder) { nil }

  override func keyDown(with event: NSEvent) {
    let key = event.specialKey
    if key == .leftArrow || key == .rightArrow, let buttons = superview?.subviews,
      let index = buttons.firstIndex(of: self)
    {
      let next = index + (key == .leftArrow ? -1 : 1)
      if buttons.indices.contains(next), let button = buttons[next] as? ScaleButton {
        window?.makeFirstResponder(button)
        button.performClick(nil)
      }
      return
    }
    super.keyDown(with: event)
  }

  private var preview: NSRect { NSRect(x: round(bounds.midX) - 22, y: 12, width: 44, height: 44) }
  override var focusRingMaskBounds: NSRect { preview.insetBy(dx: -3, dy: -3) }
  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 8, yRadius: 8).fill()
  }

  override func draw(_ dirtyRect: NSRect) {
    let rect = preview
    let card = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -1)
    shadow.shadowBlurRadius = 3
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
    shadow.set()
    NSColor.textBackgroundColor.setFill()
    card.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    card.addClip()
    let bar = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: size * 1.8)
    NSColor.separatorColor.setFill()
    NSRect(x: bar.minX, y: bar.maxY, width: bar.width, height: 0.5).fill()
    for (index, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
      color.setFill()
      NSBezierPath(
        ovalIn: NSRect(
          x: bar.minX + size * (0.7 + CGFloat(index) * 1.6), y: bar.midY - size / 2,
          width: size, height: size)
      ).fill()
    }
    let text =
      "Here’s to the little things that make a big difference. A clearer view, more room to think."
    (text as NSString).draw(
      with: NSRect(x: rect.minX + size * 0.6, y: bar.maxY + size * 0.4, width: 48, height: 100),
      options: .usesLineFragmentOrigin,
      attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.labelColor])
    if isHighlighted {
      NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
      card.fill()
    }
    NSGraphicsContext.restoreGraphicsState()

    NSColor.separatorColor.setStroke()
    card.lineWidth = 0.5
    card.stroke()
    if state == .on {
      let ring = NSBezierPath(roundedRect: rect.insetBy(dx: -1, dy: -1), xRadius: 6, yRadius: 6)
      NSColor.controlAccentColor.setStroke()
      ring.lineWidth = 2
      ring.stroke()
    }
    let label = caption as NSString
    let font = NSFont.systemFont(ofSize: 11, weight: scale == .standard ? .semibold : .regular)
    let x = round(bounds.midX - label.size(withAttributes: [.font: font]).width / 2)
    label.draw(
      at: NSPoint(x: x, y: 65),
      withAttributes: [
        .font: font, .foregroundColor: NSColor.labelColor,
      ])
  }
}
