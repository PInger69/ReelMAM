import Foundation
import StradaMAMCore

// MARK: Remembering what was copied

/// Every clip this Mac has copied: what it was, where it came from and where it went. Kept beside
/// the library, so a card put in again weeks later shows which clips are already safe.
public final class CopyHistory: @unchecked Sendable {
    public struct CameraVerification: Codable, Equatable, Sendable {
        public var sha256: String
        var sourceID: String
        var relativePath: String
        var capturedAt: Double?
        var modifiedAt: Double
        var fileNumber: UInt64

        init?(item: TransferItem, path: String, sha256: String) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
            self.sha256 = sha256
            sourceID = item.sourceID
            relativePath = item.relativePath
            capturedAt = item.date?.timeIntervalSince1970
            modifiedAt = modified.timeIntervalSince1970
            fileNumber = number.uint64Value
        }
    }

    public struct Record: Codable, Equatable, Sendable {
        public var fingerprint: String?
        public var name: String
        public var size: Int64
        public var source: String
        public var copiedTo: String
        public var cameraVerification: CameraVerification? = nil
        public var date: Date

        func matchesCameraCopy(_ item: TransferItem, at target: String) -> Bool {
            guard let receipt = cameraVerification, copiedTo == target, item.date != nil,
                  TransferPlanner.size(of: target) == item.size else { return false }
            return CameraVerification(item: item, path: target, sha256: receipt.sha256) == receipt
        }
    }

    public let url: URL?
    private let lock = NSLock()
    private var records: [Record] = []

    /// Opens the history at `url`, or keeps one in memory only when `url` is nil.
    public init(url: URL?) {
        self.url = url
        guard let url, let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        records = (try? decoder.decode([Record].self, from: data)) ?? []
    }

    public var all: [Record] { lock.withLock { records } }

    /// The latest copy of this content; for a device clip, of a file with this name and size.
    public func lookup(fingerprint: String?, name: String, size: Int64) -> Record? {
        lock.withLock {
            if let fingerprint, let match = records.last(where: { $0.fingerprint == fingerprint }) { return match }
            guard fingerprint == nil else { return nil }
            return records.last { $0.fingerprint == nil && $0.size == size && $0.name.lowercased() == name.lowercased() }
        }
    }

    public func record(_ record: Record) {
        lock.withLock {
            records.append(record)
            save()
        }
    }

    private func save() {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(records) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: Looking at sources

/// Lists the clips on each source and works out, for each, whether it has been copied before.
public enum TransferPlanner {
    /// Where a clip from this source is copied to: a folder named after the source, keeping the
    /// source's own layout, so two cards that both hold `A001_C001.mov` never collide.
    public static func destinationPath(sourceName: String, relativePath: String, destination: String) -> String {
        (destination as NSString).standardizingPath + "/" + SequencePackageExporter.safeFileName(sourceName) + "/" + relativePath
    }

    public static func selectedFile(_ url: URL, size: Int64) -> TransferItem {
        let source = TransferSource.folder(url.deletingLastPathComponent().path)
        return TransferItem(id:source.id + "/" + url.lastPathComponent, sourceID:source.id, sourceName:source.name,
                            origin:.file(url.path), relativePath:url.lastPathComponent, size:size, date:nil,
                            sidecars:sidecars(of:url.path), destinationPath:nil, history:.new, fingerprint:nil)
    }

    /// Every clip on a folder source, with its sidecars.
    public static func scan(_ source: TransferSource, destination: String?, history: CopyHistory?, catalog: Catalog?,
                            storage: StorageIndex?) -> [TransferItem] {
        guard let root = source.path else { return [] }
        var filter = IngestFilter()
        if let destination { filter.ignoredRoots.append(destination) }
        guard case .files(let files) = FolderScanner.scan(root, filter: filter) else { return [] }
        return files.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { path in
            let relative = String(path.dropFirst(root.count + 1))
            let stamp = files[path]!
            var item = TransferItem(id: source.id + "/" + relative, sourceID: source.id, sourceName: source.name,
                                    origin: .file(path), relativePath: relative, size: stamp.size,
                                    date: stamp.modified > 0 ? Date(timeIntervalSince1970: stamp.modified) : nil,
                                    sidecars: sidecars(of: path),
                                    destinationPath: destination.map { destinationPath(sourceName: source.name, relativePath: relative, destination: $0) },
                                    history: .new, fingerprint: SourceFingerprint.compute(path: path))
            item.history = status(of: item, history: history, catalog: catalog, storage: storage)
            return item
        }
    }

    /// The clips on a device, from the list the device gives.
    public static func deviceItems(_ source: TransferSource, files: [(name: String, size: Int64, date: Date?)],
                                   destination: String?, history: CopyHistory?) -> [TransferItem] {
        files.map { file in
            var item = TransferItem(id: source.id + "/" + file.name, sourceID: source.id, sourceName: source.name,
                                    origin: .device(file.name), relativePath: file.name, size: file.size, date: file.date,
                                    sidecars: [],
                                    destinationPath: destination.map { destinationPath(sourceName: source.name, relativePath: file.name, destination: $0) },
                                    history: .new, fingerprint: nil)
            item.refreshCameraDestinationSpace()
            let record = history?.lookup(fingerprint: nil, name: item.name, size: file.size)
            if let target = item.destinationPath, size(of: target) == file.size {
                // A filename and size alone cannot establish camera media identity. Unverified
                // existing files stay selectable for a read-only comparison during Copy.
                if record?.matchesCameraCopy(item, at: target) == true {
                    item.history = .atDestination(target)
                }
            } else if let record {
                item.history = .copiedBefore(record.date, record.copiedTo)
            }
            return item
        }
    }

    private static func status(of item: TransferItem, history: CopyHistory?, catalog: Catalog?, storage: StorageIndex?) -> TransferItem.History {
        guard let fingerprint = item.fingerprint else { return .new }
        // Already in the destination: where it would go, or anywhere else in it under any name.
        var candidates: [String] = []
        if let target = item.destinationPath { candidates.append(target) }
        candidates += storage?.files(ofSize: item.size) ?? []
        for candidate in candidates where size(of: candidate) == item.size {
            if SourceFingerprint.compute(path: candidate) == fingerprint { return .atDestination(candidate) }
        }
        if let record = history?.lookup(fingerprint: fingerprint, name: item.name, size: item.size) {
            return .copiedBefore(record.date, record.copiedTo)
        }
        // Catalogued from somewhere other than this source, e.g. copied by hand and imported.
        if let source = item.sourcePath,
           let asset = (try? catalog?.assets(withFingerprint: fingerprint))?.first(where: { $0.sourcePath != source }) {
            return .copiedBefore(nil, asset.sourcePath)
        }
        return .new
    }

    static func sidecars(of path: String) -> [String] {
        let stem = (path as NSString).deletingPathExtension
        var found: [String] = []
        for ext in SequencePackagePlan.sidecarExtensions {
            for candidate in [ext, ext.uppercased()] where FileManager.default.fileExists(atPath: stem + "." + candidate) {
                if !found.contains(where: { $0.lowercased() == (stem + "." + candidate).lowercased() }) {
                    found.append(stem + "." + candidate)
                }
            }
        }
        return found
    }

    static func size(of path: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? -1
    }
}

/// Every file in a destination folder by size: the shortlist for finding a clip that is already
/// there under another name or in another folder.
public final class StorageIndex: @unchecked Sendable {
    private let bySize: [Int64: [String]]

    public init(folder: String) {
        var built: [Int64: [String]] = [:]
        let folder = (folder as NSString).standardizingPath
        if let walker = FileManager.default.enumerator(atPath: folder) {
            for case let relative as String in walker {
                if (relative as NSString).lastPathComponent.hasPrefix(".") {
                    walker.skipDescendants()
                    continue
                }
                if relative.hasSuffix(ResilientCopy.partialSuffix) { continue }
                guard walker.fileAttributes?[.type] as? FileAttributeType == .typeRegular,
                      let size = (walker.fileAttributes?[.size] as? NSNumber)?.int64Value, size > 0 else { continue }
                built[size, default: []].append(folder + "/" + relative)
            }
        }
        bySize = built
    }

    public func files(ofSize size: Int64) -> [String] { bySize[size] ?? [] }
}

// MARK: How long it takes

public enum TransferEstimate {
    /// Assumed read speed of the destination when each copy is read back to check it.
    public static let checkBytesPerSecond: Double = 2e9

    /// Seconds to copy and check these clips, with each source copying at once over its own link.
    /// Nil when a source's connection speed is not known.
    public static func seconds(for items: [TransferItem], sources: [TransferSource]) -> TimeInterval? {
        guard !items.isEmpty else { return 0 }
        var longest: TimeInterval = 0
        for (sourceID, clips) in Dictionary(grouping: items, by: \.sourceID) {
            guard let link = sources.first(where: { $0.id == sourceID })?.link else { return nil }
            longest = max(longest, Double(clips.reduce(Int64(0)) { $0 + $1.size }) / link.expectedBytesPerSecond)
        }
        let total = Double(items.reduce(Int64(0)) { $0 + $1.size })
        return longest + total / checkBytesPerSecond
    }

    /// "about 1 h 20 min", "about 4 min", "under a minute".
    public static func describe(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "under a minute" }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return "about \(minutes) min" }
        return "about \(minutes / 60) h \(minutes % 60) min"
    }
}
