import AppKit
import XCTest
@testable import ThoughtStream

@MainActor
final class ErgoProviderTests: XCTestCase {
    func testCatalogUsesInferenceProfilesAndKeepsChoicesProviderScoped() throws {
        let suite = "ErgoProviderTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = ModelCatalog(defaults: defaults)
        XCTAssertEqual(catalog.models(for: .ergo).compactMap(ModelCatalog.identifier),
                       ["global.amazon.ergo-1.0", "us.amazon.ergo-1.0"])
        XCTAssertEqual(InferenceSettings.load(from: defaults, provider: .ergo),
                       InferenceSettings(model: "global.amazon.ergo-1.0", effort: "max", tier: "default"))
        let choice = InferenceSettings(model: "us.amazon.ergo-1.0", effort: "high", tier: "default")
        choice.save(to: defaults, provider: .ergo)
        try catalog.add(id: "global.amazon.future-ergo", name: "Future Ergo", for: .ergo)
        catalog.update(ModelCatalog.ergoRecords, for: .ergo)
        XCTAssertEqual(InferenceSettings.load(from: defaults, provider: .ergo), choice)
        XCTAssertEqual(InferenceSettings.load(from: defaults), .preferred)
        let restored = ModelCatalog(defaults: defaults)
        XCTAssertTrue(restored.models(for: .ergo).contains { ModelCatalog.identifier($0) == "global.amazon.future-ergo" })
        XCTAssertFalse(restored.models(for: .codex).contains { ModelCatalog.identifier($0)?.contains("ergo") == true })
        XCTAssertEqual(InferenceSettings.tiers(for: .ergo), ["default"])
    }

    func testDiscoveryNeverLaunchesOpenAIModelCatalog() async throws {
        let records = try await ProviderModelDiscovery.models(for: .ergo, executable: URL(fileURLWithPath: "/does-not-exist"))
        XCTAssertEqual(records.compactMap(ModelCatalog.identifier), InferenceSettings.ergoModels.map(\.id))
        for record in records {
            let efforts = (record["supportedReasoningEfforts"] as? [[String: String]])?.compactMap { $0["reasoningEffort"] }
            XCTAssertEqual(efforts, ["max", "xhigh", "high", "medium", "low"])
        }
    }

    func testAccountRequiresBedrockKeyAndHidesLocalSignIn() async throws {
        XCTAssertEqual(AccountProvider.ergo.agent, .ergo)
        XCTAssertFalse(AccountProvider.ergo.supportsLocalSignIn)
        XCTAssertEqual(AccountProvider.ergo.dashboard.host, "us-west-2.console.aws.amazon.com")
        var submissions = 0
        let controls = ProviderAccountControls.all { _, _, _ in submissions += 1; return "Fixture" }
        let ergo = try XCTUnwrap(controls.first { $0.provider == .ergo })
        XCTAssertTrue(ergo.connectLocal.isHidden)
        XCTAssertEqual(ergo.keyField.accessibilityLabel(), "Amazon Bedrock API key")
        ergo.connectLocal.performClick(nil)
        await Task.yield()
        XCTAssertEqual(submissions, 0)
        do {
            _ = try await AccountProvider.ergo.connect(apiKey: nil, executable: nil,
                                                       sessions: { [] }, configureQueue: { _ in }, status: { _ in })
            XCTFail("Ergo must not fall back to an OpenAI sign-in")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Bedrock API key"))
        }
    }

    func testPickerPreservesSavedModelAndShowsReasoningWithoutSpeedTiers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ErgoPicker-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = Session(project: directory, storageRoot: directory, provider: .ergo)
        let choice = InferenceSettings(model: "us.amazon.ergo-1.0", effort: "high", tier: "default")
        session.setInferenceSettings(choice)
        let workspace = WorkspaceWindow(restoredSessions: [session],
                                        stateStore: WorkspaceStateStore(url: directory.appendingPathComponent("workspace.json")),
                                        modelCatalog: ModelCatalog(defaults: nil))
        defer { workspace.stopAll(); workspace.window?.close() }
        let content = try XCTUnwrap(workspace.window?.contentView)
        let controls = descendants(content).compactMap { $0 as? NSPopUpButton }
        XCTAssertNotNil(controls.first { $0.accessibilityLabel() == "Agent provider" }?.item(withTitle: "Amazon Ergo"))
        let picker = try XCTUnwrap(controls.first { $0.accessibilityLabel() == "Model" })
        XCTAssertEqual(picker.selectedItem?.representedObject as? String, choice.model)
        XCTAssertEqual(controls.first { $0.accessibilityLabel() == "Reasoning effort" }?.isHidden, false)
        XCTAssertEqual(controls.first { $0.accessibilityLabel() == "Speed" }?.isHidden, true)
        XCTAssertEqual(workspace.chosenSettings, choice)
        XCTAssertEqual(ModelBrand(provider: .ergo), .amazon)
        XCTAssertNotNil(ModelBrand(provider: .ergo).image)
        XCTAssertTrue(AgentProvider.ergo.needsInternet)
        XCTAssertEqual(Session(project: directory, id: session.id, storageRoot: directory, provider: .ergo).inferenceSettings, choice)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
