import HealthKit
import UIKit
import XCTest
@testable import OpenWearablesHealthSDK

final class SyncCheckpointTests: XCTestCase {
    private typealias SDK = OpenWearablesHealthSDK
    private let steps = HKQuantityType(.stepCount)
    private let heart = HKQuantityType(.heartRate)

    private func isolated(_ body: (SDK, FullExportResendTests.FakeHealthStore) -> Void) {
        withIsolatedSDK(userId: UUID().uuidString) { sdk, _ in
            let previous = sdk.trackedTypes
            let tasks = sdk.observerBackgroundTasks
            let fake = FullExportResendTests.FakeHealthStore()
            sdk.sampleQueryOverride = fake
            sdk.trackedTypes = [steps, heart]
            sdk.resetAllAnchors()
            StubURLProtocol.install { _ in .status(200) }
            defer {
                sdk.observerBackgroundTasks = tasks
                sdk.sampleQueryOverride = nil
                sdk.trackedTypes = [steps, heart]
                sdk.resetAllAnchors()
                sdk.trackedTypes = previous
            }
            body(sdk, fake)
        }
    }

    private func sample(_ type: HKQuantityType) -> HKQuantitySample {
        let unit = type == steps ? HKUnit.count() : HKUnit.count().unitDivided(by: .minute())
        let date = Date()
        return HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: 70), start: date, end: date)
    }

    private func cover(_ sdk: SDK, _ type: HKQuantityType) {
        let target = sdk.deletionTargetDay()
        let store = sdk.deletionStore()
        store.update(type.identifier, targetDay: target) { $0.frontierDay = target }
        store.flush()
    }

    private func anchor(_ value: Int) -> Data {
        try! NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: value), requiringSecureCoding: true)
    }

    func testReloadAtEachPartialAndFinalCheckpointCanReplaceTheDeletedDay() {
        for historical in [false, true] {
            isolated { sdk, _ in
                sdk.trackedTypes = [steps]
                cover(sdk, steps)
                _ = sdk.startNewSyncState(fullExport: historical, types: [steps])
                let key = steps.identifier
                let item = sample(steps)
                sdk.recordSyncedSamples(type: steps, samples: [item])
                for complete in [false, true] {
                    XCTAssertTrue(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: complete ? 0 : 1,
                                                         isComplete: complete, anchorData: anchor(1)))
                    sdk.deletionStoreCache = nil
                    let index = sdk.deletionStore().state(key, targetDay: sdk.deletionTargetDay())
                    XCTAssertEqual(index.days(containing: item.uuid), [DeletionDay.number(item.startDate)])
                }
                sdk.deletionStore().addPending(key, ids: [item.uuid])
                let done = expectation(description: "replacement")
                sdk.syncAll(fullExport: false, trigger: .resume) { done.fulfill() }
                wait(for: [done], timeout: 10)
                let data = StubURLProtocol.recorded(matching: "/sync").first?.json?["data"] as? [String: Any]
                XCTAssertEqual((data?["replaceRanges"] as? [Any])?.count, 1)
            }
        }
    }

    func testBlockedFilterKeepsPriorCursorsAndDirtySamplesAcrossTypesAndRetry() {
        for historical in [false, true] {
            isolated { sdk, _ in
                _ = sdk.startNewSyncState(fullExport: historical, types: [steps, heart])
                let store = sdk.deletionStore()
                let key = steps.identifier
                let prior = anchor(5)
                cover(sdk, steps)
                cover(sdk, heart)
                let date = Date(timeIntervalSince1970: 100)
                XCTAssertTrue(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: 1, isComplete: false,
                                                     anchorData: prior, olderThan: date))
                let item = sample(steps)
                sdk.recordSyncedSamples(type: steps, samples: [item])
                let file = store.directory.appendingPathComponent(key + ".plist")
                try! FileManager.default.removeItem(at: file)
                try! FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
                XCTAssertFalse(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: 1, isComplete: false,
                                                      anchorData: nil, olderThan: .distantPast))
                XCTAssertFalse(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: 0, isComplete: true,
                                                      anchorData: anchor(6)))
                XCTAssertNil(sdk.loadAnchor(for: steps))
                XCTAssertEqual(sdk.getResumeCursors().anchorDataCursors[key], prior)
                XCTAssertEqual(sdk.getResumeCursors().olderThanCursors[key], date)
                XCTAssertFalse(sdk.defaults.bool(forKey: sdk.fullDoneKey()))
                let other = sample(heart)
                sdk.recordSyncedSamples(type: heart, samples: [other])
                XCTAssertTrue(sdk.updateTypeProgress(typeIdentifier: heart.identifier, sentInChunk: 1,
                                                     isComplete: true, anchorData: anchor(7)))
                try! FileManager.default.removeItem(at: file)
                XCTAssertTrue(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: 1, isComplete: true,
                                                     anchorData: anchor(6)))
                let reloaded = DeletionIndexStore(directory: store.directory)
                for record in [item, other] {
                    let state = reloaded.state(record.quantityType.identifier, targetDay: sdk.deletionTargetDay())
                    XCTAssertFalse(state.days(containing: record.uuid).isEmpty)
                }
            }
        }
    }

    func testSeededCheckpointInterruptionsNeverLoseAnAcknowledgedID() {
        isolated { sdk, _ in
            cover(sdk, steps)
            cover(sdk, heart)
            _ = sdk.startNewSyncState(fullExport: true, types: [steps, heart])
            var seed: UInt64 = 11924
            var acknowledged: [String: Set<UUID>] = [:]
            for i in 1...32 {
                seed = seed &* 6364136223846793005 &+ 1
                let type = seed & 8 == 0 ? steps : heart
                let key = type.identifier
                let item = sample(type)
                let store = sdk.deletionStore()
                sdk.recordSyncedSamples(type: type, samples: [item])
                if seed & 2 != 0 { store.addPending(key, ids: [UUID()]) }
                let complete = seed & 4 == 0
                XCTAssertTrue(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: 1, isComplete: complete,
                                                     anchorData: anchor(i)))
                acknowledged[key, default: []].insert(item.uuid)
                if seed & 1 == 0 { sdk.deletionStoreCache = nil }
                let disk = DeletionIndexStore(directory: store.directory)
                XCTAssertEqual(disk.pendingDeletions(), store.pendingDeletions())
                let snapshot = disk.state(key, targetDay: sdk.deletionTargetDay())
                guard acknowledged[key]!.allSatisfy({ !snapshot.days(containing: $0).isEmpty }) else {
                    XCTFail("missing durable filter at step \(i)")
                    return
                }
            }
        }
    }

    func testUnreadableSnapshotsRecoverWithoutOverwritingEarlierCoverageOrPendingIDs() {
        isolated { sdk, _ in
            let key = steps.identifier
            let first = sample(steps)
            let second = sample(steps)
            let oldID = UUID()
            let newID = UUID()
            cover(sdk, steps)
            _ = sdk.startNewSyncState(fullExport: false, types: [steps])
            sdk.recordSyncedSamples(type: steps, samples: [first])
            let store = sdk.deletionStore()
            XCTAssertTrue(store.addPending(key, ids: [oldID]))
            XCTAssertTrue(store.flush())
            let files = [key + ".plist", "pending.json"].map { store.directory.appendingPathComponent($0) }
            for file in files {
                try! FileManager.default.moveItem(at: file, to: file.appendingPathExtension("saved"))
                try! FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            }
            sdk.deletionStoreCache = nil
            sdk.recordSyncedSamples(type: steps, samples: [second])
            XCTAssertFalse(sdk.deletionStore().addPending(key, ids: [newID]))
            XCTAssertFalse(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: 1, isComplete: true, anchorData: anchor(1)))
            XCTAssertNil(sdk.loadAnchor(for: steps))
            for file in files {
                try! FileManager.default.removeItem(at: file)
                try! FileManager.default.moveItem(at: file.appendingPathExtension("saved"), to: file)
            }
            sdk.recordSyncedSamples(type: steps, samples: [second])
            XCTAssertTrue(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: 1, isComplete: true, anchorData: anchor(1)))
            let disk = DeletionIndexStore(directory: store.directory)
            XCTAssertEqual(disk.pendingDeletions()[key], [oldID, newID])
            let state = disk.state(key, targetDay: sdk.deletionTargetDay())
            for item in [first, second] { XCTAssertFalse(state.days(containing: item.uuid).isEmpty) }
        }
    }

    func testCancellationAtFirstMaintenanceReadLeavesUploadedIDDurable() {
        for historical in [false, true] {
            isolated { sdk, fake in
                sdk.defaults.set(!historical, forKey: sdk.fullDoneKey())
                cover(sdk, steps)
                let item = sample(steps)
                fake.add([item], to: steps)
                let done = expectation(description: "cancelled once")
                var cancelled = false
                fake.onWindowRead = {
                    guard !cancelled else { return }
                    cancelled = true
                    sdk.cancelSync()
                }
                sdk.syncAll(fullExport: historical, trigger: .restore) { done.fulfill() }
                wait(for: [done], timeout: 10)
                XCTAssertTrue(cancelled)
                XCTAssertNotNil(sdk.loadAnchor(for: steps))
                XCTAssertEqual(sdk.defaults.bool(forKey: sdk.fullDoneKey()), !historical)
                sdk.deletionStoreCache = nil
                let state = sdk.deletionStore().state(steps.identifier, targetDay: sdk.deletionTargetDay())
                XCTAssertEqual(state.days(containing: item.uuid), [DeletionDay.number(item.startDate)])
            }
        }
    }

    func testSnapshotSerializationAndStaleGeneration() {
        isolated { sdk, _ in
            _ = sdk.startNewSyncState(fullExport: false, types: [steps, heart])
            let key = steps.identifier
            let store = sdk.deletionStore()
            cover(sdk, steps)
            let items = (0..<24).map { _ in sample(steps) }
            DispatchQueue.concurrentPerform(iterations: items.count) { i in
                sdk.recordSyncedSamples(type: steps, samples: [items[i]])
                XCTAssertTrue(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: 1,
                                                     isComplete: false, anchorData: nil))
                let disk = DeletionIndexStore(directory: store.directory)
                XCTAssertFalse(disk.state(key, targetDay: sdk.deletionTargetDay()).days(containing: items[i].uuid).isEmpty)
            }
            XCTAssertEqual(sdk.loadSyncState()?.totalSentCount, items.count)
            let generation = sdk.beginSyncRun()!
            let late = sample(steps)
            sdk.cancelSync()
            sdk.recordSyncedSamples(type: steps, samples: [late], generation: generation)
            XCTAssertFalse(sdk.updateTypeProgress(typeIdentifier: key, sentInChunk: 1, isComplete: true,
                                                  anchorData: anchor(9), generation: generation))
            sdk.finishSync(generation: generation)
            let epoch = sdk.currentSessionEpoch()
            let user = sdk.userKey()
            sdk.signIn(userId: UUID().uuidString, accessToken: nil, refreshToken: nil, apiKey: "test")
            XCTAssertFalse(sdk.checkpoint(user: user, types: [key], epoch: epoch) {
                XCTFail("stale publication")
                return true
            })
            let disk = DeletionIndexStore(directory: store.directory)
            let index = disk.state(key, targetDay: sdk.deletionTargetDay())
            XCTAssertTrue(items.allSatisfy { !index.days(containing: $0.uuid).isEmpty })
            XCTAssertNil(sdk.loadAnchor(for: steps))
        }
    }

    func testObserverDenialInlineExpiryQueuedExpiryCancellationAndSessionSwitch() {
        for action in ["deny", "inline", "expire", "cancel", "switch"] {
            isolated { sdk, _ in
                let owner = sdk.beginSyncRun()!
                var expire: (() -> Void)?
                var ends = 0
                sdk.observerBackgroundTasks = RefreshBackgroundTasks(begin: { handler in
                    XCTAssertTrue(sdk.isSyncInProgress)
                    expire = handler
                    if action == "inline" { handler() }
                    return action == "deny" ? .invalid : UIBackgroundTaskIdentifier(rawValue: 7)
                }, end: { _ in
                    _ = sdk.isSyncInProgress
                    ends += 1
                })
                sdk.triggerCombinedSync()
                switch action {
                case "cancel": sdk.cancelSync()
                case "switch": sdk.signIn(userId: UUID().uuidString, accessToken: nil, refreshToken: nil, apiKey: "test")
                default: expire?()
                }
                XCTAssertFalse(sdk.observerPassRequested)
                if action != "cancel" && action != "switch" { XCTAssertFalse(sdk.isSyncCancelled(generation: owner)) }
                sdk.finishSync(generation: owner)
                let next = sdk.beginSyncRun()!
                expire?()
                XCTAssertFalse(sdk.isSyncCancelled(generation: next))
                sdk.finishSync(generation: next)
                XCTAssertEqual(ends, action == "deny" ? 0 : 1)
            }
        }
    }

    func testAcquisitionRacingFinishCoversReservedPassAndEarlyExit() {
        isolated { sdk, _ in
            sdk.trackedTypes = []
            let owner = sdk.beginSyncRun()!
            let ended = expectation(description: "released after empty types")
            var released = false
            var begins = 0
            sdk.observerBackgroundTasks = RefreshBackgroundTasks(begin: { _ in
                begins += 1
                sdk.finishSync(generation: owner) {
                    released = true
                    sdk.triggerCombinedSync()
                }
                XCTAssertFalse(released)
                return UIBackgroundTaskIdentifier(rawValue: 5)
            }, end: { _ in
                XCTAssertTrue(released)
                ended.fulfill()
            })
            sdk.triggerCombinedSync()
            wait(for: [ended], timeout: 3)
            XCTAssertEqual(begins, 1)
            XCTAssertFalse(sdk.isSyncInProgress)
        }
    }

    func testExpirationWhileReservedAndDuringReadEndsOnce() {
        for reserved in [true, false] {
            isolated { sdk, fake in
                let owner = sdk.beginSyncRun()!
                let ended = expectation(description: "expired")
                var expire: (() -> Void)?
                var reads = 0
                sdk.observerBackgroundTasks = RefreshBackgroundTasks(begin: { handler in
                    expire = handler
                    return UIBackgroundTaskIdentifier(rawValue: 9)
                }, end: { _ in ended.fulfill() })
                fake.anchoredOverride = { _, _ in
                    reads += 1
                    expire?()
                    return HKQueryAnchor(fromValue: 42)
                }
                sdk.triggerCombinedSync()
                sdk.finishSync(generation: owner) {
                    if reserved { expire?() }
                }
                wait(for: [ended], timeout: 5)
                XCTAssertTrue(waitUntil { !sdk.isSyncInProgress })
                XCTAssertEqual(reads, reserved ? 0 : 1)
                let next = sdk.beginSyncRun()!
                expire?()
                XCTAssertFalse(sdk.isSyncCancelled(generation: next))
                sdk.finishSync(generation: next)
            }
        }
    }

    func testObserverHandoffAcquiresBeforeReturningAndEndsAfterRead() {
        for trigger: SyncTrigger in [.restore, .processing, .appRefresh, .start, .healthKitObserver] {
            isolated { sdk, fake in
                sdk.trackedTypes = [steps]
                var events: [String] = []
                var starts = 0
                let ended = expectation(description: "follow-up ended")
                sdk.observerBackgroundTasks = RefreshBackgroundTasks(begin: { _ in
                    starts += 1
                    events.append("begin\(starts)")
                    return UIBackgroundTaskIdentifier(rawValue: starts)
                }, end: { id in
                    events.append("end\(id.rawValue)")
                    if id.rawValue == starts { ended.fulfill() }
                })
                var reads = 0
                fake.anchoredOverride = { _, _ in
                    reads += 1
                    if reads == 2 { events.append("read") }
                    return HKQueryAnchor(fromValue: reads)
                }
                fake.onWindowRead = {
                    fake.onWindowRead = nil
                    for _ in 0..<5 { sdk.triggerCombinedSync() }
                }
                let done = expectation(description: "first pass")
                sdk.collectAllData(fullExport: false, isBackground: trigger == .processing || trigger == .appRefresh,
                                   trigger: trigger) {
                    events.append("release")
                    done.fulfill()
                }
                wait(for: [done, ended], timeout: 10)
                XCTAssertTrue(waitUntil { !sdk.isSyncInProgress })
                let expected = trigger == .healthKitObserver
                    ? ["begin1", "begin2", "end1", "release", "read", "end2"]
                    : ["begin1", "release", "read", "end1"]
                XCTAssertEqual(events, expected, "\(trigger)")
            }
        }
    }
}
