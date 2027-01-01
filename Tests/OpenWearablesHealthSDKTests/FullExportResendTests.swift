import HealthKit
import XCTest
@testable import OpenWearablesHealthSDK

/// FRO-6571: whole sync runs over an in-memory HealthKit store, counting how
/// many uploaded records the server had already acknowledged.
final class FullExportResendTests: XCTestCase {

    /// In-memory HealthKit: samples per type in insertion order (the anchored
    /// query's order); an anchor is the index of the next unread sample.
    final class FakeHealthStore: HealthSampleQuerying {
        private let lock = NSLock()
        private var samples: [String: [HKSample]] = [:]
        private var anchorValues: [Data: Int] = [:]
        var onWindowRead: (() -> Void)?
        var windowOverride: ((HKSampleType, Date, Date) -> [HKSample]?)?
        var onCrawl: (() -> Void)?
        var anchoredOverride: ((HKQueryAnchor?, Int) -> HKQueryAnchor?)?

        func add(_ new: [HKSample], to type: HKSampleType) {
            lock.lock(); defer { lock.unlock() }
            samples[type.identifier, default: []] += new
        }

        func remove(_ sample: HKSample) {
            lock.lock(); defer { lock.unlock() }
            samples[sample.sampleType.identifier]?.removeAll { $0.uuid == sample.uuid }
        }

        func index() -> [String: HKSample] {
            lock.lock(); defer { lock.unlock() }
            var out: [String: HKSample] = [:]
            for s in samples.values.joined() { out[s.uuid.uuidString] = s }
            return out
        }


        func samplesStarting(type: HKSampleType, from start: Date, to end: Date) -> [HKSample]? {
            onWindowRead?()
            if let windowOverride { return windowOverride(type, start, end) }
            lock.lock(); defer { lock.unlock() }
            return (samples[type.identifier] ?? []).filter { $0.startDate >= start && $0.startDate < end }
        }

        func newestFirst(type: HKSampleType, start: Date?, olderThan: Date?, limit: Int) -> [HKSample] {
            onCrawl?()
            lock.lock(); defer { lock.unlock() }
            let page = Array((samples[type.identifier] ?? [])
                .filter { s in start.map { s.endDate >= $0 } ?? true }
                .filter { s in olderThan.map { s.endDate < $0 } ?? true }
                .sorted { $0.endDate > $1.endDate }
                .prefix(limit))
            return page
        }

        func anchored(type: HKSampleType, start: Date?, anchor: HKQueryAnchor?, limit: Int)
            -> (samples: [HKSample], newAnchor: HKQueryAnchor?) {
            if let anchoredOverride { return ([], anchoredOverride(anchor, limit)) }
            lock.lock(); defer { lock.unlock() }
            let all = samples[type.identifier] ?? []
            var index = anchor.map(value(of:)) ?? 0
            var page: [HKSample] = []
            while index < all.count, page.count < limit {
                if start.map({ all[index].endDate >= $0 }) ?? true { page.append(all[index]) }
                index += 1
            }
            return (page, makeAnchor(index))
        }

        private func makeAnchor(_ value: Int) -> HKQueryAnchor {
            let anchor = HKQueryAnchor(fromValue: value)
            let data = try! NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
            anchorValues[data] = value
            return anchor
        }

        private func value(of anchor: HKQueryAnchor) -> Int {
            let data = try! NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
            return anchorValues[data] ?? 0
        }
    }

    private let heartRate = HKQuantityType(.heartRate)
    private let steps = HKQuantityType(.stepCount)
    private let energy = HKQuantityType(.activeEnergyBurned)
    private let distance = HKQuantityType(.distanceWalkingRunning)
    private let restingHeartRate = HKQuantityType(.restingHeartRate)
    private let bpm = HKUnit.count().unitDivided(by: .minute())

