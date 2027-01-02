import CoreLocation
import Foundation
import UIKit
import HealthKit
import BackgroundTasks
import Network

/// Controls which log messages the SDK emits.
///
/// - `none`:   No logs at all (neither console nor `onLog` callback).
/// - `always`: Logs are always emitted (console + callback).
/// - `debug`:  Logs are emitted only in debug builds (the default).
@objc public enum OWLogLevel: Int {
    case none = 0
    case always = 1
    case debug = 2
}

/// Distinguishes a genuine authentication failure from a transient network error
/// during token refresh so callers can decide whether to sign the user out.
internal enum TokenRefreshResult {
    /// Token was refreshed successfully. The token travels with the result so a
    /// best-effort request that outlives local sign-out can use it without reading
    /// credentials back from the Keychain.
    case success(accessToken: String)
    /// Refresh token is invalid — the server explicitly rejected it (HTTP 401/403).
    case authFailure
    /// Could not reach the server (timeout, DNS, connectivity, 5xx, etc.).
    case networkError
}

/// Main entry point for the Open Wearables Health SDK.
/// Use `OpenWearablesHealthSDK.shared` to access the singleton instance.
///
/// This SDK handles:
/// - HealthKit authorization and data collection
/// - Background sync with streaming uploads
/// - Resumable sync sessions
/// - Dual authentication (token-based with auto-refresh, or API key)
/// - Persistent outbox for failed uploads
/// - Network and device lock monitoring
public final class OpenWearablesHealthSDK: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate {

    /// Shared singleton instance.
    public static let shared = OpenWearablesHealthSDK()
    
    internal static let sdkVersion = "0.17.0+fbl.5"
    
    // MARK: - Public Callbacks
    
    /// Called whenever the SDK logs a message. Set this to receive log output.
    public var onLog: ((String) -> Void)?
    
    /// Current log level. Default is `.debug` (logs only in debug builds).
    public var logLevel: OWLogLevel = .debug
    
    /// Whether sync diagnostics are uploaded to `{host}/api/v1/sdk/users/{id}/logs`.
    /// Default is off in this fork. The value is persisted in the SDK configuration
    /// suite so a background task in a fresh process sees the same setting before
    /// `configure` runs. Local `logMessage` / `onLog` diagnostics are unaffected.
    public var remoteSyncLoggingEnabled: Bool {
        get { OpenWearablesHealthSdkKeychain.getRemoteSyncLoggingEnabled() }
        set { OpenWearablesHealthSdkKeychain.saveRemoteSyncLoggingEnabled(newValue) }
    }
    
    /// Called when an authentication error occurs (e.g., 401 Unauthorized).
    /// Parameters: (statusCode: Int, message: String)
    public var onAuthError: ((Int, String) -> Void)?

    // MARK: - Configuration State
    internal var host: String?
    
    // MARK: - User State (loaded from Keychain)
    internal var userId: String? { OpenWearablesHealthSdkKeychain.getUserId() }
    internal var accessToken: String? { OpenWearablesHealthSdkKeychain.getAccessToken() }
    internal var refreshToken: String? { OpenWearablesHealthSdkKeychain.getRefreshToken() }
    internal var apiKey: String? { OpenWearablesHealthSdkKeychain.getApiKey() }
    
    // Token refresh state
    private var isRefreshingToken = false
    internal var refreshBackgroundTasks = RefreshBackgroundTasks()
    internal var observerBackgroundTasks = RefreshBackgroundTasks(begin: { expire in
        UIApplication.shared.beginBackgroundTask(withName: "health_combined_sync", expirationHandler: expire)
    })
    internal var readOutboxData: (URL) throws -> Data = { try Data(contentsOf: $0) }

    // Serializes the refresh snapshot, session epoch and all credential mutations.
    // Never invoke host callbacks, perform sync cleanup or take syncLock under this lock.
    private let tokenRefreshLock = OpenWearablesHealthSdkKeychain.credentialLock
    private var tokenRefreshCallbacks: [(TokenRefreshResult) -> Void] = []
    
    // MARK: - Auth Helpers
    
    internal var isApiKeyAuth: Bool {
        return apiKey != nil && accessToken == nil
    }
    
    internal var authCredential: String? {
        return accessToken ?? apiKey
    }
    
    internal var hasAuth: Bool {
        return authCredential != nil
    }
    
    private func bearerValue(_ token: String) -> String {
        return token.hasPrefix("Bearer ") ? token : "Bearer \(token)"
    }
    
    internal func applyAuth(to request: inout URLRequest) {
        if let token = accessToken {
            request.setValue(bearerValue(token), forHTTPHeaderField: "Authorization")
        } else if let key = apiKey {
            request.setValue(key, forHTTPHeaderField: "X-Open-Wearables-API-Key")
        }
    }
    
    internal func applyAuth(to request: inout URLRequest, credential: String) {
        if isApiKeyAuth {
            request.setValue(credential, forHTTPHeaderField: "X-Open-Wearables-API-Key")
        } else {
            request.setValue(bearerValue(credential), forHTTPHeaderField: "Authorization")
        }
    }
    
    // MARK: - Request Building
    
    /// Identifies the SDK build, OS and device class to server-side access logs.
    /// `UIDevice` is main-thread bound, so the OS version comes from `ProcessInfo`
    /// and the model from `uname`, both of which are safe to read from any thread.
    internal static let userAgent: String = {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var systemInfo = utsname()
        uname(&systemInfo)
        let model = withUnsafeBytes(of: &systemInfo.machine) { raw -> String in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return "OpenWearablesHealthSDK/\(sdkVersion) (iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion); \(model))"
    }()
    
    /// Builds a JSON POST carrying the headers every SDK request must have.
    ///
    /// The SDK version lives in the body as well, but a server cannot read it from a
    /// truncated request - which is exactly the case that needs attribution.
    /// `requestId` is reused across a 401 retry so both attempts can be correlated.
    internal func buildRequest(
        url: URL,
        method: String = "POST",
        credential: String?,
        requestId: String,
        outboxItemId: String? = nil,
        syncContext: SyncRequestContext? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(OpenWearablesHealthSDK.sdkVersion, forHTTPHeaderField: "X-Open-Wearables-SDK-Version")
        request.setValue("ios", forHTTPHeaderField: "X-Open-Wearables-SDK-Platform")
        request.setValue(OpenWearablesHealthSDK.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(requestId, forHTTPHeaderField: "X-Request-Id")
        if let outboxItemId = outboxItemId {
            request.setValue(outboxItemId, forHTTPHeaderField: "X-Open-Wearables-Outbox-Item")
        }
        if let syncContext = syncContext {
            request.setValue(syncContext.appState, forHTTPHeaderField: "X-Open-Wearables-App-State")
            request.setValue(syncContext.trigger.rawValue, forHTTPHeaderField: "X-Open-Wearables-Sync-Trigger")
        }
        if let credential = credential {
            applyAuth(to: &request, credential: credential)
        }
        return request
    }
    
    // MARK: - HealthKit State
    internal let healthStore = HKHealthStore()
    /// Tests only: answers the sync loop's crawl, head and anchor-capture
    /// queries in place of HealthKit.
    internal var sampleQueryOverride: HealthSampleQuerying?
    internal var session: URLSession!
    internal var foregroundSession: URLSession!
    /// Where a sync round continues after its upload finishes. Serial, so the
    /// rounds of a run stay ordered; see `uploadCombinedPayload`. Nothing on the
    /// main thread may ever block on it: loop code hops to main synchronously
    /// (`backgroundTimeRemainingIfInBackground`), so a main-side wait on this
    /// queue would deadlock.
    internal let syncContinuationQueue = DispatchQueue(label: "health_sync_continuation", qos: .utility)
    internal var trackedTypes: [HKSampleType] = []
    internal var backgroundChunkSize: Int = 100
    internal var recordsPerChunk: Int = 2000
    internal var deletionStoreCache: DeletionIndexStore?
    internal let deletionStoreLock = NSLock()
    internal var deletionQuerySucceededTypes: Set<String> = []
    
    // Debouncing
    private let syncDebounceQueue = DispatchQueue(label: "health_sync_debounce")
    
    // Sync flags
    private var isSyncing: Bool = false
    private let syncLock = NSLock()
    internal var fullSyncStartTime: Date?
    
    /// Identifies a single sync run. A cancelled run is never "un-cancelled": the next
    /// run gets a new generation, so a late callback from the previous one is discarded
    /// by its own checkpoint instead of racing a shared boolean.
    private var syncGeneration: Int = 0
    private var syncSessionEpoch = 0
    // Protected by syncLock. A reserved pass already covers observers arriving
    // between the previous generation's finish and the first fetch of the next.
    private final class ObserverPass {
        let epoch: Int
        var task: UIBackgroundTaskIdentifier = .invalid
        var waitingFinish: (() -> Void)?
        init(epoch: Int) { self.epoch = epoch }
    }
    private var pendingObserver: ObserverPass?
    private var runningObserver: ObserverPass?
    private var observerReserved = false
    private weak var backgroundOwner: BGTask?
    internal var observerPassRequested: Bool {
        syncLock.withLock { pendingObserver != nil }
    }
    /// Every generation up to and including this one has been cancelled.
    private var cancelledGeneration: Int = 0
    private var cancelRequestedAt: Date?
    
    /// How long a cancelled run may keep the sync slot before the next run takes it
    /// over. Only reached when a run is wedged (e.g. a HealthKit callback that never
    /// arrives); without it a single stuck run would block syncing until app restart.
    private static let cancelledSyncTakeoverDelay: TimeInterval = 60
    
    /// Whether a sync run currently owns the slot. Stays true after `cancelSync()`
    /// until that run unwinds, so a second loop cannot start on the same SyncState.
    internal var isSyncInProgress: Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        return isSyncing
    }
    
    /// What apps should show as "syncing". False as soon as cancel is requested,
    /// even if the outgoing run has not reached a checkpoint yet.
    internal var isSyncingVisible: Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        return isSyncing && cancelRequestedAt == nil
    }
    
    // Uploads owned by the sync path, keyed by request id. Tracked so cancellation can
    // target them instead of every task on the shared foreground session (which also
    // carries token refreshes and telemetry).
    private var syncUploadTasks: [String: URLSessionTask] = [:]
    private let syncUploadTasksLock = NSLock()
    
    /// Why the last upload cancellation was issued, so an `NSURLErrorCancelled` in the
    /// logs can be attributed instead of guessed.
    private var lastCancellation: (reason: String, at: Date)?
    
    /// Bumped on sign-in / sign-out so a late outbox callback cannot apply anchors
    /// or `fullDone` for a user who has already left.
    private var sessionEpoch: Int = 0
    // UserDefaults can synchronously notify observers. Do not hold the
    // store, sync or credential lock during publication or those callbacks.
    private let publicationLock = NSRecursiveLock()
    private var replacingSession = false
    
    private func bumpSessionEpoch() {
        publicationLock.withLock {
            replacingSession = true
            tokenRefreshLock.withLock { sessionEpoch += 1 }
        }
        endObserverAssertions(cancel: false)
        stopStaleRefreshBackoff()
    }

    internal func currentSessionEpoch() -> Int {
        tokenRefreshLock.withLock { sessionEpoch }
    }

    /// A later snapshot includes all earlier insertions. Fence publication
    /// against session changes after the expensive filter writes have finished.
    internal func checkpoint(user: String, types: Set<String>, epoch: Int,
                             generation: Int? = nil, publish: () -> Bool) -> Bool {
        guard user == userKey(), currentSessionEpoch() == epoch else { return false }
        let store = deletionStore()
        guard store.directory.lastPathComponent == user, store.checkpoint(types: types) else { return false }
        return publicationLock.withLock {
            guard !replacingSession, currentSessionEpoch() == epoch, userKey() == user else { return false }
            if let generation {
                let owned = syncLock.withLock {
                    isSyncing && syncGeneration == generation && syncSessionEpoch == epoch &&
                        generation > cancelledGeneration
                }
                guard owned else { return false }
            }
            return publish()
        }
    }
    
    // Outbox retry state
    internal var isRetryingOutbox = false
    internal var retryOutboxAfterSync = false
    internal let outboxRetryLock = NSLock()
    
    // Network monitoring
    private var networkMonitor: NWPathMonitor?
    private let networkMonitorQueue = DispatchQueue(label: "health_sync_network_monitor")
    private var wasDisconnected = false
    
    // Protected data monitoring
    private var protectedDataObserver: NSObjectProtocol?
    internal var pendingSyncAfterUnlock = false
    
    // Foreground monitoring (resume sync when app returns to foreground)
    private var foregroundObserver: NSObjectProtocol?

    // Per-user state (anchors)
    internal let defaults = UserDefaults(suiteName: "com.openwearables.healthsdk.state") ?? .standard

