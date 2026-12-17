import Foundation
import Security
@testable import OpenWearablesHealthSDK

final class FakeKeychain {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private(set) var writes: [String] = []
    private(set) var accessibility: [String?] = []
    var updateError: OSStatus?

    var backend: KeychainBackend {
        KeychainBackend(
            update: { query, attributes in
                self.write("update", query, attributes)
            },
            add: { item, _ in
                self.write("add", item, item)
            },
            copyMatching: { query, result in
                self.lock.withLock {
                    guard let data = self.items[self.account(query)] else { return errSecItemNotFound }
                    result?.pointee = data as NSData
                    return errSecSuccess
                }
            },
            delete: { query in
                self.lock.withLock {
                    let key = self.account(query)
                    self.writes.append("delete " + key)
                    self.items[key] = nil
                    return errSecSuccess
                }
            }
        )
    }

    private func account(_ query: CFDictionary) -> String {
        (query as NSDictionary)[kSecAttrAccount] as! String
    }

    private func write(_ operation: String, _ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        lock.withLock {
            let key = account(query)
            let values = attributes as NSDictionary
            writes.append(operation + " " + key)
            accessibility.append(values[kSecAttrAccessible] as? String)
            if operation == "update" {
                if let updateError { return updateError }
                if items[key] == nil { return errSecItemNotFound }
            } else if items[key] != nil {
                return errSecDuplicateItem
            }
            items[key] = values[kSecValueData] as? Data
            return errSecSuccess
        }
    }
}
