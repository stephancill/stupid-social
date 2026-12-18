import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An encrypted X Chat attachment: where X stores it and which conversation key opens it.
public struct XChatMediaReference: Hashable, Sendable {
    let conversationId: String
    let hashKey: String
    let keyVersion: String
    /// The filename's extension, for the cache file and the MIME type, so players and Quick Look know the type.
    let fileExtension: String
}

/// A file to send in an X chat, with what its `MediaAttachment` records: the kind, pixel size and length.
public struct XChatOutgoingMedia: Sendable {
    let data: Data
    var filename: String
    let kind: XChatMessageContents.Media.Kind
    let width: Int64?
    let height: Int64?
    let durationMillis: Int64?

    var fileExtension: String {
        (filename as NSString).pathExtension.lowercased()
    }

    /// GIFs and images take their size from their pixels (turned for EXIF rotations), videos theirs and their
    /// length from AVFoundation; anything else, audio included, goes as a file.
    init(data: Data, mimeType: String, filename: String, isImage: Bool) async {
        self.data = data
        self.filename = filename
        var width: Int64?, height: Int64?, duration: Int64?
        if mimeType == "image/gif" {
            kind = .gif
            (width, height) = Self.pixelSize(of: data)
        } else if isImage, mimeType != "image/svg+xml" {
            kind = .image
            (width, height) = Self.pixelSize(of: data)
        } else if mimeType.hasPrefix("video/") {
            kind = .video
            (width, height, duration) = await Self.videoInfo(of: data, filename: filename)
        } else {
            kind = .file
        }
        self.width = width
        self.height = height
        durationMillis = duration
    }

    /// A voice message as X's web recorder sends it (observed 2026-11-07): AAC in MP4 named
    /// `voice_note_<ms>.m4a`, type AUDIO with its length; X keeps no waveform. A picked audio file goes as a file.
    init(voiceNote data: Data, durationMillis: Int64) {
        self.data = data
        filename = "voice_note_\(Int64(Date().timeIntervalSince1970 * 1000)).m4a"
        kind = .audio
        width = nil
        height = nil
        self.durationMillis = durationMillis
    }

    /// A file of a message being forwarded, with what its `MediaAttachment` recorded.
    static func forwarded(data: Data, filename: String, kind: XChatMessageContents.Media.Kind, durationMillis: Int64?) async -> XChatOutgoingMedia {
        switch kind {
        case .image, .gif, .video:
            let mimeType = kind == .gif ? "image/gif" : kind == .video ? "video/mp4" : "image/jpeg"
            return await XChatOutgoingMedia(data: data, mimeType: mimeType, filename: filename, isImage: kind != .video)
        case .audio:
            var media = XChatOutgoingMedia(voiceNote: data, durationMillis: durationMillis ?? 0)
            media.filename = filename
            return media
        case .file, .svg:
            return XChatOutgoingMedia(file: data, filename: filename, kind: kind)
        }
    }

    private init(file data: Data, filename: String, kind: XChatMessageContents.Media.Kind) {
        self.data = data
        self.filename = filename
        self.kind = kind
        width = nil
        height = nil
        durationMillis = nil
    }

    /// A composer attachment as X Chat sends it. Videos that aren't MPEG-4 (QuickTime from Photos and the camera,
    /// often HEVC) are exported as H.264 MPEG-4 first, which every X client plays.
    static func attachment(data: Data, mimeType: String, filename: String, isImage: Bool) async throws -> XChatOutgoingMedia {
        guard mimeType.hasPrefix("video/"), mimeType != "video/mp4" else {
            return await XChatOutgoingMedia(data: data, mimeType: mimeType, filename: filename, isImage: isImage)
        }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(filename)")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        try data.write(to: source)
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetHighestQuality) else {
            throw SourceError.serviceError("Couldn't convert this video for X.")
        }
        try await session.export(to: output, as: .mp4)
        let name = ((filename as NSString).deletingPathExtension.isEmpty ? "video" : (filename as NSString).deletingPathExtension) + ".mp4"
        return try await XChatOutgoingMedia(data: Data(contentsOf: output), mimeType: "video/mp4", filename: name, isImage: false)
    }

    private static func pixelSize(of data: Data) -> (Int64?, Int64?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int64, let height = properties[kCGImagePropertyPixelHeight] as? Int64
        else { return (nil, nil) }
        // EXIF orientations 5–8 are rotated a quarter turn.
        return (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5 ? (height, width) : (width, height)
    }

    private static func videoInfo(of data: Data, filename: String) async -> (Int64?, Int64?, Int64?) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(filename)")
        defer { try? FileManager.default.removeItem(at: file) }
        guard (try? data.write(to: file)) != nil else { return (nil, nil, nil) }
        let asset = AVURLAsset(url: file)
        let duration = try? await asset.load(.duration)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform)
        else { return (nil, nil, duration.map { Int64($0.seconds * 1000) }) }
        let shown = size.applying(transform)
        return (Int64(abs(shown.width)), Int64(abs(shown.height)), duration.map { Int64($0.seconds * 1000) })
    }
}

/// `xchatmedia://media/<conversation id>/<media hash key>?v=<key version>&ext=<extension>`: an encrypted X Chat
/// attachment any image view, video player or file preview loads through `URLSession`, since
/// `XChatMediaURLProtocol` serves the scheme. It names no key, so it is safe to keep; the conversation key comes
/// from whichever X account's `XChatClient` has it.
enum XChatMediaURL {
    nonisolated static let scheme = "xchatmedia"

