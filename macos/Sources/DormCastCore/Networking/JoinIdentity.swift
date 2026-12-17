import Foundation
import IOKit
import Security

/// Manages loading, validating, and persisting the host's stable `.local` hostname and 256-bit join token.
/// Backed by `~/Library/Application Support/DormCast/join-identity.json`, `UserDefaults`, and macOS Keychain.
public enum JoinIdentityStore {
    private static let lock = NSLock()
    private static let userDefaultsKey = "com.dormcast.joinIdentity"
    private static let keychainService = "com.dormcast.identity"
    private static let keychainAccount = "JoinIdentity"

    private static var cached: JoinIdentity?

    public static var persistent: JoinIdentity {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let loaded = loadOrCreateLocked()
        cached = loaded
        return loaded
    }

    public static var fileURL: URL {
        BroadcastOptions.appSupportDirectory.appendingPathComponent("join-identity.json")
    }

    private static func loadOrCreateLocked() -> JoinIdentity {
        let machineKey = readMachineKey()
        let fileIdentity = readFromFile()
        let backupIdentity = readFromKeychain() ?? readFromUserDefaults()

        let resolved = JoinIdentity.resolve(
            file: fileIdentity,
            backup: backupIdentity,
            machineKey: machineKey
        )

        persistToFile(resolved)
        persistToUserDefaults(resolved)
        persistToKeychain(resolved)
        return resolved
    }

    private static func readMachineKey() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            if let prop = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               !prop.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return prop.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    private static func readFromFile() -> JoinIdentity? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(JoinIdentity.self, from: data)
    }

    private static func persistToFile(_ identity: JoinIdentity) {
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(identity)
            let tmpURL = fileURL.appendingPathExtension("tmp")
            try data.write(to: tmpURL, options: .atomic)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmpURL)
            } else {
                try FileManager.default.moveItem(at: tmpURL, to: fileURL)
            }
        } catch {
            // Non-fatal; Keychain and UserDefaults backups remain available.
        }
    }

    private static func readFromUserDefaults() -> JoinIdentity? {
        guard let data = UserDefaults.standard.data(forKey: userDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(JoinIdentity.self, from: data)
    }

    private static func persistToUserDefaults(_ identity: JoinIdentity) {
        if let data = try? JSONEncoder().encode(identity) {
            UserDefaults.standard.set(data, forKey: userDefaultsKey)
        }
    }

    private static func readFromKeychain() -> JoinIdentity? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(JoinIdentity.self, from: data)
    }

    private static func persistToKeychain(_ identity: JoinIdentity) {
        guard let data = try? JSONEncoder().encode(identity) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
}

public extension JoinIdentity {
    static var persistent: JoinIdentity {
        JoinIdentityStore.persistent
    }
}
