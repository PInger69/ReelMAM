import XCTest
@testable import StradaMAMCore

final class HostQuiesceTests: XCTestCase {
    override func tearDown() { HostQuiesce.resumeForTesting() }

    /// Quitting waits for a read in flight, then refuses new reads.
    func testQuitWaitsForReadsInFlightThenRefusesNewOnes() throws {
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? HostQuiesce.during {
                started.signal()
                Thread.sleep(forTimeInterval: 0.3)
            }
            finished.signal()
        }
        started.wait()
        XCTAssertEqual(HostQuiesce.running, 1)
        let began = Date()
        XCTAssertTrue(HostQuiesce.stop(waitingUpTo: 5))
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 0.1)
        XCTAssertEqual(finished.wait(timeout: .now()), .success)
        XCTAssertThrowsError(try HostQuiesce.during { }) { XCTAssertTrue($0 is HostQuiesce.Stopping) }
        XCTAssertThrowsError(try HostQuiesce.begin())
        XCTAssertEqual(HostQuiesce.running, 0)
    }

    /// A read that never returns does not hold the quit forever.
    func testQuitGivesUpOnAReadThatNeverReturns() throws {
        try HostQuiesce.begin()
        XCTAssertFalse(HostQuiesce.stop(waitingUpTo: 0.2))
        HostQuiesce.end()
        XCTAssertEqual(HostQuiesce.running, 0)
    }
}
