#if os(macOS)
import CryptoKit
import Foundation
import Testing
import StradaMAMCore
@testable import StradaMAMRemote

@Suite struct ResolvePanelAccessTests {
    @Test func accountPanelPairingUsesHTTPSAndProjectMembershipWithoutOwnerPrivileges() throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        fixture.api.cookieSecure = true
        fixture.api.resolvePanelHTTPSOrigin = URL(string: "https://sam.example.test:8443")
        let owner = try fixture.user("owner@pairing.test")
        let editor = try fixture.user("editor@pairing.test")
        let viewer = try fixture.user("viewer@pairing.test")
        let ownerToken = try fixture.token(owner)
        let editorToken = try fixture.token(editor)
        let viewerToken = try fixture.token(viewer)
        let project = try fixture.projects.create(name: "Paired project", customer: "")
        let other = try fixture.projects.create(name: "Other project", customer: "")
        try fixture.users.assignOwner(userID: owner.id, projectID: project.id)
        try fixture.users.assignOwner(userID: owner.id, projectID: other.id)
        for (user, role) in [(editor, "editor"), (viewer, "viewer")] {
            let invite = try fixture.users.invite(projectID: project.id, by: owner.id, email: user.email, role: role)
            _ = try fixture.users.accept(invite: invite, userID: user.id)
        }
        let root = fixture.root.appendingPathComponent("Proxies", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = fixture.root.appendingPathComponent("camera.mov")
        let proxyFile = root.appendingPathComponent("review.mov")
        try Data(repeating: 21, count: 64).write(to: source)
        try Data(repeating: 42, count: 64).write(to: proxyFile)
        let catalog = try fixture.projects.catalog(project.id)
        let asset = try catalog.save(Asset(sourcePath: source.path, durationFrames: 24))
        let proxy = ProxyRecord(assetID: asset.id, path: proxyFile.path, preset: .h264_720, status: .ready)
        try catalog.save(proxy)
        try fixture.projects.setOriginalSharing(true, project: project.id)

        let scope = "/v1/p/" + project.id
        let pair = scope + "/resolve-panel"
        func decode<T: Decodable>(_ response: HTTPResponse, as: T.Type) throws -> T {
            let check1 = response.status == 200  // a local keeps #require compiling with older Xcode
            try #require(check1)
            guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(T.self, from: data)
        }
        func pairToken(for token: String) throws -> String {
            let response = fixture.api.handle(HTTPRequest(method: "POST", path: pair,
                headers: ["host": "untrusted.example.test", "x-stradaxr": "1", "authorization": "Bearer " + token]), peer: "test")
            let link = try #require(try decode(response, as: [String: String].self)["link"])
            let url = try #require(URL(string: link))
            #expect(url.scheme == "https" && url.host == "sam.example.test" && url.port == 8443 && url.path == "/join")
            return try #require(url.fragment)
        }

        let me = try decode(fixture.request(scope + "/me", token: editorToken), as: RemoteMe.self)
        #expect(me.canPairResolvePanel == true && me.canManageCurrentProject == false)
        #expect(fixture.request(pair, method: "POST").status == 401)
        #expect(fixture.request(pair, token: viewerToken, method: "POST").status == 403)
        #expect(fixture.request("/v1/p/" + other.id + "/resolve-panel", token: editorToken, method: "POST").status == 403)
        fixture.api.cookieSecure = false
        #expect(fixture.request(pair, token: editorToken, method: "POST").status == 403)
        fixture.api.cookieSecure = true
        #expect(fixture.request(pair, token: editorToken).status == 405)

        let token = try pairToken(for: editorToken)
        let ownerPanel = try pairToken(for: ownerToken)
        let panel = try decode(fixture.request("/v1/me", token: token), as: RemoteMe.self)
        #expect(panel.accountID == editor.id && panel.projectID == project.id && panel.projectRole == .editor)
        #expect(panel.initials == editor.sessionInitials && panel.canPairResolvePanel == nil && panel.canResolveOriginal == nil)
        let panelOwner = try decode(fixture.request(scope + "/me", token: ownerPanel), as: RemoteMe.self)
        #expect(panelOwner.canManageProjects == false && panelOwner.canManageCurrentProject == false)
        #expect(fixture.request(scope + "/assets", token: token).status == 200)
        #expect(fixture.request(scope + "/assets/" + asset.id, token: token).status == 200)
        #expect(fixture.request(scope + "/proxies/" + proxy.id, token: token).status == 200)
        #expect(fixture.request(scope + "/resolve-sequences", token: token).status == 200)
        for forbidden in ["/v1/projects", "/v1/account", "/v1/downloads/desktop", "/v1/p/" + other.id + "/me",
                          scope + "/assets/" + asset.id + "/original", scope + "/assets/" + asset.id + "/resolve-original"] {
            #expect(fixture.request(forbidden, token: ownerPanel).status == 403)
        }
        #expect(fixture.request("/v1/session", token: token, method: "POST").status == 403)
        #expect(fixture.request(pair, token: token, method: "POST").status == 403)
        let cookie = HTTPRequest(method: "GET", path: scope + "/me", headers: ["cookie": "sx=" + token])
        #expect(fixture.api.handle(cookie, peer: "test").status == 403)

        try fixture.users.revoke(projectID: project.id, by: owner.id, memberID: editor.id)
        #expect(fixture.request(scope + "/proxies/" + proxy.id, token: token).status == 403)
        let renewed = try fixture.users.invite(projectID: project.id, by: owner.id, email: editor.email, role: "editor")
        _ = try fixture.users.accept(invite: renewed, userID: editor.id)
        #expect(fixture.request(scope + "/assets", token: token).status == 403)
        let fresh = try pairToken(for: editorToken)
        #expect(fixture.request(scope + "/assets", token: fresh).status == 200)
        #expect(fixture.request("/v1/session/end", token: editorToken, method: "POST").status == 200)
        #expect(fixture.request(scope + "/assets", token: fresh).status == 401)
    }

