import Foundation
import Security

/// XCTest has no Keychain access group (errSecMissingEntitlement, -34018).
/// Tests substitute an in-memory backend while exercising the real save logic.
struct KeychainBackend {
    var update = SecItemUpdate
    var add = SecItemAdd
    var copyMatching = SecItemCopyMatching
    var delete = SecItemDelete
}

/// Secure storage for credentials using iOS Keychain
internal class OpenWearablesHealthSdkKeychain {
    
    static let credentialLock = NSLock()
    static var backend = KeychainBackend()
    private static let service = "com.openwearables.healthsdk.tokens"
    private static let defaults = UserDefaults(suiteName: "com.openwearables.healthsdk.config") ?? .standard
    
    // MARK: - Keys
    private static let accessTokenKey = "accessToken"
    private static let refreshTokenKey = "refreshToken"
    private static let userIdKey = "userId"
    private static let apiKeyKey = "apiKey"
    private static let baseUrlKey = "baseUrl"
    private static let hostKey = "host"
    private static let customSyncUrlKey = "customSyncUrl"
    private static let customRefreshUrlKey = "customRefreshUrl"
    private static let syncActiveKey = "syncActive"
    private static let trackedTypesKey = "trackedTypes"
    private static let appInstalledKey = "appInstalled"
    private static let syncDaysBackKey = "syncDaysBack"
    private static let remoteSyncLoggingEnabledKey = "remoteSyncLoggingEnabled"
    
    // MARK: - Fresh Install Detection
    
    /// Call this on app launch to clear Keychain if app was reinstalled.
    /// UserDefaults is cleared on uninstall, but Keychain persists.
    /// If UserDefaults flag is missing but Keychain has data, the app was reinstalled.
    static func clearKeychainIfReinstalled() {
        let wasInstalled = defaults.bool(forKey: appInstalledKey)
        
        if !wasInstalled {
            if hasSession() {
                NSLog("[OpenWearablesHealthSDK] App reinstalled - clearing stale Keychain data")
                clearAll()
            }
            
            defaults.set(true, forKey: appInstalledKey)
            defaults.synchronize()
        }
    }
    
    // MARK: - Save Credentials
    
    static func saveCredentials(userId: String, accessToken: String? = nil, refreshToken: String? = nil) {
        save(key: userIdKey, value: userId)
        if let refreshToken = refreshToken {
            save(key: refreshTokenKey, value: refreshToken)
        }
        if let accessToken = accessToken {
            save(key: accessTokenKey, value: accessToken)
        }
    }
    
    // MARK: - Load Credentials
    
    static func getAccessToken() -> String? {
        return load(key: accessTokenKey)
    }
    
    static func getRefreshToken() -> String? {
        return load(key: refreshTokenKey)
    }
    
    static func getUserId() -> String? {
        return load(key: userIdKey)
    }
    
    // MARK: - Update Tokens (after refresh)
    
    static func updateTokens(accessToken: String, refreshToken: String?) {
        // A stale access token can be refreshed. A spent refresh token cannot.
        if let refreshToken = refreshToken {
            save(key: refreshTokenKey, value: refreshToken)
        }
        save(key: accessTokenKey, value: accessToken)
    }
    
    static func hasSession() -> Bool {
        guard getUserId() != nil else { return false }
        return getAccessToken() != nil || getApiKey() != nil
    }
    
    // MARK: - Host (stored in UserDefaults, not sensitive)
    
    static func saveHost(_ host: String?) {
        if let host = host {
            defaults.set(host, forKey: hostKey)
        } else {
            defaults.removeObject(forKey: hostKey)
        }
        defaults.synchronize()
    }
    
    static func getHost() -> String? {
        return defaults.string(forKey: hostKey)
    }
    
    // Legacy - kept for migration/cleanup
    static func saveCustomSyncUrl(_ url: String?) {
        if let url = url {
            defaults.set(url, forKey: customSyncUrlKey)
        } else {
            defaults.removeObject(forKey: customSyncUrlKey)
        }
        defaults.synchronize()
    }
    
