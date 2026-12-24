#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import StradaMAMCore

struct HostProjectBatch: Decodable {
    let projectID: String
    let projectName: String
    let sourcePaths: [String]
    let proxyRoot: String
    let rescanPaths: [String]?
    let retryAssetIDs: [String]?
    let recoveredClips: [RecoveredClipProof]?
    let conformMedia: [ManagedConformMedia]?
    let faceScan: Bool?
    let clockCorrections: [Clock]?

    /// A measured correction for one clip; the name guards against a mistaken identifier.
    struct Clock: Decodable { let assetID, fileName: String; let seconds: Double }

    struct Progress: Encodable, Equatable {
        var stage = "validating"
        var source: String?
        var sourceState: String?
        var discovered: Int?
        var listed: Int?
        var scanned = 0
        var queued: Int?
        var recovered: Int?
        var corrected: Int?
        var error: String?
    }

    struct Invalid: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static func read(_ url: URL) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        var volume = statfs()
        guard fstat(descriptor, &info) == 0, fstatfs(descriptor, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & (S_IWGRP | S_IWOTH) == 0,
              let data = try file.read(upToCount: 65_537), (1...65_536).contains(data.count) else {
            throw Invalid("Use a small, user-owned batch plan on this Mac.")
        }
        return data
    }

    static func onWorkspace(_ path: String, _ workspace: String, writable: Bool = false) throws -> URL {
        let mount = "/Volumes/" + workspace
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let fm = FileManager.default
        var volume = statfs()
        guard path.hasPrefix(mount + "/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              url.path.hasPrefix(mount + "/"), url.resolvingSymlinksInPath().path == url.path,
              statfs(url.path, &volume) == 0,
              name(volume.f_mntonname) == mount, name(volume.f_mntfromname) == "ATMOS:" + workspace,
              (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              writable ? fm.isWritableFile(atPath: url.path) : fm.isReadableFile(atPath: url.path) else {
            throw Invalid("Use an existing \(writable ? "writable" : "readable") folder inside mounted \(workspace): \(path)")
        }
        return url
    }

    private static func name<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private func expectedProject(in registry: StudioProjects) throws -> StudioProject {
        let project = try registry.project(projectID)
        guard project.name == projectName else { throw Invalid("The project name in the batch plan does not match S.A.M.") }
        return project
    }

    private func verifyConformFile(_ url: URL, sha256 expected: String) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw ManagedConformError.unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { throw ManagedConformError.unavailable }
        var digest = SHA256(), count: Int64 = 0
        while true {
            try Task.checkCancellation()
            let read = try HostQuiesce.during { try autoreleasepool { () -> Int in
                guard let bytes = try file.read(upToCount: 4 << 20), !bytes.isEmpty else { return 0 }
                digest.update(data: bytes)
                return bytes.count
            } }
            if read == 0 { break }
            count += Int64(read)
        }
        guard fstat(fd, &after) == 0, count == before.st_size, after.st_size == before.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              digest.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
            throw ManagedConformError.unavailable
        }
    }

    func correctClocks(_ clocks: [Clock], in registry: StudioProjects) throws -> Int {
        _ = try expectedProject(in: registry)
        let catalog = try registry.catalog(projectID)
        for clock in clocks {
            guard let clip = try catalog.asset(id: clock.assetID), clip.fileName == clock.fileName, MasterAudio.usesClock(clip),
                  clock.seconds.isFinite, clock.seconds != 0, abs(clock.seconds) < 86_400 else {
                throw Invalid("A clip in the timecode correction list does not match S.A.M.: \(clock.fileName)")
            }
        }
        for clock in clocks { try catalog.setClockCorrection(assetID: clock.assetID, seconds: clock.seconds, by: "S.A.M.") }
        registry.backupManagedProject(projectID)
        return clocks.count
    }

