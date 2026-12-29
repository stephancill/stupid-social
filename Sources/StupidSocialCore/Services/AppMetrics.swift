import Foundation
import StupidChatKit
import StupidMetrics

/// Every anonymous usage event and error the app reports to metrics.stupidtech.net, in one place.
/// Properties are networks, triggers and outcomes only: never names, handles, message text, URLs or ids.
/// Errors are sent as their type and case (`StupidMetrics.describe`), never `localizedDescription`.
public enum AppMetrics {
    /// Public client key for the app's metrics; it only allows sending events.
    private static let appKey = "smk_kqG6iIy-ZQgg-oq-Xcr80LI8QrujEldP"

    @MainActor
    public static func configure() {
        StupidMetrics.configure(appKey: appKey)
    }

    /// Whether the user shares anonymous usage data (Settings → Privacy).
    public static var isEnabled: Bool {
        get { StupidMetrics.isEnabled }
        set { StupidMetrics.isEnabled = newValue }
    }

    // MARK: Feed

    static func sourceRefreshed(network: SocialNetwork, trigger: String, duration: Duration, error: (any Error)?) {
        let props = ["network": network.rawValue, "trigger": trigger]
        StupidMetrics.track("refresh", properties: props.merging(["outcome": error == nil ? "ok" : "error"]) { $1 }, value: milliseconds(duration))
        if let error {
            var errorProps = props
            if let path = decodingPath(error) {
                errorProps["path"] = path
            }
            StupidMetrics.error("source_error", error: error, properties: errorProps)
        }
    }

    /// Where a `DecodingError` happened, as model key names, e.g. `notifications.[].cast.timestamp`. Array positions
    /// become `[]` and dictionary keys (which can be ids) `{}`, so it never carries values. Kept to the last 64
    /// characters, the most metrics allows for a property; the end names the field that failed.
    static func decodingPath(_ error: any Error) -> String? {
        guard let error = error as? DecodingError else { return nil }
        let context: DecodingError.Context
        switch error {
        case let .typeMismatch(_, c), let .valueNotFound(_, c), let .dataCorrupted(c): context = c
        case let .keyNotFound(key, c): context = DecodingError.Context(codingPath: c.codingPath + [key], debugDescription: "")
        @unknown default: return nil
        }
        let path = context.codingPath.map { key -> String in
            // Model keys are the app's own `CodingKey` types. The decoder's and standard library's own key types
            // (`_CodingKey`, `_DictionaryCodingKey`) carry array positions and dictionary keys, which can be ids.
            guard String(describing: type(of: key)).hasPrefix("_") else { return key.stringValue }
            return key.intValue != nil ? "[]" : "{}"
        }.joined(separator: ".")
        guard !path.isEmpty else { return nil }
        return path.count > 64 ? "…" + path.suffix(63) : path
    }

    static func sourceRefreshCancelled(network: SocialNetwork, trigger: String, duration: Duration) {
        StupidMetrics.track("refresh", properties: ["network": network.rawValue, "trigger": trigger, "outcome": "cancelled"], value: milliseconds(duration))
    }

    /// A WhatsApp message the app shows as unsupported, by the `Message` field numbers it carried (no content).
    static func whatsAppUnsupportedMessage(fields: [Int]) {
        StupidMetrics.track("whatsapp_unsupported_message", properties: ["fields": fields.sorted().map(String.init).joined(separator: ",")])
    }

    /// A WhatsApp step that failed without failing a refresh, such as decrypting one message or a history sync.
    public static func whatsAppFailed(_ step: String, error: any Error) {
        StupidMetrics.error("whatsapp_error", error: error, properties: ["step": step])
    }

    static func storySourceFailed(network: SocialNetwork, error: any Error) {
        StupidMetrics.error("story_source_error", error: error, properties: ["network": network.rawValue])
    }

    /// Connected accounts per network, once per launch.
    public static func accounts(_ accounts: [Account]) {
        for (network, accounts) in Dictionary(grouping: accounts, by: \.network) {
            StupidMetrics.track("accounts", properties: ["network": network.rawValue], value: Double(accounts.count))
        }
    }