    static func getCustomSyncUrl() -> String? {
        return defaults.string(forKey: customSyncUrlKey)
    }

    /// Optional override for the token-refresh endpoint. When unset, the SDK
    /// refreshes against `{apiBaseUrl}/token/refresh`. Persisted in the shared
    /// suite so a background refresh task (fresh process) can read it.
    static func saveCustomRefreshUrl(_ url: String?) {
        if let url = url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            defaults.set(url, forKey: customRefreshUrlKey)
        } else {
            defaults.removeObject(forKey: customRefreshUrlKey)
        }
        defaults.synchronize()
    }

    static func getCustomRefreshUrl() -> String? {
        return defaults.string(forKey: customRefreshUrlKey)
    }

    /// Remote sync diagnostics are opt-in in this fork. Persisted outside the
    /// credential keychain so a background task in a fresh process reads the same
    /// value even before the host app configures the SDK again.
    static func saveRemoteSyncLoggingEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: remoteSyncLoggingEnabledKey)
        defaults.synchronize()
    }

    static func getRemoteSyncLoggingEnabled() -> Bool {
        return defaults.object(forKey: remoteSyncLoggingEnabledKey) as? Bool ?? false
    }
    
    // MARK: - Sync Active State
    
    static func setSyncActive(_ active: Bool) {
        defaults.set(active, forKey: syncActiveKey)
        defaults.synchronize()
    }
    
    static func isSyncActive() -> Bool {
        return defaults.bool(forKey: syncActiveKey)
    }
    
    // MARK: - Tracked Types
    
    static func saveTrackedTypes(_ types: [String]) {
        defaults.set(types, forKey: trackedTypesKey)
        defaults.synchronize()
    }
    
    static func getTrackedTypes() -> [String]? {
        return defaults.stringArray(forKey: trackedTypesKey)
    }
    
    // MARK: - Sync Days Back
    
    static func saveSyncDaysBack(_ days: Int) {
        defaults.set(days, forKey: syncDaysBackKey)
        defaults.synchronize()
    }
    
    /// Returns the stored sync days back, or 0 if not set (meaning full sync / no limit).
    static func getSyncDaysBack() -> Int {
        return defaults.integer(forKey: syncDaysBackKey)
    }
    
    // MARK: - API Key (alternative auth mode)
    
    static func saveApiKey(_ apiKey: String) {
        save(key: apiKeyKey, value: apiKey)
    }
    
    static func getApiKey() -> String? {
        return load(key: apiKeyKey)
    }
    
    // MARK: - Clear
    
    static func clearAll() {
        credentialLock.withLock {
            delete(key: accessTokenKey)
            delete(key: refreshTokenKey)
            delete(key: userIdKey)
            delete(key: apiKeyKey)
        }
        // UserDefaults may synchronously notify observers that call back into the SDK.
        defaults.removeObject(forKey: hostKey)
        defaults.removeObject(forKey: customSyncUrlKey)
        defaults.removeObject(forKey: customRefreshUrlKey)
        defaults.removeObject(forKey: syncActiveKey)
        defaults.removeObject(forKey: trackedTypesKey)
        defaults.removeObject(forKey: syncDaysBackKey)
        defaults.synchronize()
    }
    
    // MARK: - Private Keychain Operations

    private static func query(for key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
    }

    private static func save(key: String, value: String) {
        let item = query(for: key)
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = backend.update(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let newItem = item.merging(attributes) { _, new in new }
            status = backend.add(newItem as CFDictionary, nil)
        }
        if status != errSecSuccess {
            NSLog("[OpenWearablesHealthSDK] Keychain save failed for \(key): \(status)")
        }
    }

    private static func load(key: String) -> String? {
        var item = query(for: key)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard backend.copyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func delete(key: String) {
        _ = backend.delete(query(for: key) as CFDictionary)
    }
}
