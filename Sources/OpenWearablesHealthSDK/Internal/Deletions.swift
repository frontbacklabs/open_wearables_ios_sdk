import Foundation
import HealthKit

extension OpenWearablesHealthSDK {

    // MARK: - Day replacement on deletion
    //
    // HealthKit reports a deletion with the sample id only. Each quantity type keeps a Bloom filter of its
    // sample ids per UTC day for a year, so a deleted id leads back to its day. That day is read again and
    // sent whole with `data.replaceRanges`, and the backend replaces what it holds in the range.

    internal static let deletionIndexRetentionDays = 365
    internal static let deletionIndexWindowDays = 7
    /// Above this many pending deletions of a type, check all days without individual Bloom lookups.
    internal static let deletionMatchLimit = 2000

    /// Food and water stay out: their items keep their own ids on the server and are removed by id.
    internal static func replacesDaysOnDeletion(_ type: HKSampleType) -> Bool {
        type is HKQuantityType && !type.identifier.hasPrefix("HKQuantityTypeIdentifierDietary")
    }

    internal func deletionStore() -> DeletionIndexStore {
        let directory = stateBaseDirectory()
            .appendingPathComponent("health_deletion_index", isDirectory: true)
            .appendingPathComponent(userKey(), isDirectory: true)
        deletionStoreLock.lock(); defer { deletionStoreLock.unlock() }
        if let store = deletionStoreCache, store.directory == directory { return store }
        let store = DeletionIndexStore(directory: directory)
        deletionStoreCache = store
        return store
    }

    /// Types whose last anchored query in this process succeeded, so every deletion up to it was reported.
    /// Held in memory only: after a restart a type counts as unknown until its next good query.
    internal func setDeletionQuerySucceeded(_ type: HKSampleType, _ succeeded: Bool) {
        deletionStoreLock.lock(); defer { deletionStoreLock.unlock() }
        if succeeded { deletionQuerySucceededTypes.insert(type.identifier) } else { deletionQuerySucceededTypes.remove(type.identifier) }
    }

    internal func deletionQuerySucceeded(_ type: HKSampleType) -> Bool {
        deletionStoreLock.lock(); defer { deletionStoreLock.unlock() }
        return deletionQuerySucceededTypes.contains(type.identifier)
    }

    internal func clearDeletionIndex() {
        deletionStore().clear()
        deletionStoreLock.lock(); defer { deletionStoreLock.unlock() }
        deletionStoreCache = nil
        deletionQuerySucceededTypes.removeAll()
    }

    internal func deletionTargetDay(now: Date = Date()) -> Int {
        let yearBack = DeletionDay.number(now) - OpenWearablesHealthSDK.deletionIndexRetentionDays
        guard let start = syncStartDate() else { return yearBack }
        return max(yearBack, DeletionDay.number(start))
    }

    /// A deletion that can't be written stays in memory until a later write succeeds; the sync goes on.
    internal func enqueueDeletions(type: HKSampleType, objects: [HKDeletedObject]?, store: DeletionIndexStore? = nil) {
        guard OpenWearablesHealthSDK.replacesDaysOnDeletion(type), let objects = objects, !objects.isEmpty else { return }
        if !(store ?? deletionStore()).addPending(type.identifier, ids: objects.map(\.uuid)) {
            logDiagnostic("\(shortTypeName(type.identifier)): could not save \(objects.count) deletions, kept in memory")
        }
    }

    internal func recordSyncedSamples(type: HKSampleType, samples: [HKSample], generation: Int? = nil) {
        guard OpenWearablesHealthSDK.replacesDaysOnDeletion(type), !samples.isEmpty else { return }
        let store = deletionStore()
        if let generation, isSyncCancelled(generation: generation) { return }
        let target = deletionTargetDay()
        guard store.state(type.identifier, targetDay: target).frontierDay != nil else { return }
        let today = DeletionDay.number(Date())
        store.update(type.identifier, targetDay: target) { state in
            guard state.frontierDay != nil else { return }
            for sample in samples {
                state.insert(sample.uuid, day: DeletionDay.number(sample.startDate), today: today)
            }
        }
    }

