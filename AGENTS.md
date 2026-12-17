# Open Wearables Health SDK

This iOS HealthKit SDK is the `frontbacklabs/open_wearables_ios_sdk` fork of
`the-momentum/open_wearables_ios_sdk`; both default to `master`. The Ren iOS app
(`ren-swift`) consumes it through SwiftPM and pins by commit revision, never
`exactVersion`: SwiftPM ignores SemVer build metadata when matching versions.
Fork releases are tagged `X+fbl.N` (currently `0.17.0+fbl.3`), with release notes
in [CHANGELOG.md](CHANGELOG.md). Follow the [upstream sync procedure](docs/upstream-sync.md)
when merging from upstream.

## Fork-wins rules (upstream sync guardrails)

The rules below record deliberate fork divergences. **On every upstream merge and
every review or edit touching these areas, preserve them — do not silently adopt
upstream's version.** When an upstream change overlaps a rule, adapt the incoming
change to preserve the fork behavior rather than dropping either side wholesale.

**Maintaining the rules:** When a fork-only fix or a different implementation
changes how the fork behaves, add or update a rule here in the same change. Name
the files and symbols, explain why the fork diverges and what taking upstream
would break, and mark upstreamable changes as candidates for upstreaming.

These rules are interim overrides, not permanent forks. When the upstream ref
being merged has an equivalent implementation, take upstream's version and
delete the obsolete rule in the same sync PR. An unmerged branch, a similar
helper, or partial coverage is not an equivalent implementation.

1. **Proactive token refresh and session-safe auth errors.**
   [Internal/ProactiveTokenRefresh.swift](Sources/OpenWearablesHealthSDK/Internal/ProactiveTokenRefresh.swift)
   (`jwtExpiryDate`, `accessTokenNeedsRefresh`, `proactiveTokenRefreshSkew`,
   `prepareCredentialForAuthenticatedRequest`) uses the JWT's unverified `exp`
   only as a freshness hint. In token mode, preflight foreground sync uploads,
   legacy outbox retries, the sign-out disconnect, and opted-in remote logs when
   the token is expired or within 90 seconds of expiry. Keep API-key auth and
   malformed/no-`exp` tokens on their existing paths. Transient refresh failures
   fall back to the current credential; keep the existing reactive 401 safety
   net. A rejected refresh for current credentials emits `onAuthError` without
   sending the rejected credential; honor replacement credentials installed
   before or synchronously by the callback only within the same session. In
   [OpenWearablesHealthSDK.swift](Sources/OpenWearablesHealthSDK/OpenWearablesHealthSDK.swift),
   `attemptTokenRefresh` must persist a rotation only when the epoch and user
   still match and the Keychain refresh token still equals the spent one.
   Compare and write under `tokenRefreshLock`, shared with sign-in, sign-out
   and host token updates. An access-only change still needs the rotated pair.
   A replacement refresh token starts a new chain and must win. Hold the
   `ow_token_refresh` background task through persistence and callbacks.
   Expiration releases the assertion and lets the request finish. In
   [Keychain.swift](Sources/OpenWearablesHealthSDK/Internal/Keychain.swift),
   keep `save` atomic per item (update, add only if missing) and write refresh
   before access. Deleting first or losing the response to suspension can
   strand the client with a spent token or no token. Preserve the fork's
   `attemptTokenRefresh` and Keychain `refreshProof(for:)` pairing. Persist the
   SHA-256-bound Idempotency-Key before sending, reuse it across retries and
   launches, and clear it after durable rotation or session replacement.
   Dropping the header prevents recovery of a lost response on supporting
   servers. Keep the refresh-only 30 s timeout and two retries (1 s then 3 s)
   for transport errors and 5xx within one assertion. Recheck session and
   token before replaying the same request. The shared 120 s timeout can
   exhaust the server replay window. Never log the header value. Regression in `RefreshProofTests`. Keep
   `TokenRefreshResult.success(accessToken:)` wired through
   [Outbox.swift](Sources/OpenWearablesHealthSDK/Internal/Outbox.swift) and
   [URLSessionDelegate.swift](Sources/OpenWearablesHealthSDK/Internal/URLSessionDelegate.swift).
   Upstream alone waits for the first 401 and lacks the fork protections against
   stale refresh results or rejections after credential replacement.
   Regression: `ProactiveTokenRefreshTests`, `TokenRotationTests`,
   `KeychainBackendTests` and the request-specific suites below.
   Candidate for upstreaming.
