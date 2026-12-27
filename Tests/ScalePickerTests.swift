import AppKit

func testScalePicker() {
  let picker = ScalePicker(selected: .standard) { _ in }
  let panel = NSPanel(
    contentRect: NSRect(origin: .zero, size: picker.intrinsicContentSize),
    styleMask: [.titled, .closable], backing: .buffered, defer: true)
  panel.isReleasedWhenClosed = false
  panel.contentView = picker
  // The settings panel is reused when a viewer with another stream size connects.
  for extent in [DesktopExtent.fiveK, .fourK, .fiveK] {
    picker.configure(for: extent)
    panel.layoutIfNeeded()
    precondition(picker.subviews.count == extent.presets.count)
    var edge = picker.bounds.minX
    for button in picker.subviews {
      precondition(button.frame.width > 0 && button.frame.height > 0)
      precondition(picker.bounds.contains(button.frame))
      precondition(button.frame.minX >= edge)
      edge = button.frame.maxX - 0.01
    }
  }
  print("PASS scale picker layout across stream size changes")
}
