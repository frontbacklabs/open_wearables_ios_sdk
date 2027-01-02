import HealthKit
import UIKit
import XCTest
@testable import OpenWearablesHealthSDK

final class MaintenanceRecoveryTests: XCTestCase {
    private typealias SDK = OpenWearablesHealthSDK
    private typealias Queries = FullExportResendTests.FakeHealthStore
    private let steps = HKQuantityType(.stepCount)
    private let heart = HKQuantityType(.heartRate)
    private var today: Int { DeletionDay.number(Date()) }

    private func isolated(_ body: (SDK, Queries) -> Void) {
        withIsolatedSDK(userId: UUID().uuidString) { sdk, _ in
            let previous = sdk.trackedTypes
            // The hostless test runner can deny UIKit assertions. These cases
            // exercise granted time. SyncCheckpointTests covers denial/expiry.
            let tasks = sdk.observerBackgroundTasks
            sdk.observerBackgroundTasks = RefreshBackgroundTasks(
                begin: { _ in UIBackgroundTaskIdentifier(rawValue: 1) }, end: { _ in }
            )
            let fake = Queries()
            sdk.trackedTypes = [steps, heart]
            sdk.sampleQueryOverride = fake
            sdk.resetAllAnchors()
            StubURLProtocol.install { _ in .status(200) }
            defer {
                sdk.observerBackgroundTasks = tasks
                sdk.trackedTypes = [steps, heart]
                sdk.resetAllAnchors()
                sdk.trackedTypes = previous
                sdk.sampleQueryOverride = nil
                sdk.remoteSyncLoggingEnabled = false
            }
            body(sdk, fake)
        }
    }

    private func sync(_ sdk: SDK, full: Bool = false) {
        let done = expectation(description: "original completion exactly once")
        done.assertForOverFulfill = true
        sdk.syncAll(fullExport: full, trigger: .restore) { done.fulfill() }
        wait(for: [done], timeout: 15)
        XCTAssertTrue(waitUntil(timeout: 15) { !sdk.isSyncInProgress })
    }

