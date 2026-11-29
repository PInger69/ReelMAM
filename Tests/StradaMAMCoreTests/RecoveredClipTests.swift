import Foundation
import Testing
@testable import StradaMAMCore

@Suite struct RecoveredClipTests {
    private struct Fixture {
        let catalog: Catalog
        let partial, complete: Asset
        let proxy: ProxyRecord
        let proof: RecoveredClipProof

        init() throws {
            catalog = try Catalog.inMemory()
            var interrupted = Asset(sourcePath: "/recovery/Interrupted.mov", fileSize: 100)
            interrupted.fingerprint = "100-partial"
            partial = try catalog.save(interrupted)
            var camera = Asset(sourcePath: "/recovery/Camera.mov", fileSize: 200, width: 1920, height: 1080, durationFrames: 60)
            camera.fingerprint = "200-complete"
            complete = try catalog.save(camera)
            proxy = ProxyRecord(assetID: complete.id, path: "/managed/Camera.mov", preset: .remoteHEVC, status: .ready)
            proof = RecoveredClipProof(partialAssetID: partial.id, recoveredAssetID: complete.id,
                                       partialFingerprint: "100-partial", recoveredFingerprint: "200-complete",
                                       matchedBytes: 100, prefixSHA256: String(repeating: "a", count: 64))
        }
    }

    @Test func recordsAnExactPrefixWithoutChangingEitherMediaIdentity() throws {
        let f = try Fixture()
        #expect(throws: RecoveredClipError.ineligible) { try f.catalog.recordRecoveredClip(f.proof) }
        try f.catalog.save(f.proxy)
        try f.catalog.recordRecoveredClip(f.proof)
        try f.catalog.recordRecoveredClip(f.proof)
        #expect(try f.catalog.recoveredClip(forPartialID: f.partial.id) == f.proof)
        #expect(try f.catalog.activeRecoveredClipIDs() == [f.partial.id])
        #expect(try f.catalog.browseableAssetCount() == 1)
        #expect(try f.catalog.asset(id: f.partial.id)?.sourcePath == f.partial.sourcePath)
        #expect(try f.catalog.asset(id: f.partial.id)?.fingerprint == f.partial.fingerprint)
        #expect(try f.catalog.asset(id: f.complete.id)?.sourcePath == f.complete.sourcePath)
        #expect(try f.catalog.asset(id: f.complete.id)?.editorSourceRevision == f.complete.editorSourceRevision)
        #expect(try f.catalog.proxies(forAsset: f.partial.id).isEmpty)
        #expect(try f.catalog.proxies(forAsset: f.complete.id).map(\.id) == [f.proxy.id])
    }

    @Test func refusesAndRevealsClipsWithAnnotations() throws {
        let f = try Fixture()
        try f.catalog.save(f.proxy)
        let marker = Marker(assetID: f.partial.id, inFrame: 0, name: "Retain this note")
        try f.catalog.save(marker)
        #expect(throws: RecoveredClipError.ineligible) { try f.catalog.recordRecoveredClip(f.proof) }
        try f.catalog.deleteMarker(marker)
        try f.catalog.recordRecoveredClip(f.proof)
        try f.catalog.save(marker)
        #expect(try f.catalog.activeRecoveredClipIDs().isEmpty)
        #expect(try f.catalog.browseableAssetCount() == 2)
        #expect(try f.catalog.markers(forAsset: f.partial.id).map(\.name) == ["Retain this note"])
    }

    @Test func invalidatesOnEitherSourceRevisionAndRejectsIncompleteProof() throws {
        let f = try Fixture()
        try f.catalog.save(f.proxy)
        let invalid = RecoveredClipProof(partialAssetID: f.partial.id, recoveredAssetID: f.complete.id,
                                         partialFingerprint: f.proof.partialFingerprint, recoveredFingerprint: f.proof.recoveredFingerprint,
                                         matchedBytes: 99, prefixSHA256: f.proof.prefixSHA256)
        #expect(throws: RecoveredClipError.invalidProof) { try f.catalog.recordRecoveredClip(invalid) }
        try f.catalog.recordRecoveredClip(f.proof)
        var changed = f.partial
        changed.fingerprint = "100-changed"
        _ = try f.catalog.save(changed)
        #expect(try f.catalog.recoveredClip(forPartialID: f.partial.id) == nil)
        _ = try f.catalog.save(f.partial)
        #expect(try f.catalog.recoveredClip(forPartialID: f.partial.id) == f.proof)
        changed = f.complete
        changed.fingerprint = "200-changed"
        _ = try f.catalog.save(changed)
        #expect(try f.catalog.recoveredClip(forPartialID: f.partial.id) == nil)
        #expect(try f.catalog.browseableAssetCount() == 2)
    }
}
