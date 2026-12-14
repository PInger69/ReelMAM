#if os(macOS)
import Foundation

/// Image Capture offset reads cannot be cancelled. One gate belongs to one open camera session.
@MainActor
public final class CameraReadGate {
    @MainActor private final class Request {
        var continuation: CheckedContinuation<Data, Error>?
        var timer: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<Data, Error>) { self.continuation = continuation }

        func finish(_ result: Result<Data, Error>) {
            timer?.cancel()
            timer = nil
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    private var current: Request?
    private let timeout: Duration

    public init(timeout: Duration = .seconds(90)) { self.timeout = timeout }

    public func read(at offset: Int64, submit: (@escaping @Sendable (Data?, Error?) -> Void) -> Void) async throws -> Data {
        guard current == nil else {
            throw CameraCopyError("The camera still has an outstanding read. Reconnect it before retrying.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            let request = Request(continuation)
            current = request
            let timeout = self.timeout
            request.timer = Task { @MainActor [weak request] in
                do { try await Task.sleep(for: timeout) } catch { return }
                // A timed-out read still owns this session until it answers or the session closes.
                request?.finish(.failure(CameraCopyError("The camera stopped responding at byte \(offset). The partial is saved. Reconnect it and retry Copy.")))
            }
            submit { [weak self, weak request] data, error in
                Task { @MainActor in
                    guard let self, let request, self.current === request else { return }
                    self.current = nil
                    if let error { request.finish(.failure(error)) }
                    else if let data { request.finish(.success(data)) }
                    else { request.finish(.failure(CameraCopyError("The camera returned no data at byte \(offset)."))) }
                }
            }
        }
    }

    public func close(_ error: Error) {
        current?.finish(.failure(error))
        current = nil
    }
}
#endif
