import CryptoKit
import Foundation

func transportStallTests() throws {
  enum Pause { case idle, header, payload, continuation }
  let first = Curve25519.KeyAgreement.PrivateKey()
  let second = Curve25519.KeyAgreement.PrivateKey()
  for pause in [Pause.idle, .header, .payload, .continuation] {
    var fds: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let one = Wire(fd: fds[0])
    let two = Wire(fd: fds[1])
    let readerReady = DispatchSemaphore(value: 0)
    let readFinished = DispatchSemaphore(value: 0)
    let sent = DispatchSemaphore(value: 0)
    let frame = Data([1, 2, 3, 4])
    DispatchQueue.global().async {
      do {
        let host = try Session(
          one, identity: first, peer: second.publicKey.rawRepresentation, host: true, offerRate: 60)
        precondition(readerReady.wait(timeout: .now() + 3) == .success)
        switch pause {
        case .idle:
          // No changes to display for longer than two receive timeouts.
          Thread.sleep(forTimeInterval: 0.3)
          try host.send(frame)
        case .header: try one.send(Data([0, 0]))
        case .payload: try one.send(Data([0, 0, 0, 32, 1, 2]))
        case .continuation: try host.send(Data(repeating: 42, count: Session.chunkBytes))
        }
        sent.signal()
      } catch { fatalError("Test sender failed: \(error)") }
    }
    let viewer = try Session(
      two, identity: second, peer: first.publicKey.rawRepresentation, host: false, offerRate: 60)
    try two.readTimeout(milliseconds: 100)
    DispatchQueue.global().async {
      readerReady.signal()
      do {
        let image = try viewer.receiveFrame()
        precondition(pause == .idle && image == frame)
      } catch Fault.closed {
        precondition(pause != .idle)
      } catch { fatalError("Unexpected receive error: \(error)") }
      readFinished.signal()
    }
    // Keep the sending socket open. EOF would mask a missing deadline.
    withExtendedLifetime(one) {
      precondition(sent.wait(timeout: .now() + 3) == .success)
      precondition(readFinished.wait(timeout: .now() + 3) == .success)
    }
  }
  print("PASS idle stream resumes, stalled headers, bodies and frame continuations time out")
}
