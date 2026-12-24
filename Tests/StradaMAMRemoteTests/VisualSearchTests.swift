#if os(macOS)
import CryptoKit
import Foundation
import GRDB
import Testing
import StradaMAMCore
import StradaMAMMedia
@testable import StradaMAMRemote

@Suite struct VisualSearchTests {
    private struct FixtureDelivery: ProxyDeliveryProvider {
        func state(for proxy: ProxyRecord, asset: Asset) -> ProxyDeliveryState { .ready(path: proxy.path) }
    }

    private func vector(_ x: Float, _ y: Float) -> Data {
        var values = [Float](repeating: 0, count: ComfyEmbeddingClient.dimension)
        values[0] = x
        values[1] = y
        return values.withUnsafeBytes { Data($0) }
    }

    private func addIndexedClip(
        _ filename: String, to catalog: Catalog, proxyURL: URL, frames: [(Int, Data)],
        thumbnail: Data, durationFrames: Int = 120, complete: Bool = true
    ) throws -> Asset {
        let asset = try catalog.save(Asset(sourcePath: "/offline/" + filename, width: 320, height: 180,
                                           durationFrames: durationFrames, startTimecodeFrames: 24 * 3600))
        let proxy = ProxyRecord(assetID: asset.id, path: proxyURL.path, preset: .remoteHEVC, status: .ready)
        try catalog.save(proxy)
        let roots = [RemoteAPI.canonical(proxyURL.deletingLastPathComponent().path)]
        let record = try catalog.db.read { try ProxyRecord.fetchOne($0, key: proxy.id) }
        let saved = try #require(record)
        let resolved = try IndexedProxy.resolve(saved, in: catalog, roots: roots)
        let item = try #require(resolved)
        try catalog.db.write { db in
            try db.execute(sql: "INSERT INTO visualGeneration (proxyID, revision, model, nextFrame, complete) VALUES (?,?,?,?,?)",
                           arguments: [proxy.id, item.revision, ComfyEmbeddingClient.model, asset.durationFrames, complete])
            for (frame, values) in frames {
                try db.execute(sql: "INSERT INTO visualSample (proxyID, frame, vector, thumbnail) VALUES (?,?,?,?)",
                               arguments: [proxy.id, frame, values, thumbnail])
            }
        }
        return asset
    }

