import CampusNetwork
import Foundation
import Security

/// The normal settings file contains no proxy password. Only the private
/// worker request receives the in-memory credential when a session starts.
enum LANProxyCredentialsStore {
    private static let queue = DispatchQueue(label: "io.github.campuslink.lan-credentials", qos: .utility)
    private static let identity: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.github.campuslink.lan-proxy",
        kSecAttrAccount as String: "default"
    ]

    static func loadOrCreate(initialPassword: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    if let password = try load() {
                        continuation.resume(returning: password)
                    } else {
                        let password = initialPassword.isEmpty
                            ? UUID().uuidString.replacingOccurrences(of: "-", with: "") : initialPassword
                        try save(password)
                        continuation.resume(returning: password)
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func savePassword(_ password: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do { try save(password); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func load() throws -> String? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let password = String(data: data, encoding: .utf8) else {
            throw NetworkError("无法从钥匙串读取局域网代理密码，请重新填写密码。")
        }
        return password
    }

    private static func save(_ password: String) throws {
        let attributes = [kSecValueData as String: Data(password.utf8)]
        let status = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = identity
            item[kSecValueData as String] = Data(password.utf8)
            item[kSecAttrLabel as String] = "超级链路 · 局域网代理密码"
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw NetworkError("局域网代理密码未能保存到钥匙串；请检查钥匙串访问权限后重新填写。")
            }
        } else if status != errSecSuccess {
            throw NetworkError("局域网代理密码未能保存到钥匙串；请检查钥匙串访问权限后重新填写。")
        }
    }
}
