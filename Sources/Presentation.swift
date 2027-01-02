import Metal
import OSLog
import QuartzCore

let shader = """
  #include <metal_stdlib>
  using namespace metal;
  struct Raster { float4 position [[position]]; float2 uv; };
  vertex Raster vs(uint index [[vertex_id]]) {
   float2 uv=float2((index<<1)&2,index&2);
   return {float4(uv*float2(2,-2)+float2(-1,1),0,1),uv};
  }
  fragment float4 fs(Raster r [[stage_in]],texture2d<float> source [[texture(0)]]) {
   constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
   return float4(source.sample(s,r.uv).rgb,1);
  }
  """

// One decoder, multiple asynchronous readers. Reuse the freshest available
// image to minimize stale tile repairs. The last decode is the reference,
// even if the presenter has already released it. Never wait on one slot
// while a different slot is available (e.g. during a screenshot).
final class DecodeSlots {
  private let condition = NSCondition()
  private var recent: [Int]
  private var busy: [Bool]
  private var previous: Int?

  init(count: Int) {
    precondition(count >= 2)
    recent = Array(0..<count)
    busy = Array(repeating: false, count: count)
  }

  func acquire() -> Int {
    condition.lock()
    defer { condition.unlock() }
    while true {
      if let i = recent.firstIndex(where: { $0 != previous && !busy[$0] }) {
        let slot = recent.remove(at: i)
        recent.insert(slot, at: 0)
        busy[slot] = true
        previous = slot
        return slot
      }
      condition.wait()
    }
  }

  func release(_ slot: Int) {
    condition.lock()
    busy[slot] = false
    condition.signal()
    condition.unlock()
  }
}

// A slot cannot be overwritten while it is cached for a resize or referenced
// by an unfinished GPU command. Superseded frames return their slot immediately.
final class DisplayFrame {
  let texture: MTLTexture
  private let release: () -> Void
  init(_ texture: MTLTexture, release: @escaping () -> Void) {
    self.texture = texture
    self.release = release
  }
  deinit { release() }
}

// AppKit only publishes layout changes. Neither a busy main thread nor a
// blocking nextDrawable() should back up the other, or delay input events.
final class Presenter {
  let layer = CAMetalLayer()
  let gpu: MTLDevice
  private let pipeline: MTLRenderPipelineState
  private let commands: MTLCommandQueue
  private let rendering = DispatchQueue(label: "display.render", qos: .userInteractive)
  private let lock = NSLock()
  private var latest: (frame: DisplayFrame, number: Int, ready: Double)?
  private var viewport: MTLViewport?
  private var schedule = PresentationSchedule()
  private var stopped = false
  let decodeRate = FrameRate("Decode")
  let displayRate = FrameRate("Present")
  private let presented: (Int, Double) -> Void