    @Test func panelGrantLifetimeEndsWithItsOriginatingSignIn() throws {
        let grants = try GrantStore()
        let now = Date()
        let accountID = newID()
        let short = try grants.invite(name: "Editor", expiresAt: now.addingTimeInterval(60), now: now, accountID: accountID)
        let long = try grants.invite(name: "Editor", expiresAt: now.addingTimeInterval(24 * 3600), now: now, accountID: accountID)
        let shortPanel = try #require(try grants.pairResolvePanel(session: short.grant, projectID: newID(), membershipID: newID(), now: now))
        let longPanel = try #require(try grants.pairResolvePanel(session: long.grant, projectID: newID(), membershipID: newID(), now: now))
        #expect(try grants.authenticate(token: shortPanel, now: now.addingTimeInterval(30))?.accountID == accountID)
        #expect(try grants.authenticate(token: shortPanel, now: now.addingTimeInterval(61)) == nil)
        #expect(try grants.authenticate(token: longPanel, now: now.addingTimeInterval(8 * 3600 + 1)) == nil)
        #expect(try grants.pairResolvePanel(session: short.grant, projectID: newID(), membershipID: newID(),
                                            now: now.addingTimeInterval(61)) == nil)
    }

    @Test func approvedStudioOwnerPairsForOriginalsOnlyOnTheHost() throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let owner = try fixture.user("owner@local-finishing.test")
        let editor = try fixture.user("editor@local-finishing.test")
        let otherOwner = try fixture.user("other@local-finishing.test")
        let ownerToken = try fixture.token(owner)
        let editorToken = try fixture.token(editor)
        let otherToken = try fixture.token(otherOwner)
        fixture.api.accountService = HostAccountService(users: fixture.users, grants: fixture.grants, sender: nil,
                                                        ownerEmail: owner.email)
        fixture.api.hasLocalAccountResolvePanelListener = true

        let project = try fixture.projects.create(name: "Finishing", customer: "")
        let other = try fixture.projects.create(name: "Other project", customer: "")
        try fixture.users.assignOwner(userID: owner.id, projectID: project.id)
        try fixture.users.assignOwner(userID: otherOwner.id, projectID: other.id)
        let invite = try fixture.users.invite(projectID: project.id, by: owner.id, email: editor.email, role: "editor")
        _ = try fixture.users.accept(invite: invite, userID: editor.id)
        let source = fixture.root.appendingPathComponent("camera.mov")
        try Data(repeating: 71, count: 128).write(to: source)
        var camera = Asset(sourcePath: source.path, width: 1920, height: 1080, durationFrames: 24)
        camera.fingerprint = SourceFingerprint.compute(path: source.path)
        let catalog = try fixture.projects.catalog(project.id)
        let asset = try catalog.save(camera)
        let revision = try #require(asset.editorSourceRevision)

        func request(_ path: String, as token: String, method: String = "GET", host: String = "localhost:51467",
                     query: [String: String] = [:]) -> HTTPResponse {
            fixture.api.handle(HTTPRequest(method: method, path: path, query: query,
                                           headers: ["host": host, "x-stradaxr": "1", "authorization": "Bearer " + token]),
                               peer: "test")
        }
        func decode<T: Decodable>(_ response: HTTPResponse, as: T.Type) throws -> T {
            let check2 = response.status == 200  // a local keeps #require compiling with older Xcode
            try #require(check2)
            guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(T.self, from: data)
        }
        let scope = "/v1/p/" + project.id
        let pair = scope + "/resolve-panel"
        #expect(try decode(request(scope + "/me", as: ownerToken), as: RemoteMe.self).canPairResolvePanel == true)
        #expect(request(pair, as: editorToken, method: "POST").status == 403)
        #expect(request("/v1/p/" + other.id + "/resolve-panel", as: otherToken, method: "POST").status == 403)
        #expect(request(pair, as: ownerToken, method: "POST", host: "sam.example.test").status == 403)
        let issued = try decode(request(pair, as: ownerToken, method: "POST"), as: [String: String].self)
        let link = try #require(issued["link"].flatMap(URL.init(string:)))
        #expect(link.scheme == "http" && link.host == "localhost" && link.port == 51467 && link.path == "/join")
        let token = try #require(link.fragment)
        let panel = try decode(request("/v1/me", as: token), as: RemoteMe.self)
        #expect(panel.accountID == owner.id && panel.projectID == project.id && panel.canResolveOriginal == true)
        #expect(panel.canManageProjects == false && panel.canManageCurrentProject == false)
        let original = scope + "/assets/" + asset.id + "/resolve-original"
        let verified = request(original, as: token, query: ["revision": revision])
        #expect(verified.status == 200)
        #expect(request(scope + "/assets/" + asset.id + "/original", as: token).status == 403)
        #expect(request(original, as: ownerToken, query: ["revision": revision]).status == 403)
        fixture.api.hasLocalAccountResolvePanelListener = false
        fixture.api.cookieSecure = true
        fixture.api.resolvePanelHTTPSOrigin = URL(string: "https://sam.example.test")
        #expect(request(original, as: token, query: ["revision": revision]).status == 403)
    }

    @Test func loopbackPanelPairingScopesProjectAndOriginals() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = try Catalog.inMemory()
        let registry = try StudioProjects(directory: root, studio: studio)
        let selected = try registry.create(name: "Selected", customer: "")
        let other = try registry.create(name: "Other", customer: "")
        let file = root.appendingPathComponent("camera.mov")
        let cameraBytes = Data(repeating: 10, count: 128)
        try cameraBytes.write(to: file)
        var asset = Asset(sourcePath: file.path, width: 1920, height: 1080, durationFrames: 48,
                          startTimecodeFrames: 86400, audioChannels: 2)
        asset.fingerprint = try #require(SourceFingerprint.compute(path: file.path))
        let projectCatalog = try registry.catalog(selected.id)
        asset = try projectCatalog.save(asset)
        let revision = try #require(asset.editorSourceRevision)
        let grants = try GrantStore()
        let owner = try grants.invite(name: "Studio browser")
        let audit = try AuditLog(path: root.appendingPathComponent("audit.sqlite").path, key: .init(size: .bits256))
        let api = RemoteAPI(catalog: studio, grants: grants, proxyRoots: [], delivery: .off, audit: audit)
        api.projects = registry
        api.projectOwner = ProjectAdministration(grants: grants, choose: nil, inviteHost: nil)
        api.canPairResolvePanel = true

        func request(_ method: String, _ path: String, _ token: String,
                     host: String = "localhost:51467", query: [String: String] = [:]) -> HTTPResponse {
            api.handle(HTTPRequest(method: method, path: path, query: query,
                                   headers: ["authorization": "Bearer " + token, "host": host, "x-stradaxr": "1"]),
                       peer: "test")
        }
        func decode<T: Decodable>(_ response: HTTPResponse, as: T.Type) throws -> T {
            guard case let .data(data) = response.body else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(T.self, from: data)
        }
        let pair = "/v1/projects/" + selected.id + "/resolve-panel"
        #expect(request("POST", pair, owner.token, host: "public.example:51467").status == 403)
        let issued = request("POST", pair, owner.token)
        #expect(issued.status == 200)
        let link = try #require(decode(issued, as: [String: String].self)["link"])
        let token = try #require(URL(string: link)?.fragment)
        let scope = "/v1/p/" + selected.id
        let me = try decode(request("GET", scope + "/me", token), as: RemoteMe.self)
        #expect(me.projectID == selected.id && me.canResolveOriginal == true && me.canManageProjects == false)
        #expect(request("GET", "/v1/p/" + other.id + "/me", token).status == 403)
        #expect(request("GET", "/v1/projects", token).status == 403)
        #expect(request("POST", pair, token).status == 403)

        let verification = scope + "/assets/" + asset.id + "/resolve-original"
        #expect(request("GET", verification, owner.token, query: ["revision": revision]).status == 403)
        #expect(request("GET", verification, token, query: ["revision": "old"]).status == 409)
        struct Original: Decodable {
            let assetID, sourcePath, sourceRevision, startTimecode: String
            let durationFrames, audioChannels: Int
            let cameraSourcePath: String?
        }
        func verify(as panelToken: String = token, revision requested: String = revision) -> HTTPResponse {
            request("GET", verification, panelToken, query: ["revision": requested])
        }
        let camera = try decode(verify(), as: Original.self)
        #expect(camera.sourcePath == file.path && camera.cameraSourcePath == nil)
        #expect(request("GET", scope + "/resolve-sequences", token).status == 200)
        try FileManager.default.removeItem(at: file)
        #expect(verify().status == 409)
        try cameraBytes.write(to: file)

        let conformFile = root.appendingPathComponent("verified-conform.mov")
        let conformBytes = Data(repeating: 20, count: 128)
        try conformBytes.write(to: conformFile)
        let conformFingerprint = try #require(SourceFingerprint.compute(path: conformFile.path))
        let sha256 = SHA256.hash(data: conformBytes).map { String(format: "%02x", $0) }.joined()
        try projectCatalog.recordManagedConformMedia([ManagedConformMedia(assetID: asset.id, sourceRevision: revision,
                                                                          path: conformFile.path, fingerprint: conformFingerprint,
                                                                          sha256: sha256)])
        let conform = try decode(verify(), as: Original.self)
        #expect(conform.sourcePath == conformFile.path && conform.cameraSourcePath == file.path)
        #expect(conform.assetID == asset.id && conform.sourceRevision == revision)
        #expect(conform.startTimecode == "01:00:00:00" && conform.durationFrames == 48 && conform.audioChannels == 2)
        #expect(verify(as: owner.token).status == 403)

        try Data(repeating: 0, count: conformBytes.count).write(to: conformFile)
        #expect(verify().status == 409)
        try FileManager.default.removeItem(at: conformFile)
        #expect(verify().status == 409)
        try conformBytes.write(to: conformFile)
        try FileManager.default.removeItem(at: file)
        #expect(try decode(verify(), as: Original.self).sourcePath == conformFile.path)

        try Data(repeating: 0, count: cameraBytes.count).write(to: file)
        asset.fingerprint = try #require(SourceFingerprint.compute(path: file.path))
        let changed = try projectCatalog.save(asset)
        let changedRevision = try #require(changed.editorSourceRevision)
        #expect(changedRevision != revision)
        #expect(verify().status == 409)
        #expect(verify(revision: changedRevision).status == 409)
        api.canPairResolvePanel = false
        #expect(request("POST", pair, owner.token).status == 403)
        #expect(verify().status == 403)
    }
}
#endif