    nonisolated static func make(_ reference: XChatMediaReference) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "media"
        components.path = "/\(reference.conversationId)/\(reference.hashKey)"
        components.queryItems = [
            URLQueryItem(name: "v", value: reference.keyVersion),
            URLQueryItem(name: "ext", value: reference.fileExtension),
        ]
        return components.url
    }

    nonisolated static func parse(_ url: URL) -> XChatMediaReference? {
        guard url.scheme == scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count == 2, let version = components.queryItems?.first(where: { $0.name == "v" })?.value else { return nil }
        let fileExtension = components.queryItems?.first(where: { $0.name == "ext" })?.value ?? ""
        return XChatMediaReference(conversationId: parts[0], hashKey: parts[1], keyVersion: version, fileExtension: fileExtension)
    }

    /// dm-core's media URL: `https://ton.x.com/i/ton/data/xchat_media/<conversation id>/<media hash key>`.
    nonisolated static func downloadURL(_ reference: XChatMediaReference) -> URL {
        URL(string: "https://ton.x.com/i/ton/data/xchat_media/")!
            .appendingPathComponent(reference.conversationId)
            .appendingPathComponent(reference.hashKey)
    }
}

/// Decrypted X Chat media in Caches, named by a hash of where X stores it. Cleared when the X Chat keys are
/// forgotten; iOS may purge it any time.
enum XChatMediaCache {
    nonisolated static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("xchat-media", isDirectory: true)
    }

    nonisolated static func file(for reference: XChatMediaReference) -> URL {
        let name = SHA256.hash(data: Data("\(reference.conversationId)/\(reference.hashKey)".utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(reference.fileExtension.isEmpty ? name : "\(name).\(reference.fileExtension)")
    }

    nonisolated static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Serves `xchatmedia:` URLs: from the cache, or by downloading and decrypting through an `XChatClient`, so chat
/// bubbles, the image viewer, videos and files load X Chat media lazily, only when shown. Registered with
/// `register(clients:)` whenever the accounts change. A URL doesn't name its account, so an account that already
/// holds the conversation key goes first, then the others try in turn (one that isn't in the conversation fails).
public final class XChatMediaURLProtocol: URLProtocol, @unchecked Sendable {
    private nonisolated(unsafe) static var clients: [XChatClient] = []
    private var loadTask: Task<Void, Never>?

    public static func register(clients: [XChatClient]) {
        self.clients = clients
        URLProtocol.registerClass(XChatMediaURLProtocol.self)
    }

    override public class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == XChatMediaURL.scheme
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override public func startLoading() {
        let clients = Self.clients
        guard let url = request.url, let reference = XChatMediaURL.parse(url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        // URLProtocol's client may be called from any thread; the instance only crosses into the task.
        let loader = Loader(urlProtocol: self)
        loadTask = Task {
            do {
                let file = try await Self.load(reference, clients: clients)
                guard !Task.isCancelled else { return }
                try loader.finish(url: url, file: file, fileExtension: reference.fileExtension)
            } catch {
                loader.fail(error)
            }
        }
    }

    override public func stopLoading() {
        loadTask?.cancel()
    }

    /// The decrypted file, downloading it once even when several views ask at the same time.
    private static func load(_ reference: XChatMediaReference, clients: [XChatClient]) async throws -> URL {
        let file = XChatMediaCache.file(for: reference)
        if FileManager.default.fileExists(atPath: file.path) {
            return file
        }
        try await XChatMediaDownloads.shared.download(reference) {
            try FileManager.default.createDirectory(at: XChatMediaCache.directory, withIntermediateDirectories: true)
            var ordered: [XChatClient] = []
            for client in clients {
                if await client.hasKey(conversationId: reference.conversationId, version: reference.keyVersion) {
                    ordered.insert(client, at: 0)
                } else {
                    ordered.append(client)
                }
            }
            var lastError: Error = URLError(.unsupportedURL)
            for client in ordered {
                do {
                    try await client.downloadMedia(reference, to: file)
                    return
                } catch {
                    lastError = error
                }
            }
            throw lastError
        }
        return file
    }

    private struct Loader: @unchecked Sendable {
        let urlProtocol: XChatMediaURLProtocol

        /// Hands the file over a megabyte at a time from a memory map, so a long video isn't read in at once.
        func finish(url: URL, file: URL, fileExtension: String) throws {
            let data = try Data(contentsOf: file, options: .alwaysMapped)
            let mimeType = UTType(filenameExtension: fileExtension)?.preferredMIMEType
            let response = URLResponse(url: url, mimeType: mimeType, expectedContentLength: data.count, textEncodingName: nil)
            urlProtocol.client?.urlProtocol(urlProtocol, didReceive: response, cacheStoragePolicy: .notAllowed)
            var offset = 0
            while offset < data.count {
                let end = min(offset + 1 << 20, data.count)
                urlProtocol.client?.urlProtocol(urlProtocol, didLoad: data.subdata(in: offset ..< end))
                offset = end
            }
            urlProtocol.client?.urlProtocolDidFinishLoading(urlProtocol)
        }

        func fail(_ error: Error) {
            urlProtocol.client?.urlProtocol(urlProtocol, didFailWithError: error)
        }
    }
}

/// One download per attachment at a time; later requests wait for the first.
private actor XChatMediaDownloads {
    static let shared = XChatMediaDownloads()
    private var running: [XChatMediaReference: Task<Void, Error>] = [:]

    func download(_ reference: XChatMediaReference, _ work: @escaping @Sendable () async throws -> Void) async throws {
        if let task = running[reference] {
            return try await task.value
        }
        let task = Task { try await work() }
        running[reference] = task
        defer { running[reference] = nil }
        try await task.value
    }
}
