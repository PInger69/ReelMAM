#if os(macOS)
import CryptoKit
import Foundation
import Testing
import StradaMAMCore
@testable import StradaMAMRemote

/// Remove from S.A.M., Lock, Show in Finder and Export to… on a project's clip selection.
@Suite struct ClipRemovalTests {
    /// A 1×1 PNG: an image catalogues without FFmpeg.
    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

    @Test func catalogueRemovalSkipsLockedClipsAndRemembersPaths() throws {
        let catalog = try Catalog.inMemory()
        let kept = try catalog.save(Asset(sourcePath: "/Volumes/SAM/A/kept.mov", width: 1920, height: 1080, durationFrames: 24))
        let gone = try catalog.save(Asset(sourcePath: "/Volumes/SAM/A/gone.mov", width: 1920, height: 1080, durationFrames: 24))
        #expect(try catalog.setLocked([kept.id], locked: true, by: "Ivan") == 1)
        #expect(try catalog.setLocked([kept.id], locked: true, by: "Ivan") == 0)
        #expect(try catalog.lockedAssetIDs([kept.id, gone.id]) == [kept.id])
        let removal = try catalog.removeClips([kept.id, gone.id], by: "Ivan")
        #expect(removal.removed == [gone.id] && removal.locked == [kept.id])
        #expect(try catalog.asset(id: gone.id) == nil && catalog.asset(id: kept.id) != nil)
        #expect(try catalog.removedSourcePaths() == ["/Volumes/SAM/A/gone.mov"])
        #expect(try catalog.restoreRemovedSources(under: "/Volumes/SAM/B") == 0)
        #expect(try catalog.restoreRemovedSources(under: "/Volumes/SAM/A") == 1)
        #expect(try catalog.removedSourcePaths().isEmpty)
        #expect(try catalog.setLocked([kept.id], locked: false, by: "Ivan") == 1)
        #expect(try catalog.removeClips([kept.id], by: "Ivan").removed == [kept.id])
    }

