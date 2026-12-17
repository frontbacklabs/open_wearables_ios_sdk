import UIKit

struct RefreshBackgroundTasks {
    var begin: (@escaping () -> Void) -> UIBackgroundTaskIdentifier = { expire in
        UIApplication.shared.beginBackgroundTask(withName: "ow_token_refresh", expirationHandler: expire)
    }
    var end: (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
}

/// Expiration releases the assertion only. The server may already have rotated
/// the token, so the URLSession completion must still get a chance to save it.
final class RefreshAssertion {
    private let lock = NSLock()
    private let tasks: RefreshBackgroundTasks
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var ended = false

    init(tasks: RefreshBackgroundTasks) {
        self.tasks = tasks
        let id = tasks.begin { [weak self] in self?.end() }
        // Expiration on main can race begin returning on a worker thread.
        lock.lock()
        identifier = id
        let expired = ended
        lock.unlock()
        if expired && id != .invalid { tasks.end(id) }
    }

    func end() {
        lock.lock()
        guard !ended else {
            lock.unlock()
            return
        }
        ended = true
        let id = identifier
        lock.unlock()
        if id != .invalid { tasks.end(id) }
    }
}
