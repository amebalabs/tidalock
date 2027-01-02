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
  var paused = false { didSet { stop() } }
  var allowImages: Bool { UserDefaults.standard.bool(forKey: ClipboardSync.imagesPreference) }
  private(set) var images = false
  private let writer = DispatchQueue(label: "clipboard.send", qos: .userInitiated)

  init() { super.init(.clipboard, preference: ClipboardSync.preference) }

  override func changed(_ session: Session?) {
    sync.reset()
    images = false
    self.session = session
    guard let session, allowImages else { return }
    writer.async {
      do { try session.send(ClipboardSync.offer) } catch { session.wire.stop() }
    }
  }

  override func poll(_ app: Controller) {
    guard !paused else { return }
    super.poll(app)
    sendChanges()
  }

  func sendChanges() {
    guard let session, sync.changed(images: images) else { return }
    let sync = self.sync, count = sync.seen, images = self.images
    writer.async {
      guard let record = sync.read(at: count, images: images) else { return }
      do { try session.send(record) } catch { session.wire.stop() }
    }
  }

  override func serve(_ session: Session, current: @escaping () -> Bool) throws {
    var formats = ClipboardSync.Formats(allowImages: allowImages)
    while true {
      let record = try session.receive(limit: formats.receiveLimit)
      let previous = formats.images
      let content = try autoreleasepool { try formats.receive(record) }
      if formats.images != previous {
        DispatchQueue.main.async { if current() { self.images = true } }
      }
      guard let content else { continue }
      // Backpressure: don't queue an unbounded number of images behind AppKit.
      DispatchQueue.main.sync {
        if current() { self.sync.write(content) }
      }
    }
  }
}

final class FilesLink: ShareLink {
  static let preference = "transferFiles"
  static let copyPreference = "shareCopiedFiles"
  static let dropPreference = "receiveFinderDrops"
  var receiveDrops: Bool { UserDefaults.standard.bool(forKey: Self.dropPreference) }
  private var copyCount = 0
  private var transfer: FileTransfer?
  var availableCopy: UInt64? { transfer?.availableCopy }
  var shareCopies: Bool { UserDefaults.standard.bool(forKey: Self.copyPreference) }
  private(set) var received = [URL]()
  // Keep the last result in Settings; show it briefly in the menu and over the video.
  private(set) var result: String?
  private var resultShown: TimeInterval = 0

  private static let journal = URL.applicationSupportDirectory.appending(path: "Tidalock/Incoming")

  init() {
    super.init(.files, preference: Self.preference)
    DispatchQueue.global(qos: .utility).async { TransferStaging.recover(in: FilesLink.journal) }
  }

  var ready: Bool { transfer != nil }
  var busy: Bool { progress != nil }
  var progress: String? {
    if let sending = transfer?.outgoing { return "Sending \(sending.label) · \(sending.percent)%" }
    if let incoming = transfer?.incoming { return "Receiving \(incoming.label) · \(incoming.percent)%" }
    return transfer?.awaitingPaste == true ? "Waiting for copied files…" : nil
  }
  var notice: String? {
    progress ?? (ProcessInfo.processInfo.systemUptime - resultShown < 6 ? result : nil)
  }

  private func show(_ text: String) {
    result = text
    resultShown = ProcessInfo.processInfo.systemUptime
  }

  // Set once the new channel can take files, so none are queued on an old one.
  override func changed(_ session: Session?) {
    transfer = nil
    copyCount = NSPasteboard.general.changeCount
  }

  override func poll(_ app: Controller) {
    super.poll(app)
    guard let transfer, shareCopies, app.request?.info.filePaste == true else { return }
    let count = NSPasteboard.general.changeCount
    guard copyCount != count else { return }
    copyCount = count
    transfer.offer(app.clipboard.sync.fileOffer(at: count))
  }

