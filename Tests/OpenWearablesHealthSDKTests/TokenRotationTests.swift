import UIKit
import XCTest
@testable import OpenWearablesHealthSDK

final class TokenRotationTests: XCTestCase {
    private let rotated = #"{"access_token":"access-2","refresh_token":"refresh-2"}"#

    // IsolatedSDK delivers completions on main. Make changes synchronously after
    // resume, before yielding the run loop to the completion.
    private func rotate(
        _ sdk: OpenWearablesHealthSDK,
        duringRequest: () -> Void
    ) {
        StubURLProtocol.install { request in
            request.httpMethod == "DELETE" ? .status(204) : .status(200, self.rotated)
        }
        var returned: String?
        sdk.attemptTokenRefresh { result in
            guard case .success(let token) = result else { return XCTFail("Expected a successful rotation") }
            returned = token
        }
        duringRequest()
        XCTAssertTrue(waitUntil { returned != nil })
        XCTAssertEqual(returned, "access-2")
    }

    func testAccessOnlyChangeStillSavesRotation() {
        for token: String? in [nil, "refresh-1"] {
            withIsolatedSDK { sdk, _ in
                rotate(sdk) { sdk.updateTokens(accessToken: "reconnected", refreshToken: token) }
                XCTAssertEqual(sdk.accessToken, "access-2")
                XCTAssertEqual(sdk.refreshToken, "refresh-2")
            }
        }
    }

    func testMintedPairWins() {
        withIsolatedSDK { sdk, _ in
            rotate(sdk) { sdk.updateTokens(accessToken: "minted", refreshToken: "minted-refresh") }
            XCTAssertEqual(sdk.accessToken, "minted")
            XCTAssertEqual(sdk.refreshToken, "minted-refresh")
        }
    }

    func testSignOutReturnsAccessWithoutRestoringCredentials() {
        withIsolatedSDK(accessToken: TestJWT.expiring(at: .distantPast)) { sdk, _ in
            rotate(sdk) { sdk.signOut() }
            XCTAssertNil(sdk.userId)
            XCTAssertNil(sdk.accessToken)
            XCTAssertNil(sdk.refreshToken)
            XCTAssertTrue(waitUntil { StubURLProtocol.requests.contains { $0.httpMethod == "DELETE" } })
        }
    }

    func testSignInInvalidatesRefreshEvenWithSameUserAndToken() {
        for user in ["another-user", "test-user"] {
            withIsolatedSDK { sdk, _ in
                rotate(sdk) {
                    sdk.signIn(userId: user, accessToken: "new-session", refreshToken: "refresh-1", apiKey: nil)
                }
                XCTAssertEqual(sdk.userId, user)
                XCTAssertEqual(sdk.accessToken, "new-session")
                XCTAssertEqual(sdk.refreshToken, "refresh-1")
            }
        }
    }

    func testOneAssertionThroughBothCallbacksOnEveryResponsePath() {
        let replies: [StubURLProtocol.Reply] = [
            .status(200, rotated), .status(401), .status(503),
            .failure(URLError(.networkConnectionLost)), .status(200, "invalid")
        ]
        for reply in replies {
            withIsolatedSDK { sdk, _ in
                let tasks = installTasks(on: sdk)
                StubURLProtocol.install { _ in reply }
                var callbacks = 0
                for _ in 0..<2 {
                    sdk.attemptTokenRefresh { _ in
                        XCTAssertEqual(tasks.ends, 0)
                        callbacks += 1
                    }
                }
                XCTAssertTrue(waitUntil { callbacks == 2 })
                XCTAssertEqual(StubURLProtocol.requests.count, 1)
                XCTAssertEqual(tasks.begins, 1)
                XCTAssertEqual(tasks.ends, 1)
                tasks.expire?()
                XCTAssertEqual(tasks.ends, 1)
            }
        }
    }

    func testExpirationBeforeBeginReturnsEndsOnce() {
        var ends = 0
        let assertion = RefreshAssertion(tasks: RefreshBackgroundTasks(
            begin: { expire in
                expire()
                return UIBackgroundTaskIdentifier(rawValue: 42)
            },
            end: { _ in ends += 1 }
        ))
        XCTAssertEqual(ends, 1)
        assertion.end()
        XCTAssertEqual(ends, 1)
    }

    func testExpirationDoesNotCancelOrDiscardLateRotation() {
        withIsolatedSDK { sdk, _ in
            let tasks = installTasks(on: sdk)
            StubURLProtocol.install { _ in .status(200, self.rotated, delay: 0.1) }
            var finished = false
            sdk.attemptTokenRefresh { _ in finished = true }
            tasks.expire?()
            XCTAssertEqual(tasks.ends, 1)
            XCTAssertFalse(finished)
            XCTAssertTrue(waitUntil { finished })
            XCTAssertEqual(sdk.refreshToken, "refresh-2")
            XCTAssertEqual(sdk.accessToken, "access-2")
            XCTAssertEqual(tasks.ends, 1)
        }
    }

    func testTimeoutPreservesParentForGraceReplayAndIdenticalResponseIsHarmless() {
        withIsolatedSDK { sdk, _ in
            sdk.onAuthError = { _, _ in XCTFail("Unexpected auth error") }
            StubURLProtocol.install { _ in
                StubURLProtocol.recorded.count == 1 ? .failure(URLError(.timedOut)) : .status(200, self.rotated)
            }
            var timedOut = false
            sdk.attemptTokenRefresh {
                if case .networkError = $0 { timedOut = true }
            }
            XCTAssertTrue(waitUntil { timedOut })
            XCTAssertEqual(sdk.refreshToken, "refresh-1")
            XCTAssertEqual(sdk.accessToken, "access-1")
            for _ in 0..<2 {
                var returned: String?
                sdk.attemptTokenRefresh {
                    if case .success(let token) = $0 { returned = token }
                }
                XCTAssertTrue(waitUntil { returned != nil })
                XCTAssertEqual(returned, "access-2")
                XCTAssertEqual(sdk.refreshToken, "refresh-2")
                XCTAssertEqual(sdk.accessToken, "access-2")
            }
            XCTAssertEqual(StubURLProtocol.recorded.map { $0.json?["refresh_token"] as? String },
                           ["refresh-1", "refresh-1", "refresh-2"])
        }
    }

    private final class Tasks {
        var begins = 0
        var ends = 0
        var expire: (() -> Void)?
    }

    private func installTasks(on sdk: OpenWearablesHealthSDK) -> Tasks {
        let tasks = Tasks()
        sdk.refreshBackgroundTasks = RefreshBackgroundTasks(
            begin: { expire in
                tasks.begins += 1
                tasks.expire = expire
                return UIBackgroundTaskIdentifier(rawValue: 42)
            },
            end: { id in
                XCTAssertEqual(id.rawValue, 42)
                tasks.ends += 1
            }
        )
        return tasks
    }
}
