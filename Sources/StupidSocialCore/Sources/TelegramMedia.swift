import AVFoundation
import Foundation
import ImageIO
import StupidSocialPush
import UniformTypeIdentifiers

/// Rich content in a Telegram message, kept `Codable` for the chat snapshot; the chat maps it to `ChatEmbed`.
public enum TelegramEmbed: Codable, Hashable, Sendable {
    case image(url: URL, aspectRatio: Double?)
    case card(title: String, subtitle: String?, systemImage: String, imageURL: URL?, link: URL?)
    case video(url: URL, posterURL: URL?, aspectRatio: Double?, duration: String?, isGIF: Bool)
    case file(url: URL, filename: String, subtitle: String?, thumbnailURL: URL?)
    /// An audio file, which plays in the chat.
    case audio(url: URL, title: String, subtitle: String?)
    /// A voice message, with its waveform (levels from 0 to 1).
    case voice(url: URL, duration: Double?, waveform: [Double]?)
    case sticker(ChatSticker)
    /// A link preview with large media (`.image` and `.video` embeds), shown as `ChatEmbed.linkPreview`.
    case linkPreview(title: String, subtitle: String?, link: URL?, media: [TelegramEmbed])
}

/// One emoji's total on a message; `isMine` when the user chose it.
public struct TelegramReaction: Codable, Hashable, Sendable {
    public let emoji: String
    public let count: Int
    public let isMine: Bool
}

/// Who reacted with what, from a message's recent reactions (Telegram sends them for small chats).
public struct TelegramReactor: Codable, Hashable, Sendable {
    public let emoji: String
    public let peerId: Int64
    public let isMine: Bool
    /// Optional so snapshots saved before it existed still decode.
    private let unread: Bool?

    public init(emoji: String, peerId: Int64, isMine: Bool, isUnread: Bool = false) {
        self.emoji = emoji
        self.peerId = peerId
        self.isMine = isMine
        unread = isUnread
    }

    /// Someone else's reaction to the user's message that the user hasn't seen.
    public var isUnread: Bool {
        unread == true
    }
}

/// `tgfile://file/<key>?dc=<dc>&loc=<InputFileLocation>`: a Telegram file any image view can load through
/// `URLSession`, since `TelegramFileURLProtocol` serves the scheme. The location is the TL-encoded
/// `InputFileLocation` (base64url), so the URL needs no lookup table; `key` names the disk cache entry.
enum TelegramMediaURL {
    static let scheme = "tgfile"
    /// Thumbnails, photos, static stickers and avatars.
    static let maxDownloadSize = 20 * 1024 * 1024
    /// Videos, voice messages and files, downloaded whole when the user plays or opens them. Larger ones stay cards:
    /// a download is held in memory, and comes at a few hundred KB a second (observed 2026-10-30).
    static let maxWholeDownloadSize = 200 * 1024 * 1024

    /// `maxSize` is how much of the file the URL loads: more than `maxDownloadSize` only for whole documents.
    static func make(key: String, dc: Int, location: TLObject, maxSize: Int = maxDownloadSize) -> URL? {
        var writer = TLWriter()
        guard (try? writer.object(location)) != nil else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "file"
        components.path = "/" + key
        components.queryItems = [
            URLQueryItem(name: "dc", value: String(dc)),
            URLQueryItem(name: "loc", value: writer.data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")),
        ]
        if maxSize != maxDownloadSize {
            components.queryItems?.append(URLQueryItem(name: "max", value: String(maxSize)))
        }
        return components.url
    }

    static func maxSize(of url: URL) -> Int {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "max" }?.value.flatMap(Int.init) ?? maxDownloadSize
    }

