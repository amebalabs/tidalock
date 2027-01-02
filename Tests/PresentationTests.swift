import Foundation

func testPresentation() throws {
  let pool = DecodeSlots(count: 4)
  let a = pool.acquire(), b = pool.acquire()
  pool.release(a)
  precondition(pool.acquire() == a)  // Prefer one frame of repairs to a cold buffer.
  let c = pool.acquire(), d = pool.acquire()
  precondition(Set([a, b, c, d]).count == 4)
  // Out-of-order GPU completions: don't use the reference even if released,
  // and prefer the most recent decode, not the most recent release.
  pool.release(c)
  pool.release(b)
  pool.release(d)
  precondition(pool.acquire() == c)
  precondition(pool.acquire() == d)
  let woke = DispatchSemaphore(value: 0)
  precondition(pool.acquire() == b)
  DispatchQueue.global().async {
    precondition(pool.acquire() == d)
    woke.signal()
  }
  precondition(woke.wait(timeout: .now() + 0.02) == .timedOut)
  pool.release(d)
  precondition(woke.wait(timeout: .now() + 2) == .success)

  var draws = PresentationSchedule()
  precondition(draws.enqueue())
  precondition(!draws.enqueue())  // Pick the newest frame when the queued draw starts.
  var current = draws.begin()
  for _ in 0..<3 {
    precondition(draws.enqueue(retry: current))
    precondition(!draws.enqueue(retry: current))  // Duplicate failure callback.
    let prior = current
    current = draws.begin()
    precondition(!draws.enqueue(retry: prior))
  }
  precondition(!draws.enqueue(retry: current))
  precondition(draws.enqueue())  // A layout refresh resets the budget.
  precondition(!draws.enqueue(retry: current))
  let fresh = draws.begin()
  precondition(!draws.enqueue(retry: current))
  precondition(draws.enqueue(retry: fresh))

  let extent = try DesktopExtent(header: Data("SIZE".utf8) + Data([0, 2, 0, 1]))
  let slots = (0..<2).map { _ in
    UnsafeMutableRawBufferPointer.allocate(byteCount: extent.bytes, alignment: 256)
  }
  defer { slots.forEach { $0.deallocate() } }
  let decoder = try TileDecoder(buffers: slots, extent: extent)
  let unchanged = Data(count: 4)
  precondition(!decoder.canReuseImage(for: unchanged))
  rejects { try decoder.decode(unchanged, into: 0) }
  let solid = unchanged + Data([0, 0, 255, 255, 0, 0, 2, 1, 10, 20, 30, 255])
  try decoder.decode(solid, into: 0)
  precondition(decoder.canReuseImage(for: unchanged))
  precondition(!decoder.canReuseImage(for: Data(count: 3)))
  precondition(!decoder.canReuseImage(for: Data(count: 5)))
  // Skipping an unchanged image must leave both the reference and the
  // per-slot stale masks intact for a partial delta.
  let delta = unchanged + Data([0, 0, 255, 255, 1, 0, 1, 1, 90, 80, 70, 255])
  precondition(!decoder.canReuseImage(for: delta))
  try decoder.decode(delta, into: 1)
  precondition(Array(slots[1].prefix(8)) == [10, 20, 30, 255, 90, 80, 70, 255])
  print("PASS bounded Metal retries, stale callbacks, unchanged frames and partial deltas")
  try testSparseRepairs()
}

private func testSparseRepairs() throws {
  let extent = try DesktopExtent(header: Data("SIZE".utf8) + Data([0, 2, 0, 129]))
  let slots = (0..<2).map { _ in
    UnsafeMutableRawBufferPointer.allocate(byteCount: extent.bytes, alignment: 256)
  }
  defer { slots.forEach { $0.deallocate() } }
  let decoder = try TileDecoder(buffers: slots, extent: extent)
  func row(_ index: UInt8, _ blue: UInt8) -> Data {
    Data([index * 40, 0, 255, 255, 0, 0, 2, index == 2 ? 1 : 64, blue, 0, 0, 255])
  }
  let header = Data(count: 4)
  try decoder.decode(header + row(0, 1) + row(1, 2) + row(2, 3), into: 0)
  try decoder.decode(header + row(2, 4), into: 1)
  try decoder.decode(header + row(2, 5), into: 0)  // Only the clipped last row is dirty.
  try decoder.decode(header + row(0, 6), into: 1)  // The last row still needs repair.
  precondition([0, 64, 128].map { slots[1][$0 * extent.pitch] } == [6, 2, 5])
  print("PASS sparse tile rows repair the previous update outside the incoming damage")
}
