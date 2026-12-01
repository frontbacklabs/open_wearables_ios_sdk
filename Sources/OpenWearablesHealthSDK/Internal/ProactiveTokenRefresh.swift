import Foundation

extension OpenWearablesHealthSDK {

    /// Margin applied to the JWT `exp` before an authenticated request goes out.
    /// Refreshing a little early avoids a token that expires while the upload is in flight.
    internal static let proactiveTokenRefreshSkew: TimeInterval = 90

    /// Reads the unverified JWT payload's `exp` claim. This is only a freshness hint for
    /// deciding whether to refresh; the backend remains responsible for validation.
    internal static func jwtExpiryDate(from token: String) -> Date? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }

        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }

        guard let payloadData = Data(base64Encoded: base64),
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let exp = payload["exp"] as? NSNumber else {
            return nil
        }
        return Date(timeIntervalSince1970: exp.doubleValue)
    }

    /// Whether the token is already expired or close enough to expiry that a request
    /// should wait for a refresh first. Malformed tokens, and JWTs without `exp`, keep
    /// the legacy reactive-401-only behavior.
    internal static func accessTokenNeedsRefresh(
        _ token: String,
        now: Date = Date(),
        skew: TimeInterval = OpenWearablesHealthSDK.proactiveTokenRefreshSkew
    ) -> Bool {
        guard let expiry = jwtExpiryDate(from: token) else { return false }
        return expiry.timeIntervalSince(now) <= skew
    }

    /// Prepares the credential for an authenticated request in token auth mode.
    ///
    /// `completion` receives the credential to send, or `nil` when the request must not
    /// be sent because the refresh token was rejected or the session changed underneath
    /// the refresh. A transient refresh failure deliberately sends with the current
    /// token so the existing reactive 401 path remains the safety net.
    ///
    /// `allowCredentialAfterSessionChange` is only for the sign-out disconnect: `signOut`
    /// clears the session while that best-effort request is being prepared, but the
    /// disconnect still belongs to the session that is ending. Sync and outbox traffic
    /// use the default so a stale refresh cannot send under a new session.
    internal func prepareCredentialForAuthenticatedRequest(
        credential: String,
        allowCredentialAfterSessionChange: Bool = false,
        completion: @escaping (String?) -> Void
    ) {
        guard !isApiKeyAuth, let accessToken = accessToken else {
            completion(credential)
            return
        }

        guard Self.accessTokenNeedsRefresh(accessToken) else {
            completion(credential)
            return
        }

        let startingEpoch = currentSessionEpoch()
        let startingUserId = userId
        let startingAccessToken = accessToken
        let startingRefreshToken = refreshToken
        logMessage("Access token expired or near expiry - refreshing before request")

        attemptTokenRefresh { [weak self] result in
            guard let self = self else {
                completion(nil)
                return
            }

            let sessionMatches = self.currentSessionEpoch() == startingEpoch && self.userId == startingUserId

            switch result {
            case .success(let refreshedAccessToken):
                if sessionMatches {
                    // Prefer the credential currently in the Keychain. Normally this is
                    // the token the refresh just persisted; if the host updated tokens
                    // while the refresh was in flight, its newer credential wins.
                    completion(self.accessToken ?? refreshedAccessToken)
                } else if allowCredentialAfterSessionChange {
                    completion(refreshedAccessToken)
                } else {
                    completion(nil)
                }

            case .authFailure:
                // During signOut the host app is already ending the session; re-minting
                // credentials then would be wrong. Otherwise this is exactly the signal
                // the host app uses to replace rejected credentials. If the host already
                // replaced those credentials while this stale refresh was in flight, the
                // rejection belongs to the old credential pair and must not reauthenticate
                // or drop the request.
                let retryWithReplacementCredential: () -> Bool = {
                    guard self.accessToken != startingAccessToken || self.refreshToken != startingRefreshToken,
                          let replacementCredential = self.authCredential else { return false }
                    self.prepareCredentialForAuthenticatedRequest(
                        credential: replacementCredential,
                        allowCredentialAfterSessionChange: allowCredentialAfterSessionChange,
                        completion: completion
                    )
                    return true
                }

                if sessionMatches {
                    if retryWithReplacementCredential() { return }
                    self.logMessage("Token refresh rejected before request - auth is invalid")
                    self.emitAuthError(statusCode: 401)
                    // Auth-error handlers commonly install replacement credentials
                    // synchronously. That is still a replacement for this request only
                    // when it happens in the same session; signIn resets the session
                    // boundary even when the same user signs back in.
                    if self.currentSessionEpoch() == startingEpoch,
                       self.userId == startingUserId,
                       retryWithReplacementCredential() { return }
                }
                completion(nil)

            case .networkError:
                if sessionMatches {
                    completion(self.accessToken ?? credential)
                } else if allowCredentialAfterSessionChange {
                    completion(credential)
                } else {
                    completion(nil)
                }
            }
        }
    }
}
