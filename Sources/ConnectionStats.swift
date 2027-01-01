import Darwin
import Foundation

extension Wire {
  // Darwin reports smoothed TCP round trip in whole milliseconds. This is
  // neither the frame acknowledgement time nor an input-to-screen measurement.
  var tcpRoundTrip: UInt32? {
    var info = tcp_connection_info()
    var size = socklen_t(MemoryLayout.size(ofValue: info))
    guard getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &size) == 0,
      size == MemoryLayout.size(ofValue: info), info.tcpi_srtt > 0 else { return nil }
    return info.tcpi_srtt
  }
}

struct ConnectionStats {
  enum Role: String { case viewer = "Viewing", host = "Sharing" }
  let role: Role
  let width: Int
  let height: Int
  let localRefresh: Double?
  let control: Bool
  let tiled: Bool
  let video: FrameRate.Totals
  let feedback: FrameRate.Totals
  let tcpMilliseconds: UInt32?
  let time: TimeInterval

  struct Rate {
    let fps: Int
    let megabits: Double
    let milliseconds: Double?

    init(_ total: FrameRate.Totals, since prior: FrameRate.Totals, duration: TimeInterval) {
      let count = total.count - prior.count
      fps = Int((Double(count) / duration).rounded())
      megabits = Double(total.bytes - prior.bytes) * 8 / duration / 1_000_000
      milliseconds = count > 0 ? (total.seconds - prior.seconds) * 1000 / Double(count) : nil
    }
  }

  // Only include measured pipeline stages. This is also the allowlist for
  // the copied report: never include peer names, addresses or user content.
  func rows(since previous: Self?) -> [(String, String)] {
    var transfer: Rate?, response: Rate?
    if let previous, previous.role == role, previous.width == width, previous.height == height,
      time > previous.time, video.count >= previous.video.count,
      feedback.count >= previous.feedback.count {
      let duration = time - previous.time
      transfer = Rate(video, since: previous.video, duration: duration)
      response = Rate(feedback, since: previous.feedback, duration: duration)
    }
    func fps(_ rate: Rate?) -> String { rate.map { "\($0.fps) fps" } ?? "—" }
    func delay(_ rate: Rate?) -> String {
      rate?.milliseconds.map { String(format: "%.2f ms", $0) } ?? "—"
    }
    var rows = [
      ("Session", role.rawValue + (control ? " · Control" : " · View only")),
      ("Stream", "\(width) × \(height)"),
      ("Local display mode", localRefresh.flatMap { $0 > 0 ? String(format: "%.1f Hz", $0) : nil } ?? "—"),
      ("Encoding", tiled ? "Lossless tiles" : "Legacy bands"),
      ("Video payload", transfer.map { String(format: "%.1f Mbps", $0.megabits) } ?? "—"),
      ("TCP round trip", tcpMilliseconds.map { "\($0) ms" } ?? "—"),
    ]
    switch role {
    case .viewer:
      rows += [("Decoded", fps(transfer)), ("Presented", fps(response)),
               ("Skipped locally (session)", String(feedback.skipped)),
               ("Decode stage", delay(transfer)), ("Decode to presentation", delay(response))]
    case .host:
      rows += [("Sent", fps(transfer)), ("Encode and send", delay(transfer))]
      if tiled { rows.append(("Capture to decode ACK", delay(response))) }
    }
    return rows
  }
}