  func setCopySharing(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: Self.copyPreference)
    copyCount = NSPasteboard.general.changeCount
    if Controller.shared.request?.info.fileSource == true {
      // Linux activation belongs to one authenticated file channel. Closing
      // also revokes a pending offer; never replay selections on reconnect.
      stop()
    } else if !enabled { transfer?.revokeCopies() }
  }

  func paste(_ id: UInt64, into folder: URL) -> Bool {
    transfer?.paste(id, into: folder) == true
  }

  override func serve(_ session: Session, current: @escaping () -> Bool) throws {
    let folder = try FileManager.default.url(
      for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let transfer = FileTransfer { [weak self] outcome in
      DispatchQueue.main.async { self?.finished(outcome) }
    }
    let active = DispatchQueue.main.sync {
      guard current() else { return false }
      if self.enabled && self.shareCopies, let info = Controller.shared.request?.info,
        info.adaptive == true, info.fileSource == true {
        transfer.enableFileSource()
      }
      self.transfer = transfer
      return true
    }
    guard active else { return }
    // AX may block. Only sample session state on main, before and after the hit test.
    func sharedDisplay() -> CGDirectDisplayID? {
      DispatchQueue.main.sync {
        let app = Controller.shared
        guard current(), self.enabled, self.receiveDrops, !app.waiting, !app.sleeping,
          !app.sessionInactive, !app.viewOnly, let host = app.host, host.controlEnabled,
          app.active === host.session, host.session.liveMac, host.readyForAudio,
          host.viewerActivity.reportedAway != true, host.display != 0, CGDisplayIsActive(host.display) != 0,
          let pair = app.pairing, pair.control, app.request?.info.key == pair.remoteKey
        else { return nil }
        return host.display
      }
    }
    try transfer.run(session, folder: folder, journal: Self.journal) { point in
      guard let display = sharedDisplay(), let target = FinderDrop.folder(at: point, on: display),
        sharedDisplay() == display else { return nil }
      return target
    }
  }

  private func finished(_ outcome: FileTransfer.Outcome) {
    switch outcome {
    case .sent(let label): show("Sent \(label)")
    case .received(let label, let saved):
      received = saved
      let folder = saved.first?.deletingLastPathComponent()
      show("Saved \(label) in \(folder?.lastPathComponent ?? "Downloads")")
      // Only bounce the Downloads stack for files actually received there.
      guard folder?.path == FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
      else { return }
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

  @discardableResult func send(_ urls: [URL], drop: CGPoint? = nil) -> Bool {
    guard let transfer, !urls.isEmpty else { return false }
    let app = Controller.shared
    let targetable = enabled && app.active?.liveMac == true && app.viewer?.surface.session === app.active
      && app.viewer?.surface.canControl == true && !app.waiting && !app.sleeping && !app.sessionInactive
    transfer.send(urls, drop: targetable ? drop : nil)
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
  private var canChangeSharing: Bool {
    active != nil && !waiting && (host?.controlEnabled ?? viewer?.surface.canControl == true)
      && settingsState.sharingReason == nil
  }

  func sharingItems(_ menu: NSMenu) {
    let pause = clipboard.paused ? "Resume Text & Image Sharing" : "Pause Text & Image Sharing"
    guard canChangeSharing else {
      // Let users pause before an automatic connection starts.
      if clipboard.enabled && pairing != nil { menu.command(pause, self, #selector(toggleClipboardPause)) }
      return
    }
    if let notice = files.notice { menu.addItem(.sectionHeader(title: notice)) }
    if files.busy { menu.command("Cancel Transfer", self, #selector(cancelTransfer)) }
    menu.command("Send Files…", self, #selector(chooseFiles))
    let board = menu.submenu(clipboard.paused ? "Clipboard (Paused)" : "Clipboard")
    // Enabling the parent restores the saved image preference as well.
    let text = clipboard.allowImages ? "Share Text & Images" : "Share Text"
    board.command(text, self, #selector(toggleTextSharing)).state = clipboard.enabled ? .on : .off
    let images = board.command("Include Images", self, #selector(toggleImageSharing))
    images.indentationLevel = 1
    images.state = clipboard.allowImages ? .on : .off
    let copies = board.command("Share Copied Files", self, #selector(toggleCopiedFiles))
    copies.state = files.shareCopies ? .on : .off
    if !files.enabled { copies.toolTip = "Turn on Transfer Files in Settings → Clipboard & Files first." }
    if clipboard.enabled || files.availableCopy != nil || !files.received.isEmpty { board.separate() }
    if clipboard.enabled { board.command(pause, self, #selector(toggleClipboardPause)) }
    if files.availableCopy != nil {
      let from = request?.info.adaptive == true ? "Omarchy" : "Other Mac"
      board.command("Paste Files from \(from)…", self, #selector(pasteFiles))
    }
    if !files.received.isEmpty { board.command("Show Received Files", self, #selector(showReceivedFiles)) }
  }

  @objc func toggleTextSharing() {
    guard canChangeSharing else { return }
    setSharing(clipboard, enabled: !clipboard.enabled)
  }
  @objc func toggleImageSharing() {
    guard canChangeSharing, clipboard.enabled else { return }
    setImageSharing(!clipboard.allowImages)
  }
  @objc func toggleCopiedFiles() {
    guard canChangeSharing, files.enabled, !files.busy else { return }
    setCopiedFiles(!files.shareCopies)
  }

  func setImageSharing(_ enabled: Bool) {
    clipboard.stop()
    UserDefaults.standard.set(enabled, forKey: ClipboardSync.imagesPreference)
    settings?.refresh()
  }

  func setCopiedFiles(_ enabled: Bool) {
    files.setCopySharing(enabled)
    settings?.refresh()
  }

  @objc func pasteFiles() {
    guard let id = files.availableCopy else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = "Paste"
    panel.message = "Choose a folder for the files copied on the other computer."
    DockIcon.activate(NSApp)
    panel.begin { [weak self] response in
      guard response == .OK, let self, let folder = panel.url else { return }
      if !self.files.paste(id, into: folder) {
        self.sendFailed("The selection changed. Copy the files again on the other computer.", pasting: true)
      }
    }
  }

  @objc func pasteFromFinder(
    _ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>
  ) {
    guard let folders = pasteboard.readObjects(forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]) as? [URL], folders.count == 1,
      (try? folders[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
      error.pointee = "Select one destination folder."; return
    }
    guard let id = files.availableCopy, files.paste(id, into: folders[0]) else {
      error.pointee = "Turn on Transfer Files and Share Copied Files, then copy files on the other computer."
      return
    }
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

  func sendFailed(_ reason: String, pasting: Bool = false) {
    DockIcon.activate(NSApp)
    let alert = NSAlert()
    alert.messageText = pasting ? "Couldn’t paste files" : "Couldn’t send files"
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
    if link === clipboard { clipboard.paused = false }
    UserDefaults.standard.set(enabled, forKey: link.preference)
    settings?.refresh()
  }
}

final class SharingPane: SettingsPane {
  private unowned let app: Controller
  private let clipboard = NSButton(checkboxWithTitle: "Share Clipboard", target: nil, action: nil)
  private let images = NSButton(checkboxWithTitle: "Include Images", target: nil, action: nil)
  private let access = NSButton(title: "Open Privacy & Security…", target: nil, action: nil)
  private lazy var clipboardNote = note()
  private let files = NSButton(checkboxWithTitle: "Transfer Files", target: nil, action: nil)
  private let copies = NSButton(checkboxWithTitle: "Share Copied Files", target: nil, action: nil)
  private let drops = NSButton(checkboxWithTitle: "Allow Option-drops into Finder folders on this Mac", target: nil, action: nil)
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
    images.target = self
    images.action = #selector(toggleImages)
    access.target = self
    access.action = #selector(openPrivacy)
    files.target = self
    files.action = #selector(toggleFiles)
    copies.target = self
    copies.action = #selector(toggleCopies)
    drops.target = self
    drops.action = #selector(toggleDrops)
    drops.toolTip = "When controlling this Mac, Option-drag files onto a Finder window or folder. Otherwise files go to Downloads."
    send.target = app
    send.action = #selector(Controller.chooseFiles)
    cancel.target = app
    cancel.action = #selector(Controller.cancelTransfer)
    let divider = NSBox()
    divider.boxType = .separator
    for item in [clipboard, images, clipboardNote, access, divider, files, copies, drops, filesNote, send, cancel] as [NSView] {
      content.addArrangedSubview(item)
    }
    divider.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
  }

  override var live: Bool { true }

  override func refresh() {
    let state = app.settingsState
    let reason = state.sharingReason
    for control in [clipboard, files] { control.isEnabled = reason == nil }
    clipboard.state = app.clipboard.enabled ? .on : .off
    images.isEnabled = clipboard.isEnabled && app.clipboard.enabled
    images.state = app.clipboard.allowImages ? .on : .off
    files.state = app.files.enabled ? .on : .off
    copies.state = app.files.shareCopies ? .on : .off
    copies.isEnabled = files.isEnabled && app.files.enabled && !app.files.busy
    drops.state = app.files.receiveDrops ? .on : .off
    drops.isEnabled = files.isEnabled && app.files.enabled && !state.linkedToOmarchy
    let problem = app.clipboard.enabled || (app.files.enabled && app.files.shareCopies)
      ? app.clipboard.sync.accessProblem : nil
    access.isHidden = problem == nil
    let sharing: String
    if app.clipboard.images {
      sharing = "Sharing text up to 8 MB and images up to 32 MB."
    } else if app.clipboard.allowImages {
      sharing = state.linkedToOmarchy ? "Sharing text. Update Tidalock on Omarchy to share images."
        : "Sharing text. To share images, turn on Include Images on both Macs."
    } else {
      sharing = "On. Copy text on either computer and paste it on the other."
    }
    let paused = app.clipboard.paused ? "Text and image sharing paused. Resume from the Tidalock menu." : nil
    set(clipboardNote, reason ?? paused ?? problem ?? text(app.clipboard, connected: sharing,
      idle: "Copy text on one computer and paste it on the other. Passwords marked private by their app aren’t sent."))
    let fileSharing: String
    if !app.files.shareCopies {
      fileSharing = "On. Drop files on the remote desktop, or choose Send Files…."
    } else if app.request?.info.fileSource == true {
      fileSharing = "Copy in Finder or on Omarchy. The other computer can request those files until the clipboard changes."
    } else if app.request?.info.filePaste != true {
      fileSharing = "Update Tidalock on the other computer to paste files copied here."
    } else {
      fileSharing = "While connected, the other computer can request files you copy in Finder until the clipboard changes."
    }
    set(filesNote, reason != nil ? "" : app.files.progress ?? app.files.result
      ?? text(app.files, connected: fileSharing,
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
  @objc private func toggleImages() { app.setImageSharing(images.state == .on) }
  @objc private func toggleCopies() { app.setCopiedFiles(copies.state == .on) }
  @objc private func toggleDrops() {
    UserDefaults.standard.set(drops.state == .on, forKey: FilesLink.dropPreference)
    app.settings?.refresh()
  }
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
