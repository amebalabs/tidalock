import CoreGraphics
import Foundation

// ScreenCaptureKit reports damage in physical pixels. If its metadata is
// missing or questionable, compare the whole screen. Never suppress a frame
// on the basis of an empty or malformed rectangle list.
struct Damage {
  static let rowCount = Int(DSSRows)
  static let full = Damage(rows: Array(repeating: UInt64.max, count: rowCount))
  private(set) var rows: [UInt64]

  private init(rows: [UInt64]) { self.rows = rows }

  init(rects: [CGRect]?) {
    guard let rects, !rects.isEmpty, rects.count <= 256 else {
      self = .full
      return
    }
    var bits = [UInt64](repeating: 0, count: Self.rowCount)
    for r in rects {
      guard r.width > 0, r.height > 0, r.minX >= 0, r.minY >= 0,
        r.maxX <= CGFloat(width), r.maxY <= CGFloat(height),
        r.maxX > r.minX, r.maxY > r.minY
      else {
        self = .full
        return
      }
      let left = Int(r.minX) / Int(DSSTileWidth)
      let right = (Int(ceil(r.maxX)) - 1) / Int(DSSTileWidth)
      let first = Int(r.minY) / Int(DSSTileHeight)
      let last = (Int(ceil(r.maxY)) - 1) / Int(DSSTileHeight)
      let mask = ((UInt64(1) << (right - left + 1)) - 1) << left
      for row in first...last { bits[row] |= mask }
    }
    rows = bits
  }

  mutating func include(_ earlier: Damage) {
    for i in rows.indices { rows[i] |= earlier.rows[i] }
  }
}

// The encoder borrows two locked, immutable surfaces only while computing a
// delta. The result is borrowed from the encoder until the next encode.
final class TileEncoder {
  private let state: OpaquePointer
  init(pixelWidth: Int = width, pixelHeight: Int = height) throws {
    guard let state = DSSCreateTiles() else { throw Fault.unavailable }
    guard DSSSetExtent(state, pixelWidth, pixelHeight) else {
      DSSFreeTiles(state)
      throw Fault.invalid
    }
    self.state = state
  }
  deinit { DSSFreeTiles(state) }

  func encode(_ image: DSSImage, previous: DSSImage?, damage: Damage) throws
    -> UnsafeRawBufferPointer
  {
    let old = previous ?? DSSImage(pixels: nil, pitch: 0)
    var bytes: UnsafeRawPointer?
    let count = DSSEncode(state, image, old, damage.rows, &bytes)
    guard let bytes, count > 0, count <= DSSPacketLimit else { throw Fault.invalid }
    return UnsafeRawBufferPointer(start: bytes, count: count)
  }
}

// Each slot has its own history. Repair only stale tiles when rotating through
// display buffers. A skipped presentation still advances the decode reference.
final class TileDecoder {
  private var stale: [[UInt64]]
  private var changed: [UInt64]
  private let extent: DesktopExtent
  private var previous: Int?
  private let buffers: [UnsafeMutableRawBufferPointer]

  // The caller owns the storage and keeps it alive throughout decode.
  init(buffers: [UnsafeMutableRawBufferPointer], extent: DesktopExtent = .fiveK) throws {
    guard buffers.count >= 2,
      buffers.allSatisfy({ $0.count >= extent.bytes && $0.baseAddress != nil }),
      Set(buffers.map { $0.baseAddress }).count == buffers.count
    else { throw Fault.invalid }
    self.buffers = buffers
    self.extent = extent
    changed = Array(repeating: 0, count: extent.rows)
    stale = Array(repeating: Array(repeating: UInt64.max, count: extent.rows), count: buffers.count)
  }

  // A Motion header without any records reuses the entire previous image.
  // No offset is applied unless a record requests a copy. A new extent
  // always needs its own complete first frame.
  func canReuseImage(for packet: Data) -> Bool {
    previous != nil && packet.count == 4
  }

  func decode(_ packet: Data, into slot: Int) throws {
    guard buffers.indices.contains(slot), slot != previous else { throw Fault.invalid }
    let reference = previous.flatMap { buffers[$0].baseAddress }
    let valid = packet.withUnsafeBytes {
      DSSDecodeExtent(
        $0.baseAddress, $0.count, buffers[slot].baseAddress, reference, stale[slot], &changed,
        Int32(extent.w), Int32(extent.h), Int32(extent.pitch))
    }
    guard valid else {
      stale[slot] = Array(repeating: UInt64.max, count: extent.rows)
      throw Fault.invalid
    }
    for i in buffers.indices {
      for j in changed.indices {
        if i == slot { stale[i][j] = 0 } else { stale[i][j] |= changed[j] }
      }
    }
    previous = slot
  }
}

