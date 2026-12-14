import Foundation
import HealthKit

/// The three HealthKit reads the sync loop makes, so tests can drive whole
/// sync runs against an in-memory sample store (`sampleQueryOverride`).
internal protocol HealthSampleQuerying: AnyObject {
    /// Newest-first by end date: samples ending at or after `start` and
    /// strictly before `olderThan`, at most `limit`.
    func newestFirst(type: HKSampleType, start: Date?, olderThan: Date?, limit: Int) -> [HKSample]
    /// The next anchored page after `anchor` for samples ending at or after `start`.
    func anchored(type: HKSampleType, start: Date?, anchor: HKQueryAnchor?, limit: Int)
        -> (samples: [HKSample], newAnchor: HKQueryAnchor?)
}
