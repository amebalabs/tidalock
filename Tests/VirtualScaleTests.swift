import AppKit

func testVirtualScale() {
  let name = "TidalockTests.\(UUID().uuidString)"
  let defaults = UserDefaults(suiteName: name)!
  defer { defaults.removePersistentDomain(forName: name) }
  precondition(VirtualScale.preference(in: defaults) == .standard)
  defaults.set(9999, forKey: VirtualScale.key)
  precondition(VirtualScale.preference(in: defaults) == .standard)
  precondition(DesktopExtent.matches4K(points: CGSize(width: 1920, height: 1080), scale: 2))
  precondition(DesktopExtent.matches4K(points: CGSize(width: 3840, height: 2160), scale: 1))
  precondition(!DesktopExtent.matches4K(points: CGSize(width: 2560, height: 1440), scale: 2))
  precondition(!DesktopExtent.matches4K(points: CGSize(width: 1920, height: 1200), scale: 2))
  precondition(DesktopExtent.fiveK.presets.map(\.width) == [2048, 2560, 2880, 3200, 3840])
  precondition(DesktopExtent.fourK.presets.map(\.width) == [1920, 2048, 2560, 2880, 3200])
  precondition(VirtualScale.modeWidths == [2560, 1920, 2048, 2880, 3200, 3840])
  VirtualScale.larger.save(for: .fiveK, in: defaults)
  precondition(VirtualScale.preference(for: .fourK, in: defaults) == .retina)
  VirtualScale.standard.save(for: .fourK, in: defaults)
  precondition(VirtualScale.preference(in: defaults) == .larger)
  precondition(VirtualScale.preference(for: .fourK, in: defaults) == .standard)
  let unknown = VirtualScale.matching(width: 1920, height: 1080, pixelsWide: 1920, pixelsHigh: 1080)
  precondition(unknown == nil)
  precondition(VirtualScale.LiveMode.independent(unknown).shouldTryDefault(for: .maximum))
  precondition(!VirtualScale.LiveMode.independent(unknown).shouldTryDefault(for: .standard))
  precondition(!VirtualScale.liveMode(0).shouldTryDefault(for: .maximum))
  precondition(!VirtualScale.LiveMode.unavailable.shouldTryDefault(for: .maximum))
  precondition(VirtualScale.LiveMode.mirrored(nil).isMirrored)
  precondition(!VirtualScale.LiveMode.independent(unknown).isMirrored)
  for scale in VirtualScale.allCases {
    let mirrored = VirtualScale.LiveMode.mirrored(scale)
    precondition(mirrored.isMirrored && mirrored.scale == scale && !mirrored.shouldTryDefault(for: .maximum))
    precondition(!VirtualScale.LiveMode.independent(scale).shouldTryDefault(for: scale))
    let w = scale.width
    let h = scale.height
    for extent in [DesktopExtent.fourK, .fiveK] where extent.presets.contains(scale) {
      scale.save(for: extent, in: defaults)
      precondition(VirtualScale.preference(for: extent, in: defaults) == scale)
    }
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
  print("PASS 4K and 5K Retina workspaces, mode validation, preference fallback and pointer mapping")
}
