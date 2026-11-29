import XCTest
@testable import ThoughtStream

@MainActor
final class CodexUsageResetTests: XCTestCase {
    private func store() -> UserDefaults {
        let name = "CodexUsageResetTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func credit(_ id: String, expires: Double? = nil, status: String = "available", type: String = "codexRateLimits") -> [String: Any] {
        ["id": id, "status": status, "resetType": type, "expiresAt": expires.map { $0 as Any } ?? NSNull()]
    }

    private func snapshot(used: Double = 100, allowed: Bool? = false, credits: [[String: Any]]? = nil, count: Int = 3) -> [String: Any] {
        ["accountId": "account", "ordinaryUsageAllowed": allowed.map { $0 as Any } ?? NSNull(),
         "rateLimits": ["limitId": "codex", "primary": ["usedPercent": used], "rateLimitReachedType": "rate_limit_reached"],
         "rateLimitResetCredits": ["availableCount": count, "credits": credits.map { $0 as Any } ?? NSNull()]]
    }

    func testUsesEarliestUnexpiredCreditThenVerifiesAccount() async throws {
        let reset = CodexUsageReset(defaults: store())
        let now = Date().timeIntervalSince1970
        let rows = [credit("later", expires: now + 2000), credit("expired", expires: now - 1),
                    credit("used", expires: now + 10, status: "redeemed"), credit("unknown", expires: now + 20, type: "unknown"),
                    credit("first", expires: now + 1000), credit("no-expiry")]
        var methods: [String] = []
        let message = try await reset.recover { method, params in
            methods.append(method)
            if method.hasSuffix("consume") {
                XCTAssertEqual(params["creditId"] as? String, "first")
                XCTAssertNotNil(UUID(uuidString: params["idempotencyKey"] as? String ?? ""))
                return ["outcome": "reset"]
            }
            return methods.count == 1 ? self.snapshot(credits: rows) : self.snapshot(used: 0, allowed: true)
        }
        XCTAssertEqual(methods, ["account/rateLimits/read", "account/rateLimitResetCredit/consume", "account/rateLimits/read"])
        XCTAssertTrue(message?.contains("available again") == true)
    }

    func testHealthyUnknownEmptyExpiredAndModelOnlyLimitsDoNotSpend() async throws {
        var modelOnly = snapshot()
        modelOnly["rateLimitsByLimitId"] = ["codex": ["limitId": "codex", "primary": ["usedPercent": 25.0]],
                                           "other": ["limitId": "other", "primary": ["usedPercent": 100.0]]]
        var spendLimit = snapshot()
        spendLimit["rateLimits"] = ["limitId": "codex", "primary": ["usedPercent": 100.0], "spendControlReached": true]
        var missingAccount = snapshot(); missingAccount.removeValue(forKey: "accountId")
        let cases = [snapshot(used: 0, allowed: true), snapshot(allowed: true), snapshot(used: 99), snapshot(count: 0),
                     snapshot(credits: []), snapshot(credits: [credit("expired", expires: 1)]),
                     modelOnly, spendLimit, missingAccount, [:]]
        for value in cases {
            var count = 0
            let result = try await CodexUsageReset(defaults: store()).recover { method, _ in
                count += 1; XCTAssertEqual(method, "account/rateLimits/read")
                return value
            }
            XCTAssertNil(result); XCTAssertEqual(count, 1)
        }
    }

    func testCountOnlyLetsBackendChooseAndAlreadyRedeemedVerifies() async throws {
        var reads = 0
        let result = try await CodexUsageReset(defaults: store()).recover { method, params in
            if method.hasSuffix("consume") {
                XCTAssertNil(params["creditId"])
                return ["outcome": "alreadyRedeemed"]
            }
            reads += 1
            return self.snapshot(used: reads == 1 ? 100 : 0, allowed: reads > 1)
        }
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(result?.contains("available again") == true)
    }

