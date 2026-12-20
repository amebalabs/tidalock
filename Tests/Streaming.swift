import CoreGraphics
import CryptoKit
import Foundation

func streamingTests() throws {
  for (w, h) in [(130, 65), (2940, 1912), (3024, 1964), (6016, 3384), (8192, 320)] {
    let header = Data("SIZE".utf8) + Data([UInt8(w >> 8), UInt8(w & 255), UInt8(h >> 8), UInt8(h & 255)])
    let extent = try DesktopExtent(header: header)
    let stride = max(40, (w + 127) / 128)
    var packet = Data(count: 4)
    for row in 0..<extent.rows {
      for col in 0..<((w + 127) / 128) {
        let id = row * stride + col
        packet.append(contentsOf: [UInt8(id & 255), UInt8(id >> 8), 255, 255, 0, 0,
          UInt8(min(128, w - col * 128)), UInt8(min(64, h - row * 64)), 10, 20, 30, 255])
      }
    }
    let slots = (0..<2).map { _ in
      UnsafeMutableRawBufferPointer.allocate(byteCount: extent.bytes, alignment: 256)
    }
    defer { slots.forEach { $0.deallocate() } }
    let decoder = try TileDecoder(buffers: slots, extent: extent)
    rejects { try decoder.decode(Data(packet.dropLast(12)), into: 0) }
    try decoder.decode(packet, into: 0)
    try decoder.decode(Data(count: 4), into: 1)
    let last = (h - 1) * extent.pitch + (w - 1) * 4
    precondition(slots[0][last] == 10 && slots[1][last + 2] == 30)
    var invalid = packet
    invalid[invalid.count - 5] += 1
    rejects { try decoder.decode(invalid, into: 0) }
  }
  rejects { _ = try DesktopExtent(header: Data("SIZE    ".utf8)) }
  rejects { _ = try DesktopExtent(header: Data(count: 8)) }
  print("PASS adaptive reverse frames, aligned pitch, edge tiles and 6K")
  // A native Retina surface may end in the middle of a tile. Keep the
  // fixed wire column stride while limiting reads to the active pixels.
  do {
    let native = try TileEncoder(pixelWidth: 130, pixelHeight: 65)
    let pitch = 130 * 4 + 8
    let source = UnsafeMutableRawPointer.allocate(byteCount: pitch * 65, alignment: 64)
    defer { source.deallocate() }
    memset(source, 0, pitch * 65)
    let image = DSSImage(pixels: source, pitch: pitch)
    let packet = try native.encode(image, previous: nil, damage: .full)
    precondition(packet.count == 4 + 4 * 12)
    for (i, id) in [0, 1, 40, 41].enumerated() {
      let offset = 4 + i * 12
      precondition(Int(packet[offset]) == id && packet[offset + 1] == 0)
      precondition(packet[offset + 6] == (i % 2 == 0 ? 128 : 2))
      precondition(packet[offset + 7] == (i < 2 ? 64 : 1))
    }
    let unchanged = try native.encode(image, previous: image, damage: .full)
    precondition(unchanged.count == 4)
    rejects { _ = try TileEncoder(pixelWidth: width + 1, pixelHeight: height) }
    print("PASS native tile edges, stride and unchanged screen")
  }
  let bits = Damage(rects: [CGRect(x: 127.75, y: 63.5, width: 0.5, height: 1)])
  precondition(bits.rows.prefix(2).allSatisfy { $0 == 3 })
  precondition(Damage(rects: []).rows == Damage.full.rows)
  precondition(Damage(rects: [.infinite]).rows == Damage.full.rows)
  precondition(Damage(rects: [CGRect(x: -2, y: 5, width: 10, height: 10)]).rows == Damage.full.rows)
  precondition(Damage(rects: [CGRect(x: 5119, y: 2879, width: 1, height: 1)]).rows.last == 1 << 39)

  let box = CaptureMailbox<Int>(limited: true)
  precondition(!box.stalled(at: 1000))
  rejects { _ = try box.acknowledge() }
  precondition(box.offer(1, damage: bits, capturedAt: 999.9))
  precondition(box.take(at: 1000)?.image == 1)
  precondition(!box.stalled(at: 1012) && box.stalled(at: 1013))
  precondition(!box.offer(2, damage: bits, capturedAt: 1001))
  precondition(box.take()?.image == 2)
  precondition(box.take() == nil)
  for i in 3...300 {
    let r = CGRect(x: i % 2 == 0 ? 2000 : 4000, y: 100, width: 8, height: 8)
    precondition(!box.offer(i, damage: Damage(rects: [r]), capturedAt: 1001 + Double(i) / 100))
  }
  let restarted = try box.acknowledge(at: 1011)
  precondition(restarted.resume && restarted.capturedAt == 999.9 && !box.stalled(at: 1013))
  let last = box.take()!
  precondition(last.image == 300 && last.damage.rows[1] == (1 << 15) | (1 << 31))
  precondition(box.take() == nil)
  let secondAck = try box.acknowledge(at: 1012)
  let finalAck = try box.acknowledge(at: 1013)
  precondition(secondAck.capturedAt == 1001 && finalAck.capturedAt == 1004 && !finalAck.resume)
  precondition(!box.stalled(at: 9000))
  box.stop()
  precondition(!box.offer(301, damage: bits))
  print("PASS bounded capture, damage union and final frame after 298 queued updates")

  // Two old frames are on the wire and a third is waiting at a scale change.
  let tiled = CaptureMailbox<Int>(limited: true)
  precondition(!tiled.readyForInput && tiled.offer(1, damage: bits))
  precondition(tiled.take()?.image == 1)
  precondition(!tiled.offer(2, damage: bits) && tiled.take()?.image == 2)
  precondition(tiled.take() == nil && !tiled.offer(3, damage: bits))
  tiled.resetCapture()
  let old = try tiled.acknowledge()
  precondition(!old.resume && !tiled.readyForInput)  // Pending frame 3 was dropped.
  precondition(tiled.offer(4, damage: .full) && tiled.take()?.image == 4)
  _ = try tiled.acknowledge()
  precondition(!tiled.readyForInput)
  _ = try tiled.acknowledge()
  precondition(tiled.readyForInput)
  tiled.resetCapture()
  precondition(!tiled.readyForInput)
  rejects { _ = try tiled.acknowledge() }

  let legacy = CaptureMailbox<Int>(limited: false)
  precondition(legacy.offer(1, damage: .full))
  let sending = legacy.take()!
  legacy.resetCapture()
  legacy.legacySent(sending)
  precondition(!legacy.readyForInput && !legacy.offer(2, damage: .full))
  let fresh = legacy.take()!
  precondition(!legacy.readyForInput && fresh.image == 2)
  legacy.legacySent(fresh)
  precondition(legacy.readyForInput)
  legacy.stop()
  precondition(!legacy.readyForInput)
  print("PASS input waits for the current capture's decode ACK or legacy send after restart")

  for (a, b, want, host4K, viewer4K): (Int?, Int?, Int?, Bool, Bool) in [
    (120, 60, 60, true, true), (120, 120, 120, true, false),
    (nil, 120, nil, false, true), (120, nil, nil, true, true),
    (144, 90, 90, false, true), (120, 60, 60, false, false),
  ] {
    var fds: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let one = Wire(fd: fds[0])
    let two = Wire(fd: fds[1])
    let first = Curve25519.KeyAgreement.PrivateKey()
    let second = Curve25519.KeyAgreement.PrivateKey()
    let done = DispatchSemaphore(value: 0)
    let expected: DesktopExtent = host4K && viewer4K && want != nil ? .fourK : .fiveK
    let sizes = [
      4, Session.chunkBytes - 1, Session.chunkBytes, Session.chunkBytes + 1,
      Session.chunkBytes * 5 + 1,
    ]
    DispatchQueue.global().async {
      defer { done.signal() }
      do {
        let host = try Session(
          one, identity: first, peer: second.publicKey.rawRepresentation, host: true, offerRate: a, offer4K: host4K)
        precondition(host.tileRate == want && host.virtualExtent == expected)
        precondition(!host.nativeDisplay && host.reverseControl == nil)
        if want != nil {
          for n in sizes {
            try Data(repeating: UInt8(truncatingIfNeeded: n), count: n).withUnsafeBytes {
              try host.sendFrame($0)
            }
            let ack = try host.receive(limit: 1)
            precondition(ack == Session.decoded)
          }
          try host.send(Data([1, 2, 3]))
          // Losing the connection between two authenticated records must
          // never deliver a partial frame to the decoder.
          try host.send(Data(repeating: 42, count: Session.chunkBytes))
          one.stop()
        }
      } catch { fatalError("Test host failed: \(error)") }
    }
    let viewer = try Session(
      two, identity: second, peer: first.publicKey.rawRepresentation, host: false, offerRate: b, offer4K: viewer4K)
    precondition(viewer.tileRate == want && viewer.virtualExtent == expected)
    precondition(!viewer.nativeDisplay && viewer.reverseControl == nil)
    if want != nil {
      for n in sizes {
        let data = try viewer.receiveFrame()
        precondition(data == Data(repeating: UInt8(truncatingIfNeeded: n), count: n))
        try viewer.send(Session.decoded)
      }
      rejects { _ = try viewer.receiveFrame() }
      do {
        _ = try viewer.receiveFrame()
        fatalError("Accepted an incomplete frame after disconnect")
      } catch Fault.closed {}
    }
    precondition(done.wait(timeout: .now() + 5) == .success)
  }
  print(
    "PASS authenticated refresh negotiation, 0.2 fallback, chunk boundaries, acknowledgements and mid-frame disconnects")
  try transportStallTests()
}

