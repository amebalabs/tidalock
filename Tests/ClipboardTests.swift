import AppKit

func clipboardTests() throws {
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  func copy(_ text: String, _ extra: [String] = []) {
    board.clearContents()
    board.setString(text, forType: .string)
    for type in extra { board.setData(Data(), forType: .init(type)) }
  }
  copy("before connecting")
  let sync = ClipboardSync(board)
  precondition(!sync.changed())

  copy("héllo 👋\n")
  precondition(sync.changed() && !sync.changed())
  let record = sync.read()!
  let text = try ClipboardSync.parse(record)
  precondition(text == "héllo 👋\n")

  // Received text is not sent back, even if a clipboard manager stores it again.
  sync.write("from the other computer")
  precondition(board.string(forType: .string) == "from the other computer" && !sync.changed())
  copy("from the other computer")
  precondition(sync.changed() && sync.read() == nil)
  copy("something new")
  precondition(sync.changed() && sync.read() != nil)

  for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
               "com.apple.is-remote-clipboard"] {
    copy("secret", [type])
    precondition(!sync.changed() && sync.read() == nil)
  }
  // Copying text again after something else must reach the other computer.
  copy("something new")
  precondition(sync.changed() && sync.read() != nil)
  board.clearContents()
  board.writeObjects([URL(fileURLWithPath: "/tmp/file.txt") as NSURL])
  precondition(!sync.changed())

  precondition(ClipboardSync.record("") == nil)
  precondition(ClipboardSync.record(String(repeating: "a", count: ClipboardSync.limit)) != nil)
  precondition(ClipboardSync.record(String(repeating: "a", count: ClipboardSync.limit + 1)) == nil)
  let unknown = try ClipboardSync.parse(Data([200, 1]))
  precondition(unknown == nil)
  rejects { _ = try ClipboardSync.parse(Data()) }
  rejects { _ = try ClipboardSync.parse(Data([1, 0xff, 0xfe])) }
  print("PASS clipboard text, echoes, passwords, files, size limit and invalid records")
}
