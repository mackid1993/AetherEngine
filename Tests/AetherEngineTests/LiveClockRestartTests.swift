import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A live MPEG-TS source that starts its clock again from zero, on the native path. A channel made
/// of files played back to back does that at every new file, with new pictures. An origin that
/// restarted its stream does it too, and sends pictures again that were already played (#405).
@Suite("Live clock restart: new media or a replay")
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

    @Test("a keyframe that was not played before the restart is the next file")
    func nextFileIsNewMedia() {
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

    // MARK: The exact-packet history across the restart

    private static let wrapSeconds = 8_589_934_592.0 / 90_000

    private static func signature(_ stream: LivePacketReplayGuard.Stream, seconds: Double) -> LivePacketReplayGuard.Signature {
        let ticks = Int64((seconds * 90_000).rounded())
        var payload = withUnsafeBytes(of: ticks) { Data($0) }
        payload.append(stream == .video ? 1 : 2)
        return LivePacketReplayGuard.Signature(stream: stream, dts: ticks, pts: ticks, payload: payload)
    }

    /// The last 20 s of a file whose clock ends at 1344 s, then the first second of the next file,
    /// which FFmpeg's wrap correction puts 2^33 ticks up.
    private static func historyAcrossRestart(crossing: (inout LivePacketReplayGuard) -> Void) -> (history: LivePacketReplayGuard, frontier: Int64) {
        var history = LivePacketReplayGuard()
        for index in 0..<500 {
            let seconds = 1_324.0 + Double(index) * 0.04
            history.record(signature(.video, seconds: seconds), sourceSeconds: seconds)
            history.record(signature(.audio, seconds: seconds), sourceSeconds: seconds)
        }
        crossing(&history)
        var last = 0.0
        for index in 0..<25 {
            last = wrapSeconds + 1.4 + Double(index) * 0.04
            history.record(signature(.video, seconds: last), sourceSeconds: last)
            history.record(signature(.audio, seconds: last), sourceSeconds: last)
        }
        let frontier = Int64((last * 90_000).rounded())
        return (history, frontier)
    }

    @Test("the end of the old file sent again after the restart is still recognised packet by packet")
    func replayAcrossTheRestartIsRecognised() {
        let crossed = Self.historyAcrossRestart { $0.crossSeam() }
        var history = crossed.history
        #expect(history.historyEntryCount == 1_050)
        let decision = history.inspect(Self.signature(.video, seconds: 1_334.0), sourceSeconds: 1_334.0,
                                       timeBaseSeconds: 1.0 / 90_000, videoFrontier: crossed.frontier, audioFrontier: crossed.frontier,
                                       hasAudio: true)
        #expect(decision.drop)
        #expect(decision.event == .began)
    }

    @Test("a source that announces its discontinuities starts its history over, as before")
    func announcedDiscontinuityStartsOver() {
        let crossed = Self.historyAcrossRestart { $0.reset() }
        var history = crossed.history
        #expect(history.historyEntryCount == 50)
        let decision = history.inspect(Self.signature(.video, seconds: 1_334.0), sourceSeconds: 1_334.0,
                                       timeBaseSeconds: 1.0 / 90_000, videoFrontier: crossed.frontier, audioFrontier: crossed.frontier,
                                       hasAudio: true)
        #expect(!decision.drop)
        #expect(decision.event == nil)
    }

    @Test("history from before a restart still leaves by count")
    func historyFromBeforeARestartIsBounded() {
        var history = Self.historyAcrossRestart { $0.crossSeam() }.history
        for index in 0..<12_000 {
            let seconds = Self.wrapSeconds + 3 + Double(index) * 0.004
            history.record(Self.signature(.video, seconds: seconds), sourceSeconds: seconds)
        }
        #expect(history.historyEntryCount <= 10_000)
    }

    // MARK: Which sessions the exact-packet history reads

    @Test("a bridged audio track is read from the same demuxer, so its session is covered; side audio is not")
    func bridgedSessionsAreCovered() {
        #expect(HLSSegmentProducer.replayGuardReads(isLive: true, hasSideAudioDemuxer: false))
        #expect(!HLSSegmentProducer.replayGuardReads(isLive: true, hasSideAudioDemuxer: true))
        #expect(!HLSSegmentProducer.replayGuardReads(isLive: false, hasSideAudioDemuxer: false))
    }

    // MARK: The no-cut watchdog across a seam

    @Test("a window that crosses a backward seam still reads the video time it covered")
    func watchdogWindowAcrossASeam() {
        // 4 s of pictures, then the clock steps back 95443.7 s and 6 s more arrive.
        let tb = 1.0 / 90_000
        let before: Int64 = 4 * 90_000
        let first: Int64 = 100 * 90_000
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: first, last: first + 6 * 90_000, beforeSeam: before,
                                                     timeBaseSeconds: tb) == 10)
        // Read straight across the seam, the same window went backwards.
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: 8_589_934_592 + first, last: first, beforeSeam: 0,
                                                     timeBaseSeconds: tb) < 0)
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: Int64.min, last: Int64.min, beforeSeam: 0,
                                                     timeBaseSeconds: tb) == -1)
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: Int64.min, last: Int64.min, beforeSeam: before,
                                                     timeBaseSeconds: tb) == 4)
    }

    // MARK: Following another audio stream of the same format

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

    @Test("sound that starts seconds into the new file keeps its place against the picture")
    func lateSoundKeepsItsPlace() {
        let tb = AVRational(num: 1, den: 90_000)
        // The picture restarted at 1.48 s of the new clock and is 12 s in; the seam put it at 40 s of output.
        let videoShift: Int64 = 8_589_934_592 + 133_200 - 3_600_000
        let lastVideo: Int64 = 8_589_934_592 + 133_200 + 1_080_000
        // The sound of the new file starts at 11.38 s: silent until then, or a stream followed late.
        let firstSound: Int64 = 8_589_934_592 + 1_024_200
        let shift = HLSSegmentProducer.sharedClockAudioShift(
            audioDts: firstSound, videoShift: videoShift, lastVideoSourceDts: lastVideo,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 10)
        #expect(shift == videoShift)
        // On the seam itself that packet would play 9.9 s before the picture it belongs to.
        #expect(HLSSegmentProducer.seamDerivedAudioShift(audioBoundarySrcDts: firstSound, seamOutAudioTb: 3_600_000)
                - videoShift == 891_000)
        // An audio packet that is across a seam the picture has not reached is not on its clock yet.
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: firstSound, videoShift: 117_564_919, lastVideoSourceDts: 120_984_585,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 10) == nil)
    }

    @Test("a stream-copied track also needs the same bit rate, a bridged one does not")
    func bitRateCountsForStreamCopyOnly() {
        let bound = Self.parameters(AV_CODEC_ID_AAC, rate: 48_000, channels: 6, bitRate: 387_566)
        let twin = Self.parameters(AV_CODEC_ID_AAC, rate: 48_000, channels: 6, bitRate: 388_145)
        #expect(HLSSegmentProducer.audioStreamsShareFormat(bound, twin, comparingBitRate: false))
        #expect(!HLSSegmentProducer.audioStreamsShareFormat(bound, twin, comparingBitRate: true))
    }
}
