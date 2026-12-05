// Apple platforms only: this code is built on CryptoKit, Network and Security.
#if canImport(CryptoKit) && canImport(Network)
import Darwin
import Foundation
import Network
import Security

/// The mini's own TLS certificate, for the modes where it (not a tunnel) is what editors see.
/// Editors can verify this self-signed certificate by an invite fingerprint or by explicit
/// trust on their Mac for that server.
public struct ServerIdentity: @unchecked Sendable {
    public var identity: SecIdentity
    public var certificate: SecCertificate
    /// SHA-256 of the certificate, lower-case hex: what goes in the invite as `fp`.
    public var fingerprint: String
    /// The certificates between this one and the authority's root, sent to browsers with it.
    /// Empty for a self-signed certificate.
    public var chain: [SecCertificate] = []
    /// When the certificate stops being valid.
    public var expires: Date?
    private static let creationLock = NSLock()

    public enum Failure: Error, LocalizedError {
        case openSSLMissing
        case generationFailed(String)
        case importFailed(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .openSSLMissing: return "macOS's openssl tool was not found, so a certificate could not be made."
            case .generationFailed(let why): return "The certificate could not be made: \(why)"
            case .importFailed(let status): return "The certificate could not be read (error \(status))."
            }
        }
    }

    /// Reads the certificate in `directory`, making one the first time (and again when it has
    /// expired or no longer covers `hostnames`). `passphrase` protects the file; keep it in the keychain.
    public static func loadOrCreate(in directory: String, passphrase: String, hostnames: [String]) throws -> ServerIdentity {
        creationLock.lock()
        defer { creationLock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let p12 = directory + "/identity.p12"
        let names = (hostnames + ["localhost"]).map { $0.lowercased() }
        let addresses = names.filter { IPv4Address($0) != nil }
        let namesFile = directory + "/identity.hosts"
        let known = (try? String(contentsOfFile: namesFile, encoding: .utf8)).map { Set($0.split(separator: "\n").map(String.init)) }
        if fm.fileExists(atPath: p12), let known, Set(names).isSubset(of: known),
           let existing = try? load(p12, passphrase: passphrase), let expires = existing.expires, expires > Date(),
           addresses.allSatisfy({ supportsTLS(existing.certificate, address: $0) }) { return existing }

        let openssl = "/usr/bin/openssl"
        guard fm.isExecutableFile(atPath: openssl) else { throw Failure.openSSLMissing }
        // Keep the previous identity in place until the replacement can be loaded and used.
        let scratch = URL(fileURLWithPath: directory).appendingPathComponent(".identity-" + UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let key = scratch.appendingPathComponent("key.pem").path
        let cert = scratch.appendingPathComponent("cert.pem").path
        let replacement = scratch.appendingPathComponent("identity.p12").path
        let san = names.map { host -> String in
            IPv4Address(host) != nil ? "IP:\(host)" : "DNS:\(host)"
        }.joined(separator: ",")
        try run(openssl, ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert,
                          "-sha256", "-days", "365", "-subj", "/CN=\(names.first ?? "localhost")",
                          "-addext", "subjectAltName=\(san)", "-addext", "extendedKeyUsage=serverAuth",
                          "-addext", "basicConstraints=critical,CA:FALSE",
                          "-addext", "keyUsage=critical,digitalSignature,keyEncipherment"])
        try run(openssl, ["pkcs12", "-export", "-inkey", key, "-in", cert, "-out", replacement, "-passout", "pass:\(passphrase)"])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: replacement)
        let generated = try load(replacement, passphrase: passphrase)
        guard addresses.allSatisfy({ supportsTLS(generated.certificate, address: $0) }) else {
            throw Failure.generationFailed("The certificate does not meet macOS TLS requirements for the configured IP address.")
        }
        guard rename(replacement, p12) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try names.joined(separator: "\n").write(toFile: namesFile, atomically: true, encoding: .utf8)
        return generated
    }

    // Validate the leaf as an explicit trust anchor without changing the user's Keychain.
    // This catches older IP certificates with an incompatible lifetime or missing server usage.
    private static func supportsTLS(_ certificate: SecCertificate, address: String) -> Bool {
        var evaluation: SecTrust?
        let policy = SecPolicyCreateSSL(true, address as CFString)
        guard SecTrustCreateWithCertificates(certificate, policy, &evaluation) == errSecSuccess,
              let trust = evaluation,
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    static func load(_ path: String, passphrase: String) throws -> ServerIdentity {
        var items: CFArray?
        var options: [String: Any] = [kSecImportExportPassphrase as String: passphrase]
        // Keep the key in memory only: no keychain prompt, nothing left in the keychain, and it
        // works where no keychain is available (a locked screen, a background session).
        if #available(macOS 15.0, *) { options[kSecImportToMemoryOnly as String] = true }
        let status = SecPKCS12Import(try Data(contentsOf: URL(fileURLWithPath: path)) as CFData,
                                     options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let any = first[kSecImportItemIdentity as String] else { throw Failure.importFailed(status) }
        let identity = any as! SecIdentity
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        guard let certificate else { throw Failure.importFailed(errSecInternalError) }
        let all = first[kSecImportItemCertChain as String] as? [SecCertificate] ?? []
        return ServerIdentity(identity: identity, certificate: certificate,
                              fingerprint: PinnedCertificateDelegate.fingerprint(of: certificate),
                              chain: Array(all.dropFirst()), expires: expiry(of: certificate))
    }

    static func expiry(of certificate: SecCertificate) -> Date? { date(kSecOIDX509V1ValidityNotAfter as String, in: certificate) }
    static func validFrom(_ certificate: SecCertificate) -> Date? { date(kSecOIDX509V1ValidityNotBefore as String, in: certificate) }

    private static func date(_ oid: String, in certificate: SecCertificate) -> Date? {
        guard let values = SecCertificateCopyValues(certificate, [oid] as CFArray, nil) as? [String: Any],
              let entry = values[oid] as? [String: Any],
              let seconds = entry[kSecPropertyKeyValue as String] as? NSNumber else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds.doubleValue)
    }

    static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure.generationFailed(String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
#endif
