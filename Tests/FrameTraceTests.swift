import Foundation

func testFrameTrace() throws {
  precondition(FrameTrace(directory: nil) == nil)
  precondition(FrameTrace(directory: "") == nil)
  precondition(FrameTrace(directory: "relative") == nil)

  let files = FileManager.default
  let root = files.temporaryDirectory.appendingPathComponent("tidalock-trace-\(UUID().uuidString)")
  defer { try? files.removeItem(at: root) }
  let trace = FrameTrace(directory: root.path)!
  FrameRate("private,\nmetadata", trace: trace).mark(at: 1)
  trace.flush()
  precondition(!files.fileExists(atPath: trace.url.path))

  let present = FrameRate("Present", trace: trace)
  present.mark(at: 2, started: 1.75, sequence: 0)
  present.mark(at: 2, sequence: 1)  // Repeated timestamp.
  present.mark(at: 2.1, sequence: 0)  // Cached redraw.
  present.mark(at: 3, started: 3.5, sequence: 2)
  precondition(present.totals == FrameRate.Totals(count: 2, bytes: 0, seconds: 0.25, skipped: 1))
  trace.flush()
  let header = "uptime_s,stage,bytes,elapsed_s,sequence\n"
  let first = header + "2.0,Present,0,0.25,0\n3.0,Present,0,0.0,2\n"
  let csv = try String(contentsOf: trace.url, encoding: .utf8)
  precondition(csv == first)
  let attributes = try files.attributesOfItem(atPath: trace.url.path)
  precondition(attributes[.posixPermissions] as? Int == 0o600)

  // The last partial batch must reach disk even when the stream goes idle.
  FrameRate("Encode and send", trace: trace).mark(at: 4, size: 1234)
  let expected = first + "4.0,Encode and send,1234,,\n"
  let deadline = FrameRate.time + 3
  while FrameRate.time < deadline {
    if try String(contentsOf: trace.url, encoding: .utf8) == expected { break }
    Thread.sleep(forTimeInterval: 0.02)
  }
  let idle = try String(contentsOf: trace.url, encoding: .utf8)
  precondition(idle == expected)

  // An invalid destination must not interfere with the inspector or overwrite a file.
  let blocked = FrameTrace(directory: trace.url.path)!
  let capture = FrameRate("Capture", trace: blocked)
  capture.mark(at: 1)
  blocked.flush()
  capture.mark(at: 2)
  blocked.flush()
  precondition(capture.totals.count == 2)
  let unchanged = try String(contentsOf: trace.url, encoding: .utf8)
  precondition(unchanged == expected)
  print("PASS frame trace opt-in, stage filtering, accepted marks, idle flush and write failure")
}
