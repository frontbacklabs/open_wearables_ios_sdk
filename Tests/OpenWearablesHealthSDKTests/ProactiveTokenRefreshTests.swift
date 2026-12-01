import XCTest
@testable import OpenWearablesHealthSDK

/// Covers the JWT expiry decision and the proactive refresh in front of a combined
/// sync upload. The refresh itself is scripted through `StubURLProtocol`, so these
/// tests also prove request ordering rather than only mocking the decision helper.
final class ProactiveTokenRefreshTests: XCTestCase {

    private let payload: [String: Any] = [
        "provider": "apple",
        "data": ["records": [], "sleep": [], "workouts": []]
    ]

    private func upload(
        on sdk: OpenWearablesHealthSDK,
        credential: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool? {
        guard let endpoint = sdk.syncEndpoint else {
            XCTFail("No sync endpoint", file: file, line: line)
            return nil
        }
        guard let generation = sdk.beginSyncRun() else {
            XCTFail("Could not claim the sync slot", file: file, line: line)
            return nil
        }
        defer { sdk.finishSync(generation: generation) }

        var outcome: Bool?
        sdk.uploadCombinedPayload(
            payload: payload, endpoint: endpoint, credential: credential, generation: generation
        ) { outcome = $0 }

        waitUntil { outcome != nil }
        return outcome
    }

    // MARK: - JWT expiry decision

    func testExpiredTokenNeedsRefresh() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let token = TestJWT.expiring(at: now.addingTimeInterval(-1))

        XCTAssertTrue(OpenWearablesHealthSDK.accessTokenNeedsRefresh(token, now: now, skew: 90))
    }

    func testTokenInsideRefreshSkewNeedsRefresh() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let token = TestJWT.expiring(at: now.addingTimeInterval(89))