    private func samples(_ type: HKQuantityType, count: Int, every: TimeInterval, endingAt end: Date, unit: HKUnit, value: Double) -> [HKSample] {
        (0..<count).map { i in
            let at = end.addingTimeInterval(-Double(count - i) * every)
            return HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: value),
                                    start: at, end: at.addingTimeInterval(1))
        }
    }

    /// ~60k samples like a heavy Apple Watch user: weeks of heart rate (with
    /// three days of it inside the head window), plus steps and energy whose
    /// history is short enough that their crawl ends in the first round.
    private func heavyUserStore(now: Date) -> FakeHealthStore {
        let store = FakeHealthStore()
        store.add(samples(heartRate, count: 55_000, every: 60, endingAt: now,
                          unit: HKUnit.count().unitDivided(by: .minute()), value: 60), to: heartRate)
        store.add(samples(steps, count: 3_000, every: 600, endingAt: now, unit: .count(), value: 100), to: steps)
        store.add(samples(energy, count: 2_000, every: 900, endingAt: now, unit: .kilocalorie(), value: 5), to: energy)
        return store
    }

    private func uploadedIds() -> [String] {
        StubURLProtocol.recorded(matching: "/sync").flatMap { upload -> [String] in
            guard let data = upload.json?["data"] as? [String: Any] else { return [] }
            return ["records", "sleep", "workouts"].flatMap { key in
                (data[key] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            }
        }
    }

    private struct RunStats { var batches = 0; var records = 0; var alreadyAcked = 0; var repeatedInRun = 0 }

    /// One sync run. `failAfter` acknowledges that many batches, then fails the
    /// next with a transport error, like a run cut off by backgrounding.
    /// `onFirstBatch` fires while the first upload is in flight - the moment a
    /// sample written "now" lands after the round's fetches but before the
    /// round's upload completes.
    private func run(_ sdk: OpenWearablesHealthSDK, acked: inout Set<String>, failAfter: Int? = nil, onFirstBatch: (() -> Void)? = nil) -> RunStats {
        let lock = NSLock()
        var served = 0
        var firstBatchFired = false
        StubURLProtocol.install { request in
            guard request.url?.path.hasSuffix("/sync") == true else { return .status(200) }
            lock.lock(); defer { lock.unlock() }
            served += 1
            if !firstBatchFired {
                firstBatchFired = true
                onFirstBatch?()
            }
            if let failAfter, served > failAfter { return .failure(URLError(.networkConnectionLost)) }
            return .status(200)
        }
        let finished = expectation(description: "sync finishes once")
        finished.assertForOverFulfill = true
        sdk.syncAll(fullExport: false, trigger: .restore) { finished.fulfill() }
        wait(for: [finished], timeout: 120)

        let recorded = StubURLProtocol.recorded(matching: "/sync")
        let okCount = failAfter.map { min($0, recorded.count) } ?? recorded.count
        var stats = RunStats()
        let ids = uploadedIds()
        stats.batches = recorded.count
        stats.records = ids.count
        stats.alreadyAcked = ids.filter(acked.contains).count
        stats.repeatedInRun = ids.count - Set(ids).count
        // Only acknowledged batches count as delivered.
        for (index, upload) in recorded.enumerated() {
            let data = upload.json?["data"] as? [String: Any] ?? [:]
            let batch = ["records", "sleep", "workouts"].flatMap { key in
                (data[key] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            }
            if index < okCount { acked.formUnion(batch) }
        }
        return stats
    }

    private var savedChunkSizes: (Int, Int) = (0, 0)
    private var savedTypes: [HKSampleType] = []

    /// Foreground-sized rounds whatever state the test host is in.
    private func install(_ store: FakeHealthStore, on sdk: OpenWearablesHealthSDK, types: [HKSampleType]? = nil) {
        savedChunkSizes = (sdk.recordsPerChunk, sdk.backgroundChunkSize)
        savedTypes = sdk.trackedTypes
        sdk.recordsPerChunk = 2000
        sdk.backgroundChunkSize = 2000
        sdk.trackedTypes = types ?? [heartRate, steps, energy]
        sdk.sampleQueryOverride = store
        // A freshly connected account: no anchors, initial export not done.
        sdk.resetAllAnchors()
        sdk.clearSyncSession()
        XCTAssertFalse(sdk.defaults.bool(forKey: sdk.fullDoneKey()))
    }

    private func uninstall(_ sdk: OpenWearablesHealthSDK) {
        sdk.sampleQueryOverride = nil
        sdk.trackedTypes = savedTypes
        (sdk.recordsPerChunk, sdk.backgroundChunkSize) = savedChunkSizes
    }

    private func describe(_ label: String, _ s: RunStats) {
        print("FRO6571 \(label): \(s.batches) batches, \(s.records) records, \(s.alreadyAcked) already acknowledged, \(s.repeatedInRun) repeated within the run")
    }

    func testBlockedPendingFilePausesEmptyExportUntilHeadAnchorCanBeSaved() {
        withIsolatedSDK { sdk, _ in
            let store = FakeHealthStore()
            install(store, on: sdk, types: [steps])
            defer { uninstall(sdk) }
            let index = sdk.deletionStore()
            let blocked = index.directory.appendingPathComponent("pending.json")
            XCTAssertNotNil(try? FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true))
            XCTAssertFalse(index.addPending(steps.identifier, ids: [UUID()]))
            var acked = Set<String>()
            _ = run(sdk, acked: &acked)
            XCTAssertFalse(sdk.defaults.bool(forKey: sdk.fullDoneKey()))
            XCTAssertTrue(sdk.shouldSyncType(steps.identifier))
            XCTAssertNil(sdk.loadAnchor(for: steps))
            XCTAssertFalse(sdk.isSyncingVisible)

            XCTAssertNotNil(try? FileManager.default.removeItem(at: blocked))
            _ = run(sdk, acked: &acked)
            XCTAssertTrue(sdk.defaults.bool(forKey: sdk.fullDoneKey()))
            XCTAssertNotNil(sdk.loadAnchor(for: steps))
            XCTAssertEqual(index.unsavedPendingCount(), 0)
        }
    }

    func testCaptureOverrideStartsAtResumedHeadThenIncrementalUsesCapturedAnchor() {
        withIsolatedSDK { sdk, _ in
            let store = FakeHealthStore()
            install(store, on: sdk, types: [steps])
            defer { uninstall(sdk) }
            _ = sdk.startNewSyncState(fullExport: true, types: [steps])
            let prior = HKQueryAnchor(fromValue: 7)
            let captured = HKQueryAnchor(fromValue: 8)
            let data = try? NSKeyedArchiver.archivedData(withRootObject: prior, requiringSecureCoding: true)
            sdk.updateTypeProgress(typeIdentifier: steps.identifier, sentInChunk: 1,
                                   isComplete: false, anchorData: data, olderThan: .distantPast)
            var limits: [Int] = []
            store.anchoredOverride = { anchor, limit in
                limits.append(limit)
                XCTAssertEqual(anchor, limits.count < 3 ? prior : captured)
                // No usable head anchor forces fallback capture on the first run.
                return limits.count == 1 ? nil : captured
            }
            var acked = Set<String>()
            _ = run(sdk, acked: &acked)
            XCTAssertEqual(sdk.loadAnchor(for: steps), captured)
            _ = run(sdk, acked: &acked)
            XCTAssertEqual(limits, [1000, 10000, 2000])
        }
    }

    func testCoveredDeletionResendsDayUsingOnlyOverriddenQueries() {
        withIsolatedSDK { sdk, _ in
            let store = FakeHealthStore()
            install(store, on: sdk, types: [steps])
            defer { uninstall(sdk) }
            let index = sdk.deletionStore()
            let deleted = UUID()
            let today = DeletionDay.number(Date())
            let target = sdk.deletionTargetDay()
            index.update(steps.identifier, targetDay: target) { state in
                state.frontierDay = target
                state.replaceDay(today, ids: [deleted], today: today)
            }
            XCTAssertTrue(index.addPending(steps.identifier, ids: [deleted]))
            let changes = expectation(description: "maintenance checks changes from the drained anchor")
            store.anchoredOverride = { anchor, limit in
                if limit == .max {
                    XCTAssertNotNil(anchor)
                    changes.fulfill()
                }
                return HKQueryAnchor(fromValue: 1)
            }
            var acked = Set<String>()
            XCTAssertEqual(run(sdk, acked: &acked).batches, 1)
            wait(for: [changes], timeout: 1)
            let payload = StubURLProtocol.recorded(matching: "/sync").first?.json?["data"] as? [String: Any]
            let ranges = payload?["replaceRanges"] as? [[String: String]]
            XCTAssertEqual(ranges?.first?["type"], steps.identifier)
            XCTAssertTrue(index.pendingDeletions().isEmpty)
        }
    }

    func testDeletionDuringFirstUploadHasNoDayToResendAfterInitialBuild() {
        withIsolatedSDK { sdk, _ in
            let store = FakeHealthStore()
            let sample = samples(steps, count: 1, every: 1, endingAt: Date().addingTimeInterval(-72 * 3600),
                                 unit: .count(), value: 1)[0]
            store.add([sample], to: steps)
            install(store, on: sdk, types: [steps])
            defer { uninstall(sdk) }
            let index = sdk.deletionStore()
            let id = steps.identifier
            var acked = Set<String>()
            _ = run(sdk, acked: &acked, onFirstBatch: {
                store.remove(sample)
                XCTAssertTrue(index.addPending(id, ids: [sample.uuid]))
            })
            XCTAssertTrue(acked.contains(sample.uuid.uuidString))
            let built = DeletionIndexStore(directory: index.directory)
            let state = built.state(id, targetDay: sdk.deletionTargetDay())
            XCTAssertTrue(state.isReady)
            XCTAssertTrue(state.days(containing: sample.uuid).isEmpty)
            XCTAssertEqual(built.pendingDeletions()[id], [sample.uuid])
            // The next pass drops an unmatched UUID once the filters are ready.
            XCTAssertEqual(run(sdk, acked: &acked).batches, 0)
            XCTAssertTrue(index.pendingDeletions().isEmpty)
            XCTAssertTrue(StubURLProtocol.requests(matching: "/logs").isEmpty)
        }
    }

    /// The export is interrupted, then the device keeps recording for days
    /// before the next open: every type's history crawl finishes within a few
    /// rounds while its head stream still has days of arrivals to drain.
    func testBacklogAfterTimeOfflineDoesNotResendFinishedCrawl() {
        withIsolatedSDK { sdk, _ in
            let now = Date()
            let store = heavyUserStore(now: now)
            install(store, on: sdk)
            defer { uninstall(sdk) }

            var acked = Set<String>()
            describe("backlog interrupted", run(sdk, acked: &acked, failAfter: 5))
            store.add(samples(heartRate, count: 20_000, every: 15, endingAt: now.addingTimeInterval(300_000),
                              unit: HKUnit.count().unitDivided(by: .minute()), value: 62), to: heartRate)
            store.add(samples(steps, count: 3_000, every: 100, endingAt: now.addingTimeInterval(300_000),
                              unit: .count(), value: 80), to: steps)
            store.add(samples(energy, count: 3_000, every: 100, endingAt: now.addingTimeInterval(300_000),
                              unit: .kilocalorie(), value: 4), to: energy)
            let resumed = run(sdk, acked: &acked)
            describe("backlog resumed", resumed)
            var seen = Set<String>(), buckets: [String: Int] = [:]
            let byId = store.index()
            for id in uploadedIds() where !seen.insert(id).inserted {
                guard let s = byId[id] else { continue }
                let age = now.timeIntervalSince(s.endDate) / 3600
                let bucket = age < 0 ? "arrival" : age < 48 ? "<48h" : "older"
                buckets["\(s.sampleType.identifier.replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")) \(bucket)", default: 0] += 1
            }
            print("FRO6571 backlog repeats by type: \(buckets.sorted { $0.key < $1.key })")
            let total = 86_000
            print("FRO6571 backlog delivered \(acked.count)/\(total) unique samples")

            XCTAssertEqual(acked.count, total)
            XCTAssertLessThan(Double(resumed.alreadyAcked + resumed.repeatedInRun), Double(total) * 0.1)
        }
    }

    func testHeavyUserFullExportResendsAlmostNothing() {
        withIsolatedSDK { sdk, _ in
            let now = Date()
            let store = heavyUserStore(now: now)
            install(store, on: sdk)
            defer { uninstall(sdk) }

            var acked = Set<String>()
            let interrupted = run(sdk, acked: &acked, failAfter: 5)
            let resumed = run(sdk, acked: &acked)
            let total = 60_000
            describe("interrupted", interrupted)
            describe("resumed", resumed)
            print("FRO6571 delivered \(acked.count)/\(total) unique samples")

            XCTAssertEqual(acked.count, total, "every sample delivered once the export finishes")
            XCTAssertLessThan(Double(resumed.alreadyAcked), Double(total) * 0.05,
                              "a resumed export re-sends at most a sliver of what was acknowledged")
            XCTAssertTrue(sdk.defaults.bool(forKey: sdk.fullDoneKey()))

            // The next open after the export finished only sends new samples.
            store.add(samples(heartRate, count: 50, every: 1, endingAt: Date().addingTimeInterval(60),
                              unit: HKUnit.count().unitDivided(by: .minute()), value: 61), to: heartRate)
            let nextOpen = run(sdk, acked: &acked)
            describe("next open", nextOpen)
            XCTAssertEqual(nextOpen.records, 50)
            XCTAssertEqual(nextOpen.alreadyAcked, 0)
        }
    }

    /// A sample that lands in HealthKit after a type's final head-stream drain
    /// but before its completion is persisted must still reach the server. The
    /// old completion path walked an anchored query to "now" and persisted the
    /// walked position without uploading what it walked past, so a reading
    /// inserted in that window was never fetched again - the anchor already
    /// covered it (FRO-6571).
    func testArrivalDuringFinalUploadStillReachesServer() {
        withIsolatedSDK { sdk, _ in
            let now = Date()
            let store = FakeHealthStore()
            // Type B: big enough to keep backfilling for many rounds after A finishes.
            store.add(samples(heartRate, count: 40_000, every: 60, endingAt: now, unit: bpm, value: 60), to: heartRate)
            // Type A: tiny, and older than the 48 h head window, so its round-1
            // head stream drains empty and its crawl finishes in the first round.
            store.add(samples(steps, count: 100, every: 600, endingAt: now.addingTimeInterval(-72 * 3600), unit: .count(), value: 100), to: steps)
            install(store, on: sdk, types: [heartRate, steps])
            defer { uninstall(sdk) }

            // The arrival: one new steps sample written while A's final upload
            // is in flight - after its head stream drained, before completion
            // is persisted.
            let arrival = samples(steps, count: 1, every: 1, endingAt: now.addingTimeInterval(5), unit: .count(), value: 42)
            let arrivalId = arrival[0].uuid.uuidString
            let stepsType = steps
            var acked = Set<String>()
            let stats = run(sdk, acked: &acked, onFirstBatch: { store.add(arrival, to: stepsType) })
            describe("arrival during final upload", stats)

            XCTAssertTrue(sdk.defaults.bool(forKey: sdk.fullDoneKey()), "the export finishes")
            let ids = uploadedIds()
            XCTAssertEqual(ids.filter { $0 == arrivalId }.count, 1,
                           "the arrival is uploaded exactly once, not skipped by anchor capture")
            XCTAssertEqual(acked.count, 40_101, "every sample delivered once the export finishes")
        }
    }

    /// The state after a sign-in on a heavy account: no anchors, initial export
    /// not done, months of heart rate. The export then runs across many short
    /// opens (foreground opens cut off after 25 batches, background launches
    /// after 3) while the watch keeps recording between them. Every open must
    /// make progress, the export must finish, and what was already
    /// acknowledged must not go out again.
    func testPostSignInExportConvergesAcrossManyOpens() {
        withIsolatedSDK { sdk, _ in
            let now = Date()
            let store = FakeHealthStore()
            store.add(samples(heartRate, count: 150_000, every: 60, endingAt: now, unit: bpm, value: 60), to: heartRate)
            store.add(samples(steps, count: 6_000, every: 600, endingAt: now, unit: .count(), value: 100), to: steps)
            store.add(samples(energy, count: 6_000, every: 600, endingAt: now, unit: .kilocalorie(), value: 5), to: energy)
            store.add(samples(distance, count: 6_000, every: 600, endingAt: now, unit: .meter(), value: 70), to: distance)
            store.add(samples(restingHeartRate, count: 100, every: 86_400, endingAt: now, unit: bpm, value: 55), to: restingHeartRate)
            install(store, on: sdk, types: [heartRate, steps, energy, distance, restingHeartRate])
            defer { uninstall(sdk) }

            var total = 168_100
            var acked = Set<String>()
            var opens: [RunStats] = []
            var clock = now
            for open in 1...60 {
                clock = clock.addingTimeInterval(3600)
                store.add(samples(heartRate, count: 60, every: 60, endingAt: clock, unit: bpm, value: 61), to: heartRate)
                for type in [steps, energy, distance] {
                    store.add(samples(type, count: 60, every: 60, endingAt: clock,
                                      unit: type == distance ? .meter() : type == energy ? .kilocalorie() : .count(),
                                      value: 1), to: type)
                }
                total += 240
                let foreground = open % 3 != 0
                let stats = run(sdk, acked: &acked, failAfter: foreground ? 25 : 3)
                opens.append(stats)
                describe("open \(open) \(foreground ? "foreground" : "background")", stats)
                // Past the first open's 48 h head/crawl overlap, a run sends
                // each sample at most once.
                if open > 1 { XCTAssertEqual(stats.repeatedInRun, 0, "open \(open) re-sent samples within the run") }
                if sdk.defaults.bool(forKey: sdk.fullDoneKey()) { break }
            }
            let sent = opens.reduce(0) { $0 + $1.records }
            let resent = opens.reduce(0) { $0 + $1.alreadyAcked + $1.repeatedInRun }
            print("FRO6571 post-signIn: \(opens.count) opens, \(opens.reduce(0) { $0 + $1.batches }) batches, \(sent) records sent, \(resent) re-sent (\(resent * 100 / max(sent, 1))%), \(acked.count)/\(total) delivered, export done: \(sdk.defaults.bool(forKey: sdk.fullDoneKey()))")

            XCTAssertTrue(sdk.defaults.bool(forKey: sdk.fullDoneKey()), "the post-sign-in export finishes")
            XCTAssertEqual(acked.count, total, "every sample delivered")
            XCTAssertLessThan(Double(resent), Double(sent) * 0.05, "almost nothing is sent twice")

            store.add(samples(heartRate, count: 60, every: 60, endingAt: clock.addingTimeInterval(3600), unit: bpm, value: 62), to: heartRate)
            let nextOpen = run(sdk, acked: &acked)
            describe("open after the export", nextOpen)
            XCTAssertEqual(nextOpen.records, 60)
            XCTAssertEqual(nextOpen.alreadyAcked, 0)
        }
    }
}
