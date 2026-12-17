import CoreGraphics
import Foundation

func testMainDisplay() {
  let origins: [CGDirectDisplayID: CGPoint] = [
    1: .zero, 2: CGPoint(x: -2048, y: 36), 3: CGPoint(x: 0, y: -900),
  ]
  let layout = MainDisplay.translated(origins, main: 2)!
  precondition(layout[2] == .zero)
  precondition(layout[1] == CGPoint(x: 2048, y: -36))
  precondition(layout[3] == CGPoint(x: 2048, y: -936))
  precondition(MainDisplay.translated(layout, main: 1) == origins)
  precondition(MainDisplay.translated(layout, main: 4) == nil)

  var setting = MainDisplay()
  var requests: [CGDirectDisplayID] = []
  func apply(_ enabled: Bool, _ current: CGDirectDisplayID, succeeds: Bool = true) -> Bool {
    setting.update(enabled: enabled, virtual: 2, current: current) {
      requests.append($0)
      return succeeds
    }
  }
  precondition(apply(false, 1) && apply(false, 2) && requests.isEmpty)
  precondition(!apply(true, 1, succeeds: false))
  precondition(apply(false, 2) && requests == [2])
  precondition(apply(true, 1) && apply(true, 2))
  precondition(!apply(false, 2, succeeds: false))
  precondition(apply(false, 2) && requests == [2, 2, 1, 1])
  precondition(apply(true, 1) && apply(false, 3) && requests.last == 2)
  precondition(apply(true, 3) && apply(false, 2) && requests.last == 3)
  // A rejected hotplug transaction must leave the previous display
  // available for restoration after a subsequent successful attempt.
  precondition(!apply(true, 1, succeeds: false))
  precondition(apply(true, 1) && apply(false, 2) && requests.last == 1)
  print("PASS main display selection, layout offsets, restoration, failure and manual override")
}
