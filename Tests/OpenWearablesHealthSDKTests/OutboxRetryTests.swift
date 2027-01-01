import HealthKit
import XCTest
@testable import OpenWearablesHealthSDK

/// Covers the outbox drain that carries leftovers from pre-0.14 installs: which items
/// are replayed, which are dropped, and the guard that stops two overlapping passes from
/// sending the same item twice. See issue #34.
final class OutboxRetryTests: XCTestCase {

    func testLegacySingleAndCombinedKeepAllFilesUntilAnchorSaveSucceeds() {
        for combined in [false, true] {
            withIsolatedSDK(userId: UUID().uuidString) { sdk, directory in
                let user = sdk.userKey()
                let done = sdk.fullDoneKey()
                let first = sdk.anchorKey(typeIdentifier: "first", userKey: user)
                let second = sdk.anchorKey(typeIdentifier: "second", userKey: user)
                defer { for key in [done, first, second] { sdk.defaults.removeObject(forKey: key) } }
                let leftover = writeLeftover(in: directory, withPayload: true, age: 60)
                let file = directory.appendingPathComponent("anchors.bin")
                let one = Data([1]), two = Data([2])
                let data = combined ? try! NSKeyedArchiver.archivedData(
                    withRootObject: ["first": one, "second": two], requiringSecureCoding: true
                ) : one
                try! data.write(to: file)
                let item = OpenWearablesHealthSDK.OutboxItem(typeIdentifier: combined ? "combined" : "first",
                    userKey: user, payloadPath: leftover.payload.path, anchorPath: file.path, wasFullExport: true)
                try! JSONEncoder().encode(item).write(to: leftover.item)
                let store = sdk.deletionStore()
                let blocked = store.directory.appendingPathComponent("pending.json")
                try! FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
                XCTAssertFalse(store.addPending("first", ids: [UUID()]))
                if combined { sdk.defaults.set(one, forKey: first) } // interrupted after the first save
                StubURLProtocol.install { _ in .status(200) }
                let received = expectation(description: "stub 2xx")
                let task = sdk.foregroundSession.dataTask(with: sdk.syncEndpoint!) { _, _, _ in received.fulfill() }
                task.taskDescription = [leftover.item.path, leftover.payload.path, file.path, "\(sdk.currentSessionEpoch())"].joined(separator: "|")
                task.resume()
                wait(for: [received], timeout: 3)
                func complete() {
                    sdk.urlSession(sdk.foregroundSession, task: task, didCompleteWithError: nil)
                }
                complete()
                XCTAssertFalse(sdk.defaults.bool(forKey: done))
                XCTAssertEqual(sdk.defaults.data(forKey: first), combined ? one : nil)
                XCTAssertNil(sdk.defaults.data(forKey: second))
                XCTAssertTrue(leftover.itemExists && leftover.payloadExists && FileManager.default.fileExists(atPath: file.path))
                try! FileManager.default.removeItem(at: blocked)
                complete()
                XCTAssertEqual(sdk.defaults.data(forKey: first), one)
                XCTAssertEqual(sdk.defaults.data(forKey: second), combined ? two : nil)
                XCTAssertTrue(sdk.defaults.bool(forKey: done))
                XCTAssertFalse(leftover.itemExists || leftover.payloadExists || FileManager.default.fileExists(atPath: file.path))
                sdk.defaults.set(Data([3]), forKey: first)
                complete()
                XCTAssertEqual(sdk.defaults.data(forKey: first), Data([3]))
            }
        }
    }


