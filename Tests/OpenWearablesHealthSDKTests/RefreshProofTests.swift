import CryptoKit
import Security
import XCTest
@testable import OpenWearablesHealthSDK

private typealias Store = OpenWearablesHealthSdkKeychain

private extension URLRequest {
    var proof: String? { value(forHTTPHeaderField: "Idempotency-Key") }
}

private final class RotationServer {
    var now: TimeInterval = 0
    private var rotation: (parent: String, proof: String?, time: TimeInterval)?
    private let rejected = StubURLProtocol.Reply.status(401, #"{"detail":"Invalid or revoked refresh token"}"#)

    func handle(_ request: URLRequest) -> StubURLProtocol.Reply {
        guard let token = StubURLProtocol.recorded.last?.json?["refresh_token"] as? String else {
            return .status(400)
        }
        if let rotation {
            guard token == rotation.parent, now - rotation.time <= 120,
                  let key = request.proof, key == rotation.proof,
                  key.range(of: #"\A[A-Za-z0-9_-]{22,128}\z"#, options: .regularExpression) != nil
            else { return rejected }
            return .status(200, #"{"access_token":"fake-fresh","refresh_token":"fake-child"}"#)
        }
        rotation = (token, request.proof, now)
        return .status(200, #"{"access_token":"fake-lost","refresh_token":"fake-child"}"#)
    }
}

final class RefreshProofTests: XCTestCase {
    private let account = "refreshIdempotencyKey"

    private var stored: String? {
        let query = [kSecAttrAccount as String: account]
        var result: AnyObject?
        guard Store.backend.copyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func prefix(_ token: String) -> String {
        Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString() + "."
    }

    private func replaceRecord(_ record: String) {
        let query = [kSecAttrAccount as String: account]
        let attributes = [kSecValueData as String: Data(record.utf8)]
        XCTAssertEqual(Store.backend.update(query as CFDictionary, attributes as CFDictionary), errSecSuccess)
    }

    @discardableResult
    private func refresh(_ sdk: OpenWearablesHealthSDK) -> TokenRefreshResult {
        var result: TokenRefreshResult?
        sdk.attemptTokenRefresh { result = $0 }
        XCTAssertTrue(waitUntil { result != nil })
        return result ?? .networkError
    }

    private func exerciseReplay(relaunch: Bool = false, expired: Bool = false, wrongKey: Bool = false) {
        withIsolatedSDK(refreshToken: "fake-parent") { sdk, _ in
            let server = RotationServer()
            let previousLevel = sdk.logLevel
            defer { sdk.logLevel = previousLevel }
            sdk.logLevel = .always
            var logs: [String] = []
            sdk.onLog = { logs.append($0) }
            StubURLProtocol.install { request in
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/api/v1/token/refresh")
                guard let key = request.proof else {
                    XCTFail("Missing proof")
                    return .status(400)
                }
                XCTAssertTrue(self.stored == self.prefix("fake-parent") + key)
                let response = server.handle(request)
                if StubURLProtocol.requests.count == 1 {
                    XCTAssertEqual(response.status, 200)
                    return .failure(URLError(.timedOut))
                }
                return response
            }
            guard case .networkError = refresh(sdk) else { return XCTFail("Expected timeout") }
            XCTAssertEqual(sdk.refreshToken, "fake-parent")
            server.now = expired ? 121 : 119
            if wrongKey {
                replaceRecord(prefix("fake-parent") + String(repeating: "x", count: 43))
            }
            let retry: OpenWearablesHealthSDK
            if relaunch {
                let session = URLSession(configuration: sdk.foregroundSession.configuration,
                                         delegate: nil, delegateQueue: .main)
                retry = OpenWearablesHealthSDK(refreshSession: session)
                retry.logLevel = .always
            } else {
                retry = sdk
            }
            retry.onLog = sdk.onLog
            let result = refresh(retry)
            let keys = StubURLProtocol.requests.compactMap(\.proof)
            guard keys.count == 2 else { return XCTFail("Expected two proofs") }
            XCTAssertTrue((keys[0] != keys[1]) == wrongKey)
            XCTAssertFalse(logs.isEmpty)
            for key in keys {
                XCTAssertFalse(logs.contains { $0.contains(key) })
            }
            if expired || wrongKey {
                guard case .authFailure = result else { return XCTFail("Expected rejection") }
                XCTAssertEqual(retry.refreshToken, "fake-parent")
                XCTAssertNotNil(stored)
            } else {
                guard case .success(let access) = result else { return XCTFail("Expected replay") }
                XCTAssertEqual(access, "fake-fresh")
                XCTAssertEqual(retry.accessToken, "fake-fresh")
                XCTAssertEqual(retry.refreshToken, "fake-child")
                XCTAssertTrue(stored == nil)
            }
        }
    }

    func testLostResponseReplaysSpentToken() { exerciseReplay() }
    func testLostResponseReplaysAcrossLaunch() { exerciseReplay(relaunch: true) }
    func testWrongProofRejected() { exerciseReplay(wrongKey: true) }
    func testExpiredReplayRejected() { exerciseReplay(expired: true) }

    func testLegacyServerIgnoresHeaderAndNextRefreshUsesFreshProof() {
        withIsolatedSDK { sdk, _ in
            StubURLProtocol.install { _ in
                if StubURLProtocol.requests.count == 1 {
                    return .status(200, #"{"access_token":"fake-first","refresh_token":"fake-new"}"#)
                }
                return .status(200, #"{"access_token":"fake-second"}"#)
            }
            refresh(sdk)
            XCTAssertEqual(sdk.accessToken, "fake-first")
            XCTAssertTrue(stored == nil)
            refresh(sdk)
            XCTAssertEqual(sdk.accessToken, "fake-second")
            XCTAssertEqual(sdk.refreshToken, "fake-new")
            XCTAssertTrue(stored == nil)
            let keys = StubURLProtocol.requests.compactMap(\.proof)
            XCTAssertEqual(Set(keys).count, 2)
            for key in keys {
                XCTAssertTrue(key.range(of: #"\A[A-Za-z0-9_-]{43}\z"#, options: .regularExpression) != nil)
            }
        }
    }

    func testCoalescedRefreshCannotLeaveProofAfterNewSignIn() {
        withIsolatedSDK { sdk, _ in
            StubURLProtocol.install { _ in
                .status(200, #"{"access_token":"fake-access","refresh_token":"fake-child"}"#)
            }
            var callbacks = 0
            for _ in 0..<2 {
                sdk.attemptTokenRefresh { _ in callbacks += 1 }
            }
            XCTAssertNotNil(stored)
            sdk.signIn(userId: "fake-user", accessToken: "fake-new", refreshToken: "fake-mint", apiKey: nil)
            XCTAssertTrue(stored == nil)
            XCTAssertTrue(waitUntil { callbacks == 2 })
            XCTAssertEqual(StubURLProtocol.requests.count, 1)
            XCTAssertNotNil(StubURLProtocol.requests.first?.proof)
            XCTAssertTrue(stored == nil)
            XCTAssertEqual(sdk.refreshToken, "fake-mint")
        }
    }

    func testReplacementAndSignOutDiscardProof() {
        withIsolatedSDK { sdk, _ in
            StubURLProtocol.install { $0.httpMethod == "DELETE" ? .status(204) : .status(503) }
            refresh(sdk)
            let initial = stored
            XCTAssertNotNil(initial)
            sdk.updateTokens(accessToken: "fake-access", refreshToken: sdk.refreshToken)
            refresh(sdk)
            XCTAssertTrue(stored == initial)
            sdk.updateTokens(accessToken: "fake-mint", refreshToken: "fake-minted")
            XCTAssertTrue(stored == nil)
            refresh(sdk)
            XCTAssertTrue(StubURLProtocol.requests.first?.proof != StubURLProtocol.requests.last?.proof)
            sdk.signOut()
            XCTAssertTrue(stored == nil)
            XCTAssertTrue(waitUntil { StubURLProtocol.requests.contains { $0.httpMethod == "DELETE" } })
        }
    }

    func testMalformedOrUnrelatedRecordsAreReplaced() {
        withIsolatedSDK(refreshToken: "fake-parent") { sdk, _ in
            StubURLProtocol.install { _ in .status(503) }
            refresh(sdk)
            let valid = String(repeating: "a", count: 43)
            for record in [prefix("fake-other") + valid, prefix("fake-parent") + valid + "=",
                           prefix("fake-parent") + "short", prefix("fake-parent") + String(repeating: "b", count: 129)] {
                replaceRecord(record)
                refresh(sdk)
                XCTAssertTrue(stored != record)
                XCTAssertTrue(stored?.hasPrefix(prefix("fake-parent")) == true)
                XCTAssertTrue(StubURLProtocol.requests.last?.proof != valid)
            }
        }
    }

    func testFailedWritesKeepProofUntilRotationIsDurable() {
        withIsolatedSDK { sdk, _ in
            let fake = FakeKeychain()
            Store.backend = fake.backend
            Store.saveCredentials(userId: "fake-user", accessToken: "fake-access", refreshToken: "fake-parent")
            var logs: [String] = []
            sdk.onLog = { logs.append($0) }
            StubURLProtocol.install { _ in
                if StubURLProtocol.requests.count < 3 { return .status(503) }
                return .status(200, #"{"access_token":"fake-next","refresh_token":"fake-child"}"#)
            }
            fake.updateError = errSecInteractionNotAllowed
            refresh(sdk)
            XCTAssertTrue(stored == nil)
            XCTAssertTrue(logs.contains { $0.contains("proof save failed") })
            fake.updateError = nil
            refresh(sdk)
            XCTAssertNotNil(stored)
            fake.updateError = errSecInteractionNotAllowed
            refresh(sdk)
            XCTAssertNotNil(stored)
            XCTAssertEqual(sdk.refreshToken, "fake-parent")
            fake.updateError = nil
            refresh(sdk)
            XCTAssertEqual(sdk.refreshToken, "fake-child")
            XCTAssertTrue(stored == nil)
            XCTAssertEqual(Set(StubURLProtocol.requests.compactMap(\.proof)).count, 1)
            XCTAssertEqual(Array(fake.writes.suffix(3)), ["update refreshToken", "update accessToken", "delete " + account])
        }
    }

    func testRandomFailureSendsWithoutHeader() {
        withIsolatedSDK { sdk, _ in
            Store.backend.randomBytes = { _, _, _ in errSecNotAvailable }
            var logs: [String] = []
            sdk.onLog = { logs.append($0) }
            StubURLProtocol.install { _ in .status(200, #"{"access_token":"fake-next"}"#) }
            refresh(sdk)
            XCTAssertTrue(StubURLProtocol.requests.first?.proof == nil)
            XCTAssertTrue(logs.contains { $0.contains("proof generation failed") })
            XCTAssertEqual(sdk.accessToken, "fake-next")
        }
    }
}
