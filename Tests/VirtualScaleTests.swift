import AppKit

func testVirtualScale() {
  let name = "TidalockTests.\(UUID().uuidString)"
  let defaults = UserDefaults(suiteName: name)!
  defer { defaults.removePersistentDomain(forName: name) }
  precondition(VirtualScale.preference(in: defaults) == .standard)
  defaults.set(9999, forKey: VirtualScale.key)
  precondition(VirtualScale.preference(in: defaults) == .standard)
  precondition(VirtualScale.allCases.map(\.width) == [2048, 2560, 2880, 3200, 3840])
  precondition(VirtualScale.modeWidths == [2560, 2048, 2880, 3200, 3840])
  for scale in VirtualScale.allCases {
    let w = scale.width
    let h = scale.height
    defaults.set(w, forKey: VirtualScale.key)
    precondition(VirtualScale.preference(in: defaults) == scale)
    precondition(w * 9 == h * 16)
    precondition(
      VirtualScale.matching(
        width: w, height: h, pixelsWide: w * 2,
        pixelsHigh: h * 2) == scale)
    precondition(
      VirtualScale.matching(
        width: w, height: h, pixelsWide: w,
        pixelsHigh: h) == nil)
    precondition(
      VirtualScale.matching(
        width: w, height: h + 1, pixelsWide: w * 2,
        pixelsHigh: h * 2 + 2) == nil)
    let bounds = CGRect(x: -w, y: 0, width: w, height: h)
    let click = Input(kind: .down, x: 0.75, y: 0.5).event(in: bounds)!
    precondition(click.location == CGPoint(x: -w / 4, y: h / 2))
    precondition(!scale.apply(to: 0))
    var transition = ScaleTransition(scale)
    var requests = 0
    precondition(
      !transition.ready(current: nil) {
        requests += 1
        return false
      })
    precondition(
      !transition.ready(current: nil) {
        requests += 1
        return true
      })
    precondition(!transition.ready(current: nil) { fatalError("Mode change already in flight") })
    precondition(transition.ready(current: scale) { fatalError("Already applied") })
    precondition(requests == 2)
  }
  print("PASS five Retina workspaces, mode validation, preference fallback and pointer mapping")
}