    private func seed(_ sdk: SDK, full: Bool, drained: Bool) -> String {
        sdk.defaults.set(!full, forKey: sdk.fullDoneKey())
        let session = sdk.startNewSyncState(fullExport: full, types: sdk.trackedTypes)
        let data = try! NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: 1), requiringSecureCoding: true)
        for type in sdk.trackedTypes {
            let done = drained || type == steps
            XCTAssertTrue(sdk.updateTypeProgress(typeIdentifier: type.identifier, sentInChunk: 1,
                                                 isComplete: done, anchorData: data))
            ready(sdk, type)
        }
        return session.sessionId!
    }

    private func ready(_ sdk: SDK, _ type: HKSampleType) {
        let target = sdk.deletionTargetDay()
        sdk.deletionStore().update(type.identifier, targetDay: target) { $0.frontierDay = target }
    }

    func testPersistedDrainPollsAllAnchorsWithoutAnotherHistoryCrawl() {
        for full in [false, true] {
            isolated { sdk, fake in
                let previous = seed(sdk, full: full, drained: true)
                var reads = 0
                fake.onCrawl = { XCTFail("already drained") }
                fake.anchoredOverride = { anchor, _ in
                    XCTAssertNotNil(anchor)
                    XCTAssertNotEqual(sdk.loadSyncState()?.sessionId, previous)
                    XCTAssertEqual(sdk.loadSyncState()?.syncType, "live")
                    reads += 1
                    return HKQueryAnchor(fromValue: 2)
                }
                sync(sdk, full: full)
                XCTAssertEqual(reads, 2)
                XCTAssertTrue(sdk.defaults.bool(forKey: sdk.fullDoneKey()))
            }
        }
    }

    func testPartialResumeKeepsSessionAndPollsCompletedTypes() {
        for full in [false, true] {
            isolated { sdk, fake in
                let previous = seed(sdk, full: full, drained: false)
                var reads = 0
                var crawls = 0
                fake.onCrawl = { crawls += 1 }
                fake.anchoredOverride = { anchor, _ in
                    XCTAssertNotNil(anchor)
                    XCTAssertEqual(sdk.loadSyncState()?.sessionId, previous)
                    reads += 1
                    return HKQueryAnchor(fromValue: 2)
                }
                sync(sdk)
                XCTAssertEqual(reads, 2)
                XCTAssertEqual(crawls, full ? 1 : 0)
            }
        }
    }

    func testObserversDuringMaintenanceAndAtFinishGetOneNewPass() {
        isolated { sdk, fake in
            sdk.trackedTypes = [steps]
            var reads = 0
            var callbacks = 0
            var finishes = 0
            var crawls = 0
            fake.onCrawl = { crawls += 1 }
            fake.anchoredOverride = { _, _ in
                reads += 1
                return HKQueryAnchor(fromValue: reads)
            }
            fake.onWindowRead = {
                fake.onWindowRead = nil
                sdk.triggerCombinedSync()
                for _ in 0..<3 {
                    sdk.syncAll(fullExport: false, trigger: .healthKitObserver) { callbacks += 1 }
                }
                XCTAssertEqual(reads, 1)
            }
            sdk.onLog = { message in
                guard message.hasPrefix("Sync complete:") else { return }
                finishes += 1
                if finishes == 1 {
                    sdk.syncAll(fullExport: false, trigger: .healthKitObserver) { callbacks += 1 }
                }
            }
            sync(sdk)
            XCTAssertEqual(callbacks, 4)
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(crawls, 1)
            XCTAssertEqual(finishes, 2)
            XCTAssertNil(sdk.loadSyncState())
        }
    }

    func testObserverAtFinishAlonePollsAndNoTriggerDoesNotRepeat() {
        for request in [false, true] {
            isolated { sdk, fake in
                sdk.trackedTypes = [steps]
                ready(sdk, steps)
                var reads = 0
                var requested = false
                fake.anchoredOverride = { _, _ in
                    reads += 1
                    return HKQueryAnchor(fromValue: reads)
                }
                sdk.onLog = { message in
                    if request && !requested && message.hasPrefix("Sync complete:") {
                        requested = true
                        sdk.syncAll(fullExport: false, trigger: .healthKitObserver) {}
                    }
                }
                sync(sdk)
                XCTAssertEqual(reads, request ? 2 : 1)
            }
        }
    }

    func testInitialExportObserverDeliversSampleFromMaintenanceInLivePass() {
        isolated { sdk, fake in
            sdk.trackedTypes = [steps]
            let now = Date()
            let sample = HKQuantitySample(type: steps, quantity: HKQuantity(unit: .count(), doubleValue: 7),
                                          start: now, end: now)
            var crawls = 0
            fake.onCrawl = { crawls += 1 }
            fake.onWindowRead = {
                fake.onWindowRead = nil
                fake.add([sample], to: self.steps)
                sdk.triggerCombinedSync()
                sdk.triggerCombinedSync()
                sdk.retryOutboxIfPossible()
                XCTAssertTrue(sdk.retryOutboxAfterSync)
            }
            sync(sdk)
            XCTAssertEqual(crawls, 1)
            let sent = StubURLProtocol.recorded(matching: "/sync")
            XCTAssertEqual(sent.count, 1)
            XCTAssertEqual(sent.first?.json?["syncType"] as? String, "live")
            let data = sent.first?.json?["data"] as? [String: Any]
            let records = data?["records"] as? [[String: Any]]
            XCTAssertEqual(records?.first?["id"] as? String, sample.uuid.uuidString)
            XCTAssertTrue(waitUntil { !sdk.retryOutboxAfterSync })
        }
    }

    func testSignOutDiscardsQueuedObserver() {
        isolated { sdk, fake in
            sdk.trackedTypes = [steps]
            var reads = 0
            fake.anchoredOverride = { _, _ in
                reads += 1
                return HKQueryAnchor(fromValue: reads)
            }
            fake.onWindowRead = {
                fake.onWindowRead = nil
                sdk.triggerCombinedSync()
                // No real background observers were registered by this fixture.
                sdk.resetAllAnchors()
                sdk.trackedTypes = []
                sdk.signOut()
            }
            sync(sdk)
            XCTAssertFalse(sdk.isSessionValid)
            XCTAssertNil(sdk.loadSyncState())
            XCTAssertEqual(reads, 1)
            XCTAssertTrue(waitUntil { StubURLProtocol.requests.contains { $0.httpMethod == "DELETE" } })
        }
    }

    func testIdleObserverDebounceOnlyPollsOnceAfterCancellationAndAccountChange() {
        isolated { sdk, fake in
            sdk.trackedTypes = [steps]
            let read = expectation(description: "only the current observer polls")
            read.assertForOverFulfill = true
            var reads = 0
            fake.anchoredOverride = { _, _ in
                reads += 1
                read.fulfill()
                return HKQueryAnchor(fromValue: 1)
            }
            sdk.triggerCombinedSync()
            sdk.cancelSync()
            sdk.triggerCombinedSync()
            sdk.signIn(userId: UUID().uuidString, accessToken: nil, refreshToken: nil, apiKey: "test")
            sdk.defaults.set(true, forKey: sdk.fullDoneKey())
            ready(sdk, steps)
            sdk.triggerCombinedSync()
            sdk.triggerCombinedSync()
            wait(for: [read], timeout: 10)
            XCTAssertTrue(waitUntil { !sdk.isSyncInProgress })
            XCTAssertEqual(reads, 1)
        }
    }

    func testCancellationDiscardsObserverAndNextLiveTriggerReadsAnchor() {
        for full in [false, true] {
            isolated { sdk, fake in
                sdk.trackedTypes = [steps]
                sdk.defaults.set(!full, forKey: sdk.fullDoneKey())
                var reads = 0
                var callbacks = 0
                fake.anchoredOverride = { _, _ in
                    reads += 1
                    return HKQueryAnchor(fromValue: reads)
                }
                fake.onWindowRead = {
                    fake.onWindowRead = nil
                    sdk.syncAll(fullExport: false, trigger: .healthKitObserver) { callbacks += 1 }
                    sdk.cancelSync()
                }
                sync(sdk)
                XCTAssertEqual(reads, 1)
                XCTAssertEqual(callbacks, 1)
                fake.onCrawl = { XCTFail("cancelled after drain") }
                sync(sdk)
                XCTAssertEqual(reads, 2)
            }
        }
    }

    func testAccountReplacementDiscardsObserverAndStopsBuild() {
        isolated { sdk, fake in
            sdk.trackedTypes = [steps]
            var windows = 0
            var reads = 0
            fake.anchoredOverride = { _, _ in
                reads += 1
                return HKQueryAnchor(fromValue: reads)
            }
            fake.onWindowRead = {
                windows += 1
                if windows == 1 {
                    sdk.syncAll(fullExport: false, trigger: .healthKitObserver) {}
                    sdk.signIn(userId: UUID().uuidString, accessToken: nil, refreshToken: nil, apiKey: "test")
                }
            }
            sync(sdk)
            XCTAssertEqual(windows, 1)
            XCTAssertEqual(reads, 1)
            XCTAssertNil(sdk.loadSyncState())
        }
    }

    private func maintain(_ sdk: SDK, rebuildOnly: Bool = false, expired: Bool = false) {
        let generation = sdk.beginSyncRun()!
        defer { sdk.finishSync(generation: generation) }
        let done = expectation(description: "maintenance completes once")
        done.assertForOverFulfill = true
        if rebuildOnly {
            let run = SDK.MaintenanceRun(store: sdk.deletionStore(), types: sdk.trackedTypes, endpoint: sdk.syncEndpoint!,
                                         generation: generation, trigger: .restore, deadline: expired ? .distantPast : .distantFuture)
            sdk.rebuildOverfullDays(run) { done.fulfill() }
        } else {
            sdk.runDeletionMaintenance(types: sdk.trackedTypes, endpoint: sdk.syncEndpoint!,
                                       generation: generation, trigger: .restore) { done.fulfill() }
        }
        wait(for: [done], timeout: 15)
    }

    func testPersistentFirstReadFailureDoesNotStarveLaterType() {
        isolated { sdk, fake in
            let target = sdk.deletionTargetDay()
            var failures = 0
            fake.windowOverride = { type, _, _ in
                if type == self.steps { failures += 1; return nil }
                return []
            }
            maintain(sdk)
            maintain(sdk)
            XCTAssertEqual(failures, 2)
            XCTAssertNil(sdk.deletionStore().state(steps.identifier, targetDay: target).frontierDay)
            XCTAssertTrue(sdk.deletionStore().state(heart.identifier, targetDay: target).isReady)
        }
    }

    private func overfull(_ sdk: SDK, _ type: HKSampleType, id: UUID = UUID()) {
        var bloom = DayBloom(capacity: 1)
        bloom.insert(id)
        bloom.insert(id)
        sdk.deletionStore().update(type.identifier, targetDay: sdk.deletionTargetDay()) { $0.days[today] = bloom }
    }

    func testFailedRebuildLeavesFilterRetryableAndChecksNextType() {
        isolated { sdk, fake in
            overfull(sdk, steps)
            overfull(sdk, heart)
            var attempts: [HKSampleType] = []
            fake.windowOverride = { type, _, _ in
                attempts.append(type)
                return type == self.steps ? nil : []
            }
            maintain(sdk, rebuildOnly: true)
            maintain(sdk, rebuildOnly: true)
            XCTAssertEqual(attempts, [steps, heart, steps])
            XCTAssertTrue(sdk.deletionStore().state(steps.identifier, targetDay: sdk.deletionTargetDay()).days[today]!.isOverfull)
        }
    }

    func testExpiredBudgetDoesNotEvenReleaseRetiredFilters() {
        isolated { sdk, fake in
            let target = sdk.deletionTargetDay()
            sdk.deletionStore().update(steps.identifier, targetDay: target) { $0.retired = [today: DayBloom(capacity: 1)] }
            sdk.setDeletionQuerySucceeded(steps, true)
            fake.onWindowRead = { XCTFail("expired") }
            maintain(sdk, rebuildOnly: true, expired: true)
            XCTAssertNotNil(sdk.deletionStore().state(steps.identifier, targetDay: target).retired?[today])
        }
    }

    func testRebuildBoundAndOwedFilters() {
        isolated { sdk, fake in
            let store = sdk.deletionStore()
            let owed = UUID()
            overfull(sdk, steps, id: owed)
            let bloom = store.state(steps.identifier, targetDay: sdk.deletionTargetDay()).days[today]!
            let limit = SDK.deletionMatchLimit
            var ids: [UUID] = []
            while ids.count <= limit {
                let id = UUID()
                if !bloom.mightContain(id) { ids.append(id) }
            }
            store.addPending(steps.identifier, ids: ids)
            var reads = 0
            fake.onWindowRead = { reads += 1 }
            maintain(sdk, rebuildOnly: true)
            XCTAssertEqual(reads, 0, "skip above limit")
            store.removePending(steps.identifier, ids: [ids.removeLast()])
            store.addPending(heart.identifier, ids: ids)
            maintain(sdk, rebuildOnly: true)
            XCTAssertEqual(reads, 1, "at limit only overfull filters are eligible")
            overfull(sdk, heart, id: ids[0])
            maintain(sdk, rebuildOnly: true)
            XCTAssertEqual(reads, 1, "owed filter survives")
        }
    }

    func testNoOverfullDaysLeavePendingAndRetiredFiltersAlone() {
        isolated { sdk, fake in
            let store = sdk.deletionStore()
            let key = steps.identifier
            let target = sdk.deletionTargetDay()
            let ids = (0..<SDK.deletionMatchLimit).map { _ in UUID() }
            store.addPending(key, ids: ids)
            store.update(key, targetDay: target) { index in
                index.replaceDay(today, ids: [ids[0]], today: today)
                index.rebuildDay(today, ids: [ids[1]], today: today)
            }
            sdk.setDeletionQuerySucceeded(steps, true)
            let original = store.state(key, targetDay: target)
            fake.onWindowRead = { XCTFail("no overfull day") }
            maintain(sdk, rebuildOnly: true)
            XCTAssertEqual(store.state(key, targetDay: target), original)
            XCTAssertEqual(store.pendingDeletions()[key], Set(ids))
        }
    }

    func testBulkPassSkipsIndividualMatchingAndKeepsFailedDayAcrossRestart() {
        isolated { sdk, fake in
            sdk.trackedTypes = [steps]
            let ids = (0...SDK.deletionMatchLimit).map { _ in UUID() }
            let key = steps.identifier
            ready(sdk, steps)
            let store = sdk.deletionStore()
            store.update(key, targetDay: sdk.deletionTargetDay()) { state in
                state.replaceDay(today, ids: [ids[0]], today: today)
                state.replaceDay(today - 1, ids: [ids[1]], today: today)
            }
            store.addPending(key, ids: ids)
            fake.windowOverride = { _, start, _ in
                DeletionDay.number(start) == self.today ? [] : nil
            }
            maintain(sdk)
            XCTAssertEqual(StubURLProtocol.recorded(matching: "/sync").count, 1)
            sdk.deletionStoreCache = nil
            XCTAssertEqual(sdk.deletionStore().pendingDeletions()[key]?.count, ids.count)
            fake.windowOverride = { _, start, _ in
                XCTAssertEqual(DeletionDay.number(start), self.today - 1)
                return []
            }
            maintain(sdk)
            XCTAssertEqual(StubURLProtocol.recorded(matching: "/sync").count, 2)
            XCTAssertTrue(sdk.deletionStore().pendingDeletions().isEmpty)
        }
    }

    func testInexactMixedDeletionReportsOnlyUnmatchedAndKeepsAttribution() {
        for enabled in [true, false] {
            isolated { sdk, _ in
                sdk.trackedTypes = [steps]
                sdk.remoteSyncLoggingEnabled = enabled
                let state = sdk.startNewSyncState(fullExport: true, types: [steps])
                let id = UUID()
                let store = sdk.deletionStore()
                ready(sdk, steps)
                store.update(steps.identifier, targetDay: sdk.deletionTargetDay()) { index in
                    index.replaceDay(today, ids: [id], today: today)
                    index.insert(id, day: today, today: today)
                }
                let filter = store.state(steps.identifier, targetDay: sdk.deletionTargetDay()).days[today]!
                var absent = UUID()
                while filter.mightContain(absent) { absent = UUID() }
                store.addPending(steps.identifier, ids: [id, absent])
                var summary = ""
                sdk.onLog = { if $0.hasPrefix("Deletion index:") { summary = $0 } }
                sync(sdk)
                XCTAssertTrue(summary.contains("1 not in filters"), summary)
                XCTAssertTrue(store.pendingDeletions().isEmpty)
                let payload = StubURLProtocol.recorded(matching: "/sync").first?.json
                XCTAssertEqual(payload?["syncSessionId"] as? String, state.sessionId)
                XCTAssertEqual(payload?["syncType"] as? String, "historical")
                if enabled {
                    XCTAssertTrue(waitUntil {
                        StubURLProtocol.recorded(matching: "/logs").contains {
                            let events = $0.json?["events"] as? [[String: Any]] ?? []
                            return events.contains { $0["eventType"] as? String == "deletions_not_found" && $0["count"] as? Int == 1 }
                        }
                    })
                } else {
                    XCTAssertTrue(StubURLProtocol.recorded(matching: "/logs").isEmpty)
                }
            }
        }
    }

    func testRetiredResendSurvivesRestartAndFailedDayIsRetried() {
        isolated { sdk, _ in
            sdk.trackedTypes = [steps]
            ready(sdk, steps)
            let first = UUID(), second = UUID()
            let key = steps.identifier
            let target = sdk.deletionTargetDay()
            let store = sdk.deletionStore()
            store.update(key, targetDay: target) { index in
                index.replaceDay(today, ids: [first], today: today)
                index.rebuildDay(today, ids: [], today: today)
                index.replaceDay(today - 1, ids: [second], today: today)
                index.insert(second, day: today - 1, today: today)
            }
            store.addPending(key, ids: [first, second])
            var uploads = 0
            StubURLProtocol.install { _ in
                uploads += 1
                return .status(uploads == 1 ? 200 : 400)
            }
            maintain(sdk)
            XCTAssertEqual(uploads, 2)
            sdk.deletionStoreCache = nil
            XCTAssertTrue(sdk.deletionStore().pendingDeletions()[key]?.contains(second) == true)
            var summaries: [String] = []
            sdk.onLog = { if $0.hasPrefix("Deletion index:") { summaries.append($0) } }
            StubURLProtocol.install { _ in .status(200) }
            maintain(sdk)
            XCTAssertEqual(StubURLProtocol.recorded(matching: "/sync").count, 1)
            XCTAssertTrue(summaries.last?.contains("0 not in filters") == true)
            XCTAssertTrue(sdk.deletionStore().pendingDeletions().isEmpty)
        }
    }

    func testCleanDayIsNotProofOfReplacement() {
        isolated { sdk, fake in
            sdk.trackedTypes = [steps]
            ready(sdk, steps)
            sdk.saveAnchor(HKQueryAnchor(fromValue: 1), for: steps)
            let sample = HKQuantitySample(type: steps, quantity: HKQuantity(unit: .count(), doubleValue: 1),
                                          start: Date(), end: Date())
            fake.windowOverride = { _, _, _ in [sample] }
            let store = sdk.deletionStore()
            let deleted = UUID()
            store.update(steps.identifier, targetDay: sdk.deletionTargetDay()) {
                $0.replaceDay(today, ids: [deleted], today: today)
            }
            store.addPending(steps.identifier, ids: [deleted])
            var summary = ""
            sdk.onLog = { if $0.hasPrefix("Deletion index:") { summary = $0 } }
            maintain(sdk)
            XCTAssertTrue(StubURLProtocol.requests(matching: "/sync").isEmpty)
            XCTAssertTrue(summary.contains("1 not in filters"), summary)
        }
    }

    func testNewDeletionDuringReplacementSurvivesSettlementAndRestart() {
        isolated { sdk, _ in
            sdk.trackedTypes = [steps]
            ready(sdk, steps)
            let key = steps.identifier
            let store = sdk.deletionStore()
            let first = UUID(), later = UUID()
            store.update(key, targetDay: sdk.deletionTargetDay()) { index in
                index.replaceDay(today, ids: [first], today: today)
                index.replaceDay(today - 1, ids: [later], today: today)
            }
            store.addPending(key, ids: [first])
            StubURLProtocol.install { _ in
                store.addPending(key, ids: [later])
                return .status(200)
            }
            maintain(sdk)
            sdk.deletionStoreCache = nil
            XCTAssertTrue(sdk.deletionStore().pendingDeletions()[key]?.contains(later) == true)
            StubURLProtocol.install { _ in .status(200) }
            var summary = ""
            sdk.onLog = { if $0.hasPrefix("Deletion index:") { summary = $0 } }
            maintain(sdk)
            XCTAssertEqual(StubURLProtocol.recorded(matching: "/sync").count, 1)
            XCTAssertTrue(summary.contains("0 not in filters"), summary)
            XCTAssertTrue(sdk.deletionStore().pendingDeletions().isEmpty)
        }
    }
}
