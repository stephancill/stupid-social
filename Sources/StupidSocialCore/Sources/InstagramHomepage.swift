import Foundation

/// `instagramHomepageViewer` on the concurrent pool: it scans the whole homepage, which hung the main actor for
/// about 0.6 s on an iPhone 15 Pro each time the account's profile was refreshed.
@concurrent
func instagramHomepageViewerConcurrently(html: String, accountID: String) async throws -> InstagramDirectViewer {
    try instagramHomepageViewer(html: html, accountID: accountID)
}

func instagramHomepageViewer(html: String, accountID: String) throws -> InstagramDirectViewer {
    let objects = instagramPageObjects(html: html)
    /// A suspended or checkpointed session gets the UFAC page (`/accounts/suspended/`) or the auth platform's
    /// challenge redirect (`/auth_platform/logged_in_redirect/`) in place of the feed: still signed in, with
    /// `PolarisViewer`, but no tray, so it's treated as needing login rather than as a malformed homepage.
    func loggedOut(_ value: Any) -> Bool {
        if let dictionary = value as? [String: Any] {
            if dictionary["is_logged_out_user"] as? Bool == true || dictionary["is_logged_out_user_ssr"] as? Bool == true { return true }
            if let route = dictionary["routePath"] as? String,
               route.hasPrefix("/accounts/suspended/") || route.hasPrefix("/auth_platform/") { return true }
            return dictionary.values.contains(where: loggedOut)
        }
        return (value as? [Any])?.contains(where: loggedOut) ?? false
    }
    guard !objects.contains(where: loggedOut) else { throw SourceError.notConfigured }
    func findViewer(_ value: Any) -> [String: Any]? {
        if let array = value as? [Any] {
            if array.first as? String == "PolarisViewer", array.count > 2 {
                return (array[2] as? [String: Any])?["data"] as? [String: Any]
            }
            return array.lazy.compactMap(findViewer).first
        }
        return (value as? [String: Any])?.values.lazy.compactMap(findViewer).first
    }
    guard let raw = objects.lazy.compactMap(findViewer).first else { throw SourceError.invalidResponse }
    let data = try JSONSerialization.data(withJSONObject: raw)
    let viewer = try JSONDecoder().decode(InstagramDirectViewer.self, from: data)
    guard let id = UInt64(viewer.pk), id > 0,
          viewer.username.range(of: #"^[A-Za-z0-9._]+$"#, options: .regularExpression) != nil else { throw SourceError.invalidResponse }
    guard viewer.pk == accountID else { throw SourceError.notConfigured }
    return viewer
}

/// `instagramHomepageTray` on the concurrent pool: it scans the whole homepage (about 360 ms on the simulator),
/// which blocked scrolling when it ran on the main actor during a refresh.
@concurrent
func instagramHomepageTrayConcurrently(html: String, accountID: String) async throws -> InstagramReelsTrayResponse {
    try instagramHomepageTray(html: html, accountID: accountID)
}

func instagramHomepageTray(html: String, accountID: String) throws -> InstagramReelsTrayResponse {
    _ = try instagramHomepageViewer(html: html, accountID: accountID)
    func findTray(_ value: Any) -> [String: Any]? {
        if let dictionary = value as? [String: Any] {
            if let tray = dictionary["xdt_api__v1__feed__reels_tray"] as? [String: Any] { return tray }
            return dictionary.values.lazy.compactMap(findTray).first
        }
        return (value as? [Any])?.lazy.compactMap(findTray).first
    }
    guard let raw = instagramPageObjects(html: html).lazy.compactMap(findTray).first else { throw SourceError.invalidResponse }
    let data = try JSONSerialization.data(withJSONObject: raw)
    let tray = try JSONDecoder().decode(InstagramReelsTrayResponse.self, from: data)
    guard tray.tray.allSatisfy({ item in
        UInt64(item.id).map { $0 > 0 } == true && item.user.pk > 0 &&
            item.user.username?.range(of: #"^[A-Za-z0-9._]+$"#, options: .regularExpression) != nil
    }) else { throw SourceError.invalidResponse }
    return tray
}
