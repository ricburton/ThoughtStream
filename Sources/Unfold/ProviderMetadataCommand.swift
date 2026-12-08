import Foundation
import Darwin

/// One bounded metadata subprocess. Cancellation always waits for it to exit;
/// stdout uses a private file so a full pipe cannot stall cleanup.
final class ProviderMetadataCommand: @unchecked Sendable {
    struct Output: Sendable { let data: Data; let status: Int32 }
    private enum StopReason { case cancelled, timedOut }
    private let lock = NSLock()
    private let timeout: TimeInterval
    private var process: Process?
    private var reason: StopReason?
    private var finished = false

    init(timeout: TimeInterval = 10) { self.timeout = timeout }

    func run(executable: URL, arguments: [String], project: URL? = nil,
             environment: [String: String], operation: String) async throws -> Output {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let result = try self.perform(executable: executable, arguments: arguments, project: project,
                                                      environment: environment, operation: operation)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() { requestStop(.cancelled) }

    private func requestStop(_ requested: StopReason) {
        lock.lock()
        guard !finished, reason == nil else { lock.unlock(); return }
        reason = requested
        let task = process
        lock.unlock()
        guard let task, task.isRunning else { return }
        task.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        }
    }

    private func perform(executable: URL, arguments: [String], project: URL?,
                         environment: [String: String], operation: String) throws -> Output {
        defer {
            lock.lock(); finished = true; process = nil; lock.unlock()
        }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("thoughtstream-metadata-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let outputURL = directory.appendingPathComponent("stdout")
        guard fm.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw Self.error("Could not prepare the \(operation).")
        }
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        let task = Process()
        task.executableURL = executable; task.currentDirectoryURL = project ?? directory
        task.arguments = arguments; task.environment = environment
        task.standardInput = FileHandle.nullDevice; task.standardOutput = output; task.standardError = FileHandle.nullDevice
        lock.lock()
        if reason != nil { lock.unlock(); throw CancellationError() }
        do { try task.run() }
        catch {
            lock.unlock()
            throw Self.error("Could not start the \(operation). Check the provider CLI and try again.")
        }
        process = task
        lock.unlock()
        let timer = DispatchWorkItem { [weak self] in self?.requestStop(.timedOut) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        task.waitUntilExit()
        timer.cancel()
        lock.lock(); let stopped = reason; lock.unlock()
        switch stopped {
        case .cancelled: throw CancellationError()
        case .timedOut: throw Self.error("The \(operation) timed out. Try again.")
        case nil: return Output(data: try Data(contentsOf: outputURL), status: task.terminationStatus)
        }
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "ThoughtStream", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