    // MARK: Chats

    /// What the user does in a chat, as the chat framework reports it (`ChatKit.onEvent`).
    public static func chat(_ event: ChatEvent) {
        switch event {
        case let .opened(network):
            StupidMetrics.track("chat_open", properties: ["network": network.rawValue])
        case let .searched(network):
            // Search was opened in a chat (long-pressing its title).
            StupidMetrics.track("chat_search", properties: ["network": network.rawValue])
        case let .messageForwarded(network, source, isNative, error):
            // `native`: the network's own forward; otherwise a copy of the content, possibly from another network.
            StupidMetrics.track("message_forward", properties: [
                "network": network.rawValue,
                "from": source.rawValue,
                "native": isNative ? "yes" : "no",
                "outcome": error == nil ? "ok" : "error",
            ])
            if let error {
                StupidMetrics.error("message_forward_failed", error: error, properties: ["network": network.rawValue])
            }
        case let .messageSent(network, hasAttachment, isVoice, isReply, error):
            StupidMetrics.track("message_send", properties: [
                "network": network.rawValue,
                "attachment": hasAttachment ? "yes" : "no",
                "voice": isVoice ? "yes" : "no",
                "reply": isReply ? "yes" : "no",
                "outcome": error == nil ? "ok" : "error",
            ])
            if let error {
                StupidMetrics.error("message_send_failed", error: error, properties: ["network": network.rawValue])
            }
        case let .messageEdited(network, error):
            outcome("message_edit", network: network, error: error)
        case let .messageDeleted(network, error):
            outcome("message_delete", network: network, error: error)
        case let .messageButtonPressed(network, error):
            outcome("message_button_press", network: network, error: error)
        case let .voiceTranscribed(network, isLanguageChosen, error):
            // `outcome` says why there's no transcript; only failures that shouldn't happen are errors.
            let reason: String? = switch error as? ChatTranscriptionError {
            case nil: error == nil ? nil : "error"
            case .notUnderstood: "not_understood"
            case .noSpeech: "no_speech"
            case .unsupportedLanguage: "unsupported_language"
            case .unavailable: "unavailable"
            case .audioUnavailable: "audio_unavailable"
            }
            StupidMetrics.track("voice_transcribe", properties: [
                "network": network.rawValue,
                "chosen": isLanguageChosen ? "yes" : "no",
                "outcome": reason ?? "ok",
            ])
            if let error, reason == "error" || reason == "audio_unavailable" {
                StupidMetrics.error("voice_transcribe_failed", error: error, properties: ["network": network.rawValue])
            }
        }
    }

    /// A language's model for transcribing voice messages finished downloading, or failed to. Never says which.
    static func voiceLanguageAdded(error: (any Error)?) {
        StupidMetrics.track("voice_language_add", properties: ["outcome": error == nil ? "ok" : "error"])
        if let error {
            StupidMetrics.error("voice_language_add_failed", error: error)
        }
    }

    /// The user muted or unmuted a chat from its info.
    public static func chatMuteChanged(network: ChatNetwork, muted: Bool, error: (any Error)?) {
        outcome(muted ? "chat_mute" : "chat_unmute", network: network, error: error)
    }

    /// The user archived or unarchived a chat from its info.
    public static func chatArchiveChanged(network: ChatNetwork, archived: Bool, error: (any Error)?) {
        outcome(archived ? "chat_archive" : "chat_unarchive", network: network, error: error)
    }

    private static func outcome(_ name: String, network: ChatNetwork, error: (any Error)?) {
        StupidMetrics.track(name, properties: ["network": network.rawValue, "outcome": error == nil ? "ok" : "error"])
        if let error {
            StupidMetrics.error("\(name)_failed", error: error, properties: ["network": network.rawValue])
        }
    }

    // MARK: Notifications

    public static func notificationOpened(network: SocialNetwork) {
        StupidMetrics.track("notification_open", properties: ["network": network.rawValue])
    }

