import Foundation
#if canImport(ImageIO)
import ImageIO
#endif
#if os(macOS)
import QuickLookThumbnailing
#endif
import StradaMAMCore

/// Ingest, proxy generation and source recall — the operations the app drives.
///
/// On a Mac everything Apple's frameworks can open goes through `NativeMedia`. FFmpeg is
/// optional: when it is installed it handles the remaining formats, and when it is not,
/// those formats are still catalogued.
public struct MediaLibrary: Sendable {
    public let catalog: Catalog
    /// Present only when FFmpeg is installed.
    public let tools: FFmpegTools?
    /// Folder that holds generated proxies and thumbnails.
    public var storageRoot: String
    public var naming: ProxyNaming
    /// Render pipelines to try, fastest first. A pipeline that fails for a format is skipped
    /// for later clips of that format.
    public var pipelines: [RenderPipeline]
    private let pipelineMemory = PipelineMemory()

    public init(catalog: Catalog, tools: FFmpegTools?, storageRoot: String,
                naming: ProxyNaming = .sameName, pipelines: [RenderPipeline]) {
        self.catalog = catalog
        self.tools = tools
        self.storageRoot = storageRoot
        self.naming = naming
        self.pipelines = pipelines.isEmpty ? [.software] : pipelines
    }

    /// How many proxies to render at once. Hardware encoders are shared between jobs, so this
    /// is deliberately modest; it is a starting point to tune against measured speed.
    public static var recommendedConcurrentRenders: Int {
        switch ProcessInfo.processInfo.activeProcessorCount {
        case ...8: return 2
        case ...12: return 3
        default: return 4
        }
    }

    /// Overrides where proxies are written, e.g. a large volume; thumbnails stay in `storageRoot`.
    public var proxyFolder: String?
    public var proxyRoot: String { proxyFolder ?? storageRoot + "/Proxies" }

    public func thumbnailDirectory(forAssetID id: String) -> String { storageRoot + "/Thumbnails/" + id }

    // MARK: Probing

    private struct ProbeResult {
        var asset: Asset?
        var embeddedAssetID: String?
        var vendorHint: String?
    }

    private static func hasNominalClock(_ rate: FrameRate) -> Bool {
        rate.denominator == 1 || (rate.denominator == 1001 && [24000, 30000, 48000, 60000, 120000].contains(rate.numerator))
    }

    private static func isHEVCWithShortSampleTiming(_ asset: Asset) -> Bool {
        asset.container?.lowercased() == "mov" && asset.videoCodec == "hevc" && !hasNominalClock(asset.frameRate)
            && asset.startTimecodeFrames == 0 && !asset.dropFrame
    }

    package static func needsContainerTimingProbe(_ asset: Asset) -> Bool {
        asset.videoCodec == "prores_raw" || isHEVCWithShortSampleTiming(asset)
    }

    package static func applyContainerTiming(to asset: Asset, from probe: FFProbeResult) -> Asset {
        guard needsContainerTimingProbe(asset), let stream = probe.videoStream,
              let nominal = stream.r_frame_rate.flatMap(FrameRate.init(string:)),
              let frames = stream.nb_frames.flatMap(Int.init), frames > 0 else { return asset }
        if asset.videoCodec == "prores_raw" {
            guard stream.codec_name == "prores_raw" || ["aprn", "aprh"].contains(stream.codec_tag_string ?? "") else { return asset }
        } else {
            guard stream.codec_name == "hevc", probe.timecodeString == nil, hasNominalClock(nominal),
                  let duration = stream.duration.flatMap(Double.init), duration.isFinite, duration > 0,
                  abs(duration * nominal.fps - Double(frames)) <= 1 else { return asset }
        }
        // minFrameDuration reports the shortest MOV sample, which can vary by one clock tick.
        // Use the container's nominal clock and exact sample count while keeping the native camera tags.
        var updated = asset
        updated.frameRateNum = nominal.numerator
        updated.frameRateDen = nominal.denominator
        updated.durationFrames = frames
        if let code = probe.timecodeString.flatMap({ Timecode($0, rate: nominal) }) {
            updated.startTimecodeFrames = code.frames
            updated.dropFrame = code.dropFrame
        }
        return updated
    }

