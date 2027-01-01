import Foundation

/// Accounts an Apron server said it removed, with their records (§3.3.3: a `user` notification whose `new` is `{}`).
/// The chat store has no way to find every record of one user, so chats hide a removed user's messages and
/// reactions when they show them. Only records logged before the removal are hidden, in case the server gives
/// the `user_id` to a new account later.
@MainActor
public final class ApronRemovedUserStore {
    private let defaults: UserDefaults
    private let key = "apronRemovedUsers"
    /// Server URL → user id → when the removal arrived, in `log_id` format (ms).
    private var removals: [String: [String: Int64]]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        removals = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: [String: Int64]].self, from: $0) } ?? [:]
    }

    /// Records a removal; a later one for the same user keeps the first.
    public func add(userId: String, serverURL: URL, at date: Date = Date()) {
        guard removals[serverURL.absoluteString]?[userId] == nil else { return }
        removals[serverURL.absoluteString, default: [:]][userId] = Int64(date.timeIntervalSince1970 * 1000)
        save()
    }

    /// Whether a record by `userId` logged at `logId` belongs to a removed account.
    public func isRemoved(userId: String, logId: Int64, serverURL: URL) -> Bool {
        guard let removedAt = removals[serverURL.absoluteString]?[userId] else { return false }
        return logId <= removedAt
    }

    public func removeServer(_ serverURL: URL) {
        guard removals.removeValue(forKey: serverURL.absoluteString) != nil else { return }
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(removals), forKey: key)
    }
}