2. **Bounded, best-effort sign-out disconnect.** In
   [OpenWearablesHealthSDK.swift](Sources/OpenWearablesHealthSDK/OpenWearablesHealthSDK.swift),
   `notifyBackendOfDisconnect`, `disconnectTimeout`, and `signOut` keep a
   10-second total budget for credential preparation and the final DELETE.
   The disconnect may use its prepared credential after local sign-out, but
   must not block local cleanup, resurrect credentials, or trigger
   reauthentication for a session being ended. Keep it outside sync-upload
   cancellation. Upstream already reports disconnects, but using the existing
   credential without preflight can leave the backend connection looking active
   when that credential has expired. Regression: `SignOutDisconnectTests`.
   Candidate for upstreaming.
3. **Legacy outbox preflight and retry handoff.**
   [Outbox.swift](Sources/OpenWearablesHealthSDK/Internal/Outbox.swift)
   (`retryOutboxIfPossible`, `outboxRetryCandidate`, `hasRetryAgeOutboxItems`,
   `retryOutboxPass`) validates the entire eligible legacy outbox before refresh,
   cleaning corrupt, orphaned, and stale files without refreshing for an empty
   or stale-only outbox. Leave replayable items on disk after a rejected
   refresh. Recheck sync ownership after async refresh; keep one retry pass and
   background-task deduplication. In
   [OpenWearablesHealthSDK.swift](Sources/OpenWearablesHealthSDK/OpenWearablesHealthSDK.swift),
   `deferOutboxRetryIfSyncInProgress`, `retryOutboxAfterSync`, and `finishSync`
   hand off a deferred retry atomically rather than dropping it when sync
   owns the slot. Upstream's skip can strand a retry; losing the preflight
   ordering can cause unnecessary refresh requests or leave invalid files
   behind after auth failure. Regression: `OutboxRetryTests`.
   Candidate for upstreaming.
4. **Remote sync diagnostics stay opt-in.** Keep `remoteSyncLoggingEnabled`
   and the optional `configure` argument in
   [OpenWearablesHealthSDK.swift](Sources/OpenWearablesHealthSDK/OpenWearablesHealthSDK.swift),
   with `saveRemoteSyncLoggingEnabled` and `getRemoteSyncLoggingEnabled` in
   [Keychain.swift](Sources/OpenWearablesHealthSDK/Internal/Keychain.swift).
   Default to off; persist the preference for cold background launches and
   leave it alone when `configure` omits the argument.
   [SyncLogging.swift](Sources/OpenWearablesHealthSDK/Internal/SyncLogging.swift)
   (`sendSyncEndLog`, `sendTypeEndLog`, `postSyncLog`) gates remote delivery
   and rechecks opt-in after async refresh; skipped sends with a completion
   still complete. Preserve local `onLog`/console diagnostics and the
   [README.md](README.md) example. Upstream would resume unsolicited `/logs`
   traffic. Regression: `RemoteSyncLoggingTests` and `SyncSessionTrackingTests`.
5. **Incremental head stream during historical backfill.** In
   [OpenWearablesHealthSDK.swift](Sources/OpenWearablesHealthSDK/OpenWearablesHealthSDK.swift),
   keep `RoundRobinState.headBound`, `TypeRoundResult.isIncremental`, and the
   mixed-mode logic in `processTypesRoundRobin`, `processNextRound`,
   `fetchTypesInRound`, and `fetchOneChunkIncremental`. During full export,
   unfinished types run a newest-first crawl and an anchored head stream in
   the same round; completed types continue incremental polling while other
   types backfill. Bound the head to session creation minus 48 hours, clamped
   to `syncStartDate()`. Divide the round budget across both channels, and
   don't persist a type as complete until both channels drain and the
   drained head-stream anchor is persisted. Keep generation checks and
   persist progress for
   sample-bearing batches only after a successful upload, including the head
   anchor in `pendingAnchorData` via
   [Session.swift](Sources/OpenWearablesHealthSDK/Internal/Session.swift).
   Preserve this alongside upstream workout routes and request attribution.
   Reverting to history-only export delays fresh data for days on large
   histories; losing the bounds or budget can fetch out-of-range data or
   exceed the expected batch size. Regression: `FullExportResendTests`.
   Candidate for upstreaming.
