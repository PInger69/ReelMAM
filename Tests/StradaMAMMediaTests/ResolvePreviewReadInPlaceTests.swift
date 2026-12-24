#if os(macOS)
import Foundation
import StradaMAMCore
import Testing
@testable import StradaMAMMedia

/// The read route depends on where an original lives, never on its format.
@Suite struct ResolvePreviewReadInPlaceTests {
    private let cache = "/Volumes/SAM_CACHE/Projects/Untitled/Proxies"

    @Test func everyFormatOnTheSAMWorkspaceIsReadInPlace() {
        for name in ["A001_C001.mov", "A001_C001.MOV", "BTU_A001_12020458_C001.braw", "C0001.mxf", "clip.mp4"] {
            #expect(ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/SAM/BTU/11-04-2026/CAM01/" + name, managedRoot: cache))
        }
        #expect(ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/SAM/BTU/clip.braw", managedRoot: "/Volumes/SAM_CACHE"))
    }

    @Test func originalsOnTheXRWorkspaceAreReadInPlaceToo() {
        for name in ["clip.mov", "clip.braw", "clip.mxf"] {
            for proxies in [cache, "/Volumes/XR/S.A.M./Accelerant/Proxies"] {
                #expect(ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/XR/_Archive/" + name, managedRoot: proxies))
                #expect(ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/SAM/BTU/" + name, managedRoot: proxies))
            }
        }
    }

    @Test func aCameraRAWProxyIsCurrentOnlyWhenColourManaged() {
        var braw = Asset(sourcePath: "/Volumes/SAM/BTU/12-02-2026/CAM01/BTU_A001_12020458_C001.braw")
        #expect(ResolvePreviewEncoder.isCameraRAW(braw))
        braw = Asset(sourcePath: "/offline/renamed.mov")
        braw.formatName = "Blackmagic RAW"
        #expect(ResolvePreviewEncoder.isCameraRAW(braw))
        var xocn = Asset(sourcePath: "/Volumes/SAM/BTU/C0001.mxf")
        xocn.formatName = "Sony X-OCN XT"
        #expect(ResolvePreviewEncoder.isCameraRAW(xocn))
        var arri = Asset(sourcePath: "/Volumes/XR/ARRI-RAW/A_0001C003_240322_112958_a1BYH.mxf")
        arri.formatName = "ARRIRAW (MXF)"
        #expect(ResolvePreviewEncoder.isCameraRAW(arri))
        #expect(!ResolvePreviewEncoder.isCameraRAW(Asset(sourcePath: "/Volumes/SAM/BTU/FWQL0024.MOV")))
        let folder = "/Volumes/SAM_CACHE/Projects/Untitled/Proxies/Remote/remoteHEVC/ID/"
        #expect(ResolvePreviewEncoder.hasEditorialColorProfile(path: folder + "rev-" + ResolvePreviewEncoder.editorialColorProfile + "/clip.mov"))
        #expect(!ResolvePreviewEncoder.hasEditorialColorProfile(path: folder + "rev-source-as-decoded-v1/clip.mov"))
    }

    @Test func abandonedWorkIsRemovedOnlyWhenOursAndOldEnough() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent("sam-cleanup-test-" + UUID().uuidString)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let ours = parent.appendingPathComponent(".sam-" + UUID().uuidString)
        let notOurs = parent.appendingPathComponent(".sam-notes")
        let other = parent.appendingPathComponent("clip.mov")
        for url in [ours, notOurs, other] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        ResolvePreviewEncoder.removeAbandonedWork(in: parent, prefix: ".sam-", minimumAge: 3600)
        #expect(fm.fileExists(atPath: ours.path))
        ResolvePreviewEncoder.removeAbandonedWork(in: parent, prefix: ".sam-", minimumAge: 0)
        #expect(!fm.fileExists(atPath: ours.path))
        #expect(fm.fileExists(atPath: notOurs.path))
        #expect(fm.fileExists(atPath: other.path))
    }

    @Test func otherLocationsAreStagedWhateverTheFormat() {
        for name in ["clip.mov", "clip.braw", "clip.mxf"] {
            // Not on a NEXIS source workspace: a card, a look-alike volume name, the cache itself, a local folder.
            #expect(!ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/CARD01/DCIM/" + name, managedRoot: cache))
            #expect(!ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/XRTERRA-NAS/" + name, managedRoot: cache))
            #expect(!ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/SAM_OLD/BTU/" + name, managedRoot: cache))
            #expect(!ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/SAM_CACHE/Ingest/" + name, managedRoot: cache))
            #expect(!ResolvePreviewEncoder.readsInPlace(sourcePath: "/Users/sam/Movies/" + name, managedRoot: cache))
            // On the SAM workspace, but the proxy would not go to a NEXIS workspace.
            #expect(!ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/SAM/BTU/" + name, managedRoot: "/Users/sam/Movies/Proxies"))
            #expect(!ResolvePreviewEncoder.readsInPlace(sourcePath: "/Volumes/SAM/BTU/" + name, managedRoot: "/Volumes/SAM_CACHE_2/Proxies"))
        }
    }
}
#endif
