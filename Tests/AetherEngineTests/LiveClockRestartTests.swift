import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A live MPEG-TS source that starts its clock again from zero, on the native path. A source that
/// carries on with new media does that at a file boundary or in the middle of a program. An origin
/// that restarted its stream does it too, and sends pictures again that were already played (#405).
@Suite("Live clock restart: new media or a replay", .timeLimit(.minutes(3)))
struct LiveClockRestartTests {
    private static func keyframe(_ value: UInt8) -> [UInt8] {
        [0, 0, 0, 1, 0x65, value, value &+ 1, value &+ 2]
    }

    private static func verdict(_ check: inout LiveClockRestartCheck, _ bytes: [UInt8]) -> LiveClockRestartCheck.Verdict {
        bytes.withUnsafeBytes { check.verdict(forKeyframe: $0) }
    }

    private static func remember(_ check: inout LiveClockRestartCheck, _ bytes: [UInt8]) {
        bytes.withUnsafeBytes { check.remember(keyframe: $0) }
    }

    @Test("a keyframe that was not played before the restart is new media")
    func unseenKeyframeIsNewMedia() {
        var check = LiveClockRestartCheck()
        for value in UInt8(0)..<20 { Self.remember(&check, Self.keyframe(value)) }
        #expect(Self.verdict(&check, Self.keyframe(200)) == .newMedia)
    }

    @Test("a keyframe that was played before the restart is the source repeating itself")
    func repeatedKeyframeIsAReplay() {
        var check = LiveClockRestartCheck()
        for value in UInt8(0)..<20 { Self.remember(&check, Self.keyframe(value)) }
        #expect(Self.verdict(&check, Self.keyframe(12)) == .replay)
    }

    @Test("a restart on another picture waits for the next keyframe, and that one ends the wait")
    func restartOnADependentPictureWaits() {
        var check = LiveClockRestartCheck()
        Self.remember(&check, Self.keyframe(1))
        #expect(!check.isAwaitingKeyframe)
        check.restartSeen()
        #expect(check.isAwaitingKeyframe)
        #expect(Self.verdict(&check, Self.keyframe(1)) == .replay)
        #expect(!check.isAwaitingKeyframe)
    }

    @Test("only the latest keyframes are remembered, and a keyframe sent twice is forgotten once")
    func historyIsBounded() {
        var check = LiveClockRestartCheck()
        let twice: [UInt8] = [9, 9, 9, 9]
        Self.remember(&check, twice)
        Self.remember(&check, twice)
        for index in 0..<(LiveClockRestartCheck.rememberedKeyframes - 1) {
            Self.remember(&check, [UInt8(index & 0xFF), UInt8(index >> 8), 7])
        }
        // The first copy has left the history, the second is still in it.
        #expect(Self.verdict(&check, twice) == .replay)
        Self.remember(&check, [1, 2, 3, 4, 5])
        #expect(Self.verdict(&check, twice) == .newMedia)
    }

    /// Feeds keyframes behind a restart the way the pump does and returns the index of the one called a replay.
    private static func replayIndex(_ check: inout LiveClockRestartCheck, behindRestart keyframes: [[UInt8]]) -> Int? {
        if verdict(&check, keyframes[0]) == .replay { return 0 }
        for (index, bytes) in keyframes.enumerated() {
            if bytes.withUnsafeBytes({ check.repeatsPlayedMedia(keyframe: $0) }) { return index }
            remember(&check, bytes)
        }
        return nil
    }

    @Test("an origin that restarts before the place where the session joined is a replay two keyframes later")
    func replayFromBeforeTheJoin() {
        var check = LiveClockRestartCheck()
        for value in UInt8(2)..<20 { Self.remember(&check, Self.keyframe(value)) }
        // The origin starts again at 0. 0 and 1 were never played here, 2 and 3 were.
        #expect(Self.replayIndex(&check, behindRestart: (UInt8(0)..<8).map(Self.keyframe)) == 3)
    }

