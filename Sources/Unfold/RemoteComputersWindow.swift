import AppKit

/// A separate, user-operated console. Opening it, picking a host and editing
/// a command are all inert. No SSH output enters a chat without Add to Chat.
@MainActor
final class RemoteComputersWindow: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    let address = NSTextField()
    let port = NSTextField()
    let computers = ThemedPopUpButton(frame: .zero, pullsDown: true)
    let directory = NSTextField()
    let editor = NSTextView()
    let output = NSTextView()
    let status = NSTextField(wrappingLabelWithString: "")
    let result = NSTextField(labelWithString: "")
    let connectButton = ThemedButton(title: "Connect", target: nil, action: nil)
    let runButton = ThemedButton(title: "Run", target: nil, action: nil)
    let chatButton = ThemedButton(title: "Add to Chat", target: nil, action: nil)
    private let clearButton = ThemedButton(title: "Clear", target: nil, action: nil)
    private lazy var copyButton = CopyFeedbackButton(text: "") { [weak self] _ in
        guard let self else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(self.selectedOutput, forType: .string)
    }
    private let recent: RecentComputers
    private let makeSSH: @MainActor (RemoteComputer) -> RemoteSSH
    private let aliases: () -> [RemoteComputer]
    private var ssh: RemoteSSH?
    private var transcriptHost: RemoteComputer?
    private var startTime: ContinuousClock.Instant?
    private var styleObserver: NSObjectProtocol?
    var addToChat: ((String) -> Void)?
    var state: RemoteSSH.State { ssh?.state ?? .disconnected }
    var hasActiveWork: Bool { state == .connecting || state == .running || state == .stopping }
    private static let guidance = "Use an SSH key or agent. For a new computer, verify its host key in Terminal first."
    private static let mono = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)

    init(defaults: UserDefaults?, aliases: @escaping () -> [RemoteComputer] = RemoteComputer.configured,
         makeSSH: @escaping @MainActor (RemoteComputer) -> RemoteSSH = { RemoteSSH(computer: $0) }) {
        self.recent = RecentComputers(defaults: defaults)
        self.aliases = aliases
        self.makeSSH = makeSSH
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 570),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        panel.title = "Remote Computers"
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.contentMinSize = NSSize(width: 590, height: 440)
        super.init(window: panel)
        panel.delegate = self
        buildLayout(in: panel)
        panel.center()
        applyStyle()
        styleObserver = NotificationCenter.default.addObserver(forName: InterfaceStyle.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyStyle() }
        }
        if let first = recent.computers.first { fill(first) }
        setStatus(Self.guidance)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("Not implemented") }
    deinit { if let styleObserver { NotificationCenter.default.removeObserver(styleObserver) } }

    private func applyStyle() {
        window?.appearance = InterfaceStyle.current.appearance
        if let content = window?.contentView { InterfaceTypography.apply(to: content) }
    }

    override func showWindow(_ sender: Any?) {
        reloadComputers()
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
        window?.makeFirstResponder(state == .disconnected ? address : editor)
    }

    func review(_ command: String) {
        guard !hasActiveWork else { return }
        editor.insertText(command, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        editor.scrollToBeginningOfDocument(nil)
        window?.makeFirstResponder(state == .connected ? editor : address)
    }

    private func buildLayout(in panel: NSWindow) {
        let surface = WorkspaceSurface()
        panel.contentView = surface

        func label(_ name: String) -> NSTextField {
            let field = NSTextField(labelWithString: name)
            field.font = Typography.interfaceEmphasis
            field.textColor = FeedPalette.text
            field.setContentCompressionResistancePriority(.required, for: .horizontal)
            return field
        }

        func row(_ views: [NSView]) -> NSStackView {
            let stack = NSStackView(views: views)
            stack.orientation = .horizontal; stack.alignment = .centerY; stack.spacing = 8
            stack.detachesHiddenViews = false
            return stack
        }

        for (field, name, example) in [(address, "Computer", "user@host or SSH alias"),
                                       (port, "Port", "Auto"), (directory, "Remote folder", "Home folder")] {
            field.setAccessibilityLabel(name)
            field.placeholderString = example
            field.font = Typography.interface
            field.bezelStyle = .roundedBezel
            field.lineBreakMode = .byTruncatingMiddle
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for field in [address, port] {
            field.target = self; field.action = #selector(connect)
        }
        port.toolTip = "Leave blank to use the port from your SSH configuration."
        directory.toolTip = "Start each command in this folder. Paths can be absolute or relative to your remote home."
        computers.setAccessibilityLabel("Choose a recent computer or SSH alias")
        computers.font = Typography.interface
        computers.menu?.autoenablesItems = false
        for (button, action) in [(connectButton, #selector(connect)), (runButton, #selector(runOrStop)),
                                 (clearButton, #selector(clearOutput)), (chatButton, #selector(insertOutput))] {
            button.target = self; button.action = action; button.bezelStyle = .rounded
            button.font = Typography.interface
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        chatButton.toolTip = "Append the selection or the whole log to the focused chat draft without sending."
        copyButton.toolTip = "Copy the selection or the whole log."
        status.font = Typography.caption
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        result.font = Typography.counter
        result.lineBreakMode = .byTruncatingTail
        result.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let computerLabel = label("Computer"), folderLabel = label("Remote folder")
        let destination = row([computerLabel, address, computers, label("Port"), port, connectButton])
        let folder = row([folderLabel, directory])
        let hint = NSTextField(labelWithString: "Each run starts a fresh shell.")
        hint.font = Typography.caption; hint.textColor = FeedPalette.muted
        let commandRow = row([label("Command"), hint, NSView(), runButton])
        let outputRow = row([label("Output"), result, NSView(), clearButton, copyButton, chatButton])
        let commandArea = textArea(editor, name: "Remote command", editable: true)
        let outputArea = textArea(output, name: "Remote command output", editable: false)
        editor.delegate = self
        output.delegate = self
        editor.setAccessibilityHelp("Type a shell command. Press Command-Return to run. Return adds a line.")
        let views: [NSView] = [destination, status, folder, commandRow, commandArea, outputRow, outputArea]
        let layout = NSStackView(views: views)
        layout.orientation = .vertical; layout.alignment = .leading; layout.spacing = 8
        layout.setCustomSpacing(16, after: status)
        layout.setCustomSpacing(16, after: folder)
        layout.setCustomSpacing(16, after: commandArea)
        layout.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(layout)
        for view in views { view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true }
        let editorHeight = commandArea.heightAnchor.constraint(equalTo: layout.heightAnchor, multiplier: 0.24)
        editorHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 20),
            layout.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -20),
            layout.topAnchor.constraint(equalTo: surface.topAnchor, constant: 16),
            layout.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -20),
            computerLabel.widthAnchor.constraint(equalTo: folderLabel.widthAnchor),
            port.widthAnchor.constraint(equalToConstant: 66),
            address.widthAnchor.constraint(greaterThanOrEqualToConstant: 130),
            connectButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 100),
            runButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 100),
            commandArea.heightAnchor.constraint(greaterThanOrEqualToConstant: 74), editorHeight,
            outputArea.heightAnchor.constraint(greaterThanOrEqualToConstant: 90)
        ])
        panel.initialFirstResponder = address
        panel.autorecalculatesKeyViewLoop = false
        let controls: [NSView] = [address, computers, port, connectButton, directory, editor, runButton,
                                  output, clearButton, copyButton, chatButton]
        for (view, next) in zip(controls, controls.dropFirst() + [address]) { view.nextKeyView = next }
    }

    private func textArea(_ view: NSTextView, name: String, editable: Bool) -> NSScrollView {
        view.isRichText = false; view.importsGraphics = false
        view.isEditable = editable; view.isSelectable = true; view.allowsUndo = editable
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.font = Self.mono; view.textColor = FeedPalette.text
        view.insertionPointColor = FeedPalette.text
        view.backgroundColor = editable ? FeedPalette.input : FeedPalette.canvas
        view.textContainerInset = NSSize(width: 8, height: 10)
        view.isHorizontallyResizable = false; view.isVerticallyResizable = true
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [.width]
        view.setAccessibilityLabel(name)
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.backgroundColor = view.backgroundColor
        scroll.documentView = view
        return scroll
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertTab(_:)): window?.selectKeyView(following: textView)
        case #selector(NSResponder.insertBacktab(_:)): window?.selectKeyView(preceding: textView)
        default: return false
        }
        return true
    }

    private func reloadComputers() {
        computers.removeAllItems()
        computers.addItem(withTitle: "Choose")
        func group(_ name: String, _ entries: [RemoteComputer]) {
            guard !entries.isEmpty else { return }
            computers.menu?.addItem(.separator())
            computers.menu?.addItem(.sectionHeader(title: name))
            for computer in entries {
                let item = NSMenuItem(title: computer.title, action: #selector(pick(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = computer
                computers.menu?.addItem(item)
            }
        }
        let saved = recent.computers
        group("Recent", saved)
        group("SSH Config", aliases().filter { !saved.contains($0) })
        if !saved.isEmpty {
            computers.menu?.addItem(.separator())
            computers.menu?.addItem(withTitle: "Clear Recent Computers", action: #selector(clearRecent), keyEquivalent: "").target = self
        }
        refresh()
    }

    @objc private func pick(_ sender: NSMenuItem) {
        guard state == .disconnected, let computer = sender.representedObject as? RemoteComputer else { return }
        fill(computer)
        setStatus(Self.guidance)
        window?.makeFirstResponder(address)
    }

    private func fill(_ computer: RemoteComputer) {
        address.stringValue = computer.address
        port.stringValue = computer.portText
    }

    @objc private func clearRecent() {
        recent.clear()
        reloadComputers()
    }

    @objc private func connect() {
        if state != .disconnected { disconnect(); return }
        do {
            let computer = try RemoteComputer(address: address.stringValue, port: port.stringValue)
            let connection = makeSSH(computer)
            connection.onEvent = { [weak self] event in self?.handle(event) }
            try connection.connect()
            ssh = connection
            fill(computer)
            if transcriptHost != computer { clearOutput() }
            transcriptHost = computer
            setStatus("Connecting to \(computer.title)…")
            refresh()
        } catch { show(error) }
    }

    func disconnect() {
        ssh?.disconnect()
        ssh = nil
    }

    private func handle(_ event: RemoteSSH.Event) {
        guard let ssh else { return }
        switch event {
        case .connected:
            recent.remember(ssh.computer)
            setStatus("Connected to \(ssh.computer.title)", color: FeedPalette.green)
            window?.makeFirstResponder(editor)
        case .output(let text):
            append(text)
            return
        case .finished(let code):
            let detail = code == 255 ? "Exit 255 · Check SSH and the command" : "Exit \(code)"
            finish(detail, color: code == 0 ? FeedPalette.green : FeedPalette.red)
        case .interrupted:
            finish("Interrupted", color: FeedPalette.muted)
        case .disconnected(let message):
            if startTime != nil { finish("Disconnected", color: FeedPalette.red) }
            setStatus(message ?? "Disconnected", color: message == nil ? FeedPalette.muted : FeedPalette.red)
            reloadComputers()
            window?.makeFirstResponder(address)
        }
        refresh()
    }

    private func show(_ error: Error) {
        if let input = error as? RemoteComputer.InputError {
            switch input {
            case .address: window?.makeFirstResponder(address)
            case .port: window?.makeFirstResponder(port)
            case .directory: window?.makeFirstResponder(directory)
            case .emptyCommand, .command, .tooLong: window?.makeFirstResponder(editor)
            }
        }
        setStatus(error.localizedDescription, color: FeedPalette.red)
    }

    private func setStatus(_ message: String, color: NSColor = FeedPalette.muted) {
        status.stringValue = message
        status.textColor = color
        announce(message)
    }

    private func announce(_ message: String) {
        if window?.isKeyWindow == true {
            NSAccessibility.post(element: status, notification: .announcementRequested,
                                 userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    private func refresh() {
        let idle = state == .disconnected
        let busy = state == .running || state == .stopping
        address.isEnabled = idle
        port.isEnabled = idle
        computers.isEnabled = idle && computers.numberOfItems > 1
        connectButton.title = idle ? "Connect" : state == .connecting ? "Cancel" : "Disconnect"
        connectButton.isEnabled = !busy
        directory.isEnabled = !busy
        editor.isEditable = !busy
        runButton.isEnabled = state == .connected || state == .running
        runButton.title = busy ? (state == .running ? "Stop  ⌘." : "Stopping…") : "Run  ⌘↩"
        runButton.keyEquivalent = busy ? "" : "\r"
        runButton.keyEquivalentModifierMask = .command
        runButton.bezelColor = busy ? nil : .controlAccentColor
        runButton.setAccessibilityLabel(busy ? "Stop remote command" : "Run remote command")
        updateOutputControls()
    }

    @objc private func runOrStop() {
        if state == .running { interrupt(); return }
        guard state == .connected, let ssh else { return }
        do {
            let text = editor.string
            try ssh.run(text, directory: directory.stringValue)
            startTime = .now
            let folder = directory.stringValue.isEmpty ? "~" : directory.stringValue
            let spacer = output.string.isEmpty ? "" : "\n"
            append("\(spacer)\(ssh.computer.title) · \(folder)\n$ \(text)\n", color: FeedPalette.blue)
            setStatus("Connected to \(ssh.computer.title)", color: FeedPalette.green)
            result.stringValue = "Running…"
            result.textColor = FeedPalette.muted
            refresh()
        } catch { show(error) }
    }

    func interrupt() {
        if state == .connecting { disconnect(); return }
        guard state == .running else { return }
        ssh?.stop()
        result.stringValue = "Stopping…"
        refresh()
    }

    private func finish(_ detail: String, color: NSColor) {
        let elapsed = startTime.map { " · " + $0.duration(to: .now).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))) } ?? ""
        startTime = nil
        result.stringValue = detail + elapsed
        result.toolTip = result.stringValue
        result.textColor = color
        append((output.string.hasSuffix("\n") ? "" : "\n") + result.stringValue + "\n", color: color)
        announce(result.stringValue)
    }

    private func append(_ text: String, color: NSColor = FeedPalette.text) {
        guard let storage = output.textStorage else { return }
        let follow = output.selectedRange().length == 0 && output.visibleRect.maxY >= output.bounds.maxY - 4
        storage.beginEditing()
        storage.append(NSAttributedString(string: text, attributes: [.font: Self.mono, .foregroundColor: color]))
        if storage.length > 256_000 {
            let range = (storage.string as NSString).rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: storage.length - 192_000))
            storage.replaceCharacters(in: range, with: "… Earlier output omitted …\n")
        }
        storage.endEditing()
        if follow { output.scrollToEndOfDocument(nil) }
        updateOutputControls()
    }

    private func updateOutputControls() {
        let hasOutput = output.textStorage?.length ?? 0 > 0
        clearButton.isEnabled = hasOutput && !hasActiveWork
        copyButton.isEnabled = hasOutput
        chatButton.isEnabled = hasOutput && addToChat != nil
    }

    @objc func clearOutput() {
        output.string = ""
        result.stringValue = ""
        result.toolTip = nil
        updateOutputControls()
    }

    private var selectedOutput: String {
        let range = output.selectedRange()
        return range.length > 0 ? (output.string as NSString).substring(with: range) : output.string
    }

    @objc private func insertOutput() {
        guard let transcriptHost else { return }
        addToChat?("SSH output from \(transcriptHost.title)\n\n    " + selectedOutput.replacingOccurrences(of: "\n", with: "\n    "))
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard state == .running || state == .stopping else { return true }
        let alert = NSAlert()
        alert.messageText = "Disconnect while a command is running?"
        alert.informativeText = "Closing this window ends SSH. Some processes may keep running on the remote computer."
        alert.addButton(withTitle: "Keep Open")
        alert.addButton(withTitle: "Disconnect and Close")
        alert.beginSheetModal(for: sender) { [weak sender] response in
            if response == .alertSecondButtonReturn { sender?.close() }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        disconnect()
        clearOutput()
        editor.string = ""
        directory.stringValue = ""
        window?.undoManager?.removeAllActions()
        transcriptHost = nil
    }
}