    private func recordRepairs(in registry: StudioProjects, paths: [String], output: URL) throws -> Int {
        let catalog = try registry.catalog(projectID)
        let project = try expectedProject(in: registry)
        let registered = Set(try registry.sources(projectID).map(\.path))
        guard project.managedPreviewRoot == output.path, Set(paths).isSubset(of: registered),
              try !registry.isScanning(projectID) else { throw Invalid("Use the project's existing mounted source and proxy folders.") }
        for item in try registry.projects() {
            let queue = try registry.previews.status(item.id)
            guard queue.queued + queue.running == 0 else { throw Invalid("Wait for the preview queue to finish before applying repairs.") }
        }
        func verifiedCamera(_ id: String) throws -> Asset {
            guard let asset = try catalog.asset(id: id), let fingerprint = asset.fingerprint,
                  paths.contains(where: { asset.sourcePath.hasPrefix($0 + "/") }),
                  URL(fileURLWithPath: asset.sourcePath).resolvingSymlinksInPath().path == asset.sourcePath,
                  SourceFingerprint.compute(path: asset.sourcePath) == fingerprint else {
                throw Invalid("A selected camera file is offline or has changed.")
            }
            return asset
        }
        let conformRoot = output.deletingLastPathComponent().appendingPathComponent("Conform Media", isDirectory: true).path
        var checked = Set<String>()
        for proof in conformMedia ?? [] {
            guard retryAssetIDs?.contains(proof.assetID) == true else { throw ManagedConformError.invalid }
            let camera = try verifiedCamera(proof.assetID)
            let url = try proof.verifiedURL(for: camera)
            let parent = try Self.onWorkspace(url.deletingLastPathComponent().path, "SAM_CACHE")
            guard parent.path == conformRoot + "/" + proof.sha256 else { throw ManagedConformError.invalid }
            if checked.insert(url.path).inserted { try verifyConformFile(url, sha256: proof.sha256) }
        }
        for proof in recoveredClips ?? [] {
            let incomplete = try verifiedCamera(proof.partialAssetID)
            let complete = try verifiedCamera(proof.recoveredAssetID)
            guard incomplete.fingerprint == proof.partialFingerprint, complete.fingerprint == proof.recoveredFingerprint,
                  try catalog.proxies(forAsset: complete.id).contains(where: {
                      $0.status == .ready && $0.mismatch == nil && $0.path.hasPrefix(output.path + "/") &&
                      FileManager.default.isReadableFile(atPath: $0.path)
                  }) else { throw Invalid("The complete recovery clip or its verified proxy is unavailable.") }
        }
        try catalog.recordManagedConformMedia(conformMedia ?? [])
        for proof in recoveredClips ?? [] { try catalog.recordRecoveredClip(proof) }
        return recoveredClips?.count ?? 0
    }

