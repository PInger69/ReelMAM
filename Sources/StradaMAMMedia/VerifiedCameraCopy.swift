#if os(macOS)
import CryptoKit
import Darwin
import Foundation

struct CameraCopyError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Offloads one camera file. All writes go to a resumable sibling on the destination.
public enum VerifiedCameraCopy {
    static let chunkSize = 4 * 1024 * 1024

    /// Work counts camera bytes, then independently reread destination bytes.
    public static func copy(to path: String, size: Int64,
                            privateBatch: Bool = false,
                            read: (Int64, Int) async throws -> Data,
                            progress: (Int64) async -> Void) async throws -> String {
        guard size > 0 else { throw CameraCopyError("The camera reported an empty file.") }
        let partial = path + ".ingest-partial"
        let existing = FileManager.default.fileExists(atPath: path)
        let working = existing ? path : partial
        let access = existing ? O_RDONLY : (O_RDWR | O_CREAT)
        let flags = access | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK
        var fd = open(working, flags, 0o600)
        // A previous attempt can be completing its close when a stopped transfer is retried.
        for _ in 0..<4 where fd < 0 && errno == EWOULDBLOCK {
            try await Task.sleep(for:.milliseconds(75))
            fd = open(working, flags, 0o600)
        }
        guard fd >= 0 else { throw posixError("Could not open or lock", working) }
        let disk = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            _ = flock(fd, LOCK_UN)
            try? disk.close()
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              existing || info.st_nlink == 1 else {
            throw CameraCopyError("Expected a regular destination file at \(working).")
        }
        let prior = info.st_size
        guard existing ? prior == size : prior <= size else {
            throw CameraCopyError("The existing file at \(working) has a conflicting size. Choose a different destination.")
        }

        let clock = ContinuousClock()
        var lastUpdate = clock.now
        var sourceHash = SHA256()
        var offset: Int64 = 0
        while offset < size {
            try Task.checkCancellation()
            let length = Int(min(Int64(chunkSize), size - offset))
            let block = try await read(offset, length)
            guard !block.isEmpty, block.count <= length else {
                throw CameraCopyError("Invalid camera read at byte \(offset). The destination was preserved.")
            }
            try autoreleasepool {
                if !existing {
                    let overlap = Int(min(Int64(block.count), max(0, prior - offset)))
                    if overlap > 0 {
                        guard try disk.read(upToCount: overlap) == block.prefix(overlap) else {
                            throw CameraCopyError("The saved partial differs from the camera near byte \(offset). Choose a different destination.")
                        }
                    }
                    if overlap < block.count { try disk.write(contentsOf: block.dropFirst(overlap)) }
                }
                sourceHash.update(data: block)
            }
            offset += Int64(block.count)
            if offset == size || clock.now - lastUpdate >= .milliseconds(250) {
                await progress(offset)
                lastUpdate = clock.now
            }
        }
        if !existing { try disk.synchronize() }
        try disk.seek(toOffset: 0)
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_size == size else {
            throw CameraCopyError("The destination size changed before verification.")
        }
        var diskHash = SHA256()
        var checked: Int64 = 0
        while checked < size {
            try Task.checkCancellation()
            checked += try autoreleasepool {
                guard let block = try disk.read(upToCount: Int(min(Int64(chunkSize), size - checked))), !block.isEmpty else {
                    throw CameraCopyError("The destination ended early during verification.")
                }
                diskHash.update(data: block)
                return Int64(block.count)
            }
            if checked == size || clock.now - lastUpdate >= .milliseconds(250) {
                await progress(size + checked)
                lastUpdate = clock.now
            }
        }
        let digest = sourceHash.finalize()
        var after = stat()
        guard digest == diskHash.finalize(), lstat(working, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, after.st_size == size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw CameraCopyError("The destination failed SHA-256 verification or changed during the check. Its contents were preserved.")
        }
        if !existing, renamex_np(partial, path, UInt32(RENAME_EXCL)) != 0 {
            // Some volumes support exclusive hard-link creation but lack exclusive rename.
            let code = errno
            guard code == ENOTSUP || code == ENOSYS else {
                throw posixError("Could not publish the verified partial at", path)
            }
            if link(partial, path) == 0 {
                _ = unlink(partial)
            } else {
                // SMB can lack both operations. Only the station's uniquely reserved batch
                // directory has a single trusted writer and permits this final rename.
                var target = stat()
                guard privateBatch, (errno == ENOTSUP || errno == ENOSYS),
                      lstat(path, &target) != 0, errno == ENOENT, rename(partial, path) == 0 else {
                    throw posixError("Could not publish the verified partial at", path)
                }
            }
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func posixError(_ action: String, _ path: String) -> CameraCopyError {
        let reason = String(cString: strerror(errno))
        return CameraCopyError("\(action) \(path): \(reason).")
    }
}
#endif