    public static func notificationReplied(network: SocialNetwork, error: (any Error)?) {
        StupidMetrics.track("notification_reply", properties: ["network": network.rawValue, "outcome": error == nil ? "ok" : "error"])
        if let error {
            StupidMetrics.error("notification_reply_failed", error: error, properties: ["network": network.rawValue])
        }
    }

    /// A post was liked, unliked, reposted or bookmarked (each opens the network when it can't be done here), unreposted, unbookmarked,
    /// replied to or quoted from a notification.
    public static func postEngaged(network: SocialNetwork, action: String, error: (any Error)?) {
        StupidMetrics.track("post_engage", properties: ["network": network.rawValue, "action": action, "outcome": error == nil ? "ok" : "error"])
        if let error {
            StupidMetrics.error("post_engage_failed", error: error, properties: ["network": network.rawValue, "action": action])
        }
    }

    // MARK: Background refresh

    /// iOS woke the app and the Chats list reloaded and loaded changed chats ahead.
    public static func backgroundRefreshed() {
        StupidMetrics.track("background_refresh")
    }

    public static func backgroundRefreshFailed(_ error: any Error) {
        StupidMetrics.error("background_refresh_schedule_failed", error: error)
    }

    /// A message the notification extension left in the chat inbox couldn't be stored.
    public static func chatInboxImportFailed(_ error: any Error) {
        StupidMetrics.error("chat_inbox_import_failed", error: error)
    }

    // MARK: Chat reminders

    /// A reminder was set: `delay` is the preset or `custom`, `delivery` whether it was pushed to other devices
    /// (`pushed`), there were none (`local_only`) or scheduling the push failed (`push_failed`).
    static func chatReminderSet(network: SocialNetwork, delay: String, delivery: String) {
        StupidMetrics.track("chat_reminder_set", properties: ["network": network.rawValue, "delay": delay, "delivery": delivery])
    }

    /// A reminder was opened: from its notification, set here (`local`) or pushed by another device (`push`), or the feed.
    public static func chatReminderOpened(source: String) {
        StupidMetrics.track("chat_reminder_open", properties: ["source": source])
    }

    /// A reminder was cleared: Mark as Done in the chat (`chat`) or Remove Reminder in the feed (`feed`).
    public static func chatReminderDone(via: String) {
        StupidMetrics.track("chat_reminder_done", properties: ["via": via])
    }

    /// Registering for, scheduling or cancelling reminder pushes to the user's other devices failed.
    static func chatReminderPushFailed(step: String, error: any Error) {
        StupidMetrics.error("chat_reminder_push_failed", error: error, properties: ["step": step])
    }

    // MARK: Accounts

    static func accountConnected(network: SocialNetwork, isReconnect: Bool) {
        StupidMetrics.track("account_connect", properties: ["network": network.rawValue, "reconnect": isReconnect ? "yes" : "no"])
    }

    static func accountConnectFailed(network: SocialNetwork, error: any Error) {
        StupidMetrics.error("account_connect_failed", error: error, properties: ["network": network.rawValue])
    }

    /// How an Instagram login page ended: `ok`, `checkpoint` (Instagram asked for verification and the challenge
    /// opened), `checkpoint_unresolved` (still asking after it ran) or `missing_cookies` (signed in without the
    /// session cookies the app needs).
    public static func instagramLogin(outcome: String) {
        StupidMetrics.track("instagram_login", properties: ["outcome": outcome])
    }

    static func accountRemoved(network: SocialNetwork) {
        StupidMetrics.track("account_remove", properties: ["network": network.rawValue])
    }

    // MARK: Stories

    public static func storyOpened(network: SocialNetwork) {
        StupidMetrics.track("story_open", properties: ["network": network.rawValue])
    }

    static func storyPosted(error: (any Error)?) {
        StupidMetrics.track("story_post", properties: ["network": SocialNetwork.instagram.rawValue, "outcome": error == nil ? "ok" : "error"])
        if let error {
            StupidMetrics.error("story_post_failed", error: error, properties: ["network": SocialNetwork.instagram.rawValue])
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
}
