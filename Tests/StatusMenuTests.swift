import AppKit

private final class DesktopTarget: NSObject {
  var selected: Int?
  @objc func selectDesktop(_ item: NSMenuItem) { selected = item.tag }
}

func testStatusMenu() {
  let target = DesktopTarget()
  let action = #selector(DesktopTarget.selectDesktop(_:))
  for current in [nil] + DesktopMode.allCases.map(Optional.some) {
    for pending in [false, true] {
      for configuring in [false, true] {
        let menu = NSMenu()
        menu.separate()
        let choices = menu.desktopChoices(current: current, pending: pending, configuring: configuring,
                                          target: target, action: action)
        choices.update()
        if current == nil {
          precondition(choices === menu && menu.items.first?.title == "Control Omarchy")
        } else {
          precondition(menu.items.count == 1 && menu.items[0].title == "Switch Desktop")
          precondition(menu.items[0].submenu === choices)
        }
        let items = choices.items.filter { $0.tag != 0 }
        precondition(items.map(\.tag) == [3, 4, 1, 2])
        for item in items {
          let checked = current?.rawValue == item.tag
          let enabled = !pending && !checked && !(configuring && item.tag <= 2)
          precondition(item.state == (checked ? .on : .off) && item.isEnabled == enabled)
          precondition(item.action == (enabled ? action : nil))
          if enabled {
            target.selected = nil
            choices.performActionForItem(at: choices.index(of: item))
            precondition(target.selected == item.tag)
          }
        }
        choices.separate()
        choices.separate()
        precondition(choices.items.last!.isSeparatorItem && !choices.items.dropLast().last!.isSeparatorItem)
      }
    }
  }
  print("PASS desktop menu placement, mode checks, command routing, pending and permission states")
}
