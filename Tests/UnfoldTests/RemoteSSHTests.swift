import XCTest
@testable import ThoughtStream

final class RemoteComputerTests: XCTestCase {
    func testOnlyAcceptsDestinationsAndNumericPorts() throws {
        XCTAssertEqual(try RemoteComputer(address: "  work-mac  ").address, "work-mac")
        XCTAssertEqual(try RemoteComputer(address: "j.doe@my_box.local", port: "0022").port, 22)
        XCTAssertEqual(try RemoteComputer(address: "root@[2001:db8::1]", port: "65535").address, "root@2001:db8::1")
        XCTAssertEqual(try RemoteComputer(address: "::1").address, "::1")
        for address in ["", " ", "user@", "@host", "-oProxyCommand=whoami", "-x", "u@-F", "host -p 1234",
                        "foo;bar", "first@second@third", "foo\nbar", "abc\0host", "host:22", "ssh://host",
                        "user:password@host", "u$(date)@server", "a|b", "host*", "host%h", "[::1]x"] {
            XCTAssertThrowsError(try RemoteComputer(address: address), address)
        }
        for port in ["-2", "+2", "0", "65536", "22 -v", "2 2", "http"] {
            XCTAssertThrowsError(try RemoteComputer(address: "server", port: port))
        }
    }

    func testConfigSuggestionsAreOnlyLiteralHosts() {
        let config = """
        # Host commented
        Host foo bar *.internal !skip
            HostName real.example.org
        Match host other
        Host = Foo baz # ignore
        HOST "lab-mac"
        Host * ? -oBad
        """
        XCTAssertEqual(RemoteComputer.aliases(in: config).map(\.address), ["foo", "bar", "baz", "lab-mac"])
    }

    func testRecentsAreBoundedValidatedAndClearable() throws {
        let name = "RemoteComputersTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let recent = RecentComputers(defaults: defaults)
        for i in 1...16 { recent.remember(try RemoteComputer(address: "box", port: String(i))) }
        recent.remember(try RemoteComputer(address: "box", port: "12"))
        XCTAssertEqual(recent.computers.count, 12)
        XCTAssertEqual(recent.computers.prefix(2).map(\.port), [12, 16])
        recent.clear()
        XCTAssertTrue(recent.computers.isEmpty)
        defaults.set([["address": "-oBad", "port": "22"]], forKey: "thoughtstream.ssh.recentComputers")
        XCTAssertTrue(recent.computers.isEmpty)
    }

    func testRejectsIncompleteOrOversizeScripts() {
        for command in ["\n", " ", "echo \0oops", String(repeating: "x", count: 100_000)] {
            XCTAssertThrowsError(try RemoteSSH.remoteCommand(command, directory: ""))
        }
        XCTAssertThrowsError(try RemoteSSH.remoteCommand("pwd", directory: "foo\nbar"))
    }
}

/// Exercise the real process, pipe and lifecycle code without a network, user
/// credentials or a running sshd. Only test-owned scripts run in this fixture.
@MainActor
final class SSHFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var executable: URL { root.appendingPathComponent("ssh") }
    func log(_ name: String) throws -> String { try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8) }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let script = #"""
        #!/bin/sh
        set -eu
        cd "$(dirname "$0")"
        socket="$2"
        for last do :; done
        case " $* " in
        *" -oControlMaster=yes "*)
            printf '%s\n' "$@" > master
            case " $* " in
            *" -- denied "*) echo 'Permission denied (publickey).' >&2; exit 255 ;;
            *" -- changed "*) echo 'Host key verification failed.' >&2; exit 255 ;;
            *" -- stalled "*) exec cat >/dev/null ;;
            esac
            : > "$socket"
            printf 'Banner\n'
            case " $* " in
            *" -- dropped "*) /bin/sh -c "$last" </dev/null; sleep 0.4; exit 255 ;;
            esac
            exec /bin/sh -c "$last" ;;
        *)
            printf '%s\n' "$@" > client
            test -f "$socket"
            case "$last" in
            *"TEST_INTERRUPT"*) printf 'waiting\n'; dd bs=1 count=1 of=interrupt 2>/dev/null; exit 130 ;;
            *"TEST_IGNORES_STOP"*) printf 'ignored\n'; exec cat >/dev/null ;;
            *"TEST_FRAGMENT"*) printf '\360\237'; sleep 0.05; printf '\214\215'; printf '\377done'; exit 0 ;;
            esac
            # No terminal in a fixture. Exercise the rest of the remote script.
            exec /bin/sh -c "${last#*&& }" ;;
        esac
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }
    deinit { try? FileManager.default.removeItem(at: root) }
}

