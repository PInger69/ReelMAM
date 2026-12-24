#if os(macOS)
import Foundation
import StradaMAMCore
import StradaMAMMedia
import Testing
@testable import StradaMAMRemote

@Suite struct MasterAudioTests {
    private struct Direct: ProxyDeliveryProvider {
        func state(for proxy: ProxyRecord, asset: Asset) -> ProxyDeliveryState { .ready(path: proxy.path) }
        func reviewSource(for proxy: ProxyRecord, asset: Asset) -> ProxyDeliveryState { .ready(path: proxy.path) }
    }

    private static func ffmpeg(_ arguments: [String]) throws -> Data {
        let job = Process(), pipe = Pipe()
        job.executableURL = URL(fileURLWithPath: try #require(FFmpegTools.locate()).ffmpeg)
        job.arguments = ["-nostdin", "-v", "error", "-y"] + arguments
        job.standardOutput = pipe
        try job.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        job.waitUntilExit()
        try #require(job.terminationStatus == 0)
        return data
    }

    private static func sound(_ path: String, from start: Double, _ length: Double) throws -> [Double] {
        try ffmpeg(["-ss", String(start), "-t", String(length), "-i", path, "-map", "0:a:0", "-ac", "1", "-ar", "8000", "-f", "f32le", "pipe:1"])
            .withUnsafeBytes { $0.bindMemory(to: Float.self).map(Double.init) }
    }

    @Test func onlyCamerasABAndCBelongToAShootDay() {
        #expect(MasterAudio.dayFolder(ofCameraClip: "/V/BTU/12-02-2026/CAM C/C001/x.braw") == "/V/BTU/12-02-2026/")
        #expect(MasterAudio.dayFolder(ofCameraClip: "/V/BTU/12-02-2026/cam a/x.braw") == "/V/BTU/12-02-2026/")
        for other in ["CAM D/D001", "CAM01", "EXTRA FOOTAGE", "CAM ABC", "AUDIO"] {
            #expect(MasterAudio.dayFolder(ofCameraClip: "/V/BTU/12-02-2026/\(other)/x.braw") == nil)
        }
    }

    @Test func steadyDriftIsMeasuredAndStrayPointsAreIgnored() throws {
        let fit = try #require(MasterAudio.line([.init(at: 100, lag: 0.05), .init(at: 1800, lag: 0.084), .init(at: 3500, lag: 0.118)]))
        #expect(abs(fit.start - 0.048) < 0.001 && abs(fit.drift - 0.00002) < 0.000001)
        let stray = try #require(MasterAudio.line([.init(at: 100, lag: 0.05), .init(at: 1800, lag: -1.6), .init(at: 3500, lag: 0.05)]))
        #expect(abs(stray.start - 0.05) < 0.001 && abs(stray.drift) < 0.000001)
        #expect(MasterAudio.line([]) == nil)
    }

    @Test func daysThatRunPastMidnightStillLineUp() {
        #expect(MasterAudio.difference(23 * 3600 + 3000, 300) == -900)
        #expect(MasterAudio.difference(300, 23 * 3600 + 3000) == 900)
        #expect(MasterAudio.difference(36_010, 36_000) == 10)
        #expect(MasterAudio.difference(100_000, 0) == 13_600)
    }

    @Test func aCorrectionListIsAppliedWholeOrNotAtAll() throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let project = try fixture.projects.create(name: "Clocks", customer: ""), catalog = try fixture.projects.catalog(project.id)
        let clips = try ["a", "b"].map {
            try catalog.save(Asset(sourcePath: "/V/12-07-2026/CAM B/\($0).braw", frameRate: FrameRate(24, 1), durationFrames: 720, startTimecodeFrames: 86_399 * 24))
        }
        func apply(_ names: [String]) throws -> Int {
            let list = zip(clips, names).map { ["assetID": $0.id, "fileName": $1, "seconds": 97.72] as [String: Any] }
            let plan: [String: Any] = ["projectID": project.id, "projectName": "Clocks", "sourcePaths": [String](), "proxyRoot": "", "clockCorrections": list]
            let batch = try JSONDecoder().decode(HostProjectBatch.self, from: JSONSerialization.data(withJSONObject: plan))
            return try batch.correctClocks(batch.clockCorrections ?? [], in: fixture.projects)
        }
        #expect(throws: (any Error).self) { try apply(["a.braw", "other.braw"]) }
        #expect(try catalog.clockCorrection(forAsset: clips[0].id) == nil)
        #expect(try apply(["a.braw", "b.braw"]) == 2)
        // Past midnight the corrected start wraps to the next day.
        #expect(try catalog.clockCorrection(forAsset: clips[1].id)?.startTimecode(of: clips[1]).description == "00:01:36:17")
    }