    /// Reads a file's technical metadata natively where possible, otherwise through FFmpeg.
    private func probe(path: String) async -> ProbeResult {
        #if os(macOS)
        if NativeMedia.canOpen(path: path), let native = try? await NativeMedia.probe(path: path) {
            var asset = native.asset
            var embeddedID = native.embeddedAssetID
            // Proxies written by FFmpeg store the ID where only FFmpeg's reader finds it.
            if (embeddedID == nil || Self.needsContainerTimingProbe(asset)), let tools,
               let ff = try? await Self.offload({ try tools.probe(path: path) }) {
                embeddedID = embeddedID ?? ff.embeddedAssetID
                // Some QuickTime files expose embedded artwork as a picture track.
                if let probed = ff.mediaAsset(path: path), probed.mediaKind != asset.mediaKind {
                    asset = probed
                } else {
                    asset = Self.applyContainerTiming(to: asset, from: ff)
                }
            }
            return ProbeResult(asset: asset, embeddedAssetID: embeddedID)
        }
        #endif
        guard let tools, let probe = try? await Self.offload({ try tools.probe(path: path) }) else {
            return ProbeResult()
        }
        return ProbeResult(asset: probe.mediaAsset(path: path), embeddedAssetID: probe.embeddedAssetID,
                           vendorHint: probe.vendorHint)
    }

    /// Runs blocking work (an FFmpeg process) off the Swift concurrency thread pool.
    private static func offload<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    // MARK: Ingest

