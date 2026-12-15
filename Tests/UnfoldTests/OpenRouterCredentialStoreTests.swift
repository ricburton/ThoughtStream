import Foundation
import Security
import XCTest
@testable import ThoughtStream

@MainActor
final class OpenRouterCredentialStoreTests: XCTestCase {
    func testSaveLoadAndRemoveUseOnlyTheScopedNonsynchronizedKeychainItem() throws {
        let backend = OpenRouterKeychainFixture()
        let store = OpenRouterCredentialStore(operations: backend.operations)
        XCTAssertNil(try store.load())
        try store.save("first-fixture-key")
        XCTAssertEqual(try store.load(), "first-fixture-key")
        try store.save("replacement-fixture-key")
        XCTAssertEqual(try store.load(), "replacement-fixture-key")
        try store.remove()
        XCTAssertNil(try store.load())
        try store.remove()

        XCTAssertEqual(backend.calls.filter { $0.operation == "add" }.count, 1)
        XCTAssertEqual(backend.calls.filter { $0.operation == "update" }.count, 2)
        for call in backend.calls {
            XCTAssertEqual(call.query[kSecClass as String] as? String, kSecClassGenericPassword as String)
            XCTAssertEqual(call.query[kSecAttrService as String] as? String, "app.unfold.native.openrouter")
            XCTAssertEqual(call.query[kSecAttrAccount as String] as? String, "default")
            XCTAssertEqual(call.query[kSecAttrSynchronizable as String] as? Bool, false)
            if call.operation != "add" { XCTAssertNil(call.query[kSecValueData as String]) }
            if call.operation == "load" {
                XCTAssertEqual(call.query[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String)
                XCTAssertEqual(call.query[kSecReturnData as String] as? Bool, true)
                XCTAssertEqual(call.query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
            }
            if call.operation == "update" {
                XCTAssertEqual(Set(call.attributes?.keys.map { $0 } ?? []), [kSecValueData as String])
            }
        }
    }

    func testLockedStartupReadThrowsWithoutAllowingAuthenticationUI() {
        let backend = OpenRouterKeychainFixture()
        backend.loadStatus = errSecInteractionNotAllowed
        let store = OpenRouterCredentialStore(operations: backend.operations)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? OpenRouterCredentialStoreError, .keychain(.load, errSecInteractionNotAllowed))
            XCTAssertTrue(error.localizedDescription.contains("Unlock your login keychain"))
        }
        XCTAssertEqual(backend.calls.count, 1)
        XCTAssertEqual(backend.calls[0].query[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String)
    }

    func testFailedSavePreservesOldCredentialAndNeverDeletesIt() throws {
        let backend = OpenRouterKeychainFixture()
        backend.data = Data("previous-fixture-key".utf8)
        backend.updateStatus = errSecAuthFailed
        let store = OpenRouterCredentialStore(operations: backend.operations)
        XCTAssertThrowsError(try store.save("replacement-fixture-key")) { error in
            XCTAssertEqual(error as? OpenRouterCredentialStoreError, .keychain(.save, errSecAuthFailed))
            XCTAssertFalse(error.localizedDescription.contains("replacement-fixture-key"))
            XCTAssertFalse(error.localizedDescription.contains("previous-fixture-key"))
        }
        XCTAssertEqual(try store.load(), "previous-fixture-key")
        XCTAssertEqual(backend.calls.map(\.operation), ["update", "load"])
    }

    func testFailedInitialSaveDoesNotClaimPersistence() {
        let backend = OpenRouterKeychainFixture()
        backend.addStatus = errSecNotAvailable
        let store = OpenRouterCredentialStore(operations: backend.operations)
        XCTAssertThrowsError(try store.save("fixture-key")) { error in
            XCTAssertEqual(error as? OpenRouterCredentialStoreError, .keychain(.save, errSecNotAvailable))
        }
        XCTAssertNil(backend.data)
        XCTAssertEqual(backend.calls.map(\.operation), ["update", "add"])
    }

    func testDuplicateItemRaceUpdatesInPlace() throws {
        let backend = OpenRouterKeychainFixture()
        backend.raceOnAdd = true
        let store = OpenRouterCredentialStore(operations: backend.operations)
        try store.save("replacement-fixture-key")
        XCTAssertEqual(try store.load(), "replacement-fixture-key")
        XCTAssertEqual(backend.calls.map(\.operation), ["update", "add", "update", "load"])
    }

    func testMalformedValuesAreRejectedWithoutExposingTheirContents() {
        let backend = OpenRouterKeychainFixture()
        let store = OpenRouterCredentialStore(operations: backend.operations)
        for key in ["", "two keys", "key\nnewline", "key\u{0}null"] {
            XCTAssertThrowsError(try store.save(key)) { error in
                XCTAssertEqual(error as? OpenRouterCredentialStoreError, .invalidCredential)
            }
        }
        XCTAssertTrue(backend.calls.isEmpty)
        for data in [Data([0xFF, 0xFF]), Data(), Data("malformed key".utf8)] {
            backend.data = data
            XCTAssertThrowsError(try store.load()) { error in
                XCTAssertEqual(error as? OpenRouterCredentialStoreError, .unreadableCredential)
                XCTAssertFalse(error.localizedDescription.contains("malformed key"))
            }
        }
    }

    func testFailedRemovalLeavesCredentialAvailable() throws {
        let backend = OpenRouterKeychainFixture()
        backend.data = Data("keep-fixture-key".utf8)
        backend.deleteStatus = errSecAuthFailed
        let store = OpenRouterCredentialStore(operations: backend.operations)
        XCTAssertThrowsError(try store.remove()) { error in
            XCTAssertEqual(error as? OpenRouterCredentialStoreError, .keychain(.remove, errSecAuthFailed))
        }
        XCTAssertEqual(try store.load(), "keep-fixture-key")
    }
}

@MainActor
private final class OpenRouterKeychainFixture {
    struct Call {
        let operation: String
        let query: [String: Any]
        let attributes: [String: Any]?
    }
    var data: Data?
    var calls: [Call] = []
    var loadStatus: OSStatus?
    var updateStatus: OSStatus?
    var addStatus: OSStatus?
    var deleteStatus: OSStatus?
    var raceOnAdd = false

    var operations: OpenRouterKeychainOperations {
        OpenRouterKeychainOperations(
            copyMatching: { [self] query in
                calls.append(Call(operation: "load", query: query, attributes: nil))
                if let loadStatus { return (loadStatus, nil) }
                if let data { return (errSecSuccess, data) }
                return (errSecItemNotFound, nil)
            },
            add: { [self] query in
                calls.append(Call(operation: "add", query: query, attributes: nil))
                if let addStatus { return addStatus }
                if raceOnAdd {
                    raceOnAdd = false
                    data = Data("racing-fixture-key".utf8)
                    return errSecDuplicateItem
                }
                guard data == nil else { return errSecDuplicateItem }
                data = query[kSecValueData as String] as? Data
                return errSecSuccess
            },
            update: { [self] query, attributes in
                calls.append(Call(operation: "update", query: query, attributes: attributes))
                if let updateStatus { return updateStatus }
                guard data != nil else { return errSecItemNotFound }
                data = attributes[kSecValueData as String] as? Data
                return errSecSuccess
            },
            delete: { [self] query in
                calls.append(Call(operation: "delete", query: query, attributes: nil))
                if let deleteStatus { return deleteStatus }
                guard data != nil else { return errSecItemNotFound }
                data = nil
                return errSecSuccess
            }
        )
    }
}
