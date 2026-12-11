import AppKit
import XCTest
@testable import ThoughtStream

@MainActor
final class ModelCatalogTests: XCTestCase {
    func testGeminiDiscoveryKeepsRuntimeCatalogsSeparateAndAPIKeysSessionScoped() throws {
        let suite = "GeminiCatalogSources-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = ModelCatalog(defaults: defaults)
        try catalog.add(id: "custom-google", name: "My model", for: .gemini)
        catalog.update([["model": "gemini-4-neon-high"], ["model": "gemini-4-neon-xhigh"]], for: .gemini)
        XCTAssertEqual(catalog.defaultModel(for: .gemini, saved: nil), "gemini-4-neon-xhigh")
        XCTAssertEqual(catalog.defaultModel(for: .gemini, saved: "gemini-4-neon-high"), "gemini-4-neon-high")
        XCTAssertEqual(catalog.defaultModel(for: .gemini, saved: "gemini-4-neon"), "gemini-4-neon-xhigh")
        catalog.selectGeminiSource(.legacyGoogle)
        catalog.update([["model": "legacy-only"]], for: .gemini)
        catalog.selectGeminiSource(.apiKey)
        catalog.update([["model": "api-only"]], for: .gemini)
        XCTAssertEqual(catalog.defaultModel(for: .gemini, saved: "gemini-4-neon-high"), "api-only")
        XCTAssertEqual(catalog.defaultModel(for: .gemini, saved: "custom-google"), "custom-google")
        let reopened = ModelCatalog(defaults: defaults)
        XCTAssertEqual(reopened.models(for: .gemini).compactMap(ModelCatalog.identifier),
                       ["gemini-4-neon-high", "gemini-4-neon-xhigh", "custom-google"])
        reopened.selectGeminiSource(.legacyGoogle)
        XCTAssertEqual(reopened.models(for: .gemini).compactMap(ModelCatalog.identifier), ["legacy-only", "custom-google"])
        reopened.selectGeminiSource(.apiKey)
        XCTAssertTrue(reopened.needsRefresh(for: .gemini))
        XCTAssertFalse(reopened.models(for: .gemini).contains { ModelCatalog.identifier($0) == "api-only" })
    }

    func testCodexUsesStrongestAdvertisedDefaultAndHonorsExplicitChoices() {
        let catalog = ModelCatalog(defaults: nil)
        catalog.update([["model": "gpt-6-astra"], ["model": "gpt-6.2-astra"]], for: .codex)
        XCTAssertEqual(catalog.defaultModel(for: .codex, saved: nil), "gpt-6.2-astra")
        XCTAssertEqual(catalog.defaultModel(for: .codex, saved: "gpt-6-astra"), "gpt-6-astra")
        catalog.update([["model": "gpt-6-astra"]], for: .codex)
        XCTAssertEqual(catalog.defaultModel(for: .codex, saved: nil), "gpt-6-astra")
        catalog.update([["model": "gpt-6.2-astra"], ["model": "gpt-6.3-astra"]], for: .codex)
        XCTAssertEqual(catalog.defaultModel(for: .codex, saved: nil), "gpt-6.3-astra")
        XCTAssertEqual(catalog.defaultModel(for: .codex, saved: "gpt-6.2-astra"), "gpt-6.2-astra")
    }

    func testAccountChangeDropsOldAvailabilityButKeepsCustomModelsAndOtherProviders() throws {
        let suite = "ModelCatalogAccountTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = ModelCatalog(defaults: defaults)
        try catalog.add(id: "my-private-model", name: "My custom model", for: .gemini)
        catalog.update([["model": "old-account-only"]], for: .gemini)
        catalog.update([["model": "grok-account-model"]], for: .grok)
        catalog.invalidateAvailability(for: .gemini)
        let restored = ModelCatalog(defaults: defaults)
        XCTAssertTrue(restored.needsRefresh(for: .gemini))
        XCTAssertFalse(restored.models(for: .gemini).contains { $0["model"] as? String == "old-account-only" })
        XCTAssertTrue(restored.models(for: .gemini).contains { $0["model"] as? String == "my-private-model" })
        XCTAssertTrue(restored.models(for: .grok).contains { $0["model"] as? String == "grok-account-model" })
        XCTAssertFalse(catalog.needsRefresh(for: .grok))
        XCTAssertTrue(restored.needsRefresh(for: .grok), "Relaunch must check even a recently cached catalog")
    }