func tileTests(_ extent: DesktopExtent) throws {
  let width = extent.w, height = extent.h, strideBytes = extent.pitch, frameBytes = extent.bytes
  let pitch = strideBytes + 128
  let a = UnsafeMutableRawPointer.allocate(byteCount: pitch * height, alignment: 64)
  let b = UnsafeMutableRawPointer.allocate(byteCount: pitch * height, alignment: 64)
  let slots = (0..<4).map { _ in
    UnsafeMutableRawBufferPointer.allocate(byteCount: frameBytes, alignment: 64)
  }
  defer {
    a.deallocate()
    b.deallocate()
    slots.forEach { $0.deallocate() }
  }
  let encoder = try TileEncoder(pixelWidth: width, pixelHeight: height)
  let decoder = try TileDecoder(buffers: slots, extent: extent)
  // A packed 4K frame ends in a 48-line tile row. Exercise the contiguous
  // comparison with exact-size allocations before testing padded captures.
  if extent == .fourK {
    let first = DSSImage(pixels: slots[0].baseAddress, pitch: strideBytes)
    let next = DSSImage(pixels: slots[1].baseAddress, pitch: strideBytes)
    slots[0].initializeMemory(as: UInt8.self, repeating: 0)
    slots[1].initializeMemory(as: UInt8.self, repeating: 0)
    let same = try encoder.encode(next, previous: first, damage: .full)
    precondition(same.count == 4)
    slots[1][frameBytes - 4] = 255
    let edge = Data(try encoder.encode(next, previous: first, damage: .full))
    precondition(edge.count == 16 && edge[12] == 255)
    precondition(Int(edge[4]) + Int(edge[5]) * 256 == 33 * Int(DSSColumns) + 29)
    precondition(Array(edge[8..<12]) == [127, 47, 1, 1])
  }
  let blank = Data(count: 4)
  rejects { try decoder.decode(blank, into: 0) }
  rejects { try decoder.decode(blank, into: 5) }
  rejects { _ = try TileDecoder(buffers: [slots[0], slots[0]]) }
  var current = a
  var reference = b
  memset(a, 13, pitch * height)
  memset(b, 0, pitch * height)
  for i in 0..<42 {
    var damage = Damage.full
    if i > 0 { memcpy(current, reference, pitch * height) }
    switch i {
    case 0, 1: break
    case 2: arc4random_buf(current, pitch * height)
    case 3:
      // Exercise all color packings and the opaque raw path.
      for y in 0..<height {
        let row = (current + y * pitch).assumingMemoryBound(to: UInt32.self)
        for x in 0..<width {
          let v = row[x] & 15
          switch y % 4 {
          case 0: row[x] |= 0xff00_0000
          case 1: row[x] = 0xff70_7070 + v * 0x010101
          case 2: row[x] = 0xff80_9070 + v
          default: row[x] = 0xff80_8080 + (row[x] & 0x000f_0f0f)
          }
        }
      }
    case 4, 5, 6, 7:
      // Diagonal drag in both directions with the source crossing tile boundaries.
      let (dx, dy) = [(209, 171), (-235, 114), (317, -133), (-135, -153)][i - 4]
      for y in 240..<(height - 330) {
        memcpy(
          current + (y + dy) * pitch + (470 + dx) * 4, reference + y * pitch + 470 * 4, (width - 1180) * 4)
      }
    case 8:
      for y in 0..<(height - 37) {
        memcpy(current + y * pitch, reference + (y + 37) * pitch, strideBytes)
      }
    case 9: memset(current, 255, pitch * height)
    case 10:
      for y in 0..<height {
        let p = current + y * pitch
        for x in stride(from: 0, to: width, by: 32) { memset(p + x * 4, Int32(y % 255), 44) }
      }
    default:
      let x = i == 11 ? width - 1 : i * 1019 % width
      let y = i == 11 ? height - 1 : i * 607 % height
      let w = min(i * 17 % 600 + 1, width - x)
      let h = min(181, height - y)
      for r in y..<(y + h) { arc4random_buf(current + r * pitch + x * 4, w * 4) }
      damage = Damage(rects: [CGRect(x: x, y: y, width: w, height: h)])
    }
    let prior = i == 0 ? nil : DSSImage(pixels: reference, pitch: pitch)
    let packet = Data(
      try encoder.encode(DSSImage(pixels: current, pitch: pitch), previous: prior, damage: damage))
    if i == 1 { precondition(packet == blank) }
    if i == 11 { precondition(packet.count == 16) }
    if i == 0 { rejects { try decoder.decode(packet.dropLast(), into: 0) } }
    let slot = i % 4
    try decoder.decode(packet, into: slot)
    for y in 0..<height {
      precondition(
        memcmp(current + y * pitch, slots[slot].baseAddress! + y * strideBytes, strideBytes) == 0,
        "Mismatch in frame \(i) row \(y)")
    }
    swap(&current, &reference)
  }
  let copy: [UInt8] = [0, 0, 0, 0, 0, 0, 128, 64]
  for invalid in [
    [], [0, 0, 0], [0, 0, 0, 0, 0],
    [255, 255, 0, 0] + copy,  // source column -1
    [0, 0, 0, 0] + copy + copy,  // duplicate destination
    [0, 0, 0, 0, 0, 0, 0, 0, 127, 0, 2, 1],
    [0, 0, 0, 0, 255, 255, 0, 0, 0, 0, 1, 1],
    [0, 0, 0, 0, 0, 0, 255, 255, 0, 0, 1, 1, 42],
    [0, 0, 0, 0, 0, 0, 1, 128, 0, 0, 16, 1, 255],
    [0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 32, 6, 255],
  ] as [[UInt8]] { rejects { try decoder.decode(Data(invalid), into: 2) } }
  print(
    "PASS 42 byte-exact \(extent.streamName) frames, padded stride, large window moves, scrolling, slot recovery and malformed tiles"
  )

  // Repeated diagonal gradients can match at many nearby offsets. Move a
  // patterned window across a plain desktop and check both cost and pixels.
  let windowWidth = 2880
  let windowHeight = 1760
  var colors = [UInt32](repeating: 0xfffa_fafa, count: windowWidth * windowHeight)
  for y in 0..<windowHeight {
    for x in 0..<windowWidth {
      let u = x % 352
      let v = y % 432
      let dither = UInt32(((x & 31) * 17 + (y & 31) * 23) % 4)
      if u < 312 && v < 352 {
        let hue = UInt32((x / 352 + 7 * (y / 432)) * 9)
        let shade = UInt32((u + 352 - v) / 4) + dither
        colors[y * windowWidth + x] = 0xff00_0040 | (hue << 16) | (shade << 8) | dither
      } else {
        colors[y * windowWidth + x] += dither * 0x010101
      }
    }
  }
  let right = width - windowWidth, bottom = height - windowHeight
  let offsets = [
    (0, 0), (74, 0), (148, 0), (222, 0), (396, 128), (322, 128),
    (248, 128), (332, 214), (680, 302), (right / 2, bottom / 2), (right, bottom), (right - 74, bottom),
  ]
  var reused = 0
  for (i, point) in offsets.enumerated() {
    memset(current, 0, pitch * height)
    colors.withUnsafeBytes { source in
      for row in 0..<windowHeight {
        memcpy(
          current + (point.1 + row) * pitch + point.0 * 4,
          source.baseAddress! + row * windowWidth * 4, windowWidth * 4)
      }
    }
    let packet = Data(
      try encoder.encode(
        DSSImage(pixels: current, pitch: pitch),
        previous: i == 0 ? nil : DSSImage(pixels: reference, pitch: pitch), damage: .full))
    if i > 0 && packet.count < 250_000 { reused += 1 }
    let slot = (i + 2) % slots.count
    try decoder.decode(packet, into: slot)
    for row in 0..<height {
      precondition(
        memcmp(current + row * pitch, slots[slot].baseAddress! + row * strideBytes, strideBytes)
          == 0)
    }
    swap(&current, &reference)
  }
  print("Gradient moves below 250 KB", reused, "of", offsets.count - 1)
  precondition(reused >= 9)
  print("PASS repeated gradients across the \(extent.streamName) desktop, including all four edges")
}