    @Test("a repeated ident or a still picture behind a restart is not a replay")
    func lookAlikesBehindARestart() {
        let ident = Self.keyframe(100), still = Self.keyframe(150)
        var check = LiveClockRestartCheck()
        for bytes in [Self.keyframe(1), ident, Self.keyframe(2), still, still, still] { Self.remember(&check, bytes) }
        #expect(Self.replayIndex(&check, behindRestart: [Self.keyframe(200), ident, Self.keyframe(201), still, still,
                                                         still, Self.keyframe(202)]) == nil)
    }

    @Test("the comparison ends a few keyframes behind the restart, and without a restart it never runs")
    func comparisonIsBounded() {
        let played = (UInt8(0)..<20).map(Self.keyframe)
        var check = LiveClockRestartCheck()
        for bytes in played { Self.remember(&check, bytes) }
        for bytes in played { #expect(!bytes.withUnsafeBytes { check.repeatsPlayedMedia(keyframe: $0) }) }
        let fresh = (0..<LiveClockRestartCheck.followedKeyframes).map { Self.keyframe(UInt8(100 + $0)) }
        #expect(Self.replayIndex(&check, behindRestart: fresh + played) == nil)
    }

    // MARK: The no-cut watchdog across a clock step

    @Test("a window that crosses a backward clock step still reads the video time it covered")
    func watchdogWindowAcrossAStep() {
        // 4 s of pictures, then the clock steps back 95443.7 s and 6 s more arrive.
        let tb = 1.0 / 90_000
        let before: Int64 = 4 * 90_000
        let first: Int64 = 100 * 90_000
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: first, last: first + 6 * 90_000, beforeSeam: before,
                                                     timeBaseSeconds: tb) == 10)
        // Read straight across the step, the same window went backwards.
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: 8_589_934_592 + first, last: first, beforeSeam: 0,
                                                     timeBaseSeconds: tb) < 0)
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: Int64.min, last: Int64.min, beforeSeam: 0,
                                                     timeBaseSeconds: tb) == -1)
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: Int64.min, last: Int64.min, beforeSeam: before,
                                                     timeBaseSeconds: tb) == 4)
    }

    // MARK: Sound that starts late after the step

    @Test("sound that starts seconds after a clock step keeps its place against the picture")
    func lateSoundKeepsItsPlace() {
        let tb = AVRational(num: 1, den: 90_000)
        // The picture restarted at 1.48 s of the new clock and is 12 s in; the step put it at 40 s of output.
        let videoShift: Int64 = 8_589_934_592 + 133_200 - 3_600_000
        let lastVideo: Int64 = 8_589_934_592 + 133_200 + 1_080_000
        // The sound starts at 11.38 s of the new clock: silent until then, or a stream followed late.
        let firstSound: Int64 = 8_589_934_592 + 1_024_200
        let shift = HLSSegmentProducer.sharedClockAudioShift(
            audioDts: firstSound, videoShift: videoShift, lastVideoSourceDts: lastVideo,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 10)
        #expect(shift == videoShift)
        // Snapped onto the step itself, that packet would play 9.9 s before the picture it belongs to.
        #expect(HLSSegmentProducer.seamDerivedAudioShift(audioBoundarySrcDts: firstSound, seamOutAudioTb: 3_600_000)
                - videoShift == 891_000)
        // A stream that first appears behind the restart is not lifted by 2^33: same clock, one wrap lower.
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: 1_024_200, videoShift: videoShift, lastVideoSourceDts: lastVideo,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 10) == videoShift - 8_589_934_592)
        // Sound that crosses a step of a few seconds first lands the step away from a picture still before
        // it. Half the step is the most it may be off to count as next to the picture.
        #expect(HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: 3) == 1.5)
        #expect(HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: -5) == 2.5)
        #expect(HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: 94_100) == 47_050)
        let before: Int64 = 100 * 90_000, shiftBefore: Int64 = 40 * 90_000
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: before + 3 * 90_000, videoShift: shiftBefore, lastVideoSourceDts: before,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 1.5) == nil)
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: before + 3 * 90_000, videoShift: shiftBefore + 3 * 90_000,
            lastVideoSourceDts: before + 3 * 90_000 + 3_000, videoTimeBase: tb, audioTimeBase: tb,
            toleranceSeconds: 1.5) == shiftBefore + 3 * 90_000)
        // An audio packet that is across a step the picture has not reached is not on its clock yet.
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: firstSound, videoShift: 117_564_919, lastVideoSourceDts: 120_984_585,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 10) == nil)
    }
}