6. **Advance drained crawl and completed-type cursors.** In
   [OpenWearablesHealthSDK.swift](Sources/OpenWearablesHealthSDK/OpenWearablesHealthSDK.swift),
   `crawlCursor` parks a drained history crawl at `.distantPast` (FRO-6571).
   In `processNextRound`, advance `RoundRobinState.anchorCursors` even for
   incremental results that drained a type. `completeExportedTypes` persists
   the drained head-stream anchor as the completion anchor, in memory and in
   resumable progress - never a position walked past samples that were not
   uploaded. Walking the anchor to "now" at completion skipped samples that
   arrived after the final head fetch (FRO-6571), so the capture walk
   (`captureCurrentAnchor`) remains only as a fallback when the finishing
   round produced no head anchor (its query errored). Dropping either cursor
   fix can resend the last history chunk or newest incremental samples every
   round, including after a pause and resume. Preserve the
   [HealthSampleQuerying.swift](Sources/OpenWearablesHealthSDK/Internal/HealthSampleQuerying.swift)
   / `sampleQueryOverride` seam that exercises both queries without HealthKit.
   Regression: `CrawlCursorTests` and `FullExportResendTests`.
   Candidate for upstreaming.
7. **Resume sync rounds off the main thread.** Keep `syncContinuationQueue`
   in [OpenWearablesHealthSDK.swift](Sources/OpenWearablesHealthSDK/OpenWearablesHealthSDK.swift)
   and the completion hop in `uploadCombinedPayload` in
   [Outbox.swift](Sources/OpenWearablesHealthSDK/Internal/Outbox.swift),
   including error and reactive-retry paths. Keep it serial so progress writes
   and rounds stay ordered. Never wait synchronously on this queue from main:
   the round loop can synchronously read UIKit state on main. Callers of
   `resumeSync` and `syncAll` must hop to main for UI work. Upstream delivery
   would put post-upload file I/O back on main and drop frames while syncing.
   Regression: `UploadPathTests`. Candidate for upstreaming.
8. **Use a DST-aware device zone when sample metadata is missing.**
   [Types.swift](Sources/OpenWearablesHealthSDK/Internal/Types.swift)’s
   `_zoneOffsetString`, `_formatZoneOffset`, and `deviceTimeZone` use valid
   sample metadata first, then valid correlation fallback metadata, then the
   device zone's offset at the sample date (including fractional-hour zones).
   Upstream's final `null` fallback buckets records by UTC day on the backend,
   moving local evening data to the wrong daily totals west of UTC.
   Regression: `ZoneOffsetTests`. Candidate for upstreaming.
9. **Keep fork release versions and revision pins.** Keep
   `OpenWearablesHealthSDK.sdkVersion` in
   [OpenWearablesHealthSDK.swift](Sources/OpenWearablesHealthSDK/OpenWearablesHealthSDK.swift),
   `s.version` in [OpenWearablesHealthSDK.podspec](OpenWearablesHealthSDK.podspec),
   and the fork release notes in [CHANGELOG.md](CHANGELOG.md) aligned with the
   `X+fbl.N` release tag. The SDK already sends 0–100 percentages
   (`PercentageScaleTests`); the backend uses the reported version to apply
   that interpretation at `0.17.0` or later. Reverting to `0.16.0` or using an
   unparseable version can multiply values by 100 a second time. Keep a
   parseable base of at least `0.17.0` and the fork suffix; `ren-swift` must
   keep its revision pin rather than relying on that suffix in SwiftPM version
   matching.
10. **Preserve fork-only files and the Paperclip hook.** [AGENTS.md](AGENTS.md),
    [docs/upstream-sync.md](docs/upstream-sync.md), and
    [.github/workflows/paperclip-merge-hook.yml](.github/workflows/paperclip-merge-hook.yml)
    are fork-only files and must survive upstream merges. Keep the workflow's
    `merged`, `resolve_pr`, and `pr_ready` jobs: signed merge, readiness, and
    terminal-close notifications; filtering out pending Devin Review statuses;
    and debouncing and rechecking the PR/head and configured CI. The hook
    currently has no CI workflows configured (`CI_WORKFLOWS_JSON: '[]'`).
    Dropping it breaks Paperclip handoffs; dropping the docs removes the
    guardrails used by the sync routine.

Already in upstream; no separate rule is needed for the custom
`tokenRefreshURL`, persisted host on cold launch, reactive
`.authFailure`/`onAuthError` contract, the base unified upload and sync
ordering/range/cancellation behavior, the legacy-only background session,
the sign-out disconnect itself, or the base resumable state and anchor
storage. Keep upstream's implementations and preserve only the fork
extensions described above.