    @Test func automaticBackupsKeepOnlyTheNewestForTheirProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: root) }
        let backups = root.appendingPathComponent("Backups")
        let fm = FileManager.default
        func make(_ name: String, project: String, age: Double) throws {
            let folder = backups.appendingPathComponent(name)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(#"{"project":{"id":"\#(project)"}}"#.utf8).write(to: folder.appendingPathComponent("Project.json"))
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: folder.path)
        }
        for index in 0..<6 { try make("SAM-Project-A\(index)", project: "A", age: Double(index) * 60) }
        try make("SAM-Project-B0", project: "B", age: 9_999)
        try make("Other-A", project: "A", age: 9_999)
        let registry = try StudioProjects(directory: root.appendingPathComponent("Registry"), studio: Catalog.inMemory())
        registry.pruneBackups(of: "A", in: backups, keeping: 3)
        let left = Set(try fm.contentsOfDirectory(atPath: backups.path))
        #expect(left == ["SAM-Project-A0", "SAM-Project-A1", "SAM-Project-A2", "SAM-Project-B0", "Other-A"])
    }

    @Test func aQuitMidBackupLeavesNoLocalCopyForGood() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(newID())
        defer { try? fm.removeItem(at: folder) }
        // A process that has ended owns the first copy; this running one owns the second.
        let ended = Process()
        ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try ended.run(); ended.waitUntilExit()
        let abandoned = "sam-project-backup-\(ended.processIdentifier)-A"
        let active = "sam-project-backup-\(ProcessInfo.processInfo.processIdentifier)-B"
        let unrelated = ["sam-project-backup-notes", "sam-original-1", newID()]
        for name in [abandoned, active] + unrelated {
            try fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        StudioProjects.clearBackupLeftovers(in: folder)
        #expect(Set(try fm.contentsOfDirectory(atPath: folder.path)) == Set([active] + unrelated))
    }

    @Test func ownerRoutesRemoveLockRevealAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = root.appendingPathComponent("Originals")
        try FileManager.default.createDirectory(at: originals.appendingPathComponent("Day 1"), withIntermediateDirectories: true)
        for name in ["Day 1/One.png", "Day 1/Two.png", "Three.png"] { try Self.png.write(to: originals.appendingPathComponent(name)) }
        let registry = try StudioProjects(directory: root.appendingPathComponent("Registry"), studio: Catalog.inMemory())
        let project = try registry.create(name: "Removal", customer: "")
        try registry.addFolder(originals, to: project.id)
        let source = try #require(registry.sources(project.id).first)
        let catalog = try registry.catalog(project.id)
        func scan() async throws -> Set<String> {
            try registry.startScan(project: project.id, sourceID: source.id)
            for _ in 0..<400 where try registry.isScanning(project.id) { try await Task.sleep(nanoseconds: 25_000_000) }
            return Set(try catalog.allAssets().map(\.fileName))
        }
        #expect(try await scan() == ["One.png", "Two.png", "Three.png"])
        let byName = Dictionary(uniqueKeysWithValues: try catalog.allAssets().map { ($0.fileName, $0) })
        let one = try #require(byName["One.png"]), two = try #require(byName["Two.png"]), three = try #require(byName["Three.png"])

        let grants = try GrantStore(), owner = try grants.invite(name: "Owner")
        let editor = try grants.invite(name: "Editor", projectID: project.id, projectRole: .editor)
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: try Catalog.inMemory(), grants: grants, proxyRoots: [], delivery: .off, audit: audit)
        api.projects = registry
        api.projectOwner = ProjectAdministration(grants: grants, choose: nil, inviteHost: nil)
        func call(_ token: String, _ action: String, _ query: [String: String], method: String = "POST") -> HTTPResponse {
            api.handle(HTTPRequest(method: method, path: "/v1/projects/" + project.id + "/" + action, query: query,
                                   headers: ["authorization": "Bearer " + token, "x-stradaxr": "1"]), peer: "qa")
        }
        func body(_ response: HTTPResponse) throws -> [String: Any] {
            guard case .data(let data) = response.body else { return [:] }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        }

        // Only the project's owner acts on clips.
        #expect(call(editor.token, "lock-clips", ["ids": one.id, "locked": "1"]).status == 403)
        #expect(call(owner.token, "lock-clips", ["ids": one.id, "locked": "maybe"]).status == 400)
        #expect(try body(call(owner.token, "lock-clips", ["ids": one.id, "locked": "1"]))["changed"] as? Int == 1)
        let scoped = RemoteAPI(catalog: catalog, grants: grants, proxyRoots: [], delivery: .off, audit: audit)
        #expect(try scoped.summaries(for: [one, two]).map(\.locked) == [true, nil])

        // Show in Finder gets the host paths of the picked clips; a clip without a proxy has none.
        let paths = try body(call(owner.token, "clip-paths", ["ids": [one.id, two.id].joined(separator: ","), "kind": "source"]))
        #expect(Set(paths["paths"] as? [String] ?? []) == [one.sourcePath, two.sourcePath])
        #expect((try body(call(owner.token, "clip-paths", ["ids": one.id, "kind": "proxy"]))["paths"] as? [String])?.isEmpty == true)
        #expect(call(owner.token, "clip-paths", ["all": "1", "kind": "source"]).status == 400)

        // Export to… downloads the original itself.
        let download = call(owner.token, "source-file", ["asset": two.id], method: "GET")
        #expect(download.status == 200)
        #expect(download.header("Content-Disposition")?.hasPrefix("attachment") == true)
        #expect(call(editor.token, "source-file", ["asset": two.id], method: "GET").status == 403)
        #expect(call(owner.token, "source-file", ["asset": newID()], method: "GET").status == 404)

        // Remove everything matching except Three: the locked clip stays, the files stay on disk.
        let removed = try body(call(owner.token, "remove-clips", ["all": "1", "exclude": three.id]))
        #expect(removed["removed"] as? Int == 1 && removed["locked"] as? Int == 1)
        #expect(FileManager.default.fileExists(atPath: two.sourcePath))
        let afterRemoval = try await scan()
        #expect(afterRemoval == ["One.png", "Three.png"])

        // Adding the folder again brings removed clips back on the next scan.
        let readd = call(owner.token, "folder", ["path": originals.path])
        #expect(readd.status == 200)
        #expect(try await scan() == ["One.png", "Two.png", "Three.png"])

        // Removing a sidebar folder takes its clips (the locked one stays) and later scans skip it.
        let day = try #require(catalog.bins().first { $0.folderPath == originals.appendingPathComponent("Day 1").path })
        #expect(call(editor.token, "remove-bin", ["bin": day.id]).status == 403)
        let folder = try body(call(owner.token, "remove-bin", ["bin": day.id]))
        #expect(folder["removed"] as? Int == 1 && folder["locked"] as? Int == 1 && folder["folder"] as? Int == 1)
        try Self.png.write(to: originals.appendingPathComponent("Day 1/Four.png"))
        #expect(try await scan() == ["One.png", "Three.png"])
        #expect(Catalog.isRemoved(originals.appendingPathComponent("Day 1/Four.png").path, in: try catalog.removedSourcePaths()))

        // A bin someone made goes; its clips stay.
        let made = Bin(name: "Selects")
        try catalog.save(made)
        try catalog.add(assetIDs: [three.id], toBin: made.id)
        #expect(try body(call(owner.token, "remove-bin", ["bin": made.id]))["folder"] as? Int == 0)
        #expect(try catalog.bins().contains { $0.id == made.id } == false)
        #expect(try catalog.asset(id: three.id) != nil)
        #expect(call(owner.token, "remove-bin", ["bin": newID()]).status == 404)

        // Removing a folder that was added to the project takes it off the project's sources and the sidebar.
        let extra = root.appendingPathComponent("Extra")
        try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
        try Self.png.write(to: extra.appendingPathComponent("Five.png"))
        try registry.addFolder(extra, to: project.id)
        let extraSource = try #require(registry.sources(project.id).first { $0.path == extra.path })
        try registry.startScan(project: project.id, sourceID: extraSource.id)
        for _ in 0..<400 where try registry.isScanning(project.id) { try await Task.sleep(nanoseconds: 25_000_000) }
        let extraBin = try #require(catalog.bins().first { $0.folderPath == extra.path })
        #expect(try body(call(owner.token, "remove-bin", ["bin": extraBin.id]))["removed"] as? Int == 1)
        #expect(try registry.sources(project.id).contains { $0.path == extra.path } == false)
        #expect(try catalog.bins().contains { $0.folderPath == extra.path } == false)

        // A source removed before sources were detached is detached on the next check.
        try registry.addFolder(extra, to: project.id)
        try catalog.rememberRemovedFolder(extra.path, by: "owner")
        #expect(try registry.detachRemovedSources(project.id) == 1)
        #expect(try registry.sources(project.id).contains { $0.path == extra.path } == false)
        #expect(try registry.sources(project.id).contains { $0.path == originals.path })
    }
}
#endif