    func testStaleLegacyItemsCannotCompleteAnotherUsersExport() {
        withIsolatedSDK(userId: UUID().uuidString) { sdk, directory in
            for type in ["combined", "first"] {
                let stale = "user.\(UUID().uuidString)"
                let leftover = writeLeftover(in: directory, withPayload: true, age: 60)
                let file = directory.appendingPathComponent("anchors.bin")
                try! Data([1]).write(to: file)
                let item = OpenWearablesHealthSDK.OutboxItem(
                    typeIdentifier: type, userKey: stale, payloadPath: leftover.payload.path,
                    anchorPath: file.path, wasFullExport: true
                )
                try! JSONEncoder().encode(item).write(to: leftover.item)
                XCTAssertTrue(sdk.handleSuccessfulUpload(itemPath: leftover.item.path, anchorPath: file.path))
                XCTAssertFalse(leftover.itemExists)
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
                for user in [stale, sdk.userKey()] {
                    XCTAssertFalse(sdk.defaults.bool(forKey: "fullDone.\(user)"))
                    XCTAssertNil(sdk.defaults.data(forKey: sdk.anchorKey(typeIdentifier: "first", userKey: user)))
                }
            }
        }
    }

    private struct Leftover {
        let item: URL
        let payload: URL

        var itemExists: Bool { FileManager.default.fileExists(atPath: item.path) }
        var payloadExists: Bool { FileManager.default.fileExists(atPath: payload.path) }
    }

