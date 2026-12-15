import Foundation
import Darwin

/// One foreground OpenSSH connection per window. Each Run opens a fresh
/// channel on that connection so exit, cd and shell state are per-command.
@MainActor
final class RemoteSSH {
    enum State: Equatable { case disconnected, connecting, connected, running, stopping }
    enum Event: Equatable {
        case connected
        case output(String)
        case finished(Int32)
        case interrupted
        case disconnected(String?)
    }

    let computer: RemoteComputer
    var onEvent: ((Event) -> Void)?
    private(set) var state: State = .disconnected
    private let executable: URL
    private let timeout: TimeInterval
    private var master: SSHProcess?
    private var command: SSHProcess?
    private var socket: SSHControlSocket?
    private var greeting = ""
    private var deadline: Task<Void, Never>?

    init(computer: RemoteComputer, executable: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
         timeout: TimeInterval = 25) {
        self.computer = computer
        self.executable = executable
        self.timeout = timeout
    }

    private func arguments(socket: SSHControlSocket, control: Bool) -> [String] {
        var args = ["-S", socket.path, "-e", "none", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                    "-oClearAllForwardings=yes", "-oForwardAgent=no", "-oForwardX11=no",
                    "-oPermitLocalCommand=no", "-oControlPersist=no", "-oConnectTimeout=12",
                    "-oServerAliveInterval=15", "-oServerAliveCountMax=2", "-oStdinNull=no",
                    "-oForkAfterAuthentication=no", "-oSessionType=default", "-oRemoteCommand=none"]
        if control {
            args += ["-T", "-oControlMaster=yes"]
        } else {
            // Otherwise ssh silently opens a new connection if the socket
            // disappears. Never resolve the alias again for a queued command.
            args += ["-tt", "-F", "/dev/null", "-oControlMaster=no",
                     "-oProxyCommand=/usr/bin/false", "-oLogLevel=ERROR"]
        }
        if let port = computer.port { args += ["-p", String(port)] }
        return args + ["--", computer.address]
    }

    func connect() throws {
        guard state == .disconnected else { return }
        let socket = try SSHControlSocket()
        let marker = "ThoughtStream-" + UUID().uuidString
        // Keep stdin open. Even an abrupt app exit closes the pipe, allowing
        // the foreground session to exit without leaving a background master.
        let handshake = "printf '\\n\(marker)\\n' && exec cat >/dev/null"
        let process = SSHProcess()
        greeting = ""
        try process.start(executable, arguments(socket: socket, control: true) + [handshake]) { [weak self] text in
            guard let self, self.state == .connecting else { return }
            self.greeting += text
            if self.greeting.contains("\n\(marker)\n"), FileManager.default.fileExists(atPath: socket.path) {
                self.deadline?.cancel()
                self.greeting = ""
                self.state = .connected
                self.onEvent?(.connected)
            } else {
                self.greeting = String(self.greeting.suffix(4096))
            }
        } finished: { [weak self] status in
            guard let self else { return }
            let diagnostic = self.greeting.trimmingCharacters(in: .whitespacesAndNewlines)
            if !diagnostic.isEmpty { self.onEvent?(.output(diagnostic + "\n")) }
            let message = self.state == .connecting
                ? Self.connectionError(diagnostic, status: status)
                : "SSH disconnected. Check the remote computer before reconnecting."
            self.disconnect(message)
        }
        self.socket = socket
        master = process
        state = .connecting
        deadline = Task { [weak self, timeout] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, self?.state == .connecting else { return }
            self?.disconnect("SSH timed out. Check the host, port and network, then connect again.")
        }
    }

    private static func connectionError(_ detail: String, status: Int32) -> String {
        if detail.localizedCaseInsensitiveContains("host key") || detail.contains("HOST IDENTIFICATION HAS CHANGED") {
            return "SSH couldn’t verify this computer. Confirm its host key with the administrator before connecting in Terminal."
        }
        if detail.localizedCaseInsensitiveContains("permission denied") {
            return "SSH refused access. Check the username and try your key or SSH agent in Terminal."
        }
        return "SSH couldn’t connect (exit \(status)). Check the address, port and SSH settings in Terminal."
    }

