#if os(macOS)
import CryptoKit
import Foundation
import GRDB
import Testing
import StradaMAMCore
@testable import StradaMAMRemote

@Suite struct ProjectSourceFolderTests {
    struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let studio: Catalog
        let registry: StudioProjects
        let project: StudioProject
        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            studio = try Catalog.inMemory()
            registry = try StudioProjects(directory: root.appendingPathComponent("Registry"), studio: studio)
            project = try registry.create(name: "Folder QA", customer: "")
        }
        func folder(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func batchKeepsValidFoldersAndReportsDuplicatesAndMissingPaths() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let a = try f.folder("Camera A"), b = try f.folder("Camera B")
        let alias = f.root.appendingPathComponent("Alias A")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        let result = try f.registry.addFolders([a,b,a,f.root.appendingPathComponent("Missing"),alias], to: f.project.id)
        #expect(result.map(\.status) == ["added","added","existing","failed","existing"])
        #expect(Set(try f.registry.sources(f.project.id).map(\.path)) == Set([a.path,b.path]))
        let reopened = try StudioProjects(directory: f.root.appendingPathComponent("Registry"), studio: f.studio)
        #expect(try reopened.sources(f.project.id).count == 2)
    }

    @Test func removalDropsExclusiveClipsAndRetainsMediaAndOtherProjectMembership() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let a = try f.folder("Camera"), movie = a.appendingPathComponent("original.mov")
        try Data([1,2,3,4]).write(to: movie)
        try f.registry.addFolder(a, to: f.project.id)
        let source = try #require(f.registry.sources(f.project.id).first)
        let catalog = try f.registry.catalog(f.project.id)
        let asset = try catalog.save(Asset(sourcePath: movie.path))
        let other = try f.registry.create(name: "Other", customer: "")
        try f.registry.addFolder(a, to: other.id)
        let otherCatalog = try f.registry.catalog(other.id)
        _ = try otherCatalog.save(asset)
        let nested = try f.folder("Camera/Second")
        try f.registry.addFolder(nested, to: f.project.id)
        let keep = try catalog.save(Asset(sourcePath: nested.appendingPathComponent("original.mov").path))
        let neighbor = try catalog.save(Asset(sourcePath: f.root.appendingPathComponent("Camera B/original.mov").path))
        let independent = try catalog.save(Asset(sourcePath: "sam-workstation://TEST/Camera/original.mov"))
        #expect(throws: ProjectError.self) { try f.registry.removeFolder(source.id, from: other.id) }
        #expect(try f.registry.sources(f.project.id).count == 2)
        #expect(try f.registry.removeFolder(source.id, from: f.project.id) == 1)
        #expect(try f.registry.sources(f.project.id).map(\.path) == [nested.path])
        #expect(try Data(contentsOf: movie) == Data([1,2,3,4]))
        #expect(try Set(catalog.allAssets().map(\.id)) == Set([keep.id, neighbor.id, independent.id]))
        #expect(try otherCatalog.asset(id: asset.id) != nil)
        let hits = try catalog.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM searchIndex WHERE assetID=?", arguments:[asset.id]) }
        #expect(hits == 0)
    }

    @Test func restartingFinishesAnInterruptedRemovalWhileItsVolumeIsOffline() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let folder = try f.folder("Old_%")
        try f.registry.addFolder(folder, to: f.project.id)
        let source = try #require(f.registry.sources(f.project.id).first)
        let catalog = try f.registry.catalog(f.project.id)
        let asset = try catalog.save(Asset(sourcePath: folder.appendingPathComponent("scene.mov").path))
        let unrelated = try catalog.save(Asset(sourcePath: f.root.appendingPathComponent("Old_AB/scene.mov").path))
        try FileManager.default.removeItem(at: folder)
        #expect(try catalog.asset(id: asset.id) != nil)
        let registry = try DatabaseQueue(path: f.root.appendingPathComponent("Registry/Projects.sqlite").path)
        try registry.write { db in
            try db.execute(sql: "UPDATE source SET status='Removing' WHERE id=?", arguments: [source.id])
            try db.execute(sql: "INSERT INTO previewJob(projectID,assetID,revision,root,state) VALUES(?,?,'r','/test','queued')", arguments:[f.project.id,asset.id])
        }
        let reopened = try StudioProjects(directory: f.root.appendingPathComponent("Registry"), studio: f.studio)
        #expect(try reopened.sources(f.project.id).isEmpty)
        #expect(try reopened.catalog(f.project.id).allAssets().map(\.id) == [unrelated.id])
        #expect(try reopened.previews.status(f.project.id).queued == 0)
    }

    @Test func activeScanningSourceCannotBeRemoved() throws {
        let f = try Fixture(); defer { f.cleanup() }
        try f.registry.addFolder(try f.folder("Scanning"), to: f.project.id)
        let source = try #require(f.registry.sources(f.project.id).first)
        let db = try DatabaseQueue(path: f.root.appendingPathComponent("Registry/Projects.sqlite").path)
        try db.write { try $0.execute(sql: "UPDATE source SET status='Scanning' WHERE id=?", arguments: [source.id]) }
        #expect(throws: ProjectError.self) { try f.registry.removeFolder(source.id, from: f.project.id) }
        #expect(try f.registry.sources(f.project.id).count == 1)
    }

    @Test func ownerPickerAcceptsManyAndMembersCannotAddOrRemoveSources() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let a = try f.folder("A"), b = try f.folder("B")
        let grants = try GrantStore(), owner = try grants.invite(name: "Owner")
        let member = try grants.invite(name: "Member", projectID: f.project.id, projectRole: .editor)
        let audit = try AuditLog(path: f.root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: f.studio, grants: grants, proxyRoots: [f.root.path], delivery: .off, audit: audit)
        api.projects = f.registry
        api.projectOwner = ProjectAdministration(grants: grants, choose: nil, inviteHost: nil, chooseMany: { [a,b] in [a,b] })
        func post(_ endpoint: String, token: String, query: [String:String] = [:]) -> HTTPResponse {
            api.handle(HTTPRequest(method: "POST", path: "/v1/projects/"+f.project.id+"/"+endpoint, query: query,
                                   headers: ["authorization":"Bearer "+token,"x-stradaxr":"1"]), peer: "test")
        }
        #expect(post("folder", token: member.token).status == 403)
        #expect(try f.registry.sources(f.project.id).isEmpty)
        let response = post("folder", token: owner.token)
        #expect(response.status == 200)
        #expect(try f.registry.sources(f.project.id).count == 2)
        let source = try #require(f.registry.sources(f.project.id).first)
        #expect(post("remove-folder", token: member.token, query: ["source":source.id]).status == 403)
        #expect(try f.registry.sources(f.project.id).count == 2)
        api.projectOwner = ProjectAdministration(grants: grants, choose: nil, inviteHost: nil, chooseMany: { nil })
        #expect(post("folder", token: owner.token).status == 200)
        #expect(try f.registry.sources(f.project.id).count == 2)
    }
}
#endif
