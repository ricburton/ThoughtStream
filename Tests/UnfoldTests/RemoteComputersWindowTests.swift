import AppKit
import XCTest
@testable import ThoughtStream

final class RemoteComputersWindowTests: XCTestCase {
    @MainActor
    private func preview(_ console: RemoteComputersWindow, _ name: String) throws {
        let window = try XCTUnwrap(console.window)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        for view in [console.address, console.port, console.computers, console.directory, console.status,
                     console.connectButton, console.runButton, console.chatButton,
                     try XCTUnwrap(console.editor.enclosingScrollView), try XCTUnwrap(console.output.enclosingScrollView)] as [NSView] {
            let frame = view.convert(view.bounds, to: content)
            XCTAssertTrue(content.bounds.contains(frame), "\(name) \(view) \(frame) in \(content.bounds)")
            XCTAssertGreaterThan(frame.height, 0)
            XCTAssertGreaterThan(frame.width, 0)
        }
        XCTAssertGreaterThan(console.editor.bounds.width, 300)
        XCTAssertGreaterThan(console.output.bounds.width, 300)
        guard let path = ProcessInfo.processInfo.environment["THOUGHTSTREAM_REMOTE_PREVIEW"] else { return }
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to:
            URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    @MainActor
    func testWindowConnectionAndCommandLifecycle() async throws {
        _ = NSApplication.shared
        let fixture = try SSHFixture()
        let computer = try RemoteComputer(address: "build-mac", port: "2200")
        let name = "RemoteWindowTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let console = RemoteComputersWindow(defaults: defaults, aliases: { [computer] }) {
            RemoteSSH(computer: $0, executable: fixture.executable)
        }
        var draft: String?
        console.addToChat = { draft = $0 }
        defer { console.close() }
        console.showWindow(nil)
        console.window?.appearance = NSAppearance(named: .aqua)
        try preview(console, "empty")
        XCTAssertFalse(console.hasActiveWork)
        XCTAssertFalse(console.runButton.isEnabled)
        XCTAssertFalse(console.chatButton.isEnabled)
        XCTAssertFalse(console.editor.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(console.editor.isAutomaticDashSubstitutionEnabled)
        XCTAssertEqual(console.editor.accessibilityLabel(), "Remote command")
        XCTAssertEqual(console.output.accessibilityLabel(), "Remote command output")
        XCTAssertFalse(console.output.isEditable)
        let choice = try XCTUnwrap(console.computers.itemArray.first { $0.representedObject as? RemoteComputer == computer })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(choice.action), to: choice.target, from: choice))
        XCTAssertEqual(console.address.stringValue, "build-mac")
        XCTAssertEqual(console.port.stringValue, "2200")
        XCTAssertEqual(console.state, .disconnected)
        console.review("printf 'one\\n'\nprintf 'two\\n' >&2; exit 9")
        console.connectButton.performClick(nil)
        XCTAssertTrue(console.hasActiveWork)
        XCTAssertFalse(console.runButton.isEnabled)
        try await waitForSSH { console.state == .connected }
        XCTAssertTrue(console.runButton.isEnabled)
        XCTAssertFalse(console.address.isEnabled)
        XCTAssertFalse(console.port.isEnabled)
        XCTAssertFalse(console.computers.isEnabled)
        XCTAssertEqual(RecentComputers(defaults: defaults).computers, [computer])
        XCTAssertEqual(console.output.string, "")
        XCTAssertNil(draft)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: console.window?.windowNumber ?? 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        XCTAssertTrue(try XCTUnwrap(console.window).performKeyEquivalent(with: key))
        try await waitForSSH { console.result.stringValue.hasPrefix("Exit 9") }
        XCTAssertTrue(console.output.string.contains("one\ntwo"))
        XCTAssertNil(draft)
        console.output.setSelectedRange((console.output.string as NSString).range(of: "one\ntwo"))
        console.chatButton.performClick(nil)
        XCTAssertEqual(draft, "SSH output from build-mac · port 2200\n\n    one\n    two")
        console.output.setSelectedRange(.init(location: 0, length: 0))
        console.window?.appearance = NSAppearance(named: .darkAqua)
        try preview(console, "exited")
        console.clearOutput()
        XCTAssertEqual(console.output.string, "")
        XCTAssertFalse(console.chatButton.isEnabled)
        console.review("TEST_INTERRUPT")
        console.runButton.performClick(nil)
        try await waitForSSH { console.output.string.contains("waiting") }
        XCTAssertTrue(console.hasActiveWork)
        XCTAssertFalse(console.editor.isEditable)
        XCTAssertFalse(console.connectButton.isEnabled)
        console.window?.setContentSize(try XCTUnwrap(console.window?.contentMinSize))
        try preview(console, "running")
        console.runButton.performClick(nil)
        try await waitForSSH { console.result.stringValue.hasPrefix("Interrupted") }
        XCTAssertFalse(console.hasActiveWork)
        console.connectButton.performClick(nil)
        XCTAssertEqual(console.state, .disconnected)
        XCTAssertTrue(console.address.isEnabled)
        console.close()
        XCTAssertEqual(console.output.string, "")
        XCTAssertEqual(console.editor.string, "")
    }

    @MainActor
    func testInvalidTargetFailedConnectionAndRetry() async throws {
        _ = NSApplication.shared
        let fixture = try SSHFixture()
        let console = RemoteComputersWindow(defaults: nil, aliases: { [] }) {
            RemoteSSH(computer: $0, executable: fixture.executable)
        }
        defer { console.close() }
        console.showWindow(nil)
        console.window?.setContentSize(try XCTUnwrap(console.window?.contentMinSize))
        console.address.stringValue = "-oBad"
        console.connectButton.performClick(nil)
        XCTAssertEqual(console.state, .disconnected)
        XCTAssertTrue(console.status.stringValue.contains("alias"))
        console.address.stringValue = "changed"
        console.port.stringValue = "22x"
        console.connectButton.performClick(nil)
        XCTAssertTrue(console.status.stringValue.contains("65535"))
        console.port.stringValue = ""
        console.connectButton.performClick(nil)
        try await waitForSSH { console.state == .disconnected }
        XCTAssertTrue(console.status.stringValue.contains("host key"))
        XCTAssertTrue(console.output.string.contains("Host key verification failed."))
        try preview(console, "failed")
        console.address.stringValue = "stalled"
        console.connectButton.performClick(nil)
        XCTAssertEqual(console.state, .connecting)
        try preview(console, "connecting")
        console.interrupt()
        XCTAssertEqual(console.state, .disconnected)
        console.address.stringValue = "server"
        console.connectButton.performClick(nil)
        try await waitForSSH { console.state == .connected }
        XCTAssertTrue(console.output.string.isEmpty)
        console.close()
        XCTAssertEqual(console.state, .disconnected)
    }

    @MainActor
    func testLargeLogsKeepTheEndAndNextCommand() async throws {
        _ = NSApplication.shared
        let fixture = try SSHFixture()
        let console = RemoteComputersWindow(defaults: nil, aliases: { [] }) {
            RemoteSSH(computer: $0, executable: fixture.executable)
        }
        defer { console.close() }
        console.showWindow(nil)
        console.address.stringValue = "builder"
        console.connectButton.performClick(nil)
        try await waitForSSH { console.state == .connected }
        console.review("awk 'BEGIN { for(i=1; i<=20000; i++) print i, \"0123456789abcdefghijklmnopqrst\"; print \"🌏 tail\" }'")
        console.runButton.performClick(nil)
        try await waitForSSH({ console.state == .connected }, seconds: 15)
        XCTAssertTrue(console.output.string.hasPrefix("… Earlier output omitted"))
        XCTAssertLessThanOrEqual(console.output.string.utf16.count, 256_000)
        XCTAssertTrue(console.output.string.contains("🌏 tail\nExit 0"))
        console.review("printf next")
        console.runButton.performClick(nil)
        try await waitForSSH { console.state == .connected }
        XCTAssertTrue(console.output.string.contains("\nnext\nExit 0"))
    }

    @MainActor
    func testLiveWindowRunsFromChosenDirectory() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let alias = env["THOUGHTSTREAM_SSH_TEST_HOST"], let directory = env["THOUGHTSTREAM_SSH_TEST_DIRECTORY"] else {
            throw XCTSkip("Set a trusted SSH test host and an existing remote test directory to verify the native controls.")
        }
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = Session(project: root, title: "Live SSH test", storageRoot: root)
        let workspace = WorkspaceWindow(restoredSessions: [session], stateStore: WorkspaceStateStore(url: root.appendingPathComponent("workspace.json")))
        defer { workspace.stopAll(); workspace.window?.close(); try? FileManager.default.removeItem(at: root) }
        workspace.showRemoteComputers(nil)
        let console = try XCTUnwrap(workspace.remoteComputers)
        if let item = console.computers.itemArray.first(where: { ($0.representedObject as? RemoteComputer)?.address == alias }),
           let menu = item.menu {
            menu.performActionForItem(at: menu.index(of: item))
        } else { console.address.stringValue = alias }
        XCTAssertEqual(console.address.stringValue, alias)
        XCTAssertEqual(console.state, .disconnected)
        console.connectButton.performClick(nil)
        try await waitForSSH({ console.state != .connecting }, seconds: 30)
        XCTAssertEqual(console.state, .connected, console.status.stringValue)
        console.directory.stringValue = directory
        console.editor.string = "basename \"$PWD\"\nuname -srm"
        console.runButton.performClick(nil)
        try await waitForSSH({ console.state != .running }, seconds: 15)
        XCTAssertTrue(console.result.stringValue.hasPrefix("Exit 0"))
        let folder = (directory as NSString).lastPathComponent
        XCTAssertTrue(console.output.string.contains("\n\(folder)\n"))
        XCTAssertTrue(console.chatButton.isEnabled)
        XCTAssertNil(session.turn)
        console.window?.appearance = NSAppearance(named: .darkAqua)
        try preview(console, "remote")
        console.disconnect()
        XCTAssertTrue(console.editor.isEditable)
        XCTAssertFalse(console.runButton.isEnabled)
    }

    @MainActor
    func testMinimumWindowAllStylesLongHostAndKeyboardNavigation() async throws {
        _ = NSApplication.shared
        let original = InterfaceStyle.current
        defer { InterfaceStyle.current = original }
        let fixture = try SSHFixture()
        let computer = try RemoteComputer(address: String(repeating: "lab", count: 75) + ".example.org")
        let console = RemoteComputersWindow(defaults: nil, aliases: { [computer] }) {
            RemoteSSH(computer: $0, executable: fixture.executable)
        }
        defer { console.close() }
        console.showWindow(nil)
        let window = try XCTUnwrap(console.window)
        window.setContentSize(window.contentMinSize)
        console.address.stringValue = computer.address
        console.connectButton.performClick(nil)
        try await waitForSSH { console.state == .connected }
        XCTAssertTrue(console.status.stringValue.contains(computer.address))
        XCTAssertTrue(window.firstResponder === console.editor)
        for style in InterfaceStyle.allCases {
            InterfaceStyle.current = style
            try preview(console, style.rawValue)
            let statusRect = console.status.convert(console.status.bounds, to: window.contentView)
            let directoryRect = console.directory.convert(console.directory.bounds, to: window.contentView)
            XCTAssertGreaterThanOrEqual(statusRect.minY, directoryRect.maxY)
        }
        XCTAssertTrue(console.textView(console.editor, doCommandBy: #selector(NSResponder.insertTab(_:))))
        XCTAssertFalse(window.firstResponder === console.editor)
        XCTAssertTrue(console.textView(console.editor, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
        XCTAssertFalse(console.textView(console.editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    }

    @MainActor
    func testWorkspaceEntryPointsAndExplicitDraftHandoff() async throws {
        _ = NSApplication.shared
        let fixture = try SSHFixture()
        let session = Session(project: fixture.root, title: "Local", storageRoot: fixture.root)
        session.report(.user, "Work on this project.")
        let store = WorkspaceStateStore(url: fixture.root.appendingPathComponent("workspace.json"))
        let workspace = WorkspaceWindow(restoredSessions: [session], stateStore: store)
        let console = RemoteComputersWindow(defaults: nil, aliases: { [] }) {
            RemoteSSH(computer: $0, executable: fixture.executable)
        }
        workspace.remoteComputers = console
        defer { workspace.stopAll(); workspace.window?.close() }
        let content = try XCTUnwrap(workspace.window?.contentView)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let button = try XCTUnwrap(descendants(content).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Remote Computers…" })
        workspace.window?.setContentSize(NSSize(width: 860, height: 600))
        content.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(button.bounds.width, 24)
        XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
        button.performClick(nil)
        XCTAssertTrue(console.window?.isVisible == true)
        console.close()
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldHelp = NSApp.helpMenu, oldServices = NSApp.servicesMenu
        defer { NSApp.mainMenu = oldMenu; NSApp.windowsMenu = oldWindows; NSApp.helpMenu = oldHelp; NSApp.servicesMenu = oldServices }
        let app = AppDelegate()
        app.installMenu(for: workspace)
        let menu = try XCTUnwrap(NSApp.mainMenu)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
            windowNumber: workspace.window?.windowNumber ?? 0, context: nil, characters: "R", charactersIgnoringModifiers: "R",
            isARepeat: false, keyCode: 15))
        XCTAssertTrue(menu.performKeyEquivalent(with: key))
        XCTAssertTrue(console.window?.isVisible == true)
        console.close()
        let composer = try XCTUnwrap(workspace.window?.firstResponder as? ComposerTextView)
        composer.string = "Keep this unsent draft\nprintf hello"
        composer.setSelectedRange((composer.string as NSString).range(of: "printf hello"))
        workspace.toggleCommandBar(nil)
        let bar = workspace.commandBar
        bar.field.stringValue = "ssh"
        bar.updateResults()
        XCTAssertTrue(bar.results.contains { $0.id == "showRemoteComputers:" })
        bar.field.stringValue = "selection remote"
        bar.updateResults()
        XCTAssertEqual(bar.results.first?.id, "reviewRemoteCommand:")
        bar.activateSelection()
        XCTAssertEqual(console.editor.string, "printf hello")
        XCTAssertEqual(console.state, .disconnected)
        console.address.stringValue = "example"
        console.connectButton.performClick(nil)
        XCTAssertTrue(workspace.hasActiveWork)
        try await waitForSSH { console.state == .connected }
        XCTAssertFalse(workspace.hasActiveWork)
        XCTAssertEqual(console.output.string, "")
        console.runButton.performClick(nil)
        try await waitForSSH { console.result.stringValue.hasPrefix("Exit 0") }
        XCTAssertEqual(composer.string, "Keep this unsent draft\nprintf hello")
        console.chatButton.performClick(nil)
        XCTAssertTrue(composer.string.hasPrefix("Keep this unsent draft\nprintf hello\n\nSSH output from example"))
        XCTAssertTrue(composer.string.contains("    hello"))
        XCTAssertNil(session.turn)
        XCTAssertNil(session.queueWorker)
        console.review("TEST_INTERRUPT")
        console.runButton.performClick(nil)
        try await waitForSSH { console.output.string.contains("waiting") }
        XCTAssertTrue(workspace.hasActiveWork)
        workspace.stopAll()
        XCTAssertEqual(console.state, .disconnected)
        XCTAssertFalse(workspace.hasActiveWork)
    }
}
