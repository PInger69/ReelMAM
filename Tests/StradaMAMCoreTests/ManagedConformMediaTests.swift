#if canImport(CryptoKit)
import CryptoKit
import Foundation
import Testing
@testable import StradaMAMCore

@Suite struct ManagedConformMediaTests {
    @Test func aVerifiedConformFileIsBoundToOneCameraRevision() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try Catalog.inMemory()
        let camera = directory.appendingPathComponent("camera.mov")
        let managed = directory.appendingPathComponent("conform.mov")
        let originalBytes = Data(repeating: 10, count: 128)
        let managedBytes = Data(repeating: 20, count: 128)
        try originalBytes.write(to: camera)
        try managedBytes.write(to: managed)
        var clip = Asset(sourcePath: camera.path, fileSize: Int64(originalBytes.count), width: 1920, height: 1080,
                         durationFrames: 48, startTimecodeFrames: 86400, audioChannels: 2)
        clip.fingerprint = try #require(SourceFingerprint.compute(path: camera.path))
        let original = try catalog.save(clip)
        let revision = try #require(original.editorSourceRevision)
        let managedFingerprint = try #require(SourceFingerprint.compute(path: managed.path))
        let digest = SHA256.hash(data: managedBytes).map { String(format: "%02x", $0) }.joined()
        func proof(for sourceRevision: String) -> ManagedConformMedia {
            ManagedConformMedia(assetID: original.id, sourceRevision: sourceRevision, path: managed.path,
                               fingerprint: managedFingerprint, sha256: digest)
        }
        #expect(try catalog.finishingAsset(original).sourcePath == camera.path)
        #expect(throws: ManagedConformError.invalid) { try catalog.recordManagedConformMedia([proof(for: "old-revision")]) }
        #expect(try catalog.managedConformMedia(forAssetID: original.id) == nil)
        try catalog.recordManagedConformMedia([proof(for: revision)])
        try catalog.recordManagedConformMedia([proof(for: revision)])
        #expect(try catalog.managedConformMedia(forAssetID: original.id) == proof(for: revision))

        let conform = try catalog.finishingAsset(original)
        #expect(conform.sourcePath == managed.path && conform.id == original.id && conform.editorSourceRevision == revision)
        #expect(conform.durationFrames == original.durationFrames && conform.audioChannels == original.audioChannels)
        #expect(conform.startTimecode == original.startTimecode)
        #expect(try catalog.asset(id: original.id)?.sourcePath == camera.path)

        try Data(repeating: 0, count: managedBytes.count).write(to: managed)
        #expect(throws: ManagedConformError.unavailable) { _ = try catalog.finishingAsset(original) }
        try FileManager.default.removeItem(at: managed)
        #expect(throws: ManagedConformError.unavailable) { _ = try catalog.finishingAsset(original) }
        try managedBytes.write(to: managed)

        let corrected = directory.appendingPathComponent("corrected.mov")
        try managedBytes.write(to: corrected)
        let replacement = ManagedConformMedia(assetID: original.id, sourceRevision: revision, path: corrected.path,
                                              fingerprint: managedFingerprint, sha256: digest)
        try catalog.save(ProxyRecord(assetID: original.id, path: "failed.mov", preset: .remoteHEVC, status: .failed))
        try catalog.recordManagedConformMedia([replacement])
        #expect(try catalog.finishingAsset(original).sourcePath == corrected.path)
        try catalog.save(ProxyRecord(assetID: original.id, path: "ready.mov", preset: .remoteHEVC, status: .ready))
        #expect(throws: ManagedConformError.invalid) { try catalog.recordManagedConformMedia([proof(for: revision)]) }

        var changedCamera = original
        try Data(repeating: 0, count: originalBytes.count).write(to: camera)
        changedCamera.fingerprint = try #require(SourceFingerprint.compute(path: camera.path))
        let changed = try catalog.save(changedCamera)
        #expect(changed.id == original.id && changed.editorSourceRevision != revision)
        #expect(throws: ManagedConformError.unavailable) { _ = try catalog.finishingAsset(changed) }
    }
}
#endif