// Protected by the presenter's lock. A Metal error and a dropped drawable
// can both refer to the same draw. Only the latest attempt may request a
// retry, and new frames or layout changes always take priority.
struct PresentationSchedule {
  private var scheduled = false
  private var attempt: UInt64 = 0
  private var retries = 0

  mutating func enqueue(retry: UInt64? = nil) -> Bool {
    if let retry {
      guard !scheduled, retry == attempt, retries < 3 else { return false }
      retries += 1
    } else {
      retries = 0
      guard !scheduled else { return false }
    }
    scheduled = true
    return true
  }

  mutating func begin() -> UInt64 {
    scheduled = false
    attempt &+= 1
    return attempt
  }
}

// A single waiting capture. Coalesce damage, not encoded deltas. The sender
// has at most two unacknowledged frames on the wire, even if the receiver
// stalls. Keep the last update when the screen stops moving.
final class CaptureMailbox<Image> {
  struct Update {
    let image: Image
    var damage: Damage
    let capturedAt: TimeInterval
    fileprivate let generation: UInt64
  }
  struct Acknowledgement {
    let capturedAt: TimeInterval
    let resume: Bool
  }
  private let lock = NSLock()
  private var pending: Update?
  private var stopped = false
  private var running = false
  private var generation: UInt64 = 0
  private var delivered = false
  private var transmissionStarted = false
  var sharedFrame: Bool { lock.withLock { transmissionStarted } }
  // A disconnect can lose the first ACK after the viewer has the pixels.
  // Arm the lock before sending them, without opening the input gate.
  func beginTransmission() -> Bool {
    lock.withLock {
      guard !stopped else { return false }
      transmissionStarted = true
      return true
    }
  }
  // Only metadata, never surfaces already on the wire.
  private var outstanding: [(capturedAt: TimeInterval, generation: UInt64)] = []
  private var lastProgress: TimeInterval = 0
  private let limited: Bool
  init(limited: Bool) { self.limited = limited }
  // A restart changes the coordinate space. Drop any unsent capture but
  // keep the sender and FIFO of acknowledgements for frames in flight.
  func resetCapture() {
    lock.lock()
    defer { lock.unlock() }
    pending = nil
    generation &+= 1
    delivered = false
  }
  var readyForInput: Bool {
    lock.lock()
    defer { lock.unlock() }
    return delivered && !stopped
  }
  // Legacy viewers have no decode acknowledgement.
  func legacySent(_ update: Update) {
    lock.lock()
    defer { lock.unlock() }
    if !limited {
      transmissionStarted = true
      if update.generation == generation { delivered = true }
    }
  }
  private func schedule() -> Bool {
    guard !running, !stopped, pending != nil, outstanding.count < 2 else { return false }
    running = true
    return true
  }
  func offer(
    _ image: Image, damage: Damage,
    capturedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped else { return false }
    var update = Update(image: image, damage: damage, capturedAt: capturedAt, generation: generation)
    if let old = pending { update.damage.include(old.damage) }
    pending = update
    return schedule()
  }
  func take(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Update? {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped, let update = pending, outstanding.count < 2 else {
      running = false
      return nil
    }
    pending = nil
    if limited {
      if outstanding.isEmpty { lastProgress = now }
      outstanding.append((update.capturedAt, update.generation))
    }
    return update
  }
  func acknowledge(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws
    -> Acknowledgement
  {
    lock.lock()
    defer { lock.unlock() }
    guard limited && !outstanding.isEmpty else { throw Fault.invalid }
    let frame = outstanding.removeFirst()
    if frame.generation == generation { delivered = true }
    lastProgress = now
    return Acknowledgement(capturedAt: frame.capturedAt, resume: schedule())
  }
  // A quiet desktop never expires. Recover when TCP is still alive but
  // the peer has stopped decoding an outstanding frame.
  func stalled(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return !stopped && !outstanding.isEmpty && now - lastProgress > 12
  }
  func stop() {
    lock.lock()
    defer { lock.unlock() }
    stopped = true
    pending = nil
  }
}