    @Test func aSilentCameraShowsAndFindsTheWordsOfItsMasterAudio() throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let user = try fixture.user("owner@example.test"), token = try fixture.token(user)
        let project = try fixture.projects.create(name: "Words", customer: ""), catalog = try fixture.projects.catalog(project.id)
        try fixture.users.assignOwner(userID: user.id, projectID: project.id)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("words-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let day = root.appendingPathComponent("12-02-2026"), path = day.appendingPathComponent("AUDIO/BTU_00001.wav").path
        try FileManager.default.createDirectory(at: day.appendingPathComponent("AUDIO"), withIntermediateDirectories: true)
        // A Broadcast Wave header stamped 10:00:00 is all that matching reads.
        func little(_ value: UInt64, _ bytes: Int) -> Data { Data((0..<bytes).map { UInt8(value >> (8 * UInt64($0)) & 255) }) }
        var wave = Data("RIFF".utf8) + little(0, 4) + Data("WAVEfmt ".utf8) + little(16, 4)
        wave += little(1, 2) + little(1, 2) + little(48_000, 4) + little(144_000, 4) + little(3, 2) + little(24, 2)
        wave += Data("bext".utf8) + little(602, 4) + Data(count: 338) + little(36_000 * 48_000, 8) + Data(count: 256)
        try wave.write(to: URL(fileURLWithPath: path))

        var sound = Asset(sourcePath: path, fileSize: Int64(wave.count), frameRate: FrameRate(24, 1), durationFrames: 2400, audioChannels: 1)
        sound.detectedMediaKind = .audio
        sound = try catalog.save(sound)
        func clip(_ name: String, start: Int) throws -> Asset {
            try catalog.save(Asset(sourcePath: day.appendingPathComponent(name).path, frameRate: FrameRate(24, 1),
                                   durationFrames: 720, startTimecodeFrames: start * 24, audioChannels: 2))
        }
        // Camera A starts 20 seconds into the recording, camera C ten seconds before it.
        let a = try clip("CAM A/a.braw", start: 36_020), c = try clip("CAM C/c.braw", start: 35_990)
        let b = try clip("CAM B/b.braw", start: 36_020), d = try clip("CAM D/d.braw", start: 36_020)
        func line(_ asset: Asset, _ from: Double, _ to: Double, _ text: String) -> TranscriptSegment {
            TranscriptSegment(assetID: asset.id, startSeconds: from, endSeconds: to, text: text)
        }
        try catalog.replaceTranscript(assetID: sound.id, with: [
            line(sound, 5, 7, "early lantern"), line(sound, 18, 21, "over the edge"), line(sound, 30, 33, "harbour lights"), line(sound, 80, 82, "much later")])
        try catalog.replaceTranscript(assetID: b.id, with: [line(b, 1, 2, "its own words")])

        let api = RemoteAPI(catalog: catalog, grants: fixture.grants, proxyRoots: [], delivery: .off, audit: fixture.api.audit)
        api.projects = fixture.projects
        api.accountService = fixture.api.accountService
        func get(_ resource: String, _ query: [String: String] = [:]) throws -> Data {
            let reply = api.handle(HTTPRequest(method: "GET", path: "/v1/p/\(project.id)/" + resource, query: query,
                                               headers: ["x-stradaxr": "1", "authorization": "Bearer " + token]), peer: "test")
            guard case let .data(data) = reply.body else { return Data() }
            return data
        }
        struct Words: Decodable {
            struct Line: Decodable { let id, assetID, text: String; let startSeconds, endSeconds: Double }
            struct Status: Decodable { let state: String; let detail: String? }
            let transcript: [Line], transcription: Status?
        }
        func words(_ asset: Asset) throws -> Words { try JSONDecoder().decode(Words.self, from: get("assets/" + asset.id)) }
        // Nothing is borrowed from a folder the project does not include.
        #expect(try words(a).transcript.isEmpty)
        _ = try fixture.projects.addFolders([day], to: project.id)

        let first = try words(a)
        #expect(first.transcript.map(\.text) == ["over the edge", "harbour lights"])
        #expect(first.transcript.map(\.startSeconds) == [0, 10] && first.transcript.map(\.endSeconds) == [1, 13])
        #expect(first.transcript.allSatisfy { $0.assetID == sound.id })
        #expect(first.transcription?.state == "completed" && first.transcription?.detail == "From master audio BTU_00001.wav.")
        #expect(try words(c).transcript.map(\.startSeconds) == [15, 28])
        #expect(try words(b).transcript.map(\.text) == ["its own words"])
        #expect(try words(d).transcript.isEmpty)
        #expect(String(decoding: try get("assets/\(a.id)/captions.vtt"), as: UTF8.self).contains("00:00:10.000 --> 00:00:13.000\nharbour lights"))

        struct Page: Decodable {
            struct Item: Decodable { let id: String }
            struct Match: Decodable { let timeSeconds: Double? }
            let items: [Item], matches: [String: Match]?
        }
        func find(_ text: String) throws -> Page { try JSONDecoder().decode(Page.self, from: get("assets", ["q": text])) }
        let harbour = try find("harbour")
        #expect(Set(harbour.items.map(\.id)) == [sound.id, a.id])
        #expect(harbour.matches?[a.id]?.timeSeconds == 10 && harbour.matches?[sound.id]?.timeSeconds == 30)
        #expect(Set(try find("lantern").items.map(\.id)) == [sound.id, c.id])
        #expect(try find("later").items.map(\.id) == [sound.id])
        // A corrected clock moves the words with it, and transcribed camera sound takes their place.
        try catalog.setClockCorrection(assetID: a.id, seconds: -5, by: "Test")
        #expect(try words(a).transcript.last?.startSeconds == 15)
        #expect(try find("harbour").matches?[a.id]?.timeSeconds == 15)
        try catalog.replaceTranscript(assetID: a.id, with: [line(a, 3, 4, "camera sound")])
        #expect(try words(a).transcript.map(\.text) == ["camera sound"])
        #expect(try find("harbour").items.map(\.id) == [sound.id])
    }