    static func parse(_ url: URL) -> (key: String, dc: Int, location: TLObject)? {
        guard url.scheme == scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let dc = components.queryItems?.first(where: { $0.name == "dc" })?.value.flatMap(Int.init),
              var encoded = components.queryItems?.first(where: { $0.name == "loc" })?.value
        else { return nil }
        encoded = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded) else { return nil }
        var reader = TLReader(data)
        guard let location = (try? reader.value(.boxed("InputFileLocation")))?.object else { return nil }
        return (String(components.path.dropFirst()), dc, location)
    }

    static func cacheName(_ key: String) -> String {
        TelegramCrypto.sha256(Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Serves `tgfile:` URLs from `TelegramClient`, so `CachedAsyncImage`, chat bubbles and the image viewer load
/// Telegram files lazily, only when shown. Registered with `register(clients:)` whenever the Telegram accounts
/// change. A URL doesn't name its account, so each signed-in account tries in turn: another account's file
/// reference fails and the next one gets it.
public final class TelegramFileURLProtocol: URLProtocol, @unchecked Sendable {
    private nonisolated(unsafe) static var telegrams: [TelegramClient] = []
    private var loadTask: Task<Void, Never>?

    public static func register(clients: [TelegramClient]) {
        telegrams = clients
        URLProtocol.registerClass(TelegramFileURLProtocol.self)
    }

    override public class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == TelegramMediaURL.scheme
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override public func startLoading() {
        let telegrams = Self.telegrams
        guard let url = request.url, !telegrams.isEmpty else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        // URLProtocol's client may be called from any thread; the instance only crosses into the task.
        let loader = Loader(urlProtocol: self)
        loadTask = Task {
            var lastError: Error = URLError(.unsupportedURL)
            for telegram in telegrams {
                guard await telegram.account != nil else { continue }
                do {
                    let data = try await telegram.file(at: url)
                    Self.saveForNotifications(url: url, data: data)
                    guard !Task.isCancelled else { return }
                    loader.finish(url: url, data: data)
                    return
                } catch {
                    lastError = error
                }
            }
            loader.fail(lastError)
        }
    }

    /// User and group avatars go to the App Group too, for the notification extension to show: a private message
    /// with its sender's photo, a group message with the group's.
    private static func saveForNotifications(url: URL, data: Data) {
        guard let key = TelegramMediaURL.parse(url)?.key, key.hasPrefix("avatar-") else { return }
        let peer = key.dropFirst("avatar-".count)
        guard let colon = peer.firstIndex(of: ":"),
              let id = peer[peer.index(after: colon)...].split(separator: "-").first.flatMap({ Int64($0) })
        else { return }
        switch peer[..<colon] {
        case "user": TelegramAvatarStore().save(data, userId: id)
        case "chat", "channel": TelegramAvatarStore().save(data, groupId: id)
        default: break
        }
    }

    private struct Loader: @unchecked Sendable {
        let urlProtocol: TelegramFileURLProtocol

        func finish(url: URL, data: Data) {
            let response = URLResponse(url: url, mimeType: nil, expectedContentLength: data.count, textEncodingName: nil)
            urlProtocol.client?.urlProtocol(urlProtocol, didReceive: response, cacheStoragePolicy: .notAllowed)
            urlProtocol.client?.urlProtocol(urlProtocol, didLoad: data)
            urlProtocol.client?.urlProtocolDidFinishLoading(urlProtocol)
        }

        func fail(_ error: Error) {
            urlProtocol.client?.urlProtocol(urlProtocol, didFailWithError: error)
        }
    }

    override public func stopLoading() {
        loadTask?.cancel()
    }
}

/// Telegram media and reactions as the app shows them.
enum TelegramMediaParser {
    /// The largest photo size whose long side is at most `maxSide`, else the smallest larger one.
    static func bestSize(_ sizes: [TLObject], maxSide: Int32 = 1280) -> (type: String, width: Int32, height: Int32)? {
        let candidates = sizes.compactMap { size -> (String, Int32, Int32)? in
            guard ["photoSize", "photoSizeProgressive", "photoCachedSize"].contains(size.name),
                  let type = size["type"]?.string, let w = size["w"]?.int, let h = size["h"]?.int
            else { return nil }
            return (type, w, h)
        }
        let fitting = candidates.filter { max($0.1, $0.2) <= maxSide }
        if let best = fitting.max(by: { $0.1 * $0.2 < $1.1 * $1.2 }) {
            return best
        }
        return candidates.min { $0.1 * $0.2 < $1.1 * $1.2 }
    }

    static func photoURL(_ photo: TLObject, maxSide: Int32 = 1280) -> (url: URL, aspectRatio: Double)? {
        guard photo.name == "photo", let id = photo["id"]?.long, let accessHash = photo["access_hash"]?.long,
              let reference = photo["file_reference"]?.bytes, let dc = photo["dc_id"]?.int,
              let size = bestSize(photo.objects("sizes"), maxSide: maxSide)
        else { return nil }
        let location = TLObject("inputPhotoFileLocation", ["id": .long(id), "access_hash": .long(accessHash), "file_reference": .bytes(reference), "thumb_size": .string(size.type)])
        guard let url = TelegramMediaURL.make(key: "photo-\(id)-\(size.type)", dc: Int(dc), location: location) else { return nil }
        return (url, Double(size.width) / Double(max(size.height, 1)))
    }

    /// A document's thumbnail, or the whole document when `thumbSize` is empty (static stickers).
    static func documentURL(_ document: TLObject, thumbSize: String) -> URL? {
        guard let id = document["id"]?.long, let accessHash = document["access_hash"]?.long,
              let reference = document["file_reference"]?.bytes, let dc = document["dc_id"]?.int
        else { return nil }
        let location = TLObject("inputDocumentFileLocation", ["id": .long(id), "access_hash": .long(accessHash), "file_reference": .bytes(reference), "thumb_size": .string(thumbSize)])
        return TelegramMediaURL.make(key: "document-\(id)-\(thumbSize.isEmpty ? "full" : thumbSize)", dc: Int(dc), location: location)
    }

    /// The whole document, named `filename` (the URL's last path component), so the player and Quick Look know its
    /// type; `nil` when it's larger than the app downloads.
    static func wholeDocumentURL(_ document: TLObject, filename: String) -> URL? {
        guard let id = document["id"]?.long, let accessHash = document["access_hash"]?.long,
              let reference = document["file_reference"]?.bytes, let dc = document["dc_id"]?.int,
              (document["size"]?.long ?? .max) <= Int64(TelegramMediaURL.maxWholeDownloadSize)
        else { return nil }
        let location = TLObject("inputDocumentFileLocation", ["id": .long(id), "access_hash": .long(accessHash), "file_reference": .bytes(reference), "thumb_size": .string("")])
        let name = filename.replacingOccurrences(of: "/", with: "_")
        return TelegramMediaURL.make(key: "document-\(id)/\(name)", dc: Int(dc), location: location, maxSize: TelegramMediaURL.maxWholeDownloadSize)
    }

    /// A sticker document as the chat draws it: TGS (Lottie), WebM (VP9 with alpha) or WebP, the whole file loaded
    /// (stickers are at most 64 KB for TGS and 256 KB for WebM and WebP), with its largest thumbnail up to 320 px as
    /// the still shown while it loads. `nil` for other documents.
    static func sticker(_ document: TLObject) -> ChatSticker? {
        guard document.name == "document", let id = document["id"]?.long else { return nil }
        let format: ChatStickerFormat
        switch document["mime_type"]?.string {
        case "application/x-tgsticker": format = .lottie
        case "video/webm": format = .video
        case "image/webp", "image/png": format = .image
        default: return nil
        }
        guard let url = documentURL(document, thumbSize: "") else { return nil }
        let attributes = document.objects("attributes")
        let size = attributes.first { $0.name == "documentAttributeImageSize" || $0.name == "documentAttributeVideo" }
        let aspect = size.flatMap { size in size["w"]?.int.flatMap { w in size["h"]?.int.map { Double(w) / Double(max($0, 1)) } } } ?? 1
        let alt = attributes.first { $0.name == "documentAttributeSticker" || $0.name == "documentAttributeCustomEmoji" }?["alt"]?.string
        let poster = format == .image ? nil : bestSize(document.objects("thumbs"), maxSide: 320).flatMap { documentURL(document, thumbSize: $0.type) }
        return ChatSticker(id: String(id), url: url, format: format, posterURL: poster, aspectRatio: aspect, alt: alt?.isEmpty == false ? alt : nil)
    }

    /// A voice message's waveform: 5-bit levels packed least significant bit first, usually 100 of them in 63 bytes
    /// (observed 2026-10-30), scaled to 0...1.
    static func waveform(_ data: Data) -> [Double] {
        let bytes = [UInt8](data)
        return (0 ..< bytes.count * 8 / 5).map { index in
            let bit = index * 5
            let pair = Int(bytes[bit / 8]) | (bit / 8 + 1 < bytes.count ? Int(bytes[bit / 8 + 1]) << 8 : 0)
            return Double((pair >> (bit % 8)) & 31) / 31
        }
    }

    /// Levels from 0 to 1 packed as `waveform` reads them.
    static func packedWaveform(_ levels: [Double]) -> Data {
        var bytes = [UInt8](repeating: 0, count: (levels.count * 5 + 7) / 8)
        for (index, level) in levels.enumerated() {
            let bit = index * 5
            let value = Int((min(max(level, 0), 1) * 31).rounded()) << (bit % 8)
            bytes[bit / 8] |= UInt8(value & 0xFF)
            if bit / 8 + 1 < bytes.count {
                bytes[bit / 8 + 1] |= UInt8(value >> 8)
            }
        }
        return Data(bytes)
    }

    /// A file name with the extension the MIME type implies, for documents sent without a name.
    static func filename(of document: TLObject, fallback: String) -> String {
        if let name = document.objects("attributes").first(where: { $0.name == "documentAttributeFilename" })?["file_name"]?.string, !name.isEmpty {
            return name
        }
        let ext = switch document["mime_type"]?.string ?? "" {
        case "video/mp4": "mp4"
        case "video/quicktime": "mov"
        case "audio/ogg": "ogg"
        case "audio/mpeg": "mp3"
        case "audio/mp4", "audio/x-m4a": "m4a"
        case "image/gif": "gif"
        default: "bin"
        }
        return "\(fallback).\(ext)"
    }

    /// A user's or chat's small profile photo, through `inputPeer` (which may be `inputPeerUserFromMessage`).
    /// The 160 px profile photo, or with `big` the 640 px one for full screen (probe `avatar --big`).
    static func avatarURL(photo: TLObject?, inputPeer: TLObject, key: String, big: Bool = false) -> URL? {
        guard let photo, let photoId = photo["photo_id"]?.long, let dc = photo["dc_id"]?.int else { return nil }
        var location = TLObject("inputPeerPhotoFileLocation", ["peer": .object(inputPeer), "photo_id": .long(photoId)])
        if big {
            location["big"] = .bool(true)
        }
        return TelegramMediaURL.make(key: "avatar-\(key)-\(photoId)\(big ? "-big" : "")", dc: Int(dc), location: location)
    }

    /// A small picture of a message's photo, video, GIF or large link preview for its Chats row, as Telegram's
    /// own list shows; `nil` for other media.
    static func previewThumbnailURL(of message: TLObject) -> URL? {
        guard let media = message["media"]?.object else { return nil }
        switch media.name {
        case "messageMediaPhoto":
            return media["photo"]?.object.flatMap { photoURL($0, maxSide: 320)?.url }
        case "messageMediaDocument":
            guard let document = media["document"]?.object else { return nil }
            let attributes = document.objects("attributes")
            let isVisual = attributes.contains { ["documentAttributeVideo", "documentAttributeAnimated"].contains($0.name) }
                || (document["mime_type"]?.string ?? "").hasPrefix("image/")
            guard isVisual, !attributes.contains(where: { $0.name == "documentAttributeSticker" }),
                  let thumb = bestSize(document.objects("thumbs"), maxSide: 320)
            else { return nil }
            return documentURL(document, thumbSize: thumb.type)
        case "messageMediaWebPage":
            guard let page = media["webpage"]?.object, page.flag("has_large_media") else { return nil }
            return page["photo"]?.object.flatMap { photoURL($0, maxSide: 320)?.url }
        default:
            return nil
        }
    }

    /// What a message's media shows: embeds, and a one-line label for previews and media without a picture.
    static func content(of media: TLObject) -> (label: String?, embeds: [TelegramEmbed]) {
        switch media.name {
        case "messageMediaPhoto":
            guard let photo = media["photo"]?.object, let image = photoURL(photo) else { return ("Photo", []) }
            return ("Photo", [.image(url: image.url, aspectRatio: image.aspectRatio)])
        case "messageMediaDocument":
            guard let document = media["document"]?.object else { return ("File", []) }
            return documentContent(document)
        case "messageMediaWebPage":
            guard let page = media["webpage"]?.object, page.name == "webPage" else { return (nil, []) }
            let title = [page["title"]?.string, page["site_name"]?.string, page["display_url"]?.string].compactMap(\.self).first { !$0.isEmpty } ?? "Link"
            let subtitle = [page["description"]?.string, page["site_name"]?.string].compactMap(\.self).first { !$0.isEmpty && $0 != title }
            let link = page["url"]?.string.flatMap(URL.init)
            let media = page.flag("has_large_media") ? webPageMedia(page) : []
            if !media.isEmpty {
                return (nil, [.linkPreview(title: title, subtitle: subtitle.map { String($0.prefix(300)) }, link: link, media: media)])
            }
            return (nil, [.card(
                title: title,
                subtitle: subtitle.map { String($0.prefix(160)) },
                systemImage: "link",
                imageURL: page["photo"]?.object.flatMap { photoURL($0, maxSide: 320)?.url },
                link: link,
            )])
        case "messageMediaGeo", "messageMediaGeoLive", "messageMediaVenue":
            let point = media["geo"]?.object
            let link = point.flatMap { point -> URL? in
                guard let lat = point["lat"].flatMap({ if case let .double(v) = $0 { v } else { nil } }),
                      let long = point["long"].flatMap({ if case let .double(v) = $0 { v } else { nil } })
                else { return nil }
                return URL(string: "https://maps.apple.com/?ll=\(lat),\(long)")
            }
            let title = media["title"]?.string ?? "Location"
            return ("Location", [.card(title: title, subtitle: media["address"]?.string, systemImage: "mappin.and.ellipse", imageURL: nil, link: link)])
        case "messageMediaContact":
            let name = [media["first_name"]?.string, media["last_name"]?.string].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " ")
            return ("Contact", [.card(title: name.isEmpty ? "Contact" : name, subtitle: media["phone_number"]?.string, systemImage: "person.crop.circle", imageURL: nil, link: nil)])
        case "messageMediaPoll":
            let question = media["poll"]?.object?["question"]?.object?["text"]?.string
            return ("Poll", [.card(title: question ?? "Poll", subtitle: "Poll", systemImage: "chart.bar", imageURL: nil, link: nil)])
        case "messageMediaDice":
            return (media["emoticon"]?.string ?? "🎲", [])
        case "messageMediaGame": return ("Game", [])
        case "messageMediaInvoice": return ("Invoice", [])
        case "messageMediaStory": return ("Story", [])
        case "messageMediaGiveaway", "messageMediaGiveawayResults": return ("Giveaway", [])
        case "messageMediaEmpty": return (nil, [])
        default: return ("Attachment", [])
        }
    }

    /// A large-media link preview's photos and videos (probe `webpage-preview`): its own video or GIF, else its
    /// Instant View page's photos and videos in page order (a multi-photo post's own photos, where the preview's
    /// photo is a collage of them), else its photo.
    static func webPageMedia(_ page: TLObject) -> [TelegramEmbed] {
        func isMedia(_ embed: TelegramEmbed) -> Bool {
            switch embed {
            case .image, .video: true
            default: false
            }
        }
        // A video too large to download is left out, and the page's photo shown instead.
        if let document = page["document"]?.object, case let media = documentContent(document).embeds.filter(isMedia), !media.isEmpty {
            // The page's photo is the larger poster: a document's thumbnail is at most 320 px (observed 2026-11-09).
            let poster = page["photo"]?.object.flatMap { photoURL($0, maxSide: 1280)?.url }
            return media.map { embed in
                guard case let .video(url, posterURL, aspectRatio, duration, isGIF) = embed else { return embed }
                return .video(url: url, posterURL: poster ?? posterURL, aspectRatio: aspectRatio, duration: duration, isGIF: isGIF)
            }
        }
        var media: [TelegramEmbed] = []
        if let cached = page["cached_page"]?.object {
            let photos = Dictionary(cached.objects("photos").compactMap { photo in photo["id"]?.long.map { ($0, photo) } }) { first, _ in first }
            let documents = Dictionary(cached.objects("documents").compactMap { document in document["id"]?.long.map { ($0, document) } }) { first, _ in first }
            /// A divider ends the page's body: after it come footers such as fxtwitter's "About author" with the
            /// author's photo (observed 2026-11-09).
            func walk(_ blocks: [TLObject]) -> Bool {
                for block in blocks {
                    switch block.name {
                    case "pageBlockDivider":
                        return false
                    case "pageBlockPhoto":
                        if let photo = block["photo_id"]?.long.flatMap({ photos[$0] }), let image = photoURL(photo) {
                            media.append(.image(url: image.url, aspectRatio: image.aspectRatio))
                        }
                    case "pageBlockVideo":
                        if let document = block["video_id"]?.long.flatMap({ documents[$0] }) {
                            media += documentContent(document).embeds.filter(isMedia)
                        }
                    case "pageBlockCollage", "pageBlockSlideshow":
                        if !walk(block.objects("items")) { return false }
                    case "pageBlockCover":
                        if let cover = block["cover"]?.object, !walk([cover]) { return false }
                    default:
                        break
                    }
                }
                return true
            }
            _ = walk(cached.objects("blocks"))
        }
        if media.isEmpty, let photo = page["photo"]?.object, let image = photoURL(photo) {
            media.append(.image(url: image.url, aspectRatio: image.aspectRatio))
        }
        return media
    }

    private static func documentContent(_ document: TLObject) -> (label: String?, embeds: [TelegramEmbed]) {
        let attributes = document.objects("attributes")
        let mime = document["mime_type"]?.string ?? ""
        let thumb = bestSize(document.objects("thumbs"), maxSide: 640)
        let thumbURL = thumb.flatMap { documentURL(document, thumbSize: $0.type) }
        func duration(_ seconds: Double?) -> String? {
            guard let seconds, seconds > 0 else { return nil }
            let total = Int(seconds.rounded())
            return String(format: "%d:%02d", total / 60, total % 60)
        }
        if attributes.contains(where: { $0.name == "documentAttributeSticker" }) {
            guard let sticker = sticker(document) else {
                let label = attributes.first { $0.name == "documentAttributeSticker" }?["alt"]?.string
                return ([label, "Sticker"].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " "), thumbURL.map { [.image(url: $0, aspectRatio: 1)] } ?? [])
            }
            return (sticker.label, [.sticker(sticker)])
        }
        let video = attributes.first { $0.name == "documentAttributeVideo" }
        let isGIF = attributes.contains { $0.name == "documentAttributeAnimated" }
        if let video {
            let seconds = video["duration"].flatMap { if case let .double(v) = $0 { v } else { nil } }
            let label = isGIF ? "GIF" : video.flag("round_message") ? "Video message" : "Video"
            let aspect = video["w"]?.int.flatMap { w in video["h"]?.int.map { Double(w) / Double(max($0, 1)) } }
            if let url = wholeDocumentURL(document, filename: filename(of: document, fallback: isGIF ? "animation" : "video")) {
                return (label, [.video(url: url, posterURL: thumbURL, aspectRatio: aspect, duration: isGIF ? nil : duration(seconds), isGIF: isGIF)])
            }
            if isGIF, let thumbURL {
                return (label, [.image(url: thumbURL, aspectRatio: aspect)])
            }
            return (label, [.card(title: label, subtitle: duration(seconds), systemImage: "play.rectangle", imageURL: thumbURL, link: nil)])
        }
        if let audio = attributes.first(where: { $0.name == "documentAttributeAudio" }) {
            let seconds = audio["duration"]?.int.map(Double.init)
            let isVoice = audio.flag("voice")
            if isVoice, let url = wholeDocumentURL(document, filename: filename(of: document, fallback: "voice")) {
                return ("Voice message", [.voice(url: url, duration: seconds, waveform: audio["waveform"]?.bytes.map(waveform))])
            }
            let title = isVoice ? "Voice message" : audio["title"]?.string ?? "Audio"
            let subtitle = [isVoice ? nil : audio["performer"]?.string, duration(seconds)].compactMap(\.self).joined(separator: " · ")
            if let url = wholeDocumentURL(document, filename: filename(of: document, fallback: isVoice ? "voice" : "audio")) {
                return (title, [.audio(url: url, title: title, subtitle: subtitle.isEmpty ? nil : subtitle)])
            }
            return (title, [.card(title: title, subtitle: subtitle.isEmpty ? nil : subtitle, systemImage: isVoice ? "waveform" : "music.note", imageURL: thumbURL, link: nil)])
        }
        if isGIF, let url = wholeDocumentURL(document, filename: filename(of: document, fallback: "animation")) {
            return ("GIF", [.video(url: url, posterURL: thumbURL, aspectRatio: nil, duration: nil, isGIF: true)])
        }
        let name = attributes.first { $0.name == "documentAttributeFilename" }?["file_name"]?.string ?? "File"
        let size = document["size"]?.long.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        // Images sent as files show as images when small enough to download.
        if mime.hasPrefix("image/"), mime != "image/svg+xml", (document["size"]?.long ?? .max) <= Int64(TelegramMediaURL.maxDownloadSize),
           let url = documentURL(document, thumbSize: "")
        {
            let imageSize = attributes.first { $0.name == "documentAttributeImageSize" }
            let aspect = imageSize.flatMap { size in size["w"]?.int.flatMap { w in size["h"]?.int.map { Double(w) / Double(max($0, 1)) } } }
            return ("Photo", [.image(url: url, aspectRatio: aspect)])
        }
        if let url = wholeDocumentURL(document, filename: filename(of: document, fallback: "file")) {
            return (name, [.file(url: url, filename: name, subtitle: size, thumbnailURL: thumbURL)])
        }
        return (name, [.card(title: name, subtitle: size, systemImage: "doc", imageURL: thumbURL, link: nil)])
    }

    /// Emoji reaction totals. Custom emoji are keyed `:<document id>:` for the chat's emoji catalog; paid reactions
    /// are Telegram Stars, so they show as ⭐️.
    static func reactions(of message: TLObject) -> (totals: [TelegramReaction], reactors: [TelegramReactor]) {
        guard let reactions = message["reactions"]?.object else { return ([], []) }
        let totals = reactions.objects("results").compactMap { result -> TelegramReaction? in
            guard let reaction = result["reaction"]?.object, let count = result["count"]?.int else { return nil }
            return TelegramReaction(emoji: emoji(reaction), count: Int(count), isMine: result["chosen_order"] != nil)
        }
        return (totals, reactions.objects("recent_reactions").compactMap(reactor))
    }

    /// One person's reaction (`messagePeerReaction`).
    static func reactor(_ peerReaction: TLObject) -> TelegramReactor? {
        guard let reaction = peerReaction["reaction"]?.object, let peer = peerReaction["peer_id"]?.object else { return nil }
        let id = peer["user_id"]?.long ?? peer["channel_id"]?.long ?? peer["chat_id"]?.long ?? 0
        return TelegramReactor(emoji: emoji(reaction), peerId: id, isMine: peerReaction.flag("my"), isUnread: peerReaction.flag("unread"))
    }

    private static func emoji(_ reaction: TLObject) -> String {
        switch reaction.name {
        case "reactionEmoji": reaction["emoticon"]?.string ?? "⭐️"
        case "reactionCustomEmoji": reaction["document_id"]?.long.map(TelegramCustomEmoji.key(documentId:)) ?? "⭐️"
        default: "⭐️"
        }
    }
}

