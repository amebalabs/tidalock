import AppKit
import OSLog

// One optional channel beside the current display session, for the clipboard
// or for files. Both computers must allow it, and the session must have control:
// a view-only viewer can neither read nor change anything here.
class ShareLink {
  enum Status: Equatable { case message(String), connected }
  let channel: SideChannel
  let preference: String
  private let worker: DispatchQueue
  private var listener: Wire?
  private var connection: Connection?
  private var retryAfter: TimeInterval = 0
  private(set) var status: Status?
  var enabled: Bool { UserDefaults.standard.bool(forKey: preference) }

  init(_ channel: SideChannel, preference: String) {
    self.channel = channel
    self.preference = preference
    worker = DispatchQueue(label: "share.\(channel.rawValue)", qos: .utility)
  }

  // Runs until the channel closes. Called on this link's worker, so the next
  // connection can't start before the last one has cleaned up.
  func serve(_ session: Session, current: @escaping () -> Bool) throws {}
  // Called on the main queue with nil once the channel has closed.
  func changed(_ session: Session?) {}

  func stop() {
    listener = nil
    status = nil
    retryAfter = 0
    guard let connection else { return }
    connection.stop()
    self.connection = nil
    changed(nil)
  }

  func poll(_ app: Controller) {
    guard enabled, let video = app.active, !app.waiting, !app.sessionInactive,
      let pair = app.pairing, let peer = app.request, peer.info.key == pair.remoteKey,
      let control = app.host?.controlEnabled ?? app.viewer?.surface.canControl
    else { stop(); return }
    guard control else {
      stop()
      status = .message("Not available in view-only sessions.")
      return
    }
    guard connection == nil, ProcessInfo.processInfo.systemUptime >= retryAfter else { return }
    // Omarchy opens every connection itself, whichever desktop is shown, and
    // stops announcing itself once connected.
    let omarchy = peer.info.adaptive == true
    let listening = omarchy || app.host != nil
    if !omarchy {
      guard let current = app.discovery.peer, current.ip == peer.ip,
        current.info.key == pair.remoteKey,
        (channel == .clipboard ? current.info.clipboard : current.info.files) == true
      else {
        listener = nil
        status = .message("Turn this on in Tidalock on the other Mac too.")
        return
      }
    }
    var accepted: Wire?
    if listening {
      if listener == nil, let ip = try? bridgeAddress() {
        listener = try? Wire.connect(ip, listen: true, port: channel.port)
      }
      guard let (wire, ip) = listener?.incoming(), ip == peer.ip else {
        if status == nil {
          status = .message(omarchy
            ? "Waiting for Omarchy. If this doesn’t change, update Tidalock there." : "Connecting…")
        }
        return
      }
      accepted = wire
    }
    let incoming = accepted
    let identity = app.discovery.identity
    let attempt = Connection()
    let channel = self.channel
    connection = attempt
    status = .message("Connecting…")
    worker.async {
      do {
        let wire = try incoming ?? Wire.connect(peer.ip, listen: false, port: channel.port)
        try attempt.attach(wire)
        let session = try Session(wire, identity: identity, peer: peer.info.key, host: listening,
                                  boundTo: video, channel: channel)
        DispatchQueue.main.async {
          guard self.connection === attempt else { return }
          self.status = .connected
          self.changed(session)
        }
        try self.serve(session) { self.connection === attempt }
      } catch {
        Logger().info(
          "\(channel.rawValue, privacy: .public) channel stopped: \(error.localizedDescription, privacy: .private)")
      }
      attempt.stop()
      DispatchQueue.main.async {
        guard self.connection === attempt else { return }
        self.connection = nil
        self.changed(nil)
        self.retryAfter = ProcessInfo.processInfo.systemUptime + 1
        self.status = .message("Interrupted · Retrying…")
      }
    }
  }
}

final class ClipboardLink: ShareLink {
  let sync = ClipboardSync()
  private var session: Session?
  private let writer = DispatchQueue(label: "clipboard.send", qos: .userInitiated)

  init() { super.init(.clipboard, preference: ClipboardSync.preference) }

  override func changed(_ session: Session?) {
    // Only text copied from now on is sent.
    if session != nil { _ = sync.changed() }
    self.session = session
  }

  override func poll(_ app: Controller) {
    super.poll(app)
    sendChanges()
  }