  init(presented: @escaping (Int, Double) -> Void) throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
    else { throw Fault.unavailable }
    gpu = device
    commands = queue
    self.presented = presented
    layer.device = gpu
    layer.pixelFormat = .bgra8Unorm
    layer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
    layer.maximumDrawableCount = 2
    layer.displaySyncEnabled = true
    layer.isOpaque = true
    let library = try gpu.makeLibrary(source: shader, options: nil)
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "vs")
    descriptor.fragmentFunction = library.makeFunction(name: "fs")
    descriptor.colorAttachments[0].pixelFormat = layer.pixelFormat
    pipeline = try gpu.makeRenderPipelineState(descriptor: descriptor)
  }

  func resize(_ viewport: MTLViewport?) {
    lock.lock()
    defer { lock.unlock() }
    self.viewport = viewport
    scheduleIfNeeded()
  }

  // An unchanged image still requests presentation after a host restart.
  // Keep its texture slot and timestamp each submission independently.
  func submit(_ image: DisplayFrame?, number: Int) {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped, let frame = image ?? latest?.frame else { return }
    latest = (frame, number, CACurrentMediaTime())
    scheduleIfNeeded()
  }

  var hasFrame: Bool { lock.withLock { latest != nil } }

  // Retain the decoder slot only until its pixels have been copied. PNG
  // compression must not stall the four-slot decoder, even on a busy screen.
  func screenshot() -> CGImage? {
    guard let frame = lock.withLock({ latest?.frame }),
      let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
    let w = frame.texture.width, h = frame.texture.height
    var pixels = Data(count: w * h * 4)
    withExtendedLifetime(frame) {
      pixels.withUnsafeMutableBytes { bytes in
        frame.texture.getBytes(bytes.baseAddress!, bytesPerRow: w * 4,
          from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
      }
    }
    guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
    // Match the shader: stream alpha is unused, including on Omarchy.
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: w * 4, space: space,
      bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }

  func stop() {
    lock.lock()
    defer { lock.unlock() }
    stopped = true
    latest = nil
  }

  private func scheduleIfNeeded(retry: UInt64? = nil) {
    guard !stopped, latest != nil, viewport != nil, schedule.enqueue(retry: retry) else { return }
    rendering.async { [weak self] in autoreleasepool { self?.draw() } }
  }

  private func retry(_ attempt: UInt64) {
    rendering.asyncAfter(deadline: .now() + 0.02) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.scheduleIfNeeded(retry: attempt)
      self.lock.unlock()
    }
  }

  private func draw() {
    let drawable = layer.nextDrawable()
    // Pick the freshest frame *after* waiting for the display, not before.
    lock.lock()
    let attempt = schedule.begin()
    guard let (frame, number, ready) = latest, let viewport, !stopped else {
      lock.unlock()
      return
    }
    lock.unlock()
    guard let drawable, let cmd = commands.makeCommandBuffer() else {
      retry(attempt)
      return
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
    guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else {
      retry(attempt)
      return
    }
    enc.setViewport(viewport)
    enc.setRenderPipelineState(pipeline)
    enc.setFragmentTexture(frame.texture, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
    cmd.addCompletedHandler { [weak self, frame] command in
      withExtendedLifetime(frame) {}
      if command.status == .error { self?.retry(attempt) }
    }
    drawable.addPresentedHandler { [weak self, presented, displayRate] d in
      if d.presentedTime > 0 {
        displayRate.mark(at: d.presentedTime, started: ready, sequence: number)
        presented(number, d.presentedTime)
      } else {
        self?.retry(attempt)
      }
    }
    cmd.present(drawable)
    cmd.commit()
  }
}

// This is the only video reader on the authenticated session. Decode all
// deltas in order, even when presentation skips intermediate states.
final class VideoReceiver {
  private let session: Session
  private let presenter: Presenter
  private let events: InputQueue
  var cursorChanged: ((CursorShape) -> Void)?

  init(session: Session, presenter: Presenter, events: InputQueue) {
    self.session = session
    self.presenter = presenter
    self.events = events
  }

  func receive(adaptive: Bool, resized: (DesktopExtent) -> Void, firstImage: @escaping () -> Void) throws {
    var extent = session.virtualExtent
    if adaptive { extent = try DesktopExtent(header: session.receive(limit: 8)) }
    Logger().notice("Receiving desktop \(extent.w, privacy: .public) × \(extent.h, privacy: .public)")
    var number = 0
    while true {
      resized(extent)
      extent = try receiveFrames(extent, adaptive: adaptive, number: &number, firstImage: firstImage)
    }
  }

  private func receiveFrames(_ extent: DesktopExtent, adaptive: Bool, number: inout Int,
                             firstImage: () -> Void) throws -> DesktopExtent {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: extent.w, height: extent.h, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = .shaderRead
    let gpu = presenter.gpu
    let buffers = try (0..<4).map { _ -> MTLBuffer in
      guard let buffer = gpu.makeBuffer(length: extent.bytes, options: .storageModeShared)
      else { throw Fault.unavailable }
      return buffer
    }
    defer { withExtendedLifetime(buffers) {} }
    let textures = try buffers.map { buffer -> MTLTexture in
      guard
        let texture = buffer.makeTexture(
          descriptor: descriptor, offset: 0, bytesPerRow: extent.pitch)
      else { throw Fault.unavailable }
      return texture
    }
    let slots = buffers.map {
      UnsafeMutableRawBufferPointer(start: $0.contents(), count: $0.length)
    }
    let tiles = session.tileRate != nil ? try TileDecoder(buffers: slots, extent: extent) : nil
    let legacy = tiles == nil ? Decoder() : nil
    let available = DecodeSlots(count: buffers.count)
    let decodeRate = presenter.decodeRate
    while true {
      let next: DesktopExtent? = try autoreleasepool {
        let packet =
          try tiles == nil ? session.receive(limit: frameBytes + bands * 4) : session.receiveFrame(limit: extent.packetLimit)
        if session.liveMac {
          if packet.count == 5 {
            guard let shape = CursorShape(packet: packet) else { throw Fault.invalid }
            cursorChanged?(shape)
            return nil // Control records never consume a frame credit.
          }
          if packet.count == 8 { return try DesktopExtent(macHeader: packet) }
        }
        if adaptive && packet.count == 8 { return try DesktopExtent(header: packet) }
        let start = FrameRate.time
        if tiles?.canReuseImage(for: packet) == true {
          // Keep the decoder's reference and next destination in sync.
          // Even a zero-change packet consumes one host ACK credit.
          events.submit(Session.decoded)
          decodeRate.mark(size: packet.count, started: start, sequence: number)
          presenter.submit(nil, number: number)
          number += 1
          return nil
        }
        let slot = available.acquire()
        if let tiles {
          try tiles.decode(packet, into: slot)
          events.submit(Session.decoded)
        } else if let legacy {
          try legacy.decode(packet, into: buffers[slot].contents())
        }
        let frame = DisplayFrame(textures[slot]) { available.release(slot) }
        decodeRate.mark(size: packet.count, started: start, sequence: number)
        presenter.submit(frame, number: number)
        if number == 0 { firstImage() }
        number += 1
        return nil
      }
      if let next { return next }
    }
  }
}
