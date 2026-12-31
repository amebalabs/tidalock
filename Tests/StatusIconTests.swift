import AppKit

func testStatusIcon() {
  for icon in StatusIcon.allCases {
    precondition(
      NSImage(systemSymbolName: icon.symbol, accessibilityDescription: nil) != nil,
      "Missing symbol \(icon.symbol)")
  }
  // Clear the winning state each time to reach the next one down.
  var state = StatusIcon.State(
    attention: true, microphone: true, transferring: true, sharing: true, keyboardReleased: true, viewer: true,
    connecting: true, paused: true)
  precondition(StatusIcon(state) == .attention)
  state.attention = false
  precondition(StatusIcon(state) == .microphone)
  state.microphone = false
  precondition(StatusIcon(state) == .transferring)
  state.transferring = false
  precondition(StatusIcon(state) == .sharing)
  state.sharing = false
  precondition(StatusIcon(state) == .keyboardReleased)
  state.keyboardReleased = false
  precondition(StatusIcon(state) == .controlling)
  state.viewer = false
  precondition(StatusIcon(state) == .viewing)
  state.viewer = nil
  precondition(StatusIcon(state) == .connecting)
  state.connecting = false
  precondition(StatusIcon(state) == .paused)
  state.paused = false
  precondition(StatusIcon(state) == .idle)
  precondition(StatusIcon.microphone.label("Omarchy").contains("Omarchy"))
  print("PASS menu bar icons exist and the most important state wins")
}
