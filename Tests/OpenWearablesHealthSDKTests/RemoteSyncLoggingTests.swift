import XCTest
@testable import OpenWearablesHealthSDK

/// Remote `/logs` upload is opt-in in this fork. Local SDK diagnostics are separate
/// and are not covered by this gate.
final class RemoteSyncLoggingTests: XCTestCase {

    func testRemoteSyncLoggingDefaultsOffAndSendsNoRequests() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            XCTAssertFalse(sdk.remoteSyncLoggingEnabled)
            StubURLProtocol.install { _ in .status(202) }

            var startCompleted = false
            sdk.sendSyncStartLog(types: [], typeCounts: [:], startDate: nil, endDate: Date()) {
                startCompleted = true
            }
            sdk.sendTypeEndLog(type: "HKQuantityTypeIdentifierStepCount", success: true, recordCount: 10, durationMs: 25)

            var deletionsCompleted = false
            sdk.sendDeletionsNotFoundLog(["HKQuantityTypeIdentifierStepCount": 2]) { deletionsCompleted = true }

            XCTAssertTrue(waitUntil { startCompleted && deletionsCompleted })
            XCTAssertFalse(
                waitUntil(timeout: 0.3) { !StubURLProtocol.requests.isEmpty },
                "disabled diagnostics must skip both credential refresh and upload"
            )
        }
    }

    func testDisablingRemoteLoggingDuringRefreshSuppressesPendingUpload() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            sdk.remoteSyncLoggingEnabled = true
            StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/token/refresh") == true {
                    sdk.remoteSyncLoggingEnabled = false
                    return .status(200, #"{"access_token":"access-2","refresh_token":"refresh-2"}"#)
                }
                return .status(202)
            }

            var completed = false
            sdk.sendSyncStartLog(types: [], typeCounts: [:], startDate: nil, endDate: Date()) {
                completed = true
            }

            XCTAssertTrue(waitUntil { completed })
            XCTAssertEqual(StubURLProtocol.requests(matching: "/token/refresh").count, 1)
            XCTAssertTrue(StubURLProtocol.requests(matching: "/logs").isEmpty)
        }
    }

    func testRemoteSyncLoggingCanBeEnabledAndIsPersisted() {
        withIsolatedSDK { sdk, _ in
            sdk.remoteSyncLoggingEnabled = true

            XCTAssertTrue(OpenWearablesHealthSdkKeychain.getRemoteSyncLoggingEnabled())
            XCTAssertTrue(sdk.remoteSyncLoggingEnabled)
        }
    }
}