    // MARK: - Maintenance after a sync

    internal final class MaintenanceRun {
        let store: DeletionIndexStore
        let types: [HKSampleType]
        let endpoint: URL
        let generation: Int
        let trigger: SyncTrigger
        let deadline: Date
        let startedAt = Date()
        var windowsBuilt = 0
        var samplesIndexed = 0
        var daysChecked = 0
        var daysResent = 0
        var deletionsResolved = 0
        var deletionsUnresolved = 0
        var notFoundByType: [String: Int] = [:]
        var daysRebuilt = 0

        init(
            store: DeletionIndexStore, types: [HKSampleType], endpoint: URL, generation: Int, trigger: SyncTrigger,
            deadline: Date
        ) {
            self.store = store
            self.types = types
            self.endpoint = endpoint
            self.generation = generation
            self.trigger = trigger
            self.deadline = deadline
        }
    }

    private func maintenanceBudget() -> TimeInterval {
        guard let remaining = backgroundTimeRemainingIfInBackground() else { return 20 }
        return min(remaining - 10, 15)
    }

    /// Inner loops must be interruptible without a synchronous UIKit hop per ID.
    private func canContinueMaintenance(_ run: MaintenanceRun) -> Bool {
        Date() < run.deadline && !observerPassRequested && !isSyncCancelled(generation: run.generation)
    }

    private func hasMaintenanceTime(_ run: MaintenanceRun) -> Bool {
        guard canContinueMaintenance(run) else { return false }
        if let remaining = backgroundTimeRemainingIfInBackground(), remaining < 10 { return false }
        return true
    }

    /// Runs inside the sync slot: sends days with pending deletions, builds filters back in time, then
    /// rebuilds days that outgrew their filter. Stops when its time budget runs out; the next sync continues.
    internal func runDeletionMaintenance(
        types: [HKSampleType], endpoint: URL, generation: Int, trigger: SyncTrigger,
        completion: @escaping () -> Void
    ) {
        let indexed = types.filter { OpenWearablesHealthSDK.replacesDaysOnDeletion($0) }
        let budget = maintenanceBudget()
        guard !indexed.isEmpty, budget > 0 else {
            deletionStore().flush()
            completion()
            return
        }
        let run = MaintenanceRun(
            store: deletionStore(), types: indexed, endpoint: endpoint, generation: generation, trigger: trigger,
            deadline: Date().addingTimeInterval(budget)
        )
        resolvePendingDeletions(run) { [weak self] in
            self?.buildDeletionIndex(run, typeIndex: 0) { [weak self] in
                self?.rebuildOverfullDays(run) { [weak self] in
                    self?.finishMaintenance(run)
                    completion()
                }
            }
        }
    }

    private func finishMaintenance(_ run: MaintenanceRun) {
        let store = run.store
        guard !isSyncCancelled(generation: run.generation) else { return }
        store.flush()
        guard canContinueMaintenance(run) else {
            sendDeletionsNotFoundLog(run.notFoundByType)
            return
        }
        let target = deletionTargetDay()
        let states = run.types.map { store.state($0.identifier, targetDay: target) }
        let ready = states.filter(\.isReady).count
        let kb = states.reduce(0) { $0 + $1.byteCount } / 1024
        let fileKB = store.filesByteCount() / 1024
        let pending = store.pendingDeletions().values.reduce(0) { $0 + $1.count }
        let unsaved = store.unsavedPendingCount()
        let ms = Int(Date().timeIntervalSince(run.startedAt) * 1000)
        logDiagnostic(
            "Deletion index: \(ready)/\(run.types.count) types ready, \(kb) KB (\(fileKB) KB in files), built \(run.windowsBuilt) windows " +
            "(\(run.samplesIndexed) samples), checked \(run.daysChecked) days, resent \(run.daysResent), " +
            "\(run.deletionsResolved) deletions resolved, " +
            "\(run.deletionsUnresolved) not in filters, \(run.daysRebuilt) days rebuilt, \(pending) pending" +
            (unsaved > 0 ? " (\(unsaved) not saved)" : "") + ", \(ms) ms"
        )
        sendDeletionsNotFoundLog(run.notFoundByType)
    }

