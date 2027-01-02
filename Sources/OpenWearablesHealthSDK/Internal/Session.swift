import Foundation
import HealthKit

/// Progress tracking per data type - memory efficient
struct TypeSyncProgress: Codable {
    let typeIdentifier: String
    var sentCount: Int
    var isComplete: Bool
    var pendingAnchorData: Data?
    var pendingOlderThan: Date?
}

/// Lightweight sync state - tracks progress per type instead of all UUIDs
struct SyncState: Codable {
    let userKey: String
    let fullExport: Bool
    let createdAt: Date
    
    var typeProgress: [String: TypeSyncProgress]
    var totalSentCount: Int
    var completedTypes: Set<String>
    var currentTypeIndex: Int
    /// Stable for one historical or live run. Optional so a state file written
    /// before this field existed still decodes; the next attribution call fills it in.
    var sessionId: String?
    
    var hasProgress: Bool {
        return totalSentCount > 0 || !completedTypes.isEmpty
    }
    
    /// What the backend `/sync` and `/logs` endpoints already accept.
    var syncType: String {
        fullExport ? "historical" : "live"
    }
}

extension OpenWearablesHealthSDK {
    
    // MARK: - Sync State File
    
    internal func syncStateDir() -> URL {
        return stateBaseDirectory().appendingPathComponent("health_sync_state", isDirectory: true)
    }
    
    internal func ensureSyncStateDir() {
        try? FileManager.default.createDirectory(at: syncStateDir(), withIntermediateDirectories: true)
    }
    
    internal func syncStateFilePath() -> URL {
        return syncStateDir().appendingPathComponent("state.json")
    }
    
    internal func anchorsFilePath() -> URL {
        return syncStateDir().appendingPathComponent("anchors.bin")
    }
    
    // MARK: - Save/Load Sync State
    
    @discardableResult
    private func saveSyncState(_ state: SyncState) -> Bool {
        ensureSyncStateDir()
        guard let data = try? JSONEncoder().encode(state) else { return false }
        return (try? data.write(to: syncStateFilePath(), options: .atomic)) != nil
    }
    
    private func readSyncState() -> SyncState? {
        guard let data = try? Data(contentsOf: syncStateFilePath()) else { return nil }
        return try? JSONDecoder().decode(SyncState.self, from: data)
    }

    internal func loadSyncState() -> SyncState? {
        guard let state = readSyncState() else { return nil }
        
        guard state.userKey == userKey() else {
            logMessage("Sync state for different user, clearing")
            clearSyncSession()
            return nil
        }
        
        return state
    }
    
    /// A blocked anchor must leave both the completion flag and the resume cursors at the last safe page.
    @discardableResult
    internal func updateTypeProgress(typeIdentifier: String, sentInChunk: Int, isComplete: Bool,
                                     anchorData: Data?, olderThan: Date? = nil, generation: Int? = nil) -> Bool {
        let epoch = currentSessionEpoch()
        let user = userKey()
        // Even an olderThan-only page can contain newly indexed samples.
        let saved = checkpoint(user: user, types: [typeIdentifier], epoch: epoch, generation: generation) {
            guard let state = readSyncState(), state.userKey == user else { return false }
            return publishProgress(state, epoch: epoch, typeIdentifier: typeIdentifier, sentInChunk: sentInChunk,
                                   isComplete: isComplete, anchorData: anchorData, olderThan: olderThan)
        }
        if !saved { logDiagnostic("\(shortTypeName(typeIdentifier)): checkpoint blocked, keeping previous progress") }
        return saved
    }

    private func publishProgress(_ previous: SyncState, epoch: Int, typeIdentifier: String, sentInChunk: Int,
                                 isComplete: Bool, anchorData: Data?, olderThan: Date?) -> Bool {
        var state = previous
        // A previous page's pending anchor cannot stand in for a newly drained head.
        if isComplete && state.fullExport && !state.completedTypes.contains(typeIdentifier) && anchorData == nil {
            return false
        }
        
        var progress = state.typeProgress[typeIdentifier] ?? TypeSyncProgress(
            typeIdentifier: typeIdentifier,
            sentCount: 0,
            isComplete: false,
            pendingAnchorData: nil,
            pendingOlderThan: nil
        )
        
        if isComplete {
            state.completedTypes.insert(typeIdentifier)
        } else if !state.fullExport {
            state.completedTypes.remove(typeIdentifier)
        }

        progress.sentCount += sentInChunk
        progress.isComplete = isComplete
        progress.pendingAnchorData = anchorData ?? progress.pendingAnchorData
        if let olderThan = olderThan {
            progress.pendingOlderThan = olderThan
        }
        
        state.typeProgress[typeIdentifier] = progress
        state.totalSentCount += sentInChunk
        
        guard isComplete, let anchor = progress.pendingAnchorData else { return saveSyncState(state) }
        let key = anchorKey(typeIdentifier: typeIdentifier, userKey: state.userKey)
        let old = defaults.data(forKey: key)
        defaults.set(anchor, forKey: key)
        guard currentSessionEpoch() == epoch else { return false }
        guard defaults.synchronize(), saveSyncState(state) else {
            defaults.set(old, forKey: key)
            return false
        }
        return true
    }
    
    internal func updateCurrentTypeIndex(_ index: Int) {
        let epoch = currentSessionEpoch()
        let user = userKey()
        _ = checkpoint(user: user, types: [], epoch: epoch) {
            guard var state = readSyncState(), state.userKey == user else { return false }
            state.currentTypeIndex = index
            return saveSyncState(state)
        }
    }
    
