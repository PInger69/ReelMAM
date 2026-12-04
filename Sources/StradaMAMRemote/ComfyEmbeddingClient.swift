#if os(macOS)
import Foundation
import CoreGraphics
import ImageIO
import StradaMAMCore
import UniformTypeIdentifiers

/// The worker accepts only fixed Strada graphs. Editors never supply a Comfy workflow or URL.
final class ComfyEmbeddingClient: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let model = "clip-b32:3d74acf9a28c67741b2f4f2ea7635f0aaf6f0268:v1"
    static let dimension = 512
    private let lock = NSLock()
    private var endpoint: ComfyWorkerEndpoint
    func use(_ endpoint: ComfyWorkerEndpoint) { lock.withLock { self.endpoint = endpoint } }
    private let cache = NSCache<NSString, NSData>()
    private var session: URLSession!

    init(endpoint: ComfyWorkerEndpoint = .local) {
        self.endpoint = endpoint
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        cache.countLimit = 128
    }

    func close() { session.invalidateAndCancel() }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    enum Failure: Error { case unavailable, invalidResult, timedOut }

    // Called on an indexing or request thread. Neither the UI nor socket event loop waits for inference.
    private func request(_ base: URL, _ path: String, json: [String: Any]? = nil) throws -> [String: Any] {
        var req = URLRequest(url: base.appendingPathComponent(path))
        if let json {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        final class Reply: @unchecked Sendable {
            var data: Data?
            let finished = DispatchSemaphore(value: 0)
        }
        let reply = Reply()
        let task = session.dataTask(with: req) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 { reply.data = data }
            reply.finished.signal()
        }
        task.resume()
        guard reply.finished.wait(timeout: .now() + 11) == .success, let data = reply.data else {
            task.cancel()
            throw Failure.unavailable
        }
        if data.isEmpty { return [:] }
        return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    func text(_ query: String) throws -> Data {
        let base = lock.withLock { endpoint.url }
        let key = (base.absoluteString + "\n" + query) as NSString
        if let vector = cache.object(forKey: key) { return vector as Data }
        let vector = try encode(base, "StradaTextEmbedding", inputs: ["text": query], count: 1, front: true)[0]
        cache.setObject(vector as NSData, forKey: key)
        return vector
    }

    func pictures(_ images: [Data]) throws -> [Data] {
        let bytes = try JSONEncoder().encode(images)
        return try encode(lock.withLock { endpoint.url }, "StradaPictureEmbedding", inputs: ["frames": String(decoding: bytes, as: UTF8.self)],
                          count: images.count, front: false)
    }

    /// Use generated inputs. A valid response from both nodes also verifies the model ID and vector format.
    static func check(_ candidate: ComfyWorkerEndpoint) throws {
        let client = ComfyEmbeddingClient(endpoint: candidate)
        defer { client.close() }
        _ = try client.text("studio worker connection test")
        let buffer = NSMutableData()
        guard let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                      bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
              let image = context.makeImage(),
              let dest = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure.invalidResult }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw Failure.invalidResult }
        _ = try client.pictures([buffer as Data])
    }

    struct FaceInput: Encodable { let jpeg: Data; let points: [Float] }

    func faces(_ samples: [FaceInput]) throws -> [Data] {
        let bytes = try JSONEncoder().encode(samples)
        return try encode(lock.withLock { endpoint.url }, "StradaFaceEmbedding",
                          inputs: ["samples": String(decoding: bytes, as: UTF8.self)], count: samples.count,
                          front: false, model: FaceIdentityModel.id, dimension: 128)
    }

    private func encode(_ base: URL, _ node: String, inputs: [String: String], count: Int, front: Bool,
                        model: String = ComfyEmbeddingClient.model, dimension: Int = ComfyEmbeddingClient.dimension) throws -> [Data] {
        let graph: [String: Any] = ["1": ["class_type": node, "inputs": inputs]]
        let reply = try request(base, "prompt", json: ["prompt": graph, "front": front])
        guard let id = reply["prompt_id"] as? String, UUID(uuidString: id) != nil else { throw Failure.unavailable }
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            let history = try request(base, "history/" + id)
            if let job = history[id] as? [String: Any] {
                defer { _ = try? request(base, "history", json: ["delete": [id]]) }
                guard let status = job["status"] as? [String: Any], status["status_str"] as? String == "success",
                      let outputs = job["outputs"] as? [String: Any], let result = outputs["1"] as? [String: Any],
                      result["model"] as? [String] == [model],
                      let strings = result["vectors"] as? [String], strings.count == count else { throw Failure.invalidResult }
                return try strings.map {
                    guard let data = Data(base64Encoded: $0), data.count == dimension * 4 else { throw Failure.invalidResult }
                    var norm: Float = 0
                    for offset in stride(from: 0, to: data.count, by: 4) {
                        let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Float.self) }
                        norm += value * value
                    }
                    guard norm.isFinite, abs(norm - 1) < 0.01 else { throw Failure.invalidResult }
                    return data
                }
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        _ = try? request(base, "queue", json: ["delete": [id]])
        throw Failure.timedOut
    }
}
#endif
