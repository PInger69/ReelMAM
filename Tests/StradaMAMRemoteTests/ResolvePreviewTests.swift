#if os(macOS)
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import GRDB
import ImageIO
import Testing
import StradaMAMCore
@testable import StradaMAMMedia
@testable import StradaMAMRemote

@Suite struct ProxyLinkTests {
    @Test func aLinkRecordSitsBesideItsProxyAndReadsBackUnchanged() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("sam-link-test-" + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let proxy = folder.appendingPathComponent("BTU_A001_12020458_C001.mov").path
        let link = ProxyLink(projectID: "3E2FFB33-2AFA-4730-8E5C-7D036035A819", assetID: UUID().uuidString,
                             sourcePath: "/Volumes/SAM/BTU/12-02-2026/CAM01/BTU_A001_12020458_C001.braw",
                             sourceFileName: "BTU_A001_12020458_C001.braw", sourceBytes: 731_000_000_000,
                             sourceFingerprint: "fingerprint", sourceRevision: "sr1-abc", proxyFileName: "BTU_A001_12020458_C001.mov",
                             preset: ProxyPreset.remoteHEVC.rawValue, colorManaged: true, width: 8224, height: 5376,
                             durationFrames: 14064, startTimecode: "15:55:54:04", recorded: Date(timeIntervalSince1970: 1_797_000_000))
        try link.write(besideProxy: proxy)
        let url = ProxyLink.url(forProxy: proxy)
        #expect(url.lastPathComponent == "BTU_A001_12020458_C001.mov.sam-link.json")
        #expect(try ProxyLink.read(url) == link)
    }
}

