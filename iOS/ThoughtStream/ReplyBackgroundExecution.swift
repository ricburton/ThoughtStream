import BackgroundTasks
import UIKit

enum ReplyStage: Int64 {
    case connecting, connected, researching, writing

    fileprivate var subtitle: String {
        switch self {
        case .connecting: return "Connecting to the provider"
        case .connected: return "Waiting for the reply"
        case .researching: return "Researching on the web"
        case .writing: return "Receiving the reply"
        }
    }
}

@MainActor
protocol ReplyBackgroundExecution {
    func update(stage: ReplyStage)
    func finish(success: Bool)
}

@MainActor
final class SystemReplyBackgroundExecution: ReplyBackgroundExecution {
    private var onExpiration: (@MainActor () -> Void)?
    private var assertion = UIBackgroundTaskIdentifier.invalid
    private var continuedTask: BGTask?
    private var completion: Bool?
    private var stage = ReplyStage.connecting
    private var furthestStage = ReplyStage.connecting.rawValue

    // Scheduler registrations last for the lifetime of the process. Reuse one per simultaneous reply.
    private static let identifierPrefix = (Bundle.main.bundleIdentifier ?? "app.thoughtstream.mobile")
        + ".reply." + UUID().uuidString + "-"
    private static var registeredIdentifiers: [String] = []
    private static var owners: [String: SystemReplyBackgroundExecution] = [:]

    init(onExpiration: @escaping @MainActor () -> Void) {
        self.onExpiration = onExpiration
        assertion = UIApplication.shared.beginBackgroundTask(withName: "Finish chat reply") { [weak self] in
            guard let self, self.assertion != .invalid else { return }
            self.expire()
        }
        if #available(iOS 26, *) { requestContinuedExecution() }
    }

    func update(stage: ReplyStage) {
        guard completion == nil, stage != self.stage else { return }
        self.stage = stage
        furthestStage = max(furthestStage, stage.rawValue)
        if #available(iOS 26, *), let task = continuedTask as? BGContinuedProcessingTask {
            reportProgress(to: task)
        }
    }

    func finish(success: Bool) {
        guard completion == nil else { return }
        completion = success
        onExpiration = nil
        if let task = continuedTask {
            if #available(iOS 26, *), success, let task = task as? BGContinuedProcessingTask {
                task.progress.completedUnitCount = task.progress.totalUnitCount
            }
            task.setTaskCompleted(success: success)
            continuedTask = nil
            Self.owners.removeValue(forKey: task.identifier)
        }
        endAssertion()
    }

    private func expire() {
        let notify = onExpiration
        onExpiration = nil
        notify?()
        finish(success: false)
    }

    private func endAssertion() {
        guard assertion != .invalid else { return }
        let identifier = assertion
        assertion = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }

    @available(iOS 26, *)
    private func requestContinuedExecution() {
        let identifier: String
        if let available = Self.registeredIdentifiers.first(where: { Self.owners[$0] == nil }) {
            identifier = available
        } else {
            identifier = Self.identifierPrefix + String(Self.registeredIdentifiers.count)
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
                MainActor.assumeIsolated {
                    guard let reply = Self.owners[task.identifier], let continued = task as? BGContinuedProcessingTask else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    reply.accept(continued)
                }
            }
            guard registered else { return }
            Self.registeredIdentifiers.append(identifier)
        }

        // Hold the identifier through delivery or rejection, even if the network request finishes first.
        // Reassigning it earlier could attach a late launch handler to the next reply.
        Self.owners[identifier] = self
        Task.detached(priority: .userInitiated) {
            let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Chat reply",
                                                          subtitle: ReplyStage.connecting.subtitle)
            request.strategy = .fail
            do {
                if #available(iOS 27, *) {
                    try await BGTaskScheduler.shared.submitTaskRequest(request)
                } else {
                    try BGTaskScheduler.shared.submit(request)
                }
            } catch {
                await MainActor.run {
                    if Self.owners[identifier] === self { Self.owners.removeValue(forKey: identifier) }
                }
            }
        }
    }

    @available(iOS 26, *)
    private func accept(_ task: BGContinuedProcessingTask) {
        if let completion {
            task.setTaskCompleted(success: completion)
            Self.owners.removeValue(forKey: task.identifier)
            return
        }
        continuedTask = task
        task.expirationHandler = { @Sendable [weak self] in
            guard let self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.expire() }
            } else {
                DispatchQueue.main.async { self.expire() }
            }
        }
        task.progress.totalUnitCount = ReplyStage.writing.rawValue + 1
        reportProgress(to: task)
        endAssertion()
    }

    @available(iOS 26, *)
    private func reportProgress(to task: BGContinuedProcessingTask) {
        task.progress.completedUnitCount = furthestStage
        task.updateTitle(task.title, subtitle: stage.subtitle)
    }
}