/// What `documentAttributeVideo` and the upload's `thumb` need about a video the user sends: its length, its size as
/// it plays (rotation applied) and a JPEG of its first frame. Telegram makes no thumbnail for a QuickTime video on its
/// own, so it would show blank (probe `send-video`, observed 2026-12-18).
public struct TelegramVideoInfo: Sendable, Equatable {
    public let duration: Double
    public let width: Int
    public let height: Int
    public let thumbnail: Data?

    /// Reads a staged video's file, written to a temporary file for AVFoundation.
    public static func read(_ data: Data, mimeType: String) async throws -> TelegramVideoInfo {
        let url = FileManager.default.temporaryDirectory.appending(path: "telegram-video-\(UUID().uuidString).\(mimeType == "video/quicktime" ? "mov" : "mp4")")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw TelegramError.protocolViolation("no video track") }
        let (naturalSize, transform) = try await track.load(.naturalSize, .preferredTransform)
        let size = naturalSize.applying(transform)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // Telegram's thumbnails are at most 320 px on their longer side.
        generator.maximumSize = CGSize(width: 320, height: 320)
        let thumbnail = try? await jpeg(generator.image(at: .zero).image)
        return TelegramVideoInfo(duration: duration.isFinite ? duration : 0, width: Int(abs(size.width).rounded()), height: Int(abs(size.height).rounded()), thumbnail: thumbnail)
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
