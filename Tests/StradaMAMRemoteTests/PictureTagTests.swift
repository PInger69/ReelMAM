#if os(macOS)
import AppKit
import Foundation
import GRDB
import StradaMAMAI
import StradaMAMCore
import Testing
@testable import StradaMAMRemote

@Suite struct PictureTagTests {
    private struct Delivery: ProxyDeliveryProvider {
        func state(for proxy: ProxyRecord, asset: Asset) -> ProxyDeliveryState { .ready(path: proxy.path) }
    }
    private enum Broken: Error { case model }

    /// Pictures are words here: "guitar,amp|SLATE 4" is two labels and one line of text.
    private static let look: PictureTagBackfill.Look = { data in
        let parts = String(decoding: data, as: UTF8.self).split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw PictureTagger.DamagedPicture() }
        var found = PictureTagger.Findings()
        found.labels = parts[0].split(separator: ",").map { (String($0), 0.9) }
        found.texts = parts[1].split(separator: ",").map { (String($0), 0.8) }
        return found
    }

    private func poster(_ picture: String, version: String, for asset: Asset, in catalog: Catalog) throws {
        try catalog.db.write { try $0.execute(sql: "INSERT OR REPLACE INTO clipPoster(assetID,revision,jpeg,version) VALUES (?,?,?,?)",
                                              arguments: [asset.id, "size:\(asset.fileSize)", Data(picture.utf8), version]) }
    }

    private func labels(_ catalog: Catalog, _ asset: Asset) throws -> [String] { try catalog.tags(forAsset: asset.id).map(\.label).sorted() }

    private func finish(_ worker: PictureTagBackfill, _ hub: RemoteHub) async throws {
        while try await worker.run(projects: hub.projects) {}
    }

    @Test func tagsStillsAndFramesKeepsPeoplesTagsAndRemembersCorrections() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let hub = try RemoteHub(directory: directory.path, catalog: Catalog.inMemory(), provider: Delivery())
        let project = try hub.projects.create(name: "Footage", customer: ""), other = try hub.projects.create(name: "Other", customer: "")
        let catalog = try hub.projects.catalog(project.id)

        let still = try catalog.save(Asset(sourcePath: "/offline/IMG_1.jpg", width: 100, height: 100))
        try poster("palm tree,beach|KITCHEN", version: "one", for: still, in: catalog)
        let damaged = try catalog.save(Asset(sourcePath: "/offline/IMG_2.jpg", width: 100, height: 100))
        try poster("not a picture", version: "one", for: damaged, in: catalog)
        // Two minutes, sampled every two seconds: a guitar for the first minute, a piano for the second.
        let clip = try catalog.save(Asset(sourcePath: "/offline/take.mov", width: 100, height: 100, durationFrames: 2880))
        let proxy = ProxyRecord(assetID: clip.id, path: "/offline/proxy.mov", preset: .remoteHEVC, status: .ready)
        try catalog.save(proxy)
        try await catalog.db.write { db in
            try db.execute(sql: "INSERT INTO visualGeneration(proxyID,revision,model,nextFrame,complete) VALUES (?,'r1','m',2880,1)", arguments: [proxy.id])
            for frame in stride(from: 0, to: 2880, by: 48) {
                try db.execute(sql: "INSERT INTO visualSample(proxyID,frame,vector,thumbnail) VALUES (?,?,?,?)",
                               arguments: [proxy.id, frame, Data([0]), Data((frame < 1440 ? "guitar|" : "piano|").utf8)])
            }
        }
        _ = try catalog.addReviewTag(assetID: clip.id, label: "Hero take", seconds: 3)

        let worker = PictureTagBackfill(look: Self.look)
        try await finish(worker, hub)
        #expect(try labels(catalog, still) == ["KITCHEN", "beach", "palm tree"])
        #expect(try labels(catalog, clip) == ["Hero take", "guitar", "piano"])
        let piano = try #require(try catalog.tags(forAsset: clip.id).first { $0.label == "piano" })
        #expect(piano.startSeconds >= 60 && piano.startSeconds < 72 && piano.endSeconds <= clip.durationSeconds && !piano.userEdited)
        #expect(try catalog.search("piano").map(\.assetID) == [clip.id])
        #expect(try catalog.search("palm").map(\.assetID) == [still.id])
        #expect(try catalog.search("kitchen").map(\.assetID) == [still.id])
        // Nothing is due, not even the damaged picture, until something changes.
        #expect(try catalog.pendingPictureTags(model: PictureTagger.model).isEmpty)

        let editor = try hub.grants.invite(name: "Editor", projectID: project.id, projectRole: .editor)
        let viewer = try hub.grants.invite(name: "Viewer", projectID: project.id, projectRole: .viewer)
        _ = try hub.grants.lockInitials(id: editor.grant.id, "ED"); _ = try hub.grants.lockInitials(id: viewer.grant.id, "VW")
        let api = RemoteAPI(catalog: try Catalog.inMemory(), grants: hub.grants, proxyRoots: [], delivery: .off, audit: hub.audit)
        api.projects = hub.projects
        func remove(_ label: String, kind: String = "label", from id: String, project: String, as token: String) -> Int {
            api.handle(HTTPRequest(method: "POST", path: "/v1/p/\(project)/assets/\(id)/tags", query: ["reject": label, "kind": kind],
                                   headers: ["authorization": "Bearer " + token, "x-stradaxr": "1"]), peer: "test").status
        }
        #expect(remove("beach", from: still.id, project: project.id, as: viewer.token) == 403)
        #expect(remove("beach", from: still.id, project: other.id, as: editor.token) == 403)
        #expect(remove("beach", kind: "slate", from: still.id, project: project.id, as: editor.token) == 400)
        #expect(remove("Hero take", from: clip.id, project: project.id, as: editor.token) == 200)
        #expect(try labels(catalog, clip).contains("Hero take"))
        #expect(remove("beach", from: still.id, project: project.id, as: editor.token) == 200)
        #expect(try catalog.search("beach").isEmpty)

        // A new picture is looked at again; the correction holds.
        try poster("beach,boat|", version: "two", for: still, in: catalog)
        try await finish(PictureTagBackfill(look: Self.look), hub)
        #expect(try labels(catalog, still) == ["boat"])
        #expect(try catalog.search("palm").isEmpty)
    }

    @Test func longClipsAreSampledSparselyAndSearchedOnce() throws {
        let catalog = try Catalog.inMemory()
        let clip = try catalog.save(Asset(sourcePath: "/offline/long.mov", width: 10, height: 10, durationFrames: 24 * 7200))
        let proxy = ProxyRecord(assetID: clip.id, path: "/offline/long-proxy.mov", preset: .remoteHEVC, status: .ready)
        try catalog.save(proxy)
        try catalog.db.write { db in
            try db.execute(sql: "INSERT INTO visualGeneration(proxyID,revision,model,nextFrame,complete) VALUES (?,'r','m',1,1)", arguments: [proxy.id])
            for frame in stride(from: 0, to: clip.durationFrames, by: 48) {
                try db.execute(sql: "INSERT INTO visualSample(proxyID,frame,vector,thumbnail) VALUES (?,?,X'00',X'00')", arguments: [proxy.id, frame])
            }
        }
        let plan = try catalog.pictureTagFrames(proxyID: proxy.id, asset: clip)
        #expect(plan.frames.count <= 240 && plan.frames.count > 200 && plan.interval >= 30)
        let work = try #require(try catalog.pendingPictureTags(model: "m").first)
        try catalog.savePictureTags((0..<50).map { SceneTag(assetID: clip.id, kind: .label, label: "crowd", confidence: 1,
                                                            startSeconds: Double($0) * 100, endSeconds: Double($0) * 100 + 30) }, for: work)
        #expect(try catalog.search("crowd").compactMap(\.timeSeconds) == [0])
        #expect(try catalog.tags(forAsset: clip.id).count == 50)
    }

    @Test func oneClipThatCannotBeSavedDoesNotHoldUpTheRest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let hub = try RemoteHub(directory: directory.path, catalog: Catalog.inMemory(), provider: Delivery())
        let catalog = try hub.projects.catalog(try hub.projects.create(name: "Footage", customer: "").id)
        var stills: [Asset] = []
        for number in 0..<9 {
            stills.append(try catalog.save(Asset(sourcePath: "/offline/IMG_\(number).jpg", width: 100, height: 100)))
            try poster("boat|", version: "one", for: stills[number], in: catalog)
        }
        let first = try #require(stills.map(\.id).min())
        try await catalog.db.write { try $0.execute(sql: """
            CREATE TRIGGER refuse BEFORE INSERT ON pictureTagScan WHEN NEW.assetID='\(first)'
            BEGIN SELECT RAISE(ABORT,'refused'); END
            """) }
        try await finish(PictureTagBackfill(look: Self.look), hub)
        #expect(try catalog.pendingPictureTags(model: PictureTagger.model).map(\.assetID) == [first])
        #expect(try catalog.search("boat").count == 8)
    }

    @Test func aModelFailureKeepsEarlierTagsAndTriesAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let hub = try RemoteHub(directory: directory.path, catalog: Catalog.inMemory(), provider: Delivery())
        let catalog = try hub.projects.catalog(try hub.projects.create(name: "Footage", customer: "").id)
        let still = try catalog.save(Asset(sourcePath: "/offline/IMG.jpg", width: 100, height: 100))
        try poster("boat|", version: "one", for: still, in: catalog)
        let partial = try catalog.save(Asset(sourcePath: "/offline/partial.mov"))
        try poster("boat|", version: "one", for: partial, in: catalog)
        try await finish(PictureTagBackfill(look: Self.look), hub)
        #expect(try labels(catalog, partial).isEmpty)
        try poster("beach|", version: "two", for: still, in: catalog)
        try await finish(PictureTagBackfill(look: { _ in throw Broken.model }), hub)
        #expect(try labels(catalog, still) == ["boat"])
        #expect(try catalog.pendingPictureTags(model: PictureTagger.model).map(\.assetID) == [still.id])
        try await finish(PictureTagBackfill(look: Self.look), hub)
        #expect(try labels(catalog, still) == ["beach"])
    }

    @Test func leavesOutAgeGuessesAndNoise() {
        #expect(PictureVocabulary.label("adult") == nil && PictureVocabulary.label("child") == nil)
        #expect(PictureVocabulary.label("palm_tree") == "palm tree" && PictureVocabulary.label("speakers_music") == "speakers")
        #expect(PictureVocabulary.text("• .") == nil && PictureVocabulary.text("  SCENE   12 ") == "SCENE 12")
    }

    @Test func readsTextInARealPicture() throws {
        let image = NSImage(size: NSSize(width: 480, height: 270), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill()
            ("SCENE 42" as NSString).draw(at: NSPoint(x: 60, y: 100), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 64)])
            return true
        }
        let tiff = try #require(image.tiffRepresentation), bitmap = try #require(NSBitmapImageRep(data: tiff))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        #expect(try PictureTagger.look(at: jpeg).texts.contains { $0.name.contains("SCENE") })
        #expect(throws: PictureTagger.DamagedPicture.self) { try PictureTagger.look(at: Data("damaged".utf8)) }
    }
}
#endif
