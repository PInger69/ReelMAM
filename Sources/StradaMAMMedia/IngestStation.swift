#if os(macOS)
import Darwin
import Foundation

/// Pinned ingest storage and the durable handoff to the NEXIS mirror process.
public struct IngestStation: Codable, Sendable {
    public struct Root: Codable, Equatable, Sendable {
        public let path: String
        /// An exact mount source, or `uuid:` followed by a local volume UUID.
        public let identity: String

        public init(path: String, identity: String) {
            self.path = path
            self.identity = identity
        }
    }

    public enum Camera: String, CaseIterable, Codable, Identifiable, Sendable {
        case cam01 = "CAM01", cam02 = "CAM02", cam03 = "CAM03"
        case ivan = "CAM IVAN", ghalia = "CAM GHALIA"
        case pyx01 = "PYX01", pyx02 = "PYX02", pyx03 = "PYX03"

        public var id: String { rawValue }

        public var relativeDirectory: String {
            switch self {
            case .pyx01, .pyx02, .pyx03: return rawValue
            default: return "iPhones/" + rawValue
            }
        }

        public var acceptsConnectedPhone: Bool {
            switch self {
            case .cam01, .cam02, .cam03: return true
            default: return false
            }
        }

        public static func phone(named name: String) -> Camera? {
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            switch label {
            case "CAM01", "CAM_01", "CAM 01", "CAM-01": return .cam01
            case "CAM02", "CAM_02", "CAM 02", "CAM-02": return .cam02
            case "CAM03", "CAM_03", "CAM 03", "CAM-03": return .cam03
            default: return nil
            }
        }
    }

    public struct Batch: Sendable {
        public let root: Root
        public let relativePath: String
        public let items: [TransferItem]
    }

    public struct MirrorFile: Codable, Equatable, Sendable {
        public let sourcePath: String
        public let relativePath: String
        public let size: Int64
        public let sha256: String

        public init(sourcePath: String, relativePath: String, size: Int64, sha256: String) {
            self.sourcePath = sourcePath
            self.relativePath = relativePath
            self.size = size
            self.sha256 = sha256.lowercased()
        }
    }

    private struct MirrorJob: Codable, Equatable {
        let version: Int
        let batch: String
        let files: [MirrorFile]
    }

    public struct Error: LocalizedError, Equatable, Sendable {
        public let message: String
        public var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    public let roots: [Root]
    public let mirrorRoot: Root

    public init(roots: [Root], mirrorRoot: Root) {
        self.roots = roots
        self.mirrorRoot = mirrorRoot
    }

    private static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/StradaXR Ingest", isDirectory: true)
    }

    public static var configurationURL: URL { support.appendingPathComponent("Ingest Station.json") }
    public static var mirrorQueueURL: URL { support.appendingPathComponent("Mirror Queue", isDirectory: true) }