    func run(in registry: StudioProjects, progress: inout Progress, report: (Progress) throws -> Void) async throws {
        guard UUID(uuidString: projectID) != nil, !projectName.isEmpty, (1...32).contains(sourcePaths.count) else {
            throw Invalid("Provide the project UUID, its exact name and between one and 32 source folders.")
        }
        _ = try expectedProject(in: registry)
        let originals = try sourcePaths.map { try Self.onWorkspace($0, "SAM") }
        let output = try Self.onWorkspace(proxyRoot, "SAM_CACHE", writable: true)
        let paths = originals.map(\.path)
        guard Set(paths).count == paths.count else { throw Invalid("Each source folder may appear once in the batch plan.") }
        if let rescanPaths, !Set(rescanPaths).isSubset(of: Set(paths)) {
            throw Invalid("A folder marked for rescanning must be one of the selected sources.")
        }
        if recoveredClips != nil || conformMedia != nil {
            guard rescanPaths?.isEmpty != false, !(recoveredClips ?? []).isEmpty || !(conformMedia ?? []).isEmpty else {
                throw Invalid("Use an explicit recovery proof and leave the rescan list empty.")
            }
            progress.stage = "verifying repairs"
            try report(progress)
            progress.recovered = try recordRepairs(in: registry, paths: paths, output: output)
            if retryAssetIDs == nil {
                registry.backupManagedProject(projectID)
                progress.stage = "recovered"
                try report(progress)
                return
            }
        }
        if let retryAssetIDs {
            guard rescanPaths?.isEmpty != false else {
                throw Invalid("Remove rescan paths from a failed-preview retry plan.")
            }
            let retry = ProjectPreviews.FailedRetry(projectName: projectName, assetIDs: retryAssetIDs, sourcePaths: paths)
            progress.stage = "queuing failed previews"
            try report(progress)
            progress.queued = try registry.previews.enqueue(project: projectID, assetID: nil, root: output.path,
                                                            registry: registry, includeMountedMOV: true, retry: retry)
            progress.stage = "queued"
            try report(progress)
            return
        }
        progress.stage = "adding sources"
        try report(progress)
        let results = try registry.addFolders(originals, to: projectID)
        if let failure = results.first(where: { $0.status == "failed" }) {
            throw Invalid("\(failure.path): \(failure.message)")
        }
        try registry.setPreviewRoot(output, project: projectID)
        for path in paths {
            try Task.checkCancellation()
            _ = try expectedProject(in: registry)
            _ = try Self.onWorkspace(path, "SAM")
            guard let source = try registry.sources(projectID).first(where: { $0.path == path }) else { throw ProjectError.missing }
            if let rescanPaths, !rescanPaths.contains(path), source.status == "Complete" || source.status == "No supported media found" {
                progress.scanned += 1
                try report(progress)
                continue
            }
            progress.stage = "scanning"
            progress.source = path
            progress.sourceState = source.status
            progress.discovered = nil
            progress.listed = nil
            try report(progress)
            if source.status != "Scanning" {
                for attempt in 0...2 {
                    do {
                        try registry.startScan(project: projectID, sourceID: source.id)
                        break
                    } catch ProjectError.busy where attempt < 2 {
                        try await Task.sleep(for: .seconds(1))
                    }
                }
            }
            while true {
                try Task.checkCancellation()
                guard let active = try registry.sources(projectID).first(where: { $0.id == source.id }) else { throw ProjectError.missing }
                let previous = progress
                progress.sourceState = active.status
                progress.discovered = active.discovered
                progress.listed = active.listed
                if progress != previous { try report(progress) }
                if active.status == "Complete" || active.status == "No supported media found" {
                    progress.scanned += 1
                    try report(progress)
                    break
                }
                guard active.status == "Scanning" else { throw Invalid("\(path): \(active.status)") }
                try await Task.sleep(for: .seconds(2))
            }
        }
        _ = try expectedProject(in: registry)
        for path in paths { _ = try Self.onWorkspace(path, "SAM") }
        _ = try Self.onWorkspace(output.path, "SAM_CACHE", writable: true)
        progress.stage = "queuing previews"
        progress.source = nil
        progress.sourceState = nil
        progress.discovered = nil
        progress.listed = nil
        try report(progress)
        progress.queued = try registry.previews.enqueue(project: projectID, assetID: nil, root: output.path,
                                                        registry: registry, includeMountedMOV: true)
        progress.stage = "queued"
        try report(progress)
    }
}

extension RemoteHub {
    /// Used only by the host app at process launch. It never creates a browser or API session.
    public func runHostProjectBatch(planURL: URL) async throws {
        let data = try HostProjectBatch.read(planURL)
        let statusURL = planURL.appendingPathExtension("status.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var progress = HostProjectBatch.Progress()
        // Reserve the one-use plan before decoding it or mutating the project.
        try encoder.encode(progress).write(to: statusURL, options: .withoutOverwriting)
        func report(_ state: HostProjectBatch.Progress) throws {
            try encoder.encode(state).write(to: statusURL, options: .atomic)
        }
        do {
            let plan = try JSONDecoder().decode(HostProjectBatch.self, from: data)
            if let clocks = plan.clockCorrections {
                guard !clocks.isEmpty, plan.sourcePaths.isEmpty, plan.rescanPaths == nil, plan.retryAssetIDs == nil,
                      plan.recoveredClips == nil, plan.conformMedia == nil, plan.faceScan == nil else {
                    throw HostProjectBatch.Invalid("Use a separate batch plan for timecode corrections.")
                }
                progress.corrected = try plan.correctClocks(clocks, in: projects)
                progress.stage = "corrected"
                try report(progress)
            } else if plan.faceScan == true {
                guard plan.sourcePaths.isEmpty, plan.rescanPaths == nil, plan.retryAssetIDs == nil,
                      plan.recoveredClips == nil, plan.conformMedia == nil else {
                    throw HostProjectBatch.Invalid("Use a separate batch plan for the face scan.")
                }
                let root = try HostProjectBatch.onWorkspace(plan.proxyRoot, "SAM_CACHE")
                let started = try startHostProjectFaces(projectID: plan.projectID, expectedName: plan.projectName, proxyRoot: root.path)
                progress.stage = started ? "face scan started" : "face scan already running"
                try report(progress)
            } else {
                try await plan.run(in: projects, progress: &progress, report: report)
            }
        } catch {
            progress.stage = "failed"
            progress.error = error.localizedDescription
            try? report(progress)
            throw error
        }
    }
}
#endif
