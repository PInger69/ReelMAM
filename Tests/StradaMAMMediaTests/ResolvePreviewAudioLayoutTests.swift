#if os(macOS)
import Foundation
import StradaMAMCore
import Testing
@testable import StradaMAMMedia

@Suite struct ResolvePreviewAudioLayoutTests {
    private func probe(_ streams: String) throws -> FFProbeResult {
        try JSONDecoder().decode(FFProbeResult.self, from: Data(#"{"format":{},"streams":[\#(streams)]}"#.utf8))
    }

    private func audio(_ channels: Int, _ layout: String?, codec: String = "pcm_s24le") -> String {
        let label = layout.map { #","channel_layout":"\#($0)""# } ?? ""
        return #"{"codec_type":"audio","codec_name":"\#(codec)","sample_rate":"48000","channels":\#(channels)\#(label)}"#
    }

    // Blackmagic RAW records stereo PCM with no layout; the same samples copied into a MOV report "stereo".
    @Test func unlabelledStereoFromBlackmagicRAWMatchesItsPackagedMOV() throws {
        let original = try probe(#"{"codec_type":"video"},"# + audio(2, "unknown") + #",{"codec_type":"data"}"#)
        let preview = try probe(#"{"codec_type":"video","codec_name":"hevc"},"# + audio(2, "stereo"))
        #expect(ResolvePreviewEncoder.audioTrackLayouts(original) == ResolvePreviewEncoder.audioTrackLayouts(preview))
    }

    @Test func missingLabelIsTreatedLikeUnknown() throws {
        #expect(ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(2, nil))) ==
                ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(2, "stereo"))))
        #expect(ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(1, nil))) ==
                ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(1, "mono"))))
    }

    @Test func realLayoutChangesAreStillRejected() throws {
        let stereo = ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(2, "stereo")))
        #expect(stereo != ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(2, "downmix"))))
        #expect(stereo != ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(2, "stereo", codec: "pcm_s16le"))))
        #expect(stereo != ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(2, "unknown") + "," + audio(2, "unknown"))))
        // Only 1 and 2 channels have an implied label; an unlabelled multichannel track must match exactly.
        #expect(ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(6, "unknown"))) !=
                ResolvePreviewEncoder.audioTrackLayouts(try probe(audio(6, "5.1"))))
    }
}
#endif
