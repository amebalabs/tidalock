import AppKit

// What the menu bar icon shows. Cases run from most to least important, and
// the first one that applies wins.
enum StatusIcon: CaseIterable {
  case attention, microphone, transferring, sharing, keyboardReleased, controlling, viewing, connecting, paused, idle

  struct State {
    var attention = false
    var microphone = false
    var transferring = false
    var sharing = false
    var keyboardReleased = false
    // Nil without a viewer. Otherwise whether it can control the other computer.
    var viewer: Bool?
    var connecting = false
    var paused = false
  }

  init(_ state: State) {
    if state.attention { self = .attention }
    else if state.microphone { self = .microphone }
    else if state.transferring { self = .transferring }
    else if state.sharing { self = .sharing }
    else if state.viewer != nil, state.keyboardReleased { self = .keyboardReleased }
    else if let control = state.viewer { self = control ? .controlling : .viewing }
    else if state.connecting { self = .connecting }
    else if state.paused { self = .paused }
    else { self = .idle }
  }

  var symbol: String {
    switch self {
    case .attention: return "exclamationmark.triangle"
    case .microphone: return "mic.fill"
    case .transferring: return "arrow.up.arrow.down.circle"
    case .sharing: return "rectangle.on.rectangle.fill"
    case .keyboardReleased: return "keyboard"
    case .controlling: return "rectangle.inset.filled.and.cursorarrow"
    case .viewing: return "eye"
    case .connecting, .idle: return "rectangle.on.rectangle"
    case .paused: return "pause.rectangle"
    }
  }

  // The icon has no title, so the tooltip and VoiceOver say what it means.
  func label(_ peer: String?) -> String {
    let peer = peer ?? "the other computer"
    switch self {
    case .attention: return "Tidalock · Needs attention"
    case .microphone: return "Tidalock · Sending microphone to \(peer)"
    case .transferring: return "Tidalock · Transferring files with \(peer)"
    case .sharing: return "Tidalock · Sharing screen with \(peer)"
    case .keyboardReleased: return "Tidalock · Keyboard released to this Mac"
    case .controlling: return "Tidalock · Controlling \(peer)"
    case .viewing: return "Tidalock · Viewing \(peer)"
    case .connecting: return "Tidalock · Connecting"
    case .paused: return "Tidalock · Paused"
    case .idle: return "Tidalock · Not connected"
    }
  }
}
