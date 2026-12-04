#if os(macOS)
import Foundation
import Network

/// A studio-owned HTTP origin. Numeric private addresses keep the worker destination
/// independent of public DNS. "localhost" is normalized to loopback.
public struct ComfyWorkerEndpoint: Equatable, Sendable {
    public let url: URL
    public static let local = ComfyWorkerEndpoint(url: URL(string: "http://127.0.0.1:8188")!)
    private init(url: URL) { self.url = url }

    public enum AddressError: LocalizedError {
        case invalid
        public var errorDescription: String? {
            "Enter an HTTP or HTTPS address with a private IP and optional port, or use http://127.0.0.1:8188 for this Mac."
        }
    }

    public init(_ input: String) throws {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: raw),
              let scheme = parts.scheme?.lowercased(), ["http","https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
              !raw.contains("%"), !raw.contains("\\"), !raw.hasSuffix(":"),
              parts.port.map({ (1...65535).contains($0) }) ?? true else { throw AddressError.invalid }
        let literal = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" {
            parts.host = "127.0.0.1"
        } else if let ip = IPv4Address(literal), Self.isPrivate(ip) {
            parts.host = ip.rawValue.map(String.init).joined(separator: ".")
        } else if let ip = IPv6Address(literal) {
            let bytes = Array(ip.rawValue)
            let isLoopback = bytes == Array(repeating: UInt8(0), count: 15) + [1]
            guard isLoopback || bytes[0] & 0xfe == 0xfc else { throw AddressError.invalid }
            parts.host = "[" + literal + "]"
        } else { throw AddressError.invalid }
        parts.scheme = scheme
        parts.path = ""
        guard let result = parts.url else { throw AddressError.invalid }
        url = result
    }

    private static func isPrivate(_ address: IPv4Address) -> Bool {
        let b = Array(address.rawValue)
        return b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1]))
            || (b[0] == 192 && b[1] == 168) || (b[0] == 100 && (64...127).contains(b[1]))
    }
}
#endif
