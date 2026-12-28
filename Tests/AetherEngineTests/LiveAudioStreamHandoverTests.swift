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

    @Test("a stream beside the bound one takes over only behind a clock step, after seconds of delivering alone")
    func besideStreamWaitsForTheBoundOne() {
        func decision(silent: Double, packets: Int, secondChoice: Bool = false, behindStep: Bool = true) -> Bool {
            HLSSegmentProducer.audioFollowBesideDecision(boundSilentSeconds: silent, packetsSinceBound: packets,
                                                         isSecondChoice: secondChoice, boundBehindClockStep: behindStep)
        }
        // Both streams come back together after 10 s without sound: the other one's first packet is not a hand-over.
        #expect(!decision(silent: 10.1, packets: 1))
        #expect(!decision(silent: 2.0, packets: 90))
        #expect(decision(silent: 3.1, packets: 140))
        // Without a step the bound stream is only pausing, whatever the other one is.
        #expect(!decision(silent: 30, packets: 900, behindStep: false))
        #expect(!decision(silent: 30, packets: 900, secondChoice: true, behindStep: false))
        // Another language or an audio description lets a better one go first.
        #expect(!decision(silent: 3.5, packets: 160, secondChoice: true))
        #expect(decision(silent: 4.1, packets: 190, secondChoice: true))
    }

    @Test("the track goes back to the chosen stream when it delivers steadily or followed a step the stand-in did not")
    func returnToTheChosenStream() {
        #expect(!HLSSegmentProducer.audioReturnDecision(chosenPackets: 20, packetsSinceBound: 1, boundBehindClockStep: false))
        #expect(!HLSSegmentProducer.audioReturnDecision(chosenPackets: 20, packetsSinceBound: 20, boundBehindClockStep: false))
        #expect(HLSSegmentProducer.audioReturnDecision(chosenPackets: 48, packetsSinceBound: 1, boundBehindClockStep: false))
        #expect(HLSSegmentProducer.audioReturnDecision(chosenPackets: 8, packetsSinceBound: 8, boundBehindClockStep: true))
        #expect(!HLSSegmentProducer.audioReturnDecision(chosenPackets: 7, packetsSinceBound: 7, boundBehindClockStep: true))
    }

    @Test("a stream that stands in is published, and the choice is kept beside it")
    @MainActor
    func standInKeepsTheChoice() throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        func track(_ id: Int) -> TrackInfo {
            TrackInfo(id: id, name: "a\(id)", codec: "aac", language: nil, channels: 2, isDefault: id == 1)
        }
        engine.audioTracks = [track(1), track(2)]
        engine.activeAudioTrackIndex = 2
        engine.noteLiveAudioStreamChanged(to: 5, chosen: 2, tracks: [track(1), track(2), track(5)])
        #expect(engine.activeAudioTrackIndex == 5)
        #expect(engine.audioTracks.map(\.id) == [1, 2, 5])
        #expect(engine.chosenAudioTrackIndex == 2)
        // A rebuild meanwhile opens the choice.
        #expect(engine.consumeReloadSelection().audioTrackIndex == 2)
        engine.noteLiveAudioStreamChanged(to: 2, chosen: 2, tracks: [])
        #expect(engine.activeAudioTrackIndex == 2)
        #expect(engine.liveAudioStandInFor == nil)
    }

    @Test("the pump gives the session back only when the bound stream is gone and sound exists elsewhere")
    func pumpGivesTheSessionBack() {
        func decision(delivered: Bool = true, behindStep: Bool = true, silent: Double, others: Int) -> Bool {
            HLSSegmentProducer.audioLostDecision(boundDelivered: delivered, boundBehindClockStep: behindStep,
                                                 boundSilentSeconds: silent, otherAudioPackets: others)
        }
        #expect(decision(silent: 5.2, others: 60))
        #expect(!decision(silent: 4.0, others: 600))
        #expect(!decision(silent: 30, others: 3))
        #expect(!decision(delivered: false, silent: 30, others: 600))
        // Without a clock step the bound stream is only pausing.
        #expect(!decision(behindStep: false, silent: 30, others: 600))
    }
}
