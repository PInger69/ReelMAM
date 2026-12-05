#if os(macOS)
import Foundation
import Testing
import StradaMAMCore
@testable import StradaMAMRemote

@Suite struct ProjectMediaStatusTests {
    @Test func aggregateDeduplicatesProjectsAndDoesNotExposePrivateOnes() async throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }

        let member = try fixture.user("member@example.test")
        let other = try fixture.user("other@example.test")
        let token = try fixture.token(member)
        let first = try fixture.projects.create(name: "First", customer: "")
        let second = try fixture.projects.create(name: "Second", customer: "")
        let privateProject = try fixture.projects.create(name: "Private", customer: "")
        try fixture.users.assignOwner(userID: member.id, projectID: first.id)
        try fixture.users.assignOwner(userID: other.id, projectID: second.id)
        try fixture.users.assignOwner(userID: other.id, projectID: privateProject.id)
        let invite = try fixture.users.invite(projectID: second.id, by: other.id, email: member.email, role: "viewer")
        _ = try fixture.users.accept(invite: invite, userID: member.id)
        let a = try fixture.projects.catalog(first.id)
        let b = try fixture.projects.catalog(second.id)
        let proxies = fixture.root.appendingPathComponent("Proxies")
        try FileManager.default.createDirectory(at: proxies, withIntermediateDirectories: true)

        let shared = fixture.root.appendingPathComponent("shared.mov")
        let ready = proxies.appendingPathComponent("shared-proxy.mov")
        let online = fixture.root.appendingPathComponent("needs-proxy.mov")
        let retained = proxies.appendingPathComponent("offline-original-proxy.mov")
        let nearbyAudio = fixture.root.appendingPathComponent("audio.wav")
        let unrelatedPrivate = fixture.root.appendingPathComponent("private.mov")
        for file in [shared, ready, online, retained, nearbyAudio, unrelatedPrivate] {
            try Data([1, 2, 3]).write(to: file)
        }
        _ = try a.save(Asset(sourcePath: shared.path, fileSize: 3))
        let sharedInB = try b.save(Asset(sourcePath: shared.path, fileSize: 3))
        try b.save(ProxyRecord(assetID: sharedInB.id, path: ready.path, preset: .remoteHEVC, status: .ready))
        let needsProxy = try b.save(Asset(sourcePath: online.path, fileSize: 3))
        var repairedProxy = ProxyRecord(assetID: needsProxy.id, path: proxies.appendingPathComponent("missing.mov").path,
                                        preset: .remoteHEVC, status: .ready)
        try b.save(repairedProxy)
        let offline = try a.save(Asset(sourcePath: fixture.root.appendingPathComponent("offline.mov").path))
        try a.save(ProxyRecord(assetID: offline.id, path: retained.path, preset: .remoteHEVC, status: .ready))
        let offlineInB = try b.save(Asset(sourcePath: offline.sourcePath))
        _ = try b.save(Asset(sourcePath: nearbyAudio.path, fileSize: 3))
        _ = try fixture.projects.catalog(privateProject.id).save(Asset(sourcePath: unrelatedPrivate.path, fileSize: 3))

        func decode<T: Decodable>(_ type: T.Type, _ response: HTTPResponse) throws -> T {
            let check1 = response.status == 200  // a local keeps #require compiling with older Xcode
            try #require(check1)
            guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(type, from: data)
        }
        let statusPath = "/v1/projects/media-status"
        #expect(fixture.request(statusPath).status == 401)
        var report = try decode(ProjectMediaStatus.Report.self, fixture.request(statusPath, token: token))
        for _ in 0..<100 where report.checking {
            try await Task.sleep(for: .milliseconds(10))
            report = try decode(ProjectMediaStatus.Report.self, fixture.request(statusPath, token: token))
        }
        let totals = try #require(report.totals)
        #expect(report.projects.map(\.name) == ["First", "Second"])
        #expect(totals.videos == 3 && totals.proxyReady == 2 && totals.needsProxy == 1 && totals.sourceOffline == 1)
        #expect(report.projects[0].counts?.needsProxy == 1)
        #expect(report.projects[1].counts?.needsProxy == 1)

        func needsProxySummary() throws -> RemoteAsset {
            let page = try decode(RemotePage.self, fixture.request("/v1/p/\(second.id)/assets",
                                                                   token: token, query: ["view": "catalog"]))
            return try #require(page.items.first { $0.id == needsProxy.id })
        }
        let unavailable = try needsProxySummary()
        #expect(unavailable.sourceOnline == true && unavailable.proxyOnline == false)
        #expect(unavailable.hasRegisteredProxy == true && unavailable.registeredProxyUnavailable == true)

        let replacement = proxies.appendingPathComponent("replacement.mov")
        try Data([1, 2, 3]).write(to: replacement)
        repairedProxy.path = replacement.path
        repairedProxy.fileName = replacement.lastPathComponent
        try b.save(repairedProxy)
        var repaired = try needsProxySummary()
        #expect(repaired.hasRegisteredProxy == true)
        #expect(repaired.proxyOnline == nil && repaired.registeredProxyUnavailable == nil)
        for _ in 0..<100 where repaired.proxyOnline == nil {
            try await Task.sleep(for: .milliseconds(10))
            repaired = try needsProxySummary()
        }
        #expect(repaired.proxyOnline == true && repaired.registeredProxyUnavailable == false)

        let ownerDetail = try decode(RemoteAssetDetail.self,
                                     fixture.request("/v1/p/\(first.id)/assets/\(offline.id)", token: token))
        let viewerDetail = try decode(RemoteAssetDetail.self,
                                      fixture.request("/v1/p/\(second.id)/assets/\(offlineInB.id)", token: token))
        #expect(ownerDetail.sourceOnline == false && ownerDetail.lastKnownSourcePath == offline.sourcePath)
        #expect(viewerDetail.sourceOnline == false && viewerDetail.lastKnownSourcePath == nil)
        try fixture.users.revoke(projectID: second.id, by: other.id, memberID: member.id)
        report = try decode(ProjectMediaStatus.Report.self, fixture.request(statusPath, token: token))
        #expect(report.projects.map(\.name) == ["First"])
        #expect(report.totals?.videos == 2)
    }
}
#endif
