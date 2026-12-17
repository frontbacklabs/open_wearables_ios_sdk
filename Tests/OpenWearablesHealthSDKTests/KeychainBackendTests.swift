import Security
import XCTest
@testable import OpenWearablesHealthSDK

final class KeychainBackendTests: XCTestCase {
    private typealias Store = OpenWearablesHealthSdkKeychain

    private func withBackend(_ body: (FakeKeychain) -> Void) {
        let original = Store.backend
        defer { Store.backend = original }
        let fake = FakeKeychain()
        Store.backend = fake.backend
        body(fake)
    }

    func testMissingItemAddsOnceAndExistingItemOnlyUpdates() {
        withBackend { fake in
            Store.saveApiKey("fake-first")
            XCTAssertEqual(fake.writes, ["update apiKey", "add apiKey"])
            Store.saveApiKey("fake-second")
            XCTAssertEqual(fake.writes, ["update apiKey", "add apiKey", "update apiKey"])
            XCTAssertEqual(Store.getApiKey(), "fake-second")
            XCTAssertEqual(fake.accessibility, Array(repeating: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, count: 3))
        }
    }

    func testFailedUpdatePreservesOldValueWithoutDeleteOrAdd() {
        withBackend { fake in
            Store.saveApiKey("fake-first")
            fake.updateError = errSecInteractionNotAllowed
            Store.saveApiKey("fake-second")
            XCTAssertEqual(fake.writes, ["update apiKey", "add apiKey", "update apiKey"])
            XCTAssertEqual(Store.getApiKey(), "fake-first")
        }
    }

    func testRefreshTokenSavedBeforeAccessToken() {
        withBackend { fake in
            Store.saveCredentials(userId: "test-user", accessToken: "access-1", refreshToken: "refresh-1")
            Store.updateTokens(accessToken: "access-2", refreshToken: "refresh-2")
            XCTAssertEqual(fake.writes, [
                "update userId", "add userId",
                "update refreshToken", "add refreshToken",
                "update accessToken", "add accessToken",
                "update refreshToken", "update accessToken"
            ])
        }
    }
}
