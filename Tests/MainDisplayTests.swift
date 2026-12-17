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
  var ids: [CGDirectDisplayID] = [1, 2, 3]
  func apply(
    _ enabled: Bool, _ current: CGDirectDisplayID, succeeds: Bool = true, changed: Bool = false
  ) -> Bool {
    setting.update(
      enabled: enabled, virtual: 2, current: current, topologyChanged: changed, active: { ids }
    ) {
      requests.append($0)
      return succeeds
    }
  }
  precondition(apply(false, 1) && apply(false, 2) && requests.isEmpty)
  precondition(!apply(true, 1, succeeds: false))
  precondition(apply(false, 1) && requests == [2])
  precondition(apply(true, 1) && apply(true, 2))
  precondition(!apply(false, 2, succeeds: false))
  precondition(apply(false, 2) && requests == [2, 2, 1, 1])
  precondition(apply(true, 1) && apply(false, 3) && requests.last == 2)
  precondition(apply(true, 3) && apply(false, 2) && requests.last == 3)
  // A rejected hotplug transaction must leave the previous display
  // available for restoration after a subsequent successful attempt.
  precondition(!apply(true, 1, succeeds: false))
  precondition(apply(true, 1) && apply(false, 2) && requests.last == 1)
  requests.removeAll()
  precondition(apply(true, 1))
  precondition(apply(true, 3) && apply(true, 3) && requests == [2])
  precondition(apply(false, 3) && apply(true, 3) && requests == [2, 2])
  precondition(!apply(true, 1, succeeds: false, changed: true))
  precondition(apply(true, 1) && requests == [2, 2, 2, 2])

  // A detached monitor is replaced by the first available alternative.
  ids = [2, 3]
  precondition(apply(false, 2) && requests.last == 3)
  precondition(apply(true, 3))
  func restore(_ succeeds: Bool) -> Bool {
    setting.restore(virtual: 2, current: 2, active: { ids }) {
      requests.append($0)
      return succeeds
    }
  }
  precondition(!restore(false) && requests.last == 3)
  let attempts = requests.count
  ids = [2]
  precondition(restore(false) && requests.count == attempts)
  ids = [1, 2, 3]
  precondition(restore(true) && requests.last == 3)
  requests.removeAll()
  precondition(apply(true, 1))
  setting.observe(virtual: 2, current: 3)
  precondition(!setting.wantsMain && apply(true, 3, changed: true) && requests == [2])
  precondition(apply(false, 3) && setting.wantsMain)
  precondition(!apply(true, 1, succeeds: false))
  precondition(apply(true, 2) && restore(true) && requests.last == 1)
  // Original primary disappears, another is promoted, then the first
  // returns before sharing ends.
  precondition(apply(true, 1))
  ids = [2, 3]
  precondition(apply(true, 3, changed: true))
  ids = [1, 2, 3]
  precondition(apply(true, 2, changed: true) && restore(true) && requests.last == 1)
  print("PASS main display selection, offsets, restoration, hotplug, manual override and clamshell")
}
