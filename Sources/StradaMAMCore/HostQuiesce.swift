import Foundation

/// Lets the host stop its work on shared storage before the process exits.
///
/// The Avid NEXIS file system driver leaves a process unkillable (stuck "exiting" until the Mac
/// restarts) when the process ends while one of its threads is inside a NEXIS read. Tested on SAM
/// HOST Prime: a process that exits mid-read sticks every time; one whose reads have returned and
/// whose files are closed exits cleanly. Quitting S.A.M. therefore asks every reader of shared
/// storage (scans, transcription, analysis, thumbnails, playback streams, copies) to stop at its
/// next step and waits for the reads in flight to return before the app exits.
public enum HostQuiesce {
    public struct Stopping: Error {}

    private static let lock = NSLock()
    nonisolated(unsafe) private static var stopping = false
    nonisolated(unsafe) private static var active = 0

    /// True once quitting has begun: readers of shared storage end at their next step.
    public static var isStopping: Bool { lock.withLock { stopping } }

    /// Throws `Stopping` once quitting has begun.
    public static func check() throws { if isStopping { throw Stopping() } }

    /// Runs work that reads shared storage and counts it until it returns. Once quitting has
    /// begun, the work does not start and `Stopping` is thrown.
    public static func during<T>(_ work: () throws -> T) throws -> T {
        try enter()
        defer { leave() }
        return try work()
    }

    public static func during<T>(_ work: () async throws -> T) async throws -> T {
        try enter()
        defer { leave() }
        return try await work()
    }

    /// Begins quitting and waits up to `timeout` for running work to stop. Returns whether it all stopped.
    @discardableResult
    public static func stop(waitingUpTo timeout: TimeInterval) -> Bool {
        lock.withLock { stopping = true }
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if running == 0 { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return running == 0
    }

    /// Work still running on shared storage.
    public static var running: Int { lock.withLock { active } }

    /// Counts work that reads shared storage until the matching `end()`; use as
    /// `try HostQuiesce.begin(); defer { HostQuiesce.end() }`. Throws `Stopping` once quitting has begun.
    public static func begin() throws { try enter() }
    public static func end() { leave() }

    private static func enter() throws {
        try lock.withLock {
            if stopping { throw Stopping() }
            active += 1
        }
    }

    private static func leave() { lock.withLock { active -= 1 } }

    /// Tests only: undoes `stop` so later tests can run.
    static func resumeForTesting() { lock.withLock { stopping = false } }
}
