import Foundation

func testPresentation() throws {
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
}
