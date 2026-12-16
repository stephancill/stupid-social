import Foundation

enum InstagramDirectMessageParser {
    /// The text, or a description of what was sent.
    static func preview(of message: InstagramDirectMessage) -> String {
        let content = message.content
        let candidates = [
            message.textBody,
            content?.textBody,
            content?.xmaTextBody,
            content?.textFragments?.compactMap(\.plaintext).joined(),
            content?.xma?.titleText,
            content?.xma?.captionBodyText,
        ]
        if let text = candidates.compactMap(cleaned).first {
            return text
        }
        switch shareKind(of: message) {
        case .reel: return "Sent a reel"
        case .post: return "Sent a post"
        case .storyReply: return "Replied to a story"
        case nil: break
        }
        if content?.audioAttachments?.isEmpty == false {
            return "Sent a voice message"
        }
        if let media = content?.media, !media.isEmpty {
            return media.allSatisfy(\.isVideo) ? "Sent a video" : "Sent a photo"
        }
        return cleaned(message.igdSnippet) ?? "Sent a message"
    }

    enum ShareKind {
        case reel
        case post
        case storyReply
    }

    static func shareKind(of message: InstagramDirectMessage) -> ShareKind? {
        guard let xma = message.content?.xma else { return nil }
        if message.contentType == "MONTAGE_SHARE_XMA" || xma.targetUrl?.contains("/stories/") == true {
            return .storyReply
        }
        guard message.isMediaShare else { return nil }
        return xma.previewImage?.previewImageDecorationType == "REEL" || xma.targetUrl?.contains("/reel/") == true ? .reel : .post
    }

    private static func cleaned(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }
}
