#if os(macOS)
import CryptoKit
import Foundation
import Testing
import StradaMAMCore
@testable import StradaMAMMedia

@Suite struct VerifiedCameraCopyTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var target: URL { folder.appendingPathComponent("test.MOV") }
    var partial: URL { target.appendingPathExtension("ingest-partial") }
    let block = VerifiedCameraCopy.chunkSize

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    @Test func interruptedReadResumesAcrossAShortChunkBoundary() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = Data(repeating: 0x31, count: block) + Data(repeating: 0x56, count: block + 123)
        let total = Int64(source.count)
        let legacy = target.appendingPathExtension("partial")
        try Data([1, 2, 3]).write(to: legacy)
        var requests: [Int64] = []
        await #expect(throws: CameraCopyError.self) {
            _ = try await VerifiedCameraCopy.copy(to: target.path, size: total) { offset, length in
                #expect(length <= block)
                if offset > 0 { return Data() }
                return Data(source.prefix(length - 17))
            } progress: { _ in }
        }
        #expect(try Data(contentsOf: partial) == source.prefix(block - 17))
        #expect(!FileManager.default.fileExists(atPath: target.path))
        var work: [Int64] = []
        let hash = try await VerifiedCameraCopy.copy(to: target.path, size: total) { offset, length in
            requests.append(offset)
            #expect(length <= block)
            return source.subdata(in: Int(offset)..<(Int(offset) + length))
        } progress: { work.append($0) }
        #expect(hash == SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined())
        #expect(requests == [0, Int64(block), Int64(2 * block)])
        #expect(work.contains(total) && work.last == 2 * total)
        #expect(try Data(contentsOf: target) == source)
        #expect(try Data(contentsOf: legacy) == Data([1, 2, 3]))
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    @MainActor @Test func aTimeoutBlocksFurtherReadsUntilAnAnswerOrDisconnect() async throws {
        let gate = CameraReadGate(timeout: .milliseconds(25))
        var late: (@Sendable (Data?, Error?) -> Void)?
        await #expect(throws: CameraCopyError.self) {
            _ = try await gate.read(at: 42) { late = $0 }
        }
        let oldReply = try #require(late)
        await #expect(throws: CameraCopyError.self) {
            _ = try await gate.read(at: 42) { _ in Issue.record("A second request was submitted on a stalled session.") }
        }
        gate.close(CameraCopyError("Disconnected"))
        let data = try await gate.read(at: 0) { reply in
            oldReply(Data([0]), nil)
            reply(Data([1]), nil)
        }
        #expect(data == Data([1]))
    }

    @MainActor @Test func aDisconnectDuringAReadReleasesItsWaiter() async {
        let gate = CameraReadGate()
        await #expect(throws: CameraCopyError.self) {
            _ = try await gate.read(at: 0) { _ in gate.close(CameraCopyError("Disconnected")) }
        }
    }

    @Test func mismatchingPrefixIsPreserved() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = Data([9, 9])
        try old.write(to: partial)
        await #expect(throws: CameraCopyError.self) {
            _ = try await VerifiedCameraCopy.copy(to: target.path, size: 4, read: { _, _ in Data([1, 2, 3, 4]) }, progress: { _ in })
        }
        #expect(try Data(contentsOf: partial) == old)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func readbackDetectsDiskChanges() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = Data([1, 2, 3, 4])
        await #expect(throws: CameraCopyError.self) {
            _ = try await VerifiedCameraCopy.copy(to: target.path, size: 4, read: { _, _ in data }) { work in
                if work == 4 {
                    let h = try! FileHandle(forWritingTo: partial)
                    try! h.write(contentsOf: [0xff])
                    try! h.close()
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try Data(contentsOf: partial) == Data([255, 2, 3, 4]))
    }

    @Test func aFileThatAppearsDuringCopyWinsTheFinalName() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = Data([5, 5])
        await #expect(throws: CameraCopyError.self) {
            _ = try await VerifiedCameraCopy.copy(to: target.path, size: 2, read: { _, _ in
                try other.write(to: target)
                return Data([1, 2])
            }, progress: { _ in })
        }
        #expect(try Data(contentsOf: target) == other)
        #expect(try Data(contentsOf: partial) == Data([1, 2]))
    }

    @Test func existingSameSizeMovieRequiresMatchingContents() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = Data([3, 1, 4])
        try original.write(to: target)
        await #expect(throws: CameraCopyError.self) {
            _ = try await VerifiedCameraCopy.copy(to: target.path, size: 3, read: { _, _ in Data([9, 8, 7]) }, progress: { _ in })
        }
        _ = try await VerifiedCameraCopy.copy(to: target.path, size: 3, read: { _, _ in original }, progress: { _ in })
        #expect(try Data(contentsOf: target) == original)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    @Test func onlyACompletedVerifiedDeviceCopyIsRemembered() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let phone = TransferSource(id: "camera:test", name: "Test", kind: .device)
        let clip = [(name: "one.mov", size: Int64(4), date: Optional(Date()))]
        let url = folder.appendingPathComponent("history.json")
        let history = CopyHistory(url: url)
        func scan(_ history: CopyHistory) -> [TransferItem] {
            TransferPlanner.deviceItems(phone, files: clip, destination: folder.path, history: history)
        }
        let items = scan(history)
        let runner = TransferRunner(items: items, history: history, worker: nil, verifiedFetch: { item, path, report in
            try await VerifiedCameraCopy.copy(to: path, size: item.size, read: { _, _ in Data([2, 4, 6, 8]) }, progress: report)
        }, onProgress: { _ in })
        let result = await runner.run()
        #expect(result.done == 1 && result.workDone == 8)
        let reopened = CopyHistory(url: url)
        let path = try #require(items[0].destinationPath)
        #expect(scan(reopened)[0].history == .atDestination(path))
        #expect(scan(CopyHistory(url: nil))[0].history == .new)
        #expect(scan(reopened)[0].reusableDestinationBytes == 4)
        let cached = scan(reopened)
        try Data([0, 0, 0, 0]).write(to: URL(fileURLWithPath: path), options: .atomic)
        #expect(scan(reopened)[0].history == .new)
        let changed = await TransferRunner(items: cached, history: reopened, worker: nil, verifiedFetch: { item, path, report in
            try await VerifiedCameraCopy.copy(to: path, size: item.size, read: { _, _ in Data([2, 4, 6, 8]) }, progress: report)
        }, onProgress: { _ in }).run()
        #expect(changed.failed == 1 && changed.checkedPaths.isEmpty)
        try FileManager.default.removeItem(atPath: path)
        try Data([2, 4]).write(to: URL(fileURLWithPath: path + ".ingest-partial"))
        #expect(scan(reopened)[0].reusableDestinationBytes == 2)
    }
}
#endif
