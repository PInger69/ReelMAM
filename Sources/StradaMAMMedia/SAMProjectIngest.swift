#if os(macOS)
import CryptoKit
import Foundation
import StradaMAMCore

public struct SAMIngestLink: Sendable {
    public let host: URL
    public let project: UUID
    let ticket: String

    public init?(_ link: URL) {
        guard let parts = URLComponents(url: link, resolvingAgainstBaseURL: false),
              parts.scheme == "stradaxr-ingest", parts.host == "project", parts.path.isEmpty,
              let raw = parts.queryItems?.first(where: { $0.name == "host" })?.value,
              let server = URLComponents(string: raw), let address = server.host, !address.isEmpty,
              server.scheme == "https" || (server.scheme == "http" && ["localhost","127.0.0.1","::1"].contains(address)),
              server.user == nil, server.password == nil, server.query == nil, server.fragment == nil,
              server.path.isEmpty || server.path == "/", let host = server.url,
              let id = parts.queryItems?.first(where: { $0.name == "id" })?.value, let project = UUID(uuidString:id),
              let ticket = parts.fragment, (32...160).contains(ticket.utf8.count) else { return nil }
        self.host = host
        self.project = project
        self.ticket = ticket
    }
}

private final class NoIngestRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct SAMProjectIngest: Sendable {
    public let host: URL
    public let project: String
    public let name: String
    private let session: String
    private static let network: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 1800
        return URLSession(configuration:configuration, delegate:NoIngestRedirect(), delegateQueue:nil)
    }()
    private static func post(host: URL, action: String, key: String, body: Data = Data(),
                             headers: [String:String] = [:]) async throws -> [String:Any] {
        var request = URLRequest(url:host.appendingPathComponent("v1/ingest/" + action))
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField:"Authorization")
        request.setValue("1", forHTTPHeaderField:"X-StradaXR")
        request.setValue(action == "chunk" ? "application/octet-stream":"application/json", forHTTPHeaderField:"Content-Type")
        for (field,value) in headers { request.setValue(value,forHTTPHeaderField:field) }
        request.httpBody = body
        let (data,response) = try await network.data(for:request)
        let result = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] ?? [:]
        guard let reply = response as? HTTPURLResponse, reply.statusCode == 200 else {
            throw IngestProblem(result["error"] as? String ?? "The S.A.M. host could not complete \(action).")
        }
        return result
    }
    public static func connect(_ link: SAMIngestLink) async throws -> Self {
        let reply = try await post(host:link.host, action:"connect", key:link.ticket)
        guard let project = reply["project"] as? String, UUID(uuidString:project) == link.project,
              let name = reply["name"] as? String, let session = reply["session"] as? String else {
            throw IngestProblem("This connection belongs to a different project. Reopen it from S.A.M.")
        }
        return Self(host:link.host, project:project, name:name, session:session)
    }
    public func checkStorage() async throws {
        _ = try await Self.post(host:host, action:"status", key:session)
    }

    /// Use an in-memory working catalogue for the encoder. Only the host persists project records.
    public func publish(path: String, workstation: UUID,
                        progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("sam-worker-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:work, withIntermediateDirectories:false, attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:work) }
        let library = MediaLibrary(catalog:try Catalog.inMemory(), tools:FFmpegTools.locate(),
                                   storageRoot:work.path, pipelines:RenderPipeline.appleSilicon)
        progress("Reading clip metadata")
        var asset = try await library.importFile(at:path)
        asset.bookmark = nil
        let reference = ProjectIngestClip(asset:asset, workstation:workstation, proxyBytes:0, proxySHA256:nil)
        let lookup = try await Self.post(host:host, action:"lookup", key:session, body:try JSONEncoder().encode(reference))
        if let id = lookup["asset"] as? String { return id }
        guard let renderID = lookup["renderID"] as? String, UUID(uuidString:renderID) != nil else { throw IngestProblem("The host could not assign a project clip ID.") }
        try library.catalog.deleteAsset(id:asset.id)
        asset.id = renderID
        asset = try library.catalog.save(asset)
        var proxy: URL?
        if asset.mediaKind == .video && asset.decodePath.canRender {
            progress("Rendering and checking the proxy")
            let record = try await library.makeProxy(for:asset, preset:.remoteHEVC)
            guard record.status == .ready, record.mismatch == nil else {
                throw IngestProblem(record.mismatch ?? "Proxy verification failed.")
            }
            proxy = URL(fileURLWithPath:record.path)
        }
        try Task.checkCancellation()
        progress("Preparing project upload")
        let bytes = try proxy.map { Int64(try $0.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0) } ?? 0
        let clip = ProjectIngestClip(asset:asset, workstation:workstation, proxyBytes:bytes,
                                     proxySHA256:try proxy.map(ProjectIngestClip.checksum))
        let metadata = try JSONEncoder().encode(clip)
        func begin() async throws -> (String,Int64) {
            let start = try await Self.post(host:host, action:"begin", key:session, body:metadata)
            guard let job = start["job"] as? String, let raw = start["offset"] as? String,
                  let offset = Int64(raw), (0...bytes).contains(offset) else { throw IngestProblem("Invalid upload offset from S.A.M.") }
            return (job,offset)
        }
        var (job,offset) = try await begin()
        if let proxy {
            let input = try FileHandle(forReadingFrom:proxy)
            defer { try? input.close() }
            var retries = 0
            var lastPercent = -1
            while offset < bytes {
                try Task.checkCancellation()
                let percent = Int(Double(offset)/Double(bytes)*100)
                if percent != lastPercent { progress("Sending proxy · \(percent)%"); lastPercent = percent }
                try input.seek(toOffset:UInt64(offset))
                guard let data = try input.read(upToCount:1024*1024), !data.isEmpty else { throw IngestProblem("The proxy ended early.") }
                do {
                    let reply = try await Self.post(host:host, action:"chunk", key:session, body:data,
                                                    headers:["X-Ingest-Job":job,"X-Ingest-Offset":String(offset)])
                    guard (reply["offset"] as? NSNumber)?.int64Value == offset + Int64(data.count) else {
                        throw IngestProblem("S.A.M. returned an unexpected write offset.")
                    }
                    offset += Int64(data.count)
                    retries = 0
                } catch {
                    guard retries < 3 else { throw error }
                    retries += 1
                    try await Task.sleep(for:.seconds(retries))
                    (job,offset) = try await begin()
                }
            }
        }
        progress(proxy == nil ? "Saving clip metadata" : "Checking proxy on the host")
        let result = try await Self.post(host:host, action:"finish", key:session, headers:["X-Ingest-Job":job])
        guard let id = result["asset"] as? String else { throw IngestProblem("The host did not confirm the project record.") }
        return id
    }
}
#endif
