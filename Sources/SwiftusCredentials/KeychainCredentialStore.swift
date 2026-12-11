import Foundation
import Security
import SwiftusCore

/// Keychain 后端缝：生产用 `SecItemKeychainBackend`，测试注入内存替身。
///
/// 端口是 `Sendable` 的异步面；实现里的阻塞系统调用必须自行放到专用队列
/// （AGENTS 坑 #10），默认后端就是这样做的。
protocol KeychainBackend: Sendable {
    func loadAll(service: String, accessGroup: String?) async throws -> [String: Data]
    func set(
        key: String,
        data: Data,
        service: String,
        accessGroup: String?,
        accessibility: KeychainAccessibility
    ) async throws
}

/// Keychain 条目的可访问性（GAP-3；默认与 iOS 接入指南一致）。
public enum KeychainAccessibility: Sendable {
    /// 首次解锁后可读、仅本设备（推荐：后台刷新也能读，且不随备份迁移）。
    case afterFirstUnlockThisDeviceOnly
    /// 解锁后可读、仅本设备。
    case whenUnlockedThisDeviceOnly
    /// 解锁后可读（可随备份迁移）。
    case whenUnlocked

    var attribute: CFString {
        switch self {
        case .afterFirstUnlockThisDeviceOnly:
            return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        case .whenUnlockedThisDeviceOnly:
            return kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case .whenUnlocked:
            return kSecAttrAccessibleWhenUnlocked
        }
    }
}

/// 基于 Security.framework 的默认 Keychain 后端（通用密码项）。
struct SecItemKeychainBackend: KeychainBackend {
    /// `SecItem*` 是阻塞调用：统一放到专用串行队列，不占协作线程池。
    private static let queue = DispatchQueue(label: "swiftus.keychain", qos: .utility)

    func loadAll(service: String, accessGroup: String?) async throws -> [String: Data] {
        try await Self.run {
            var query = Self.baseQuery(service: service, accessGroup: accessGroup)
            query[kSecReturnAttributes as String] = true
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitAll
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecItemNotFound { return [:] }
            guard status == errSecSuccess else { throw Self.error("读取", status) }

            let rows: [[String: Any]]
            if let array = item as? [[String: Any]] {
                rows = array
            } else if let single = item as? [String: Any] {
                rows = [single]
            } else {
                return [:]
            }
            var result: [String: Data] = [:]
            for row in rows {
                guard let key = row[kSecAttrAccount as String] as? String,
                      let data = row[kSecValueData as String] as? Data else { continue }
                result[key] = data
            }
            return result
        }
    }

    func set(
        key: String,
        data: Data,
        service: String,
        accessGroup: String?,
        accessibility: KeychainAccessibility
    ) async throws {
        try await Self.run {
            var query = Self.baseQuery(service: service, accessGroup: accessGroup)
            query[kSecAttrAccount as String] = key
            let attributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: accessibility.attribute,
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if updateStatus == errSecSuccess { return }
            guard updateStatus == errSecItemNotFound else { throw Self.error("写入", updateStatus) }

            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = accessibility.attribute
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw Self.error("写入", addStatus) }
        }
    }

    private static func baseQuery(service: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            // macOS 上也走 iOS 同款 Data Protection Keychain（接入指南 §3 ③）。
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// 在专用串行队列执行阻塞的 `SecItem*`，再异步交回调用方。
    private static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            queue.async {
                do {
                    continuation.resume(returning: try body())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func error(_ action: String, _ status: OSStatus) -> CredentialsException {
        CredentialsException(.keychain, "Keychain \(action)失败（OSStatus \(status)）。")
    }
}

/// 内置 Keychain 凭据来源（GAP-3；规格 S12 §7.5 的可写端口实现）。
///
/// 用法：`StoreCredentials(store: KeychainCredentialStore())`。宿主只需 `refresh()`
/// 一次把值拉进快照，之后 `update` 会先写 Keychain 再进内存。
///
/// 存储形态：每个键一条 `kSecClassGenericPassword`，`kSecAttrService` 用构造时的
/// service，`kSecAttrAccount` 用凭据键，值是 JSON `{"value": "...", "expiresAt": "..."}`。
public final class KeychainCredentialStore: WritableCredentialStore, Sendable {
    /// Keychain 服务名（同一 service 下的键互不干扰）。
    public let service: String
    /// Keychain access group；nil 表示不指定（需要共享组时由宿主传入）。
    public let accessGroup: String?
    /// 条目可访问性；默认首次解锁后可读、仅本设备。
    public let accessibility: KeychainAccessibility

    private let backend: any KeychainBackend

    public init(
        service: String = "swiftus.credentials",
        accessGroup: String? = nil,
        accessibility: KeychainAccessibility = .afterFirstUnlockThisDeviceOnly
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.accessibility = accessibility
        backend = SecItemKeychainBackend()
    }

    init(
        service: String,
        accessGroup: String?,
        accessibility: KeychainAccessibility = .afterFirstUnlockThisDeviceOnly,
        backend: any KeychainBackend
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.accessibility = accessibility
        self.backend = backend
    }

    public func load() async throws -> [String: Credential] {
        let raw = try await backend.loadAll(service: service, accessGroup: accessGroup)
        return try raw.reduce(into: [:]) { result, entry in
            result[entry.key] = try Self.decode(key: entry.key, data: entry.value)
        }
    }

    public func set(_ credential: Credential) async throws {
        let data = try Self.encode(credential)
        try await backend.set(
            key: credential.key,
            data: data,
            service: service,
            accessGroup: accessGroup,
            accessibility: accessibility
        )
    }

    static func encode(_ credential: Credential) throws -> Data {
        var object: [String: JSONValue] = ["value": .string(credential.value)]
        if let expiresAt = credential.expiresAt {
            object["expiresAt"] = .string(ISO8601DateFormatter().string(from: expiresAt))
        }
        return try JSONValue.object(object).jsonData()
    }

    static func decode(key: String, data: Data) throws -> Credential {
        guard case let .object(object) = try? JSONValue.parse(data),
              let value = object["value"]?.stringValue else {
            throw CredentialsException(.keychain, "Keychain 载荷不可解析（键：\(key)）。")
        }
        var expiresAt: Date?
        if let text = object["expiresAt"]?.stringValue {
            guard let parsed = ISO8601DateFormatter().date(from: text) else {
                throw CredentialsException(.keychain, "Keychain 载荷不可解析（键：\(key)）。")
            }
            expiresAt = parsed
        }
        return Credential(key: key, value: value, expiresAt: expiresAt)
    }
}
