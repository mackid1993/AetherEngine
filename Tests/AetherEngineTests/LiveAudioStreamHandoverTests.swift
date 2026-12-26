import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A live MPEG-TS source whose played audio stream stops while another audio stream carries on: after a
/// clock restart the next program can leave a stream out, or carry its sound on another one.
@Suite("Live audio: the played stream ends and another carries on", .timeLimit(.minutes(3)))
struct LiveAudioStreamHandoverTests {
    // MARK: The native pump

    private static func parameters(_ codec: AVCodecID, rate: Int32, channels: Int32, bitRate: Int64) -> AVCodecParameters {
        var value = AVCodecParameters()
        value.codec_id = codec
        value.sample_rate = rate
        value.ch_layout.nb_channels = channels
        value.bit_rate = bitRate
        return value
    }

    @Test("two streams the demuxer reads the same format for can stand in for each other")
    func sameFormatStreams() {
        let bound = Self.parameters(AV_CODEC_ID_AC3, rate: 48_000, channels: 6, bitRate: 384_000)
        let twin = Self.parameters(AV_CODEC_ID_AC3, rate: 48_000, channels: 6, bitRate: 384_000)
        #expect(HLSSegmentProducer.audioStreamsShareFormat(bound, twin, comparingBitRate: true))
        let stereo = Self.parameters(AV_CODEC_ID_AC3, rate: 48_000, channels: 2, bitRate: 384_000)
        #expect(!HLSSegmentProducer.audioStreamsShareFormat(bound, stereo, comparingBitRate: false))
        let aac = Self.parameters(AV_CODEC_ID_AAC, rate: 48_000, channels: 6, bitRate: 384_000)
        #expect(!HLSSegmentProducer.audioStreamsShareFormat(bound, aac, comparingBitRate: false))
    }

    @Test("a stream-copied track also needs the same bit rate, a bridged one does not")
    func bitRateCountsForStreamCopyOnly() {
        let bound = Self.parameters(AV_CODEC_ID_AAC, rate: 48_000, channels: 6, bitRate: 387_566)
        let twin = Self.parameters(AV_CODEC_ID_AAC, rate: 48_000, channels: 6, bitRate: 388_145)
        #expect(HLSSegmentProducer.audioStreamsShareFormat(bound, twin, comparingBitRate: false))
        #expect(!HLSSegmentProducer.audioStreamsShareFormat(bound, twin, comparingBitRate: true))
    }

    @Test("a stream that played beside the bound one takes over only after seconds of delivering alone")
    func besideStreamWaitsForTheBoundOne() {
        // Both streams come back together after 10 s without sound: the other one's first packet is not a hand-over.
        #expect(!HLSSegmentProducer.audioFollowBesideDecision(boundSilentSeconds: 10.1, packetsSinceBound: 1))
        #expect(!HLSSegmentProducer.audioFollowBesideDecision(boundSilentSeconds: 2.0, packetsSinceBound: 90))
        #expect(HLSSegmentProducer.audioFollowBesideDecision(boundSilentSeconds: 3.1, packetsSinceBound: 140))
    }

    @Test("the pump gives the session back only when the bound stream is gone and sound exists elsewhere")
    func pumpGivesTheSessionBack() {
        #expect(HLSSegmentProducer.audioLostDecision(boundDelivered: true, boundSilentSeconds: 5.2, otherAudioPackets: 60))
        #expect(!HLSSegmentProducer.audioLostDecision(boundDelivered: true, boundSilentSeconds: 4.0, otherAudioPackets: 600))
        #expect(!HLSSegmentProducer.audioLostDecision(boundDelivered: true, boundSilentSeconds: 30, otherAudioPackets: 3))
        #expect(!HLSSegmentProducer.audioLostDecision(boundDelivered: false, boundSilentSeconds: 30, otherAudioPackets: 600))
    }
}
