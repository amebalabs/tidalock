import CryptoKit
import Foundation
import Metal

func testLiveMac() throws {
  let window = DesktopExtent.fittingMacWindow(CGSize(width: 1554, height: 875))!
  precondition(window.w == 1552 && window.h == 873)
  precondition(DesktopExtent.fittingMacWindow(CGSize(width: 6400, height: 4500)) == .fiveK)
  let target = DesktopExtent.fiveK
  let smaller = target.limitedToBacking(4096)
  precondition(smaller.w == 4096 && smaller.h == 2304)
  precondition(target.limitedToBacking(5120) == .fiveK)
  precondition(smaller.limitedToBacking(5120) == smaller) // Keep Current
  var pinned = ViewerResolution(smaller.header)
  pinned.policy = .fixed
  precondition(pinned.request(target.header, at: 0) == nil)
  pinned.policy = .display
  precondition(pinned.request(target.header, at: 1) == nil)
  precondition(pinned.request(target.header, at: 2) == target.header)
  precondition(target.limitedToBacking(3840) == .fourK)
  precondition(DesktopExtent.fourK.limitedToBacking(5120) == .fourK)
  precondition(DesktopExtent.fiveK.limitedToBacking(6400) == .fiveK)
  precondition(DesktopExtent.fiveK.limitedToBacking(nil) == .fiveK)
  precondition(DesktopExtent.fittingMacWindow(.zero) == nil)
  for bytes: [UInt8] in [[0, 16, 0, 9], [15, 0, 8, 0], [24, 0, 13, 128]] {
    rejects { _ = try DesktopExtent(macHeader: Data("SIZE".utf8) + Data(bytes)) }
  }
  for enabled in [false, true] {
    var fds: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let one = Wire(fd: fds[0]), two = Wire(fd: fds[1])
    let a = Curve25519.KeyAgreement.PrivateKey(), b = Curve25519.KeyAgreement.PrivateKey()
    let done = DispatchSemaphore(value: 0)
    let gpu = MTLCreateSystemDefaultDevice() != nil
    DispatchQueue.global().async {
      defer { done.signal(); one.stop() }
      do {
        let host = try Session(one, identity: a, peer: b.publicKey.rawRepresentation, host: true,
          offerRate: 120, offer4K: true, offerLiveMac: true)
        precondition(host.liveMac == enabled && host.virtualExtent == .fourK)
        guard enabled && gpu else { return }
        for extent in [DesktopExtent.fourK, window, .fiveK] {
          if extent != .fourK {
            let request = try DesktopExtent(macHeader: host.receive(limit: 8))
            precondition(request == extent)
            try host.send(request.header)
          }
          try host.send(CursorShape.iBeam.packet)
          let encoder = try TileEncoder(pixelWidth: extent.w, pixelHeight: extent.h)
          let pixels = Data(repeating: 127, count: extent.bytes)
          try pixels.withUnsafeBytes { bytes in
            let packet = try encoder.encode(DSSImage(pixels: bytes.baseAddress, pitch: extent.pitch),
              previous: nil, damage: .full)
            try host.sendFrame(packet)
          }
          let ack = try host.receive(limit: 1)
          precondition(ack == Session.decoded)
        }
      } catch { fatalError("Live Mac host: \(error)") }
    }
    let viewer = try Session(two, identity: b, peer: a.publicKey.rawRepresentation, host: false,
      offerRate: 60, offer4K: true, offerLiveMac: enabled)
    precondition(viewer.liveMac == enabled && viewer.virtualExtent == .fourK)
    if enabled && gpu {
      let presenter = try Presenter { _, _ in }
      var acknowledgements = 0
      let events = InputQueue(send: { record in
        try viewer.send(record)
        acknowledgements += 1
        if acknowledgements == 1 { try viewer.send(window.header) }
        if acknowledgements == 2 { try viewer.send(DesktopExtent.fiveK.header) }
      }, onError: { fatalError("\($0)") })
      let receiver = VideoReceiver(session: viewer, presenter: presenter, events: events)
      var shapes = [CursorShape](), sizes = [DesktopExtent]()
      receiver.cursorChanged = { shapes.append($0) }
      do {
        try receiver.receive(adaptive: false, resized: { sizes.append($0) }, firstImage: {})
      } catch Fault.closed {}
      precondition(sizes == [.fourK, window, .fiveK] && shapes == [.iBeam, .iBeam, .iBeam])
      precondition(presenter.decodeRate.totals.count == 3 && presenter.screenshot()?.width == 5120)
    }
    precondition(done.wait(timeout: .now() + 10) == .success)
  }
  print("PASS Mac resize limits, authenticated feature negotiation and mixed peer fallback")
}
