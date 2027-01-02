import Foundation
import HealthKit

extension OpenWearablesHealthSDK {

    // MARK: - Keys (per-user)
    internal func userKey() -> String {
        guard let userId = userId, !userId.isEmpty else { return "user.none" }
        return "user.\(userId)"
    }

    internal func anchorKey(for type: HKSampleType) -> String {
        "anchor.\(userKey()).\(type.identifier)"
    }
    
    internal func fullDoneKey() -> String {
        "fullDone.\(userKey())"
    }

    internal func anchorKey(typeIdentifier: String, userKey: String) -> String {
        return "anchor.\(userKey).\(typeIdentifier)"
    }

    /// Held back while reported deletions are only in memory: a saved anchor would never report them again.
    @discardableResult
    internal func saveAnchorData(_ data: Data, typeIdentifier: String, userKey: String) -> Bool {
        saveAnchors([typeIdentifier: data], user: userKey, epoch: currentSessionEpoch(), fullExport: false)
    }

    /// Validate and persist every dependency before publishing the first
    /// legacy cursor. Replaying an interrupted archive writes the same values.
    internal func saveAnchors(_ anchors: [String: Data], user: String, epoch: Int, fullExport: Bool) -> Bool {
        checkpoint(user: user, types: Set(anchors.keys), epoch: epoch) {
            var previous: [(String, Data?)] = []
            for (type, data) in anchors {
                let key = anchorKey(typeIdentifier: type, userKey: user)
                previous.append((key, defaults.data(forKey: key)))
                defaults.set(data, forKey: key)
                guard currentSessionEpoch() == epoch else { return false }
            }
            guard defaults.synchronize(), !fullExport || markFullDone(user: user) else {
                for (key, data) in previous where currentSessionEpoch() == epoch {
                    defaults.set(data, forKey: key)
                }
                return false
            }
            return true
        }
    }

    /// Called inside a checkpoint after the last required anchor.
    internal func markFullDone(user: String) -> Bool {
        let key = "fullDone.\(user)"
        let previous = defaults.bool(forKey: key)
        defaults.set(true, forKey: key)
        guard defaults.synchronize() else {
            defaults.set(previous, forKey: key)
            return false
        }
        return true
    }

    // MARK: - Anchors
    internal func loadAnchor(for type: HKSampleType) -> HKQueryAnchor? {
        guard let data = defaults.data(forKey: anchorKey(for: type)) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    internal func saveAnchor(_ anchor: HKQueryAnchor, for type: HKSampleType) {
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) {
            saveAnchorData(data, typeIdentifier: type.identifier, userKey: userKey())
        }
    }

    internal func resetAllAnchors() {
        for t in trackedTypes {
            defaults.removeObject(forKey: anchorKey(for: t))
        }
        defaults.set(false, forKey: fullDoneKey())
    }

    // MARK: - Initial sync
    internal func initialSyncKickoff(completion: @escaping (Bool) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else {
            logMessage("HealthKit not available")
            completion(false)
            return
        }
        
        guard syncEndpoint != nil, hasAuth else {
            logMessage("No endpoint or auth credential")
            completion(false)
            return
        }
        
        guard !trackedTypes.isEmpty else {
            logMessage("No tracked types")
            completion(false)
            return
        }
        
        let fullDone = defaults.bool(forKey: fullDoneKey())
        if fullDone {
            logMessage("Incremental sync")
            syncAll(fullExport: false, trigger: .start, completion: { completion(true) })
        } else {
            logMessage("Full export")
            syncAll(fullExport: true, trigger: .start, completion: { completion(true) })
        }
    }
}
