import Foundation
import Testing
@testable import StradaMAMCore

/// A project's folders on disk shown as bins: built from where its clips are, kept up to date by
/// each scan, and never touching the bins people made.
@Suite struct FolderBinTests {
    private func clip(_ catalog: Catalog, _ path: String) throws -> Asset {
        try catalog.save(Asset(sourcePath: path, durationFrames: 24))
    }

    private func folderBins(_ catalog: Catalog) throws -> [String: Bin] {
        Dictionary(uniqueKeysWithValues: try catalog.bins().filter(\.isFolder).map { ($0.folderPath!, $0) })
    }

    @Test func foldersBecomeNestedBinsWithTheirClips() throws {
        let catalog = try Catalog.inMemory()
        let a = try clip(catalog, "/Volumes/SAM/BTU/Day 01/A001/A001_C001.mov")
        let b = try clip(catalog, "/Volumes/SAM/BTU/Day 01/A001/A001_C002.mov")
        let c = try clip(catalog, "/Volumes/SAM/BTU/Day 02/B001/B001_C001.mov")
        let d = try clip(catalog, "/Volumes/SAM/BTU/Sound/Day01.wav")
        let top = try clip(catalog, "/Volumes/SAM/BTU/readme-slate.mov")
        _ = try clip(catalog, "/Volumes/OTHER/elsewhere.mov")
        let handMade = Bin(name: "Selects")
        try catalog.save(handMade)
        try catalog.add(assetIDs: [a.id], toBin: handMade.id)

        try catalog.syncFolderBins(root: "/Volumes/SAM/BTU/")
        let bins = try folderBins(catalog)
        #expect(Set(bins.keys) == ["/Volumes/SAM/BTU", "/Volumes/SAM/BTU/Day 01", "/Volumes/SAM/BTU/Day 01/A001",
                                   "/Volumes/SAM/BTU/Day 02", "/Volumes/SAM/BTU/Day 02/B001", "/Volumes/SAM/BTU/Sound"])
        let root = try #require(bins["/Volumes/SAM/BTU"])
        #expect(root.name == "BTU" && root.parentID == nil)
        #expect(bins["/Volumes/SAM/BTU/Day 01"]?.parentID == root.id)
        #expect(bins["/Volumes/SAM/BTU/Day 01/A001"]?.parentID == bins["/Volumes/SAM/BTU/Day 01"]?.id)
        #expect(bins["/Volumes/SAM/BTU/Day 01/A001"]?.name == "A001")

        // A folder shows its own clips and everything below it.
        #expect(try catalog.assetIDs(inBin: bins["/Volumes/SAM/BTU/Day 01/A001"]!.id) == [a.id, b.id])
        #expect(try catalog.assetIDs(inBin: bins["/Volumes/SAM/BTU/Day 01"]!.id) == [a.id, b.id])
        #expect(try catalog.assetIDs(inBin: root.id) == [a.id, b.id, c.id, d.id, top.id])
        // Opened like a bin, it lists only the clips directly inside it.
        #expect(try catalog.assetIDs(inBin: root.id, includingNested: false) == [top.id])
        #expect(try catalog.assetIDs(inBin: bins["/Volumes/SAM/BTU/Day 01"]!.id, includingNested: false).isEmpty)
        #expect(try catalog.binCounts()[root.id] == 5)
        // The bin someone made is untouched.
        #expect(try catalog.assetIDs(inBin: handMade.id) == [a.id])
        #expect(!handMade.isFolder)
    }

    @Test func aRescanFollowsTheDiskAndKeepsBinIdentity() throws {
        let catalog = try Catalog.inMemory()
        var a = try clip(catalog, "/Volumes/SAM/FAR AWAY/Day 01/A001_C001.mov")
        let b = try clip(catalog, "/Volumes/SAM/FAR AWAY/Day 02/A002_C001.mov")
        try catalog.syncFolderBins(root: "/Volumes/SAM/FAR AWAY")
        let before = try folderBins(catalog)
        let day1 = try #require(before["/Volumes/SAM/FAR AWAY/Day 01"])

        // Day 02's only clip is gone; a clip moved into a new folder; Day 01 keeps its bin.
        try catalog.db.write { _ = try Asset.deleteOne($0, key: b.id) }
        _ = try clip(catalog, "/Volumes/SAM/FAR AWAY/Day 01/B Cam/B001_C001.mov")
        a.sourcePath = "/Volumes/SAM/FAR AWAY/Day 01/A Cam/A001_C001.mov"
        a = try catalog.save(a)
        try catalog.syncFolderBins(root: "/Volumes/SAM/FAR AWAY")
        let after = try folderBins(catalog)
        #expect(after["/Volumes/SAM/FAR AWAY/Day 02"] == nil)
        #expect(after["/Volumes/SAM/FAR AWAY/Day 01"]?.id == day1.id)
        let aCam = try #require(after["/Volumes/SAM/FAR AWAY/Day 01/A Cam"])
        #expect(try catalog.assetIDs(inBin: aCam.id) == [a.id])
        #expect(after["/Volumes/SAM/FAR AWAY/Day 01/B Cam"]?.parentID == day1.id)
        // Nothing is left directly in Day 01: the moved clip is only in its new folder.
        let direct = try catalog.db.read { try String.fetchSet($0, sql: "SELECT assetID FROM binItem WHERE binID = ?", arguments: [day1.id]) }
        #expect(direct.isEmpty)
    }

    @Test func eachSourceHasItsOwnBinsAndRemovingOneLeavesTheOthers() throws {
        let catalog = try Catalog.inMemory()
        _ = try clip(catalog, "/Volumes/SAM/BTU/A/a.mov")
        _ = try clip(catalog, "/Volumes/SAM/Accelerant/B/b.mov")
        try catalog.syncFolderBins(root: "/Volumes/SAM/BTU")
        try catalog.syncFolderBins(root: "/Volumes/SAM/Accelerant", name: "Accelerant")
        #expect(try folderBins(catalog).count == 4)
        try catalog.removeFolderBins(root: "/Volumes/SAM/BTU")
        #expect(Set(try folderBins(catalog).keys) == ["/Volumes/SAM/Accelerant", "/Volumes/SAM/Accelerant/B"])
        // A source with no clips has no bins.
        try catalog.syncFolderBins(root: "/Volumes/SAM/Empty")
        #expect(try folderBins(catalog).count == 2)
        // A similarly named folder is not mistaken for a subfolder.
        _ = try clip(catalog, "/Volumes/SAM/Accelerant Extras/c.mov")
        try catalog.syncFolderBins(root: "/Volumes/SAM/Accelerant")
        #expect(try folderBins(catalog).count == 2)
    }
}
