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

    // MARK: The software read loops

    private func track(_ id: Int, _ codec: String, _ language: String?, _ channels: Int) -> TrackInfo {
        TrackInfo(id: id, name: "a\(id)", codec: codec, language: language, channels: channels, isDefault: id == 1)
    }

    @Test("the played stream ending while another carries on is reported once, at its last packet")
    func lossIsReported() {
        var watch = LiveAudioWatch()
        var events: [LiveAudioWatch.Event] = []
        for i in 0..<25 {
            let t = 100 + Double(i) * 0.04
            if let e = watch.video(atSeconds: t) { events.append(e) }
            if let e = watch.played() { events.append(e) }
            watch.other(2)
        }
        for i in 25..<200 {
            if let e = watch.video(atSeconds: 100 + Double(i) * 0.04) { events.append(e) }
            watch.other(2)
            watch.other(2)
        }
        #expect(events.count == 1)
        if case .lost(let at, let delivering)? = events.first {
            #expect(abs(at - 100.96) < 0.001)
            #expect(delivering == [2])
        } else {
            Issue.record("expected a loss")
        }
        #expect(watch.played() == .resumed)
    }

    @Test("a source whose audio stops altogether, or a stream that never delivered, is not reported")
    func nothingToMoveTo() {
        var silent = LiveAudioWatch()
        _ = silent.video(atSeconds: 1)
        _ = silent.played()
        for i in 0..<300 { #expect(silent.video(atSeconds: 1 + Double(i) * 0.04) == nil) }
        var never = LiveAudioWatch()
        for i in 0..<300 {
            #expect(never.video(atSeconds: Double(i) * 0.04) == nil)
            never.other(2)
        }
    }

    @Test("two seconds without the played stream after a clock restart are not a loss")
    func shortSilence() {
        var watch = LiveAudioWatch()
        _ = watch.video(atSeconds: 10)
        _ = watch.played()
        for i in 1..<60 {
            #expect(watch.video(atSeconds: 10 + Double(i) * 0.04) == nil)
            watch.other(2); watch.other(2)
        }
        #expect(watch.played() == nil)
    }

    @Test("the session acts where its clock stops for the missing sound, a little short of the loss")
    func playheadStopsShortOfTheLoss() {
        // The old program's sound ended 0.9 s before its picture, so the clock waits at 31.3 s
        // for a loss the watch saw at 32.2 s.
        #expect(LiveAudioWatch.playheadReached(lossAtSeconds: 32.2, currentSeconds: 31.3))
        #expect(!LiveAudioWatch.playheadReached(lossAtSeconds: 32.2, currentSeconds: 20))
    }

    @Test("the successor is the same language first, then the same format, then the earliest")
    func successor() {
        let active = track(1, "aac", "eng", 6)
        let tracks = [active, track(2, "aac", "spa", 6), track(3, "ac3", "eng", 2), track(4, "aac", "eng", 6)]
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 3, 4]) == 4)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 3]) == 3)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2]) == 2)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [9]) == nil)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [1]) == nil)
    }
}