    @Test(.enabled(if: FFmpegTools.locate() != nil))
    func masterAudioPlaysInSyncUnderCamerasThatRecordedNothing() async throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let user = try fixture.user("owner@example.test"), token = try fixture.token(user)
        let project = try fixture.projects.create(name: "Masters", customer: "")
        try fixture.users.assignOwner(userID: user.id, projectID: project.id)
        // Not under the temporary folder: the player refuses to open media through its /var alias.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/master-audio-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let day = root.appendingPathComponent("Media/12-02-2026"), proxies = root.appendingPathComponent("Proxies")
        for folder in ["AUDIO", "CAM A", "CAM C", "CAM D"] {
            try FileManager.default.createDirectory(at: day.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: proxies, withIntermediateDirectories: true)

        // The recorder started at 10:00:00 and runs a tenth of a second late against the cameras.
        let master = day.appendingPathComponent("AUDIO/BTU_00001.wav").path
        _ = try Self.ffmpeg(["-f", "lavfi", "-i", "anoisesrc=duration=40:sample_rate=48000:amplitude=0.4:seed=7", "-c:a", "pcm_s24le",
                             "-write_bext", "1", "-metadata", "time_reference=\(36_000 * 48_000)", master])
        let camera = proxies.appendingPathComponent("a.mov").path, silent = proxies.appendingPathComponent("c.mov").path
        let picture = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=30"]
        let encode = ["-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "pcm_s16le", "-shortest"]
        _ = try Self.ffmpeg(picture + ["-ss", "5.1", "-t", "30", "-i", master] + encode + ["-af", "volume=0.05", camera])
        _ = try Self.ffmpeg(picture + ["-f", "lavfi", "-t", "30", "-i", "anullsrc=r=48000:cl=stereo"] + encode + [silent])

        let catalog = try fixture.projects.catalog(project.id)
        let size = try #require(FileManager.default.attributesOfItem(atPath: master)[.size] as? Int64)
        func save(_ folder: String, _ name: String, start: Int, proxy: String) throws -> Asset {
            let asset = try catalog.save(Asset(sourcePath: day.appendingPathComponent(folder + "/" + name).path, frameRate: FrameRate(24, 1),
                                               durationFrames: 720, startTimecodeFrames: start, audioChannels: 2))
            try catalog.save(ProxyRecord(assetID: asset.id, path: proxy, preset: .remoteHEVC, status: .ready))
            return asset
        }
        // Camera A starts five seconds into the recording; camera C, ten seconds before it.
        let a = try save("CAM A", "a.braw", start: (36_005) * 24, proxy: camera)
        let c = try save("CAM C", "c.braw", start: (35_990) * 24, proxy: silent)
        let other = proxies.appendingPathComponent("d.mov").path
        try FileManager.default.copyItem(atPath: silent, toPath: other)
        let d = try save("CAM D", "d.braw", start: (36_005) * 24, proxy: other)
        var sound = Asset(sourcePath: master, fileSize: size, frameRate: FrameRate(24, 1), durationFrames: 960, audioChannels: 1)
        sound.detectedMediaKind = .audio
        sound = try catalog.save(sound)

        #expect(try MasterAudio.matches(for: a, in: catalog).map(\.covered) == [1])
        let late = try #require(try MasterAudio.matches(for: c, in: catalog).first)
        #expect(abs(late.offset - 10) < 0.001 && abs(late.covered - 2.0 / 3) < 0.001)
        #expect(try MasterAudio.matches(for: d, in: catalog).isEmpty)

        let tools = try #require(FFmpegTools.locate()), roots = [RemoteAPI.canonical(proxies.path)]
        let track = try #require(try MasterAudio.track(late, clip: c, proxyPath: silent, catalog: catalog, roots: roots))
        // With nothing heard by any camera there is no correction, and no unsynced copy is made ahead.
        let alone = MasterAudio.Track(path: track.path, duration: track.duration, clip: track.clip, siblings: [], revision: "")
        #expect(MasterAudio.sync(alone, tools: tools) == nil)
        var ntsc = c
        (ntsc.frameRateNum, ntsc.frameRateDen) = (24_000, 1001)
        #expect(try MasterAudio.matches(for: ntsc, in: catalog).isEmpty)
        #expect(track.siblings.count == 1)   // Camera A; camera D is not one of the three.
        #expect(abs((MasterAudio.sync(track, tools: tools)?.start ?? 0) - 0.1) < 0.01)

        // Made ahead: the clip's own copy first, then the one with the recording.
        let cache = fixture.projects.browserPlayback
        for asset in [a, a, c, c] {
            #expect(try await RemoteAPI.prepareReviewAhead(for: asset, project: project.id, catalog: catalog, roots: roots,
                                                           delivery: Direct(), cache: cache, freeSpaceFloor: 0))
        }
        #expect(try await !RemoteAPI.prepareReviewAhead(for: c, project: project.id, catalog: catalog, roots: roots,
                                                        delivery: Direct(), cache: cache, freeSpaceFloor: 0))
        let api = RemoteAPI(catalog: catalog, grants: fixture.grants, proxyRoots: roots, delivery: .required(Direct()), audit: fixture.api.audit)
        api.projects = fixture.projects
        api.accountService = fixture.api.accountService
        func get(_ asset: Asset, _ resource: String = "", _ query: [String: String] = [:]) -> HTTPResponse {
            api.handle(HTTPRequest(method: "GET", path: "/v1/p/\(project.id)/assets/\(asset.id)" + resource, query: query,
                                   headers: ["x-stradaxr": "1", "authorization": "Bearer " + token]), peer: "test")
        }
        let review = ["input": "proxy", "profile": "compact-v1", "master": sound.id]
        // A recording outside the project's folders is not offered or served.
        #expect(get(a, "/playback", review).status == 404)
        _ = try fixture.projects.addFolders([day], to: project.id)
        for (asset, clipTime, recorded) in [(a, 8.0, 13.1), (c, 14.0, 4.1)] {
            let response = get(asset, "/playback", review)
            #expect(response.status == 200, "status \(response.status)")
            guard case let .openedFile(file, _, _) = response.body else { Issue.record("no file"); continue }
            let copy = root.appendingPathComponent(asset.id + ".mp4")
            try file.seek(toOffset: 0)
            try #require(try file.readToEnd()).write(to: copy)
            let heard = try Self.sound(copy.path, from: clipTime, 10), original = try Self.sound(master, from: recorded - 0.5, 11)
            let match = try #require(MasterAudio.correlate(heard, in: original))
            #expect(match.strength > 20)
            #expect(abs(Double(match.index) / 8000 - 0.5) < 0.015, "off by \(Double(match.index) / 8000 - 0.5)")
        }
        #expect(get(d, "/playback", review).status == 404)

        // A camera whose clock was eleven hours out finds its recording once its start is corrected.
        let copied = proxies.appendingPathComponent("wrong.mov").path
        try FileManager.default.copyItem(atPath: camera, toPath: copied)
        let wrong = try save("CAM A", "wrong.braw", start: (36_005 - 39_600 + 86_400) * 24, proxy: copied)
        #expect(try MasterAudio.matches(for: wrong, in: catalog).isEmpty)
        func correct(_ start: String) -> Int {
            api.handle(HTTPRequest(method: "POST", path: "/v1/p/\(project.id)/assets/\(wrong.id)/clock", query: ["start": start],
                                   headers: ["x-stradaxr": "1", "authorization": "Bearer " + token]), peer: "test").status
        }
        for bad in ["25:00:00:00", "10:00:05", "10:00:05:24", "ten"] { #expect(correct(bad) == 400) }
        #expect(correct("10:00:05:00") == 200)
        let found = try #require(try MasterAudio.matches(for: wrong, in: catalog).first)
        #expect(abs(found.offset + 5) < 0.001 && found.covered == 1)
        let first = try #require(try MasterAudio.track(found, clip: wrong, proxyPath: copied, catalog: catalog, roots: roots)).revision
        #expect(try catalog.asset(id: wrong.id)?.startTimecodeFrames == wrong.startTimecodeFrames)
        guard case let .data(shown) = get(wrong).body else { Issue.record("no detail"); return }
        let correction = try #require((try JSONSerialization.jsonObject(with: shown) as? [String: Any])?["clockCorrection"] as? [String: Any])
        #expect(correction["startTimecode"] as? String == "10:00:05:00")
        // Saving the same start keeps it; correcting another camera that day remakes the mix too.
        let before = try catalog.clockCorrection(forAsset: wrong.id)
        #expect(correct("10:00:05:00") == 200)
        #expect(try catalog.clockCorrection(forAsset: wrong.id) == before)
        try catalog.setClockCorrection(assetID: c.id, seconds: 0.5, by: "Test")
        #expect(try MasterAudio.track(found, clip: wrong, proxyPath: copied, catalog: catalog, roots: roots, forMaking: false)?.revision != first)
        try catalog.setClockCorrection(assetID: c.id, seconds: nil, by: "Test")
        #expect(!MasterAudio.usesClock(d) && !MasterAudio.usesClock(ntsc))
        // A finer correction makes a new mix; removing it unlinks the recording again.
        try catalog.setClockCorrection(assetID: wrong.id, seconds: -46_800.03, by: "Test")
        let finer = try #require(try MasterAudio.matches(for: wrong, in: catalog).first)
        #expect(try MasterAudio.track(finer, clip: wrong, proxyPath: copied, catalog: catalog, roots: roots)?.revision != first)
        #expect(correct("") == 200)
        #expect(try MasterAudio.matches(for: wrong, in: catalog).isEmpty)
        guard case let .data(body) = get(c).body else { Issue.record("no detail"); return }
        let detail = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect((detail["masterAudio"] as? [[String: Any]])?.first?["fileName"] as? String == "BTU_00001.wav")
    }
}
#endif
