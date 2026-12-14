import Darwin
import Foundation

// A synthetic 5K screen with a large moving window. Run both codecs on
// identical pixels. Exclude drawing, encryption, networking and display.
private final class Desktop {
  private let background = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
  private let window = UnsafeMutableRawPointer.allocate(byteCount: 2880 * 1760 * 4, alignment: 64)

  init() {
    var state: UInt32 = 192990
    for y in 0..<height {
      let row = (background + y * strideBytes).assumingMemoryBound(to: UInt32.self)
      for x in 0..<width {
        state = state &* 1_664_525 &+ 1_013_904_223
        let c = UInt32((x / 20 + y / 32) % 192)
        row[x] = 0xfff8_0000 + (c << 8) + c + (state >> 30)
      }
    }
    for y in 0..<1760 {
      let row = (window + y * 2880 * 4).assumingMemoryBound(to: UInt32.self)
      for x in 0..<2880 {
        if (y > 1450 || (880..<1190).contains(y)) && x % 296 > 18 {
          state = state &* 1_664_525 &+ 1_013_904_223
          row[x] = 0xff00_0000 | (state >> 8)
        } else if x % 9 == 0 && y % 31 < 22 {
          row[x] = 0xff33_3333
        } else {
          row[x] = y < 300 ? 0xff26_2627 : 0xfffa_fafa
        }
      }
    }
  }

  func draw(_ frame: Int, into p: UnsafeMutableRawPointer) {
    let x = 1080 + Int(610 * sin(Double(frame) * 0.42))
    let y = 500 + Int(386 * cos(Double(frame) * 0.57))
    memcpy(p, background, frameBytes)
    for j in 0..<1760 {
      memcpy(p + (y + j) * strideBytes + x * 4, window + j * 2880 * 4, 2880 * 4)
    }
  }

  deinit {
    background.deallocate()
    window.deallocate()
  }
}

@main struct Drag {
  private static func measure(_ scene: Desktop, tiles: Bool) throws {
    var image = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
    var old = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
    let frames = (0..<4).map { _ in
      UnsafeMutableRawBufferPointer.allocate(byteCount: frameBytes, alignment: 64)
    }
    defer {
      image.deallocate()
      old.deallocate()
      frames.forEach { $0.deallocate() }
    }
    let encoder = tiles ? try TileEncoder() : nil
    let decoder = tiles ? try TileDecoder(buffers: frames) : nil
    let strips = tiles ? nil : Encoder()
    let legacy = tiles ? nil : Decoder()
    var times = [Double]()
    var payload = 0
    for i in 0..<105 {
      try autoreleasepool {
        scene.draw(i, into: image)
        let slot = i % frames.count
        let out = frames[slot].baseAddress!
        let start = DispatchTime.now().uptimeNanoseconds
        let packet: Data
        if let encoder, let decoder {
          let previous = i == 0 ? nil : DSSImage(pixels: old, pitch: strideBytes)
          let bytes = try encoder.encode(
            DSSImage(pixels: image, pitch: strideBytes), previous: previous, damage: .full)
          packet = Data(
            bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), count: bytes.count,
            deallocator: .none)
          try decoder.decode(packet, into: slot)
        } else {
          packet = strips!.encode(image)
          try legacy!.decode(packet, into: out)
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        precondition(memcmp(image, out, frameBytes) == 0)
        if i >= 5 {
          times.append(Double(elapsed) / 1e6)
          payload += packet.count
        }
        swap(&old, &image)
      }
    }
    times.sort()
    print(
      tiles ? "Tiles " : "Strips",
      String(
        format: "median %.2f ms, p95 %.2f ms, mean %.2f MB/frame", times[49], times[94],
        Double(payload) / 1e8))
  }
  static func main() throws {
    let screen = Desktop()
    print("100 rapid 5K drags, encode + decode only, each frame compared byte for byte")
    try measure(screen, tiles: false)
    try measure(screen, tiles: true)
  }
}
