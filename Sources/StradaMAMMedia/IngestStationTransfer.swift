#if os(macOS)
import Darwin
import Foundation

/// The station seals an immutable packet only after the primary copy's read-back verification.
public actor IngestStationTransfer {
    private struct Receipt: Codable {
        var version = 1
        let batch: String
        var files: [IngestStation.MirrorFile] = []
    }

    private let station: IngestStation
    private let batches: [IngestStation.Batch]
    private let byItem: [String: IngestStation.Batch]
    private let pending: URL
    private var receipts: [String: Receipt] = [:]

    public init(station: IngestStation, batches: [IngestStation.Batch]) throws {
        self.station = station
        self.batches = batches
        byItem = Dictionary(uniqueKeysWithValues: batches.flatMap { batch in batch.items.map { ($0.id, batch) } })
        pending = Self.pendingDirectory
        let fm = FileManager.default
        try fm.createDirectory(at: pending, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for batch in batches {
            try station.validate(batch.root)
            let folder = URL(fileURLWithPath: batch.root.path).appendingPathComponent(batch.relativePath)
            let parent = folder.deletingLastPathComponent()
            guard parent.resolvingSymlinksInPath().path == parent.path else {
                throw CameraCopyError("The station’s batch route contains a symbolic link.")
            }
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            guard parent.resolvingSymlinksInPath().path == parent.path,
                  mkdir(folder.path, 0o700) == 0 else {
                throw CameraCopyError("The station could not reserve a private batch folder at \(folder.path).")
            }
        }
    }

    private static var pendingDirectory: URL {
        IngestStation.mirrorQueueURL.deletingLastPathComponent().appendingPathComponent("Mirror Pending", isDirectory: true)
    }

    private static func receiptURL(_ batch: String, in directory: URL) -> URL {
        directory.appendingPathComponent((batch as NSString).lastPathComponent + ".json")
    }

    /// Completes the handoff for checked files preserved by an app interruption.
    public static func recoverPending() throws {
        let directory = pendingDirectory
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            where url.pathExtension == "json" {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: url))
            guard receipt.version == 1, !receipt.files.isEmpty, receiptURL(receipt.batch, in: directory) == url else {
                throw CameraCopyError("A pending mirror receipt needs attention.")
            }
            try IngestStation.enqueue(batch: receipt.batch, files: receipt.files)
            try fm.removeItem(at: url)
        }
    }

    public func copy(_ item: TransferItem, fetch: TransferRunner.VerifiedDeviceFetch?,
                     progress: @escaping @Sendable (Int64) async -> Void) async throws -> String {
        guard let batch = byItem[item.id], let target = item.destinationPath,
              target.hasPrefix(batch.root.path + "/" + batch.relativePath + "/") else {
            throw CameraCopyError("This clip has no reserved station destination.")
        }
        try station.validate(batch.root)
        let destination = URL(fileURLWithPath: target)
        let folder = destination.deletingLastPathComponent()
        guard folder.resolvingSymlinksInPath().path == folder.path else {
            throw CameraCopyError("The batch folder resolved through a symbolic link.")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard folder.resolvingSymlinksInPath().path == folder.path else {
            throw CameraCopyError("The batch folder resolved through a symbolic link.")
        }
        let main: String
        if let source = item.sourcePath {
            main = try await Self.copyFile(source, to: target, size: item.size, progress: progress)
        } else {
            guard let fetch else { throw CameraCopyError("The selected camera is unavailable.") }
            main = try await fetch(item, target, progress)
        }
        var files = [fileReceipt(target, size: item.size, hash: main, batch: batch)]
        for source in item.sidecars {
            let to = folder.appendingPathComponent((source as NSString).lastPathComponent).path
            guard to != target else { throw CameraCopyError("A sidecar conflicts with the original's name.") }
            let size = TransferPlanner.size(of: source)
            let hash = try await Self.copyFile(source, to: to, size: size, progress: { _ in })
            files.append(fileReceipt(to, size: size, hash: hash, batch: batch))
        }
        try station.validate(batch.root)
        var receipt = receipts[batch.relativePath] ?? Receipt(batch: batch.relativePath)
        receipt.files += files
        let url = Self.receiptURL(batch.relativePath, in: pending)
        try JSONEncoder().encode(receipt).write(to: url, options: .atomic)
        receipts[batch.relativePath] = receipt
        return main
    }

    public func seal() -> [String] {
        var failures: [String] = []
        for batch in batches {
            guard let receipt = receipts[batch.relativePath], !receipt.files.isEmpty else { continue }
            do {
                try IngestStation.enqueue(batch: receipt.batch, files: receipt.files)
                try FileManager.default.removeItem(at: Self.receiptURL(receipt.batch, in: pending))
            } catch {
                failures.append("The primary copy is verified. The NEXIS queue needs attention: " + error.localizedDescription)
            }
        }
        return failures
    }

    private func fileReceipt(_ path: String, size: Int64, hash: String, batch: IngestStation.Batch) -> IngestStation.MirrorFile {
        IngestStation.MirrorFile(sourcePath: path, relativePath: String(path.dropFirst(batch.root.path.count + 1)),
                                 size: size, sha256: hash)
    }

    private static func copyFile(_ source: String, to target: String, size: Int64,
                                 progress: (Int64) async -> Void) async throws -> String {
        let fd = open(source, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CameraCopyError("The original could not be opened read-only: \(source).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, size > 0, before.st_size == size else {
            throw CameraCopyError("The original changed or is empty. Scan it again.")
        }
        let hash = try await VerifiedCameraCopy.copy(to: target, size: size, privateBatch: true, read: { offset, length in
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: length) ?? Data()
        }, progress: progress)
        var after = stat()
        guard lstat(source, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw CameraCopyError("The original changed during ingest. The copy was excluded from the NEXIS queue.")
        }
        return hash
    }
}
#endif