    // MARK: Pending deletions

    private func resolvePendingDeletions(_ run: MaintenanceRun, completion: @escaping () -> Void) {
        guard hasMaintenanceTime(run) else { completion(); return }
        let pending = run.store.pendingDeletions()
        let types = run.types.filter { pending[$0.identifier] != nil }
        resolveDeletions(run, types: types, index: 0, completion: completion)
    }

    private func resolveDeletions(_ run: MaintenanceRun, types: [HKSampleType], index: Int, completion: @escaping () -> Void) {
        guard index < types.count, hasMaintenanceTime(run) else { completion(); return }
        let type = types[index]
        let next = { [weak self] in
            guard let self = self else { completion(); return }
            self.resolveDeletions(run, types: types, index: index + 1, completion: completion)
        }
        guard let days = daysToCheck(run, type: type) else { next(); return }
        checkDays(run, type: type, days: days, index: 0, next: next)
    }

    private struct DayMatch {
        let day: Int
        let ids: Set<UUID>
    }

    /// Plan once against the original filters. Above the match limit, visit
    /// all days using count-based settlement without a UUID × day scan.
    private func daysToCheck(_ run: MaintenanceRun, type: HKSampleType) -> [DayMatch]? {
        let store = run.store
        let target = deletionTargetDay()
        guard let batch = store.pendingBatch(type.identifier) else { return nil }
        let state = store.state(type.identifier, targetDay: target)
        let progress = state.progress(for: batch.ids, key: batch.key)
        let exhaustive = batch.ids.count <= Self.deletionMatchLimit
        var matches: [DayMatch] = []
        let days = Set(state.days.keys).union((state.retired ?? [:]).keys)
        for day in days.subtracting(progress.checkedDays) {
            guard canContinueMaintenance(run) else { return nil }
            var ids = Set<UUID>()
            if exhaustive {
                let current = state.days[day]
                let retired = state.retired?[day]
                for (index, id) in batch.ids.enumerated() {
                    if index.isMultiple(of: 64), !canContinueMaintenance(run) { return nil }
                    if current?.mightContain(id) == true || retired?.mightContain(id) == true {
                        ids.insert(id)
                    }
                }
                if ids.isEmpty { continue }
            }
            matches.append(DayMatch(day: day, ids: ids))
        }
        guard canContinueMaintenance(run) else { return nil }
        store.update(type.identifier, targetDay: target) { $0.progress = progress }
        return matches.sorted { ($0.ids.count, $0.day) > ($1.ids.count, $1.day) }
    }

    private func settleDeletions(_ run: MaintenanceRun, type: HKSampleType, days: [DayMatch]) {
        let store = run.store
        let target = deletionTargetDay()
        let state = store.state(type.identifier, targetDay: target)
        guard let progress = state.progress, let batch = store.pendingBatch(type.identifier),
              progress.pendingKey == batch.key else { return }
        let count = batch.ids.count
        let bulk = count > Self.deletionMatchLimit
        let fullyAccounted = progress.accounted == count
        guard (bulk && fullyAccounted) ||
                (state.isReady && days.allSatisfy({ progress.checkedDays.contains($0.day) })) else { return }

        // Flush the replacement and its evidence together. If the process dies
        // before pending.json is cleared, restart still knows which IDs matched.
        store.flush()
        guard canContinueMaintenance(run), store.settlePending(type.identifier, key: batch.key) else { return }
        store.update(type.identifier, targetDay: target) { $0.progress = nil }
        // Old progress files only have a count for exact days. Never add it
        // to the matching IDs, which could double-count the same replacement.
        let covered = max(progress.accounted, progress.replacedIDs?.count ?? 0)
        let unmatched = bulk ? 0 : max(0, count - covered)
        run.deletionsResolved += count - unmatched
        if unmatched > 0 {
            run.deletionsUnresolved += unmatched
            run.notFoundByType[type.identifier, default: 0] += unmatched
            logDiagnostic("\(shortTypeName(type.identifier)): \(unmatched) deletions not in the day filters, ignored")
        }
    }

