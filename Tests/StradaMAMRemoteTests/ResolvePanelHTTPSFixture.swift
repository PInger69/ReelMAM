#if os(macOS)
import CryptoKit
import Foundation
import Security
import StradaMAMCore
import StradaMAMMedia
import Testing
@testable import StradaMAMRemote

@Suite struct ResolvePanelHTTPSFixture {
    /// Opt-in wire test using a disposable catalogue, mail outbox, HTTPS identity and proxy.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_RESOLVE_HTTPS_NODE"] != nil))
    func editorMarksReachThePairedPanelOverHTTPS() async throws {
        let fixture = try HostAccountTests.Fixture()
        defer { fixture.cleanup() }
        let folder = fixture.root.resolvingSymlinksInPath()
        let project = try fixture.projects.create(name: "Review Fixture", customer: "")
        let other = try fixture.projects.create(name: "Second Project", customer: "")
        let setupTime = Date().addingTimeInterval(-300)
        let owner = try fixture.user("owner@resolve.test", now: setupTime)
        let editor = try fixture.user("editor@resolve.test", now: setupTime)
        let second = try fixture.user("second@resolve.test", now: setupTime)
        let viewer = try fixture.user("viewer@resolve.test", now: setupTime)
        try fixture.users.assignOwner(userID: owner.id, projectID: project.id)
        try fixture.users.assignOwner(userID: editor.id, projectID: other.id)
        for (person, role) in [(editor, "editor"), (second, "editor"), (viewer, "viewer")] {
            let invite = try fixture.users.invite(projectID: project.id, by: owner.id, email: person.email, role: role)
            try #require(try fixture.users.accept(invite: invite, userID: person.id) == project.id)
        }

        let proxies = folder.appendingPathComponent("Proxies")
        try FileManager.default.createDirectory(at: proxies, withIntermediateDirectories: true)
        let proxyFile = proxies.appendingPathComponent("Proxy.mp4")
        let tools = try #require(FFmpegTools.locate())
        let encoder = Process()
        encoder.executableURL = URL(fileURLWithPath: tools.ffmpeg)
        encoder.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
                             "-t", "4", "-c:v", "libx264", "-movflags", "+faststart", proxyFile.path]
        try encoder.run()
        encoder.waitUntilExit()
        let check1 = encoder.terminationStatus == 0  // a local keeps #require compiling with older Xcode
        try #require(check1)
        let proxyBytes = try Data(contentsOf: proxyFile)
        var clip = Asset(sourcePath: folder.appendingPathComponent("Original.mov").path,
                         width: 320, height: 180, frameRate: .fps24, durationFrames: 96)
        clip.fingerprint = SourceFingerprint.compute(path: proxyFile.path)
        let catalog = try fixture.projects.catalog(project.id)
        let asset = try catalog.save(clip)
        try #require(asset.editorSourceRevision != nil)
        try catalog.save(ProxyRecord(assetID: asset.id, path: proxyFile.path, preset: .h264_720, status: .ready))

        let identity = try ServerIdentity.loadOrCreate(in: folder.appendingPathComponent("TLS").path,
                                                       passphrase: "temporary-resolve-test", hostnames: ["localhost"])
        let cert = folder.appendingPathComponent("trusted-test-server.pem")
        let der = SecCertificateCopyData(identity.certificate) as Data
        let pem = "-----BEGIN CERTIFICATE-----\n" + der.base64EncodedString(options: .lineLength64Characters) +
            "\n-----END CERTIFICATE-----\n"
        try Data(pem.utf8).write(to: cert)
        fixture.api.cookieSecure = true
        fixture.api.requireAccountSignIn = true
        let server = RemoteServer(api: fixture.api, port: 0, loopbackOnly: true,
                                  identity: identity.identity, certificateChain: identity.chain)
        let port = try await server.start()
        defer { server.stop() }
        let origin = try #require(URL(string: "https://localhost:\(port)"))
        let outbox = folder.appendingPathComponent("test-only-code.json")
        fixture.api.resolvePanelHTTPSOrigin = origin
        fixture.api.accountService = HostAccountService(users: fixture.users, grants: fixture.grants, sender: { _, email, code in
            try JSONEncoder().encode(["email": email, "code": code]).write(to: outbox, options: .atomic)
        }, ownerEmail: owner.email, publicURL: origin)

        let config = folder.appendingPathComponent("fixture.json")
        let values = ["origin": origin.absoluteString, "outbox": outbox.path, "asset": asset.id,
                      "project": project.id, "otherProject": other.id, "ownerEmail": owner.email,
                      "editorEmail": editor.email, "editorID": editor.id, "secondEmail": second.email,
                      "secondID": second.id, "viewerEmail": viewer.email, "cache": folder.appendingPathComponent("Panel").path,
                      "proxySHA": SHA256.hash(data: proxyBytes).map { String(format: "%02x", $0) }.joined()]
        try JSONEncoder().encode(values).write(to: config)
        let node = Process()
        let executable = try #require(ProcessInfo.processInfo.environment["SAM_RESOLVE_HTTPS_NODE"])
        node.executableURL = URL(fileURLWithPath: executable)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ResolvePanel/https-fixture.cjs")
        node.arguments = [script.path, config.path]
        var environment = ProcessInfo.processInfo.environment
        environment["NODE_EXTRA_CA_CERTS"] = cert.path
        environment.removeValue(forKey: "NODE_TLS_REJECT_UNAUTHORIZED")
        node.environment = environment
        try node.run()
        node.waitUntilExit()
        let check2 = node.terminationStatus == 0  // a local keeps #require compiling with older Xcode
        try #require(check2)
        #expect(try fixture.api.audit.verify().ok)
    }
}
#endif
