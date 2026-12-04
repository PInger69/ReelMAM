#if os(macOS)
import Foundation
import GRDB
import Testing
import StradaMAMCore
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
