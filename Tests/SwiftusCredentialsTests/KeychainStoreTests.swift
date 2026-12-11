import Foundation
import SwiftusCore
import Testing
@testable import SwiftusCredentials

/// GAP-3：内置 Keychain 来源（用内存 backend 守语义，不在 CI 机器上读写真实钥匙串）。
@ContextTreeActor
@Suite("Keychain 凭据来源")
struct KeychainStoreTests {
    @Test("StoreCredentials 经 Keychain 完成 refresh / update / 覆盖")
    func storeCredentialsRoundTrip() async throws {
        let backend = FakeKeychainBackend()
        let store = KeychainCredentialStore(service: "test", accessGroup: nil, backend: backend)
        let credentials = StoreCredentials(store: store)
        try await credentials.refresh()
        #expect(credentials.get("K") == nil)

        try await credentials.update("K", "v1")
        #expect(credentials.get("K")?.value == "v1")

        try await credentials.refresh()
        #expect(credentials.get("K")?.value == "v1")
        #expect(await backend.snapshot()["K"] != nil)

        try await credentials.update("K", "v2")
        try await credentials.refresh()
        #expect(credentials.get("K")?.value == "v2")
        #expect(await backend.snapshot().count == 1)
    }

    @Test("expiresAt 往返，update 保留旧过期时间")
    func expiryRoundTripAndPreserved() async throws {
        let expiry = Date(timeIntervalSince1970: 2_000_000_000)
        let backend = FakeKeychainBackend()
        let store = KeychainCredentialStore(service: "test", accessGroup: nil, backend: backend)
        try await store.set(Credential(key: "K", value: "v1", expiresAt: expiry))

        let loaded = try await store.load()
        #expect(loaded["K"]?.expiresAt == expiry)

        let credentials = StoreCredentials(store: store)
        try await credentials.refresh()
        try await credentials.update("K", "v2")
        #expect(credentials.get("K")?.value == "v2")
        #expect(credentials.get("K")?.expiresAt == expiry)

        let reloaded = try await store.load()
        #expect(reloaded["K"]?.expiresAt == expiry)
    }

    @Test("非法载荷抛 keychain 错误并说明不可解析")
    func malformedPayloadThrowsKeychain() async throws {
        let backend = FakeKeychainBackend(initial: ["K": Data("not-json".utf8)])
        let store = KeychainCredentialStore(service: "test", accessGroup: nil, backend: backend)

        do {
            _ = try await store.load()
            Issue.record("应当抛出 Keychain 载荷错误")
        } catch let error as CredentialsException {
            #expect(error.code == .keychain)
            #expect(error.message.contains("不可解析"))
        } catch {
            Issue.record("错误类型不对：\(error)")
        }
    }

    @Test("set 覆盖同键旧值")
    func setOverwritesExisting() async throws {
        let backend = FakeKeychainBackend()
        let store = KeychainCredentialStore(service: "test", accessGroup: nil, backend: backend)
        try await store.set(Credential(key: "K", value: "a"))
        try await store.set(Credential(key: "K", value: "b"))

        let loaded = try await store.load()
        #expect(loaded["K"]?.value == "b")
        #expect(await backend.snapshot().count == 1)
    }
}

/// 内存 Keychain 替身：只实现端口，不触碰 Security.framework。
private actor FakeKeychainBackend: KeychainBackend {
    private var values: [String: Data]

    init(initial: [String: Data] = [:]) {
        values = initial
    }

    func loadAll(service: String, accessGroup: String?) async throws -> [String: Data] {
        values
    }

    func set(
        key: String,
        data: Data,
        service: String,
        accessGroup: String?,
        accessibility: KeychainAccessibility
    ) async throws {
        values[key] = data
    }

    func snapshot() -> [String: Data] {
        values
    }
}
