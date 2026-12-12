import XCTest
@testable import Voice

final class TakeQuitGateTests: XCTestCase {
    func testWaitsWhileTakeInFlight() {
        XCTAssertTrue(TakeQuitGate.shouldKeepWaiting(takeInFlight: true, elapsed: 1))
    }

    func testStopsWaitingWhenIdle() {
        XCTAssertFalse(TakeQuitGate.shouldKeepWaiting(takeInFlight: false, elapsed: 0))
    }

    func testGivesUpAfterTimeout() {
        XCTAssertFalse(TakeQuitGate.shouldKeepWaiting(takeInFlight: true, elapsed: TakeQuitGate.timeout))
    }
}

final class TakeQuitGateCapTests: XCTestCase {
    func testCapOutlastsTheLongestCohereDecode() {
        XCTAssertGreaterThan(TakeQuitGate.timeout, CohereWorker.transcribeTimeoutSeconds)
        XCTAssertTrue(TakeQuitGate.shouldKeepWaiting(takeInFlight: true, elapsed: CohereWorker.transcribeTimeoutSeconds))
    }
}

final class TakeActivityTests: XCTestCase {
    func testCountsEachTakeUntilItEnds() {
        let activity = TakeActivity()
        XCTAssertFalse(activity.isBusy)
        let first = activity.begin()
        let second = activity.begin()
        XCTAssertTrue(activity.isBusy)
        first()
        XCTAssertTrue(activity.isBusy)
        second()
        XCTAssertFalse(activity.isBusy)
    }

    func testEndingTwiceCannotHideAnotherTake() {
        let activity = TakeActivity()
        let first = activity.begin()
        let second = activity.begin()
        first()
        first()
        XCTAssertTrue(activity.isBusy, "a doubled completion must not end someone else's take")
        second()
        XCTAssertFalse(activity.isBusy)
    }

    func testPipelineReleasesATakeThatFailsAtOnce() {
        let pipeline = TranscriptionPipeline()
        let done = expectation(description: "completion")
        // No engine selector: the pipeline fails the take at once.
        pipeline.transcribeAndLog(audioURL: URL(fileURLWithPath: "/dev/null")) { result in
            XCTAssertEqual(result, .failed)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertFalse(pipeline.takeActivity.isBusy)
    }
}