        XCTAssertTrue(OpenWearablesHealthSDK.accessTokenNeedsRefresh(token, now: now, skew: 90))
    }

    func testTokenAtRefreshSkewBoundaryNeedsRefresh() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let token = TestJWT.expiring(at: now.addingTimeInterval(90))

        XCTAssertTrue(OpenWearablesHealthSDK.accessTokenNeedsRefresh(token, now: now, skew: 90))
    }

    func testValidTokenOutsideRefreshSkewDoesNotNeedRefresh() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiry = now.addingTimeInterval(300)
        let token = TestJWT.expiring(at: expiry)

        XCTAssertFalse(OpenWearablesHealthSDK.accessTokenNeedsRefresh(token, now: now, skew: 90))
        if let decodedExpiry = OpenWearablesHealthSDK.jwtExpiryDate(from: token) {
            XCTAssertEqual(decodedExpiry.timeIntervalSince1970, expiry.timeIntervalSince1970, accuracy: 0.001)
        } else {
            XCTFail("exp did not decode")
        }
    }

    func testMalformedTokenKeepsLegacyReactiveBehavior() {
        XCTAssertNil(OpenWearablesHealthSDK.jwtExpiryDate(from: "not-a-jwt"))
        XCTAssertFalse(OpenWearablesHealthSDK.accessTokenNeedsRefresh("not-a-jwt"))
    }

    func testTokenWithoutExpiryKeepsLegacyReactiveBehavior() {
        let token = TestJWT.unsigned(payload: ["sub": "test-user"])

        XCTAssertNil(OpenWearablesHealthSDK.jwtExpiryDate(from: token))
        XCTAssertFalse(OpenWearablesHealthSDK.accessTokenNeedsRefresh(token))
    }

    // MARK: - Proactive refresh before upload

    func testExpiredAccessTokenRefreshesBeforeUploadAndUploadsWithNewToken() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/token/refresh") == true {
                    return .status(200, #"{"access_token":"access-2","refresh_token":"refresh-2"}"#)
                }
                return .status(200)
            }

            XCTAssertEqual(upload(on: sdk, credential: expiredToken), true)

            let recorded = StubURLProtocol.recorded
            XCTAssertEqual(recorded.count, 2)
            XCTAssertTrue(recorded.first?.request.url?.path.hasSuffix("/token/refresh") == true)
            XCTAssertTrue(recorded.last?.request.url?.path.hasSuffix("/sync") == true)
            XCTAssertEqual(recorded.last?.request.value(forHTTPHeaderField: "Authorization"), "Bearer access-2")
            XCTAssertEqual(OpenWearablesHealthSdkKeychain.getAccessToken(), "access-2")
        }
    }

    func testRejectedProactiveRefreshEmitsAuthErrorAndDoesNotSendUpload() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            var reportedStatus: Int?
            sdk.onAuthError = { status, _ in reportedStatus = status }

            StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/token/refresh") == true {
                    return .status(401)
                }
                return .status(200)
            }

            XCTAssertEqual(upload(on: sdk, credential: expiredToken), false)
            XCTAssertEqual(reportedStatus, 401)
            XCTAssertEqual(StubURLProtocol.requests(matching: "/token/refresh").count, 1)
            XCTAssertTrue(StubURLProtocol.requests(matching: "/sync").isEmpty)
        }
    }

    func testRejectedRefreshForReplacedCredentialsDoesNotEmitAuthErrorOrDropUpload() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        let replacementToken = TestJWT.expiring(at: Date().addingTimeInterval(3600))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            var reportedStatus: Int?
            sdk.onAuthError = { status, _ in reportedStatus = status }

            StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/token/refresh") == true {
                    // The host can win the race and install fresh credentials while the
                    // refresh for their predecessors is still in flight.
                    OpenWearablesHealthSdkKeychain.updateTokens(
                        accessToken: replacementToken,
                        refreshToken: "replacement-refresh"
                    )
                    return .status(401)
                }
                return .status(200)
            }

            XCTAssertEqual(upload(on: sdk, credential: expiredToken), true)
            XCTAssertNil(reportedStatus)

            let uploads = StubURLProtocol.requests(matching: "/sync")
            XCTAssertEqual(uploads.count, 1)
            XCTAssertEqual(uploads.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(replacementToken)")
        }
    }

    func testRejectedRefreshUsesCredentialsInstalledByAuthErrorHandler() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        let replacementToken = TestJWT.expiring(at: Date().addingTimeInterval(3600))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            var reportedStatus: Int?
            sdk.onAuthError = { status, _ in
                reportedStatus = status
                OpenWearablesHealthSdkKeychain.updateTokens(
                    accessToken: replacementToken,
                    refreshToken: "replacement-refresh"
                )
            }

            StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/token/refresh") == true {
                    return .status(401)
                }
                return .status(200)
            }

            XCTAssertEqual(upload(on: sdk, credential: expiredToken), true)
            XCTAssertEqual(reportedStatus, 401)

            let uploads = StubURLProtocol.requests(matching: "/sync")
            XCTAssertEqual(uploads.count, 1)
            XCTAssertEqual(uploads.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(replacementToken)")
        }
    }

    /// Signing the same user in again is still a new SDK session: it resets sync
    /// state, so a batch prepared before that boundary must not be uploaded with the
    /// fresh token afterward.
    func testRejectedRefreshDoesNotSendPendingUploadWhenHandlerSignsInAgain() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        let replacementToken = TestJWT.expiring(at: Date().addingTimeInterval(3600))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            var reportedStatus: Int?
            sdk.onAuthError = { status, _ in
                reportedStatus = status
                sdk.signIn(
                    userId: "test-user",
                    accessToken: replacementToken,
                    refreshToken: "replacement-refresh",
                    apiKey: nil
                )
            }

            StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/token/refresh") == true {
                    return .status(401)
                }
                return .status(200)
            }

            XCTAssertEqual(upload(on: sdk, credential: expiredToken), false)
            XCTAssertEqual(reportedStatus, 401)
            XCTAssertTrue(StubURLProtocol.requests(matching: "/sync").isEmpty)
        }
    }

    func testProactiveRefreshNetworkErrorFallsBackToCurrentToken() {
        let expiredToken = TestJWT.expiring(at: Date().addingTimeInterval(-30))
        withIsolatedSDK(accessToken: expiredToken) { sdk, _ in
            StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/token/refresh") == true {
                    return .failure(URLError(.timedOut))
                }
                return .status(200)
            }

            XCTAssertEqual(upload(on: sdk, credential: expiredToken), true)

            let uploads = StubURLProtocol.requests(matching: "/sync")
            XCTAssertEqual(StubURLProtocol.requests(matching: "/token/refresh").count, 1)
            XCTAssertEqual(uploads.count, 1)
            XCTAssertEqual(uploads.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(expiredToken)")
        }
    }

    func testValidAccessTokenUploadsWithoutRefreshing() {
        let validToken = TestJWT.expiring(at: Date().addingTimeInterval(3600))
        withIsolatedSDK(accessToken: validToken) { sdk, _ in
            StubURLProtocol.install { _ in .status(200) }

            XCTAssertEqual(upload(on: sdk, credential: validToken), true)
            XCTAssertTrue(StubURLProtocol.requests(matching: "/token/refresh").isEmpty)
            XCTAssertEqual(StubURLProtocol.requests(matching: "/sync").count, 1)
        }
    }

    func testApiKeyAuthDoesNotProactivelyRefresh() {
        withIsolatedSDK(accessToken: nil, refreshToken: nil) { sdk, _ in
            OpenWearablesHealthSdkKeychain.saveApiKey("api-key-1")
            StubURLProtocol.install { _ in .status(200) }

            XCTAssertEqual(upload(on: sdk, credential: "api-key-1"), true)

            let uploads = StubURLProtocol.requests(matching: "/sync")
            XCTAssertTrue(StubURLProtocol.requests(matching: "/token/refresh").isEmpty)
            XCTAssertEqual(uploads.count, 1)
            XCTAssertEqual(uploads.first?.value(forHTTPHeaderField: "X-Open-Wearables-API-Key"), "api-key-1")
            XCTAssertNil(uploads.first?.value(forHTTPHeaderField: "Authorization"))
        }
    }
}
