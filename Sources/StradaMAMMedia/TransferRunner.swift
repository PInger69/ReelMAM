import Foundation
import StradaMAMCore

// MARK: Copying

/// Copies and catalogues the batch before starting proxy generation.
public actor TransferRunner {
    public enum Phase: Equatable, Sendable {
        case waiting
        case copying(Double)
        case checking(Double)
        /// What the library is doing with it: "Importing", "Rendering proxy"…
        case processing(String, Double?)
        case done(String?)
        case failed(String)

        public var isFinished: Bool {
            switch self {
            case .done, .failed: return true
            default: return false
            }
        }
    }

    public struct Progress: Sendable {
        public var phases: [String: Phase] = [:]
        public var cataloguedAssetIDs: [String: String] = [:]
        public var checkedPaths: [String: String] = [:]
        public var stationProblems: [String] = []
        public var bytesTotal: Int64 = 0
        /// Copy and check together: each clip counts twice, once written and once read back.
        public var workDone: Int64 = 0
        public var bytesPerSecond: Double?
        public var secondsLeft: TimeInterval?
        public var current: String?

        public var fraction: Double { bytesTotal > 0 ? min(Double(workDone) / Double(bytesTotal * 2), 1) : 0 }
        public var failed: Int { phases.values.filter { if case .failed = $0 { return true } else { return false } }.count }
        public var done: Int { phases.values.filter { if case .done = $0 { return true } else { return false } }.count }
    }

    /// Fetches a clip from a device to a path. `progress` takes the fraction fetched.
    public typealias DeviceFetch = @Sendable (TransferItem, String, @escaping @Sendable (Double) -> Void) async throws -> Void

    /// Returns the SHA-256 of both source and disk, and reports cumulative copy + readback bytes.
    public typealias VerifiedDeviceFetch = @Sendable (TransferItem, String, @escaping @Sendable (Int64) async -> Void) async throws -> String

    private let items: [TransferItem]
    private let history: CopyHistory?
    private let worker: IngestWorker?
    private let fetch: DeviceFetch?
    private let verifiedFetch: VerifiedDeviceFetch?
    private let onProgress: @Sendable (Progress) -> Void
    public typealias StationCopy = @Sendable (TransferItem, VerifiedDeviceFetch?, @escaping @Sendable (Int64) async -> Void) async throws -> String
    private let stationCopy: StationCopy?
    private let sealStationBatches: (@Sendable () async -> [String])?
    private var copier: ResilientCopy
    private var progress = Progress()
    private var started = Date()
    private var cancelled = false
    private var lastPublished = Date.distantPast

    /// - Parameters:
    ///   - worker: imports each copy and makes its proxies; nil to copy only.
    ///   - fetch: how clips on a device are fetched.
    public init(items: [TransferItem], history: CopyHistory?, worker: IngestWorker?, copier: ResilientCopy = ResilientCopy(),
                fetch: DeviceFetch? = nil, verifiedFetch: VerifiedDeviceFetch? = nil,
                stationCopy: StationCopy? = nil, sealStationBatches: (@Sendable () async -> [String])? = nil,
                onProgress: @escaping @Sendable (Progress) -> Void) {
        self.items = items
        self.history = history
        self.worker = worker
        self.copier = copier
        self.fetch = fetch
        self.verifiedFetch = verifiedFetch
        self.stationCopy = stationCopy
        self.sealStationBatches = sealStationBatches
        self.onProgress = onProgress
        progress.bytesTotal = items.filter { $0.copiesSomething }.reduce(0) { $0 + $1.size }
        for item in items { progress.phases[item.id] = .waiting }
    }

    /// Clips being copied are finished; nothing more is started.
    public func cancel() { cancelled = true }

    /// Copies everything, one clip at a time per source and every source at once, and returns when
    /// every copy and every proxy is finished.
    public func run() async -> Progress {
        started = Date()
        publish(force: true)
        let bySource = Dictionary(grouping: items, by: \.sourceID)
        let libraryWorker = worker as? LibraryIngestWorker
        let ingested = await withTaskGroup(of: [(TransferItem, String, Asset?)].self) { group in
            for clips in bySource.values {
                group.addTask {
                    var completed: [(TransferItem, String, Asset?)] = []
                    for item in clips {
                        guard await !self.isCancelled else { break }
                        guard let path = await self.copy(item) else { continue }
                        await self.rememberCheckedPath(path, for: item)
                        if self.stationCopy != nil {
                            await self.set(item, .done("Copied and checked"))
                        } else if let libraryWorker {
                            guard let asset = await self.catalog(item, at: path, using: libraryWorker) else { continue }
                            completed.append((item, path, asset))
                        } else {
                            completed.append((item, path, nil))
                        }
                    }
                    return completed
                }
            }
            var completed: [(TransferItem, String, Asset?)] = []
            for await batch in group { completed += batch }
            return completed
        }
        await withTaskGroup(of: Void.self) { group in
            for (item, path, asset) in ingested {
                group.addTask { await self.process(item, at: path, asset: asset, libraryWorker: libraryWorker) }
            }
        }
        for item in items where progress.phases[item.id] == .waiting {
            progress.phases[item.id] = .failed("Stopped before it was copied.")
        }
        if let sealStationBatches { progress.stationProblems = await sealStationBatches() }
        progress.current = nil
        progress.secondsLeft = nil
        publish(force: true)
        return progress
    }

    private var isCancelled: Bool { cancelled }

    private func rememberCheckedPath(_ path: String, for item: TransferItem) {
        progress.checkedPaths[item.id] = path
    }

    /// Copies one clip, or finds it is already there. Returns the path the library takes it from.
    private func copy(_ item: TransferItem) async -> String? {
        if let stationCopy {
            guard let target = item.destinationPath else {
                set(item, .failed("The station could not determine a verified destination."))
                return nil
            }
            progress.current = item.name
            set(item, .copying(0))
            do {
                let hash = try await stationCopy(item, verifiedFetch) { work in
                    await self.recordTransferProgress(item.id, to: work, size: item.size)
                }
                history?.record(.init(fingerprint: item.fingerprint, name: item.name, size: item.size, source: item.sourceName,
                                      copiedTo: target, cameraVerification: .init(item: item, path: target, sha256: hash), date: Date()))
                return target
            } catch {
                set(item, .failed(error.localizedDescription))
                return nil
            }
        }
        if case .atDestination(let existing) = item.history {
            if case .device = item.origin, verifiedFetch != nil {
                let record = history?.lookup(fingerprint: nil, name: item.name, size: item.size)
                if record?.matchesCameraCopy(item, at: existing) == true { return existing }
                // The copy changed between Scan and Copy. Recheck it from the device.
                progress.bytesTotal += item.size
            } else {
                return existing
            }
        }
        guard let target = item.destinationPath else {
            // Nothing is copied: proxies are made where the clip is.
            return item.sourcePath
        }
        progress.current = item.name
        set(item, .copying(0))
        let size = max(item.size, 1)
        var cameraVerification: CopyHistory.CameraVerification?
        do {
            switch item.origin {
            case .file(let source):
                var copier = self.copier
                let id = item.id
                copier.stalled = { [weak self] message in
                    Task { await self?.note(id, message) }
                }
                let files = [(source, target)] + item.sidecars.map { sidecar in
                    (sidecar, (target as NSString).deletingPathExtension + "." + (sidecar as NSString).pathExtension)
                }
                for (from, to) in files {
                    let isClip = from == source
                    let fileCopier = copier
                    _ = try await runOffPool {
                        var itemDone: Int64 = 0
                        return try fileCopier.copy(from: from, to: to) { bytes in
                            guard isClip else { return }
                            itemDone += bytes
                            let done = itemDone
                            Task { await self.recordTransferProgress(id, to: min(done, size * 2), size: size) }
                        }
                    }
                }
                recordTransferProgress(id, to: item.size * 2, size: size)
            case .device:
                let id = item.id
                try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent,
                                                        withIntermediateDirectories: true)
                if let verifiedFetch {
                    let hash = try await verifiedFetch(item, target) { work in
                        await self.recordTransferProgress(id, to: work, size: size)
                    }
                    cameraVerification = CopyHistory.CameraVerification(item: item, path: target, sha256: hash)
                    break
                }
                guard let fetch else { throw PackageError.cannotWrite("Clips on \(item.sourceName) cannot be fetched here.") }
                try await fetch(item, target) { fraction in
                    let bytes = Int64(Double(size) * fraction)
                    Task { await self.recordTransferProgress(id, to: bytes, size: size) }
                }
                guard TransferPlanner.size(of: target) == item.size else {
                    try? FileManager.default.removeItem(atPath: target)
                    throw PackageError.cannotWrite("\(item.name) arrived incomplete from \(item.sourceName) and was removed.")
                }
                recordTransferProgress(id, to: item.size, size: size)
                set(item, .checking(0))
                // A fetched clip is read back once, so a copy that cannot be read is caught now.
                _ = try await runOffPool { try SequencePackageExporter.checksum(ofFileAt: target) }
                recordTransferProgress(id, to: item.size * 2, size: size)
            }
        } catch is IngestVolumeOffline {
            set(item, .failed("\(item.sourceName) was disconnected. Connect it again and copy the failed clips."))
            return nil
        } catch {
            set(item, .failed(error.localizedDescription))
            return nil
        }
        history?.record(.init(fingerprint: item.fingerprint, name: item.name, size: item.size, source: item.sourceName,
                              copiedTo: target, cameraVerification: cameraVerification, date: Date()))
        return target
    }

    private func catalog(_ item: TransferItem, at path: String, using worker: LibraryIngestWorker) async -> Asset? {
        set(item, .processing("Adding to library", nil))
        do {
            let asset = try await worker.catalogOriginal(at: path) { _, _ in }
            progress.cataloguedAssetIDs[item.id] = asset.id
            set(item, .processing("Catalogued", nil))
            return asset
        } catch let skipped as IngestSkipped {
            set(item, .done(skipped.reason))
        } catch {
            set(item, .failed("Copied, but could not catalog: " + error.localizedDescription))
        }
        return nil
    }

    private func process(_ item: TransferItem, at path: String, asset: Asset?, libraryWorker: LibraryIngestWorker?) async {
        guard let worker else {
            set(item, .done(item.copiesSomething ? nil : "Already in the destination."))
            return
        }
        set(item, .processing("Adding to library", nil))
        let id = item.id
        do {
            let report: @Sendable (String, Double?) -> Void = { stage, fraction in
                Task { await self.stage(id, stage, fraction) }
            }
            let outcome: IngestOutcome
            if let asset, let libraryWorker {
                outcome = try await libraryWorker.renderProxies(for: asset, report: report)
            } else {
                outcome = try await worker.process(path: path, report: report)
            }
            var note = outcome.note
            if note == nil, !item.copiesSomething, item.destinationPath != nil { note = "Already in the destination, not copied again." }
            set(item, .done(note))
        } catch let skipped as IngestSkipped {
            set(item, .done(skipped.reason))
        } catch {
            set(item, .failed("Copied and checked, but " + error.localizedDescription.prefix(1).lowercased()
                              + error.localizedDescription.dropFirst()))
        }
    }

    // MARK: Progress

    private func set(_ item: TransferItem, _ phase: Phase) {
        progress.phases[item.id] = phase
        publish(force: phase.isFinished)
    }

    private func note(_ id: String, _ message: String) {
        progress.current = message
        publish(force: true)
    }

    private func stage(_ id: String, _ stage: String, _ fraction: Double?) {
        guard progress.phases[id]?.isFinished == false else { return }
        progress.phases[id] = .processing(stage, fraction)
        publish()
    }

    private func isCopyingOrChecking(_ id: String) -> Bool {
        switch progress.phases[id] {
        case .copying, .checking: return true
        default: return false
        }
    }

    private var reportedWork: [String: Int64] = [:]

    private func recordTransferProgress(_ id: String, to bytes: Int64, size: Int64) {
        let before = reportedWork[id] ?? 0
        guard bytes > before else { return }
        reportedWork[id] = bytes
        progress.workDone += bytes - before
        if isCopyingOrChecking(id) {
            progress.phases[id] = bytes <= size ? .copying(Double(bytes) / Double(size))
                : .checking(Double(bytes - size) / Double(size))
        }
        publish()
    }

    private func publish(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastPublished) > 0.25 else { return }
        lastPublished = now
        let elapsed = now.timeIntervalSince(started)
        if elapsed > 2, progress.workDone > 0 {
            let rate = Double(progress.workDone) / elapsed
            progress.bytesPerSecond = rate / 2  // work counts each byte twice
            let left = Double(progress.bytesTotal * 2 - progress.workDone)
            progress.secondsLeft = max(left / rate, 0)
        }
        onProgress(progress)
    }

    private func runOffPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            // Copying blocks, so it has a thread of its own rather than one of Swift's few shared ones.
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try work() }) }
        }
    }
}