    private func colorFixture(_ color: String, movie: URL, thumbnail: URL, duration: Int = 12, stereoMeter: Bool = false) throws -> Data {
        let ffmpeg = try #require(FFmpegTools.locate()).ffmpeg
        func run(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-hide_banner", "-loglevel", "error", "-nostdin"] + args
            try process.run()
            process.waitUntilExit()
            let check1 = process.terminationStatus == 0  // a local keeps #require compiling with older Xcode
            try #require(check1)
        }
        var movieInput = ["-f", "lavfi", "-i", "color=\(color):size=320x180:rate=24:duration=\(duration)"]
        if stereoMeter {
            let halves = "lt(t,\(duration / 2))"
            movieInput += ["-f", "lavfi", "-i",
                           "aevalsrc='if(\(halves),.94,.002)*sin(2*PI*440*t)|if(\(halves),.003,.78)*sin(2*PI*550*t)':s=48000:d=\(duration):c=stereo",
                           "-c:a", "aac", "-b:a", "192k"]
        } else {
            movieInput.append("-an")
        }
        try run(movieInput + ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                              "-movflags", "+faststart", movie.path])
        try run(["-i", movie.path, "-frames:v", "1", thumbnail.path])
        return try Data(contentsOf: thumbnail)
    }

    @Test func acceptsOnlyPrivateWorkerOrigins() throws {
        #expect(try ComfyWorkerEndpoint(" http://localhost:8188/ ") == .local)
        for address in ["http://10.1.0.40:8188", "https://192.168.2.7", "http://172.31.0.3",
                        "http://[::1]:8188", "https://[fd00::2]:8443", "http://100.64.1.2"] {
            #expect(try ComfyWorkerEndpoint(address).url.absoluteString == address)
        }
        for address in ["", "file:///tmp/worker", "http://8.8.8.8", "http://example.org", "http://172.32.1.2",
                        "http://[2001:db8::1]", "http://10.1.0.2/?x=1", "http://10.1.0.2#token",
                        "http://user@10.1.0.2", "http://10.1.0.2/path", "http://10.1.0.2:65536"] {
            #expect(throws: ComfyWorkerEndpoint.AddressError.self) { try ComfyWorkerEndpoint(address) }
        }
    }

    @Test func emptyIndexDoesNotNeedComfy() throws {
        let catalog = try Catalog.inMemory()
        let service = VisualSearchService(catalog: catalog)
        #expect(try service.search("yellow hats", proxyRoots: []).message == "No visual moments indexed yet.")
        #expect(try service.indexPass(proxyRoots: []).contains("Waiting"))
    }

    @Test func finishedClipsAreNotReadAgainOnEveryPass() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try Catalog.inMemory()
        let service = VisualSearchService(catalog: catalog)
        let file = directory.appendingPathComponent("done.mov")
        try Data("fixture".utf8).write(to: file)
        _ = try addIndexedClip("done.mov", to: catalog, proxyURL: file, frames: [(0, vector(1, 0))], thumbnail: Data("t".utf8))
        let start = Date()
        func indexed(after seconds: TimeInterval) throws -> Int {
            // The host makes a new service for each project on each pass.
            try service.inCatalog(catalog).indexPass(proxyRoots: [directory.path], maxBatches: 8,
                                                     now: start.addingTimeInterval(seconds)).indexed
        }
        #expect(try indexed(after: 0) == 1)
        // With the file gone, only a pass that reads storage can notice.
        try FileManager.default.removeItem(at: file)
        #expect(try indexed(after: 60) == 1)
        #expect(try indexed(after: VisualSearchService.recheckSeconds + 1) == 0)
        // An index that was reset is never skipped.
        try Data("fixture".utf8).write(to: file)
        try catalog.db.write { try $0.execute(sql: "UPDATE visualGeneration SET complete = 0") }
        #expect(try indexed(after: 60) == 0)
    }

    @Test func visualIndexAndSearchUseTheAuthorizedProjectCatalog() throws {
        enum Verification: Error { case sampleFixture }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let studio = try Catalog.inMemory()
        let hub = try RemoteHub(directory: directory.path, catalog: studio, provider: FixtureDelivery(),
                                verifyVisualProxy: { _, _ in throw Verification.sampleFixture })
        let project = try hub.projects.create(name: "Footage", customer: "")
        let other = try hub.projects.create(name: "Private", customer: "")
        let managed = directory.appendingPathComponent("Managed Previews")
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try hub.projects.setPreviewRoot(managed, project: project.id)
        let catalog = try hub.projects.catalog(project.id)
        let clip = try catalog.save(Asset(sourcePath: "/offline/scene.mov", width: 1920, height: 1080, durationFrames: 24))
        let proxyURL = managed.appendingPathComponent("scene.mov")
        try Data("fixture".utf8).write(to: proxyURL)
        let proxy = ProxyRecord(assetID: clip.id, path: proxyURL.path, preset: .remoteHEVC, status: .ready)
        try catalog.save(proxy)
        #expect(try hub.indexVisualCatalogs(proxyRoot: directory.appendingPathComponent("Studio Proxies").path)
            .message.contains("1 could not be sampled"))
        let count = try catalog.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM visualGeneration") }
        let studioCount = try studio.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM visualGeneration") }
        #expect(count == 1 && studioCount == 0)

        let member = try hub.grants.invite(name: "Editor", projectID: project.id, projectRole: .editor)
        _ = try hub.grants.lockInitials(id: member.grant.id, "ED")
        let api = RemoteAPI(catalog: studio, grants: hub.grants, proxyRoots: [], delivery: .off, audit: hub.audit,
                            visual: hub.visual)
        api.projects = hub.projects
        func get(_ path: String) -> HTTPResponse {
            api.handle(HTTPRequest(method: "GET", path: path, query: ["q":"yellow hats"],
                                   headers: ["authorization":"Bearer " + member.token]), peer: "test")
        }
        let response = get("/v1/p/" + project.id + "/visual-search")
        #expect(response.status == 200)
        if case .data(let data) = response.body {
            let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(result["message"] as? String == "No visual moments indexed yet.")
        } else {
            Issue.record("Expected project visual search JSON")
        }
        #expect(get("/v1/p/" + other.id + "/visual-search").status == 403)
    }

    @Test func similarUsesIndexedFramesWithoutTheWorkerAndRespectsProjectScope() throws {
        struct Reply: Decodable {
            struct Moment: Decodable {
                let assetID: String
                let seconds: Double
                let timecode: String
                let thumbnail: Data
            }
            let message: String
            let moments: [Moment]
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let studio = try Catalog.inMemory()
        let worker = try ComfyWorkerEndpoint("http://127.0.0.1:1")
        let hub = try RemoteHub(directory: directory.path, catalog: studio, provider: FixtureDelivery(), workerEndpoint: worker)
        let project = try hub.projects.create(name: "Footage", customer: "")
        let other = try hub.projects.create(name: "Private", customer: "")
        let catalog = try hub.projects.catalog(project.id)
        let otherCatalog = try hub.projects.catalog(other.id)
        let managed = directory.appendingPathComponent("Managed Previews")
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        try hub.projects.setPreviewRoot(managed, project: project.id)
        try hub.projects.setPreviewRoot(managed, project: other.id)

        let first = vector(1, 0), second = vector(0, 1), related = vector(0.6, 0.8)
        let poster = Data("fixture thumbnail".utf8)
        func add(_ filename: String, to target: Catalog, frames: [(Int, Data)], complete: Bool = true) throws -> (Asset, URL) {
            let url = managed.appendingPathComponent(filename)
            try Data("fixture proxy".utf8).write(to: url)
            let asset = try addIndexedClip(filename, to: target, proxyURL: url, frames: frames,
                                           thumbnail: poster, complete: complete)
            return (asset, url)
        }
        let (reference, referenceFile) = try add("reference.mov", to: catalog, frames: [(0, first), (48, second)])
        let (early, _) = try add("early.mov", to: catalog, frames: [(24, first)])
        let (late, lateFile) = try add("late.mov", to: catalog, frames: [(72, second)])
        let (weaker, _) = try add("related.mov", to: catalog, frames: [(96, related)])
        let (unindexed, _) = try add("pending.mov", to: catalog, frames: [(72, second)], complete: false)
        let (privateClip, _) = try add("private.mov", to: otherCatalog, frames: [(72, second)])
        let bin = Bin(name: "Current bin")
        try catalog.save(bin)
        try catalog.add(assetIDs: [reference.id, weaker.id], toBin: bin.id)

        let member = try hub.grants.invite(name: "Editor", projectID: project.id, projectRole: .editor)
        _ = try hub.grants.lockInitials(id: member.grant.id, "ED")
        let api = RemoteAPI(catalog: studio, grants: hub.grants, proxyRoots: [], delivery: .off, audit: hub.audit,
                            visual: hub.visual)
        api.projects = hub.projects
        let path = "/v1/p/" + project.id + "/visual-search"
        func get(_ path: String, _ query: [String: String], authorized: Bool = true) -> HTTPResponse {
            api.handle(HTTPRequest(method: "GET", path: path, query: query,
                                   headers: authorized ? ["authorization": "Bearer " + member.token] : [:]), peer: "test")
        }
        func result(_ query: [String: String]) throws -> Reply {
            let response = get(path, query)
            guard response.status == 200, case .data(let data) = response.body else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(Reply.self, from: data)
        }
        let query = ["similar": reference.id, "at": "1.8"]
        let hits = try result(query).moments
        #expect(hits.map(\.assetID) == [late.id, weaker.id])
        let firstHit = try #require(hits.first)
        #expect(firstHit.seconds == 3 && firstHit.timecode == "01:00:03:00" && firstHit.thumbnail == poster)
        #expect(try result(["similar": reference.id, "at": "0"]).moments.first?.assetID == early.id)
        #expect(try result(query.merging(["bin": bin.id]) { _, value in value }).moments.map(\.assetID) == [weaker.id])
        #expect(try result(["similar": unindexed.id, "at": "0"]).moments.isEmpty)
        #expect(try result(["similar": privateClip.id, "at": "0"]).moments.isEmpty)
        #expect(get(path, query, authorized: false).status == 401)
        #expect(get("/v1/p/" + other.id + "/visual-search", query).status == 403)
        #expect(get(path, ["similar": reference.id, "at": "-1"]).status == 400)
        #expect(get(path, ["similar": reference.id, "at": "nan"]).status == 400)
        #expect(get(path, query.merging(["q": "yellow hats"]) { _, value in value }).status == 400)

        try Data("changed without reindexing".utf8).write(to: lateFile)
        #expect(try result(query).moments.map(\.assetID) == [weaker.id])
        try Data("changed without reindexing".utf8).write(to: referenceFile)
        let stale = try result(query)
        #expect(stale.moments.isEmpty && !stale.message.isEmpty)
    }

    @Test func posterBackfillUsesPreviouslyRegisteredProxyWithAnOfflineOriginal() async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: directory) }
        let managed = directory.appendingPathComponent("Managed Previews")
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)
        let cameraPoster = try colorFixture("blue", movie: directory.appendingPathComponent("original-fixture.mp4"),
                                            thumbnail: directory.appendingPathComponent("camera.jpg"))
        let proxyFile = managed.appendingPathComponent("proxy.mp4")
        _ = try colorFixture("red", movie: proxyFile, thumbnail: directory.appendingPathComponent("graded.jpg"))
        let hub = try RemoteHub(directory: directory.appendingPathComponent("Host").path,
                                catalog: Catalog.inMemory(), provider: FixtureDelivery())
        let project = try hub.projects.create(name: "Existing proxy", customer: "")
        try hub.projects.setPreviewRoot(managed, project: project.id)
        let catalog = try hub.projects.catalog(project.id)
        var original = Asset(sourcePath: directory.appendingPathComponent("offline-original.mov").path,
                             width: 320, height: 180, durationFrames: 288)
        original.fingerprint = "older-project-camera-fingerprint"
        let clip = try catalog.save(original)
        try catalog.savePoster(cameraPoster, for: clip)
        let proxy = ProxyRecord(assetID: clip.id, path: proxyFile.path, preset: .remoteHEVC, status: .ready)
        try catalog.save(proxy)
        #expect(try catalog.browserPoster(for: clip.id, inProject: true) == cameraPoster)

        _ = try await hub.indexPendingPosters(proxyRoot: managed.path)
        let poster = try catalog.browserPoster(for: clip.id, inProject: true)
        #expect(poster != nil && poster != cameraPoster)
        #expect(try catalog.poster(for: clip.id) == cameraPoster)
    }

    // Opt-in localhost browser fixture. Write path + ".done" to close the server when checking is complete.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_TEST_SIMILAR_INVITE"] != nil))
    func similarBrowserFixture() async throws {
        let invite = try #require(ProcessInfo.processInfo.environment["SAM_TEST_SIMILAR_INVITE"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let managed = directory.appendingPathComponent("Managed Previews")
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let studio = try Catalog.inMemory()
        let worker = try ComfyWorkerEndpoint("http://127.0.0.1:1")
        let hub = try RemoteHub(directory: directory.path, catalog: studio, provider: FixtureDelivery(), workerEndpoint: worker)
        let project = try hub.projects.create(name: "Similar Shots Fixture", customer: "")
        try hub.projects.setPreviewRoot(managed, project: project.id)
        let catalog = try hub.projects.catalog(project.id)
        let fixtures: [(String, String, [(Int, Data)])] = [
            ("Reference", "red", [(0, vector(1, 0)), (48, vector(0, 1))]),
            ("EarlyMatch", "red", [(24, vector(1, 0))]),
            ("LateMatch", "blue", [(72, vector(0, 1))])
        ]
        for (name, color, frames) in fixtures {
            let movie = managed.appendingPathComponent(name + ".mp4")
            let jpeg = try colorFixture(color, movie: movie, thumbnail: directory.appendingPathComponent(name + ".jpg"))
            _ = try addIndexedClip(name + ".mov", to: catalog, proxyURL: movie, frames: frames, thumbnail: jpeg, durationFrames: 288)
        }
        let url = try await hub.studioBrowserURL(proxyRoot: managed.path)
        try project.id.write(toFile: invite + ".project", atomically: true, encoding: .utf8)
        try url.absoluteString.write(toFile: invite, atomically: true, encoding: .utf8)
        for _ in 0..<1200 {
            if FileManager.default.fileExists(atPath: invite + ".done") { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // Opt-in localhost UI fixture. Create path + ".proxy" to publish the red proxy and path + ".done" to exit.
    // SAM_TEST_POSTER_AUDIO=1 adds a stereo AAC signal and a second ready clip for meter checks.
    // SAM_TEST_POSTER_DIALOGUE=1 publishes timed dialogue with the verified proxy.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_TEST_POSTER_INVITE"] != nil))
    func posterBrowserFixture() async throws {
        let invite = try #require(ProcessInfo.processInfo.environment["SAM_TEST_POSTER_INVITE"])
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: directory) }
        let managed = directory.appendingPathComponent("Managed Previews")
        let originals = directory.appendingPathComponent("Originals")
        for folder in [managed, originals] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let original = originals.appendingPathComponent("PosterRefresh.mp4")
        let proxyFile = managed.appendingPathComponent("PosterRefresh.mp4")
        let stereoMeter = ProcessInfo.processInfo.environment["SAM_TEST_POSTER_AUDIO"] == "1"
        let withDialogue = ProcessInfo.processInfo.environment["SAM_TEST_POSTER_DIALOGUE"] == "1"
        let blue = try colorFixture("blue", movie: original, thumbnail: directory.appendingPathComponent("blue.jpg"),
                                    duration: 30, stereoMeter: stereoMeter)
        let red = try colorFixture("red", movie: proxyFile, thumbnail: directory.appendingPathComponent("red.jpg"),
                                   duration: 30, stereoMeter: stereoMeter)
        let untouched = originals.appendingPathComponent("Unhovered.mp4")
        let untouchedProxy = managed.appendingPathComponent(untouched.lastPathComponent)
        if stereoMeter {
            try fm.copyItem(at: original, to: untouched)
            try fm.copyItem(at: proxyFile, to: untouchedProxy)
        }
        let worker = try ComfyWorkerEndpoint("http://127.0.0.1:1")
        let hub = try RemoteHub(directory: directory.appendingPathComponent("Host").path,
                                catalog: Catalog.inMemory(), provider: FixtureDelivery(), workerEndpoint: worker)
        let project = try hub.projects.create(name: "Poster Refresh Fixture", customer: "")
        try hub.projects.setPreviewRoot(managed, project: project.id)
        try hub.projects.addFolder(originals, to: project.id)
        let catalog = try hub.projects.catalog(project.id)
        let sources = try hub.projects.sources(project.id)
        let source = try #require(sources.first)
        try hub.projects.startScan(project: project.id, sourceID: source.id)
        for _ in 0..<400 where try hub.projects.isScanning(project.id) { try await Task.sleep(for: .milliseconds(25)) }
        let assets = try catalog.allAssets()
        let asset = try #require(assets.first { $0.fileName == original.lastPathComponent })
        try catalog.savePoster(blue, for: asset)
        if stereoMeter {
            let other = try #require(assets.first { $0.fileName == untouched.lastPathComponent })
            let proxy = ProxyRecord(assetID: other.id, path: untouchedProxy.path, preset: .remoteHEVC, status: .ready)
            let ready = try catalog.publish(proxy, for: other, poster: red)
            try #require(ready)
        }
        let url = try await hub.studioBrowserURL(proxyRoot: managed.path)
        try project.id.write(toFile: invite + ".project", atomically: true, encoding: .utf8)
        try asset.id.write(toFile: invite + ".asset", atomically: true, encoding: .utf8)
        try url.absoluteString.write(toFile: invite, atomically: true, encoding: .utf8)
        var published = false
        for _ in 0..<1800 {
            if fm.fileExists(atPath: invite + ".done") { return }
            if !published && fm.fileExists(atPath: invite + ".proxy") {
                let proxy = ProxyRecord(assetID: asset.id, path: proxyFile.path, preset: .remoteHEVC, status: .ready)
                let ready = try catalog.publish(proxy, for: asset, poster: red)
                try #require(ready)
                if withDialogue {
                    try catalog.replaceTranscript(assetID: asset.id, with: [
                        TranscriptSegment(assetID: asset.id, startSeconds: 5, endSeconds: 8,
                                          text: "The lighthouse keeper has arrived.")
                    ])
                }
                published = true
                try Data().write(to: URL(fileURLWithPath: invite + ".published"))
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // Opt-in localhost fixture. Write path + ".done" to close the server after UI checks.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_TEST_RECOVERY_INVITE"] != nil))
    func recoveryBrowserFixture() async throws {
        let invite = try #require(ProcessInfo.processInfo.environment["SAM_TEST_RECOVERY_INVITE"])
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(newID()).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: directory) }
        let managed = directory.appendingPathComponent("Managed Previews")
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)
        let completeURL = directory.appendingPathComponent("VerifiedCamera.mov")
        let partialURL = directory.appendingPathComponent("Interrupted.from-archive.mov")
        let proxyURL = managed.appendingPathComponent("VerifiedCamera.mov")
        _ = try colorFixture("blue", movie: completeURL, thumbnail: directory.appendingPathComponent("source.jpg"))
        let proxyPoster = try colorFixture("red", movie: proxyURL, thumbnail: directory.appendingPathComponent("proxy.jpg"))
        let source = try Data(contentsOf: completeURL)
        let prefix = source.prefix(20)
        try prefix.write(to: partialURL)
        let worker = try ComfyWorkerEndpoint("http://127.0.0.1:1")
        let hub = try RemoteHub(directory: directory.appendingPathComponent("Host").path,
                                catalog: Catalog.inMemory(), provider: FixtureDelivery(), workerEndpoint: worker)
        let project = try hub.projects.create(name: "Recovered Clip Fixture", customer: "")
        try hub.projects.setPreviewRoot(managed, project: project.id)
        let catalog = try hub.projects.catalog(project.id)
        let partialFingerprint = try #require(SourceFingerprint.compute(path: partialURL.path))
        let completeFingerprint = try #require(SourceFingerprint.compute(path: completeURL.path))
        var incomplete = Asset(sourcePath: partialURL.path, fileSize: Int64(prefix.count))
        incomplete.fingerprint = partialFingerprint
        let partial = try catalog.save(incomplete)
        var camera = Asset(sourcePath: completeURL.path, fileSize: Int64(source.count), width: 320, height: 180, durationFrames: 288)
        camera.fingerprint = completeFingerprint
        let complete = try catalog.save(camera)
        let proxy = ProxyRecord(assetID: complete.id, path: proxyURL.path, preset: .remoteHEVC, status: .ready)
        let published = try catalog.publish(proxy, for: complete, poster: proxyPoster)
        try #require(published)
        let hash = SHA256.hash(data: prefix).map { String(format: "%02x", $0) }.joined()
        let proof = RecoveredClipProof(partialAssetID: partial.id, recoveredAssetID: complete.id,
                                       partialFingerprint: partialFingerprint, recoveredFingerprint: completeFingerprint,
                                       matchedBytes: Int64(prefix.count), prefixSHA256: hash)
        try catalog.recordRecoveredClip(proof)
        let url = try await hub.studioBrowserURL(proxyRoot: managed.path)
        for (suffix, value) in [(".project", project.id), (".partial", partial.id), (".complete", complete.id), (".proxy", proxy.id)] {
            try value.write(toFile: invite + suffix, atomically: true, encoding: .utf8)
        }
        try url.absoluteString.write(toFile: invite, atomically: true, encoding: .utf8)
        for _ in 0..<1200 {
            if fm.fileExists(atPath: invite + ".done") { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // Set SAM_TEST_MEDIA to an 18s / 24fps movie with a car, hard hat and tree in consecutive six-second sections.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_TEST_MEDIA"] != nil))
    func verifiedProxyToMoment() async throws {
        let env = ProcessInfo.processInfo.environment
        let endpoint = try env["SAM_TEST_COMFY_ENDPOINT"].map(ComfyWorkerEndpoint.init) ?? .local
        try VisualSearchService.testWorker(endpoint)
        let movie = try #require(env["SAM_TEST_MEDIA"])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sam-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let catalog = try Catalog(path: dir.appendingPathComponent("catalog.sqlite").path)
        let tools = try #require(FFmpegTools.locate())
        let library = MediaLibrary(catalog: catalog, tools: tools, storageRoot: dir.path, pipelines: [.software])
        let asset = try await library.importFile(at: movie)
        let proxy = try await library.makeProxy(for: asset, preset: .remoteHEVC)
        #expect(proxy.status == .ready && proxy.mismatch == nil)
        #expect(try catalog.search("yellow hats").isEmpty)
        let provider = RemoteProxyRenderer(tools: tools, cacheRoot: dir.appendingPathComponent("delivery").path, mode: .editorial)
        let hub = try RemoteHub(directory: dir.appendingPathComponent("host").path, catalog: catalog, provider: provider, workerEndpoint: endpoint,
                                verifyVisualProxy: { try provider.verifyForVisualSearch($0, $1) })
        let roots = [library.proxyRoot]
        #expect(try hub.visual.indexPass(proxyRoots: roots).contains("1 verified"))
        let firstCount = try await catalog.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM visualSample") }
        #expect(firstCount == 9)
        _ = try hub.visual.indexPass(proxyRoots: roots)
        let secondCount = try await catalog.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM visualSample") }
        #expect(secondCount == firstCount)
        let project = try hub.projects.create(name: "Visual Search Fixture", customer: "")
        let projectCatalog = try hub.projects.catalog(project.id)
        try hub.projects.setPreviewRoot(URL(fileURLWithPath: library.proxyRoot), project: project.id)
        _ = try projectCatalog.save(asset)
        try projectCatalog.save(proxy)
        let projectVisual = hub.visual.inCatalog(projectCatalog)
        #expect(try projectVisual.indexPass(proxyRoots: roots, maxBatches: 1).moreWork)
        let committed = try await projectCatalog.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM visualSample") }
        #expect(committed == 4)
        #expect(try projectVisual.search("yellow hats", proxyRoots: roots).moments.isEmpty)
        let projectPass = try hub.indexVisualCatalogs(proxyRoot: dir.appendingPathComponent("Fallback Proxies").path)
        #expect(!projectPass.moreWork)
        let projectCount = try await projectCatalog.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM visualSample") }
        #expect(projectCount == 9)
        let projectHit = try #require(projectVisual.search("yellow hats", proxyRoots: roots).moments.first)
        #expect(projectHit.assetID == asset.id && (6.0..<12.0).contains(projectHit.seconds))
        let cold = VisualSearchService(catalog: try Catalog(path: dir.appendingPathComponent("catalog.sqlite").path))
        cold.useWorker(endpoint)
        for (q, interval) in [("yellow hats", 6.0..<12.0), ("a red car", 0.0..<6.0), ("a tree", 12.0..<18.0)] {
            let hit = try #require(cold.search(q, proxyRoots: roots).moments.first)
            #expect(hit.assetID == asset.id && interval.contains(hit.seconds))
            #expect(!hit.thumbnail.isEmpty)
        }
        #expect(try cold.search("yellow hats", proxyRoots: [dir.appendingPathComponent("other").path]).moments.isEmpty)
        #expect(try cold.search("yellow hats", proxyRoots: roots, allowed: []).moments.isEmpty)
        if let path = env["SAM_TEST_INVITE"] {
            try catalog.replaceTags(assetID: asset.id, kinds: [.external], with: [
                SceneTag(assetID: asset.id, kind: .external, label: "guitar", confidence: 1, startSeconds: 1, endSeconds: 3),
                SceneTag(assetID: asset.id, kind: .external, label: "guitar", confidence: 1, startSeconds: 11, endSeconds: 13)
            ])
            func addCastMovie(_ key: String) async throws {
                if let movie = env[key] {
                    let castClip = try await library.importFile(at: movie)
                    let proxy = try await library.makeProxy(for: castClip, preset: .remoteHEVC)
                    #expect(proxy.status == .ready && proxy.mismatch == nil)
                }
            }
            try await addCastMovie("SAM_TEST_FACE_MEDIA")
            let worker = Task {
                while !Task.isCancelled {
                    try await hub.indexPendingFaces(proxyRoot: library.proxyRoot)
                    try await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            defer { worker.cancel() }
            var addedNewTakes = false, seededCastBin = false
            let url = try await hub.studioBrowserURL(proxyRoot: library.proxyRoot)
            try url.absoluteString.write(toFile: path, atomically: true, encoding: .utf8)
            for _ in 0..<1200 {
                if !addedNewTakes && FileManager.default.fileExists(atPath: path + ".named") {
                    try await addCastMovie("SAM_TEST_FACE_TAKE")
                    try await addCastMovie("SAM_TEST_UNKNOWN")
                    addedNewTakes = true
                }
                if !seededCastBin && FileManager.default.fileExists(atPath: path + ".cast-bin") {
                    let actors = [Person(id: newID(),name: "Ghalia"), Person(id: newID(),name: "Neil")]
                    let clips = try await catalog.db.read { try Asset.order(Column("fileName")).fetchAll($0) }
                    try #require(clips.count >= 3)
                    try await catalog.db.write { db in
                        for actor in actors { try actor.insert(db) }
                        for (i,clip) in clips.prefix(3).enumerated() {
                            for (j,actor) in actors.enumerated() where i < 2 || j == 0 {
                                var f = FaceSighting(assetID: clip.id, timeSeconds: Double(j+1),x:0.2,y:0.2,width:0.2,height:0.2,embedding:Data())
                                f.personID=actor.id
                                try f.insert(db)
                            }
                        }
                    }
                    for (i,clip) in clips.prefix(3).enumerated() {
                        try catalog.replaceTranscript(assetID:clip.id,with:[TranscriptSegment(assetID:clip.id,
                            startSeconds:i == 0 ? 11 : 1,endSeconds:i == 0 ? 13 : 3,text:i == 1 ? "It was quiet." : "I heard the explosion.")])
                    }
                    seededCastBin = true
                    try Data().write(to: URL(fileURLWithPath:path+".cast-ready"))
                }
                if FileManager.default.fileExists(atPath: path + ".done") { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        var invalid = proxy
        invalid.mismatch = "source changed"
        try catalog.save(invalid)
        #expect(try cold.search("yellow hats", proxyRoots: roots).moments.isEmpty)
    }
}
#endif