  func sendChanges() {
    guard let session, sync.changed() else { return }
    let sync = self.sync
    writer.async {
      guard let record = sync.read() else { return }
      do { try session.send(record) } catch { session.wire.stop() }
    }
  }

  override func serve(_ session: Session, current: @escaping () -> Bool) throws {
    while true {
      guard let text = try ClipboardSync.parse(session.receive(limit: ClipboardSync.limit + 1))
      else { continue }
      DispatchQueue.main.async {
        if current() { self.sync.write(text) }
      }
    }
  }
}

final class FilesLink: ShareLink {
  static let preference = "transferFiles"
  private var transfer: FileTransfer?
  private(set) var received = [URL]()
  // The last result stays in the menu and settings, and briefly over the video.
  private(set) var result: String?
  private var resultShown: TimeInterval = 0

  init() { super.init(.files, preference: Self.preference) }

  var ready: Bool { transfer != nil }
  var busy: Bool { progress != nil }
  var progress: String? {
    if let sending = transfer?.outgoing { return "Sending \(sending.label) · \(sending.percent)%" }
    if let incoming = transfer?.incoming { return "Receiving \(incoming.label) · \(incoming.percent)%" }
    return nil
  }
  var notice: String? {
    progress ?? (ProcessInfo.processInfo.systemUptime - resultShown < 6 ? result : nil)
  }

  private func show(_ text: String) {
    result = text
    resultShown = ProcessInfo.processInfo.systemUptime
  }

  // Set once the new channel can take files, so none are queued on an old one.
  override func changed(_ session: Session?) { transfer = nil }

