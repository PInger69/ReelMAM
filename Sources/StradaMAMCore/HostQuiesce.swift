// Apple platforms only: os.log and OSAllocatedUnfairLock are Darwin-only.
#if canImport(CryptoKit) && canImport(Network)
import Foundation
import os

/// Lets the host stop its background work on shared storage before the process exits.
///
/// The Avid NEXIS file system driver leaves a process unkillable (stuck "exiting" until the Mac
/// restarts) when the process ends while one of its threads is inside a NEXIS call. Quitting
/// S.A.M. therefore asks the long walks over shared storage to stop at their next step and waits
/// for the calls in flight to return before the app exits.
public enum HostQuiesce {
    public struct Stopping: Error {}

    private struct State { var stopping = false; var active = 0 }
    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// True once quitting has begun: walks over shared storage end at their next step.
    public static var isStopping: Bool { state.withLock { $0.stopping } }

    /// Throws `Stopping` once quitting has begun.
    public static func check() throws { if isStopping { throw Stopping() } }

    /// Runs work that touches shared storage and counts it until it returns. Once quitting has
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
        state.withLock { $0.stopping = true }
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if state.withLock({ $0.active }) == 0 { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return state.withLock { $0.active } == 0
    }

    /// Work still running on shared storage.
    public static var running: Int { state.withLock { $0.active } }

    private static func enter() throws {
        try state.withLock { state in
            if state.stopping { throw Stopping() }
            state.active += 1
        }
    }

    private static func leave() { state.withLock { $0.active -= 1 } }
}
#endif