    /// Writes an outbox item the way a pre-0.14 SDK would have left it. `age` is applied
    /// to the item file, which is what the drain reads to decide an item's fate.
    private func writeLeftover(
        in stateDirectory: URL,
        withPayload: Bool,
        age: TimeInterval,
        id: String = UUID().uuidString
    ) -> Leftover {
        let directory = stateDirectory.appendingPathComponent("health_outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let payloadURL = directory.appendingPathComponent("combined_payload_\(id).json")
        if withPayload {
            try? Data(#"{"provider":"apple","data":{}}"#.utf8).write(to: payloadURL)
        }

        let item = OpenWearablesHealthSDK.OutboxItem(
            typeIdentifier: "combined",
            userKey: "user.test-user",
            payloadPath: payloadURL.path,
            anchorPath: nil,
            wasFullExport: false
        )
        let itemURL = directory.appendingPathComponent("combined_item_\(id).json")
        try? JSONEncoder().encode(item).write(to: itemURL)
        try? FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: itemURL.path
        )

        return Leftover(item: itemURL, payload: payloadURL)
    }

    /// A week-old batch is not worth replaying: the regular sync re-fetches that window
    /// from HealthKit anyway, so the item and its payload are deleted.
    func testDropsItemsPastTheMaximumAge() {
        withIsolatedSDK { sdk, stateDirectory in
            let leftover = writeLeftover(in: stateDirectory, withPayload: true, age: 8 * 24 * 3600)

            sdk.retryOutboxIfPossible()

            XCTAssertTrue(waitUntil { !leftover.itemExists })
            XCTAssertFalse(leftover.payloadExists, "the payload should go with the item")
        }
    }

    /// Metadata whose payload is gone can never be replayed, so it must not linger on
    /// disk forever.
    func testCleansUpItemWhosePayloadIsMissing() {
        withIsolatedSDK { sdk, stateDirectory in
            let leftover = writeLeftover(in: stateDirectory, withPayload: false, age: 120)

            sdk.retryOutboxIfPossible()

            XCTAssertTrue(waitUntil { !leftover.itemExists })
        }
    }

    /// A just-written item may still have its original upload in flight, so the drain
    /// leaves it alone rather than sending a duplicate.
    func testLeavesItemsYoungerThanTheMinimumAgeUntouched() {
        withIsolatedSDK { sdk, stateDirectory in
            let leftover = writeLeftover(in: stateDirectory, withPayload: true, age: 5)

            sdk.retryOutboxIfPossible()

            XCTAssertFalse(waitUntil(timeout: 1) { !leftover.itemExists })
            XCTAssertTrue(leftover.payloadExists)
        }
    }

    /// A refresh completing and a background task firing can both reach the drain. Only
    /// one pass may run, otherwise the same item goes out twice.
    func testSkipsPassWhileAnotherIsAlreadyRunning() {
        withIsolatedSDK { sdk, stateDirectory in
            let leftover = writeLeftover(in: stateDirectory, withPayload: true, age: 8 * 24 * 3600)

            sdk.outboxRetryLock.lock()
            sdk.isRetryingOutbox = true
            sdk.outboxRetryLock.unlock()
            defer {
                sdk.outboxRetryLock.lock()
                sdk.isRetryingOutbox = false
                sdk.outboxRetryLock.unlock()
            }

            sdk.retryOutboxIfPossible()

            XCTAssertFalse(
                waitUntil(timeout: 1) { !leftover.itemExists },
                "the stale item would have been dropped had the pass not been skipped"
            )
        }
    }

    /// A drain pass while a sync round is live would compete with it for the same
    /// connection budget, so it is deferred.
    func testSkipsPassWhileASyncRunIsLive() {
        withIsolatedSDK { sdk, stateDirectory in
            let leftover = writeLeftover(in: stateDirectory, withPayload: true, age: 8 * 24 * 3600)
            guard let generation = sdk.beginSyncRun() else {
                return XCTFail("Could not claim the sync slot")
            }
            defer { sdk.finishSync(generation: generation) }

            sdk.retryOutboxIfPossible()

            XCTAssertFalse(waitUntil(timeout: 1) { !leftover.itemExists })
        }
    }

    func testCancelledMaintenanceReleasesSyncOnceAndRunsDeferredRetry() {
        withIsolatedSDK { sdk, directory in
            let oldTypes = sdk.trackedTypes
            let oldQueries = sdk.sampleQueryOverride
            let type = HKQuantityType(.stepCount)
            sdk.trackedTypes = [type]
            let store = FullExportResendTests.FakeHealthStore()
            sdk.sampleQueryOverride = store
            defer {
                sdk.resetAllAnchors()
                sdk.trackedTypes = oldTypes
                sdk.sampleQueryOverride = oldQueries
            }
            sdk.resetAllAnchors()
            // Recover a drained historical session before the new live pass.
            _ = sdk.startNewSyncState(fullExport: true, types: [type])
            let anchor = try? NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: 1), requiringSecureCoding: true)
            sdk.updateTypeProgress(typeIdentifier: type.identifier, sentInChunk: 1, isComplete: true, anchorData: anchor)
            let leftover = writeLeftover(in: directory, withPayload: true, age: 8 * 24 * 3600)
            let reading = expectation(description: "maintenance runs off main")
            let finished = expectation(description: "sync finishes once")
            finished.assertForOverFulfill = true
            store.onWindowRead = {
                XCTAssertFalse(Thread.isMainThread)
                sdk.retryOutboxIfPossible()
                XCTAssertTrue(sdk.retryOutboxAfterSync)
                XCTAssertTrue(leftover.itemExists)
                sdk.cancelSync()
                reading.fulfill()
            }
            sdk.syncAll(fullExport: true, trigger: .restore) {
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertFalse(sdk.isSyncingVisible)
                XCTAssertFalse(sdk.retryOutboxAfterSync)
                finished.fulfill()
            }
            wait(for: [reading, finished], timeout: 10)
            XCTAssertFalse(leftover.itemExists)
            XCTAssertTrue(sdk.defaults.bool(forKey: sdk.fullDoneKey()))
            XCTAssertEqual(sdk.loadSyncState()?.syncType, "live")
            XCTAssertNil(sdk.fullSyncStartTime)

            // With an already built index, even maintenance has no asynchronous reads to move it off main.
            store.onWindowRead = nil
            let target = sdk.deletionTargetDay()
            sdk.deletionStore().update(type.identifier, targetDay: target) { $0.frontierDay = target }
            let maintained = expectation(description: "ready index checked off main")
            sdk.onLog = { message in
                if message.hasPrefix("Deletion index:") {
                    XCTAssertFalse(Thread.isMainThread)
                    maintained.fulfill()
                }
            }
            let resumed = expectation(description: "resumed sync finishes once")
            resumed.assertForOverFulfill = true
            sdk.syncAll(fullExport: true, trigger: .restore) {
                XCTAssertFalse(Thread.isMainThread)
                resumed.fulfill()
            }
            wait(for: [maintained, resumed], timeout: 10)
            XCTAssertTrue(sdk.defaults.bool(forKey: sdk.fullDoneKey()))
            XCTAssertNil(sdk.loadSyncState())
        }
    }

    /// Gives the outbox drain a stubbed foreground-configuration session. Production
    /// uses a background session, but the enqueue decision being tested here is the
    /// same `URLSession.uploadTask(with:fromFile:)` handoff.
    private func withStubbedOutboxSession(
        _ sdk: OpenWearablesHealthSDK,
        _ body: () -> Void
    ) {
        let previousSession = sdk.session
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let stubbedSession = URLSession(configuration: configuration, delegate: sdk, delegateQueue: nil)
        sdk.session = stubbedSession
        defer {
            stubbedSession.invalidateAndCancel()
            sdk.session = previousSession
        }
        body()
    }

    /// An empty legacy outbox has no authenticated work, so it must not cause a token
    /// refresh merely because a background task asked whether there was anything to drain.
    func testEmptyOutboxDoesNotRefreshExpiringToken() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            StubURLProtocol.install { _ in .status(200) }

            sdk.retryOutboxIfPossible()

            XCTAssertFalse(
                waitUntil(timeout: 0.3) { !StubURLProtocol.requests(matching: "/token/refresh").isEmpty },
                "an empty outbox should be a no-op"
            )
        }
    }

    /// Cleanup of expired legacy files is local work and must not be blocked behind
    /// token refresh or reauthentication.
    func testStaleOutboxCleanupDoesNotRefreshExpiringToken() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, stateDirectory in
            let leftover = writeLeftover(in: stateDirectory, withPayload: true, age: 8 * 24 * 3600)
            var reportedStatus: Int?
            sdk.onAuthError = { status, _ in reportedStatus = status }
            StubURLProtocol.install { _ in .status(401) }

            sdk.retryOutboxIfPossible()

            XCTAssertTrue(waitUntil { !leftover.itemExists })
            XCTAssertFalse(leftover.payloadExists)
            XCTAssertNil(reportedStatus)
            XCTAssertTrue(StubURLProtocol.requests(matching: "/token/refresh").isEmpty)
        }
    }

    /// Preflight is also the cleanup pass when authentication later rejects the refresh:
    /// finding one replayable item must not stop stale and orphaned files behind it in
    /// the directory listing from being removed.
    func testPreflightCleansWholeOutboxBeforeRejectedRefresh() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, stateDirectory in
            let valid = writeLeftover(in: stateDirectory, withPayload: true, age: 120, id: "a-valid")
            let stale = writeLeftover(in: stateDirectory, withPayload: true, age: 8 * 24 * 3600, id: "z-stale")
            let orphan = writeLeftover(in: stateDirectory, withPayload: false, age: 120, id: "z-orphan")
            withStubbedOutboxSession(sdk) {
                var reportedStatus: Int?
                sdk.onAuthError = { status, _ in reportedStatus = status }
                StubURLProtocol.install { _ in .status(401) }

                sdk.retryOutboxIfPossible()

                XCTAssertTrue(waitUntil { reportedStatus != nil })
                XCTAssertTrue(valid.itemExists)
                XCTAssertTrue(valid.payloadExists)
                XCTAssertFalse(stale.itemExists)
                XCTAssertFalse(stale.payloadExists)
                XCTAssertFalse(orphan.itemExists)
                XCTAssertTrue(StubURLProtocol.requests(matching: "/sync").isEmpty)
            }
        }
    }

    /// If the refresh loses the race with a regular sync, the pass is deferred and run
    /// when that sync releases the slot instead of being dropped by the async handoff.
    func testRefreshDelayedOutboxRetryRunsAfterSyncFinishes() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, stateDirectory in
            _ = writeLeftover(in: stateDirectory, withPayload: true, age: 120)
            withStubbedOutboxSession(sdk) {
                var generation: Int?
                StubURLProtocol.install { request in
                    if request.url?.path.hasSuffix("/token/refresh") == true {
                        generation = sdk.beginSyncRun()
                        return .status(200, #"{"access_token":"access-2","refresh_token":"refresh-2"}"#)
                    }
                    return .status(200)
                }

                sdk.retryOutboxIfPossible()

                XCTAssertTrue(waitUntil { generation != nil })
                XCTAssertTrue(StubURLProtocol.requests(matching: "/sync").isEmpty)
                XCTAssertTrue(waitUntil {
                    sdk.outboxRetryLock.lock()
                    let deferred = sdk.retryOutboxAfterSync
                    sdk.outboxRetryLock.unlock()
                    return deferred
                }, "the refresh callback must defer the pass before the test releases the sync slot")

                sdk.finishSync(generation: generation!)

                XCTAssertTrue(waitUntil { !StubURLProtocol.requests(matching: "/sync").isEmpty })
                let uploads = StubURLProtocol.requests(matching: "/sync")
                XCTAssertEqual(uploads.count, 1)
                XCTAssertEqual(uploads.first?.value(forHTTPHeaderField: "Authorization"), "Bearer access-2")
            }
        }
    }

    /// `finishSync` can consume the deferral while the original pass is still unwinding.
    /// Releasing the retry slot must be part of the same handoff, otherwise the sync
    /// completion sees the old pass as active and the retry is dropped.
    func testDeferredOutboxRetrySurvivesSyncFinishingDuringDeferral() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, stateDirectory in
            _ = writeLeftover(in: stateDirectory, withPayload: true, age: 120)
            withStubbedOutboxSession(sdk) {
                let previousLogLevel = sdk.logLevel
                sdk.logLevel = .always
                defer { sdk.logLevel = previousLogLevel }

                var generation: Int?
                var finishInjected = false
                sdk.onLog = { message in
                    guard message == "Outbox retry deferred - sync in progress",
                          !finishInjected,
                          let generation = generation else { return }
                    finishInjected = true
                    sdk.finishSync(generation: generation)
                }
                StubURLProtocol.install { request in
                    if request.url?.path.hasSuffix("/token/refresh") == true {
                        generation = sdk.beginSyncRun()
                        return .status(200, #"{"access_token":"access-2","refresh_token":"refresh-2"}"#)
                    }
                    return .status(200)
                }

                sdk.retryOutboxIfPossible()

                XCTAssertTrue(waitUntil { finishInjected })
                XCTAssertTrue(waitUntil { !StubURLProtocol.requests(matching: "/sync").isEmpty })
                let uploads = StubURLProtocol.requests(matching: "/sync")
                XCTAssertEqual(uploads.count, 1)
                XCTAssertEqual(uploads.first?.value(forHTTPHeaderField: "Authorization"), "Bearer access-2")
            }
        }
    }

    /// Leftover outbox files use the same token-mode rule as live sync: refresh first,
    /// then hand the upload to the URL session with the new credential.
    func testRefreshesExpiringTokenBeforeEnqueueingRetry() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, stateDirectory in
            _ = writeLeftover(in: stateDirectory, withPayload: true, age: 120)
            withStubbedOutboxSession(sdk) {
                StubURLProtocol.install { request in
                    if request.url?.path.hasSuffix("/token/refresh") == true {
                        return .status(200, #"{"access_token":"access-2","refresh_token":"refresh-2"}"#)
                    }
                    return .status(200)
                }

                sdk.retryOutboxIfPossible()

                XCTAssertTrue(waitUntil { !StubURLProtocol.requests(matching: "/sync").isEmpty })
                let recorded = StubURLProtocol.recorded
                XCTAssertEqual(recorded.count, 2)
                XCTAssertTrue(recorded.first?.request.url?.path.hasSuffix("/token/refresh") == true)
                XCTAssertEqual(
                    recorded.last?.request.value(forHTTPHeaderField: "Authorization"),
                    "Bearer access-2"
                )
            }
        }
    }

    /// A rejected proactive refresh must not send the dead access token. The files stay
    /// on disk so a later `updateTokens` / retry pass can replay the same batch.
    func testRejectedProactiveRefreshLeavesOutboxItemOnDisk() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, stateDirectory in
            let leftover = writeLeftover(in: stateDirectory, withPayload: true, age: 120)
            withStubbedOutboxSession(sdk) {
                var reportedStatus: Int?
                sdk.onAuthError = { status, _ in reportedStatus = status }
                StubURLProtocol.install { request in
                    if request.url?.path.hasSuffix("/token/refresh") == true {
                        return .status(401)
                    }
                    return .status(200)
                }

                sdk.retryOutboxIfPossible()

                XCTAssertTrue(waitUntil { reportedStatus != nil })
                XCTAssertEqual(reportedStatus, 401)
                XCTAssertTrue(leftover.itemExists)
                XCTAssertTrue(leftover.payloadExists)
                XCTAssertTrue(StubURLProtocol.requests(matching: "/sync").isEmpty)
            }
        }
    }

    /// Host auth-error handlers often install replacement credentials synchronously.
    /// That replacement must continue the rejected pass instead of being swallowed by
    /// the retry slot the pass still owns while `updateTokens` runs.
    func testRejectedOutboxRefreshUsesCredentialsInstalledByAuthErrorHandler() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        let replacementToken = TestJWT.expiring(at: Date().addingTimeInterval(3600))
        withIsolatedSDK(accessToken: expiredToken) { sdk, stateDirectory in
            _ = writeLeftover(in: stateDirectory, withPayload: true, age: 120)
            withStubbedOutboxSession(sdk) {
                var reportedStatus: Int?
                sdk.onAuthError = { status, _ in
                    reportedStatus = status
                    sdk.updateTokens(accessToken: replacementToken, refreshToken: "replacement-refresh")
                }
                StubURLProtocol.install { request in
                    if request.url?.path.hasSuffix("/token/refresh") == true {
                        return .status(401)
                    }
                    return .status(200)
                }

                sdk.retryOutboxIfPossible()

                XCTAssertTrue(waitUntil { !StubURLProtocol.requests(matching: "/sync").isEmpty })
                XCTAssertEqual(reportedStatus, 401)
                XCTAssertEqual(StubURLProtocol.requests(matching: "/token/refresh").count, 1)
                let uploads = StubURLProtocol.requests(matching: "/sync")
                XCTAssertEqual(uploads.count, 1)
                XCTAssertEqual(uploads.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(replacementToken)")
            }
        }
    }

    /// If the proactive refresh cannot reach the server, the outbox keeps the legacy
    /// behavior and tries the current token; the reactive 401 path remains the backup.
    func testOutboxRefreshNetworkErrorFallsBackToCurrentToken() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, stateDirectory in
            _ = writeLeftover(in: stateDirectory, withPayload: true, age: 120)
            withStubbedOutboxSession(sdk) {
                StubURLProtocol.install { request in
                    if request.url?.path.hasSuffix("/token/refresh") == true {
                        return .failure(URLError(.timedOut))
                    }
                    return .status(200)
                }

                sdk.retryOutboxIfPossible()

                XCTAssertTrue(waitUntil { !StubURLProtocol.requests(matching: "/sync").isEmpty })
                let uploads = StubURLProtocol.requests(matching: "/sync")
                XCTAssertEqual(uploads.count, 1)
                XCTAssertEqual(uploads.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(expiredToken)")
            }
        }
    }
}