@Suite struct ResolvePreviewTests {
    @Test func resolveUsesVerifiedCameraAndContainerColorMetadata() throws {
        var asset = Asset(sourcePath: "/offline/Camera.mov")
        func probe(primaries: String? = nil, transfer: String? = nil) throws -> FFProbeResult {
            var stream = ["codec_type":"video"]
            stream["color_primaries"] = primaries
            stream["color_transfer"] = transfer
            let object: [String: Any] = ["streams":[stream], "format": [String:String]()]
            return try FFProbeResult(json: JSONSerialization.data(withJSONObject: object))
        }
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: asset, probe: probe()) == "unmanaged")
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: asset, probe: probe(primaries: "bt709", transfer: "bt709")) == "Rec.709 (Scene)")
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: asset, probe: probe(primaries: "bt2020", transfer: "arib-std-b67")) == "Rec.2100 HLG")
        #expect(throws: ResolvePreviewError.self) {
            _ = try ResolvePreviewEncoder.inputColorSetting(for: asset, probe: probe(primaries: "bt2020"))
        }
        asset.colorSpace = "ITU_R_2020/-/-/com.apple.rec2020.apple-log"
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: asset, probe: probe()) == "apple-log")
        asset.colorSpace = "-/-/-/com.apple.apple-wide-gamut.apple-log"
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: asset, probe: probe()) == "apple-log-2")
        asset.formatName = "Sony X-OCN XT"
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: asset, probe: probe()) == "camera-raw")
        // Blackmagic RAW is camera RAW too, by catalogued format or by extension, so its proxy is Rec.709 like X-OCN's.
        var blackmagic = Asset(sourcePath: "/Volumes/SAM/BTU/12-02-2026/CAM01/BTU_A001_12020458_C001.braw")
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: blackmagic, probe: probe()) == "camera-raw")
        blackmagic = Asset(sourcePath: "/offline/Camera.mov")
        blackmagic.formatName = "Blackmagic RAW"
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: blackmagic, probe: probe()) == "camera-raw")
    }

    @Test func proResRAWUsesNominalClockAndExactSamplesWithNativeMetadata() throws {
        var asset = Asset(sourcePath: "/offline/Phone.mov", videoCodec: "prores_raw", width: 4224, height: 2240,
                          frameRate: FrameRate(480, 19), durationFrames: 602, colorSpace: "Native camera metadata")
        asset.fingerprint = "staged-fingerprint"
        let probe = try FFProbeResult(json: Data(#"""
            {"streams":[{"codec_type":"video","codec_name":"prores_raw","codec_tag_string":"aprh","r_frame_rate":"24/1",
                         "avg_frame_rate":"274560/11441","nb_frames":"572","color_transfer":"linear",
                         "tags":{"timecode":"12:34:37:00"}}],"format":{}}
            """#.utf8))
        let corrected = MediaLibrary.applyContainerTiming(to: asset, from: probe)
        #expect(corrected.frameRate == .fps24)
        #expect(corrected.durationFrames == 572)
        #expect(corrected.startTimecode.description == "12:34:37:00")
        #expect(corrected.colorSpace == asset.colorSpace)
        #expect(corrected.editorSourceRevision == asset.editorSourceRevision)
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: corrected, probe: probe) == "camera-raw")
    }

    @Test func untaggedHEVCUsesNominalTimingWhenThePictureDurationAgrees() throws {
        var asset = Asset(sourcePath: "/offline/Phone.mov", container: "mov", videoCodec: "hevc",
                          frameRate: FrameRate(600, 19), durationFrames: 1114, audioChannels: 4,
                          colorSpace: "ITU_R_2020/ITU_R_2100_HLG/ITU_R_2020")
        asset.fingerprint = "staged-fingerprint"
        func probe(duration: String, timecode: String? = nil) throws -> FFProbeResult {
            var stream: [String: Any] = ["codec_type":"video", "codec_name":"hevc", "codec_tag_string":"hvc1",
                                          "r_frame_rate":"30/1", "nb_frames":"1058", "duration":duration,
                                          "color_primaries":"bt2020", "color_transfer":"arib-std-b67"]
            if let timecode { stream["tags"] = ["timecode":timecode] }
            let data = try JSONSerialization.data(withJSONObject: ["streams":[stream], "format":[String:String]()])
            return try FFProbeResult(json: data)
        }
        let input = try probe(duration: "35.268750")
        let corrected = MediaLibrary.applyContainerTiming(to: asset, from: input)
        #expect(MediaLibrary.needsContainerTimingProbe(asset))
        #expect(!MediaLibrary.needsContainerTimingProbe(corrected))
        #expect(corrected.frameRate == .fps30)
        #expect(corrected.durationFrames == 1058)
        #expect(corrected.startTimecode.description == "00:00:00:00")
        #expect(corrected.audioChannels == asset.audioChannels)
        #expect(corrected.colorSpace == asset.colorSpace)
        #expect(corrected.editorSourceRevision == asset.editorSourceRevision)
        #expect(try ResolvePreviewEncoder.inputColorSetting(for: corrected, probe: input) == "Rec.2100 HLG")
        #expect(MediaLibrary.applyContainerTiming(to: asset, from: try probe(duration: "35.5")) == asset)
        #expect(MediaLibrary.applyContainerTiming(to: asset, from: try probe(duration: "35.268750", timecode: "12:13:14:00")) == asset)
    }

    @Test func untaggedMOVReusesAValidatedProxyWithTheSameBasename() throws {
        let tools = try #require(FFmpegTools.locate())
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(newID())
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Phone.mov")
        let managed = root.appendingPathComponent("managed")
        func ffmpeg(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tools.ffmpeg)
            p.arguments = ["-v","error","-nostdin","-n"] + args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            let check1 = p.terminationStatus == 0  // a local keeps #require compiling with older Xcode
            try #require(check1)
        }
        try ffmpeg(["-f","lavfi","-i","color=blue:size=320x240:rate=25","-f","lavfi","-i","sine=r=48000","-t","0.4",
                    "-map","0:v","-map","1:a","-c:v","libx264","-c:a","pcm_s24le",source.path])
        let probe = try tools.probe(path: source.path)
        #expect(probe.timecodeString == nil)
        var asset = try #require(probe.asset(path: source.path))
        asset.fingerprint = SourceFingerprint.compute(path: source.path)
        let revision = try #require(asset.editorSourceRevision)
        let output = ResolvePreviewEncoder.editorialProxyURL(for: asset, root: managed, revision: revision,
                                                               colorProfile: ResolvePreviewEncoder.unmanagedColorProfile)
        #expect(output.lastPathComponent == source.lastPathComponent)
        try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ffmpeg(["-i",source.path,"-c:v","libx265","-threads","1","-x265-params","pools=1","-tag:v","hvc1","-c:a","copy",
                    "-timecode","00:00:00:00","-metadata",ProxyMetadataKey.assetID + "=" + asset.id,
                    "-metadata",ProxyMetadataKey.sourceRevision + "=" + revision,
                    "-metadata",ProxyMetadataKey.editorialColorProfile + "=" + ResolvePreviewEncoder.unmanagedColorProfile,
                    "-movflags","use_metadata_tags",output.path])
        let encoder = ResolvePreviewEncoder()
        #expect(throws: ResolvePreviewError.self) {
            _ = try encoder.make(for: asset, managedRoot: managed, tools: tools, readInPlace: true)
        }
        let proxy = try encoder.make(for: asset, managedRoot: managed, tools: tools)
        #expect(proxy.path == output.path)
        #expect(proxy.status == .ready)
        #expect(SourceFingerprint.compute(path: source.path) == asset.fingerprint)
    }

    @Test func fourFrameResolveRemuxPreservesPictureOrderAndAudio() throws {
        struct Packet: Decodable, Equatable {
            let pts, dts, duration: Int
            let data_hash: String
        }
        struct Probe: Decodable { let packets: [Packet] }

        let tools = try #require(FFmpegTools.locate())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let picture = root.appendingPathComponent("Rendered.mov")
        let source = root.appendingPathComponent("OriginalAudio.mov")
        let output = root.appendingPathComponent("Packaged.mov")
        let timecode = "15:18:14:00"
        try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-f","lavfi","-i","testsrc2=size=320x180:rate=24",
            "-frames:v","4","-an","-c:v","libx265","-x265-params","bframes=2:b-adapt=0:pools=1:log-level=error",
            "-tag:v","hvc1","-video_track_timescale","12288","-timecode",timecode,
            "-movflags","+negative_cts_offsets",picture.path])
        try tools.run(tools.ffmpeg, ["-v","error","-nostdin","-n","-f","lavfi","-i","sine=sample_rate=48000:duration=0.05",
            "-c:a","aac","-ac","2",source.path])
        var asset = Asset(sourcePath: source.path, frameRate: .fps24, durationFrames: 4,
                          startTimecodeFrames: try #require(Timecode(timecode, rate: .fps24)).frames, audioChannels: 2)
        asset.fingerprint = "four-frame-render-fixture"
        let revision = try #require(asset.editorSourceRevision)

        func packets(_ url: URL) throws -> [Packet] {
            let data = try tools.run(tools.ffprobe, ["-v","error","-select_streams","v:0","-show_packets","-show_data_hash",
                "SHA256","-of","json",url.path])
            return try JSONDecoder().decode(Probe.self, from: data).packets
        }
        let rendered = try packets(picture)
        #expect(rendered.map(\.pts) == [0,1536,1024,512])
        #expect(rendered.map(\.dts) == [0,512,1024,1536])

        try ResolvePreviewEncoder.packageEditorialPicture(picture, original: source, output: output, asset: asset,
            revision: revision, colorProfile: ResolvePreviewEncoder.editorialColorProfile, tools: tools)
        let packaged = try packets(output)
        #expect(packaged.map(\.pts) == rendered.map(\.pts))
        #expect(packaged.map(\.dts) == [-1024,-512,0,512])
        #expect(packaged.map(\.duration) == [512,512,512,512])
        #expect(packaged.map(\.data_hash) == rendered.map(\.data_hash))
        let final = try tools.probe(path: output.path)
        let finalAsset = try #require(final.asset(path: output.path))
        #expect(ProxyVerifier.mismatch(source: asset, proxy: finalAsset) == nil)
        #expect(final.videoStream?.avg_frame_rate == "24/1")
        #expect(final.embeddedAssetID == asset.id && final.embeddedSourceRevision == revision)

        func audio(_ url: URL) throws -> Data {
            try tools.run(tools.ffmpeg, ["-v","error","-i",url.path,"-map","0:a:0","-f","s16le","-"])
        }
        let originalAudio = try audio(source)
        #expect(!originalAudio.isEmpty)
        #expect(try audio(output) == originalAudio)
    }

    @Test func failedPreviewRetryIsAtomicAndScopedToAnIdleHostProject() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(newID())
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let managed = root.appendingPathComponent("Managed")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)
        let registryDirectory = root.appendingPathComponent("Registry")
        let registry = try StudioProjects(directory: registryDirectory, studio: Catalog.inMemory())
        let project = try registry.create(name: "Project", customer: "")
        let other = try registry.create(name: "Other project", customer: "")
        try registry.addFolder(source, to: project.id)
        try registry.setPreviewRoot(managed, project: project.id)
        let ledger = try DatabaseQueue(path: registryDirectory.appendingPathComponent("Projects.sqlite").path)

        func clip(_ name: String) -> Asset {
            var asset = Asset(sourcePath: source.appendingPathComponent(name + ".mov").path)
            asset.fingerprint = "fixed-revision-" + name
            return asset
        }
        let selected = clip("Selected"), sibling = clip("Sibling"), ready = clip("Ready")
        func record(_ asset: Asset, projectID: String, state: String) throws {
            try ledger.write { db in
                try db.execute(sql: "INSERT INTO previewJob(projectID,assetID,revision,root,state,detail) VALUES (?,?,?,?,?,?)",
                               arguments: [projectID,asset.id,"previous-revision",managed.path,state,"previous detail"])
            }
        }
        try record(selected, projectID: project.id, state: "failed")
        try record(sibling, projectID: project.id, state: "failed")
        try record(ready, projectID: project.id, state: "ready")
        try record(selected, projectID: other.id, state: "running")

        func retry(_ clips: [Asset], name: String = "Project", output: String? = nil) throws -> Int {
            let plan = ProjectPreviews.FailedRetry(projectName: name, assetIDs: clips.map(\.id), sourcePaths: [source.path])
            return try ledger.write { db in
                try ProjectPreviews.queueFailedRetries(db, projectID: project.id, root: output ?? managed.path, clips: clips, retry: plan)
            }
        }
        func state(_ asset: Asset, projectID: String) throws -> String? {
            try ledger.read { db in
                try String.fetchOne(db, sql: "SELECT state FROM previewJob WHERE projectID=? AND assetID=?",
                                    arguments: [projectID,asset.id])
            }
        }
        #expect(throws: ProjectPreviews.FailedRetry.Invalid.self) { try retry([selected]) }
        #expect(try state(selected, projectID: project.id) == "failed")
        try ledger.write { db in
            try db.execute(sql: "UPDATE previewJob SET state='failed' WHERE projectID=?", arguments: [other.id])
        }
        #expect(throws: ProjectPreviews.FailedRetry.Invalid.self) { try retry([selected,ready]) }
        #expect(throws: ProjectPreviews.FailedRetry.Invalid.self) { try retry([selected], name: "project") }
        #expect(throws: ProjectPreviews.FailedRetry.Invalid.self) { try retry([selected], output: source.path) }
        #expect(try state(selected, projectID: project.id) == "failed")
        #expect(try retry([selected]) == 1)
        #expect(try state(selected, projectID: project.id) == "queued")
        #expect(try state(sibling, projectID: project.id) == "failed")
        #expect(try state(ready, projectID: project.id) == "ready")
        #expect(try state(selected, projectID: other.id) == "failed")
    }

    #if compiler(>=6.2)
    @Test func stagingLargeSourcesKeepsMemoryBounded() async {
        // A separate process makes its peak independent of concurrent media and AI tests.
        await #expect(processExitsWith: .success) {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(newID())
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: root) }
            let source = root.appendingPathComponent("Memory.mxf")
            let size: Int64 = (128 << 20) + 1
            guard fm.createFile(atPath: source.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let writer = try FileHandle(forWritingTo: source)
            try writer.truncate(atOffset: UInt64(size))
            try writer.close()
            var asset = Asset(sourcePath: source.path, fileSize: size, width: 1920, height: 1080, durationFrames: 1)
            asset.fingerprint = SourceFingerprint.compute(path: source.path)
            var before = rusage(), after = rusage()
            guard getrusage(RUSAGE_SELF, &before) == 0 else { throw CocoaError(.featureUnsupported) }
            // Stop at the first probe, after both checksum passes. No decoder or camera media is required.
            let stopAtProbe = FFmpegTools(ffmpeg: "/usr/bin/false", ffprobe: "/usr/bin/false")
            do {
                _ = try autoreleasepool {
                    try ResolvePreviewEncoder().make(for: asset, managedRoot: root.appendingPathComponent("proxies"), tools: stopAtProbe)
                }
                throw ResolvePreviewError("Staging test did not reach the expected probe error.")
            } catch MediaError.ffmpegFailed("exit code 1") {}
            guard getrusage(RUSAGE_SELF, &after) == 0, after.ru_maxrss - before.ru_maxrss < 64 << 20 else {
                throw ResolvePreviewError("Copying and verifying 128 MiB grew resident memory by more than 64 MiB.")
            }
        }
    }
    #endif

    // Model a restart between atomic publication of the movie and registration in the catalog.
    @Test func verifiedMovieIsReusedAndBoundToItsSourceRevision() async throws {
        let tools = try #require(FFmpegTools.locate())
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let media = root.appendingPathComponent("media")
        let managed = root.appendingPathComponent("proxies")
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        func ffmpeg(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tools.ffmpeg)
            p.arguments = ["-v","error","-nostdin","-y"] + args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            let check2 = p.terminationStatus == 0  // a local keeps #require compiling with older Xcode
            try #require(check2)
        }
        let source = media.appendingPathComponent("Shot.mxf")
        try ffmpeg(["-f","lavfi","-i","color=blue:size=320x240:rate=25","-f","lavfi","-i","sine=r=48000","-t","0.40",
                    "-map","0:v","-map","1:a","-c:v","mpeg2video","-pix_fmt","yuv422p","-c:a","pcm_s24le",
                    "-timecode","01:00:00:00",source.path])
        let catalogRoot = root.appendingPathComponent("registry")
        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: catalogRoot, studio: studio)
        let project = try registry.create(name: "Show", customer: "")
        try registry.addFolder(media, to: project.id)
        let catalog = try registry.catalog(project.id)
        var raw = try #require(tools.probe(path: source.path).asset(path: source.path))
        raw.fingerprint = SourceFingerprint.compute(path: source.path)
        raw.formatName = "Sony X-OCN ST"
        let asset = try catalog.save(raw)
        let revision = try #require(asset.editorSourceRevision)
        let cameraPosterPath = root.appendingPathComponent("camera-poster.jpg")
        try ffmpeg(["-i",source.path,"-frames:v","1",cameraPosterPath.path])
        let cameraPoster = try Data(contentsOf: cameraPosterPath)
        try catalog.savePoster(cameraPoster, for: asset)
        let output = ResolvePreviewEncoder.editorialProxyURL(for: asset, root: managed, revision: revision)
        try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        func stage(_ tag: String, colorProfile: String = ResolvePreviewEncoder.editorialColorProfile) throws {
            // Make the editorial picture visually distinct so the poster must come from the proxy.
            try ffmpeg(["-i",source.path,"-map","0:v:0","-map","0:a","-vf","drawbox=color=red:t=fill","-c:v","libx265","-threads","1",
                        "-x265-params","pools=1:colorprim=bt709:transfer=bt709:colormatrix=bt709",
                        "-tag:v","hvc1","-c:a","copy","-timecode",asset.startTimecode.description,
                        "-color_primaries","bt709","-color_trc","bt709","-colorspace","bt709",
                        "-metadata",ProxyMetadataKey.assetID + "=" + asset.id,"-metadata",ProxyMetadataKey.sourceRevision + "=" + tag,
                        "-metadata",ProxyMetadataKey.editorialColorProfile + "=" + colorProfile,
                        "-movflags","use_metadata_tags",output.path])
        }
        func submitAndWait() async throws -> PreviewProgress {
            let count = try registry.previews.enqueue(project: project.id, assetID: asset.id, root: managed.path, registry: registry)
            let check3 = count == 1  // a local keeps #require compiling with older Xcode
            try #require(check3)
            for _ in 0..<300 {
                let status = try registry.previews.status(project.id)
                if status.queued + status.running == 0 { return status }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw URLError(.timedOut)
        }
        try stage("different-revision")
        let failed = try await submitAndWait()
        #expect(failed.failed == 1)
        #expect(try catalog.proxies(forAsset: asset.id).isEmpty)
        try stage(revision, colorProfile: "unknown")
        #expect(try await submitAndWait().failed == 1)
        #expect(try catalog.proxies(forAsset: asset.id).isEmpty)
        #expect(try catalog.poster(for: asset.id) == cameraPoster)
        try stage(revision)
        let success = try await submitAndWait()
        #expect(success.ready == 1, Comment(rawValue: success.detail ?? "expected ready proxy"))
        #expect(try catalog.proxies(forAsset: asset.id).first?.path == output.path)
        #expect(try catalog.hasPoster(for: asset))
        let grants = try GrantStore()
        let editor = try grants.invite(name: "Editor", projectID: project.id, projectRole: .editor)
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: SymmetricKey(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [managed.path], delivery: .off, audit: audit)
        api.projects = registry
        let response = api.handle(HTTPRequest(method: "GET", path: "/v1/assets/" + asset.id + "/poster",
                                               headers: ["authorization": "Bearer " + editor.token]), peer: "qa")
        guard response.status == 200, case .data(let publishedPoster) = response.body else { throw URLError(.badServerResponse) }
        let old = try posterRGBA(cameraPoster), replacement = try posterRGBA(publishedPoster)
        #expect(Int(old[2]) > Int(old[0]) + 100)
        #expect(Int(replacement[0]) > Int(replacement[2]) + 100)
        #expect(try registry.previews.enqueue(project: project.id, assetID: nil, root: managed.path, registry: registry) == 0)
    }

    private func posterRGBA(_ jpeg: Data) throws -> [UInt8] {
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var color = [UInt8](repeating: 0, count: 4)
        let drew = color.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drew else { throw CocoaError(.fileReadCorruptFile) }
        return color
    }
}
#endif

@Suite struct NewFootageWatchTests {
    @Test func theWatchRootIsTheProjectFolderAndNeverAWholeVolume() {
        #expect(NewFootageWatch.watchRoot(for: ["/Volumes/SAM/BTU/11-04-2026/CAM01", "/Volumes/SAM/BTU/iPhones/CAM IVAN",
                                                "/Volumes/SAM/BTU/11-04-2026/CAM02/Batch-11-17-26"]) == "/Volumes/SAM/BTU")
        #expect(NewFootageWatch.watchRoot(for: ["/Volumes/SAM/BTU/11-04-2026/CAM01"]) == "/Volumes/SAM/BTU/11-04-2026/CAM01")
        #expect(NewFootageWatch.watchRoot(for: ["/Volumes/SAM/BTU/CAM01", "/Volumes/SAM/Other/CAM01"]) == nil)
        #expect(NewFootageWatch.watchRoot(for: ["/Volumes/SAM/BTU", "/Volumes/XR/Accelerant"]) == nil)
        #expect(NewFootageWatch.watchRoot(for: ["/Users/sam/Movies/Clips"]) == nil)
        #expect(NewFootageWatch.watchRoot(for: []) == nil)
    }
}
