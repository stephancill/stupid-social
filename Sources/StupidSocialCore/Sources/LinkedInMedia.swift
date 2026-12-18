import Foundation

/// `limedia://media/<account id>?u=<https URL>`: a file a LinkedIn message carries (photo, file, voice message,
/// video cover), which image views, players and Quick Look load through `URLSession`, since
/// `LinkedInMediaURLProtocol` serves the scheme. LinkedIn serves message media from `www.linkedin.com/dms/prv/…`
/// only with the session cookie (401 without it, observed 2026-12-18), which `URLSession` doesn't send for them.
public enum LinkedInMediaURL {
    nonisolated static let scheme = "limedia"

    /// The media URL for the account, or the URL as it is when it doesn't need the session (such as
    /// `media.licdn.com` profile pictures or Tenor GIFs).
    nonisolated static func make(_ url: URL, accountId: String) -> URL {
        guard url.scheme == "https", url.host == "www.linkedin.com", url.path.hasPrefix("/dms/") else { return url }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "media"
        components.path = "/\(accountId)"
        components.queryItems = [URLQueryItem(name: "u", value: url.absoluteString)]
        return components.url ?? url
    }

    /// The account and the original URL.
    nonisolated static func parse(_ url: URL) -> (accountId: String, url: URL)? {
        guard url.scheme == scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let original = components.queryItems?.first(where: { $0.name == "u" })?.value.flatMap(URL.init(string:))
        else { return nil }
        let accountId = String(components.path.dropFirst())
        guard !accountId.isEmpty else { return nil }
        return (accountId, original)
    }
}

/// Serves `limedia:` URLs by downloading them with the account's session (`LinkedInClient.download`). Registered
/// with `register(clients:)` whenever the accounts change.
public final class LinkedInMediaURLProtocol: URLProtocol, @unchecked Sendable {
    private nonisolated(unsafe) static var clients: [String: LinkedInClient] = [:]
    private var loadTask: Task<Void, Never>?

    public static func register(clients: [String: LinkedInClient]) {
        self.clients = clients
        URLProtocol.registerClass(LinkedInMediaURLProtocol.self)
    }

    override public class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == LinkedInMediaURL.scheme
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override public func startLoading() {
        guard let url = request.url, let reference = LinkedInMediaURL.parse(url), let account = Self.clients[reference.accountId] else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let loader = Loader(urlProtocol: self)
        loadTask = Task {
            do {
                let (data, mimeType) = try await account.download(reference.url)
                guard !Task.isCancelled else { return }
                loader.finish(url: url, data: data, mimeType: mimeType)
            } catch {
                loader.fail(error)
            }
        }
    }

    override public func stopLoading() {
        loadTask?.cancel()
    }

    private struct Loader: @unchecked Sendable {
        let urlProtocol: LinkedInMediaURLProtocol

        func finish(url: URL, data: Data, mimeType: String?) {
            let response = URLResponse(url: url, mimeType: mimeType, expectedContentLength: data.count, textEncodingName: nil)
            urlProtocol.client?.urlProtocol(urlProtocol, didReceive: response, cacheStoragePolicy: .allowedInMemoryOnly)
            urlProtocol.client?.urlProtocol(urlProtocol, didLoad: data)
            urlProtocol.client?.urlProtocolDidFinishLoading(urlProtocol)
        }

        func fail(_ error: Error) {
            urlProtocol.client?.urlProtocol(urlProtocol, didFailWithError: error)
        }
    }
}
