import Foundation
@testable import StupidSocialCore
import XCTest

final class InstagramStoryViewersDecodingTests: XCTestCase {
    private func decode(_ json: String) throws -> InstagramStoryViewersResponse {
        try JSONDecoder().decode(InstagramStoryViewersResponse.self, from: Data(json.utf8))
    }

    func testReadsNumericAndStringPks() throws {
        let response = try decode(#"""
        {"viewers": [
            {"user": {"pk": 123, "username": "a"}, "has_liked": true},
            {"user": {"pk": "456", "username": "b", "full_name": "B"}, "has_liked": false},
            {"user": {"id": "789", "username": "c"}}
        ], "next_max_id": null, "total_viewer_count": 3, "status": "ok"}
        """#)
        XCTAssertEqual(response.viewers?.map(\.user.pk), ["123", "456", "789"])
        XCTAssertEqual(response.viewers?.first?.hasLiked, true)
        XCTAssertNil(response.nextMaxID)
        XCTAssertEqual(response.totalViewerCount, 3)
    }

    func testSkipsAViewerItCannotRead() throws {
        let response = try decode(#"""
        {"viewers": [{"user": {"username": "no_id"}}, {"user": {"pk": "1", "username": "ok"}}], "next_max_id": 42}
        """#)
        XCTAssertEqual(response.viewers?.map(\.user.username), ["ok"])
        XCTAssertEqual(response.nextMaxID, "42")
    }
}
