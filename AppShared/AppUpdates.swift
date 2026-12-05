import AppKit
import CryptoKit
import Foundation

/// Download a release package to a private directory and let macOS Installer handle installation.
struct VerifiedInstaller: Sendable {
    let file: URL

    init(name: String) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stradaxr-update-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        file = directory.appendingPathComponent(name)
    }

    func removeTemporaryFiles() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    func save(expectedDigest: String? = nil, expectedSize: Int64? = nil) throws -> URL {
        let metadata = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard metadata.isRegularFile == true, let size = metadata.fileSize, size > 0,
              expectedSize.map({ $0 == Int64(size) }) ?? true else { throw UpdateFailure.invalidPackage }
        if let expectedDigest {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var digest = SHA256()
            while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty { digest.update(data: bytes) }
            let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == expectedDigest else { throw UpdateFailure.invalidPackage }
        }
        let signature = try command("/usr/sbin/pkgutil", ["--check-signature", file.path])
        guard signature.range(of: #"(?m)^\s*1\. Developer ID Installer:[^\r\n]+ \(8ZL3QR82CA\)\s*$"#,
                              options: .regularExpression) != nil else { throw UpdateFailure.invalidPackage }
        let assessment = try command("/usr/sbin/spctl", ["--assess", "--type", "install", "--verbose=4", file.path])
        guard assessment.contains("source=Notarized Developer ID") else { throw UpdateFailure.invalidPackage }
        let downloads = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        var destination = downloads.appendingPathComponent(file.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            destination = downloads.appendingPathComponent(file.deletingPathExtension().lastPathComponent + "-" + UUID().uuidString + ".pkg")
        }
        try FileManager.default.moveItem(at: file, to: destination)
        return destination
    }

    private func command(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["LC_ALL": "C"]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateFailure.invalidPackage }
        return String(decoding: output, as: UTF8.self)
    }
}

enum UpdateFailure: LocalizedError {
    case feedUnavailable, invalidPackage

    var errorDescription: String? {
        switch self {
        case .feedUnavailable: "The official update service could not be reached. Try again later."
        case .invalidPackage: "The installer could not be verified as an Apple-notarized StradaXR package."
        }
    }
}

enum AppUpdateProduct: String {
    case studio = "StradaXR-AI-MAM"
    case ingest = "StradaXR-Ingest"
}

@MainActor
enum AppUpdates {
    private struct Release: Decodable {
        let tag_name: String
        let assets: [Asset]

        struct Asset: Decodable, Sendable {
            let name: String
            let browser_download_url: URL
            let size: Int64
            let digest: String?
        }
    }

    static func check(_ product: AppUpdateProduct) async {
        let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        do {
            let feed = URL(string: "https://api.github.com/repos/PInger69/ReelMAM/releases/latest")!
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 20
            let session = URLSession(configuration: configuration)
            let (data, response) = try await session.data(from: feed)
            guard let http = response as? HTTPURLResponse, http.url == feed else { throw UpdateFailure.feedUnavailable }
            if http.statusCode == 404 {
                show("No signed release available", detail: "Version \(installed) is installed.")
                return
            }
            guard http.statusCode == 200 else { throw UpdateFailure.feedUnavailable }
            let release = try JSONDecoder().decode(Release.self, from: data)
            let version = String(release.tag_name.dropFirst())
            guard release.tag_name == "v" + version,
                  version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else {
                throw UpdateFailure.feedUnavailable
            }
            guard version.compare(installed, options: .numeric) == .orderedDescending else {
                show("You’re up to date", detail: "Version \(installed) is installed.")
                return
            }
            let name = "\(product.rawValue)-\(version).pkg"
            let expectedURL = URL(string: "https://github.com/PInger69/ReelMAM/releases/download/\(release.tag_name)/\(name)")!
            guard let asset = release.assets.first(where: { $0.name == name && $0.browser_download_url == expectedURL }),
                  (1...1_073_741_824).contains(asset.size),
                  let digest = asset.digest?.lowercased(),
                  digest.range(of: #"^sha256:[a-f0-9]{64}$"#, options: .regularExpression) != nil else {
                show("No signed installer for this app", detail: "Version \(installed) is installed. Try again after the installer is published.")
                return
            }
            guard confirmDownload(version: version, installed: installed) else { return }
            let installer = try VerifiedInstaller(name: name)
            defer { installer.removeTemporaryFiles() }
            let (temporary, downloadResponse) = try await session.download(from: expectedURL)
            guard (downloadResponse as? HTTPURLResponse)?.statusCode == 200, downloadResponse.url?.scheme == "https" else {
                throw UpdateFailure.feedUnavailable
            }
            try FileManager.default.moveItem(at: temporary, to: installer.file)
            let path = try await Task.detached(priority: .utility) {
                try installer.save(expectedDigest: String(digest.dropFirst(7)), expectedSize: asset.size)
            }.value
            finished(path)
        } catch {
            show("Update unavailable", detail: (error as? UpdateFailure)?.localizedDescription ?? UpdateFailure.feedUnavailable.localizedDescription)
        }
    }

    static func confirmDownload(version: String? = nil, installed: String? = nil) -> Bool {
        let alert = NSAlert()
        alert.messageText = version.map { "Version \($0) is available" } ?? "Download the host’s installer?"
        alert.informativeText = installed.map { "Version \($0) is installed. The verified installer will be saved in Downloads." }
            ?? "The signed installer approved for this workspace will be saved in Downloads."
        alert.addButton(withTitle: "Download Installer")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func finished(_ path: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([path])
        show("Installer saved", detail: "Finish any active jobs and quit the app before opening the verified installer in Downloads.")
    }

    static func show(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
