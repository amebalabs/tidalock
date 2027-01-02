import Foundation

func testConnectionInspector() {
  for bits in 0..<16 {
    let result = DisconnectLock.shouldLock(enabled: bits & 1 != 0, delivered: bits & 2 != 0,
      active: bits & 4 != 0, ownsConsole: bits & 8 != 0)
    precondition(result == (bits == 15))
  }
  let mailbox = CaptureMailbox<Int>(limited: true)
  precondition(mailbox.offer(1, damage: .full) && mailbox.take() != nil && !mailbox.sharedFrame)
  precondition(mailbox.beginTransmission() && mailbox.sharedFrame && !mailbox.readyForInput)
  _ = try! mailbox.acknowledge()
  mailbox.resetCapture()
  mailbox.stop()
  precondition(mailbox.sharedFrame && !mailbox.readyForInput)
  let interrupted = CaptureMailbox<Int>(limited: true)
  precondition(interrupted.beginTransmission())
  interrupted.stop()
  precondition(interrupted.sharedFrame && !interrupted.readyForInput && !interrupted.beginTransmission())
  print("PASS opt-in disconnect lock covers a lost first ACK and requires an active console owner")
  let decoded = FrameRate("Test decode"), presented = FrameRate("Test presentation")
  func sample(_ time: Double, width: Int = 1280, role: ConnectionStats.Role = .viewer,
              tiled: Bool = true) -> ConnectionStats {
    ConnectionStats(role: role, width: width, height: 800, localRefresh: 60,
      control: false, tiled: tiled, video: decoded.totals, feedback: presented.totals,
      tcpMilliseconds: 3, time: time)
  }
  let initial = sample(1)
  decoded.mark(at: 1.1, size: 100_000, started: 1.099)
  decoded.mark(at: 1.2, size: 150_000, started: 1.197)
  decoded.mark(at: 1.9, size: 250_000, started: 1.898)
  presented.mark(at: 1.11, started: 1.1, sequence: 0)
  presented.mark(at: 1.8, started: 1.1, sequence: 0)  // Window redraw, not a new frame.
  presented.mark(at: 1.91, started: 1.9, sequence: 2)
  let current = sample(2)
  let rows = Dictionary(uniqueKeysWithValues: current.rows(since: initial))
  precondition(rows["Video payload"] == "4.0 Mbps" && rows["Decoded"] == "3 fps")
  precondition(rows["Presented"] == "2 fps" && rows["Skipped locally (session)"] == "1")
  precondition(rows["TCP round trip"] == "3 ms" && rows["Decode stage"] == "2.00 ms")
  precondition(rows["Decode to presentation"] == "10.00 ms")
  let quiet = Dictionary(uniqueKeysWithValues: sample(3).rows(since: current))
  precondition(quiet["Presented"] == "0 fps" && quiet["Decode to presentation"] == "—")
  let resized = Dictionary(uniqueKeysWithValues: sample(3, width: 1920).rows(since: current))
  precondition(resized["Decoded"] == "—" && resized["Stream"] == "1920 × 800")
  let legacy = Dictionary(uniqueKeysWithValues: sample(4, role: .host, tiled: false).rows(since: nil))
  precondition(legacy["Capture to decode ACK"] == nil && legacy["Presented"] == nil)
  print("PASS connection metrics, idle intervals, cached redraws, skipped frames and legacy sharing")
}

func testViewerResolution() {
  func mode(_ w: Int, _ h: Int, _ hz: Int = 60) -> Data? {
    ViewerResolution.mode(points: CGSize(width: w, height: h), scale: 2, hz: hz)
  }
  let display = mode(2560, 1440, 144)!
  precondition(display == Data("MODE".utf8) + Data([20, 0, 11, 64, 2, 120]))
  let fast = ViewerResolution.mode(points: CGSize(width: 2560, height: 1440), scale: 2, hz: 120,
                                   policy: .singleScale)!
  precondition(fast == Data("MODE".utf8) + Data([10, 0, 5, 160, 1, 120]))
  precondition(!ViewerResolution.Policy.choices(mac: true).contains(.singleScale))
  precondition(ViewerResolution.Policy.choices(mac: false).contains(.singleScale))
  precondition(mode(159, 200) == nil && mode(200, 0) == nil)
  precondition(mode(12_288, 6144, 0) == Data("MODE".utf8) + Data([32, 0, 16, 0, 2, 60]))
  let square = mode(4096, 4096)!
  precondition(Int(square[4]) * 256 + Int(square[5]) == 5792)
  let window = mode(746, 486)!
  var state = ViewerResolution(display)
  precondition(state.request(display, at: 0) == nil)
  state.policy = .window
  precondition(state.request(square, at: 1) == nil)
  precondition(state.request(window, at: 1.3) == nil)
  precondition(state.request(window, at: 1.6) == nil)
  precondition(state.request(nil, at: 1.7) == nil)
  precondition(state.request(window, at: 2) == nil)
  precondition(state.request(window, at: 2.4) == window)
  precondition(state.request(window, at: 3) == nil)
  precondition(state.request(display, at: 4) == nil)
  state.policy = .fixed
  precondition(state.request(display, at: 5) == nil)
  state.policy = .display
  precondition(state.request(display, at: 6) == nil)
  precondition(state.request(display, at: 6.5) == display)
  state.policy = .singleScale
  precondition(state.request(fast, at: 7) == nil && state.request(fast, at: 7.5) == fast)
  state.policy = .display
  precondition(state.request(display, at: 8) == nil && state.request(display, at: 8.5) == display)
  print("PASS adaptive resolution limits, 1×, resize coalescing, cancellation and fixed mode")
}
