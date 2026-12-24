#if !os(Linux)
import Foundation
import GRDB
import XCTest
@testable import StradaMAMCore

final class CatalogConcurrencyTests: XCTestCase {
    /// Opening a folder must not wait for a removal or scan that is still writing.
    func testReadsFinishWhileAWriteIsStillOpen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = try Catalog(path: folder.appendingPathComponent("test.sqlite").path)

        let writing = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let wrote = expectation(description: "write finished"), read = expectation(description: "read finished")
        DispatchQueue.global().async {
            try? catalog.db.write { db in
                try db.execute(sql: "CREATE TABLE held(id INTEGER)")
                writing.signal()
                release.wait()
            }
            wrote.fulfill()
        }
        XCTAssertEqual(writing.wait(timeout: .now() + 5), .success)
        DispatchQueue.global().async {
            if (try? catalog.assetIDsWithTranscript()) != nil { read.fulfill() }
        }
        wait(for: [read], timeout: 5)
        release.signal()
        wait(for: [wrote], timeout: 5)
    }
}
#endif