    func testDiscoveryAndCustomModelsSurviveRelaunchAndStayProviderScoped() throws {
        let suite = "ModelCatalogTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = ModelCatalog(defaults: defaults)
        XCTAssertTrue(catalog.models(for: .claude).contains { $0["model"] as? String == "claude-fable-5-2" })
        try catalog.add(id: " claude-future-9[1m] ", name: "Future Claude", for: .claude)
        try catalog.add(id: "custom-codex", name: "Custom Codex", for: .codex)
        catalog.update([["model": "claude-discovered-10", "displayName": "Discovered Claude", "supportedReasoningEfforts": [["reasoningEffort": "max"]]]], for: .claude)
        // A failed/empty refresh must not erase an earlier successful discovery.
        catalog.update([], for: .claude)
        let restored = ModelCatalog(defaults: defaults)
        let claude = restored.models(for: .claude)
        XCTAssertTrue(claude.contains { $0["model"] as? String == "claude-future-9[1m]" && $0["displayName"] as? String == "Future Claude" })
        XCTAssertTrue(claude.contains { $0["model"] as? String == "claude-discovered-10" })
        XCTAssertFalse(claude.contains { $0["model"] as? String == "custom-codex" })
        XCTAssertTrue(restored.models(for: .codex).contains { $0["model"] as? String == "custom-codex" })
        XCTAssertFalse(catalog.needsRefresh(for: .claude))
        XCTAssertTrue(restored.needsRefresh(for: .claude))
        XCTAssertTrue(restored.needsRefresh(for: .claude, now: Date().addingTimeInterval(7 * 60 * 60)))
        XCTAssertTrue(restored.needsRefresh(for: .codex))
    }

    func testDiscoveryDeduplicatesWithoutLosingCapabilitiesOrCustomNames() throws {
        let catalog = ModelCatalog(defaults: nil)
        XCTAssertThrowsError(try catalog.add(id: " \n", name: "Empty", for: .claude))
        XCTAssertThrowsError(try catalog.add(id: "not a model", name: "Invalid", for: .claude))
        try catalog.add(id: "claude-fable-5-2", name: "My Fable", for: .claude)
        catalog.update([
            ["model": "claude-fable-5-2", "displayName": "Fable 5.2", "supportedReasoningEfforts": [["reasoningEffort": "xhigh"]]],
            ["model": "claude-fable-5-2"], ["model": ""], ["id": "next-release", "displayName": "Next release"]
        ], for: .claude)
        let entries = catalog.models(for: .claude)
        let fable = entries.filter { $0["model"] as? String == "claude-fable-5-2" }
        XCTAssertEqual(fable.count, 1)
        XCTAssertEqual(fable.first?["displayName"] as? String, "My Fable")
        XCTAssertEqual((fable.first?["supportedReasoningEfforts"] as? [[String: String]])?.first?["reasoningEffort"], "xhigh")
        XCTAssertTrue(entries.contains { $0["model"] as? String == "next-release" })
    }

    func testAutomaticRefreshFindsNewModelsWithinFifteenMinutes() {
        let catalog = ModelCatalog(defaults: nil)
        let before = Date()
        catalog.update([["model": "gpt-6.3-astra"]], for: .codex)
        let after = Date()
        XCTAssertFalse(catalog.needsRefresh(for: .codex, now: before.addingTimeInterval(14 * 60)))
        XCTAssertTrue(catalog.needsRefresh(for: .codex, now: after.addingTimeInterval(15 * 60)))
        catalog.update([], for: .codex)
        XCTAssertTrue(catalog.needsRefresh(for: .codex, now: after.addingTimeInterval(15 * 60)),
                      "An empty response must not postpone retrying discovery")
    }

