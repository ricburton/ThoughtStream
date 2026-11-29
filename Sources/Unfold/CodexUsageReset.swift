import Foundation

/// Uses earned account resets only after a Codex usage-limit failure. All chats
/// share one operation; a timed-out redemption keeps its key across app launches.
@MainActor
final class CodexUsageReset {
    typealias Request = (String, [String: Any]) async throws -> [String: Any]
    static let shared = CodexUsageReset()
    nonisolated static let noticePrefix = "Codex usage reset: "
    private let defaults: UserDefaults
    private let now: () -> Date
    private let storageKey = "thoughtstream.codexResetAttempts.v1"
    private var operation: Task<String?, Error>?

    private struct Attempt: Codable {
        var key: String
        var creditID: String?
        var consumed: Bool = false
        var verifiedAt: Date?
    }

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults; self.now = now
    }

    func recover(request: @escaping Request) async throws -> String? {
        if let operation { return try await operation.value }
        let task = Task { try await self.perform(request: request) }
        operation = task
        defer { operation = nil }
        return try await task.value
    }

    private func perform(request: Request) async throws -> String? {
        let snapshot = try await request("account/rateLimits/read", [:])
        // Keep attempts scoped to the authenticated account, never a chat/model.
        guard let account = snapshot["accountId"] as? String, !account.isEmpty else { return nil }
        var attempts = loadAttempts()
        if snapshot["ordinaryUsageAllowed"] as? Bool == true {
            // An unresolved request could still complete: retain its identity.
            if attempts[account]?.consumed == true { attempts.removeValue(forKey: account); try save(attempts) }
            return nil
        }
        if let previous = attempts[account], previous.consumed {
            if let verified = previous.verifiedAt, now().timeIntervalSince(verified) >= 60 {
                // Recovery was confirmed previously; a later exhausted allowance
                // may use another reset. Briefly suppress duplicate failure events.
                attempts.removeValue(forKey: account)
                try save(attempts)
            } else {
                return "A saved reset was already used. Check https://chatgpt.com/settings/usage before trying again."
            }
        }
        guard Self.mainAllowanceExhausted(snapshot) else { return nil }
        let attempt: Attempt
        if let pending = attempts[account] {
            attempt = pending
        } else {
            guard let summary = snapshot["rateLimitResetCredits"] as? [String: Any],
                  let count = summary["availableCount"] as? Int, count > 0 else { return nil }
            let creditID: String?
            if let rows = summary["credits"] as? [[String: Any]] {
                // An empty detail list is distinct from unavailable details.
                guard let credit = Self.earliestCredit(rows, now: now()) else { return nil }
                creditID = credit["id"] as? String
            } else {
                // Count-only servers choose the next available reset themselves.
                creditID = nil
            }
            attempt = Attempt(key: UUID().uuidString, creditID: creditID)
            attempts[account] = attempt
            try save(attempts) // Persist before sending a request that spends a reset.
        }
        try Task.checkCancellation()
        var params: [String: Any] = ["idempotencyKey": attempt.key]
        if let id = attempt.creditID { params["creditId"] = id }
        let result = try await request("account/rateLimitResetCredit/consume", params)
        switch result["outcome"] as? String {
        case "reset", "alreadyRedeemed":
            attempts[account]?.consumed = true
            try save(attempts)
            // A consumed credit is not proof that the account can run another turn.
            let refreshed = try? await request("account/rateLimits/read", [:])
            if refreshed?["accountId"] as? String == account,
               refreshed?["ordinaryUsageAllowed"] as? Bool == true {
                attempts[account]?.verifiedAt = now()
                try save(attempts)
                return "A saved reset was used and Codex usage is available again. Send your message again to continue."
            }
            return "A saved reset was used, but account recovery is not yet confirmed. Check https://chatgpt.com/settings/usage before trying again."
        case "nothingToReset", "noCredit":
            attempts.removeValue(forKey: account); try save(attempts)
            return result["outcome"] as? String == "noCredit"
                ? "No saved resets are available. Check https://chatgpt.com/settings/usage."
                : "No allowance is eligible for a reset right now. Your saved reset was not spent."
        default:
            // Unknown outcomes retain the original key, just like network errors.
            throw CodexConnection.error("Codex returned an unrecognized usage-reset result. Check Usage settings before trying again.")
        }
    }

    static func mainAllowanceExhausted(_ snapshot: [String: Any]) -> Bool {
        let buckets = snapshot["rateLimitsByLimitId"] as? [String: [String: Any]]
        guard let main = buckets?["codex"] ?? snapshot["rateLimits"] as? [String: Any],
              main["limitId"] as? String == "codex",
              main["spendControlReached"] as? Bool != true else { return false }
        if let kind = main["rateLimitReachedType"] as? String, kind != "rate_limit_reached" { return false }
        return ["primary", "secondary"].contains { key in
            guard let window = main[key] as? [String: Any], let used = window["usedPercent"] as? Double else { return false }
            return used.isFinite && used >= 100
        }
    }

    static func earliestCredit(_ rows: [[String: Any]], now: Date) -> [String: Any]? {
        rows.filter { row in
            guard row["status"] as? String == "available", row["resetType"] as? String == "codexRateLimits",
                  let id = row["id"] as? String, !id.isEmpty else { return false }
            if let expires = row["expiresAt"] as? Double { return expires.isFinite && expires > now.timeIntervalSince1970 }
            return row["expiresAt"] == nil || row["expiresAt"] is NSNull
        }.sorted {
            ($0["expiresAt"] as? Double ?? .infinity) < ($1["expiresAt"] as? Double ?? .infinity)
        }.first
    }

    private func loadAttempts() -> [String: Attempt] {
        guard let data = defaults.data(forKey: storageKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Attempt].self, from: data)) ?? [:]
    }

    private func save(_ attempts: [String: Attempt]) throws {
        defaults.set(try JSONEncoder().encode(attempts), forKey: storageKey)
    }
}
