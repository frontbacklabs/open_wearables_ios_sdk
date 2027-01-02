import XCTest
@testable import OpenWearablesHealthSDK

/// Covers the disconnect `signOut` reports to the backend, so a deliberately
/// disconnected user stops looking like a healthy connection whose sync simply stalled.
/// See issue #39.
final class SignOutDisconnectTests: XCTestCase {

    private func disconnectRequests() -> [URLRequest] {
        StubURLProtocol.requests.filter { $0.httpMethod == "DELETE" }
    }

    /// The credential is only readable until `signOut` clears the Keychain, so the
    /// request carrying it is proof that it was built first.
    func testSignOutReportsDisconnectWithTheCredentialItStillHas() {
        withIsolatedSDK { sdk, _ in
            StubURLProtocol.install { _ in .status(204) }

            sdk.signOut()

            XCTAssertTrue(waitUntil { !disconnectRequests().isEmpty })
            let request = disconnectRequests()[0]
            XCTAssertEqual(request.url?.path, "/api/v1/users/test-user/connections/apple")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-1")
            XCTAssertNotNil(
                request.value(forHTTPHeaderField: "X-Request-Id"),
                "the disconnect should be attributable like every other SDK request"
            )
        }
    }

    func testSignOutClearsTheSessionLocally() {
        withIsolatedSDK { sdk, _ in
            StubURLProtocol.install { _ in .status(204) }
            let store = sdk.deletionStore()
            XCTAssertTrue(store.addPending("steps", ids: [UUID()]))
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.directory.path))

            sdk.signOut()

            XCTAssertFalse(sdk.isSessionValid)
            store.addPending("steps", ids: [UUID()])
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.path))
        }
    }

    /// Sign out is local truth. A backend that is unreachable, or one that rejects the
    /// call outright, must not leave the user signed in on the device.
    func testSignOutStillCompletesWhenTheDisconnectFails() {
        withIsolatedSDK { sdk, _ in
            StubURLProtocol.install { _ in .failure(URLError(.notConnectedToInternet)) }

            sdk.signOut()

            XCTAssertFalse(sdk.isSessionValid)
            XCTAssertTrue(waitUntil { !disconnectRequests().isEmpty }, "it should still have tried")
        }
    }

    func testSignOutIsUnaffectedByARejectedDisconnect() {
        withIsolatedSDK { sdk, _ in
            StubURLProtocol.install { _ in .status(401) }

            sdk.signOut()

            XCTAssertFalse(sdk.isSessionValid)
        }
    }

    /// Signing out twice, or before signing in, has nothing to report and no credential
    /// to report it with.
    func testSignOutWithoutASessionSendsNothing() {
        withIsolatedSDK { sdk, _ in
            StubURLProtocol.install { _ in .status(204) }
            OpenWearablesHealthSdkKeychain.clearAll()

            sdk.signOut()

            XCTAssertFalse(waitUntil(timeout: 1) { !StubURLProtocol.requests.isEmpty })
        }
    }

    /// Proactive refresh is required for the disconnect, but sign-out is time-sensitive:
    /// a refresh that only completes after the small disconnect budget must not produce
    /// a DELETE. Merely hanging the refresh would pass vacuously, so this one replies.
    func testSignOutDisconnectStopsWaitingForSlowRefresh() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            let previousTimeout = OpenWearablesHealthSDK.disconnectTimeout
            OpenWearablesHealthSDK.disconnectTimeout = 0.2
            defer { OpenWearablesHealthSDK.disconnectTimeout = previousTimeout }

            StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/token/refresh") == true {
                    return .status(
                        200,
                        #"{"access_token":"access-2","refresh_token":"refresh-2"}"#,
                        delay: 0.45
                    )
                }
                return .status(204)
            }

            sdk.signOut()

            XCTAssertFalse(
                waitUntil(timeout: 1) { !disconnectRequests().isEmpty },
                "the late refreshed credential must not send after the disconnect deadline"
            )
            XCTAssertEqual(StubURLProtocol.requests(matching: "/token/refresh").count, 1)
        }
    }

    /// The disconnect is the final request of the session that is ending. Even though
    /// `signOut` clears local credentials while the proactive refresh is in flight, the
    /// refreshed token should still authenticate that one best-effort DELETE without
    /// being written back to the Keychain.
    func testSignOutDisconnectRefreshesExpiredTokenBeforeSending() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/token/refresh") == true {
                    return .status(200, #"{"access_token":"access-2","refresh_token":"refresh-2"}"#)
                }
                return .status(204)
            }

            sdk.signOut()

            XCTAssertTrue(waitUntil { !disconnectRequests().isEmpty })
            let recorded = StubURLProtocol.recorded
            XCTAssertEqual(recorded.count, 2)
            XCTAssertTrue(recorded.first?.request.url?.path.hasSuffix("/token/refresh") == true)
            XCTAssertEqual(disconnectRequests().first?.value(forHTTPHeaderField: "Authorization"), "Bearer access-2")
            XCTAssertNil(OpenWearablesHealthSdkKeychain.getAccessToken())
            XCTAssertNil(OpenWearablesHealthSdkKeychain.getRefreshToken())
        }
    }
}
