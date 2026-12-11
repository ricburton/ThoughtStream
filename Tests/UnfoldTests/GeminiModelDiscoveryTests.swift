import Foundation
import XCTest
@testable import ThoughtStream

@MainActor
final class GeminiModelDiscoveryTests: XCTestCase {
    func testAntigravityPreservesRuntimeSlugsAndExplicitGoogleSignIn() async throws {
        let original = AccountProvider.gemini.prefersSignIn
        defer { AccountProvider.gemini.prefersSignIn = original }
        for explicitGoogle in [false, true] {
            AccountProvider.gemini.prefersSignIn = explicitGoogle
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let argsCheck = explicitGoogle
                ? #"[ "$#" = 3 ] && [ "$1" = --settings ] && [ "$2" = '{"modelProvider":""}' ] && [ "$3" = models ]"#
                : #"[ "$#" = 1 ] && [ "$1" = models ]"#
            let executable = try fixture("agy", directory: directory, script: """
                \(argsCheck) || exit 2
                [ "$NO_COLOR" = 1 ] || exit 3
                if read -r input; then exit 4; fi
                echo 'Fetching available models...'
                printf 'gemini-4-neon-high\\tGemini 4 Neon (High)\\n'
                printf 'gemini-4-neon-high\\tDuplicate\\n'
                printf 'gemini-4-neon-xhigh\\tGemini 4 Neon (XHigh)\\n'
                printf 'next-release\\tFuture model\\n'
                """)
            let models = try await GeminiModelDiscovery.models(executable: executable)
            XCTAssertEqual(models.compactMap { $0["model"] as? String }, ["gemini-4-neon-high", "gemini-4-neon-xhigh", "next-release"])
            XCTAssertEqual(models.compactMap { $0["displayName"] as? String }, ["Gemini 4 Neon (High)", "Gemini 4 Neon (XHigh)", "Future model"])
        }
    }

    func testLegacyCLIUsesMetadataCommandAndSelectableIDs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = try fixture("gemini", directory: directory, script: """
            case "$*" in
                'models list --help') echo 'gemini models list' ;;
                'models list -o json')
                    [ "$GEMINI_TELEMETRY_ENABLED" = false ] || exit 2
                    echo '[{"modelId":"gemini-pro-customtools","id":"old","displayName":"Gemini Pro"},{"id":"auto","name":"Auto"},{"id":"auto"},{"id":"unlabelled"}]'
                    ;;
                *) exit 3 ;;
            esac
            """)
        let models = try await GeminiModelDiscovery.models(executable: executable)
        XCTAssertEqual(models.compactMap { $0["model"] as? String }, ["gemini-pro-customtools", "auto", "unlabelled"])
        XCTAssertEqual(models.compactMap { $0["displayName"] as? String }, ["Gemini Pro", "Auto", "unlabelled"])
    }

    func testUnsupportedLegacyCLINeverReceivesPositionalPrompt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = try fixture("gemini", directory: directory, script: #"""
            if [ "$*" = "models list --help" ]; then
                echo 'gemini [prompt]'
                exit
            fi
            touch "$0.prompt"
            """#)
        do {
            _ = try await GeminiModelDiscovery.models(executable: executable)
            XCTFail("An unsupported metadata command must fail before the CLI receives a prompt")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("does not support listing models"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: executable.path + ".prompt"))
    }

    func testLiveModelDiscoveryWithInstalledGoogleCLIsWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["THOUGHTSTREAM_GEMINI_LIVE_TEST"] == "1" else {
            throw XCTSkip("Opt in to model discovery with configured Antigravity and Gemini CLIs")
        }
        for antigravity in [true, false] {
            let executable = try GeminiConnection.executable(antigravity: antigravity)
            let models = try await GeminiModelDiscovery.models(executable: executable)
            let ids = models.compactMap { $0["model"] as? String }
            XCTAssertFalse(ids.isEmpty)
            XCTAssertEqual(Set(ids).count, models.count)
            if antigravity {
                let neon = ids.filter { $0.hasPrefix("gemini-4-neon-") }
                print("Antigravity listed \(models.count) models, including \(neon.joined(separator: ", ")).")
            } else {
                print("Gemini CLI listed \(models.count) models.")
            }
        }
    }

    func testAPIChatModelsKeepTextCapableAndUnrecognizedReleases() {
        func model(_ id: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            ["name": "models/" + id, "supportedGenerationMethods": ["generateContent"]].merging(extra) { _, value in value }
        }
        XCTAssertEqual(GeminiConnection.chatModelID(from: model("new-release")), "new-release")
        XCTAssertEqual(GeminiConnection.chatModelID(from: model("gemini-3-pro-image", ["outputModalities": ["IMAGE", "TEXT"]])), "gemini-3-pro-image")
        XCTAssertNil(GeminiConnection.chatModelID(from: model("audio-output", ["outputModalities": ["AUDIO"]])))
        XCTAssertNil(GeminiConnection.chatModelID(from: model("audio-input", ["inputModalities": ["AUDIO"]])))
        XCTAssertNil(GeminiConnection.chatModelID(from: model("embedding", ["supportedGenerationMethods": ["embedContent"]])))
        for id in ["gemini-3.8-flash-tts", "gemini-3.5-transcribe", "lyria-3.5", "imagen-4", "veo-3",
                   "antigravity-preview-latest", "deep-research-max-preview-04-2026"] {
            XCTAssertNil(GeminiConnection.chatModelID(from: model(id)), id)
        }
    }

    func testLiveAPIKeyModelDiscoveryWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["THOUGHTSTREAM_GEMINI_LIVE_TEST"] == "1",
              let key = ProcessInfo.processInfo.environment[GeminiConnection.apiKeyVariable], !key.isEmpty else {
            throw XCTSkip("Opt in to model discovery with a configured Gemini API key")
        }
        let models = try await GeminiConnection.models(apiKey: key)
        let ids = models.compactMap { $0["model"] as? String }
        XCTAssertFalse(ids.isEmpty)
        XCTAssertEqual(Set(ids).count, models.count)
        print("Gemini API listed \(ids.count) compatible models. Neon listed: \(ids.contains("gemini-4-neon")).")
    }

    private func fixture(_ name: String, directory: URL, script: String) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: url)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}
