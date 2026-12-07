import Foundation
import Security
import Testing
@testable import PlainsayCore

@Suite("Keychain wrapper")
struct KeychainTests {
    private final class State: @unchecked Sendable {
        var updateStatuses: [OSStatus] = []
        var addStatuses: [OSStatus] = []
        var deleteStatus: OSStatus = errSecSuccess
        var copyResult: (OSStatus, CFTypeRef?) = (errSecItemNotFound, nil)
        var updateCalls = 0
        var addCalls = 0
        var deleteCalls = 0
        var lastUpdatedData: Data?
        var lastAddedData: Data?
        var lastAccessible: String?
    }

    private func makeBackend(_ state: State) -> Keychain.Backend {
        Keychain.Backend(
            update: { _, attributes in
                state.updateCalls += 1
                let dict = attributes as NSDictionary
                state.lastUpdatedData = dict[kSecValueData] as? Data
                state.lastAccessible = dict[kSecAttrAccessible] as? String
                return state.updateStatuses.isEmpty ? errSecSuccess : state.updateStatuses.removeFirst()
            },
            add: { attributes in
                state.addCalls += 1
                let dict = attributes as NSDictionary
                state.lastAddedData = dict[kSecValueData] as? Data
                state.lastAccessible = dict[kSecAttrAccessible] as? String
                return state.addStatuses.isEmpty ? errSecSuccess : state.addStatuses.removeFirst()
            },
            copyMatching: { _ in state.copyResult },
            delete: { _ in
                state.deleteCalls += 1
                return state.deleteStatus
            }
        )
    }

    @Test("Update-vs-add race: errSecDuplicateItem on add retries update and succeeds")
    func setRetriesUpdateOnDuplicateRace() {
        let state = State()
        state.updateStatuses = [errSecItemNotFound, errSecSuccess]
        state.addStatuses = [errSecDuplicateItem]

        let saved = Keychain.set("secret-key", account: "test-account", backend: makeBackend(state))

        #expect(saved)
        #expect(state.updateCalls == 2)
        #expect(state.addCalls == 1)
        #expect(state.lastUpdatedData == Data("secret-key".utf8))
        #expect(state.lastAccessible == (kSecAttrAccessibleAfterFirstUnlock as String))
    }

    @Test("Keychain.set returns false when update, add, or retry update fails")
    func setReportsErrors() {
        let authFail = State()
        authFail.updateStatuses = [errSecAuthFailed]
        #expect(!Keychain.set("secret", account: "test-account", backend: makeBackend(authFail)))
        #expect(authFail.addCalls == 0)

        let addFail = State()
        addFail.updateStatuses = [errSecItemNotFound]
        addFail.addStatuses = [errSecInteractionNotAllowed]
        #expect(!Keychain.set("secret", account: "test-account", backend: makeBackend(addFail)))
        #expect(addFail.updateCalls == 1)
        #expect(addFail.addCalls == 1)

        let retryFail = State()
        retryFail.updateStatuses = [errSecItemNotFound, errSecAuthFailed]
        retryFail.addStatuses = [errSecDuplicateItem]
        #expect(!Keychain.set("secret", account: "test-account", backend: makeBackend(retryFail)))
        #expect(retryFail.updateCalls == 2)
        #expect(retryFail.addCalls == 1)
    }

    @Test("Setting an empty value deletes the item and propagates delete status")
    func emptySetDelegatesToDelete() {
        let missing = State()
        missing.deleteStatus = errSecItemNotFound
        #expect(Keychain.set("", account: "test-account", backend: makeBackend(missing)))
        #expect(missing.deleteCalls == 1)
        #expect(missing.updateCalls == 0 && missing.addCalls == 0)

        let failed = State()
        failed.deleteStatus = errSecAuthFailed
        #expect(!Keychain.set("", account: "test-account", backend: makeBackend(failed)))
        #expect(failed.deleteCalls == 1)
    }

    @Test("Keychain.get returns UTF-8 strings and nil on errors, empty data, or invalid UTF-8")
    func getHandlesValuesAndErrors() {
        let ok = State()
        ok.copyResult = (errSecSuccess, Data("api-token".utf8) as CFData)
        #expect(Keychain.get(account: "test-account", backend: makeBackend(ok)) == "api-token")

        let empty = State()
        empty.copyResult = (errSecSuccess, Data() as CFData)
        #expect(Keychain.get(account: "test-account", backend: makeBackend(empty)) == nil)

        let invalidUTF8 = State()
        invalidUTF8.copyResult = (errSecSuccess, Data([0xFF, 0xFE]) as CFData)
        #expect(Keychain.get(account: "test-account", backend: makeBackend(invalidUTF8)) == nil)

        let err = State()
        err.copyResult = (errSecInteractionNotAllowed, nil)
        #expect(Keychain.get(account: "test-account", backend: makeBackend(err)) == nil)
    }

    @Test("Keychain.delete treats success and item-not-found as true, other errors as false")
    func deleteStatusMapping() {
        let success = State()
        success.deleteStatus = errSecSuccess
        #expect(Keychain.delete(account: "test-account", backend: makeBackend(success)))

        let notFound = State()
        notFound.deleteStatus = errSecItemNotFound
        #expect(Keychain.delete(account: "test-account", backend: makeBackend(notFound)))

        let denied = State()
        denied.deleteStatus = errSecInteractionNotAllowed
        #expect(!Keychain.delete(account: "test-account", backend: makeBackend(denied)))
    }
}