    /// Overrides the root the SDK keeps its on-disk state under. Production leaves this
    /// nil and resolves to Application Support; tests point it at a temporary directory
    /// so a test run cannot read or delete the state of the app hosting it.
    internal var stateDirectoryOverride: URL?

    /// Root for `outboxDir()` and `syncStateDir()`.
    internal func stateBaseDirectory() -> URL {
        if let stateDirectoryOverride = stateDirectoryOverride {
            return stateDirectoryOverride
        }
        let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        return base ?? FileManager.default.temporaryDirectory
    }

    // Observer queries
    internal var activeObserverQueries: [HKObserverQuery] = []

    // Background session
    internal let bgSessionId = "com.openwearables.healthsdk.upload.session"

    // BGTask identifiers
    internal let refreshTaskId  = "com.openwearables.healthsdk.task.refresh"
    internal let processTaskId  = "com.openwearables.healthsdk.task.process"

    internal static var bgCompletionHandler: (() -> Void)?

    // Background response data buffer. The background session is created with
    // `delegateQueue: nil`, so URLSession serializes the delegate callbacks that
    // mutate this and no external locking is needed.
    internal var backgroundDataBuffer: [Int: Data] = [:]

    // MARK: - API Endpoints
    
    internal var apiBaseUrl: String? {
        guard let host = host ?? OpenWearablesHealthSdkKeychain.getHost() else { return nil }
        let h = host.hasSuffix("/") ? String(host.dropLast()) : host
        return "\(h)/api/v1"
    }
    
    internal var syncEndpoint: URL? {
        guard let userId = userId else { return nil }
        guard let base = apiBaseUrl else { return nil }
        return URL(string: "\(base)/sdk/users/\(userId)/sync")
    }

    /// Connection resource deleted on sign out. Unlike `syncEndpoint` and
    /// `logsEndpoint` this one is not under `/sdk`.
    internal var disconnectEndpoint: URL? {
        guard let userId = userId else { return nil }
        guard let base = apiBaseUrl else { return nil }
        return URL(string: "\(base)/users/\(userId)/connections/apple")
    }

    /// Token-refresh URL. An absolute `tokenRefreshURL` from `configure` wins;
    /// otherwise `{host}/api/v1/token/refresh`. A stored override that is not a
    /// valid `http(s)` URL is treated as missing rather than falling back to the
    /// sync host (that would silently refresh against the wrong server).
    internal var tokenRefreshEndpoint: URL? {
        if let custom = OpenWearablesHealthSdkKeychain.getCustomRefreshUrl(), !custom.isEmpty {
            return Self.absoluteHTTPURL(from: custom)
        }
        guard let base = apiBaseUrl else { return nil }
        return URL(string: "\(base)/token/refresh")
    }

    internal static func absoluteHTTPURL(from string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }
    
    // MARK: - Init
    
    /// Cold-launch test seam without duplicate background task registrations.
    internal init(refreshSession: URLSession) {
        super.init()
        host = OpenWearablesHealthSdkKeychain.getHost()
        foregroundSession = refreshSession
    }

