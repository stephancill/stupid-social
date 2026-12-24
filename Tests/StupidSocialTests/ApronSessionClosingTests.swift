import Foundation
@testable import StupidSocialCore
import XCTest

/// Apron servers push nothing to an account with a connection open, so closing must reach every connection.
@MainActor
final class ApronSessionClosingTests: XCTestCase {
    /// A connection still opening as the app goes to the background must not finish opening afterwards.
    func testClosingCancelsAConnectionStillOpening() async throws {
        // Nothing listens there, so an attempt that isn't cancelled fails with a connection error instead.
        let serverURL = try XCTUnwrap(URL(string: "ws://127.0.0.1:9/"))
        let accounts = makeTestAccountStore()
        accounts.store.save(Account(id: Account.apronId(serverURL: serverURL), network: .apron, serverURL: serverURL))
        let service = ApronService(accountStore: accounts.store, keychainStore: accounts.keychain)
        XCTAssertNotNil(service.server(for: serverURL))

        let opening = Task { try await service.session(serverURL: serverURL) }
        await Task.yield()
        service.closeSessions()
        do {
            _ = try await opening.value
            XCTFail("the connection opened after closing")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }
}
