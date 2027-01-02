import Foundation
import HealthKit

extension OpenWearablesHealthSDK {

    // MARK: - Outbox model

    /// Decoded, never encoded: the sync path stopped writing outbox items in 0.14, so
    /// the only items on disk are leftovers from an earlier SDK version.
    internal struct OutboxItem: Codable {
        let typeIdentifier: String
        let userKey: String
        let payloadPath: String
        let anchorPath: String?
        let wasFullExport: Bool?
    }

    /// Read-only. Nothing creates this directory anymore; when it is missing the
    /// enumerations in `clearOutbox` and `retryOutboxIfPossible` simply find nothing.
    internal func outboxDir() -> URL {
        return stateBaseDirectory().appendingPathComponent("health_outbox", isDirectory: true)
    }

    // MARK: - Combined upload
    
    /// Uploads one combined sync round.
    ///
    /// Nothing is written to the outbox. Progress lives in `SyncState` and advances
    /// only on a 2xx, so an interrupted round is rebuilt from HealthKit by the next
    /// sync. A persisted copy could only ever be replayed as a duplicate of data that
    /// the next sync re-fetches anyway, while `SyncState` knew nothing about it.
    /// Whether a combined-upload HTTP status should advance SyncState.
    /// Only 2xx means the server accepted the body. 4xx (including the production
    /// `ClientDisconnect` 400) must not move cursors — the chunk is rebuilt later.
    internal static func syncShouldAdvance(afterHTTPStatus statusCode: Int) -> Bool {
        (200...299).contains(statusCode)
    }
    
    internal func uploadCombinedPayload(
        payload: [String: Any],
        endpoint: URL,
        credential: String,
        generation: Int,
        syncContext: SyncRequestContext? = nil,
        completion: @escaping (Bool) -> Void
    ) {
        // The foreground session delivers on the main queue, and what follows an
        // upload is a `SyncState` read and atomic write per type in the round plus
        // the next round's setup. Run that off the main thread, as the HealthKit
        // fetch callbacks that drive the rest of the loop already do, so a sync in
        // progress does not stall the host app's UI.
        let completion: (Bool) -> Void = { [syncContinuationQueue] success in
            syncContinuationQueue.async { completion(success) }
        }

        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload) else {
            self.logMessage("Failed to serialize payload")
            completion(false)
            return
        }
        