    /// A missing file is the only case that permits ordinary ingest mode.
    public static func load(from url: URL = configurationURL) throws -> Self? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw Error("The ingest station configuration could not be read at \(url.path). \(error.localizedDescription)")
        }
        do {
            let station = try JSONDecoder().decode(Self.self, from: data)
            try station.checkConfiguration()
            return station
        } catch {
            throw Error("The ingest station configuration is invalid at \(url.path). \(error.localizedDescription)")
        }
    }

    private func checkConfiguration() throws {
        let volumes = roots + [mirrorRoot]
        guard !roots.isEmpty, Set(volumes.map { Self.pathKey($0.path) }).count == volumes.count,
              Set(volumes.map(\.identity)).count == volumes.count,
              volumes.allSatisfy({ root in
                  root.path.hasPrefix("/Volumes/") && Self.safeRelative(String(root.path.dropFirst("/Volumes/".count)))
                      && !root.path.dropFirst("/Volumes/".count).contains("/") && !root.identity.isEmpty
                      && (!root.identity.hasPrefix("uuid:") || UUID(uuidString: String(root.identity.dropFirst(5))) != nil)
              }) else {
            throw Error("Enter distinct mounted volumes and identities for ingest storage and the NEXIS mirror.")
        }
    }

    /// Storage assigned to the station is never a card or a user upload folder.
    public func excludesSource(at path: String) -> Bool {
        let source = Self.pathKey(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        return source == "/" || (roots + [mirrorRoot]).contains { root in
            let managed = Self.pathKey(root.path)
            return source == managed || source.hasPrefix(managed + "/") || managed.hasPrefix(source + "/")
        }
    }

    /// Assigns an entire source batch to one mounted volume. Rollover requires too little
    /// space on an earlier volume. A missing or different disk stops the operation.
    public func plan(_ items: [TransferItem], assignments: [String: Camera], date: Date = Date()) throws -> [Batch] {
        try plan(items, assignments: assignments, date: date, availableBytes: Self.checkedFreeBytes)
    }

    func plan(_ items: [TransferItem], assignments: [String: Camera], date: Date,
              availableBytes: (Root) throws -> Int64) throws -> [Batch] {
        try checkConfiguration()
        if items.isEmpty { return [] }
        let groups = Dictionary(grouping: items, by: \.sourceID)
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: date)
        var freeByPath: [String: Int64] = [:]
        var sonyDirectories: [URL: [URL]] = [:]
        var batches: [Batch] = []

        for sourceID in groups.keys.sorted() {
            guard let group = groups[sourceID], let first = group.first else { continue }
            let camera: Camera?
            switch first.origin {
            case .device:
                let chosen = assignments[sourceID] ?? Camera.phone(named: first.sourceName)
                camera = chosen?.acceptsConnectedPhone == true ? chosen : nil
            case .file:
                camera = assignments[sourceID]
            }
            guard let camera else { throw Error("Assign \(first.sourceName) to an ingest camera before copying.") }
            let clips = try group.map { item in
                var item = item
                try Self.addSonySidecars(to: &item, directoryCache: &sonyDirectories)
                return item
            }
            let needed = try batchSize(clips)
            let relative = camera.relativeDirectory + "/" + day + "/" + UUID().uuidString
            var selected: Root?
            for root in roots {
                let free: Int64
                if let reserved = freeByPath[root.path] { free = reserved }
                else {
                    free = try availableBytes(root)
                    freeByPath[root.path] = free
                }
                if free >= needed {
                    selected = root
                    freeByPath[root.path] = free - needed
                    break
                }
            }
            guard let root = selected else { throw Error("No ingest volume has room for the whole batch from \(first.sourceName).") }

            let planned = clips.map { clip in
                var item = clip
                item.destinationPath = root.path + "/" + relative + "/" + item.relativePath
                item.history = .new
                item.refreshCameraDestinationSpace()
                return item
            }
            batches.append(Batch(root: root, relativePath: relative, items: planned))
        }
        return batches
    }

    private static func addSonySidecars(to item: inout TransferItem, directoryCache: inout [URL: [URL]]) throws {
        guard let path = item.sourcePath else { return }
        let media = URL(fileURLWithPath: path)
        guard media.pathExtension.lowercased() == "mxf" else { return }
        let directory = media.deletingLastPathComponent()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let siblings: [URL]
        if let cached = directoryCache[directory] { siblings = cached }
        else {
            siblings = try FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]).filter { url in
                guard url.pathExtension.lowercased() == "xml", let values = try? url.resourceValues(forKeys: keys) else { return false }
                return values.isRegularFile == true && values.isSymbolicLink != true
            }
            directoryCache[directory] = siblings
        }
        let stem = pathKey(media.deletingPathExtension().lastPathComponent)
        let sidecars = siblings.filter { url in
            let candidate = pathKey(url.deletingPathExtension().lastPathComponent)
            if candidate == stem { return true }
            guard candidate.hasPrefix(stem + "m") else { return false }
            let suffix = candidate.dropFirst(stem.count + 1).utf8
            return (2...3).contains(suffix.count) && suffix.allSatisfy { (48...57).contains($0) }
        }
        item.sidecars = Array(Set(item.sidecars + sidecars.map(\.path))).sorted()
    }

    private func batchSize(_ items: [TransferItem]) throws -> Int64 {
        var total: Int64 = 0
        var files: [String: String] = [:]
        func reserve(_ relative: String, bytes: Int64) throws {
            guard bytes >= 0, bytes <= Int64.max - total, Self.safeRelative(relative) else {
                throw Error("Invalid ingest file path or size for \(relative).")
            }
            total += bytes
        }
        for item in items {
            if let path = item.sourcePath, excludesSource(at: path) {
                throw Error("An ingest volume cannot be used as a camera source.")
            }
            let key = Self.pathKey(item.relativePath)
            guard item.size > 0, files[key] == nil else { throw Error("Duplicate or empty ingest file at \(item.relativePath).") }
            files[key] = item.sourcePath ?? item.id
            try reserve(item.relativePath, bytes: item.size)
            for sidecar in item.sidecars {
                if excludesSource(at: sidecar) { throw Error("An ingest volume cannot supply a source sidecar.") }
                let folder = (item.relativePath as NSString).deletingLastPathComponent
                let name = (sidecar as NSString).lastPathComponent
                let relative = folder.isEmpty ? name : folder + "/" + name
                let key = Self.pathKey(relative)
                if let earlier = files[key] {
                    guard earlier == sidecar else { throw Error("Conflicting sidecar destination at \(relative).") }
                    continue
                }
                guard (try? FileManager.default.attributesOfItem(atPath: sidecar)[.type]) as? FileAttributeType == .typeRegular else {
                    throw Error("The source sidecar is not a regular file at \(sidecar).")
                }
                files[key] = sidecar
                try reserve(relative, bytes: TransferPlanner.size(of: sidecar))
            }
        }
        for file in files.keys {
            var parent = (file as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                guard files[parent] == nil else { throw Error("An ingest file conflicts with the folder at \(parent).") }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return total
    }

    /// Recheck immediately before putting files on a mount that was selected earlier.
    public func validate(_ root: Root) throws {
        guard roots.contains(root) || mirrorRoot == root else { throw Error("This volume is not configured for the ingest station.") }
        _ = try Self.checkedFreeBytes(root)
    }

    private static func checkedFreeBytes(_ root: Root) throws -> Int64 {
        var info = statfs()
        guard statfs(root.path, &info) == 0,
              withUnsafeBytes(of: info.f_mntonname, { cString($0) }) == root.path,
              URL(fileURLWithPath: root.path).resolvingSymlinksInPath().path == root.path else {
            throw Error("Mount \(root.path) before copying. The ingest station waits when a configured volume is offline.")
        }
        let matches: Bool
        if root.identity.hasPrefix("uuid:") {
            let uuid = (try? URL(fileURLWithPath: root.path).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
            matches = uuid?.caseInsensitiveCompare(String(root.identity.dropFirst(5))) == .orderedSame
        } else {
            matches = withUnsafeBytes(of: info.f_mntfromname, { cString($0) }) == root.identity
        }
        guard matches else { throw Error("The volume mounted at \(root.path) is different from the configured ingest volume.") }
        let blocks = Int64(clamping: info.f_bavail)
        let bytes = Int64(info.f_bsize)
        let capacity = blocks.multipliedReportingOverflow(by: bytes)
        return capacity.overflow ? Int64.max : max(0, capacity.partialValue)
    }

    private static func cString(_ bytes: UnsafeRawBufferPointer) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func safeRelative(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\\") && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && component != "." && component != ".."
                && !component.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }

    private static func pathKey(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }

    /// The queue entry becomes visible to the worker only after it is completely written.
    public static func enqueue(batch: String, files: [MirrorFile], in queue: URL = mirrorQueueURL) throws {
        let components = batch.split(separator: "/", omittingEmptySubsequences: false)
        let letterAndDigit = CharacterSet(charactersIn: "0123456789abcdef")
        guard safeRelative(batch), let leaf = components.last, let id = UUID(uuidString: String(leaf)),
              !files.isEmpty, Set(files.map { pathKey($0.relativePath) }).count == files.count,
              files.allSatisfy({ file in
                  file.sourcePath.hasPrefix("/") && safeRelative(String(file.sourcePath.dropFirst()))
                      && file.relativePath.hasPrefix(batch + "/") && safeRelative(file.relativePath)
                      && file.size >= 0 && file.sha256.utf8.count == 64
                      && file.sha256.unicodeScalars.allSatisfy(letterAndDigit.contains)
              }) else { throw Error("The verified ingest receipt contains an invalid or conflicting file.") }
        let fm = FileManager.default
        try fm.createDirectory(at: queue, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let job = MirrorJob(version: 1, batch: batch, files: files.sorted { $0.relativePath < $1.relativePath })
        let target = queue.appendingPathComponent(id.uuidString + ".json")
        let temporary = queue.appendingPathComponent("." + UUID().uuidString + ".pending")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Error("Could not open a private file for the verified ingest receipt.") }
        defer { try? fm.removeItem(at: temporary) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: JSONEncoder().encode(job))
        try handle.synchronize()
        if renamex_np(temporary.path, target.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST, let data = try? Data(contentsOf: target),
               (try? JSONDecoder().decode(MirrorJob.self, from: data)) == job { return }
            throw Error("Could not publish the verified ingest receipt. \(String(cString: strerror(code)))")
        }
    }
}
#endif