    func testAstra63AppearsWithOlderCachedModelsAndKeepsLiveCapabilities() throws {
        let catalog = ModelCatalog(defaults: nil)
        catalog.update([["model": "gpt-6-astra"]], for: .codex)
        XCTAssertTrue(catalog.models(for: .codex).contains { $0["model"] as? String == "gpt-6.3-astra" })
        try catalog.add(id: "gpt-6.3-astra", name: "My Astra", for: .codex)
        catalog.update([["model": "gpt-6.3-astra", "additionalSpeedTiers": ["fast"]]], for: .codex)
        let entries = catalog.models(for: .codex).filter { $0["model"] as? String == "gpt-6.3-astra" }
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?["displayName"] as? String, "My Astra")
        XCTAssertEqual(entries.first?["additionalSpeedTiers"] as? [String], ["fast"])
    }

    func testAstra63CatalogRefreshPreservesExistingConversationAcrossRestore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(project: root, storageRoot: root)
        let old = InferenceSettings(model: "gpt-6-astra", effort: "max", tier: "fast")
        session.setInferenceSettings(old)
        let workspace = WorkspaceWindow(restoredSessions: [session],
                                        stateStore: WorkspaceStateStore(url: root.appendingPathComponent("workspace.json")),
                                        modelCatalog: ModelCatalog(defaults: nil))
        defer { workspace.stopAll(); workspace.window?.close() }
        session.onModels?([["model": "gpt-6.3-astra", "displayName": "GPT-6.3 Astra"]])
        XCTAssertEqual(workspace.chosenSettings, old)
        let restored = Session(project: root, id: session.id, storageRoot: root)
        XCTAssertEqual(restored.inferenceSettings, old)
    }

    func testPickerAddsAndKeepsCustomModelAcrossCatalogUpdatesAndReopening() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(project: root, storageRoot: root, provider: .claude)
        session.setInferenceSettings(InferenceSettings(model: "claude-fable-5-1[1m]", effort: "high", tier: "default"))
        let original = InferenceSettings.load(provider: .claude)
        defer { original.save(provider: .claude) }
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        let workspace = WorkspaceWindow(restoredSessions: [session], stateStore: store, modelCatalog: ModelCatalog(defaults: nil))
        defer { workspace.stopAll(); workspace.window?.close() }
        XCTAssertEqual(workspace.chosenSettings.model, "claude-fable-5-1[1m]", "Adding Fable 5.2 must preserve a conversation's existing choice")
        try workspace.addCustomModel(id: "claude-new-release", name: "New Claude")
        XCTAssertEqual(session.inferenceSettings.model, "claude-new-release")
        session.onModels?([["model": "claude-fable-5-2", "displayName": "Fable 5.2"]])
        XCTAssertEqual(workspace.chosenSettings.model, "claude-new-release")
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let picker = try XCTUnwrap(descendants(try XCTUnwrap(workspace.window?.contentView)).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Model" })
        XCTAssertNotNil(picker.item(withTitle: "Add Model…"))
        XCTAssertNotNil(picker.item(withTitle: "Refresh Models"))
        XCTAssertEqual(picker.selectedItem?.title, "New Claude")
        let add = try XCTUnwrap(picker.item(withTitle: "Add Model…"))
        picker.select(add)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(add.action), to: add.target, from: add))
        XCTAssertEqual(picker.selectedItem?.representedObject as? String, "claude-new-release", "A menu action must not become the selected model")
        let sheet = try XCTUnwrap(workspace.window?.attachedSheet)
        let inputs = descendants(try XCTUnwrap(sheet.contentView)).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        let id = try XCTUnwrap(inputs.first { $0.accessibilityLabel() == "Model ID" })
        let name = try XCTUnwrap(inputs.first { $0.accessibilityLabel() == "Display name (optional)" })
        id.stringValue = "claude-from-sheet"; name.stringValue = "From sheet"
        workspace.window?.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(workspace.chosenSettings.model, "claude-from-sheet")
        let restored = Session(project: root, id: session.id, storageRoot: root, provider: .claude)
        XCTAssertEqual(restored.inferenceSettings.model, "claude-from-sheet")
    }

    func testClaudeDiscoveryPreservesUnknownModelsAndEffortsWithoutEnablingTools() {
        let records = ClaudeConnection.modelRecords([
            ["value": "claude-unreleased-12", "displayName": "Future Model", "supportedEffortLevels": ["low", "max"], "supportsFastMode": true],
            ["value": ""], ["id": "custom-endpoint-model"]
        ])
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0]["model"] as? String, "claude-unreleased-12")
        XCTAssertEqual(records[0]["supportsFastMode"] as? Bool, true)
        XCTAssertEqual((records[0]["supportedReasoningEfforts"] as? [[String: String]])?.map { $0["reasoningEffort"]! }, ["low", "max"])
        let arguments = ClaudeConnection.discoveryArguments
        XCTAssertFalse(arguments.contains("--resume"))
        XCTAssertTrue(arguments.contains("--no-session-persistence"))
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--tools")! + 1], "")
        XCTAssertTrue(arguments.contains("{\"disableAllHooks\":true}"))
    }

    func testClaudeAliasesResolveToVersionedModelsAndUseAdvertisedFastSupport() throws {
        let records = ClaudeConnection.modelRecords([
            ["value": "future", "resolvedModel": "claude-future-12", "displayName": "Future Claude", "supportsFastMode": true, "supportedEffortLevels": ["high"]],
            ["value": "opus", "resolvedModel": "claude-opus-5-5", "supportsFastMode": false],
            ["value": "default", "resolvedModel": "claude-fable-5-1"]
        ])
        XCTAssertEqual(records.compactMap { $0["model"] as? String }, ["claude-future-12", "claude-opus-5-5", "default"])
        XCTAssertTrue(InferenceSettings.supportsClaudeFastMode("claude-future-12", in: records))
        XCTAssertTrue(InferenceSettings.supportsClaudeFastMode("future", in: records))
        XCTAssertFalse(InferenceSettings.supportsClaudeFastMode("opus", in: records), "Explicit capability metadata overrides a historical fallback")
        let settings = InferenceSettings(model: "claude-future-12", effort: "high", tier: "fast")
        XCTAssertTrue(ClaudeConnection.arguments(settings: settings, mode: .workspace, resume: nil, fork: false, models: records).contains("{\"fastMode\":true}"))
        let suite = "ModelFastTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.save(to: defaults, provider: .claude)
        XCTAssertEqual(InferenceSettings.load(from: defaults, provider: .claude), settings)
    }

    func testClaudeConnectionChecksDynamicFastCapabilityBeforeStartingSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for supported in [true, false] {
            let executable = root.appendingPathComponent("claude-\(supported).py")
            let log = root.appendingPathComponent("arguments-\(supported).jsonl")
            let script = """
            #!/usr/bin/env python3
            import json, sys
            with open(\(String(reflecting: log.path)), 'a') as output:
                output.write(json.dumps(sys.argv[1:]) + '\\n')
            for line in sys.stdin:
                request = json.loads(line)
                if request.get('type') == 'control_request':
                    models = [{'value': 'future', 'resolvedModel': 'claude-future-12', 'supportsFastMode': \(supported ? "True" : "False")}]
                    response = {'type': 'control_response', 'response': {'subtype': 'success', 'request_id': request['request_id'], 'response': {'models': models}}}
                    print(json.dumps(response), flush=True)
            """
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let session = Session(project: root, storageRoot: root, provider: .claude)
            defer { session.stop() }
            let settings = InferenceSettings(model: "claude-future-12", effort: "high", tier: "fast")
            session.setInferenceSettings(settings)
            do {
                try await session.connect(executable)
                XCTAssertTrue(supported, "Unsupported Fast must fail before starting a normal session")
                XCTAssertTrue(session.ready)
            } catch {
                XCTAssertFalse(supported, error.localizedDescription)
                XCTAssertFalse(session.ready)
            }
            let launches = try String(contentsOf: log).split(separator: "\n").map {
                try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String])
            }
            XCTAssertEqual(launches.count, supported ? 2 : 1)
            XCTAssertTrue(try XCTUnwrap(launches.first).contains("--no-session-persistence"))
            if supported { XCTAssertTrue(try XCTUnwrap(launches.last).contains("{\"fastMode\":true}")) }
            XCTAssertEqual(session.inferenceSettings, settings)
        }
    }

    func testRefreshPreservesEffortWhileExplicitModelChangesUseAdvertisedDefault() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(project: root, storageRoot: root, provider: .claude)
        let saved = InferenceSettings(model: "claude-original", effort: "max", tier: "default")
        session.setInferenceSettings(saved)
        let original = InferenceSettings.load(provider: .claude)
        defer { original.save(provider: .claude) }
        let workspace = WorkspaceWindow(restoredSessions: [session], stateStore: WorkspaceStateStore(url: root.appendingPathComponent("workspace.json")), modelCatalog: ModelCatalog(defaults: nil))
        defer { workspace.stopAll(); workspace.window?.close() }
        let catalog: [[String: Any]] = [
            ["model": saved.model, "supportedReasoningEfforts": [["reasoningEffort": "low"]]],
            ["model": "claude-next", "supportsFastMode": true, "defaultReasoningEffort": "high", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]]],
            ["model": "claude-added", "defaultReasoningEffort": "medium", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "medium"]]]
        ]
        workspace.applyModelList(catalog)
        XCTAssertEqual(workspace.chosenSettings, saved, "Background discovery must not silently change the next message's effort")
        XCTAssertEqual(session.inferenceSettings, saved)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let picker = try XCTUnwrap(descendants(try XCTUnwrap(workspace.window?.contentView)).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Model" })
        picker.select(try XCTUnwrap(picker.itemArray.first { $0.representedObject as? String == "claude-next" }))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(picker.action), to: picker.target, from: picker))
        XCTAssertEqual(workspace.chosenSettings.effort, "high")
        XCTAssertEqual(session.inferenceSettings, workspace.chosenSettings)
        let speed = try XCTUnwrap(descendants(try XCTUnwrap(workspace.window?.contentView)).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Speed" })
        let fast = try XCTUnwrap(speed.itemArray.first { $0.representedObject as? String == "fast" })
        XCTAssertTrue(fast.isEnabled, "New Claude models use discovered Fast support without a name allowlist")
        speed.select(fast)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(speed.action), to: speed.target, from: speed))
        XCTAssertEqual(session.inferenceSettings.tier, "fast")
        try workspace.addCustomModel(id: "claude-added", name: "Added")
        XCTAssertEqual(workspace.chosenSettings.effort, "medium")
        XCTAssertEqual(session.inferenceSettings, workspace.chosenSettings, "Add Model must persist the same effort the picker shows")
        let reopened = Session(project: root, id: session.id, storageRoot: root, provider: .claude)
        XCTAssertEqual(reopened.inferenceSettings, workspace.chosenSettings)
    }

    func testCustomCodexModelUsesStandardAndDuplicateDisplayNamesRemainSelectable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(project: root, storageRoot: root, provider: .codex)
        session.setInferenceSettings(InferenceSettings(model: "gpt-6.1-sol", effort: "high", tier: "ultrafast"))
        let original = InferenceSettings.load(provider: .codex)
        defer { original.save(provider: .codex) }
        let workspace = WorkspaceWindow(restoredSessions: [session], stateStore: WorkspaceStateStore(url: root.appendingPathComponent("workspace.json")), modelCatalog: ModelCatalog(defaults: nil))
        defer { workspace.stopAll(); workspace.window?.close() }
        workspace.applyModelList([["model": "first", "displayName": "Shared name"], ["model": "second", "displayName": "Shared name"]])
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let picker = try XCTUnwrap(descendants(try XCTUnwrap(workspace.window?.contentView)).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Model" })
        XCTAssertEqual(picker.itemArray.filter { $0.title == "Shared name" }.compactMap { $0.representedObject as? String }, ["first", "second"])
        try workspace.addCustomModel(id: "custom-endpoint-model", name: "My model")
        XCTAssertEqual(workspace.chosenSettings.model, "custom-endpoint-model")
        XCTAssertEqual(workspace.chosenSettings.tier, "default", "Unknown models must not inherit an unadvertised speed tier")
        XCTAssertEqual(session.inferenceSettings.tier, "default")
    }

    func testLiveClaudeCatalogWithoutSendingPromptWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["THOUGHTSTREAM_MODEL_DISCOVERY_TEST"] == "1" else { throw XCTSkip("Opt-in catalog-only discovery") }
        let records = try await ProviderModelDiscovery.models(for: .claude, executable: ClaudeConnection.executable())
        XCTAssertTrue(records.contains { $0["model"] as? String == "claude-fable-5-2" && $0["displayName"] as? String == "Fable 5.2" })
    }

    func testCodexDiscoveryPaginatesWithoutStartingAConversation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("catalog.py"), log = root.appendingPathComponent("requests.jsonl")
        let script = """
        #!/usr/bin/env python3
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            with open(\(String(reflecting: log.path)), 'a') as output:
                output.write(json.dumps(request) + '\\n')
            if 'id' not in request:
                continue
            result = {}
            if request.get('method') == 'model/list':
                if request.get('params', {}).get('cursor') == 'second':
                    result = {'data': [{'model': 'future-model', 'displayName': 'Future model'}]}
                else:
                    result = {'data': [{'model': 'first-model'}], 'nextCursor': 'second'}
            print(json.dumps({'id': request['id'], 'result': result}), flush=True)
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let records = try await ProviderModelDiscovery.models(for: .codex, executable: executable)
        XCTAssertEqual(records.compactMap { $0["model"] as? String }, ["first-model", "future-model"])
        let methods = try String(contentsOf: log).split(separator: "\n").compactMap { line -> String? in
            let event = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return event?["method"] as? String
        }
        XCTAssertEqual(methods, ["initialize", "initialized", "model/list", "model/list"])
    }
}
