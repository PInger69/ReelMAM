import AppKit
import Darwin
import Foundation

/// Give macOS a signed, app-specific identity for the background mirror’s volume access.
let application = NSApplication.shared
application.setActivationPolicy(.accessory)

guard let worker = Bundle.main.url(forResource: "stradaxr-ingest-mirror", withExtension: "py") else {
    fatalError("The NEXIS mirror worker is missing.")
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
process.arguments = [worker.path]
process.terminationHandler = { child in exit(child.terminationStatus) }
signal(SIGTERM, { _ in })
let shutdown = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
shutdown.setEventHandler { process.terminate() }
shutdown.resume()
try process.run()
application.run()