    /// Only clean reads and successful replacements count as checked. Failed
    /// reads and failed uploads stay eligible on the next maintenance pass.
    private func checkDays(_ run: MaintenanceRun, type: HKSampleType, days: [DayMatch], index: Int, next: @escaping () -> Void) {
        guard hasMaintenanceTime(run) else { next(); return }
        guard index < days.count else {
            settleDeletions(run, type: type, days: days)
            next()
            return
        }
        let match = days[index]
        let day = match.day
        let store = run.store
        let typeId = type.identifier
        let checkNext = { [weak self] in
            guard let self = self else { next(); return }
            self.checkDays(run, type: type, days: days, index: index + 1, next: next)
        }

        readSamples(type: type, from: DeletionDay.start(day), to: DeletionDay.start(day + 1)) { [weak self] samples in
            guard let self = self else { next(); return }
            guard self.hasMaintenanceTime(run) else { next(); return }
            guard let samples else { checkNext(); return }
            self.changesSinceSync(type: type) { [weak self] changes in
                guard let self = self else { next(); return }
                guard self.hasMaintenanceTime(run) else { next(); return }
                if let deleted = changes?.deleted, !deleted.isEmpty {
                    store.addPending(typeId, ids: deleted)
                    next()
                    return
                }
                let target = self.deletionTargetDay()
                let ids = samples.map(\.uuid)
                let check = store.state(typeId, targetDay: target).check(day: day, present: ids, addedSinceSync: changes?.added)
                run.daysChecked += 1
                if check == .clean {
                    store.update(typeId, targetDay: target) { $0.progress?.checkedDays.insert(day) }
                    checkNext()
                    return
                }
                self.resendDay(run, type: type, day: day, samples: samples, check: check) { [weak self] ok in
                    guard let self = self else { next(); return }
                    guard !self.isSyncCancelled(generation: run.generation) else { next(); return }
                    guard ok else { checkNext(); return }
                    let today = DeletionDay.number(Date())
                    store.update(typeId, targetDay: self.deletionTargetDay()) { state in
                        state.replaceDay(day, ids: ids, today: today)
                        state.progress?.checkedDays.insert(day)
                        if !match.ids.isEmpty {
                            if state.progress?.replacedIDs == nil { state.progress?.replacedIDs = [] }
                            state.progress?.replacedIDs?.formUnion(match.ids)
                        }
                        if case .missing(let count) = check { state.progress?.accounted += count }
                    }
                    store.flush()
                    run.daysResent += 1
                    let accounted = store.state(typeId, targetDay: target).progress?.accounted ?? 0
                    if accounted > Self.deletionMatchLimit, accounted == store.pendingBatch(typeId)?.ids.count {
                        self.settleDeletions(run, type: type, days: days)
                        next()
                        return
                    }
                    checkNext()
                }
            }
        }
    }