    public func clearSyncSession() {
        try? FileManager.default.removeItem(at: syncStateFilePath())
        try? FileManager.default.removeItem(at: anchorsFilePath())
        logMessage("Cleared sync state")
    }
    
    // MARK: - Start New Sync State
    
    /// Session id and type the backend uses to group batches and log events into one
    /// `SyncRun`. Generates and persists an id if the on-disk state predates the field.
    internal func currentSyncAttribution() -> (sessionId: String, syncType: String)? {
        let epoch = currentSessionEpoch()
        guard let state = loadSyncState() else { return nil }
        if let sessionId = state.sessionId, !sessionId.isEmpty {
            return (sessionId, state.syncType)
        }
        // A concurrent progress write may have advanced this legacy state
        // after we checked for an ID. Only modify the latest snapshot.
        var sessionId = UUID().uuidString
        guard checkpoint(user: state.userKey, types: [], epoch: epoch, publish: {
            guard var current = readSyncState(), current.userKey == state.userKey,
                  current.createdAt == state.createdAt else { return false }
            if let existing = current.sessionId, !existing.isEmpty {
                sessionId = existing
                return true
            }
            current.sessionId = sessionId
            return saveSyncState(current)
        }) else { return nil }
        return (sessionId, state.syncType)
    }
    
    internal func startNewSyncState(fullExport: Bool, types: [HKSampleType], generation: Int? = nil) -> SyncState {
        let epoch = currentSessionEpoch()
        let state = SyncState(
            userKey: userKey(),
            fullExport: fullExport,
            createdAt: Date(),
            typeProgress: [:],
            totalSentCount: 0,
            completedTypes: [],
            currentTypeIndex: 0,
            sessionId: UUID().uuidString
        )
        
        _ = checkpoint(user: state.userKey, types: [], epoch: epoch, generation: generation) {
            saveSyncState(state)
        }
        return state
    }
    
    // MARK: - Finalize Sync (mark complete)
    
    @discardableResult
    internal func finalizeSyncState(generation: Int? = nil) -> Bool {
        let epoch = currentSessionEpoch()
        guard let state = loadSyncState() else { return false }
        let finished = checkpoint(user: state.userKey, types: state.completedTypes, epoch: epoch, generation: generation) {
            guard let current = readSyncState(), current.sessionId == state.sessionId,
                  current.userKey == state.userKey, current.completedTypes == state.completedTypes else { return false }
            if state.fullExport {
                guard markFullDone(user: state.userKey), currentSessionEpoch() == epoch else { return false }
            }
            try? FileManager.default.removeItem(at: syncStateFilePath())
            try? FileManager.default.removeItem(at: anchorsFilePath())
            return true
        }
        guard finished else { return false }
        if state.fullExport { logMessage("Marked full export complete") }
        logMessage("Sync complete: \(state.totalSentCount) samples across \(state.completedTypes.count) types")
        return true
    }
    
    // MARK: - Check for Resumable Session
    
    internal func hasResumableSyncSession() -> Bool {
        guard let state = loadSyncState() else { return false }
        return state.hasProgress
    }
    
    internal func shouldSyncType(_ typeIdentifier: String) -> Bool {
        guard let state = loadSyncState() else { return true }
        return !state.completedTypes.contains(typeIdentifier)
    }
    
    internal func getResumeTypeIndex() -> Int {
        guard let state = loadSyncState() else { return 0 }
        return state.currentTypeIndex
    }
    
    internal func getResumeCursors() -> (completedTypes: Set<String>, olderThanCursors: [String: Date], anchorDataCursors: [String: Data]) {
        guard let state = loadSyncState() else { return ([], [:], [:]) }
        var olderThanCursors: [String: Date] = [:]
        var anchorDataCursors: [String: Data] = [:]
        for (id, progress) in state.typeProgress {
            if !progress.isComplete {
                if let olderThan = progress.pendingOlderThan {
                    olderThanCursors[id] = olderThan
                }
                if let anchorData = progress.pendingAnchorData {
                    anchorDataCursors[id] = anchorData
                }
            }
        }
        return (state.completedTypes, olderThanCursors, anchorDataCursors)
    }
    
    // MARK: - Get Sync Status
    
    internal func getSyncStatusDict() -> [String: Any] {
        // Whether the initial full export (newest-first crawl of the whole history)
        // has ever completed for this user. False = historical sync still pending
        // or in progress; apps can use this to show a "keep the app open" hint.
        let initialExportDone = defaults.bool(forKey: fullDoneKey())
        
        if let state = loadSyncState() {
            return [
                "hasResumableSession": state.hasProgress,
                "sentCount": state.totalSentCount,
                "completedTypes": state.completedTypes.count,
                "isFullExport": state.fullExport,
                "initialExportDone": initialExportDone,
                "isSyncing": isSyncingVisible,
                "createdAt": ISO8601DateFormatter().string(from: state.createdAt)
            ]
        } else {
            return [
                "hasResumableSession": false,
                "sentCount": 0,
                "completedTypes": 0,
                "isFullExport": false,
                "initialExportDone": initialExportDone,
                "isSyncing": isSyncingVisible,
                "createdAt": NSNull()
            ]
        }
    }
    
    internal func loadSyncSession() -> SyncState? {
        return loadSyncState()
    }
}
