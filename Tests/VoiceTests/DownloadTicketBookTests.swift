import XCTest
@testable import Voice

final class DownloadTicketBookTests: XCTestCase {

    func testCancelledDownloadCannotRetireAReDownloadsTicket() {
        var book = DownloadTicketBook()
        let first = book.issue(for: .cohereTranscribe2)
        book.revoke(for: .cohereTranscribe2)          // delete() cancels
        let second = book.issue(for: .cohereTranscribe2)  // user re-downloads

        // The first task's late catch/cleanup must be ignored...
        XCTAssertFalse(book.isCurrent(first, for: .cohereTranscribe2))
        XCTAssertFalse(book.retire(first, for: .cohereTranscribe2))
        // ...and must not have disturbed the re-download.
        XCTAssertTrue(book.isCurrent(second, for: .cohereTranscribe2))
        XCTAssertTrue(book.retire(second, for: .cohereTranscribe2))
    }

    func testTicketsAreScopedPerModel() {
        var book = DownloadTicketBook()
        let base = book.issue(for: .cohereTranscribe2)
        book.revoke(for: .cohereTranscribe2Nano)
        XCTAssertTrue(book.isCurrent(base, for: .cohereTranscribe2))
    }

    func testRetireIsOneShot() {
        var book = DownloadTicketBook()
        let id = book.issue(for: .cohereTranscribe2)
        XCTAssertTrue(book.retire(id, for: .cohereTranscribe2))
        XCTAssertFalse(book.retire(id, for: .cohereTranscribe2))
    }
}
