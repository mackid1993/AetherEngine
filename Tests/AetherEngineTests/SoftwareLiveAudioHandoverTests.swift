import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A software live session whose played audio stream stops while another audio stream carries on: after a
/// clock restart the next program can leave a stream out, or carry its sound on another one.
@Suite("Software live audio: the played stream ends and another carries on", .timeLimit(.minutes(3)))
struct SoftwareLiveAudioHandoverTests {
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
            if let e = watch.played(atSeconds: t) { events.append(e) }
            watch.other(2)
        }
        for i in 25..<200 {
            if let e = watch.video(atSeconds: 100 + Double(i) * 0.04) { events.append(e) }
            watch.other(2)
            watch.other(2)
        }
        #expect(events.count == 1)
        if case .lost(let at, let delivering, let behindClockStep)? = events.first {
            #expect(abs(at - 100.96) < 0.001)
            #expect(delivering == [2])
            #expect(!behindClockStep)
        } else {
            Issue.record("expected a loss")
        }
        #expect(watch.played(atSeconds: 108) == .resumed)
    }

    @Test("a loss behind a clock step the played stream did not follow says so")
    func lossBehindAClockStep() {
        func lossIsBehindAStep(trailingSoundAt trailing: Double?, soundFollowsAt following: Double?) -> Bool? {
            var watch = LiveAudioWatch()
            var behind: Bool?
            for i in 0..<200 {
                let t = 100 + Double(i) * 0.04
                // The picture crosses the step at 102 s; folded, its times run on.
                if i == 50 { watch.videoCrossedClockStep(atSeconds: t) }
                if case .lost(_, _, let behindClockStep)? = watch.video(atSeconds: t) { behind = behindClockStep }
                if t < 101 { _ = watch.played(atSeconds: t) }
                // Sound of the old program read after the picture crossed lies before the step.
                if let trailing, i == 55 { _ = watch.played(atSeconds: trailing) }
                if let following, i == 60 { _ = watch.played(atSeconds: following) }
                watch.other(2)
            }
            return behind
        }
        #expect(lossIsBehindAStep(trailingSoundAt: nil, soundFollowsAt: nil) == true)
        #expect(lossIsBehindAStep(trailingSoundAt: 100.3, soundFollowsAt: nil) == true)
        // The played stream crossed too and stopped later: a pause, not an absence.
        #expect(lossIsBehindAStep(trailingSoundAt: nil, soundFollowsAt: 102.3) == false)
    }

    @Test("a stream that paused before a clock step and is absent behind it is reported again")
    func pauseThenAbsentBehindAStep() {
        var watch = LiveAudioWatch()
        var steps: [Bool] = []
        for i in 0..<400 {
            let t = 100 + Double(i) * 0.04
            if i == 200 { watch.videoCrossedClockStep(atSeconds: t) }
            if case .lost(_, _, let behindClockStep)? = watch.video(atSeconds: t) { steps.append(behindClockStep) }
            if t < 101 { _ = watch.played(atSeconds: t) }
            watch.other(2)
        }
        #expect(steps == [false, true])
    }

    @Test("a pause that ends in the program behind a clock step is no loss of that program's sound")
    func pauseAcrossAStep() {
        var watch = LiveAudioWatch()
        var events: [LiveAudioWatch.Event] = []
        for i in 0..<400 {
            let t = 100 + Double(i) * 0.04
            if i == 200 { watch.videoCrossedClockStep(atSeconds: t) }
            if let event = watch.video(atSeconds: t) { events.append(event) }
            watch.other(2)
            // It pauses at 101 s and is back half a second behind the step at 108 s.
            if t < 101 || t > 108.5, let event = watch.played(atSeconds: t) { events.append(event) }
        }
        #expect(events.count == 2)
        if case .lost(_, _, let behindClockStep)? = events.first { #expect(!behindClockStep) } else { Issue.record("no loss before the step") }
        #expect(events.last == .resumed)
    }

    @Test("a source whose audio stops altogether, or a stream that never delivered, is not reported")
    func nothingToMoveTo() {
        var silent = LiveAudioWatch()
        _ = silent.video(atSeconds: 1)
        _ = silent.played(atSeconds: 1)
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
        _ = watch.played(atSeconds: 10)
        for i in 1..<60 {
            #expect(watch.video(atSeconds: 10 + Double(i) * 0.04) == nil)
            watch.other(2); watch.other(2)
        }
        #expect(watch.played(atSeconds: 12.4) == nil)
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

    @Test("without a clock step only a stream of the played one's language takes over")
    func successorWithoutAClockStep() {
        let active = track(1, "aac", "eng", 6)
        let tracks = [active, track(2, "aac", "spa", 6), track(3, "aac", nil, 6), track(4, "ac3", "eng", 2)]
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2], sameLanguageOnly: true) == nil)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 4], sameLanguageOnly: true) == 4)
        // An untagged stream names no other language.
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 3], sameLanguageOnly: true) == 3)
    }

    /// The reproduction kit's clips, one after the other as a live source sends them: streams 257 and 258, then
    /// a program whose only sound is on 259.
    @Test("an audio stream the source adds after the open is found once, and nothing else is")
    func lateStreamIsFound() throws {
        let clips = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Probes/LiveTSDiscontinuities/clips")
        var data = try Data(contentsOf: clips.appendingPathComponent("programA.ts"))
        data.append(try Data(contentsOf: clips.appendingPathComponent("programB-ac3-stream-259.ts")))
        let demuxer = Demuxer()
        try demuxer.open(reader: ProbeRecordingReader(data: data), formatHint: "mpegts", isLive: true)
        defer { demuxer.close() }
        let played = demuxer.audioStreamIndex, video = demuxer.videoStreamIndex
        var kept = SoftwarePlaybackHost.alternateAudioStreams(of: demuxer, reference: played)
        #expect(kept.count == 1)
        let fromTheStart = Set(kept.keys)
        var found: [Int32] = []
        while let packet = try demuxer.readPacket() {
            let stream = packet.pointee.stream_index
            if let timeBase = SoftwarePlaybackHost.lateAudioTimeBase(of: stream, played: played, videoStreamIndex: video,
                                                                     kept: kept, demuxer: demuxer) {
                #expect(abs(timeBase - 1.0 / 90_000) < 1e-9)
                kept[stream] = timeBase
                found.append(stream)
            }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&owned)
        }
        #expect(found.count == 1)
        #expect(!fromTheStart.contains(try #require(found.first)))
        #expect(demuxer.audioTrackInfos().contains { Int32($0.id) == found.first })
    }

    @Test("requests for a fresh session over lost sound are kept apart, and a refused one says when to ask again")
    @MainActor
    func requestsAreSpaced() throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        let host = SoftwarePlaybackHost()
        var requests = 0
        let subscription = engine.liveSourceReset.sink { _ in requests += 1 }
        defer { subscription.cancel() }
        #expect(engine.handleLiveAudioLost(delivering: [7], behindClockStep: true, host: host) == nil)
        #expect(requests == 1)
        let wait = try #require(engine.handleLiveAudioLost(delivering: [7], behindClockStep: true, host: host))
        #expect(wait > 0 && wait <= LiveAudioLossSpacing.seconds)
        #expect(requests == 1)
        // Without a clock step the session is not given back, so there is nothing to ask for again.
        #expect(engine.handleLiveAudioLost(delivering: [7], behindClockStep: false, host: host) == nil)
    }

    @Test("a refused request is made again, until the stream is back")
    @MainActor
    func refusedRequestIsRepeated() async throws {
        let host = SoftwarePlaybackHost()
        var calls = 0
        host.onLiveAudioLost = { _, _ in
            calls += 1
            return calls < 3 ? 0.05 : nil
        }
        host.handleLiveAudioWatch(.lost(atSeconds: 0, delivering: [7], behindClockStep: true))
        // The task ends by itself once a request went through, so nothing can ask after it.
        await (try #require(host.liveAudioLossTask)).value
        #expect(calls == 3)
        #expect(host.liveAudioLossTask == nil)

        calls = 0
        host.onLiveAudioLost = { _, _ in
            calls += 1
            return 0.3
        }
        host.handleLiveAudioWatch(.lost(atSeconds: 0, delivering: [7], behindClockStep: true))
        let waiting = try #require(host.liveAudioLossTask)
        try await waitFor { calls == 1 }
        host.handleLiveAudioWatch(.resumed)
        await waiting.value
        #expect(calls == 1)
        #expect(host.liveAudioLossTask == nil)
    }

    @Test("waiting to ask again does not keep a closed session")
    @MainActor
    func waitingKeepsNothing() async throws {
        var host: SoftwarePlaybackHost? = SoftwarePlaybackHost()
        weak let released = host
        var calls = 0
        host?.onLiveAudioLost = { _, _ in
            calls += 1
            return 20
        }
        host?.handleLiveAudioWatch(.lost(atSeconds: 0, delivering: [7], behindClockStep: true))
        try await waitFor { calls == 1 }
        host = nil
        try await waitFor { released == nil }
        #expect(released == nil)
    }

    @Test("the spacing says how long is left")
    func spacing() {
        let spacing = LiveAudioLossSpacing()
        #expect(spacing.secondsUntilMayAsk(now: 100) == 0)
        spacing.noteAsked(now: 100)
        #expect(spacing.secondsUntilMayAsk(now: 105) == LiveAudioLossSpacing.seconds - 5)
        #expect(!spacing.mayAsk(now: 105))
        #expect(spacing.secondsUntilMayAsk(now: 100 + LiveAudioLossSpacing.seconds) == 0)
        #expect(spacing.mayAsk(now: 100 + LiveAudioLossSpacing.seconds))
    }
}