    private func resendDay(
        _ run: MaintenanceRun, type: HKSampleType, day: Int, samples: [HKSample], check: DayCheck,
        completion: @escaping (Bool) -> Void
    ) {
        guard let credential = authCredential else { completion(false); return }
        let dayStart = DeletionDay.start(day)
        let rangeStart = max(dayStart, syncStartDate() ?? dayStart)
        let rangeEnd = DeletionDay.start(day + 1)
        let sent = samples.filter { $0.startDate >= rangeStart }

        var payload = buildCombinedPayload(samples: sent)
        var data = payload["data"] as? [String: Any] ?? [:]
        data["replaceRanges"] = [OpenWearablesHealthSDK.replaceRange(type: type, start: rangeStart, end: rangeEnd)]
        payload["data"] = data
        let context = SyncRequestContext(inBackground: backgroundTimeRemainingIfInBackground() != nil, trigger: run.trigger)
        let missing: String
        if case .missing(let count) = check { missing = "\(count) missing" } else { missing = "missing unknown" }
        logDiagnostic("  \(shortTypeName(type.identifier)): resending \(sent.count) samples of day \(OpenWearablesHealthSDK.dayLabel(day)), \(missing)")

        uploadCombinedPayload(
            payload: payload, endpoint: run.endpoint, credential: credential,
            generation: run.generation, syncContext: context, completion: completion
        )
    }

    internal static func replaceRange(type: HKSampleType, start: Date, end: Date) -> [String: String] {
        let formatter = ISO8601DateFormatter()
        return ["type": type.identifier, "start": formatter.string(from: start), "end": formatter.string(from: end)]
    }