    func testTimeoutReusesPersistedKeyAndCreditInsteadOfSpendingAnother() async throws {
        let defaults = store()
        var firstParams: [String: Any] = [:]
        do {
            _ = try await CodexUsageReset(defaults: defaults).recover { method, params in
                if method.hasSuffix("consume") { firstParams = params; throw URLError(.timedOut) }
                return self.snapshot(credits: [self.credit("original")])
            }
            XCTFail("Expected timeout")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        var reads = 0
        _ = try await CodexUsageReset(defaults: defaults).recover { method, params in
            if method.hasSuffix("consume") {
                XCTAssertEqual(params["idempotencyKey"] as? String, firstParams["idempotencyKey"] as? String)
                XCTAssertEqual(params["creditId"] as? String, "original")
                return ["outcome": "alreadyRedeemed"]
            }
            reads += 1
            return self.snapshot(used: reads == 1 ? 100 : 0, allowed: reads > 1, credits: [self.credit("different")])
        }
    }

    func testUnverifiedResetDoesNotConsumeAgainEvenAfterRecreatingCoordinator() async throws {
        let defaults = store()
        var consumed = 0
        let request: CodexUsageReset.Request = { method, _ in
            if method.hasSuffix("consume") { consumed += 1; return ["outcome": "reset"] }
            return self.snapshot(used: 0, allowed: nil)
        }
        var reads = 0
        let result = try await CodexUsageReset(defaults: defaults).recover { method, params in
            if method.hasSuffix("read") {
                reads += 1
                if reads == 1 { return self.snapshot() }
            }
            return try await request(method, params)
        }
        XCTAssertTrue(result?.contains("not yet confirmed") == true)
        _ = try await CodexUsageReset(defaults: defaults).recover(request: request)
        XCTAssertEqual(consumed, 1)
    }

    func testConcurrentChatsShareOneRedemption() async throws {
        let reset = CodexUsageReset(defaults: store())
        var consumed = 0
        var reads = 0
        let request: CodexUsageReset.Request = { method, _ in
            try await Task.sleep(nanoseconds: 20_000_000)
            if method.hasSuffix("consume") { consumed += 1; return ["outcome": "reset"] }
            reads += 1
            return self.snapshot(used: reads == 1 ? 100 : 0, allowed: reads > 1)
        }
        async let a = reset.recover(request: request)
        async let b = reset.recover(request: request)
        let results = try await [a, b]
        XCTAssertEqual(results[0], results[1]); XCTAssertEqual(consumed, 1)
    }

    func testNonSuccessOutcomesDoNotClaimRecovery() async throws {
        for outcome in ["noCredit", "nothingToReset"] {
            let result = try await CodexUsageReset(defaults: store()).recover { method, _ in
                method.hasSuffix("consume") ? ["outcome": outcome] : self.snapshot()
            }
            XCTAssertFalse(result?.contains("available again") == true)
        }
    }

    func testVerifiedRecoveryAllowsALaterResetButSuppressesImmediateDuplicateFailure() async throws {
        var now = Date()
        let reset = CodexUsageReset(defaults: store(), now: { now })
        var consumed = 0
        var verify = false
        var keys: [String] = []
        let request: CodexUsageReset.Request = { method, params in
            if method.hasSuffix("consume") {
                consumed += 1; verify = true
                keys.append(params["idempotencyKey"] as? String ?? "")
                return ["outcome": "reset"]
            }
            if verify { verify = false; return self.snapshot(used: 0, allowed: true) }
            return self.snapshot()
        }
        _ = try await reset.recover(request: request)
        _ = try await reset.recover(request: request)
        XCTAssertEqual(consumed, 1)
        now = now.addingTimeInterval(61)
        _ = try await reset.recover(request: request)
        XCTAssertEqual(consumed, 2)
        XCTAssertEqual(Set(keys).count, 2)
    }

    func testRefreshFailureReportsConsumptionAndDoesNotSpendAgain() async throws {
        let reset = CodexUsageReset(defaults: store())
        var consumed = 0
        var reads = 0
        let result = try await reset.recover { method, _ in
            if method.hasSuffix("consume") { consumed += 1; return ["outcome": "reset"] }
            reads += 1
            if reads > 1 { throw URLError(.notConnectedToInternet) }
            return self.snapshot()
        }
        XCTAssertTrue(result?.contains("not yet confirmed") == true)
        _ = try await reset.recover { method, _ in
            XCTAssertEqual(method, "account/rateLimits/read")
            return self.snapshot()
        }
        XCTAssertEqual(consumed, 1)
    }

    func testTerminalCodexFailureChecksOnceAndShowsRecoveryWithoutReplayingTurn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = Session(project: root, storageRoot: root)
        defer { session.stop(); try? FileManager.default.removeItem(at: root) }
        session.client = CodexConnection(); session.ready = true
        var calls = 0
        session.recoverCodexUsage = { _ in calls += 1; return "A saved reset was used. Send your message again to continue." }
        session.receive(["method": "turn/started", "params": ["turn": ["id": "t"]]])
        let error = ["message": "You've hit your usage limit.", "codexErrorInfo": "usageLimitExceeded"]
        session.receive(["method": "error", "params": ["error": error, "willRetry": false]])
        XCTAssertEqual(calls, 0)
        session.receive(["method": "turn/completed", "params": ["turn": ["id": "t", "status": "failed", "error": error]]])
        for _ in 0..<20 where calls == 0 { await Task.yield() }
        XCTAssertEqual(calls, 1); XCTAssertNil(session.turn)
        let notice = try XCTUnwrap(session.history.last(where: { $0.text.hasPrefix(CodexUsageReset.noticePrefix) }))
        XCTAssertTrue(ConversationView.includes(notice))
        XCTAssertEqual(session.history.filter { $0.kind == StreamKind.user.rawValue }.count, 0)
        session.provider = .claude
        session.checkUsageReset(after: error)
        await Task.yield()
        XCTAssertEqual(calls, 1)
    }
}