@MainActor
func waitForSSH(_ condition: () -> Bool, seconds: TimeInterval = 5,
                file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        guard Date() < deadline else {
            XCTFail("Timed out waiting for SSH", file: file, line: line)
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

final class RemoteSSHTests: XCTestCase {
    @MainActor
    func testReusesVerifiedConnectionAndReportsExitAndBothStreams() async throws {
        let fixture = try SSHFixture()
        let computer = try RemoteComputer(address: "me@build-mac", port: "2222")
        let session = RemoteSSH(computer: computer, executable: fixture.executable)
        var output = "", events: [RemoteSSH.Event] = []
        session.onEvent = {
            if case let .output(text) = $0 { output += text }
            else { events.append($0) }
        }
        defer { session.disconnect() }
        XCTAssertThrowsError(try session.run("false"))
        try session.connect()
        XCTAssertEqual(session.state, .connecting)
        XCTAssertThrowsError(try session.run("false"))
        try await waitForSSH { session.state != .connecting }
        XCTAssertEqual(events, [.connected])
        let master = try fixture.log("master")
        for option in ["BatchMode=yes", "StrictHostKeyChecking=yes", "ForwardAgent=no", "PermitLocalCommand=no",
                       "ClearAllForwardings=yes", "ControlMaster=yes", "-p\n2222\n--\nme@build-mac"] {
            XCTAssertTrue(master.contains(option), option)
        }
        let path = String(master.split(separator: "\n")[1])
        let folder = "It's a $(printf surprise) directory"
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent(folder), withIntermediateDirectories: false)
        try session.run("printf '%s\\n' \"${PWD##*/}\"\nprintf '🌲' >&2; exit 7", directory: folder)
        XCTAssertThrowsError(try session.run("echo concurrent"))
        try await waitForSSH { session.state == .connected }
        XCTAssertEqual(events.last, .finished(7))
        XCTAssertEqual(output, folder + "\n🌲")
        let client = try fixture.log("client")
        XCTAssertTrue(client.contains("-S\n" + path + "\n"))
        XCTAssertTrue(client.contains("-F\n/dev/null\n"))
        XCTAssertTrue(client.contains("-oProxyCommand=/usr/bin/false"))
        XCTAssertTrue(client.contains("-tt"))
        output = ""
        try session.run("echo should-not-run", directory: "missing")
        try await waitForSSH { session.state == .connected }
        XCTAssertFalse(output.contains("should-not-run"))
        XCTAssertEqual(events.last, .finished(1))
        output = ""
        try session.run("echo TEST_FRAGMENT")
        try await waitForSSH { session.state == .connected }
        XCTAssertEqual(output, "🌍�done")
        XCTAssertEqual(events.last, .finished(0))
        session.disconnect()
        XCTAssertEqual(events.last, .disconnected(nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertThrowsError(try session.run("false"))
    }

    @MainActor
    func testStopsRunningChannelAndAllowsNextRun() async throws {
        let fixture = try SSHFixture()
        let session = RemoteSSH(computer: try RemoteComputer(address: "build"), executable: fixture.executable)
        defer { session.disconnect() }
        var log: [RemoteSSH.Event] = []
        session.onEvent = { log.append($0) }
        try session.connect()
        try await waitForSSH { session.state == .connected }
        try session.run("TEST_INTERRUPT")
        try await waitForSSH { log.contains(.output("waiting\n")) }
        session.stop()
        XCTAssertEqual(session.state, .stopping)
        try await waitForSSH { session.state == .connected }
        XCTAssertEqual(try fixture.log("interrupt"), "\u{03}")
        XCTAssertEqual(log.last, .interrupted)
        try session.run("printf again")
        try await waitForSSH { log.last == .finished(0) }
        XCTAssertEqual(log.suffix(2), [.output("again"), .finished(0)])
    }

    @MainActor
    func testConnectionFailuresAndCancellationDoNotAllowCommands() async throws {
        let fixture = try SSHFixture()
        for (host, message) in [("denied", "username"), ("changed", "host key"), ("stalled", "timed out")] {
            let session = RemoteSSH(computer: try RemoteComputer(address: host), executable: fixture.executable, timeout: 0.5)
            var failure: String?
            session.onEvent = { if case let .disconnected(reason) = $0 { failure = reason } }
            try session.connect()
            try await waitForSSH { session.state == .disconnected }
            XCTAssertTrue(failure?.contains(message) == true, failure ?? "No failure")
            XCTAssertThrowsError(try session.run("true"))
            try session.connect()
            session.disconnect()
            XCTAssertNil(failure)
        }
        let missing = RemoteSSH(computer: try RemoteComputer(address: "test"), executable: fixture.root.appendingPathComponent("missing"))
        XCTAssertThrowsError(try missing.connect())
        XCTAssertEqual(missing.state, .disconnected)
    }

    @MainActor
    func testLossAndIgnoredInterruptNeverRetryOrLeaveAnActiveCommand() async throws {
        let fixture = try SSHFixture()
        for alias in ["dropped", "stubborn"] {
            let session = RemoteSSH(computer: try RemoteComputer(address: alias), executable: fixture.executable)
            var events: [RemoteSSH.Event] = []
            session.onEvent = { events.append($0) }
            try session.connect()
            try await waitForSSH { session.state == .connected }
            try session.run("TEST_IGNORES_STOP")
            try await waitForSSH { events.contains(.output("ignored\n")) }
            if alias == "stubborn" { session.stop() }
            try await waitForSSH { session.state == .disconnected }
            guard case let .disconnected(reason) = events.last else { return XCTFail("Missing disconnect reason") }
            XCTAssertNotNil(reason)
            XCTAssertEqual(events.count, 3)
            XCTAssertThrowsError(try session.run("false"))
        }
    }

    @MainActor
    func testLiveSSH() async throws {
        guard let alias = ProcessInfo.processInfo.environment["THOUGHTSTREAM_SSH_TEST_HOST"] else {
            throw XCTSkip("Set THOUGHTSTREAM_SSH_TEST_HOST to a trusted SSH alias for a live check.")
        }
        let session = RemoteSSH(computer: try RemoteComputer(address: alias))
        defer { session.disconnect() }
        var events: [RemoteSSH.Event] = [], output = ""
        session.onEvent = {
            if case let .output(text) = $0 { output += text }
            else { events.append($0) }
        }
        try session.connect()
        try await waitForSSH({ session.state != .connecting }, seconds: 30)
        XCTAssertEqual(events.last, .connected)
        try session.run("printf 'hello🌲\\n'; printf 'stderr' >&2; exit 17", directory: "~")
        try await waitForSSH { session.state == .connected }
        XCTAssertEqual(events.last, .finished(17))
        XCTAssertEqual(output, "hello🌲\nstderr")
        output = ""
        try session.run("printf '%s\\n' \"$$\"; exec sleep 15")
        try await waitForSSH { output.contains("\n") }
        let remotePID = try XCTUnwrap(Int(output.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertGreaterThan(remotePID, 0)
        session.stop()
        try await waitForSSH { session.state == .connected }
        XCTAssertEqual(events.last, .interrupted)
        output = ""
        // Verify the remote process disappeared as well as the local SSH client.
        try session.run("if kill -0 \(remotePID) 2>/dev/null; then exit 1; fi; printf '%s' 'second command'")
        try await waitForSSH { session.state == .connected }
        XCTAssertEqual(events.last, .finished(0))
        XCTAssertEqual(output, "second command")
    }

    @MainActor
    func testMissingSocketDoesNotFallBackToAnIndependentConnection() async throws {
        let fixture = try SSHFixture()
        let session = RemoteSSH(computer: try RemoteComputer(address: "host"), executable: fixture.executable)
        defer { session.disconnect() }
        try session.connect()
        try await waitForSSH { session.state == .connected }
        let socket = try XCTUnwrap(try fixture.log("master").split(separator: "\n").dropFirst().first)
        XCTAssertTrue(socket.hasPrefix("/tmp/thoughtstream-ssh."))
        try FileManager.default.removeItem(atPath: String(socket))
        XCTAssertThrowsError(try session.run("echo unexpected"))
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertThrowsError(try fixture.log("client"))
    }
}
