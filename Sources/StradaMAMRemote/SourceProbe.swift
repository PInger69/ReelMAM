// Apple platforms only: os.log and OSAllocatedUnfairLock are Darwin-only.
#if canImport(CryptoKit) && canImport(Network)
import Foundation
import os

/// Checks that a file on shared storage can be opened before S.A.M. opens it itself.
///
/// On an Avid NEXIS volume a file can stop answering: its size and date still read, but opening
/// it never returns, and the thread that tried can no longer be stopped. A process with such a
/// thread cannot exit, not even with Force Quit, until the Mac restarts. The first open is
/// therefore made by a short-lived helper process: if the file does not answer, the helper is the
/// one left waiting, S.A.M. stays responsive and can quit, and the file is skipped until S.A.M.
/// is next started.
public enum SourceProbe {
    private static let unresponsive = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Whether `path` opened and read in a helper within `seconds`. Local files are not probed.
    public static func opens(_ path: String, within seconds: Double = 15) -> Bool {
        guard path.hasPrefix("/Volumes/") else { return true }
        if unresponsive.withLock({ $0.contains(path) }) { return false }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/dd")
        helper.arguments = ["if=" + path, "of=/dev/null", "bs=4096", "count=1"]
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        helper.terminationHandler = { _ in finished.signal() }
        do { try helper.run() } catch { return false }
        guard finished.wait(timeout: .now() + seconds) == .success else {
            helper.terminate()
            unresponsive.withLock { _ = $0.insert(path) }
            NSLog("S.A.M. skipped %@: the file did not open within %.0f seconds on shared storage", path, seconds)
            return false
        }
        return helper.terminationStatus == 0
    }

    /// Files that did not answer since S.A.M. started.
    public static var skipped: [String] { unresponsive.withLock { $0.sorted() } }
}
#endif