        let requestId = UUID().uuidString
        prepareCredentialForAuthenticatedRequest(credential: credential) { [weak self] preparedCredential in
            guard let self = self else {
                completion(false)
                return
            }
            guard let preparedCredential = preparedCredential else {
                completion(false)
                return
            }
            if self.isSyncCancelled(generation: generation) {
                completion(false)
                return
            }
            
            var req = self.buildRequest(
                url: endpoint, credential: preparedCredential, requestId: requestId, syncContext: syncContext
            )
            req.httpBody = payloadData
            
            self.logPayloadSummary(payloadData, label: "Sending")
            
            let task = self.foregroundSession.dataTask(with: req) { [weak self] data, response, error in
                guard let self = self else { return }
                
                let completedTask = self.untrackSyncUpload(requestId: requestId)
                let statusCode = (response as? HTTPURLResponse)?.statusCode
                self.logUploadOutcome(
                    stage: "sync", requestId: requestId, declaredBytes: payloadData.count,
                    task: completedTask, statusCode: statusCode, error: error
                )
                
                if self.isSyncCancelled(generation: generation) {
                    completion(false)
                    return
                }
                
                if error != nil {
                    self.markNetworkError()
                    completion(false)
                    return
                }
                
                guard let statusCode = statusCode else {
                    self.logMessage("No HTTP response")
                    self.markNetworkError()
                    completion(false)
                    return
                }
                
                if OpenWearablesHealthSDK.syncShouldAdvance(afterHTTPStatus: statusCode) {
                    completion(true)
                    return
                }
                
                if statusCode == 401 {
                    self.handle401ForUpload(
                        payloadData: payloadData,
                        endpoint: endpoint,
                        requestId: requestId,
                        generation: generation,
                        syncContext: syncContext,
                        completion: completion
                    )
                    return
                }
                
                if let data = data, let errorBody = String(data: data, encoding: .utf8), !errorBody.isEmpty {
                    let truncated = errorBody.count > 200 ? String(errorBody.prefix(200)) + "..." : errorBody
                    self.logDiagnostic("HTTP \(statusCode) - \(truncated)")
                }
                
                completion(false)
            }
            
            self.trackSyncUpload(task, requestId: requestId)
            task.resume()
        }
    }
    
    /// Handles 401 response for combined uploads. The retry reuses `requestId` so both
    /// attempts are one story in the server-side logs.
    private func handle401ForUpload(
        payloadData: Data,
        endpoint: URL,
        requestId: String,
        generation: Int,
        syncContext: SyncRequestContext?,
        completion: @escaping (Bool) -> Void
    ) {
        if isApiKeyAuth {
            self.logMessage("Got 401 with apiKey auth")
            self.emitAuthError(statusCode: 401)
            completion(false)
            return
        }
        
        self.logMessage("Got 401, refreshing token...")
        
        self.attemptTokenRefresh { [weak self] result in
            guard let self = self else { return }
            
            if self.isSyncCancelled(generation: generation) {
                completion(false)
                return
            }
            
            switch result {
            case .success(let newCredential):
                self.logMessage("Token refreshed, retrying...")
                
                let retryKey = "\(requestId)#retry"
                var retryReq = self.buildRequest(
                    url: endpoint, credential: newCredential, requestId: requestId, syncContext: syncContext
                )
                retryReq.httpBody = payloadData
                
                let retryTask = self.foregroundSession.dataTask(with: retryReq) { [weak self] _, retryResponse, retryError in
                    guard let self = self else { return }
                    
                    let completedTask = self.untrackSyncUpload(requestId: retryKey)
                    let retryStatus = (retryResponse as? HTTPURLResponse)?.statusCode
                    self.logUploadOutcome(
                        stage: "sync-401-retry", requestId: requestId, declaredBytes: payloadData.count,
                        task: completedTask, statusCode: retryStatus, error: retryError
                    )
                    
                    if self.isSyncCancelled(generation: generation) {
                        completion(false)
                        return
                    }
                    
                    if retryError != nil {
                        self.markNetworkError()
                        completion(false)
                        return
                    }
                    
                    if let retryStatus = retryStatus, OpenWearablesHealthSDK.syncShouldAdvance(afterHTTPStatus: retryStatus) {
                        completion(true)
                        return
                    }
                    
                    if let retryStatus = retryStatus, (401...403).contains(retryStatus) {
                        self.emitAuthError(statusCode: retryStatus)
                    }
                    completion(false)
                }
                
                self.trackSyncUpload(retryTask, requestId: retryKey)
                retryTask.resume()
                
            case .authFailure:
                self.logMessage("Token refresh rejected - auth is invalid")
                self.emitAuthError(statusCode: 401)
                completion(false)
                
            case .networkError:
                self.logMessage("Token refresh failed (network) - will retry later")
                self.markNetworkError()
                completion(false)
            }
        }
    }
    
    // MARK: - Handle successful upload
    /// Missing metadata cannot improve on a later 2xx. Protection and other
    /// I/O errors can, and must preserve every file needed by preflight.
    private func legacyData(at url: URL) throws -> Data? {
        do {
            return try readOutboxData(url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
    }

    private func decodedAnchors(_ data: Data, type: String) -> [String: Data]? {
        guard !data.isEmpty else { return nil }
        let anchors: [String: Data]
        if type == "combined" {
            guard let decoded = try? NSKeyedUnarchiver.unarchivedObject(
                ofClasses: [NSDictionary.self, NSString.self, NSData.self], from: data
            ) as? [String: Data], !decoded.isEmpty else { return nil }
            anchors = decoded
        } else {
            anchors = [type: data]
        }
        for (identifier, bytes) in anchors {
            guard !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  identifier != "combined", !bytes.isEmpty,
                  (try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: bytes)) != nil
            else { return nil }
        }
        return anchors
    }

    /// True lets the delegate retire the payload. Remove the retry marker
    /// first so a duplicate callback can never reapply an old cursor.
    internal func handleSuccessfulUpload(itemPath: String, anchorPath: String?, epoch: Int? = nil) -> Bool {
        let expectedEpoch = epoch ?? currentSessionEpoch()
        var file = anchorPath.flatMap { $0.isEmpty ? nil : $0 }
        func retire() throws -> Bool {
            do {
                try FileManager.default.removeItem(atPath: itemPath)
            } catch CocoaError.fileNoSuchFile {
                // Duplicate completion, or the retry marker was already removed.
            }
            if let file, !file.isEmpty {
                let url = URL(fileURLWithPath: file)
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            return true
        }

        do {
            guard let data = try legacyData(at: URL(fileURLWithPath: itemPath)),
                  let item = try? JSONDecoder().decode(OutboxItem.self, from: data) else {
                return try retire()
            }
            file = file ?? item.anchorPath
            guard currentSessionEpoch() == expectedEpoch, item.userKey == userKey(),
                  OpenWearablesHealthSdkKeychain.hasSession(),
                  let path = file, !path.isEmpty,
                  let archive = try legacyData(at: URL(fileURLWithPath: path)),
                  let anchors = decodedAnchors(archive, type: item.typeIdentifier) else {
                // Stale or permanently unusable. Regular sync owns recovery.
                return try retire()
            }
            guard saveAnchors(anchors, user: item.userKey, epoch: expectedEpoch,
                              fullExport: item.wasFullExport == true) else {
                if currentSessionEpoch() != expectedEpoch { return try retire() }
                return false
            }
            return try retire()
        } catch {
            return false
        }
    }

    // MARK: - Clear outbox
    internal func clearOutbox() {
        let dir = outboxDir()
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }
        logMessage("Cleared outbox")
    }

    // MARK: - Retry pending items
    
    /// Minimum file age before an outbox item is retried (the original upload may
    /// still be in flight).
    private static let outboxMinRetryAge: TimeInterval = 30
    /// Items older than this are dropped - the data is re-fetched from HealthKit by
    /// the regular sync anyway, so there is no point in re-sending week-old batches.
    private static let outboxMaxItemAge: TimeInterval = 7 * 24 * 3600

    private func isOutboxItemFile(_ url: URL) -> Bool {
        url.pathExtension == "json" &&
            (url.lastPathComponent.hasPrefix("item_") || url.lastPathComponent.hasPrefix("combined_item_"))
    }

    private struct OutboxRetryCandidate {
        let itemURL: URL
        let item: OutboxItem
        let payloadURL: URL
    }

    /// Validates one leftover and removes metadata/payloads that can never or should
    /// never be replayed. Cleanup deliberately does not depend on authentication.
    private func outboxRetryCandidate(for itemURL: URL) -> OutboxRetryCandidate? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: itemURL.path),
              let modifiedAt = attrs[.modificationDate] as? Date else { return nil }
        let age = Date().timeIntervalSince(modifiedAt)
        if age < Self.outboxMinRetryAge { return nil }

        guard let data = try? readOutboxData(itemURL) else { return nil }
        guard let item = try? JSONDecoder().decode(OutboxItem.self, from: data) else {
            try? FileManager.default.removeItem(at: itemURL)
            return nil
        }

        let payloadURL = URL(fileURLWithPath: item.payloadPath)
        do {
            _ = try FileManager.default.attributesOfItem(atPath: payloadURL.path)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            try? FileManager.default.removeItem(at: itemURL)
            return nil
        } catch {
            return nil
        }

        if age > Self.outboxMaxItemAge || item.userKey != userKey() {
            logMessage("Outbox: dropping stale item (\(Int(age / 3600))h old)")
            try? FileManager.default.removeItem(at: payloadURL)
            if let anchorPath = item.anchorPath {
                try? FileManager.default.removeItem(atPath: anchorPath)
            }
            try? FileManager.default.removeItem(at: itemURL)
            return nil
        }

        return OutboxRetryCandidate(itemURL: itemURL, item: item, payloadURL: payloadURL)
    }

    /// Cheap preflight before any network work. In particular, a fresh install must
    /// not refresh an expiring token just because a background task asked whether the
    /// legacy outbox exists. Every item is inspected even after a replayable one is
    /// found: validation is also the last chance to clean corrupt, orphaned, or stale
    /// files when the credential refresh below is rejected.
    private func hasRetryAgeOutboxItems() -> Bool {
        let dir = outboxDir()
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return false
        }
        let itemFiles = files
            .filter { isOutboxItemFile($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var hasCandidates = false
        for itemURL in itemFiles where outboxRetryCandidate(for: itemURL) != nil {
            hasCandidates = true
        }
        return hasCandidates
    }

    private func finishOutboxRetryPass() {
        outboxRetryLock.lock()
        isRetryingOutbox = false
        outboxRetryLock.unlock()
    }
    
    /// Retries pending outbox items through the *background* URLSession.
    ///
    /// The sync path no longer enqueues items. This only drains leftovers from
    /// earlier SDK versions and then expires them.
    /// - uploads go through the background session (survive suspension/kill),
    /// - the session is limited to one connection per host, so items go out serially,
    /// - a retry pass is skipped while a regular sync is running,
    /// - only one retry pass can run at a time,
    /// - items already enqueued in the background session are not enqueued again.
    internal func retryOutboxIfPossible() {
        let epoch = currentSessionEpoch()
        guard let endpoint = self.syncEndpoint, let credential = self.authCredential else { return }
        
        if deferOutboxRetryIfSyncInProgress() {
            logMessage("Outbox retry deferred - sync in progress")
            return
        }

        outboxRetryLock.lock()
        if isRetryingOutbox {
            outboxRetryLock.unlock()
            return
        }
        isRetryingOutbox = true
        outboxRetryLock.unlock()

        guard hasRetryAgeOutboxItems() else {
            finishOutboxRetryPass()
            return
        }
        
        prepareCredentialForAuthenticatedRequest(credential: credential) { [weak self] preparedCredential in
            guard let self = self, let preparedCredential = preparedCredential else {
                self?.finishOutboxRetryPass()
                return
            }
            self.retryOutboxPass(endpoint: endpoint, credential: preparedCredential, epoch: epoch)
        }
    }
    
    private func retryOutboxPass(endpoint: URL, credential: String, epoch: Int) {
        // The refresh before this pass is asynchronous. If the session ended or was
        // replaced while it ran, there is nothing safe to replay under this endpoint.
        guard currentSessionEpoch() == epoch, self.syncEndpoint == endpoint, self.authCredential != nil else {
            finishOutboxRetryPass()
            return
        }
        
        if deferOutboxRetryIfSyncInProgress(finishingPass: true) {
            logMessage("Outbox retry deferred - sync in progress")
            return
        }
        
        session.getAllTasks { [weak self] tasks in
            guard let self = self else { return }
            defer { self.finishOutboxRetryPass() }
            
            // Payloads already queued in the background session (possibly from a
            // previous app run) must not be enqueued a second time.
            let inFlightPayloadPaths = Set(tasks.compactMap { task -> String? in
                let parts = task.taskDescription?.split(separator: "|", omittingEmptySubsequences: false)
                guard let parts = parts, parts.count > 1 else { return nil }
                return String(parts[1])
            })
            
            let dir = self.outboxDir()
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            
            let itemFiles = files
                .filter { self.isOutboxItemFile($0) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            
            var enqueued = 0
            for itemURL in itemFiles {
                guard self.currentSessionEpoch() == epoch else { return }
                guard let candidate = self.outboxRetryCandidate(for: itemURL) else { continue }
                if inFlightPayloadPaths.contains(candidate.payloadURL.path) { continue }
                
                let itemId = itemURL.deletingPathExtension().lastPathComponent
                let req = self.buildRequest(
                    url: endpoint,
                    credential: credential,
                    requestId: UUID().uuidString,
                    outboxItemId: itemId
                )
                
                let task = self.session.uploadTask(with: req, fromFile: candidate.payloadURL)
                task.taskDescription = [candidate.itemURL.path, candidate.payloadURL.path, candidate.item.anchorPath ?? "", "\(epoch)"].joined(separator: "|")
                task.resume()
                enqueued += 1
            }
            
            if enqueued > 0 {
                self.logMessage("Outbox: enqueued \(enqueued) pending upload(s) to background session")
            }
        }
    }
}
