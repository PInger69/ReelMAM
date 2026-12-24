#if os(macOS)
import Foundation
import GRDB
import Testing
import StradaMAMCore
import StradaMAMMedia
@testable import StradaMAMRemote

@Suite struct ProjectScanRecoveryTests {
    @Test func reopensCheckpointsWithoutRewalkingOrDuplicatingCompletedClips() async throws {
        let f = try ProjectSourceFolderTests.Fixture()
        defer { f.cleanup() }
        let folder = try f.folder("Camera"), untouched = try f.folder("Next card")
        try f.registry.addFolder(folder, to: f.project.id)
        try f.registry.addFolder(untouched, to: f.project.id)
        let source = try #require(f.registry.sources(f.project.id).first { $0.path == folder.path })
        let catalog = try f.registry.catalog(f.project.id)
        let prior = try catalog.save(Asset(sourcePath: folder.appendingPathComponent("Done.mov").path))
        // This new file arrived after discovery. Only a fresh manual scan should pick it up.
        try Data().write(to: folder.appendingPathComponent("Later.braw"))
        let pending = folder.appendingPathComponent("Pending.braw")
        try Data([0,1]).write(to: pending)
        let generated = folder.appendingPathComponent("Card/PROXIES/Generated.braw")
        try FileManager.default.createDirectory(at: generated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0,1]).write(to: generated)
        let store = try DatabaseQueue(path: f.registry.directory.appendingPathComponent("Projects.sqlite").path)
        try await store.write { db in
            try db.execute(sql: "UPDATE source SET status='Scanning',scanPhase='metadata',elapsed=10,listed=1,discovered=3 WHERE id=?", arguments: [source.id])
            try db.execute(sql: "INSERT INTO scanFile(sourceID,path) VALUES(?,?)", arguments: [source.id,pending.path])
            try db.execute(sql: "INSERT INTO scanFile(sourceID,path) VALUES(?,?)", arguments: [source.id,generated.path])
        }
        let host = try StudioProjects(directory: f.registry.directory, studio: f.studio)
        for _ in 0..<500 where try host.isScanning(f.project.id) { try await Task.sleep(for: .milliseconds(20)) }
        let final = try #require(host.sources(f.project.id).first { $0.id == source.id })
        #expect(final.status == "Complete" && final.discovered == 2 && final.listed == 2 && final.elapsed >= 10)
        #expect(try host.sources(f.project.id).first { $0.path == untouched.path }?.status == "Ready to scan")
        let clips = try catalog.allAssets()
        #expect(clips.count == 2 && clips.contains(where: { $0.id == prior.id }) && clips.contains(where: { $0.sourcePath == pending.path }))
        #expect(try await store.read { try Int.fetchOne($0,sql:"SELECT COUNT(*) FROM scanFile") } == 0)
    }

    @Test func newFootageIsScannedAloneAndItsProxyQueuedStraightAway() async throws {
        let f = try ProjectSourceFolderTests.Fixture()
        defer { f.cleanup() }
        let folder = try f.folder("Camera"), proxies = try f.folder("Proxies out")
        try f.registry.addFolder(folder, to: f.project.id)
        try f.registry.setPreviewRoot(proxies, project: f.project.id)
        let source = try #require(f.registry.sources(f.project.id).first { $0.path == folder.path })
        func wait() async throws {
            for _ in 0..<500 where try f.registry.isScanning(f.project.id) { try await Task.sleep(for: .milliseconds(20)) }
        }
        let old = folder.appendingPathComponent("Old.braw"), arrived = folder.appendingPathComponent("New.braw")
        let other = folder.appendingPathComponent("Other.braw")
        try Data([0,1]).write(to: old)
        try f.registry.startScan(project: f.project.id, sourceID: source.id)
        try await wait()
        let catalog = try f.registry.catalog(f.project.id)
        #expect(try catalog.allAssets().map(\.fileName) == ["Old.braw"])
        for file in [arrived, other] { try Data([0,1]).write(to: file) }
        try f.registry.startScan(project: f.project.id, sourceID: source.id, newFiles: [arrived.path])
        try await wait()
        // The file that was not named waits for a full scan, and the clip already there is not read again.
        #expect(try Set(catalog.allAssets().map(\.fileName)) == ["Old.braw", "New.braw"])
        let after = try #require(f.registry.sources(f.project.id).first { $0.id == source.id })
        #expect(after.status == "Complete" && after.discovered == 2 && after.listed == 2)
        try f.registry.startScan(project: f.project.id, sourceID: source.id)
        try await wait()
        #expect(try catalog.allAssets().count == 3)

        guard let tools = FFmpegTools.locate() else { return }
        // A folder being removed holds the proxy queue, so nothing renders here.
        let held = try f.folder("Held")
        try f.registry.addFolder(held, to: f.project.id)
        let store = try DatabaseQueue(path: f.registry.directory.appendingPathComponent("Projects.sqlite").path)
        try await store.write { try $0.execute(sql: "UPDATE source SET status='Removing' WHERE path=?", arguments: [held.path]) }
        let settled = folder.appendingPathComponent("Settled.mov"), copying = folder.appendingPathComponent("Copying.mov")
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(fileURLWithPath: tools.ffmpeg)
        ffmpeg.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=1", "-pix_fmt", "yuv420p", settled.path]
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        try FileManager.default.copyItem(at: settled, to: copying)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: settled.path)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: copying.path)
        try f.registry.startScan(project: f.project.id, sourceID: source.id, newFiles: [settled.path, copying.path])
        try await wait()
        #expect(try catalog.allAssets().count == 5)
        let queued = try await store.read { try String.fetchAll($0, sql: "SELECT name FROM previewJob WHERE state='queued'") }
        #expect(queued == ["Settled.mov"])
    }

    @Test func legacyInterruptedScanWaitsForItsMountAndCanBeRemoved() async throws {
        let f = try ProjectSourceFolderTests.Fixture()
        defer { f.cleanup() }
        let folder = try f.folder("Network")
        try f.registry.addFolder(folder, to: f.project.id)
        let source = try #require(f.registry.sources(f.project.id).first)
        let store = try DatabaseQueue(path: f.registry.directory.appendingPathComponent("Projects.sqlite").path)
        try await store.write { try $0.execute(sql:"UPDATE source SET status='Interrupted · click Scan to retry',listed=3,elapsed=21 WHERE id=?",arguments:[source.id]) }
        try FileManager.default.moveItem(at: folder,to: f.root.appendingPathComponent("Unmounted"))
        let host = try StudioProjects(directory: f.registry.directory, studio: f.studio)
        for _ in 0..<200 where try host.isScanning(f.project.id) { try await Task.sleep(for: .milliseconds(20)) }
        let waiting = try #require(host.sources(f.project.id).first)
        #expect(waiting.status.contains("Waiting for source") && waiting.listed == 3 && waiting.elapsed >= 21)
        _ = try host.removeFolder(source.id, from: f.project.id)
        let reopened = try StudioProjects(directory: f.registry.directory, studio: f.studio)
        #expect(try reopened.sources(f.project.id).isEmpty)
    }
}
#endif