  override func serve(_ session: Session, current: @escaping () -> Bool) throws {
    let folder = try FileManager.default.url(
      for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let transfer = FileTransfer { [weak self] outcome in
      DispatchQueue.main.async { self?.finished(outcome) }
    }
    DispatchQueue.main.async { if current() { self.transfer = transfer } }
    try transfer.run(session, folder: folder)
  }

  private func finished(_ outcome: FileTransfer.Outcome) {
    switch outcome {
    case .sent(let label): show("Sent \(label)")
    case .received(let label, let saved):
      received = saved
      show("Saved \(label) in Downloads")
      // Bounces the Downloads stack in the Dock.
      for url in saved {
        DistributedNotificationCenter.default().post(
          name: .init("com.apple.DownloadFileFinished"), object: url.resolvingSymlinksInPath().path)
      }
    case .failed(let reason, let sending):
      show((sending ? "Couldn’t send files. " : "Couldn’t receive files. ") + reason)
      // Without a viewer in front, nothing else would say that a send failed.
      if sending, !NSApp.isActive { Controller.shared.sendFailed(reason) }
    case .cancelled: show("Transfer cancelled")
    }
  }

  @discardableResult func send(_ urls: [URL]) -> Bool {
    guard let transfer, !urls.isEmpty else { return false }
    transfer.send(urls)
    return true
  }
  func cancel() { transfer?.cancel() }

  var problem: String {
    if !enabled { return "Turn on Transfer Files in Settings → Clipboard & Files." }
    if case .message(let text) = status { return text }
    return "Connect to the other computer first."
  }
  func explainDrop() { show("Can’t send files yet. " + problem) }
}

extension Controller {
  func fileItems(_ menu: NSMenu) {
    guard active != nil, !waiting, host?.controlEnabled ?? viewer?.surface.canControl == true else { return }
    if let progress = files.progress {
      menu.addItem(withTitle: progress, action: nil, keyEquivalent: "")
      menu.command("Cancel Transfer", self, #selector(cancelTransfer))
    } else if let result = files.result {
      menu.addItem(withTitle: result, action: nil, keyEquivalent: "")
    }
    menu.command("Send Files…", self, #selector(chooseFiles))
    if !files.received.isEmpty {
      menu.command("Show Received Files", self, #selector(showReceivedFiles))
    }
    menu.addItem(.separator())
  }

  @objc func chooseFiles() {
    guard files.ready else {
      showSharingPanel()
      return
    }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.prompt = "Send"
    panel.message = "Choose files or folders to send to \(request?.info.name ?? "the other computer")."
    DockIcon.activate(NSApp)
    panel.begin { [weak self] response in
      guard response == .OK, let self else { return }
      if !files.send(panel.urls) { files.explainDrop() }
    }
  }
  // Finder's "Send with Tidalock", declared under NSServices in Info.plist.
  @objc func sendFromFinder(
    _ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>
  ) {
    let urls = pasteboard.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    guard !urls.isEmpty, !files.send(urls) else { return }
    // Let Finder finish its request before showing an alert.
    DispatchQueue.main.async { self.sendFailed(self.files.problem) }
  }

  func sendFailed(_ reason: String) {
    DockIcon.activate(NSApp)
    let alert = NSAlert()
    alert.messageText = "Couldn’t send files"
    alert.informativeText = reason
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Settings…")
    if alert.runModal() == .alertSecondButtonReturn { showSharingPanel() }
  }

  @objc func cancelTransfer() { files.cancel() }
  @objc func showReceivedFiles() {
    NSWorkspace.shared.activateFileViewerSelecting(files.received)
  }

  func setSharing(_ link: ShareLink, enabled: Bool) {
    link.stop()
    UserDefaults.standard.set(enabled, forKey: link.preference)
    settings?.refresh()
  }
}

final class SharingPane: SettingsPane {
  private unowned let app: Controller
  private let clipboard = NSButton(checkboxWithTitle: "Share Clipboard", target: nil, action: nil)
  private let access = NSButton(title: "Open Privacy & Security…", target: nil, action: nil)
  private lazy var clipboardNote = note()
  private let files = NSButton(checkboxWithTitle: "Transfer Files", target: nil, action: nil)
  private lazy var filesNote = note()
  private let send = NSButton(title: "Send Files…", target: nil, action: nil)
  private let cancel = NSButton(title: "Cancel Transfer", target: nil, action: nil)

  init(_ app: Controller) {
    self.app = app
    super.init(.sharing)
  }
  required init?(coder: NSCoder) { nil }

  override func loadView() {
    super.loadView()
    clipboard.target = self
    clipboard.action = #selector(toggleClipboard)
    access.target = self
    access.action = #selector(openPrivacy)
    files.target = self
    files.action = #selector(toggleFiles)
    send.target = app
    send.action = #selector(Controller.chooseFiles)
    cancel.target = app
    cancel.action = #selector(Controller.cancelTransfer)
    let divider = NSBox()
    divider.boxType = .separator
    for item in [clipboard, clipboardNote, access, divider, files, filesNote, send, cancel] as [NSView] {
      content.addArrangedSubview(item)
    }
    divider.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
  }

  override var live: Bool { true }

  override func refresh() {
    let reason = app.settingsState.sharingReason
    for control in [clipboard, files] { control.isEnabled = reason == nil }
    clipboard.state = app.clipboard.enabled ? .on : .off
    files.state = app.files.enabled ? .on : .off
    let problem = app.clipboard.enabled ? app.clipboard.sync.accessProblem : nil
    access.isHidden = problem == nil
    set(clipboardNote, reason ?? problem ?? text(app.clipboard, connected: "On. Copy text on either computer and paste it on the other.",
      idle: "Copy text on one computer and paste it on the other. Passwords marked private by their app aren’t sent."))
    set(filesNote, reason != nil ? "" : app.files.progress ?? app.files.result
      ?? text(app.files, connected: "On. Drop files on the remote desktop, or choose Send Files….",
        idle: "Send files and folders of any size. They arrive in the other computer’s Downloads folder."))
    filesNote.isHidden = reason != nil
    send.isEnabled = app.files.ready
    cancel.isHidden = !app.files.busy
  }

  private func text(_ link: ShareLink, connected: String, idle: String) -> String {
    switch link.status {
    case .connected: return connected
    case .message(let text): return text
    case nil: return idle
    }
  }
  private func set(_ field: NSTextField, _ text: String) {
    if field.stringValue != text { field.stringValue = text }
  }

  @objc private func toggleClipboard() { app.setSharing(app.clipboard, enabled: clipboard.state == .on) }
  @objc private func toggleFiles() {
    app.setSharing(app.files, enabled: files.state == .on)
    guard files.state == .on else { return }
    // Let macOS ask for access to Downloads now, not in the middle of a transfer.
    DispatchQueue.global(qos: .utility).async {
      guard let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
      else { return }
      _ = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
    }
  }
  @objc private func openPrivacy() {
    NSWorkspace.shared.open(
      URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard")!)
  }
}
