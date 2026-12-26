import Testing
@testable import AetherEngine

/// A live session whose audio stream ends at a new file must not play on without sound.
struct LiveAudioNeverSilentTests {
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

    @Test("a short gap at a splice is not a loss")
    func shortGap() {
        var watch = LiveAudioWatch()
        _ = watch.video(atSeconds: 10)
        _ = watch.played()
        for i in 1..<60 {
            #expect(watch.video(atSeconds: 10 + Double(i) * 0.04) == nil)
            watch.other(2); watch.other(2)
        }
        #expect(watch.played() == nil)
    }

    @Test("a played stream that changes its codec is reported once, with nothing to move to")
    func formatChange() {
        var watch = LiveAudioWatch()
        _ = watch.video(atSeconds: 20)
        _ = watch.played()
        _ = watch.video(atSeconds: 20.04)
        #expect(watch.playedFormatChanged() == .lost(atSeconds: 20.04, delivering: []))
        #expect(watch.playedFormatChanged() == nil)
    }

    @Test("the session acts where its clock stops for the missing sound, a little short of the loss")
    func playheadStopsShortOfTheLoss() {
        // The sound of the old file ended 0.9 s before its picture, so the clock waits at 31.3 s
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

    @Test("the native pump gives the session back only when the bound stream is gone and sound exists elsewhere")
    func nativeDecision() {
        #expect(HLSSegmentProducer.audioLostDecision(boundDelivered: true, boundSilentSeconds: 5.2, otherAudioPackets: 60))
        #expect(!HLSSegmentProducer.audioLostDecision(boundDelivered: true, boundSilentSeconds: 4.0, otherAudioPackets: 600))
        #expect(!HLSSegmentProducer.audioLostDecision(boundDelivered: true, boundSilentSeconds: 30, otherAudioPackets: 3))
        #expect(!HLSSegmentProducer.audioLostDecision(boundDelivered: false, boundSilentSeconds: 30, otherAudioPackets: 600))
    }
}
