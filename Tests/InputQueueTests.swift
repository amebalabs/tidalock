import Foundation

func testInputQueue() throws {
  // Hold the writer to simulate a slow peer without relying on scheduler timing.
  let resume = DispatchSemaphore(value: 0)
  let done = DispatchSemaphore(value: 0)
  var packets: [Data] = []
  let queue = InputQueue(send: { packets.append($0) }, onError: { fatalError("\($0)") })
  queue.async { precondition(resume.wait(timeout: .now() + 5) == .success) }
  for index in 1...1000 {
    queue.submit(Input(kind: .move, x: Double(index) / 1000, y: 0.25, dx: 1, dy: -0.5))
  }
  queue.submit(Session.decoded)
  queue.submit(Input(kind: .move, x: 0.4, dx: 4))
  queue.submit(Input(kind: .down))
  queue.submit(Input(kind: .drag, dx: 2))
  queue.submit(Input(kind: .drag, dx: 3))
  queue.submit(Input(kind: .up))
  queue.submit(Input(kind: .move, dx: 5))
  queue.submit(Input(kind: .move, flags: 1, dx: 6))
  queue.submit(Input(kind: .move, button: 1, flags: 1, dx: 7))
  queue.submit(Input(kind: .move, button: 1, flags: 1, dx: 8, physicalKeys: true))
  queue.submit(Input(kind: .release))
  queue.submit(Input(kind: .move, dx: 65536))
  queue.submit(Input(kind: .move, dx: 1))
  queue.async { done.signal() }
  resume.signal()
  precondition(done.wait(timeout: .now() + 5) == .success)

  precondition(packets.count == 14 && packets[1] == Session.decoded)
  packets.remove(at: 1)
  let decoder = JSONDecoder()
  let inputs = try packets.map { try decoder.decode(Input.self, from: $0) }
  precondition(inputs.allSatisfy { $0.valid })
  precondition(inputs.map { $0.kind } == [
    .move, .move, .down, .drag, .drag, .up, .move, .move, .move, .move, .release, .move, .move,
  ])
  precondition(inputs[0].x == 1 && inputs[0].y == 0.25 && inputs[0].dy == -500)
  precondition(inputs.map { $0.dx } == [1000, 4, 0, 2, 3, 0, 5, 6, 7, 8, 0, 65536, 1])
  precondition(inputs[8].physicalKeys == nil && inputs[9].physicalKeys == true)
  print("PASS queued mouse moves preserve distance, ACK order, drag, button and modifier boundaries")
}