    private static func dayLabel(_ day: Int) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        return formatter.string(from: DeletionDay.start(day))
    }

    // MARK: Build

    private func buildDeletionIndex(_ run: MaintenanceRun, typeIndex: Int, completion: @escaping () -> Void) {
        guard typeIndex < run.types.count else { completion(); return }
        guard hasMaintenanceTime(run) else { completion(); return }
        let type = run.types[typeIndex]
        let target = deletionTargetDay()
        let today = DeletionDay.number(Date())
        let store = run.store
        let state = store.state(type.identifier, targetDay: target)
        if state.isReady {
            buildDeletionIndex(run, typeIndex: typeIndex + 1, completion: completion)
            return
        }

        let endDay = state.frontierDay ?? today + 2
        let startDay = max(target, endDay - OpenWearablesHealthSDK.deletionIndexWindowDays)
        readSamples(type: type, from: DeletionDay.start(startDay), to: DeletionDay.start(endDay)) { [weak self] samples in
            guard let self = self else { completion(); return }
            guard self.hasMaintenanceTime(run) else { completion(); return }
            guard let samples else {
                // Keep this window open for retry. Other types can still make progress.
                self.buildDeletionIndex(run, typeIndex: typeIndex + 1, completion: completion)
                return
            }
            var byDay: [Int: [UUID]] = [:]
            for (index, sample) in samples.enumerated() {
                if index.isMultiple(of: 256), !self.canContinueMaintenance(run) { completion(); return }
                byDay[DeletionDay.number(sample.startDate), default: []].append(sample.uuid)
            }
            store.update(type.identifier, targetDay: target) { state in
                for (day, ids) in byDay { state.replaceDay(day, ids: ids, today: today) }
                state.frontierDay = startDay
            }
            run.windowsBuilt += 1
            run.samplesIndexed += samples.count
            self.buildDeletionIndex(run, typeIndex: typeIndex, completion: completion)
        }
    }

    // MARK: Overfull days

    /// A day a pending deletion still maps to is left as it is: rebuilt from HealthKit it would lose that id.
    /// Old filters of rebuilt days go once a type has no pending deletion: the sync before this run reported
    /// every deletion since their rebuild.
    internal func rebuildOverfullDays(_ run: MaintenanceRun, completion: @escaping () -> Void) {
        guard hasMaintenanceTime(run) else { completion(); return }
        let store = run.store
        let target = deletionTargetDay()
        let pending = store.pendingDeletions()
        var overfull: [(HKSampleType, Int)] = []
        for type in run.types {
            guard canContinueMaintenance(run) else { completion(); return }
            let ids = pending[type.identifier] ?? []
            guard ids.count <= Self.deletionMatchLimit else { continue }
            let state = releaseRetiredIfReported(type, store: store, targetDay: target, hasPending: !ids.isEmpty)
            dayLoop: for (day, filter) in state.days {
                guard canContinueMaintenance(run) else { completion(); return }
                guard filter.isOverfull, state.retired?[day] == nil else { continue }
                for (index, id) in ids.enumerated() {
                    if index.isMultiple(of: 64), !canContinueMaintenance(run) { completion(); return }
                    if filter.mightContain(id) { continue dayLoop }
                }
                // Only a complete negative scan permits replacing this filter.
                overfull.append((type, day))
            }
        }
        rebuildDays(run, days: overfull, index: 0, completion: completion)
    }

    /// Drops the filters kept from before a rebuild once a query after it has reported every deletion.
    internal func releaseRetiredIfReported(_ type: HKSampleType, store: DeletionIndexStore, targetDay: Int, hasPending: Bool) -> DeletionIndexState {
        var state = store.state(type.identifier, targetDay: targetDay)
        if !hasPending, state.retired != nil, deletionQuerySucceeded(type) {
            store.update(type.identifier, targetDay: targetDay) { $0.retired = nil }
            state.retired = nil
        }
        return state
    }

    internal func storeRebuiltDay(_ type: HKSampleType, day: Int, ids: [UUID], store: DeletionIndexStore) {
        let today = DeletionDay.number(Date())
        store.update(type.identifier, targetDay: deletionTargetDay()) { state in
            state.rebuildDay(day, ids: ids, today: today)
        }
        setDeletionQuerySucceeded(type, false)
    }

    private func rebuildDays(_ run: MaintenanceRun, days: [(HKSampleType, Int)], index: Int, completion: @escaping () -> Void) {
        guard index < days.count, hasMaintenanceTime(run) else { completion(); return }
        let (type, day) = days[index]
        readSamples(type: type, from: DeletionDay.start(day), to: DeletionDay.start(day + 1)) { [weak self] samples in
            guard let self = self else { completion(); return }
            guard self.hasMaintenanceTime(run) else { completion(); return }
            if let samples {
                self.storeRebuiltDay(type, day: day, ids: samples.map(\.uuid), store: run.store)
                run.daysRebuilt += 1
            }
            self.rebuildDays(run, days: days, index: index + 1, completion: completion)
        }
    }

    // MARK: HealthKit

    /// Samples whose start falls in `[start, end)`, or nil when HealthKit could not be read.
    private func readSamples(type: HKSampleType, from start: Date, to end: Date, completion: @escaping ([HKSample]?) -> Void) {
        if let fake = sampleQueryOverride {
            syncContinuationQueue.async {
                completion(fake.samplesStarting(type: type, from: start, to: end))
            }
            return
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) {
            [weak self] _, samples, error in
            if let error = error {
                if self?.isProtectedDataError(error) == true { self?.pendingSyncAfterUnlock = true }
                self?.logDiagnostic("\(self?.shortTypeName(type.identifier) ?? type.identifier): deletion index read failed - \(error.localizedDescription)")
                completion(nil)
                return
            }
            completion(samples ?? [])
        }
        healthStore.execute(query)
    }

    /// Samples added and deleted since the last sync, by the sync's own query; nil without an anchor.
    private func changesSinceSync(type: HKSampleType, completion: @escaping ((added: Set<UUID>, deleted: [UUID])?) -> Void) {
        guard let anchor = loadAnchor(for: type) else { completion(nil); return }
        if let fake = sampleQueryOverride {
            let start = syncStartDate()
            syncContinuationQueue.async {
                let page = fake.anchored(type: type, start: start, anchor: anchor, limit: .max)
                completion((Set(page.samples.map(\.uuid)), []))
            }
            return
        }
        let predicate = syncStartDate().map { HKQuery.predicateForSamples(withStart: $0, end: nil, options: []) }
        let query = HKAnchoredObjectQuery(type: type, predicate: predicate, anchor: anchor, limit: HKObjectQueryNoLimit) {
            _, samples, deleted, _, error in
            guard error == nil else { completion(nil); return }
            completion((Set((samples ?? []).map(\.uuid)), (deleted ?? []).map(\.uuid)))
        }
        healthStore.execute(query)
    }
}
