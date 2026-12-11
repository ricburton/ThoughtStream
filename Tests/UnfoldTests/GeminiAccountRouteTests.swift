import XCTest
@testable import ThoughtStream

@MainActor
final class GeminiAccountRouteTests: XCTestCase {
    func testAPIModelAcceptsResourceIDsAndRejectsCustomDestinations() throws {
        let model = "gemini-future-model.1"
        XCTAssertEqual(try GeminiConnection.apiModel(model, antigravity: true), "gemini-api://models/" + model)
        XCTAssertEqual(try GeminiConnection.apiModel(model, antigravity: false), model)
        for id in ["", "https://example.net/models/gemini", "../model", "gemini?k=1", "models/gemini", "gemini%2Fexample"] {
            XCTAssertThrowsError(try GeminiConnection.apiModel(id, antigravity: true))
        }
    }

    func testGoogleButtonOverridesInheritedCredentialsOnlyOnExplicitSignIn() {
        let base = ["GEMINI_API_KEY": "fixture", "GOOGLE_GEMINI_BASE_URL": "https://example.invalid",
                    "AGY_ADC_AUTH": "true", "GEMINI_CLI_AUTH_OVERRIDE": "gateway"]
        let agy = URL(fileURLWithPath: "/test/agy")
        let existing = GeminiConnection.subprocessEnvironment(from: base, executable: agy)
        XCTAssertEqual(existing["GEMINI_API_KEY"], "fixture")
        let account = GeminiConnection.subprocessEnvironment(from: base, executable: agy, googleSignIn: true)
        XCTAssertNil(account["GEMINI_API_KEY"])
        XCTAssertNil(account["GOOGLE_GEMINI_BASE_URL"])
        XCTAssertNil(account["AGY_ADC_AUTH"])
        let legacy = GeminiConnection.subprocessEnvironment(from: base, executable: URL(fileURLWithPath: "/test/gemini"), googleSignIn: true)
        XCTAssertEqual(legacy["GEMINI_CLI_AUTH_OVERRIDE"], "oauth-personal")
    }

    func testAntigravityKeyTurnsKeepTheirPrivateProfileModelAndResumeID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("agy")
        let script = """
        #!/usr/bin/python3
        import json, os, sys
        args = sys.argv[1:]
        key = os.environ["GEMINI_API_KEY"]
        record = {"arguments": args, "keyInArguments": any(key in a for a in args),
                  "settings": json.loads(args[args.index("--settings") + 1]),
                  "home": os.environ["HOME"], "destination": os.environ["GOOGLE_GEMINI_BASE_URL"]}
        with open("calls.jsonl", "a") as log:
            print(json.dumps(record), file=log)
        print(json.dumps({"event": "init", "conversation_id": "provider:thread"}))
        print(json.dumps({"event": "result", "result": {"status": "SUCCESS", "conversation_id": "provider:thread", "response": key}}))
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let old = GeminiConnection.sessionAPIKey
        defer { GeminiConnection.sessionAPIKey = old }
        let apiRoot = root.appendingPathComponent("APIProfiles")
        let connection = GeminiConnection(apiRuntimeRoot: apiRoot)
        defer { connection.stop() }
        GeminiConnection.sessionAPIKey = "selected-key-fixture"
        var thread: String?
        connection.onSession = { thread = $0 }
        let models = ["gemini-4-neon", "gemini-future-model.1"]
        for model in models {
            let done = expectation(description: "Completed API turn")
            connection.onEvent = { event in
                let data = try! JSONSerialization.data(withJSONObject: event)
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("selected-key-fixture"))
                if event["method"] as? String == "turn/completed" { done.fulfill() }
            }
            try connection.send("fixture", attachments: [], executable: executable, project: root, model: model, resume: thread)
            await fulfillment(of: [done], timeout: 5)
            XCTAssertTrue(thread?.hasPrefix(GeminiConnection.antigravityAPISessionPrefix) == true)
        }
        let records = try String(contentsOf: root.appendingPathComponent("calls.jsonl"), encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(records.count, models.count)
        for (record, model) in zip(records, models) {
            XCTAssertEqual(record["destination"] as? String, "https://generativelanguage.googleapis.com")
            XCTAssertEqual(record["keyInArguments"] as? Bool, false)
            let settings = try XCTUnwrap(record["settings"] as? [String: String])
            XCTAssertEqual(settings["modelProvider"], "gemini")
            XCTAssertEqual(settings["toolPermission"], "request-review")
            let args = try XCTUnwrap(record["arguments"] as? [String])
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--model")) + 1], "gemini-api://models/" + model)
        }
        let first = try XCTUnwrap(records.first)
        let last = try XCTUnwrap(records.last)
        let profile = try XCTUnwrap(first["home"] as? String)
        XCTAssertEqual(URL(fileURLWithPath: profile).deletingLastPathComponent().path, apiRoot.path)
        XCTAssertEqual(last["home"] as? String, profile)
        XCTAssertEqual((last["arguments"] as? [String])?.suffix(2), ["--conversation", "provider:thread"])
        XCTAssertThrowsError(try connection.send("wrong route", attachments: [], executable: executable, project: root,
                                                model: models[0], resume: "agy:account-thread"))
        GeminiConnection.sessionAPIKey = nil
        XCTAssertThrowsError(try connection.send("wrong route", attachments: [], executable: executable, project: root,
                                                model: models[0], resume: try XCTUnwrap(thread)))
    }
}