    nonisolated static func remoteCommand(_ text: String, directory: String) throws -> String {
        guard text.utf8.count <= 96 * 1024, directory.utf8.count <= 4096 else { throw RemoteComputer.InputError.tooLong }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RemoteComputer.InputError.emptyCommand }
        guard !text.utf8.contains(0) else { throw RemoteComputer.InputError.command }
        guard directory.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw RemoteComputer.InputError.directory
        }
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'" }
        var script = "export TERM=dumb NO_COLOR=1 PAGER=cat GIT_PAGER=cat\n"
        if !directory.isEmpty {
            let path: String
            if directory == "~" { path = "\"$HOME\"" }
            else if directory.hasPrefix("~/") { path = "\"$HOME\"/" + quote(String(directory.dropFirst(2))) }
            else { path = quote(directory.hasPrefix("/") ? directory : "./" + directory) }
            script += "cd \(path) || exit 1\n"
        }
        // A remote terminal makes Ctrl-C reach the foreground process group.
        // No local shell is involved. Run the user's script exactly once, with
        // no interactive input and with the terminal's CR translation disabled.
        let remote = "stty sane isig intr '^C' -echo -onlcr && exec /bin/sh -c \(quote(script + text)) </dev/null"
        guard remote.utf8.count <= 96 * 1024 else { throw RemoteComputer.InputError.tooLong }
        return remote
    }

    func run(_ text: String, directory: String = "") throws {
        guard state == .connected, let socket else {
            throw SSHError("Connect to a computer and wait for any previous command to finish.")
        }
        guard master?.isRunning == true, FileManager.default.fileExists(atPath: socket.path) else {
            let reason = "SSH disconnected. Reconnect before running the command."
            disconnect(reason)
            throw SSHError(reason)
        }
        let remote = try Self.remoteCommand(text, directory: directory)
        let process = SSHProcess()
        try process.start(executable, arguments(socket: socket, control: false) + [remote]) { [weak self] text in
            self?.onEvent?(.output(text))
        } finished: { [weak self] status in
            guard let self else { return }
            self.deadline?.cancel()
            let stopped = self.state == .stopping
            self.command = nil
            self.state = .connected
            self.onEvent?(stopped ? .interrupted : .finished(status))
        }
        command = process
        state = .running
    }

    func stop() {
        guard state == .running, let command else { return }
        state = .stopping
        command.interrupt()
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, self?.state == .stopping else { return }
            self?.disconnect("SSH closed because the command didn’t stop. Check for processes still running remotely.")
        }
    }

    func disconnect(_ message: String? = nil) {
        guard state != .disconnected else { return }
        deadline?.cancel()
        command?.cancel()
        master?.cancel()
        command = nil
        master = nil
        socket = nil
        state = .disconnected
        onEvent?(.disconnected(message))
    }
}

private struct SSHError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Unix socket paths on macOS are short. mkdtemp creates an exclusive 0700
/// directory and keeps the socket separate from any user-managed masters.
private final class SSHControlSocket {
    let path: String
    private let directory: String

    init() throws {
        var template = Array("/tmp/thoughtstream-ssh.XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw SSHError("Couldn’t create an SSH socket. Check free space and try again.") }
        directory = String(cString: template)
        path = directory + "/control"
    }

    deinit {
        unlink(path)
        rmdir(directory)
    }
}

/// Drain combined stdout/stderr in order, including the last bytes on exit.
/// Nonblocking reads bound work per main-queue turn without queuing an
/// unbounded number of UI updates behind a noisy remote command.
@MainActor
private final class SSHProcess {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private var reader: DispatchSourceRead?
    private var pending = Data()
    private var receive: ((String) -> Void)?
    var isRunning: Bool { process.isRunning }

    deinit {
        reader?.cancel()
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    func start(_ executable: URL, _ arguments: [String], receive: @escaping (String) -> Void,
               finished: @escaping (Int32) -> Void) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "SSH_AUTH_SOCK"].contains($0.key)
        }
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        environment["TERM"] = "dumb"
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1,
              fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw SSHError("Couldn’t prepare the SSH pipes. Close the window and try again.")
        }
        self.receive = receive
        process.terminationHandler = { [weak self] task in
            DispatchQueue.main.async {
                guard let self, self.receive != nil else { return }
                self.drain(final: true)
                self.clear()
                finished(task.terminationStatus)
            }
        }
        do { try process.run() } catch {
            clear()
            throw SSHError("Couldn’t start SSH. Check that OpenSSH is available on this Mac.")
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        // Keep the file descriptor alive until Dispatch unregisters the source.
        reader.setCancelHandler { [output] in withExtendedLifetime(output) {} }
        reader.setEventHandler { [weak self] in self?.drain(final: false) }
        self.reader = reader
        reader.resume()
    }

    private func drain(final: Bool) {
        guard let receive else { return }
        let fd = output.fileHandleForReading.fileDescriptor
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 32_768)
        repeat {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            if n == 0 { reader?.cancel() }
            guard n > 0 else { break }
            pending.append(contentsOf: buffer.prefix(n))
        } while final || pending.count < 65_536
        // A UTF-8 scalar can span reads. Preserve just an incomplete suffix
        // and replace invalid bytes without discarding the rest of the log.
        var end = pending.endIndex
        if !final, let index = pending.suffix(3).lastIndex(where: { $0 & 0xc0 != 0x80 }) {
            let byte = pending[index]
            let size = byte >= 0xf0 ? 4 : byte >= 0xe0 ? 3 : byte >= 0xc0 ? 2 : 1
            if end - index < size { end = index }
        }
        guard end > pending.startIndex else { return }
        let text = String(decoding: pending[..<end], as: UTF8.self)
        pending = Data(pending[end...])
        receive(text)
    }

    func interrupt() { try? input.fileHandleForWriting.write(contentsOf: Data([3])) }

    private func clear() {
        reader?.cancel()
        reader = nil
        receive = nil
        try? input.fileHandleForWriting.close()
    }

    func cancel() {
        clear()
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