    /// Every importable media file under a folder (or the file itself), skipping hidden files.
    public static func mediaFiles(at path: String) -> [String] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return [] }
        func isMedia(_ p: String) -> Bool {
            FormatIdentity.isImage(p) || FormatIdentity.importableExtensions.contains((p as NSString).pathExtension.lowercased())
        }
        guard isDirectory.boolValue else { return isMedia(path) ? [path] : [] }
        guard let enumerator = FileManager.default.enumerator(atPath: path) else { return [] }
        var files: [String] = []
        for case let relative as String in enumerator {
            let name = (relative as NSString).lastPathComponent
            if name.hasPrefix(".") { continue }
            if isMedia(relative) { files.append(path + "/" + relative) }
        }
        return files.sorted()
    }

    /// Probes a file and adds it to the catalog. Re-importing a known path updates it in place.
    ///
    /// Nothing is rejected for its size, frame rate or codec. A file whose essence cannot be
    /// decoded (camera RAW such as Blackmagic RAW, Sony X-OCN, ARRIRAW, REDCODE) is still
    /// identified and catalogued with whatever the container reveals.
    @discardableResult
    public func importFile(at path: String) async throws -> Asset {
        let ext = (path as NSString).pathExtension
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
        #if canImport(ImageIO)
        if FormatIdentity.isImage(path) {
            guard let image = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any] else {
                throw MediaError.noVideoStream(path)
            }
            var asset = Asset(sourcePath: path, fileSize: size, decodePath: .avFoundation, container: ext.lowercased(),
                              width: properties[kCGImagePropertyPixelWidth as String] as? Int ?? 0,
                              height: properties[kCGImagePropertyPixelHeight as String] as? Int ?? 0,
                              formatName: ext.uppercased() + " image")
            asset.detectedMediaKind = .image
            asset.fingerprint = SourceFingerprint.compute(path: path)
            return try catalog.save(asset)
        }
        #endif
        let probed = await probe(path: path)
        if let id = probed.embeddedAssetID { throw MediaError.isOwnProxy(assetID: id) }
        let fingerprint = SourceFingerprint.compute(path: path)
        if var asset = probed.asset {
            if asset.fileSize == 0 { asset.fileSize = size }
            asset.fingerprint = fingerprint
            return try catalog.save(MXFPictureDescriptor.enriched(SonyMXFMetadata.enriched(asset)))
        }
        // The container could not be read at all, or exposes no picture stream.
        guard FormatIdentity.importableExtensions.contains(ext.lowercased()) else { throw MediaError.noVideoStream(path) }
        let identity = FormatIdentity.identify(fileExtension: ext, canDecode: false, vendor: probed.vendorHint)
        var asset = Asset(sourcePath: path, fileSize: size, decodePath: identity.decodePath,
                          container: ext.lowercased(), formatName: identity.name, scan: .unknown)
        asset.fingerprint = fingerprint
        asset.detectedMediaKind = asset.mediaKind
        return try catalog.save(MXFPictureDescriptor.enriched(SonyMXFMetadata.enriched(asset)))
    }

    // MARK: Missing originals

    /// Gives a fingerprint to every reachable original that does not have one yet — clips
    /// catalogued before fingerprints existed, or while their volume was slow to respond —
    /// so they can still be found after a later move. Returns how many were added.
    @discardableResult
    public func backfillFingerprints() throws -> Int {
        var added = 0
        for var asset in try catalog.allAssets() where asset.fingerprint == nil {
            guard let fingerprint = SourceFingerprint.compute(path: asset.sourcePath) else { continue }
            asset.fingerprint = fingerprint
            try catalog.save(asset)
            added += 1
        }
        return added
    }

    /// Clips whose original file is not where the catalog says it is.
    public func offlineAssets() throws -> [Asset] {
        try catalog.allAssets().filter { !FileManager.default.fileExists(atPath: $0.sourcePath) }
    }

    /// Re-finds originals whose volume is mounted again under a different name — common with
    /// SMB and other network shares (`/Volumes/Media` one day, `/Volumes/Media-1` the next).
    /// The same relative path is tried on every mounted volume and confirmed by content.
    @discardableResult
    public func remapRemountedVolumes(volumesRoot: String = "/Volumes") throws -> [Asset] {
        let missing = try offlineAssets()
        guard !missing.isEmpty else { return [] }
        let mounted = ((try? FileManager.default.contentsOfDirectory(atPath: volumesRoot)) ?? [])
            .filter { !$0.hasPrefix(".") }
        var found: [Asset] = []
        for asset in missing {
            let candidates = VolumeRemapper.candidates(for: asset.sourcePath, volumesRoot: volumesRoot,
                                                       mountedVolumes: mounted)
            for candidate in candidates where FileManager.default.fileExists(atPath: candidate) {
                // Without a stored fingerprint, fall back to an exact size match.
                let size = ((try? FileManager.default.attributesOfItem(atPath: candidate))?[.size] as? NSNumber)?.int64Value
                let same = asset.fingerprint.map { $0 == SourceFingerprint.compute(path: candidate) } ?? (size == asset.fileSize)
                guard same else { continue }
                found.append(try catalog.save(asset.relocated(to: candidate)))
                break
            }
        }
        return found
    }

    /// Looks under a folder for originals that have moved or been renamed and points their
    /// clips at the new location. Matching is by content, so the name does not matter.
    /// Returns the clips that were found.
    @discardableResult
    public func locateMissingSources(under folder: String) throws -> [Asset] {
        let missing = try offlineAssets().filter { $0.fingerprint != nil }
        guard !missing.isEmpty else { return [] }
        var bySize: [Int64: [Asset]] = [:]
        for asset in missing {
            if let size = asset.fingerprint.flatMap(SourceFingerprint.size(of:)) { bySize[size, default: []].append(asset) }
        }
        var found: [Asset] = []
        var claimed = Set<String>()
        // A file that already belongs to another clip (an identical copy imported separately)
        // is not a candidate: matching it would hand the wrong clip's identity over.
        let owned = Set(try catalog.allAssets().map(\.sourcePath))
        for file in Self.mediaFiles(at: folder) where !owned.contains(file) {
            let size = ((try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.int64Value ?? -1
            // Only files of exactly the right size are worth hashing.
            guard let candidates = bySize[size], let fingerprint = SourceFingerprint.compute(path: file),
                  let match = candidates.first(where: { $0.fingerprint == fingerprint && !claimed.contains($0.id) })
            else { continue }
            claimed.insert(match.id)
            found.append(try catalog.save(match.relocated(to: file)))
        }
        return found
    }

    // MARK: Proxies

    /// Renders a proxy that carries the source's timecode, reel name and catalog ID.
    ///
    /// Tries each pipeline in order and falls back when one cannot handle the clip, so a proxy
    /// is always produced when the format is decodable at all. The finished file is read back
    /// and compared with its source; the record notes the pipeline, its speed and any mismatch.
    @discardableResult
    public func makeProxy(for asset: Asset, preset: ProxyPreset,
                          progress: (@Sendable (Double) -> Void)? = nil) async throws -> ProxyRecord {
        guard asset.mediaKind == .video, asset.decodePath.canRender else { throw MediaError.decoderUnavailable(asset.formatName) }
        // Keep earlier exports intact, even when a proxy is regenerated or both apps render it.
        let revision = UUID().uuidString
        let path = naming.catalogPath(for: asset, root: proxyRoot, preset: preset, revision: revision)
        var record = ProxyRecord(id: revision, assetID: asset.id, path: path, preset: preset, status: .rendering)
        try catalog.save(record)

        let formatKey = "\(asset.videoCodec ?? "?")|\(asset.container ?? "?")|\(preset.rawValue)"
        let candidates = pipelines
            .map { ProxyRenderPlan(asset: asset, preset: preset, outputPath: path, pipeline: $0) }
            .filter { $0.isApplicable && isAvailable($0.pipeline) && !pipelineMemory.hasFailed($0.pipeline, for: formatKey) }
        var lastError: Error = candidates.isEmpty && tools == nil
            ? MediaError.ffmpegNotFound
            : MediaError.ffmpegFailed("no render pipeline available")
        for plan in candidates {
            let started = Date()
            do {
                try await render(plan, progress: progress)
                let elapsed = max(Date().timeIntervalSince(started), 0.001)
                // Read the finished file back and confirm it is interchangeable with its source.
                let rendered = await probe(path: path).asset
                record.mismatch = rendered.map { ProxyVerifier.mismatch(source: asset, proxy: $0) }
                    ?? "the rendered file could not be read back"
                record.status = record.mismatch == nil ? .ready : .failed
                record.pipeline = plan.pipeline
                record.speed = asset.durationSeconds > 0 ? asset.durationSeconds / elapsed : nil
                if record.mismatch != nil { try? FileManager.default.removeItem(atPath: path) }
                guard try catalog.publish(record, for: asset) else {
                    throw IngestProblem("The original changed while its proxy was rendering.")
                }
                return record
            } catch let problem as IngestProblem {
                try? FileManager.default.removeItem(atPath: path)
                record.status = .failed
                record.mismatch = problem.localizedDescription
                try? catalog.save(record)
                throw problem
            } catch {
                lastError = error
                pipelineMemory.markFailed(plan.pipeline, for: formatKey)
            }
        }
        try? FileManager.default.removeItem(atPath: path)
        record.status = .failed
        try? catalog.save(record)
        throw lastError
    }

    private func isAvailable(_ pipeline: RenderPipeline) -> Bool {
        if pipeline.usesFFmpeg { return tools != nil }
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    private func render(_ plan: ProxyRenderPlan, progress: (@Sendable (Double) -> Void)?) async throws {
        if plan.pipeline == .native {
            #if os(macOS)
            // Write under a temporary name so a half-written proxy is never mistaken for a finished one.
            var partial = plan
            partial.outputPath = plan.outputPath + ".partial.mov"
            do {
                try await NativeMedia.renderProxy(partial, progress: progress)
                try? FileManager.default.removeItem(atPath: plan.outputPath)
                try FileManager.default.moveItem(atPath: partial.outputPath, toPath: plan.outputPath)
            } catch {
                try? FileManager.default.removeItem(atPath: partial.outputPath)
                throw error
            }
            return
            #else
            throw MediaError.ffmpegFailed("the native pipeline needs macOS")
            #endif
        }
        guard let tools else { throw MediaError.ffmpegNotFound }
        try await Self.offload { try tools.render(plan, progress: progress) }
    }

    // MARK: Subclips

    /// The file name a subclip of a clip is given: the clip's name, then the range's timecodes.
    public static func subclipFileName(for asset: Asset, inFrame: Int, outFrame: Int) -> String {
        func compact(_ frame: Int) -> String {
            asset.timecode(atFrame: frame).description
                .replacingOccurrences(of: ":", with: "").replacingOccurrences(of: ";", with: "")
        }
        let base = (asset.fileName as NSString).deletingPathExtension
        return "\(base)_\(compact(inFrame))-\(compact(outFrame)).mov"
    }

    /// `path` if nothing is there, otherwise the same name with " 2", " 3" … before the extension.
    public static func unusedPath(_ path: String) -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return path }
        let ext = (path as NSString).pathExtension
        let stem = (path as NSString).deletingPathExtension
        var number = 2
        while fm.fileExists(atPath: "\(stem) \(number).\(ext)") { number += 1 }
        return "\(stem) \(number).\(ext)"
    }

    /// Copies a marked range of a camera original into a file of its own, without re-encoding.
    /// Returns the path written.
    @discardableResult
    public func exportSubclip(of asset: Asset, inFrame: Int, outFrame: Int, intoFolder folder: String,
                              progress: (@Sendable (Double) -> Void)? = nil) async throws -> String {
        guard asset.decodePath == .avFoundation else { throw MediaError.decoderUnavailable(asset.formatName) }
        // Never replace a file that is already there: two cameras can share a clip name and
        // timecode, and an earlier export may be in use. A taken name gets a number instead.
        let path = Self.unusedPath(folder + "/" + Self.subclipFileName(for: asset, inFrame: inFrame, outFrame: outFrame))
        #if os(macOS)
        // Written under a temporary name, so a failed export leaves nothing that looks finished.
        let partial = path + ".partial.mov"
        try? FileManager.default.removeItem(atPath: partial)
        do {
            try await NativeMedia.exportRange(of: asset, inFrame: inFrame, outFrame: outFrame, to: partial, progress: progress)
            try FileManager.default.moveItem(atPath: partial, toPath: path)
        } catch {
            try? FileManager.default.removeItem(atPath: partial)
            throw error
        }
        return path
        #else
        throw MediaError.ffmpegFailed("subclip export needs macOS")
        #endif
    }

    /// Prefer a usable verified proxy for playback and analysis, falling back to the native source.
    public func playablePath(for asset: Asset) -> String? {
        let fm = FileManager.default
        if let proxy = try? catalog.proxies(forAsset: asset.id).first(where: { proxy in
            guard proxy.status == .ready, proxy.mismatch == nil else { return false }
            let file = URL(fileURLWithPath: proxy.path).resolvingSymlinksInPath()
            return fm.isReadableFile(atPath: file.path)
                && (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }) {
            return proxy.path
        }
        return asset.decodePath == .avFoundation && fm.fileExists(atPath: asset.sourcePath) ? asset.sourcePath : nil
    }

    @discardableResult
    public func makeThumbnails(for asset: Asset, count: Int = 12, in outputDirectory: String? = nil) async throws -> [String] {
        let directory = outputDirectory ?? thumbnailDirectory(forAssetID: asset.id)
        let playable = playablePath(for: asset)
        let paths = try await writeThumbnailFrames(for: asset, count: count, directory: directory, playable: playable)
        if outputDirectory == nil, asset.isImage || playable == nil || playable == asset.sourcePath,
           let first = paths.first, let data = try? Data(contentsOf: URL(fileURLWithPath: first)) {
            try? catalog.savePoster(data, for: asset)
        }
        return paths
    }

    private func writeThumbnailFrames(for asset: Asset, count: Int, directory: String, playable: String?) async throws -> [String] {
        guard asset.mediaKind != .audio else { return [] }
        #if canImport(ImageIO)
        if asset.isImage {
            return try await Self.offload {
                let sourceURL = URL(fileURLWithPath: asset.sourcePath)
                let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                               kCGImageSourceCreateThumbnailWithTransform: true,
                               kCGImageSourceThumbnailMaxPixelSize: 640] as CFDictionary
                guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return [] }
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                let path = directory + "/still.jpg"
                let data = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
                else { return [] }
                CGImageDestinationAddImage(destination, image, nil)
                guard CGImageDestinationFinalize(destination) else { return [] }
                try (data as Data).write(to: URL(fileURLWithPath: path), options: .atomic)
                return [path]
            }
        }
        #endif
        #if os(macOS)
        if let playable {
            let paths = try await NativeMedia.writeThumbnails(
                mediaPath: playable, durationSeconds: asset.durationSeconds, count: count, to: directory)
            if !paths.isEmpty { return paths }
        }
        #endif
        let mediaPath = playable ?? asset.sourcePath
        guard asset.decodePath.canRender || mediaPath != asset.sourcePath else {
            throw MediaError.decoderUnavailable(asset.formatName)
        }
        guard let tools else { throw MediaError.ffmpegNotFound }
        let duration = asset.durationSeconds
        return try await Self.offload {
            try tools.writeThumbnails(mediaPath: mediaPath, durationSeconds: duration, count: count, to: directory)
        }
    }

    /// A real frame for the browser catalog. A Quick Look file icon is never used as footage.
    public func makeCatalogPoster(for asset: Asset, allowQuickLook: Bool = true) async -> Data? {
        guard asset.mediaKind != .audio else { return nil }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        if let frames = try? await writeThumbnailFrames(for: asset, count: 1, directory: temp.path, playable: asset.sourcePath),
           let first = frames.first, let jpeg = try? Data(contentsOf: URL(fileURLWithPath: first)), !jpeg.isEmpty {
            return jpeg
        }
        #if os(macOS)
        guard allowQuickLook else { return nil }
        let request = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: asset.sourcePath),
            size: CGSize(width: 480, height: 270), scale: 1, representationTypes: .thumbnail)
        guard let result = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request),
              result.type == .thumbnail else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, result.cgImage, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
        #else
        return nil
        #endif
    }

    public func thumbnails(forAssetID id: String) -> [String] {
        let directory = thumbnailDirectory(forAssetID: id)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0.hasSuffix(".jpg") }.sorted().map { directory + "/" + $0 }
    }

    // MARK: Source recall

    /// Given any media file — typically a proxy that has been through Premiere, Resolve or
    /// Final Cut — finds the high-resolution source it stands for.
    public func source(forFileAt path: String) async throws -> SourceResolution {
        var clue = MediaClue(path: path)
        let probed = await probe(path: path)
        clue.embeddedAssetID = probed.embeddedAssetID
        if let found = probed.asset {
            clue.startTimecodeFrames = found.startTimecodeFrames
            clue.durationFrames = found.durationFrames
            clue.reelName = found.reelName
        }
        return try SourceResolver(catalog: catalog).resolve(clue)
    }

    public struct TimelineRelink: Sendable {
        public var document: TimelineDocument
        public var resolutions: [(reference: TimelineMediaReference, resolution: SourceResolution)]
        /// The timeline with proxy paths replaced by source paths, ready for online / conform.
        public var relinkedText: String
        public var unresolvedCount: Int { resolutions.filter { $0.resolution.asset == nil }.count }
    }

    /// Reads a Premiere XML, Resolve / Final Cut FCPXML or EDL and maps every clip back to its source.
    /// - Parameter pathMappings: translates paths written on the editor's computer (Windows
    ///   drive letters, Linux mount points) back to this Mac before matching.
    public func relinkTimeline(text: String, pathMappings: [PathMapping] = [],
                               manifest: EditorProxyManifest? = nil) throws -> TimelineRelink? {
        guard let document = TimelineDocument(text: text) else { return nil }
        let resolver = SourceResolver(catalog: catalog)
        var byReference: [TimelineMediaReference: SourceResolution] = [:]
        for reference in document.references {
            var clue = reference.clue
            if let path = clue.path {
                clue.path = PathMapping.toMac(path, using: pathMappings)
                if let manifest, manifest.version == 1 {
                    let matches = manifest.matches(proxyPath: path, mappedPath: clue.path)
                    if matches.count == 1, let match = matches.first,
                       let asset = try catalog.asset(id: match.assetID),
                       match.originalFingerprint == nil || match.originalFingerprint == asset.fingerprint {
                        byReference[reference] = .found(asset, .exportManifest)
                        continue
                    }
                    if !matches.isEmpty {
                        byReference[reference] = .notFound
                        continue
                    }
                }
                // File names are taken from the last component whichever slash the editor's computer uses.
                clue.fileName = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
            }
            byReference[reference] = try resolver.resolve(clue)
        }
        for (reference, resolution) in byReference {
            guard case let .found(asset, evidence) = resolution else { continue }
            do {
                byReference[reference] = .found(try catalog.finishingAsset(asset), evidence)
            } catch is ManagedConformError {
                byReference[reference] = .notFound
            }
        }
        return TimelineRelink(
            document: document,
            resolutions: document.references.map { ($0, byReference[$0] ?? .notFound) },
            relinkedText: document.relinked { byReference[$0]?.asset })
    }
}

/// Remembers which pipelines failed for which formats, so a batch does not retry them per clip.
private final class PipelineMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var failed: Set<String> = []

    func hasFailed(_ pipeline: RenderPipeline, for format: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return failed.contains(pipeline.rawValue + "|" + format)
    }

    func markFailed(_ pipeline: RenderPipeline, for format: String) {
        lock.lock()
        failed.insert(pipeline.rawValue + "|" + format)
        lock.unlock()
    }
}

/// Limits how many jobs run at once; waiting jobs start in the order they asked.
public actor JobLimiter {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int) {
        available = max(limit, 1)
    }

    public func acquire() async {
        if available > 0 {
            available -= 1
        } else {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    public func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}
