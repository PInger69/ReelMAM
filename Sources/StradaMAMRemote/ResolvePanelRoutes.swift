#if os(macOS)
import Foundation
import GRDB
import StradaMAMCore

extension RemoteAPI {
    var secureResolvePanelOrigin: URLComponents? {
        guard cookieSecure, !hasLocalAccountResolvePanelListener, let configured = resolvePanelHTTPSOrigin,
              let origin = URLComponents(url: configured, resolvingAgainstBaseURL: false),
              origin.scheme == "https", let host = origin.host, !host.isEmpty,
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.path.isEmpty || origin.path == "/" else { return nil }
        return origin
    }

    func localAccountResolvePanelOrigin(_ request: HTTPRequest) -> URLComponents? {
        guard hasLocalAccountResolvePanelListener, !cookieSecure,
              let host = request.headers["host"], host.hasPrefix("localhost:"),
              let port = UInt16(host.dropFirst("localhost:".count)), port > 0 else { return nil }
        var origin = URLComponents()
        origin.scheme = "http"
        origin.host = "localhost"
        origin.port = Int(port)
        return origin
    }

    func pairAccountResolvePanel(grant: EditorGrant, projectID: String, membershipID: String,
                                 origin: URLComponents) throws -> HTTPResponse {
        var link = origin
        guard let token = try grants.pairResolvePanel(session: grant, projectID: projectID, membershipID: membershipID,
                                                     local: origin.scheme == "http") else {
            return .error(403, "Sign into this project again to connect the Resolve panel.")
        }
        link.path = "/join"
        link.fragment = token
        guard let url = link.url else { return .error(503, "The studio HTTPS address is unavailable.") }
        return json(["link": url.absoluteString])
    }

    func canUseAccountResolvePanel(_ path: [String], request: HTTPRequest, grant: EditorGrant) -> Bool {
        guard request.method == "GET" || request.method == "HEAD" else { return false }
        if path == ["me"] { return true }
        guard path.count >= 3, path[0] == "p", path[1] == grant.projectID else { return false }
        switch Array(path.dropFirst(2)) {
        case ["me"], ["assets"], ["resolve-sequences"]: return true
        case let route where route.count == 2:
            return ["assets", "proxies", "resolve-sequences"].contains(route[0]) && UUID(uuidString: route[1]) != nil
        case let route where grant.isLocalAccountResolvePanel && route.count == 3:
            return route[0] == "assets" && UUID(uuidString: route[1]) != nil && route[2] == "resolve-original"
        default: return false
        }
    }

    func resolvePanelRoute(_ parts: [String], _ request: HTTPRequest) throws -> HTTPResponse? {
        if parts.count == 3, parts.first == "assets", parts.last == "resolve-original" {
            guard request.method == "GET" else { return .error(405, "use GET") }
            guard isLocalResolvePanel else { return .error(403, "Connect the Resolve panel on SAM HOST to verify originals.") }
            guard let asset = try catalog.asset(id: parts[1]), let revision = asset.editorSourceRevision,
                  revision == request.query["revision"], let fingerprint = asset.fingerprint else {
                return .error(409, "The registered original has changed. Refresh the project.")
            }
            let finishing: Asset
            do {
                finishing = try catalog.finishingAsset(asset)
            } catch let error as ManagedConformError {
                return .error(409, error.localizedDescription)
            }
            let managed = finishing.sourcePath != asset.sourcePath
            guard managed || SourceFingerprint.compute(path: asset.sourcePath) == fingerprint else {
                return .error(409, "Original offline or changed. Check its location in S.A.M.")
            }
            return json(ResolveOriginal(assetID: asset.id, sourcePath: finishing.sourcePath, sourceRevision: revision,
                                        startTimecode: asset.startTimecode.description,
                                        durationFrames: asset.durationFrames, audioChannels: asset.audioChannels,
                                        cameraSourcePath: managed ? asset.sourcePath : nil))
        }
        guard parts.first == "resolve-sequences" else { return nil }
        guard request.method == "GET" else { return .error(405, "use GET") }
        guard activeRole == .editor else { return .error(403, "Project editor access required.") }
        if parts.count == 1 {
            let sequences = try catalog.db.read { db in
                try ResolveSequenceEntry.fetchAll(db, sql: """
                    SELECT s.id, s.name, COUNT(c.id) AS cutCount
                    FROM sequence s LEFT JOIN sequenceCut c ON c.sequenceID = s.id
                    GROUP BY s.id, s.name ORDER BY s.createdAt, s.name
                    """)
            }
            return json(["sequences": sequences])
        }
        guard parts.count == 2, let sequence = try catalog.resolvedSequence(id: parts[1]) else {
            return .error(404, "Saved cut unavailable.")
        }
        return json(ResolveSequence(sequence))
    }
}

private struct ResolveOriginal: Encodable {
    let assetID, sourcePath, sourceRevision, startTimecode: String
    let durationFrames, audioChannels: Int
    let cameraSourcePath: String?
}

private struct ResolveSequenceEntry: Codable, FetchableRecord {
    let id, name: String
    let cutCount: Int
}

private struct ResolveSequence: Encodable {
    struct Cut: Encodable {
        let id, assetID: String
        let sourceRevision: String?
        let inFrame, outFrame, recordStart, recordFrames: Int
        let sourceRateNumerator, sourceRateDenominator: Int
        let note: String

        init(_ placed: PlacedCut) {
            id = placed.cut.id
            assetID = placed.asset.id
            sourceRevision = placed.asset.editorSourceRevision
            inFrame = placed.cut.inFrame
            outFrame = placed.cut.outFrame
            recordStart = placed.recordStart
            recordFrames = placed.recordFrames
            sourceRateNumerator = placed.asset.frameRateNum
            sourceRateDenominator = placed.asset.frameRateDen
            note = placed.cut.note
        }
    }

    let id, name, startTimecode: String
    let rateNumerator, rateDenominator: Int
    let dropFrame: Bool
    let cuts: [Cut]

    init(_ resolved: ResolvedSequence) {
        id = resolved.sequence.id
        name = resolved.sequence.name
        startTimecode = resolved.startTimecode.description
        rateNumerator = resolved.frameRate.numerator
        rateDenominator = resolved.frameRate.denominator
        dropFrame = resolved.dropFrame
        cuts = resolved.cuts.map(Cut.init)
    }
}
#endif
