import Foundation
import Security

struct ClaudeConfig: Codable {
    var gatewayHost: String = "localhost"
    var gatewayPort: Int = 18790
    var videoFrameInterval: TimeInterval = 1.0
    var videoJPEGQuality: Double = 0.85
    var speechPauseThreshold: TimeInterval = 1.5
    var elevenLabsAPIKey: String = ""
    var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel (default)
    var channelToken: String = ""

    var baseURL: URL {
        URL(string: "http://\(gatewayHost):\(gatewayPort)")!
    }

    var wsURL: URL {
        var comps = URLComponents()
        comps.scheme = "ws"
        comps.host = gatewayHost
        comps.port = gatewayPort
        comps.path = "/ws"
        return comps.url!
    }

    var chatURL: URL { baseURL.appendingPathComponent("chat") }
    var healthURL: URL { baseURL.appendingPathComponent("health") }
    var toolsURL: URL { baseURL.appendingPathComponent("tools") }

    // MARK: - Persistence

    private static let storageKey = "ClaudeConfig"

    func save() {
        ChannelTokenStore.save(channelToken)
        var nonSecretConfig = self
        nonSecretConfig.channelToken = ""
        if let data = try? JSONEncoder().encode(nonSecretConfig) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    static func load() -> ClaudeConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              var config = try? JSONDecoder().decode(ClaudeConfig.self, from: data) else {
            var config = ClaudeConfig()
            config.channelToken = ChannelTokenStore.load()
            return config
        }
        let legacyToken = config.channelToken
        config.channelToken = ChannelTokenStore.load()
        if config.channelToken.isEmpty, !legacyToken.isEmpty {
            config.channelToken = legacyToken
            config.save() // Migrate old UserDefaults token into Keychain.
        }
        return config
    }
}

private enum ChannelTokenStore {
    private static let service = "com.claudevision.channel"
    private static let account = "channel-token"

    static func save(_ token: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        guard !token.isEmpty else {
            SecItemDelete(query as CFDictionary)
            return
        }

        let data = Data(token.utf8)
        let updates: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            updates.forEach { item[$0.key] = $0.value }
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func load() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else { return "" }
        return token
    }
}