    private override init() {
        super.init()
        // Fresh BGTask processes never see `configure` before the first refresh.
        self.host = OpenWearablesHealthSdkKeychain.getHost()
        
        let bgCfg = URLSessionConfiguration.background(withIdentifier: bgSessionId)
        bgCfg.isDiscretionary = false
        bgCfg.waitsForConnectivity = true
        // Carries the drain of pre-0.14 outbox leftovers and nothing else. Serialize
        // them (one connection at a time instead of a parallel burst) and cap how long
        // a stale batch may linger in the system (default resource timeout is 7 days).
        bgCfg.httpMaximumConnectionsPerHost = 1
        bgCfg.timeoutIntervalForResource = 3600
        self.session = URLSession(configuration: bgCfg, delegate: self, delegateQueue: nil)
        
        let fgCfg = URLSessionConfiguration.default
        fgCfg.timeoutIntervalForRequest = 120
        fgCfg.timeoutIntervalForResource = 600
        fgCfg.waitsForConnectivity = false
        self.foregroundSession = URLSession(configuration: fgCfg, delegate: nil, delegateQueue: OperationQueue.main)

        if #available(iOS 13.0, *) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskId, using: nil) { [weak self] task in
                self?.handleAppRefresh(task: task as! BGAppRefreshTask)
            }
            BGTaskScheduler.shared.register(forTaskWithIdentifier: processTaskId, using: nil) { [weak self] task in
                self?.handleProcessing(task: task as! BGProcessingTask)
            }
        }
    }
    
    // MARK: - Public API: Background Completion Handler
    
    /// Set the background URL session completion handler (call from AppDelegate).
    ///
    /// Only reached while draining outbox items written by an SDK version before 0.14.
    /// Sync uploads run on the foreground session and an interrupted round is rebuilt
    /// from HealthKit, so on an install that never wrote an outbox item the background
    /// session stays idle and this handler is never invoked.
    public static func setBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        bgCompletionHandler = handler
    }
    
    // MARK: - Public API: Configure
    
    /// Initialize the SDK with the backend host URL.
    /// This also restores previously tracked types and auto-resumes sync if it was active.
    ///
    /// - Parameters:
    ///   - host: Base host for the data-sync API (`{host}/api/v1/...`).
    ///   - tokenRefreshURL: Optional absolute URL used to refresh the access
    ///     token (`POST {"refresh_token"}` → `{"access_token","refresh_token"}`).
    ///     When omitted or empty, the SDK uses `{host}/api/v1/token/refresh`
    ///     and clears any previously stored override. Pass this on every
    ///     `configure` call when the auth/mint server is not the sync host —
    ///     the value is persisted so a background `BGTask` in a fresh process
    ///     can refresh before `configure` runs again.
    ///   - remoteSyncLoggingEnabled: Optional override for remote `/logs` upload.
    ///     When omitted, the persisted setting is unchanged; it defaults to off.
    public func configure(host: String, tokenRefreshURL: String? = nil, remoteSyncLoggingEnabled: Bool? = nil) {
        OpenWearablesHealthSdkKeychain.clearKeychainIfReinstalled()
        
        self.host = host
        OpenWearablesHealthSdkKeychain.saveHost(host)
        OpenWearablesHealthSdkKeychain.saveCustomRefreshUrl(tokenRefreshURL)
        if let remoteSyncLoggingEnabled = remoteSyncLoggingEnabled {
            self.remoteSyncLoggingEnabled = remoteSyncLoggingEnabled
        }
        
        if let storedTypes = OpenWearablesHealthSdkKeychain.getTrackedTypes() {
            self.trackedTypes = mapTypesFromStrings(storedTypes)
            logMessage("Restored \(trackedTypes.count) tracked types")
        }
        
        if let tokenRefreshURL = OpenWearablesHealthSdkKeychain.getCustomRefreshUrl() {
            logMessage("Configured: host=\(host), tokenRefreshURL=\(tokenRefreshURL)")
        } else {
            logMessage("Configured: host=\(host)")
        }
        
        if OpenWearablesHealthSdkKeychain.isSyncActive() && OpenWearablesHealthSdkKeychain.hasSession() && !trackedTypes.isEmpty {
            logMessage("Auto-restoring background sync...")
            DispatchQueue.main.async { [weak self] in
                self?.autoRestoreSync()
            }
        }
    }
    
    // MARK: - Public API: Authentication
    
    /// Sign in with user credentials. Provide either (accessToken + refreshToken) or apiKey.
    public func signIn(userId: String, accessToken: String?, refreshToken: String?, apiKey: String?) {
        let hasTokens = accessToken != nil && refreshToken != nil
        let hasApiKey = apiKey != nil
        
        guard hasTokens || hasApiKey else {
            logMessage("signIn error: Provide (accessToken + refreshToken) or (apiKey)")
            return
        }
        
        bumpSessionEpoch()
        clearSyncSession()
        resetAllAnchors()
        clearOutbox()
        
        tokenRefreshLock.withLock {
            // Also fence requests started during cleanup, while the old user was
            // still needed to locate their anchors (even on same-user sign-in).
            sessionEpoch += 1
            OpenWearablesHealthSdkKeychain.saveCredentials(
                userId: userId, accessToken: accessToken, refreshToken: refreshToken
            )
            if let apiKey {
                OpenWearablesHealthSdkKeychain.saveApiKey(apiKey)
            }
        }
        publicationLock.withLock { replacingSession = false }
        stopStaleRefreshBackoff()
        if apiKey != nil {
            logMessage("API key saved")
        }

        let authMode = hasTokens ? "token" : "apiKey"
        logMessage("Signed in: userId=\(userId), mode=\(authMode)")
    }
    
    /// Total budget for preparing and sending the sign-out disconnect. Shorter than
    /// the session default, because the user has just signed out and the app may be
    /// dismissed moments later - a request that has not landed by then never will.
    internal static var disconnectTimeout: TimeInterval = 10
    
    /// Tells the backend the user deliberately disconnected, so the connection is not
    /// left looking healthy with a `last_synced_at` that never moves again.
    ///
    /// Best effort by design. The request is built while the credential is still in the
    /// Keychain and handed to the session before `signOut` clears it, so the in-flight
    /// request keeps working from the header it already carries. Nothing about signing
    /// out locally depends on the outcome, and the task is deliberately not registered
    /// as a sync upload so the `cancelSync()` in `signOut` does not cancel it.
    ///
    /// Revoked HealthKit permission and app deletion cannot be reported this way; only
    /// a deliberate sign out reaches here.
    internal func notifyBackendOfDisconnect() {
        guard let endpoint = disconnectEndpoint, let credential = authCredential else {
            logMessage("Disconnect not sent - no session")
            return
        }
        
        let preparationStartedAt = Date()
        let completionLock = NSLock()
        var preparationCompleted = false
        let completePreparation: (String?, Bool) -> Void = { [weak self] preparedCredential, timedOut in
            guard let self = self else { return }
            completionLock.lock()
            if preparationCompleted {
                completionLock.unlock()
                return
            }
            preparationCompleted = true
            completionLock.unlock()

            if timedOut {
                self.logDiagnostic("Disconnect not sent - credential refresh timed out")
                return
            }
            guard let preparedCredential = preparedCredential else { return }

            let remainingTimeout = Self.disconnectTimeout - Date().timeIntervalSince(preparationStartedAt)
            guard remainingTimeout > 0 else {
                self.logDiagnostic("Disconnect not sent - credential refresh timed out")
                return
            }
            
            var request = self.buildRequest(
                url: endpoint,
                method: "DELETE",
                credential: preparedCredential,
                requestId: UUID().uuidString
            )
            request.timeoutInterval = remainingTimeout
            
            self.foregroundSession.dataTask(with: request) { [weak self] _, response, error in
                guard let self = self else { return }
                if let error = error {
                    self.logDiagnostic("Disconnect failed: \(error.localizedDescription)")
                    return
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200...299).contains(status) {
                    self.logMessage("Disconnect reported to backend")
                } else {
                    self.logDiagnostic("Disconnect rejected: HTTP \(status)")
                }
            }.resume()
        }

        DispatchQueue.global().asyncAfter(deadline: .now() + Self.disconnectTimeout) {
            completePreparation(nil, true)
        }
        prepareCredentialForAuthenticatedRequest(
            credential: credential,
            allowCredentialAfterSessionChange: true
        ) { preparedCredential in
            completePreparation(preparedCredential, false)
        }
    }
    
    /// Sign out - reports the disconnect, cancels sync, clears all state.
    public func signOut() {
        logMessage("Signing out")
        
        // Before anything clears the credential that authenticates it.
        notifyBackendOfDisconnect()
        
        bumpSessionEpoch()
        cancelSync()
        stopBackgroundDelivery()
        stopNetworkMonitoring()
        stopProtectedDataMonitoring()
        stopForegroundMonitoring()
        cancelAllBGTasks()
        resetAllAnchors()
        clearSyncSession()
        clearOutbox()
        clearDeletionIndex()
        OpenWearablesHealthSdkKeychain.clearAll()
        publicationLock.withLock { replacingSession = false }
        
        logMessage("Sign out complete - all sync state reset")
    }
    
    /// Update tokens (e.g., after external token refresh).
    public func updateTokens(accessToken: String, refreshToken: String?) {
        tokenRefreshLock.withLock {
            OpenWearablesHealthSdkKeychain.updateTokens(accessToken: accessToken, refreshToken: refreshToken)
        }
        stopStaleRefreshBackoff()
        logMessage("Tokens updated")
        retryOutboxIfPossible()
    }
    
    /// Restore a previously saved session. Returns userId if restored, nil otherwise.
    public func restoreSession() -> String? {
        if OpenWearablesHealthSdkKeychain.hasSession(),
           let userId = OpenWearablesHealthSdkKeychain.getUserId() {
            logMessage("Session restored: userId=\(userId)")
            return userId
        }
        return nil
    }
    
    /// Whether a valid session exists in the Keychain.
    public var isSessionValid: Bool {
        return OpenWearablesHealthSdkKeychain.hasSession()
    }
    
    // MARK: - Public API: HealthKit Authorization
    
    /// Request HealthKit read authorization for the given health data types.
    ///
    /// ```swift
    /// sdk.requestAuthorization(types: [.steps, .heartRate, .sleep]) { granted in
    ///     print("Authorization granted: \(granted)")
    /// }
    /// ```
    public func requestAuthorization(types: [HealthDataType], completion: @escaping (Bool) -> Void) {
        self.trackedTypes = mapTypes(types)
        OpenWearablesHealthSdkKeychain.saveTrackedTypes(types.map { $0.rawValue })
        
        logMessage("Requesting auth for \(trackedTypes.count) types")
        
        requestAuthorizationInternal { ok in
            completion(ok)
        }
    }
    
    /// Request HealthKit read authorization using raw string identifiers.
    @available(*, deprecated, message: "Use requestAuthorization(types: [HealthDataType], completion:) instead")
    public func requestAuthorization(types: [String], completion: @escaping (Bool) -> Void) {
        let healthTypes = types.compactMap { HealthDataType(rawValue: $0) }
        requestAuthorization(types: healthTypes, completion: completion)
    }
    
    // MARK: - Public API: Sync
    
    /// Computes the earliest date to sync from, based on persisted `syncDaysBack`.
    /// Returns the start of the day (midnight local time) that many days ago,
    /// or `nil` if full sync (no limit) is configured.
    internal func syncStartDate() -> Date? {
        let daysBack = OpenWearablesHealthSdkKeychain.getSyncDaysBack()
        guard daysBack > 0 else { return nil }
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        return calendar.date(byAdding: .day, value: -daysBack, to: startOfToday) ?? startOfToday
    }
    
    /// Start background sync (registers HealthKit observers, schedules BG tasks, triggers initial sync).
    ///
    /// - Parameters:
    ///   - syncDaysBack: How many days back to sync. Syncs from the start of the day
    ///     that many days ago (inclusive). When `nil` (the default), syncs all available history.
    ///   - completion: Called with `true` if sync started successfully.
    public func startBackgroundSync(syncDaysBack: Int? = nil, completion: @escaping (Bool) -> Void) {
        if let days = syncDaysBack {
            OpenWearablesHealthSdkKeychain.saveSyncDaysBack(days)
            logMessage("Sync days back set to \(days)")
        }
        guard userId != nil, hasAuth else {
            logMessage("Cannot start sync: not signed in")
            completion(false)
            return
        }
        
        startBackgroundDelivery()
        startNetworkMonitoring()
        startProtectedDataMonitoring()
        startForegroundMonitoring()
        
        initialSyncKickoff { started in
            if started {
                self.logMessage("Sync started")
            } else {
                self.logMessage("Sync failed to start")
            }
        }
        
        scheduleAppRefresh()
        scheduleProcessing()
        
        let canStart = HKHealthStore.isHealthDataAvailable() &&
                      self.syncEndpoint != nil &&
                      self.hasAuth &&
                      !self.trackedTypes.isEmpty
        
        if canStart {
            OpenWearablesHealthSdkKeychain.setSyncActive(true)
        }
        
        completion(canStart)
    }
    
    /// Stop background sync.
    public func stopBackgroundSync() {
        cancelSync()
        stopBackgroundDelivery()
        stopNetworkMonitoring()
        stopProtectedDataMonitoring()
        stopForegroundMonitoring()
        cancelAllBGTasks()
        OpenWearablesHealthSdkKeychain.setSyncActive(false)
    }
    
    /// Whether sync is currently active.
    public var isSyncActive: Bool {
        return OpenWearablesHealthSdkKeychain.isSyncActive()
    }
    
    /// Get the current sync status.
    public func getSyncStatus() -> [String: Any] {
        return getSyncStatusDict()
    }
    
    /// Resume an interrupted sync session.
    /// - Parameter completion: Called with `true` when the resumed sync finishes.
    ///   Invoked on an internal queue, not the main queue — dispatch to main for UI work.
    public func resumeSync(completion: @escaping (Bool) -> Void) {
        guard hasResumableSyncSession() else {
            completion(false)
            return
        }
        
        syncAll(fullExport: false, trigger: .resume) {
            completion(true)
        }
    }
    
    /// Reset all sync anchors - forces full re-export on next sync.
    public func resetAnchors() {
        resetAllAnchors()
        clearSyncSession()
        clearOutbox()
        logMessage("Anchors reset - will perform full sync on next sync")
        
        if OpenWearablesHealthSdkKeychain.isSyncActive() && self.hasAuth {
            logMessage("Triggering full export after reset...")
            self.syncAll(fullExport: true, trigger: .reset) {
                self.logMessage("Full export after reset completed")
            }
        }
    }
    
    /// Get stored credentials.
    public func getStoredCredentials() -> [String: Any?] {
        return [
            "userId": OpenWearablesHealthSdkKeychain.getUserId(),
            "accessToken": OpenWearablesHealthSdkKeychain.getAccessToken(),
            "refreshToken": OpenWearablesHealthSdkKeychain.getRefreshToken(),
            "apiKey": OpenWearablesHealthSdkKeychain.getApiKey(),
            "host": OpenWearablesHealthSdkKeychain.getHost(),
            "tokenRefreshURL": OpenWearablesHealthSdkKeychain.getCustomRefreshUrl(),
            "isSyncActive": OpenWearablesHealthSdkKeychain.isSyncActive()
        ]
    }
    
    // MARK: - Internal: Auto Restore
    
    private func autoRestoreSync() {
        guard userId != nil, hasAuth else {
            logMessage("Cannot auto-restore: no session")
            return
        }
        
        startBackgroundDelivery()
        startNetworkMonitoring()
        startProtectedDataMonitoring()
        startForegroundMonitoring()
        scheduleAppRefresh()
        scheduleProcessing()
        
        // Resume when there is a session with progress, but also when the initial
        // full export never completed (e.g. it was interrupted before its first
        // successful upload - such a session has no progress to detect).
        let fullDone = defaults.bool(forKey: fullDoneKey())
        if hasResumableSyncSession() || !fullDone {
            logMessage("Found interrupted sync, will resume...")
            syncAll(fullExport: false, trigger: .restore) {
                self.logMessage("Resumed sync completed")
            }
        }
        
        logMessage("Background sync auto-restored")
    }

    // MARK: - Internal: Authorization
    
    internal func requestAuthorizationInternal(completion: @escaping (Bool) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        
        let readTypes = Set(typesForAuthorization())
        logMessage("Requesting read-only auth for \(readTypes.count) types")
        
        healthStore.requestAuthorization(toShare: nil, read: readTypes) { ok, _ in
            DispatchQueue.main.async { completion(ok) }
        }
    }
    
    internal func getAuthCredential() -> String? {
        return authCredential
    }
    
    internal func getQueryableTypes() -> [HKSampleType] {
        // Blood pressure is synced from the systolic and diastolic samples.
        // Food stays here: the correlation is queried for the parent meal, but
        // HealthKit refuses it in requestAuthorization (see typesForAuthorization).
        // Workout routes ride on the workout (`fetchWorkoutRoutes`), never as records.
        let disallowedIdentifiers: Set<String> = [
            HKCorrelationTypeIdentifier.bloodPressure.rawValue,
            HKSeriesType.workoutRoute().identifier
        ]
        
        return trackedTypes.filter { type in
            !disallowedIdentifiers.contains(type.identifier)
        }
    }

    /// Types safe to pass to `HKHealthStore.requestAuthorization`.
    ///
    /// `HKCorrelationTypeIdentifierFood` (and blood pressure, already dropped by
    /// `getQueryableTypes`) cannot be authorized directly. HealthKit throws
    /// `NSInvalidArgumentException` if they are in the read set. Read access to a
    /// food correlation comes from the dietary quantity types it contains.
    /// The workout route type is not queried on its own but still needs read access.
    internal func typesForAuthorization() -> [HKSampleType] {
        getQueryableTypes().filter { type in
            type.identifier != HKCorrelationTypeIdentifier.food.rawValue
        } + trackedTypes.filter { $0.identifier == HKSeriesType.workoutRoute().identifier }
    }

    // MARK: - Internal: Sync
    
    internal func syncAll(fullExport: Bool, trigger: SyncTrigger, completion: @escaping () -> Void) {
        guard !trackedTypes.isEmpty else { completion(); return }

        guard self.hasAuth else {
            self.logMessage("No auth credential for sync")
            completion()
            return
        }
        self.collectAllData(fullExport: fullExport, isBackground: false, trigger: trigger, completion: completion)
    }
    
    internal func triggerCombinedSync() {
        _ = requestObserverPass(debounce: true)
    }

    /// Publish the demand before entering UIKit. If the owner finishes during
    /// begin(), defer its release until acquisition resolves. Neither UIKit
    /// nor completion handlers run under syncLock, even for inline expiration.
    private func requestObserverPass(debounce: Bool) -> Int? {
        let epoch = currentSessionEpoch()
        let pass = ObserverPass(epoch: epoch)
        syncLock.lock()
        guard pendingObserver == nil, !observerReserved,
              !isSyncing || (cancelRequestedAt == nil && syncSessionEpoch == epoch) else {
            syncLock.unlock()
            return nil
        }
        pendingObserver = pass
        syncLock.unlock()

        let task = observerBackgroundTasks.begin { [weak self, weak pass] in
            if let pass { self?.expireObserver(pass) }
        }
        let current = currentSessionEpoch()
        syncLock.lock()
        let resume = pass.waitingFinish
        pass.waitingFinish = nil
        guard pendingObserver === pass, epoch == current, task != .invalid else {
            if pendingObserver === pass { pendingObserver = nil }
            syncLock.unlock()
            if task != .invalid { observerBackgroundTasks.end(task) }
            resume?()
            return nil
        }
        pass.task = task
        let busy = isSyncing
        syncLock.unlock()
        resume?()
        if busy { return nil }
        if !debounce { return startObserver(pass) }
        syncDebounceQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, let generation = self.startObserver(pass) else { return }
            self.runObserver(generation)
        }
        return nil
    }

    private func startObserver(_ pass: ObserverPass) -> Int? {
        let epoch = currentSessionEpoch()
        return syncLock.withLock {
            guard pendingObserver === pass, !isSyncing, pass.epoch == epoch else { return nil }
            return claimRunLocked(epoch: epoch, observer: pass)
        }
    }

    private func runObserver(_ generation: Int) {
        // The assertion belongs to the slot. Every exit releases it in finishSync.
        collectDataForRun(generation: generation, fullExport: false, isBackground: false,
                          trigger: .healthKitObserver, completion: {})
    }

    private func expireObserver(_ pass: ObserverPass) {
        syncLock.lock()
        var tasks: [URLSessionTask] = []
        if pendingObserver === pass {
            pendingObserver = nil
        } else if runningObserver === pass {
            runningObserver = nil
            observerReserved = false
            cancelledGeneration = syncGeneration
            cancelRequestedAt = Date()
            tasks = expiringUploadsLocked()
        } else {
            syncLock.unlock()
            return
        }
        let task = pass.task
        syncLock.unlock()
        if task != .invalid { observerBackgroundTasks.end(task) }
        tasks.forEach { $0.cancel() }
    }

    /// Snapshot while the slot still belongs to the expiring owner. A delayed
    /// expiration must never cancel uploads of the next generation.
    private func expiringUploadsLocked() -> [URLSessionTask] {
        let tasks = syncUploadTasksLock.withLock { Array(syncUploadTasks.values) }
        if !tasks.isEmpty { lastCancellation = ("backgroundExpiration", Date()) }
        return tasks
    }

    internal func expireBackgroundSync(_ owner: BGTask) {
        let tasks = syncLock.withLock { backgroundOwner === owner ? expiringUploadsLocked() : [] }
        tasks.forEach { $0.cancel() }
    }

    internal func collectAllData(
        fullExport: Bool,
        isBackground: Bool,
        trigger: SyncTrigger,
        background: BGTask? = nil,
        completion: @escaping () -> Void
    ) {
        let run = trigger == .healthKitObserver ? requestObserverPass(debounce: false) : beginSyncRun(background: background)
        guard let generation = run else {
            logMessage("Sync in progress, skipping")
            completion()
            return
        }
        collectDataForRun(generation: generation, fullExport: fullExport, isBackground: isBackground,
                          trigger: trigger, completion: completion)
    }

    private func collectDataForRun(
        generation: Int, fullExport: Bool, isBackground: Bool, trigger: SyncTrigger,
        completion: @escaping () -> Void
    ) {
        guard !isSyncCancelled(generation: generation) else {
            finishSync(generation: generation, completion: completion)
            return
        }
        
        guard HKHealthStore.isHealthDataAvailable() else {
            logMessage("HealthKit not available")
            finishSync(generation: generation, completion: completion)
            return
        }
        
        guard self.authCredential != nil, let endpoint = self.syncEndpoint else {
            logMessage("No auth credential or endpoint")
            finishSync(generation: generation, completion: completion)
            return
        }
        
        let queryableTypes = getQueryableTypes()
        guard !queryableTypes.isEmpty else {
            logMessage("No queryable types")
            finishSync(generation: generation, completion: completion)
            return
        }
        
        let typeNames = queryableTypes.map { shortTypeName($0.identifier) }.joined(separator: ", ")
        logMessage("Types to sync (\(queryableTypes.count)): \(typeNames)")
        
        // Maintenance retains the session for replacement upload attribution.
        // A kill or cancellation there leaves a drained session on disk. Close
        // that session before choosing the next mode, including initial kickoff.
        var existingState = loadSyncState()
        let drained = existingState.map { state in
            queryableTypes.allSatisfy { state.completedTypes.contains($0.identifier) }
        } ?? false
        if drained {
            guard finalizeSyncState(generation: generation) else {
                finishSync(generation: generation, completion: completion)
                return
            }
            existingState = nil
        }
        let fullDone = defaults.bool(forKey: fullDoneKey())

        let effectiveFullExport: Bool
        if let state = existingState, state.fullExport {
            effectiveFullExport = true
        } else if !fullDone {
            effectiveFullExport = true
        } else {
            effectiveFullExport = fullExport && !drained
        }
        if effectiveFullExport && !fullExport {
            logMessage("Escalating to full export (initial export not completed yet)")
        }
        
        if let state = existingState, state.fullExport == effectiveFullExport {
            if state.hasProgress {
                logMessage("Resuming sync (fullExport: \(effectiveFullExport), \(state.totalSentCount) already sent, \(state.completedTypes.count) types done)")
            } else {
                logMessage("Continuing sync session (fullExport: \(effectiveFullExport), no progress yet)")
            }
        } else {
            if let state = existingState {
                logMessage("Replacing session (fullExport: \(state.fullExport)) - starting streaming sync (fullExport: \(effectiveFullExport))")
            } else {
                logMessage("Starting streaming sync (fullExport: \(effectiveFullExport), \(queryableTypes.count) types)")
            }
            let newState = startNewSyncState(fullExport: effectiveFullExport, types: queryableTypes, generation: generation)
            guard loadSyncState()?.sessionId == newState.sessionId else {
                finishSync(generation: generation, completion: completion)
                return
            }
        }
        
        let syncStartTime = Date()
        
        let startRoundRobin: () -> Void = { [weak self] in
            guard let self = self else { return }
            if effectiveFullExport {
                self.fullSyncStartTime = syncStartTime
            }
            self.processTypesRoundRobin(
                types: queryableTypes,
                fullExport: effectiveFullExport,
                endpoint: endpoint,
                isBackground: isBackground,
                trigger: trigger,
                generation: generation
            ) { [weak self] allTypesCompleted in
                guard let self = self else { return }
                
                if effectiveFullExport && !allTypesCompleted {
                    let durationMs = Int(Date().timeIntervalSince(syncStartTime) * 1000)
                    let state = self.loadSyncState()
                    for type in queryableTypes {
                        let typeId = type.identifier
                        if !(state?.completedTypes.contains(typeId) ?? false) {
                            let recordCount = state?.typeProgress[typeId]?.sentCount ?? 0
                            if recordCount > 0 {
                                self.sendTypeEndLog(type: typeId, success: false, recordCount: recordCount, durationMs: durationMs)
                            }
                        }
                    }
                }
                
                // Resuming an already drained session can reach here synchronously on main.
                self.syncContinuationQueue.async {
                    let finish = {
                        self.finishSync(generation: generation, completion: completion)
                    }
                    guard !self.isSyncCancelled(generation: generation) else {
                        finish()
                        return
                    }
                    guard allTypesCompleted else {
                        self.logMessage("Sync incomplete - will resume remaining types later")
                        self.deletionStore().flush()
                        finish()
                        return
                    }
                    // Keep day resends in this session until maintenance finishes.
                    self.runDeletionMaintenance(
                        types: queryableTypes, endpoint: endpoint, generation: generation, trigger: trigger
                    ) {
                        if !self.isSyncCancelled(generation: generation) {
                            self.finalizeSyncState(generation: generation)
                        }
                        finish()
                    }
                }
            }
        }
        
        if effectiveFullExport {
            let startDate = syncStartDate()
            let endDate = Date()
            // Counts come from SyncState (already sent), not a HealthKit scan — that
            // scan was the CPU/thermal spike on sync start. Fresh sessions report 0.
            var typeCounts: [String: Int] = [:]
            if let state = existingState {
                for type in queryableTypes {
                    typeCounts[type.identifier] = state.typeProgress[type.identifier]?.sentCount ?? 0
                }
            }
            sendSyncStartLog(types: queryableTypes, typeCounts: typeCounts, startDate: startDate, endDate: endDate) {
                startRoundRobin()
            }
        } else {
            startRoundRobin()
        }
    }
    
    // MARK: - Round-Robin Sync Orchestration
    
    private class RoundRobinState {
        var olderThanCursors: [String: Date] = [:]
        var anchorCursors: [String: HKQueryAnchor] = [:]
        var completedTypes: Set<String> = []
        /// Lower bound for each unfinished type's "head" stream (arrivals since
        /// the session began), so new data flows while the backfill crawls.
        var headBound: Date?
        /// Sync run this state belongs to, so late callbacks can tell whether they are stale.
        let generation: Int
        /// Whether the caller already knows it runs in the background (BG tasks do).
        let declaredBackground: Bool
        /// What started this run; sent with every upload.
        let trigger: SyncTrigger

        init(generation: Int, declaredBackground: Bool, trigger: SyncTrigger) {
            self.generation = generation
            self.declaredBackground = declaredBackground
            self.trigger = trigger
        }
    }
    
    /// Chunk size for the next round.
    ///
    /// Call sites are an unreliable source: observer-driven syncs, unlock resumes and
    /// network resumes all run with `isBackground: false` while the app is suspended
    /// or about to be, and a 2000-record round is ~1.3 MB - too much for a ~30s task
    /// assertion. Re-checked every round because the app can change state mid-sync.
    private func currentChunkLimit(declaredBackground: Bool) -> Int {
        let inBackground = declaredBackground || backgroundTimeRemainingIfInBackground() != nil
        return inBackground ? backgroundChunkSize : recordsPerChunk
    }
    
    private func processTypesRoundRobin(
        types: [HKSampleType],
        fullExport: Bool,
        endpoint: URL,
        isBackground: Bool,
        trigger: SyncTrigger,
        generation: Int,
        completion: @escaping (Bool) -> Void
    ) {
        let rrState = RoundRobinState(generation: generation, declaredBackground: isBackground, trigger: trigger)
        
        // Bound the concurrent head stream to arrivals since the session began,
        // minus a margin for interval samples straddling the boundary (a sleep or
        // workout that started before the session and ends inside it). Never bound
        // below syncStartDate - the configured range must still be respected.
        let headBound = (loadSyncState()?.createdAt ?? Date()).addingTimeInterval(-48 * 3600)
        rrState.headBound = syncStartDate().map { max(headBound, $0) } ?? headBound
        
        let resumeInfo = getResumeCursors()
        // A new live trigger also polls types drained before a partial pause.
        // Full exports already poll those alongside their unfinished crawls.
        if fullExport { rrState.completedTypes = resumeInfo.completedTypes }
        rrState.olderThanCursors = resumeInfo.olderThanCursors
        for (id, data) in resumeInfo.anchorDataCursors {
            if let anchor = try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data) {
                rrState.anchorCursors[id] = anchor
            }
        }
        
        if !fullExport {
            let fullDone = defaults.bool(forKey: fullDoneKey())
            for type in types where !rrState.completedTypes.contains(type.identifier) && rrState.anchorCursors[type.identifier] == nil {
                if let anchor = loadAnchor(for: type) {
                    rrState.anchorCursors[type.identifier] = anchor
                } else if !fullDone {
                    logMessage("\(shortTypeName(type.identifier)): no anchor and full export not completed - skipping incremental for this type")
                    rrState.completedTypes.insert(type.identifier)
                }
            }
        }
        
        processNextRound(
            types: types, fullExport: fullExport, endpoint: endpoint,
            rrState: rrState, completion: completion
        )
    }
    
    // MARK: - Round result for accumulating fetched data
    
    private struct TypeRoundResult {
        let type: HKSampleType
        let samples: [HKSample]
        let count: Int
        let nextOlderThan: Date?
        let newAnchor: HKQueryAnchor?
        let anchorData: Data?
        let isDone: Bool
        let isIncremental: Bool
    }
    
    // MARK: - Round-Robin with combined payloads
    
    private func processNextRound(
        types: [HKSampleType], fullExport: Bool, endpoint: URL,
        rrState: RoundRobinState,
        completion: @escaping (Bool) -> Void
    ) {
        if isSyncCancelled(generation: rrState.generation) {
            logMessage("Sync cancelled - stopping round-robin")
            completion(false)
            return
        }
        
        let incompleteTypes = types.filter { !rrState.completedTypes.contains($0.identifier) }
        if incompleteTypes.isEmpty {
            completion(true)
            return
        }
        
        let chunkLimit = currentChunkLimit(declaredBackground: rrState.declaredBackground)

        // During the initial full export, types whose backfill already completed
        // keep flushing new samples via anchored incremental queries in the same
        // rounds, so the history crawl does not block incremental sync.
        var roundTypes = incompleteTypes
        if fullExport {
            for type in types where rrState.completedTypes.contains(type.identifier) && rrState.anchorCursors[type.identifier] == nil {
                if let anchor = loadAnchor(for: type) {
                    rrState.anchorCursors[type.identifier] = anchor
                }
            }
            roundTypes += types.filter {
                rrState.completedTypes.contains($0.identifier) && rrState.anchorCursors[$0.identifier] != nil
            }
        }

        // Every unfinished type also runs a head-channel fetch in a full-export
        // round, so the per-fetch share of the chunk budget divides across
        // channels, not just types - otherwise a round can upload ~2x its limit.
        let headChannelCount = fullExport ? incompleteTypes.count : 0
        let perTypeLimit = max(1, chunkLimit / (roundTypes.count + headChannelCount))

        // Phase 1: Fetch one chunk from each type (no network yet)
        fetchTypesInRound(
            types: roundTypes, index: 0, fullExport: fullExport,
            chunkLimit: perTypeLimit, rrState: rrState, accumulated: []
        ) { [weak self] success, results in
            guard let self = self else { completion(false); return }
            if !success { completion(false); return }
            if self.isSyncCancelled(generation: rrState.generation) {
                completion(false)
                return
            }
            
            // Update cursors. An incremental fetch advances its anchor even when
            // it drained the type: completed types are fetched again every round
            // until the whole export finishes, and an anchor left behind made
            // each of those rounds re-send the same samples (FRO-6571).
            for result in results where result.isIncremental || !result.isDone {
                if result.isIncremental {
                    if let anchor = result.newAnchor {
                        rrState.anchorCursors[result.type.identifier] = anchor
                    }
                } else {
                    // A finished crawl parks its cursor at `.distantPast` (see
                    // `crawlCursor`); a nil write here would reset a
                    // head-draining type back to the newest.
                    if let nextOlderThan = result.nextOlderThan {
                        rrState.olderThanCursors[result.type.identifier] = nextOlderThan
                    }
                    // An unfinished type's anchorCursor holds its head stream,
                    // which keeps advancing while the crawl runs.
                    if let anchor = result.newAnchor {
                        rrState.anchorCursors[result.type.identifier] = anchor
                    }
                }
            }
            
            // Empty crawls still need completeExportedTypes to commit the head anchor.
            for result in results where result.samples.isEmpty && result.isDone && result.isIncremental {
                guard self.updateTypeProgress(
                    typeIdentifier: result.type.identifier, sentInChunk: 0, isComplete: true,
                    anchorData: result.anchorData, generation: rrState.generation
                ) else {
                    completion(false)
                    return
                }
                rrState.completedTypes.insert(result.type.identifier)
            }

            // Phase 2: Build combined payload from all types that returned data
            let withData = results.filter { !$0.samples.isEmpty }
            let allSamples = withData.flatMap { $0.samples }
            
            // Full-export types whose crawl and head stream both drained in this
            // round are completed below at their drained head-stream anchor.
            // Incremental results already carry the new anchor from their query.
            let doneForCompletion = results.filter { $0.isDone && !$0.isIncremental }
            
            if allSamples.isEmpty {
                if fullExport && !doneForCompletion.isEmpty {
                    self.completeExportedTypes(results: doneForCompletion, index: 0, rrState: rrState) { captureOk in
                        guard captureOk else { completion(false); return }
                        self.processNextRound(
                            types: types, fullExport: fullExport, endpoint: endpoint,
                            rrState: rrState, completion: completion
                        )
                    }
                } else {
                    self.processNextRound(
                        types: types, fullExport: fullExport, endpoint: endpoint,
                        rrState: rrState, completion: completion
                    )
                }
                return
            }
            
            guard let freshCredential = self.authCredential else {
                self.logMessage("No auth credential available for upload")
                completion(false)
                return
            }
            
            // When the app runs in the background it lives on a ~30s task assertion.
            // Don't start an upload that almost certainly cannot finish before
            // expiration. The margin is deliberately small (a chunk upload takes
            // ~1-3s) to use as much of the background window as possible: cursors
            // and anchors only advance on a server 2xx, so even if the very last
            // upload gets cut by expiration the batch is simply re-sent (and
            // deduplicated server-side) when the sync resumes.
            if let remaining = self.backgroundTimeRemainingIfInBackground(), remaining < 5 {
                self.logMessage("Background time low (\(Int(remaining))s left) - pausing sync before next upload")
                completion(false)
                return
            }
            
            self.fetchFoodChildIds(forLooseDietaryIn: allSamples) { [weak self] knownFoodChildIds in
                guard let self = self else { completion(false); return }
                if self.isSyncCancelled(generation: rrState.generation) {
                    completion(false)
                    return
                }

                self.fetchWorkoutRoutes(for: allSamples) { [weak self] workoutRoutes in
                    guard let self = self else { completion(false); return }
                    if self.isSyncCancelled(generation: rrState.generation) {
                        completion(false)
                        return
                    }

                    let payload = self.buildCombinedPayload(
                        samples: allSamples, knownFoodChildIds: knownFoodChildIds, workoutRoutes: workoutRoutes
                    )
                    // The actual app state, not `declaredBackground`: observer and resume
                    // syncs are declared foreground but usually run while suspended.
                    let syncContext = SyncRequestContext(
                        inBackground: self.backgroundTimeRemainingIfInBackground() != nil,
                        trigger: rrState.trigger
                    )

                    self.uploadCombinedPayload(
                        payload: payload, endpoint: endpoint, credential: freshCredential,
                        generation: rrState.generation, syncContext: syncContext
                    ) { [weak self] sendSuccess in
                        guard let self = self else { completion(false); return }
                        if !sendSuccess { completion(false); return }
                        if self.isSyncCancelled(generation: rrState.generation) {
                            completion(false)
                            return
                        }

                        // Phase 3: Update progress for all types that had data
                        var progressSaved = true
                        for result in withData {
                            self.recordSyncedSamples(type: result.type, samples: result.samples, generation: rrState.generation)
                            let saved: Bool
                            if result.isIncremental {
                                saved = self.updateTypeProgress(
                                    typeIdentifier: result.type.identifier, sentInChunk: result.count,
                                    isComplete: result.isDone, anchorData: result.anchorData, generation: rrState.generation
                                )
                                if saved && result.isDone {
                                    rrState.completedTypes.insert(result.type.identifier)
                                }
                            } else {
                                // anchorData persists the head stream's position so a
                                // paused session resumes the live tail mid-backfill.
                                saved = self.updateTypeProgress(
                                    typeIdentifier: result.type.identifier, sentInChunk: result.count,
                                    isComplete: false, anchorData: result.anchorData, olderThan: result.nextOlderThan,
                                    generation: rrState.generation
                                )
                            }
                            if !saved { progressSaved = false }
                        }
                        guard progressSaved else {
                            completion(false)
                            return
                        }

                        // Phase 4: For full export, complete done types at their
                        // drained head-stream anchor
                        if fullExport && !doneForCompletion.isEmpty {
                            self.completeExportedTypes(results: doneForCompletion, index: 0, rrState: rrState) { captureOk in
                                guard captureOk else { completion(false); return }
                                self.processNextRound(
                                    types: types, fullExport: fullExport, endpoint: endpoint,
                                    rrState: rrState, completion: completion
                                )
                            }
                        } else {
                            self.processNextRound(
                                types: types, fullExport: fullExport, endpoint: endpoint,
                                rrState: rrState, completion: completion
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Food parents of loose dietary samples

    /// Each type has its own cursor, so a dietary sample can come in a round where its
    /// food correlation does not (the food query returned it in another round). Look up
    /// the food correlations around such samples so the payload leaves them to the food
    /// query instead of also sending them as loose samples with no `parentId`.
    /// Returns an empty set when there is nothing to check or the lookup fails - the
    /// samples then go out loose, as before.
    private func fetchFoodChildIds(
        forLooseDietaryIn samples: [HKSample],
        completion: @escaping (Set<UUID>) -> Void
    ) {
        // Without the food type tracked, nothing else would ever send these samples.
        guard let foodType = HKObjectType.correlationType(forIdentifier: .food),
              trackedTypes.contains(where: { $0.identifier == foodType.identifier }) else {
            completion([])
            return
        }

        let childIdsInRound = Set(samples
            .compactMap { $0 as? HKCorrelation }
            .filter { $0.correlationType.identifier == foodType.identifier }
            .flatMap { $0.objects.map { $0.uuid } })
        let looseDietary = samples
            .compactMap { $0 as? HKQuantitySample }
            .filter { $0.quantityType.identifier.hasPrefix("HKQuantityTypeIdentifierDietary") && !childIdsInRound.contains($0.uuid) }
        guard let start = looseDietary.map({ $0.startDate }).min(),
              let end = looseDietary.map({ $0.endDate }).max() else {
            completion([])
            return
        }

        // Children normally share the food's dates; the margin catches ones that don't.
        let margin: TimeInterval = 24 * 60 * 60
        let predicate = HKQuery.predicateForSamples(
            withStart: start.addingTimeInterval(-margin), end: end.addingTimeInterval(margin), options: []
        )
        let query = HKCorrelationQuery(type: foodType, predicate: predicate, samplePredicates: nil) {
            [weak self] _, correlations, error in
            if let error = error {
                self?.logMessage("food: parent lookup for \(looseDietary.count) dietary samples failed - \(error.localizedDescription)")
                completion([])
                return
            }
            var ids = Set<UUID>()
            for correlation in correlations ?? [] {
                for object in correlation.objects {
                    ids.insert(object.uuid)
                }
            }
            completion(ids)
        }
        healthStore.execute(query)
    }

    // MARK: - Workout routes

    /// Upper bound for reading the routes of one round. A 1 h route is ~3600 locations
    /// and normally reads well under a second; the cap keeps a slow HealthKit from
    /// holding the round (and, in the background, the task assertion).
    internal static let workoutRouteFetchBudget: TimeInterval = 10

    /// Workouts per round while routes are read. The record chunk counts a workout as
    /// one item, but with its route it is ~0.25 MB per hour of GPS, so a 2000-record
    /// round of a full export carried 150+ routes (~65 MB) in one upload. Five keeps a
    /// round at a few MB even for long hikes.
    internal static let workoutsPerRoundWithRoutes = 5

    internal var tracksWorkoutRoutes: Bool {
        let routeIdentifier = HKSeriesType.workoutRoute().identifier
        return trackedTypes.contains { $0.identifier == routeIdentifier }
    }

    /// Chunk limit for one type in a round: the shared per-type limit, lowered for
    /// workouts while their routes are sent along.
    internal func roundChunkLimit(for type: HKSampleType, perTypeLimit: Int) -> Int {
        guard type.identifier == HKObjectType.workoutType().identifier, tracksWorkoutRoutes else {
            return perTypeLimit
        }
        return min(perTypeLimit, Self.workoutsPerRoundWithRoutes)
    }

    /// Reads the `HKWorkoutRoute` locations of every workout in the round, keyed by
    /// workout UUID. Only runs when `.workoutRoute` is tracked. A workout without a
    /// route, a failed query or one still running when the budget runs out is left out
    /// of the result, so that workout is sent with `route: null` and the round goes on.
    /// The workout cursor advances either way, so such a route is not re-sent later.
    private func fetchWorkoutRoutes(
        for samples: [HKSample],
        completion: @escaping ([UUID: [CLLocation]]) -> Void
    ) {
        let routeType = HKSeriesType.workoutRoute()
        let workouts = samples.compactMap { $0 as? HKWorkout }
        guard !workouts.isEmpty, tracksWorkoutRoutes else {
            completion([:])
            return
        }

        // In the background leave room for the upload (it needs >= 5 s, see processNextRound).
        var budget = Self.workoutRouteFetchBudget
        if let remaining = backgroundTimeRemainingIfInBackground() {
            budget = max(1, min(budget, remaining - 8))
        }

        let lock = NSLock()
        var routes: [UUID: [CLLocation]] = [:]
        var queries: [HKQuery] = []
        var pending = workouts.count
        var finished = false

        let finish: () -> Void = { [weak self] in
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let result = routes
            let stillRunning = queries
            let missing = pending
            lock.unlock()
            if missing > 0 {
                for query in stillRunning { self?.healthStore.stop(query) }
                self?.logMessage("route: \(missing) of \(workouts.count) workouts not read within \(Int(budget))s, sent without route")
            }
            completion(result)
        }
        let register: (HKQuery) -> Bool = { query in
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return false }
            queries.append(query)
            return true
        }
        let workoutDone: (UUID, [CLLocation]) -> Void = { id, locations in
            lock.lock()
            if !finished && !locations.isEmpty { routes[id] = locations }
            pending -= 1
            let allDone = pending == 0
            lock.unlock()
            if allDone { finish() }
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + budget, execute: finish)

        for workout in workouts {
            let routeQuery = HKSampleQuery(
                sampleType: routeType,
                predicate: HKQuery.predicateForObjects(from: workout),
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { [weak self] _, results, error in
                let workoutRoutes = (results as? [HKWorkoutRoute]) ?? []
                guard let self = self, error == nil, !workoutRoutes.isEmpty else {
                    workoutDone(workout.uuid, [])
                    return
                }
                self.readLocations(of: workoutRoutes, register: register) { locations in
                    workoutDone(workout.uuid, locations)
                }
            }
            if register(routeQuery) { healthStore.execute(routeQuery) }
        }
    }

    /// Streams the locations of each route (HealthKit delivers them in batches) and
    /// concatenates them. A failed route contributes nothing.
    private func readLocations(
        of routes: [HKWorkoutRoute],
        register: @escaping (HKQuery) -> Bool,
        completion: @escaping ([CLLocation]) -> Void
    ) {
        let lock = NSLock()
        var locations: [CLLocation] = []
        var remaining = routes.count

        for route in routes {
            var routeLocations: [CLLocation] = []
            let query = HKWorkoutRouteQuery(route: route) { _, batch, done, error in
                if error == nil, let batch = batch { routeLocations.append(contentsOf: batch) }
                guard done || error != nil else { return }
                lock.lock()
                if error == nil { locations.append(contentsOf: routeLocations) }
                remaining -= 1
                let allDone = remaining == 0
                let result = locations
                lock.unlock()
                if allDone { completion(result) }
            }
            if register(query) { healthStore.execute(query) }
        }
    }

    // MARK: - Fetch all types in a round (no network, accumulates results)
    
    private func fetchTypesInRound(
        types: [HKSampleType], index: Int, fullExport: Bool,
        chunkLimit: Int, rrState: RoundRobinState,
        accumulated: [TypeRoundResult],
        completion: @escaping (Bool, [TypeRoundResult]) -> Void
    ) {
        guard index < types.count else {
            completion(true, accumulated)
            return
        }
        
        let type = types[index]
        let typeLimit = roundChunkLimit(for: type, perTypeLimit: chunkLimit)
        
        // In a full-export round, types whose backfill already completed fetch
        // incrementally from their anchor; the rest crawl newest-first.
        let incrementalFetch = !fullExport || rrState.completedTypes.contains(type.identifier)
        if !incrementalFetch {
            let cursor = rrState.olderThanCursors[type.identifier]
            fetchOneChunkNewestFirst(type: type, olderThan: cursor, chunkLimit: typeLimit, generation: rrState.generation) {
                [weak self] success, samples, nextOlderThan, isDone in
                guard let self = self else { completion(false, accumulated); return }
                if !success { completion(false, accumulated); return }
                
                // The history crawl only walks backward. A concurrent anchored
                // stream (bounded to arrivals since the session began) delivers
                // new data while the crawl is still running, so incremental sync
                // is never blocked on the backfill. The type completes only once
                // both channels have drained.
                self.fetchOneChunkIncremental(
                    type: type, anchor: rrState.anchorCursors[type.identifier],
                    chunkLimit: chunkLimit, generation: rrState.generation,
                    startBound: rrState.headBound
                ) { [weak self] headSuccess, headSamples, newAnchor, anchorData, headDrained in
                    guard let self = self else { completion(false, accumulated); return }
                    if !headSuccess { completion(false, accumulated); return }
                    
                    let result = TypeRoundResult(
                        type: type, samples: samples + headSamples, count: samples.count + headSamples.count,
                        nextOlderThan: nextOlderThan, newAnchor: newAnchor, anchorData: anchorData,
                        isDone: isDone && headDrained, isIncremental: false
                    )
                    self.fetchTypesInRound(
                        types: types, index: index + 1, fullExport: fullExport,
                        chunkLimit: chunkLimit, rrState: rrState,
                        accumulated: accumulated + [result], completion: completion
                    )
                }
            }
        } else {
            let anchor = rrState.anchorCursors[type.identifier]
            fetchOneChunkIncremental(type: type, anchor: anchor, chunkLimit: typeLimit, generation: rrState.generation) {
                [weak self] success, samples, newAnchor, anchorData, isDone in
                guard let self = self else { completion(false, accumulated); return }
                if !success { completion(false, accumulated); return }
                
                let result = TypeRoundResult(
                    type: type, samples: samples, count: samples.count,
                    nextOlderThan: nil, newAnchor: newAnchor, anchorData: anchorData, isDone: isDone,
                    isIncremental: true
                )
                self.fetchTypesInRound(
                    types: types, index: index + 1, fullExport: fullExport,
                    chunkLimit: chunkLimit, rrState: rrState,
                    accumulated: accumulated + [result], completion: completion
                )
            }
        }
    }
    
    // MARK: - Complete full-export types at their drained head-stream anchor
    
    /// Marks full-export types whose crawl and head stream both drained this
    /// round as complete. Completion persists the anchor the drained head stream
    /// ended at: that position covers exactly the samples already uploaded, so a
    /// sample that arrives between the type's final head fetch and its completion
    /// stays ahead of the anchor and is fetched by the next round's incremental
    /// flush. Walking the anchor to "now" at completion (the old capture) advanced
    /// it past such arrivals without uploading them, permanently skipping them on
    /// every later incremental sync (FRO-6571).
    ///
    /// The capture walk remains as a fallback for a type whose head fetch finished
    /// without a usable anchor because its query errored and the type was skipped.
    private func completeExportedTypes(
        results: [TypeRoundResult], index: Int, rrState: RoundRobinState,
        completion: @escaping (Bool) -> Void
    ) {
        guard index < results.count else {
            completion(true)
            return
        }
        
        let result = results[index]
        let type = result.type
        let drainedAnchorData = result.anchorData ?? result.newAnchor.flatMap {
            try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true)
        }
        if let drainedAnchor = result.newAnchor, let anchorData = drainedAnchorData {
            guard self.updateTypeProgress(
                typeIdentifier: type.identifier, sentInChunk: 0, isComplete: true, anchorData: anchorData,
                generation: rrState.generation
            ) else {
                completion(false)
                return
            }
            // Later rounds of this run fetch the type incrementally from exactly
            // where the drained head stream ended - never ahead of an arrival the
            // upload has not covered yet.
            rrState.anchorCursors[type.identifier] = drainedAnchor
            rrState.completedTypes.insert(type.identifier)
            self.fireTypeCompletedLog(type.identifier)
            self.logMessage("  \(self.shortTypeName(type.identifier)): complete (at drained head anchor)")
            self.completeExportedTypes(results: results, index: index + 1, rrState: rrState, completion: completion)
            return
        }
        
        // Fallback: no drained anchor from this round. Continue from the
        // head-stream anchor when the type has one: the stream already holds an
        // insertion-order position, so capture only walks the remainder instead
        // of re-reading all history.
        captureCurrentAnchor(for: type, startAnchor: rrState.anchorCursors[type.identifier]) { [weak self] anchor in
            guard let self = self else { completion(false); return }
            if self.isSyncCancelled(generation: rrState.generation) {
                completion(false)
                return
            }
            
            // Without a valid anchor the type must NOT be marked complete: the next
            // incremental sync would run an anchored query from nil and re-crawl the
            // whole history oldest-first. Pause the sync instead - on resume the type
            // re-sends its last chunk (deduplicated server-side) and retries capture.
            guard let anchor = anchor,
                  let anchorData = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) else {
                self.logMessage("  \(self.shortTypeName(type.identifier)): anchor capture failed - leaving type incomplete, pausing sync")
                completion(false)
                return
            }
            
            guard self.updateTypeProgress(
                typeIdentifier: type.identifier, sentInChunk: 0, isComplete: true, anchorData: anchorData,
                generation: rrState.generation
            ) else {
                completion(false)
                return
            }
            rrState.anchorCursors[type.identifier] = anchor
            rrState.completedTypes.insert(type.identifier)
            self.fireTypeCompletedLog(type.identifier)
            self.logMessage("  \(self.shortTypeName(type.identifier)): complete (anchor captured)")
            self.completeExportedTypes(results: results, index: index + 1, rrState: rrState, completion: completion)
        }
    }
    
    // MARK: - Fetch-Only Chunk Processors (no network)
    
    private func fetchOneChunkNewestFirst(
        type: HKSampleType, olderThan: Date?, chunkLimit: Int, generation: Int,
        completion: @escaping (_ success: Bool, _ samples: [HKSample], _ nextOlderThan: Date?, _ isDone: Bool) -> Void
    ) {
        if isSyncCancelled(generation: generation) { completion(false, [], nil, false); return }
        
        let startDate = syncStartDate()
        var predicate: NSPredicate? = nil
        if let olderThan = olderThan {
            predicate = HKQuery.predicateForSamples(withStart: startDate, end: olderThan, options: .strictEndDate)
        } else if startDate != nil {
            predicate = HKQuery.predicateForSamples(withStart: startDate, end: nil, options: [])
        }
        
        let sortDescriptor = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
        
        let handle: ([HKSample]?, Error?) -> Void = { [weak self] samplesOrNil, error in
            autoreleasepool {
                guard let self = self else { completion(false, [], nil, false); return }
                
                if self.isSyncCancelled(generation: generation) { completion(false, [], nil, false); return }
                
                if let error = error {
                    if self.isProtectedDataError(error) {
                        self.logMessage("\(self.shortTypeName(type.identifier)): protected data inaccessible - pausing sync")
                        self.pendingSyncAfterUnlock = true
                        completion(false, [], nil, false)
                        return
                    }
                    self.logMessage("\(self.shortTypeName(type.identifier)): \(error.localizedDescription) - skipping")
                    completion(true, [], nil, true)
                    return
                }
                
                let samples = samplesOrNil ?? []
                if samples.isEmpty {
                    self.logMessage("  \(self.shortTypeName(type.identifier)): all data sent (newest first)")
                    completion(true, [], nil, true)
                    return
                }
                
                let cursor = Self.crawlCursor(
                    afterChunkOf: samples.count, lastEndDate: samples.last!.endDate, chunkLimit: chunkLimit)
                self.logMessage("  \(self.shortTypeName(type.identifier)): \(samples.count) samples (newest first)")
                completion(true, samples, cursor.nextOlderThan, cursor.isDone)
            }
        }

        if let fake = sampleQueryOverride {
            DispatchQueue.global().async {
                handle(fake.newestFirst(type: type, start: startDate, olderThan: olderThan, limit: chunkLimit), nil)
            }
            return
        }
        let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: chunkLimit, sortDescriptors: [sortDescriptor]) {
            _, samplesOrNil, error in handle(samplesOrNil, error)
        }
        
        healthStore.execute(query)
    }
    
    /// Where the newest-first crawl continues after a chunk. A full chunk moves
    /// the cursor to its oldest sample. A short chunk ends the crawl and parks
    /// the cursor at `.distantPast` instead of leaving it where this chunk began:
    /// a type completes only once its head stream drains too, and a cursor left
    /// in place made every round until then (and every resumed run) re-fetch and
    /// re-upload this same final chunk. From `.distantPast` the next fetch is
    /// empty, which reports the crawl done without sending anything.
    internal static func crawlCursor(
        afterChunkOf count: Int, lastEndDate: Date, chunkLimit: Int
    ) -> (nextOlderThan: Date, isDone: Bool) {
        count < chunkLimit ? (.distantPast, true) : (lastEndDate, false)
    }

    private func fetchOneChunkIncremental(
        type: HKSampleType, anchor: HKQueryAnchor?, chunkLimit: Int, generation: Int,
        startBound: Date? = nil,
        completion: @escaping (_ success: Bool, _ samples: [HKSample], _ newAnchor: HKQueryAnchor?, _ anchorData: Data?, _ isDone: Bool) -> Void
    ) {
        if isSyncCancelled(generation: generation) { completion(false, [], nil, nil, false); return }
        
        let syncPredicate: NSPredicate? = {
            guard let start = startBound ?? syncStartDate() else { return nil }
            return HKQuery.predicateForSamples(withStart: start, end: nil, options: [])
        }()
        
        let queryStore = deletionStore()
        let handle: ([HKSample]?, [HKDeletedObject]?, HKQueryAnchor?, Error?) -> Void = {
            [weak self] samplesOrNil, deletedObjects, newAnchor, error in
            autoreleasepool {
                guard let self = self else { completion(false, [], nil, nil, false); return }
                
                if self.isSyncCancelled(generation: generation) { completion(false, [], nil, nil, false); return }
                
                if let error = error {
                    if self.isProtectedDataError(error) {
                        self.logMessage("\(self.shortTypeName(type.identifier)): protected data inaccessible - pausing sync")
                        self.pendingSyncAfterUnlock = true
                        completion(false, [], nil, nil, false)
                        return
                    }
                    self.logMessage("\(self.shortTypeName(type.identifier)): \(error.localizedDescription) - skipping")
                    self.setDeletionQuerySucceeded(type, false)
                    completion(true, [], nil, nil, true)
                    return
                }
                self.setDeletionQuerySucceeded(type, true)
                
                let samples = samplesOrNil ?? []
                let deletedCount = deletedObjects?.count ?? 0
                
                var anchorData: Data? = nil
                if let newAnchor = newAnchor {
                    anchorData = try? NSKeyedArchiver.archivedData(withRootObject: newAnchor, requiringSecureCoding: true)
                }
                
                if samples.isEmpty && deletedCount == 0 {
                    self.logMessage("  \(self.shortTypeName(type.identifier)): complete")
                    completion(true, [], newAnchor, anchorData, true)
                    return
                }
                
                // Deleted objects count against the query limit. Ignoring them made a
                // chunk with samples + deletions look like the last one, so the anchor
                // for the remaining (unfetched) data was never advanced.
                let isLastChunk = (samples.count + deletedCount) < chunkLimit
                self.enqueueDeletions(type: type, objects: deletedObjects, store: queryStore)
                self.logMessage("  \(self.shortTypeName(type.identifier)): \(samples.count) samples" + (deletedCount > 0 ? ", \(deletedCount) deleted" : ""))
                completion(true, samples, newAnchor, anchorData, isLastChunk)
            }
        }

        if let fake = sampleQueryOverride {
            let start = startBound ?? syncStartDate()
            DispatchQueue.global().async {
                let page = fake.anchored(type: type, start: start, anchor: anchor, limit: chunkLimit)
                handle(page.samples, [], page.newAnchor, nil)
            }
            return
        }
        let query = HKAnchoredObjectQuery(type: type, predicate: syncPredicate, anchor: anchor, limit: chunkLimit) {
            _, samplesOrNil, deletedObjects, newAnchor, error in handle(samplesOrNil, deletedObjects, newAnchor, error)
        }
        
        healthStore.execute(query)
    }
    
    // MARK: - Anchor Capture (for incremental sync after full export)
    
    private func captureCurrentAnchor(for type: HKSampleType, startAnchor: HKQueryAnchor? = nil, completion: @escaping (HKQueryAnchor?) -> Void) {
        logMessage("  \(shortTypeName(type.identifier)): saving anchor...")
        captureAnchorStep(type: type, anchor: startAnchor, limit: 10000, store: deletionStore(), completion: completion)
    }
    
    private func captureAnchorStep(type: HKSampleType, anchor: HKQueryAnchor?, limit: Int, store: DeletionIndexStore, completion: @escaping (HKQueryAnchor?) -> Void) {
        let syncPredicate: NSPredicate? = {
            guard let start = syncStartDate() else { return nil }
            return HKQuery.predicateForSamples(withStart: start, end: nil, options: [])
        }()
        let handle: ([HKSample]?, [HKDeletedObject]?, HKQueryAnchor?, Error?) -> Void = {
            [weak self] samples, deletedObjects, newAnchor, error in
            guard let self = self else { completion(nil); return }
            
            if let error = error {
                // A failed step must not return a stale/nil anchor - the caller would
                // persist it and the next incremental sync would re-crawl history.
                if self.isProtectedDataError(error) {
                    self.logMessage("\(self.shortTypeName(type.identifier)): protected data inaccessible during anchor capture - will retry after unlock")
                    self.pendingSyncAfterUnlock = true
                } else {
                    self.logMessage("\(self.shortTypeName(type.identifier)): anchor capture failed - \(error.localizedDescription)")
                }
                completion(nil)
                return
            }
            self.enqueueDeletions(type: type, objects: deletedObjects, store: store)
            
            // Deleted objects count against the query limit too. Ignoring them made
            // the recursion stop early with an anchor that wasn't fully advanced.
            let count = (samples?.count ?? 0) + (deletedObjects?.count ?? 0)
            if count >= limit {
                self.captureAnchorStep(type: type, anchor: newAnchor, limit: limit, store: store, completion: completion)
            } else {
                completion(newAnchor)
            }
        }

        if let fake = sampleQueryOverride {
            let start = syncStartDate()
            DispatchQueue.global().async {
                let page = fake.anchored(type: type, start: start, anchor: anchor, limit: limit)
                handle(page.samples, [], page.newAnchor, nil)
            }
            return
        }
        let query = HKAnchoredObjectQuery(type: type, predicate: syncPredicate, anchor: anchor, limit: limit) {
            _, samples, deletedObjects, newAnchor, error in handle(samples, deletedObjects, newAnchor, error)
        }
        healthStore.execute(query)
    }
    
    
    // MARK: - Sync run lifecycle
    
    private func claimRunLocked(epoch: Int, observer: ObserverPass? = nil, background: BGTask? = nil) -> Int {
        syncGeneration += 1
        syncSessionEpoch = epoch
        isSyncing = true
        cancelRequestedAt = nil
        backgroundOwner = background
        runningObserver = observer
        if observer != nil { pendingObserver = nil }
        return syncGeneration
    }

    internal func beginSyncRun(background: BGTask? = nil) -> Int? {
        let epoch = currentSessionEpoch()
        syncLock.lock()
        let takeover = isSyncing
        if takeover {
            guard let requested = cancelRequestedAt,
                  Date().timeIntervalSince(requested) > Self.cancelledSyncTakeoverDelay else {
                syncLock.unlock()
                return nil
            }
        }
        let generation = claimRunLocked(epoch: epoch, background: background)
        syncLock.unlock()
        if takeover { cancelInFlightSyncUploads(reason: "syncTakeover") }
        return generation
    }

    /// True once this run has been cancelled, or once a newer run has taken the slot.
    internal func isSyncCancelled(generation: Int) -> Bool {
        let epoch = currentSessionEpoch()
        syncLock.lock()
        defer { syncLock.unlock() }
        return generation <= cancelledGeneration || generation != syncGeneration || syncSessionEpoch != epoch
    }
    
    /// Atomically records an outbox retry when a sync owns the slot. Holding the sync
    /// lock while setting the flag closes the race where the sync finishes after the
    /// caller's check but before the flag is set, which would otherwise drop the retry.
    /// When a running pass defers, its retry slot must be released in the same critical
    /// section: `finishSync` may consume the flag immediately, and seeing the old pass
    /// still marked active would make that handoff a no-op.
    internal func deferOutboxRetryIfSyncInProgress(finishingPass: Bool = false) -> Bool {
        syncLock.lock()
        guard isSyncing else {
            syncLock.unlock()
            return false
        }
        outboxRetryLock.lock()
        retryOutboxAfterSync = true
        if finishingPass {
            isRetryingOutbox = false
        }
        outboxRetryLock.unlock()
        syncLock.unlock()
        return true
    }

    /// Releases the sync slot. A run that has already lost the slot to a newer one
    /// must not clear it, otherwise it would let a third run start on top of a live one.
    internal func finishSync(generation: Int, completion: @escaping () -> Void = {}) {
        let epoch = currentSessionEpoch()
        syncLock.lock()
        guard generation == syncGeneration, isSyncing else {
            syncLock.unlock()
            completion()
            return
        }
        if let pass = pendingObserver, pass.task == .invalid {
            pass.waitingFinish = { [weak self] in
                self?.finishSync(generation: generation, completion: completion)
            }
            syncLock.unlock()
            return
        }
        fullSyncStartTime = nil
        backgroundOwner = nil
        let old = runningObserver
        runningObserver = nil
        observerReserved = false
        // Transfer ownership under the same lock. No other writer can take
        // the slot in the queue hop. The final owner drains the outbox flag.
        if let pass = pendingObserver, pass.epoch == epoch, syncSessionEpoch == epoch {
            let next = claimRunLocked(epoch: epoch, observer: pass)
            observerReserved = true
            syncLock.unlock()
            if let old { observerBackgroundTasks.end(old.task) }
            completion()
            syncContinuationQueue.async {
                self.syncLock.withLock {
                    if self.syncGeneration == next { self.observerReserved = false }
                }
                self.runObserver(next)
            }
            return
        }
        let discarded = pendingObserver
        pendingObserver = nil
        isSyncing = false
        cancelRequestedAt = nil
        syncLock.unlock()
        if let old { observerBackgroundTasks.end(old.task) }
        if let discarded { observerBackgroundTasks.end(discarded.task) }

        outboxRetryLock.lock()
        let shouldRetryOutbox = retryOutboxAfterSync
        retryOutboxAfterSync = false
        outboxRetryLock.unlock()
        if shouldRetryOutbox {
            retryOutboxIfPossible()
        }
        completion()
    }
    
    /// Returns the remaining background execution time when the app is in the
    /// background, or `nil` when it is active (foreground has no time limit).
    /// Read UIKit state on main. Main must never wait for the sync continuation queue.
    internal func backgroundTimeRemainingIfInBackground() -> TimeInterval? {
        let read: () -> TimeInterval? = {
            guard UIApplication.shared.applicationState == .background else { return nil }
            return UIApplication.shared.backgroundTimeRemaining
        }
        if Thread.isMainThread {
            return read()
        }
        return DispatchQueue.main.sync(execute: read)
    }
    
    // MARK: - Sync-owned upload tracking
    
    internal func trackSyncUpload(_ task: URLSessionTask, requestId: String) {
        syncUploadTasksLock.lock()
        syncUploadTasks[requestId] = task
        syncUploadTasksLock.unlock()
    }
    
    @discardableResult
    internal func untrackSyncUpload(requestId: String) -> URLSessionTask? {
        syncUploadTasksLock.lock()
        defer { syncUploadTasksLock.unlock() }
        return syncUploadTasks.removeValue(forKey: requestId)
    }
    
    /// Cancels the uploads the sync path owns. Called from BG task expiration handlers
    /// so requests are terminated cleanly instead of being frozen mid-transfer when the
    /// app gets suspended (which leaves the server with a dangling connection).
    ///
    /// Only sync uploads are cancelled: token refreshes and telemetry share the
    /// foreground session, and cancelling a refresh surfaces as a `.networkError`.
    internal func cancelInFlightSyncUploads(reason: String) {
        syncUploadTasksLock.lock()
        let tasks = Array(syncUploadTasks.values)
        syncUploadTasksLock.unlock()
        
        guard !tasks.isEmpty else { return }
        
        syncLock.lock()
        lastCancellation = (reason: reason, at: Date())
        syncLock.unlock()
        
        for task in tasks { task.cancel() }
    }
    
    /// Best-effort attribution for an `NSURLErrorCancelled`: a cancellation the SDK
    /// issued moments ago, or one URLSession delivered on its own (app suspension,
    /// connection reset).
    internal func cancellationAttribution() -> String {
        syncLock.lock()
        defer { syncLock.unlock() }
        guard let last = lastCancellation, Date().timeIntervalSince(last.at) < 10 else { return "system" }
        return last.reason
    }
    
    private func endObserverAssertions(cancel: Bool) {
        syncLock.lock()
        if cancel {
            cancelledGeneration = syncGeneration
            cancelRequestedAt = Date()
        }
        let tasks = [pendingObserver?.task, runningObserver?.task].compactMap { $0 }
        pendingObserver = nil
        runningObserver = nil
        observerReserved = false
        syncLock.unlock()
        for task in tasks where task != .invalid { observerBackgroundTasks.end(task) }
    }

    internal func cancelSync() {
        logMessage("Cancelling sync...")
        endObserverAssertions(cancel: true)
        
        // `isSyncing` stays set until the running loop reaches a checkpoint and unwinds
        // through `finishSync(generation:)`. Clearing it here would let a second sync
        // start on top of a live one, both writing the same SyncState file.
        cancelInFlightSyncUploads(reason: "cancelSync")
        
        // The background session carries outbox uploads only, so cancelling all of its
        // tasks is targeted. `signOut()` relies on this to stop uploads for a user who
        // is on their way out.
        session.getAllTasks { tasks in
            for task in tasks { task.cancel() }
        }
        
        logMessage("Sync cancelled")
    }
    
    // MARK: - Logging
    
    /// Sets the log level. Convenience wrapper for Objective-C / Flutter bridge.
    public func setLogLevel(_ level: OWLogLevel) {
        self.logLevel = level
    }
    
    /// Whether `logMessage` would emit anything. Callers that have to do real work to
    /// build a message (payload summaries) must check this first.
    internal var isLoggingEnabled: Bool {
        switch logLevel {
        case .none:
            return false
        case .always:
            return true
        case .debug:
            #if DEBUG
            return true
            #else
            return false
            #endif
        }
    }
    
    internal func logMessage(_ message: String) {
        guard isLoggingEnabled else { return }
        NSLog("[OpenWearablesHealthSDK] %@", message)
        onLog?(message)
    }
    
    /// Emits a diagnostic that must survive release builds, where the default
    /// `.debug` level silences `logMessage`. Used for upload outcomes: they are the
    /// records needed to explain a failed sync after the fact.
    internal func logDiagnostic(_ message: String) {
        guard logLevel != .none else { return }
        NSLog("[OpenWearablesHealthSDK] %@", message)
        onLog?(message)
    }
    
    /// Records how one upload attempt ended.
    ///
    /// `countOfBytesSent` against `countOfBytesExpectedToSend` is the field that
    /// separates "never started" from "cut off partway", which is the distinction the
    /// server-side `ClientDisconnect` reports cannot make. `NSURLErrorCancelled` is
    /// logged like any other failure - it is the code the SDK sees when the app is
    /// suspended mid-upload, so suppressing it hides the failures worth investigating.
    internal func logUploadOutcome(
        stage: String,
        requestId: String,
        declaredBytes: Int,
        task: URLSessionTask?,
        statusCode: Int?,
        error: Error?
    ) {
        var fields = ["upload=\(stage)", "req=\(requestId)", "bytes=\(declaredBytes)"]
        
        if let task = task {
            fields.append("sent=\(task.countOfBytesSent)/\(task.countOfBytesExpectedToSend)")
        }
        if let statusCode = statusCode {
            fields.append("status=\(statusCode)")
        }
        
        var isFailure = statusCode.map { !(200...299).contains($0) } ?? true
        
        if let error = error as NSError? {
            isFailure = true
            fields.append("error=\(error.domain)(\(error.code))")
            if error.code == NSURLErrorCancelled {
                fields.append("cancelledBy=\(cancellationAttribution())")
            }
        }
        
        let message = fields.joined(separator: " ")
        if isFailure {
            logDiagnostic(message)
        } else {
            logMessage(message)
        }
    }
    
    // MARK: - Token Refresh
    
    // 3 × 30 s + 1 s + 3 s = 94 s, inside the server's 120 s replay window.
    private static let refreshTimeout: TimeInterval = 30
    static let refreshBackoff: [TimeInterval] = [1, 3]
    var refreshRetryDelays = OpenWearablesHealthSDK.refreshBackoff
    var refreshNow: () -> Date = Date.init
    var scheduleRefreshRetry: (TimeInterval, @escaping () -> Void) -> Void = { delay, retry in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    private struct RefreshRun {
        let request: URLRequest
        let token: String
        let user: String?
        let epoch: Int
        let assertion: RefreshAssertion
        let started: Date
    }

    private var pendingRefreshRetry: RefreshRun?

    private func canRetry(_ run: RefreshRun) -> Bool {
        sessionEpoch == run.epoch && userId == run.user && refreshToken == run.token
    }

    // Wake waiting callers when credentials change during the delay. The scheduled
    // block checks ownership under the same lock before it can start a request.
    private func stopStaleRefreshBackoff() {
        tokenRefreshLock.lock()
        guard let run = pendingRefreshRetry, !canRetry(run) else {
            tokenRefreshLock.unlock()
            return
        }
        pendingRefreshRetry = nil
        let callbacks = takeRefreshCallbacks()
        tokenRefreshLock.unlock()
        DispatchQueue.main.async {
            for callback in callbacks { callback(.networkError) }
            run.assertion.end()
        }
    }

    internal func attemptTokenRefresh(completion: @escaping (TokenRefreshResult) -> Void) {
        tokenRefreshLock.lock()
        
        if isRefreshingToken {
            tokenRefreshCallbacks.append(completion)
            tokenRefreshLock.unlock()
            return
        }
        
        guard let refreshToken = self.refreshToken, let url = self.tokenRefreshEndpoint else {
            tokenRefreshLock.unlock()
            logMessage("Token refresh failed: no credentials or refresh URL")
            completion(.authFailure)
            return
        }
        let startingEpoch = sessionEpoch
        let startingUserId = userId
        let proof = OpenWearablesHealthSdkKeychain.refreshProof(for: refreshToken)

        isRefreshingToken = true
        tokenRefreshCallbacks.append(completion)
        tokenRefreshLock.unlock()
        
        var req = buildRequest(url: url, credential: nil, requestId: UUID().uuidString)
        
        let assertion = RefreshAssertion(tasks: refreshBackgroundTasks)
        if let key = proof.key {
            req.setValue(key, forHTTPHeaderField: "Idempotency-Key")
            if !proof.persisted {
                logDiagnostic("Token refresh proof save failed, retaining in memory")
            }
        } else {
            logDiagnostic("Token refresh proof generation failed, continuing without header")
        }
        let body: [String: String] = ["refresh_token": refreshToken]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            logMessage("Token refresh failed: serialization error")
            finishTokenRefresh(result: .networkError)
            assertion.end()
            return
        }
        req.httpBody = bodyData
        req.timeoutInterval = Self.refreshTimeout
        sendRefresh(RefreshRun(request: req, token: refreshToken, user: startingUserId,
                               epoch: startingEpoch, assertion: assertion, started: refreshNow()), attempt: 0)
    }

    private func sendRefresh(_ run: RefreshRun, attempt: Int) {
        let task = foregroundSession.dataTask(with: run.request) { [weak self] data, response, error in
            guard let self else {
                run.assertion.end()
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let rejected = (401...403).contains(statusCode)
            if !rejected && (error != nil || (500...599).contains(statusCode)),
               self.scheduleNextAttempt(run, attempt: attempt) {
                return
            }
            defer { run.assertion.end() }
            if rejected {
                self.logMessage("Token refresh rejected: HTTP \(statusCode)")
                self.finishTokenRefresh(result: .authFailure)
                return
            }
            if let error {
                self.logMessage("Token refresh failed: network error \((error as NSError).code)")
                self.finishTokenRefresh(result: .networkError)
                return
            }

            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode),
                  let data = data else {
                self.logMessage("Token refresh failed: HTTP \(statusCode)")
                self.finishTokenRefresh(result: .networkError)
                return
            }
            
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let newAccessToken = json["access_token"] as? String else {
                self.logMessage("Token refresh failed: invalid response body")
                self.finishTokenRefresh(result: .networkError)
                return
            }
            
            let newRefreshToken = json["refresh_token"] as? String
            let skippedReason: String? = self.tokenRefreshLock.withLock {
                guard self.sessionEpoch == run.epoch, self.userId == run.user else {
                    OpenWearablesHealthSdkKeychain.clearRefreshProof(for: run.token)
                    return "session changed"
                }
                // An access-only update still leaves the spent refresh token in storage.
                guard self.refreshToken == run.token else {
                    OpenWearablesHealthSdkKeychain.clearRefreshProof(for: run.token)
                    return "refresh token replaced"
                }
                if (newRefreshToken ?? run.token) != run.token || self.accessToken != newAccessToken {
                    OpenWearablesHealthSdkKeychain.updateTokens(
                        accessToken: newAccessToken, refreshToken: newRefreshToken,
                        completingRefresh: true
                    )
                } else {
                    OpenWearablesHealthSdkKeychain.clearRefreshProof()
                }
                return nil
            }
            if let skippedReason {
                self.logMessage("Token refresh skipped persistence: \(skippedReason)")
            }
            // The final disconnect may still need this access token after sign-out.
            self.logMessage("Token refresh: HTTP \(statusCode)")
            self.finishTokenRefresh(result: .success(accessToken: newAccessToken))
        }
        
        // URLRequest limits inactivity. Cap elapsed time too if the server trickles data.
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.refreshTimeout) { [weak task] in
            task?.cancel()
        }
        task.resume()
    }

    private func scheduleNextAttempt(_ run: RefreshRun, attempt: Int) -> Bool {
        guard refreshRetryDelays.indices.contains(attempt) else { return false }
        let delay = refreshRetryDelays[attempt]
        let scheduled = tokenRefreshLock.withLock {
            guard canRetry(run), refreshNow().timeIntervalSince(run.started) + delay + Self.refreshTimeout < 120
            else { return false }
            pendingRefreshRetry = run
            return true
        }
        guard scheduled else { return false }
        scheduleRefreshRetry(delay) { [weak self] in
            self?.resumeRefreshRetry(run, attempt: attempt + 1)
        }
        return true
    }

    private func resumeRefreshRetry(_ run: RefreshRun, attempt: Int) {
        tokenRefreshLock.lock()
        guard pendingRefreshRetry?.assertion === run.assertion else {
            tokenRefreshLock.unlock()
            return
        }
        pendingRefreshRetry = nil
        // Suspension can delay a scheduled block beyond the replay window.
        guard canRetry(run), refreshNow().timeIntervalSince(run.started) + Self.refreshTimeout < 120 else {
            tokenRefreshLock.unlock()
            finishTokenRefresh(result: .networkError)
            run.assertion.end()
            return
        }
        if let key = run.request.value(forHTTPHeaderField: "Idempotency-Key") {
            OpenWearablesHealthSdkKeychain.retrySavingRefreshProof(for: run.token, key: key)
        }
        // Keep credential replacement serialized with starting the next task.
        sendRefresh(run, attempt: attempt)
        tokenRefreshLock.unlock()
    }

    // Caller holds tokenRefreshLock. Deliver callbacks only after unlocking.
    private func takeRefreshCallbacks() -> [(TokenRefreshResult) -> Void] {
        let callbacks = tokenRefreshCallbacks
        tokenRefreshCallbacks = []
        isRefreshingToken = false
        return callbacks
    }

    private func finishTokenRefresh(result: TokenRefreshResult) {
        tokenRefreshLock.lock()
        let callbacks = takeRefreshCallbacks()
        tokenRefreshLock.unlock()
        
        for callback in callbacks {
            callback(result)
        }
    }
    
    // MARK: - Auth Error Emission
    
    internal func emitAuthError(statusCode: Int) {
        logMessage("Auth error: HTTP \(statusCode) - token invalid")
        onAuthError?(statusCode, "Unauthorized - please re-authenticate")
    }
    
    // MARK: - Payload Logging
    
    internal func logPayloadSummary(_ data: Data, label: String) {
        // Building the summary re-parses the whole payload (~1.3 MB per round), so it
        // must not run when the log line would be dropped anyway.
        guard isLoggingEnabled else { return }
        
        let sizeKB = Double(data.count) / 1024
        
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let dataDict = jsonObject["data"] as? [String: Any] else {
            logMessage("\(label): \(String(format: "%.0f", sizeKB)) KB")
            return
        }
        
        var typeCounts: [String: Int] = [:]
        
        if let records = dataDict["records"] as? [[String: Any]] {
            for record in records {
                guard let type = record["type"] as? String else { continue }
                let shortType = type
                    .replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
                    .replacingOccurrences(of: "HKCategoryTypeIdentifier", with: "")
                typeCounts[shortType, default: 0] += 1
            }
        }
        if let sleep = dataDict["sleep"] as? [[String: Any]], !sleep.isEmpty {
            typeCounts["sleep"] = sleep.count
        }
        if let workouts = dataDict["workouts"] as? [[String: Any]], !workouts.isEmpty {
            typeCounts["workouts"] = workouts.count
        }
        
        let totalCount = typeCounts.values.reduce(0, +)
        let breakdown = typeCounts
            .sorted { $0.value > $1.value }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: ", ")
        
        logMessage("\(label) \(String(format: "%.0f", sizeKB)) KB, \(totalCount) items (\(breakdown))")
    }
    
    // MARK: - Network Monitoring
    
    internal func startNetworkMonitoring() {
        guard networkMonitor == nil else { return }
        
        networkMonitor = NWPathMonitor()
        networkMonitor?.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            
            let isConnected = path.status == .satisfied
            
            if isConnected {
                if self.wasDisconnected {
                    self.wasDisconnected = false
                    self.logMessage("Network restored")
                    self.tryResumeAfterNetworkRestored()
                }
            } else {
                if !self.wasDisconnected {
                    self.wasDisconnected = true
                    self.logMessage("Network lost")
                }
            }
        }
        
        networkMonitor?.start(queue: networkMonitorQueue)
        logMessage("Network monitoring started")
    }
    
    internal func stopNetworkMonitoring() {
        networkMonitor?.cancel()
        networkMonitor = nil
        wasDisconnected = false
    }
    
    // MARK: - Protected Data Monitoring
    
    internal func startProtectedDataMonitoring() {
        guard protectedDataObserver == nil else { return }
        
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.logMessage("Device unlocked - protected data available")
            
            if self.pendingSyncAfterUnlock {
                self.pendingSyncAfterUnlock = false
                self.logMessage("Triggering deferred sync after unlock...")
                
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self = self else { return }
                    
                    self.syncLock.lock()
                    let alreadySyncing = self.isSyncing
                    self.syncLock.unlock()
                    
                    guard !alreadySyncing else {
                        self.logMessage("Sync already in progress after unlock")
                        return
                    }
                    
                    self.syncAll(fullExport: false, trigger: .unlock) {
                        self.logMessage("Deferred sync after unlock completed")
                    }
                }
            }
        }
        
        logMessage("Protected data monitoring started")
    }
    
    internal func stopProtectedDataMonitoring() {
        if let observer = protectedDataObserver {
            NotificationCenter.default.removeObserver(observer)
            protectedDataObserver = nil
        }
        pendingSyncAfterUnlock = false
    }
    
    // MARK: - Foreground Monitoring
    
    /// Resumes an interrupted sync when the app returns to the foreground.
    /// A sync paused in the background (e.g. "Background time low") had no
    /// trigger to continue once the user reopened the app - observers only fire
    /// on new HealthKit data and BG tasks run opportunistically much later.
    internal func startForegroundMonitoring() {
        guard foregroundObserver == nil else { return }
        
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.tryResumeAfterForeground()
        }
        
        logMessage("Foreground monitoring started")
    }
    
    internal func stopForegroundMonitoring() {
        if let observer = foregroundObserver {
            NotificationCenter.default.removeObserver(observer)
            foregroundObserver = nil
        }
    }
    
    private func tryResumeAfterForeground() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            
            guard OpenWearablesHealthSdkKeychain.isSyncActive(), self.hasAuth else { return }
            
            let fullDone = self.defaults.bool(forKey: self.fullDoneKey())
            guard self.hasResumableSyncSession() || !fullDone else { return }
            
            guard !self.isSyncInProgress else {
                self.logMessage("Sync already in progress after foreground")
                return
            }
            
            self.logMessage("App returned to foreground - resuming sync...")
            self.syncAll(fullExport: false, trigger: .foreground) {
                self.logMessage("Foreground resume sync completed")
            }
        }
    }
    
    internal func markNetworkError() {
        wasDisconnected = true
    }
    
    private func tryResumeAfterNetworkRestored() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self else { return }
            
            let fullDone = self.defaults.bool(forKey: self.fullDoneKey())
            guard self.hasResumableSyncSession() || !fullDone else {
                self.logMessage("No sync to resume")
                return
            }
            
            self.syncLock.lock()
            let alreadySyncing = self.isSyncing
            self.syncLock.unlock()
            
            if alreadySyncing {
                self.logMessage("Sync already in progress")
                return
            }
            
            self.logMessage("Resuming sync after network restored...")
            self.syncAll(fullExport: false, trigger: .network) {
                self.logMessage("Network resume sync completed")
            }
        }
    }
    
    // MARK: - Protected Data Error Detection
    
    internal func isProtectedDataError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "com.apple.healthkit" && nsError.code == 6 {
            return true
        }
        let msg = error.localizedDescription.lowercased()
        return msg.contains("protected health data") || msg.contains("inaccessible")
    }
    
    // MARK: - Helpers
    
    internal func shortTypeName(_ identifier: String) -> String {
        return identifier
            .replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
            .replacingOccurrences(of: "HKCategoryTypeIdentifier", with: "")
            .replacingOccurrences(of: "HKWorkoutType", with: "Workout")
    }
}

// MARK: - Array extension
extension Array {
    func chunked(into size: Int) -> [[Element]] {
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
