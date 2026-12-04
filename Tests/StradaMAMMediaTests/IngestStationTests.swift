#if os(macOS)
import Foundation
import Testing
@testable import StradaMAMMedia

@Suite struct IngestStationTests {
    let primary = IngestStation.Root(path: "/Volumes/Primary", identity: "Primary mount")
    let overflow = IngestStation.Root(path: "/Volumes/Overflow", identity: "Overflow mount")
    let mirror = IngestStation.Root(path: "/Volumes/SAM", identity: "ATMOS:SAM")
    let date = Date(timeIntervalSince1970: 1_735_732_800)

    var station: IngestStation { IngestStation(roots: [primary, overflow], mirrorRoot: mirror) }

    func camera(_ id: String, label: String, name: String = "DCIM/A001.MOV", size: Int64 = 60) -> TransferItem {
        TransferItem(id: id + "/" + name, sourceID: id, sourceName: label, origin: .device(name),
                     relativePath: name, size: size, date: date, sidecars: [], destinationPath: nil,
                     history: .new, fingerprint: nil)
    }

    @Test func rolloverReservesWholeBatchesInOrder() throws {
        let inputs = [camera("camera:01", label: "CAM_01"), camera("camera:02", label: "CAM02")]
        var checked: [IngestStation.Root] = []
        let result = try station.plan(inputs, assignments: [:], date: date) { root in
            checked.append(root)
            return 100
        }
        #expect(checked == [primary, overflow])
        #expect(result.map(\.root) == [primary, overflow])
        #expect(result[0].relativePath.hasPrefix("iPhones/CAM01/2025-01-01/"))
        #expect(result[1].relativePath.hasPrefix("iPhones/CAM02/2025-01-01/"))
        #expect(result[0].items[0].destinationPath == primary.path + "/" + result[0].relativePath + "/DCIM/A001.MOV")

        let twoClipsOnOneSource = [inputs[0], camera("camera:01", label: "CAM_01", name: "DCIM/A002.MOV")]
        let full = try station.plan(twoClipsOnOneSource, assignments: [:], date: date) { $0 == primary ? 100 : 200 }
        #expect(full.count == 1)
        #expect(full.first?.root == overflow)
        #expect(full.first?.items.count == 2)
    }

    @Test func offlinePrimaryBlocksRolloverAndUnassignedPhonesCannotPlan() throws {
        let input = camera("camera:01", label: "CAM_01")
        #expect(throws: IngestStation.Error.self) {
            _ = try station.plan([input], assignments: [:], date: date) { root in
                #expect(root == primary)
                throw IngestStation.Error("Primary is offline")
            }
        }
        let unknown = camera("camera:00", label: "An unassigned iPhone")
        #expect(throws: IngestStation.Error.self) {
            _ = try station.plan([unknown], assignments: [unknown.sourceID: .ivan], date: date) { _ in
                Issue.record("The user upload destination does not accept direct phones")
                return 100
            }
        }
    }

    @Test func invalidPathsAndManagedSourceFoldersAreRejected() throws {
        #expect(station.excludesSource(at: "/Volumes"))
        #expect(station.excludesSource(at: "/Volumes/Primary/iPhones"))
        #expect(station.excludesSource(at: "/Volumes/sam"))
        #expect(!station.excludesSource(at: "/Volumes/Primary removable"))
        #expect(throws: IngestStation.Error.self) {
            _ = try station.plan([camera("camera:01", label: "CAM01", name: "DCIM/../A001.MOV")],
                                 assignments: [:], date: date) { _ in 100 }
        }
    }

    @Test func sonySidecarsPreserveBasenamesAndCountTowardRollover() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        for file in ["C001.MXF", "C001.xml", "C001M01.XML", "C001M02.xml", "C001Mxx.xml", "C002M01.xml"] {
            try Data(repeating: 0x42, count: 8).write(to: folder.appendingPathComponent(file))
        }
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("C001M03.xml"),
                                                   withDestinationURL: folder.appendingPathComponent("C001.xml"))
        var item = TransferPlanner.selectedFile(folder.appendingPathComponent("C001.MXF"), size: 8)
        item.relativePath = "XDROOT/Clip/C001.MXF"
        let result = try station.plan([item], assignments: [item.sourceID: .pyx03], date: date) {
            $0 == primary ? 31 : 32
        }
        #expect(result.first?.root == overflow)
        #expect(result.first?.relativePath.hasPrefix("PYX03/2025-01-01/") == true)
        #expect(result.first?.items.first?.sidecars.map { URL(fileURLWithPath: $0).lastPathComponent } ==
                ["C001.xml", "C001M01.XML", "C001M02.xml"])
    }

    @Test func malformedConfigurationDoesNotActLikeAnAbsentFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("config.json")
        #expect(try IngestStation.load(from: url) == nil)
        try Data("{}".utf8).write(to: url)
        #expect(throws: IngestStation.Error.self) { _ = try IngestStation.load(from: url) }
        try JSONEncoder().encode(station).write(to: url)
        #expect(try IngestStation.load(from: url)?.roots == [primary, overflow])
    }

    @Test func mirrorReceiptPublishesACompleteEnvelopeAndRefusesConflicts() throws {
        let queue = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: queue) }
        let id = UUID().uuidString
        let batch = "iPhones/CAM GHALIA/2025-01-01/" + id
        let relativePath = batch + "/DCIM/A.MOV"
        let file = IngestStation.MirrorFile(sourcePath: primary.path + "/" + relativePath, relativePath: relativePath,
                                            size: 42, sha256: String(repeating: "A", count: 64))
        try IngestStation.enqueue(batch: batch, files: [file], in: queue)
        try IngestStation.enqueue(batch: batch, files: [file], in: queue)
        #expect(try FileManager.default.contentsOfDirectory(atPath: queue.path) == [id + ".json"])
        let url = queue.appendingPathComponent(id + ".json")
        let envelope = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(envelope["version"] as? Int == 1)
        #expect(envelope["batch"] as? String == batch)
        let files = try #require(envelope["files"] as? [[String: Any]])
        #expect(files.first?["relativePath"] as? String == relativePath)
        #expect(files.first?["sha256"] as? String == String(repeating: "a", count: 64))
        let conflict = IngestStation.MirrorFile(sourcePath: file.sourcePath, relativePath: relativePath,
                                                size: 43, sha256: file.sha256)
        #expect(throws: IngestStation.Error.self) { try IngestStation.enqueue(batch: batch, files: [conflict], in: queue) }
    }
}
#endif
