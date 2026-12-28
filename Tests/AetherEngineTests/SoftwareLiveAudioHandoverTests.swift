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

    /// 25 pictures a second from 100 s on. `played` and `other` say whether that stream has a packet at a time, and
    /// the picture crosses a clock step at each of `steps`.
    private func events(until end: Double, steps: [Double] = [], played: (Double) -> Bool,
                        other: (Double) -> Bool = { _ in true }, otherIsChosen: Bool = false) -> [LiveAudioWatch.Event] {
        var watch = LiveAudioWatch()
        var events: [LiveAudioWatch.Event] = []
        for i in 0..<Int((end - 100) * 25) {
            let t = 100 + Double(i) * 0.04
            if steps.contains(where: { abs($0 - t) < 0.02 }) { watch.videoCrossedClockStep(atSeconds: t) }
            if let e = watch.video(atSeconds: t) { events.append(e) }
            if played(t), let e = watch.played(atSeconds: t) { events.append(e) }
            if other(t) {
                for _ in 0..<2 { if let e = watch.other(2, isChosen: otherIsChosen) { events.append(e) } }
            }
        }
        return events
    }

    @Test("a played stream that is absent behind a clock step is reported once, at its last packet")
    func lossIsReported() {
        let found = events(until: 110, steps: [101], played: { $0 < 100.98 || $0 > 108 })
        #expect(found.count == 2)
        guard case .lost(let at, let delivering)? = found.first else { Issue.record("expected a loss"); return }
        #expect(abs(at - 100.96) < 0.001)
        #expect(delivering == [2])
        #expect(found.last == .resumed)
    }

    @Test("a pause without a clock step is never reported, however long it is")
    func pauseIsNoLoss() {
        #expect(events(until: 140, played: { $0 < 101 }).isEmpty)
        // The stream followed the step and stopped later.
        #expect(events(until: 140, steps: [102], played: { $0 < 101 || ($0 > 102.2 && $0 < 102.4) }).isEmpty)
        // It paused before the step and is back half a second behind it.
        #expect(events(until: 116, steps: [108], played: { $0 < 101 || $0 > 108.5 }).isEmpty)
    }

    @Test("sound of the old program that trails the picture across the step does not count as following it")
    func trailingSound() {
        var watch = LiveAudioWatch()
        var lost = false
        for i in 0..<200 {
            let t = 100 + Double(i) * 0.04
            if i == 50 { watch.videoCrossedClockStep(atSeconds: t) }
            if case .lost? = watch.video(atSeconds: t) { lost = true }
            if t < 101 { _ = watch.played(atSeconds: t) }
            if i == 55 { _ = watch.played(atSeconds: 100.3) }
            watch.other(2)
        }
        #expect(lost)
    }

    @Test("the chosen stream is reported when it delivers steadily again, and when it stops")
    func chosenStreamComesBack() {
        let found = events(until: 120, played: { _ in true }, other: { $0 > 105 && $0 < 112 }, otherIsChosen: true)
        #expect(found.count == 2)
        guard case .chosenIsBack(let at)? = found.first else { Issue.record("expected the return"); return }
        #expect(abs(at - 105.04) < 0.05)
        #expect(found.last == .chosenIsGone)
        // Short bursts are no steady delivery, and a stream nobody chose is not reported.
        #expect(events(until: 120, played: { _ in true }, other: { $0.truncatingRemainder(dividingBy: 3) < 0.5 },
                       otherIsChosen: true).isEmpty)
        #expect(events(until: 120, played: { _ in true }).isEmpty)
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
        #expect(events(until: 110, steps: [101], played: { $0 < 101 || $0 > 103.4 }).isEmpty)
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

    @Test("an untagged track is not the played language, and an audio description comes after the plain sound")
    func successorKnowsItsTags() {
        let active = track(1, "aac", "eng", 2)
        let described = TrackInfo(id: 2, name: "a2", codec: "aac", language: "eng", channels: 2, isDefault: false,
                                  isVisualImpaired: true)
        let tracks = [active, described, track(3, "aac", nil, 2), track(4, "ac3", "eng", 6)]
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 3, 4]) == 4)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [2, 3]) == 2)
        #expect(AetherEngine.liveAudioSuccessor(tracks: tracks, active: active, delivering: [3]) == 3)
    }

    /// The long-GOP fixture twice, one after the other as a live source sends it. The second time its sound is on
    /// PID 259, in the PMT as well.
    private static func sourceThatMovesItsSound() throws -> Data {
        let first = [UInt8](try LongGOPTransportStreamFixture.data())
        var second = first
        func pid(_ at: Int) -> Int { Int(second[at + 1] & 0x1F) << 8 | Int(second[at + 2]) }
        for at in stride(from: 0, to: second.count - 187, by: 188) {
            if pid(at) == 257 {
                second[at + 1] = second[at + 1] & 0xE0 | 1
                second[at + 2] = 3
            } else if pid(at) == 4096, second[at + 1] & 0x40 != 0 {
                var section = at + 4 + (second[at + 3] & 0x20 != 0 ? 1 + Int(second[at + 4]) : 0)
                section += 1 + Int(second[section])
                let end = section + 3 + (Int(second[section + 1] & 0x0F) << 8 | Int(second[section + 2])) - 4
                // The next version of the table, so that it is read again.
                second[section + 5] = second[section + 5] & 0xC1 | ((second[section + 5] >> 1 & 0x1F) + 1) << 1
                var entry = section + 12 + (Int(second[section + 10] & 0x0F) << 8 | Int(second[section + 11]))
                while entry < end {
                    if Int(second[entry + 1] & 0x1F) << 8 | Int(second[entry + 2]) == 257 { second[entry + 2] = 3 }
                    entry += 5 + (Int(second[entry + 3] & 0x0F) << 8 | Int(second[entry + 4]))
                }
                var crc: UInt32 = 0xFFFF_FFFF
                for byte in second[section..<end] {
                    crc ^= UInt32(byte) << 24
                    for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? crc << 1 ^ 0x04C1_1DB7 : crc << 1 }
                }
                for k in 0..<4 { second[end + k] = UInt8(truncatingIfNeeded: crc >> UInt32(24 - 8 * k)) }
            }
        }
        return Data(first + second)
    }

    @Test("an audio stream the source adds after the open is found once, and nothing else is")
    func lateStreamIsFound() throws {
        let demuxer = Demuxer()
        try demuxer.open(reader: ProbeRecordingReader(data: try Self.sourceThatMovesItsSound()), formatHint: "mpegts", isLive: true)
        defer { demuxer.close() }
        let played = demuxer.audioStreamIndex, video = demuxer.videoStreamIndex
        var kept = SoftwarePlaybackHost.alternateAudioStreams(of: demuxer, reference: played)
        #expect(kept.isEmpty)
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
        #expect(engine.handleLiveAudioLost(delivering: [7], host: host) == nil)
        #expect(requests == 1)
        let wait = try #require(engine.handleLiveAudioLost(delivering: [7], host: host))
        #expect(wait > 0 && wait <= LiveAudioLossSpacing.seconds)
        #expect(requests == 1)
    }

    @Test("a refused request is made again, until the stream is back")
    @MainActor
    func refusedRequestIsRepeated() async throws {
        let host = SoftwarePlaybackHost()
        var calls = 0
        host.onLiveAudioLost = { _ in
            calls += 1
            return calls < 3 ? 0.05 : nil
        }
        host.handleLiveAudioWatch(.lost(atSeconds: 0, delivering: [7]))
        // The task ends by itself once a request went through, so nothing can ask after it.
        await (try #require(host.liveAudioLossTask)).value
        #expect(calls == 3)
        #expect(host.liveAudioLossTask == nil)

        calls = 0
        host.onLiveAudioLost = { _ in
            calls += 1
            return 0.3
        }
        host.handleLiveAudioWatch(.lost(atSeconds: 0, delivering: [7]))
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
        host?.onLiveAudioLost = { _ in
            calls += 1
            return 25
        }
        host?.handleLiveAudioWatch(.lost(atSeconds: 0, delivering: [7]))
        try await waitFor { calls == 1 }
        host = nil
        try await waitFor { released == nil }
        #expect(released == nil)
    }

    @Test("the session goes back to the chosen stream when the playhead gets there, and not when it stopped again")
    @MainActor
    func returnIsActedOn() async throws {
        let host = SoftwarePlaybackHost()
        var returns = 0
        host.onChosenLiveAudioBack = { returns += 1 }
        host.handleLiveAudioWatch(.chosenIsBack(atSeconds: 0))
        await (try #require(host.liveAudioReturnTask)).value
        #expect(returns == 1)
        host.handleLiveAudioWatch(.chosenIsBack(atSeconds: 1_000))
        let waiting = try #require(host.liveAudioReturnTask)
        host.handleLiveAudioWatch(.chosenIsGone)
        await waiting.value
        #expect(returns == 1)
        #expect(host.liveAudioReturnTask == nil)
    }

    @Test("requests are further apart than the 20 s in which a host refuses the next one")
    func spacingLeavesRoom() {
        #expect(LiveAudioLossSpacing.seconds >= 25)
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
