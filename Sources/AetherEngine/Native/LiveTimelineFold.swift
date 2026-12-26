import Foundation

/// The software path's PTS-discontinuity fold, per stream. A jump of `thresholdSeconds` or more on a
/// stream's own raw timeline moves that stream's offset by the jump, so everything downstream (decoders,
/// renderers, the DVR ring, the live edge) sees one continuous timeline.
///
/// AE#1053: the fold used to be detected on video packets only and applied to audio in read order. An
/// MPEG-TS splice does not put the two streams' seams at the same byte, so the audio packets read between
/// the video seam and the audio seam landed a whole jump off the clock: on a +347 s spike, the AC-3 read
/// just before the first spiked video packet went to the renderer 347 s ahead and muted the session for
/// good, and the audio that returned before the video did went 347 s into the past. Each stream now finds
/// its own seams. A seam the other stream has already crossed adopts that stream's offset exactly, so a
/// splice that moves both streams keeps them in sync to the tick; a stream whose timestamps jump on their
/// own keeps its own continuity.
struct LiveTimelineFold: Sendable {
    /// `alternate` is an audio track that is only stored (AE#1100), by stream index.
    enum Stream: Hashable, Sendable { case video, audio, alternate(Int32) }

    struct Seam: Equatable, Sendable {
        let stream: Stream
        let previousSeconds: Double
        let rawSeconds: Double
        let offsetSeconds: Double
        /// The offset was taken over from the other stream, which had already crossed this seam.
        let adopted: Bool
        var deltaSeconds: Double { rawSeconds - previousSeconds }
    }

    static let thresholdSeconds = 10.0
    /// How close a seam's own estimate has to come to the other stream's offset to count as the same
    /// seam. The estimate is off by one packet's spacing at most on a clean splice, and two unrelated
    /// seams are at least `thresholdSeconds` apart, so a second leaves room either way.
    static let adoptToleranceSeconds = 1.0
    /// How close a packet after its seam has to read to another stream's latest raw time for the two to
    /// be on the same raw clock again. Well under `thresholdSeconds`, so the first stream across a seam
    /// never matches one that is still on the old side of it.
    static let sharedAxisSeconds = 3.0

    private struct Track {
        var previousRaw = Double.nan
        var interval = 0.0
        var offset = 0.0
    }

    private var tracks: [Stream: Track] = [:]

    /// Seams logged per session. A chunked archive seams every minute or two and each seam now logs
    /// once per stream, so the cap keeps a pathological source from flooding the log.
    static let loggedSeamCap = 40

    static func logLine(_ seam: Seam, number: Int, route: String) -> String {
        "[SWHost] PTS discontinuity #\(number) (\(route), \(name(of: seam.stream))): "
            + "prevPts=\(String(format: "%.2f", seam.previousSeconds))s "
            + "rawPts=\(String(format: "%.2f", seam.rawSeconds))s "
            + "delta=\(String(format: "%.2f", seam.deltaSeconds))s -> "
            + "offset=\(String(format: "%.2f", seam.offsetSeconds))s"
            + (seam.adopted ? " (adopted from the other stream)" : "")
            + " (timeline held continuous)"
            + (number == loggedSeamCap ? " [further seams unlogged]" : "")
    }

    private static func name(of stream: Stream) -> String {
        switch stream {
        case .video: return "video"
        case .audio: return "audio"
        case .alternate(let index): return "stored audio \(index)"
        }
    }

    func offsetSeconds(for stream: Stream) -> Double {
        tracks[stream]?.offset ?? 0
    }

    /// Feeds one packet's raw presentation time (seconds) and returns the seam it opened, if any.
    @discardableResult
    mutating func observe(_ stream: Stream, rawSeconds: Double) -> Seam? {
        guard rawSeconds.isFinite else { return nil }
        var track = tracks[stream] ?? Track()
        defer {
            track.previousRaw = rawSeconds
            tracks[stream] = track
        }
        guard !track.previousRaw.isNaN else {
            // A stream's first packet starts on whatever axis the other one already folded onto, which is
            // what a single shared offset gave it before.
            let reference = stream == .audio ? tracks[.video] : tracks[.audio] ?? tracks[.video]
            track.offset = reference?.offset ?? 0
            return nil
        }
        let delta = rawSeconds - track.previousRaw
        guard abs(delta) >= Self.thresholdSeconds else {
            if delta > 0 { track.interval = delta }
            // A stored track is not behind the replay guard, so a reconnect that sends seconds again
            // steps it back alone. Reading next to the picture again, it is on the picture's clock.
            if case .alternate = stream, let reference = tracks[.video] ?? tracks[.audio],
               abs(rawSeconds - reference.previousRaw) < Self.sharedAxisSeconds {
                track.offset = reference.offset
            }
            return nil
        }
        let expected = track.previousRaw + track.interval
        let estimate = track.offset + (rawSeconds - expected)
        let crossed = tracks.filter { $0.key != stream && abs(estimate - $0.value.offset) < Self.adoptToleranceSeconds }
        // A stream that is already past this seam reads next to this packet on the raw clock. The tracks
        // of one programme share that clock, so it is the same seam even when this stream stopped early
        // before it and its own estimate misses the tolerance (files joined end to end, the audio ending
        // 0.9 s before the picture: 1.01 s for one audio track, 0.99 s for its twin).
        let onAxis = tracks.filter {
            $0.key != stream && !$0.value.previousRaw.isNaN
                && abs(rawSeconds - $0.value.previousRaw) < Self.sharedAxisSeconds
        }
        let shared = crossed[.video] ?? crossed[.audio] ?? crossed.values.first
            ?? onAxis[.video] ?? onAxis[.audio] ?? onAxis.values.first
        let adopted = shared != nil
        track.offset = shared?.offset ?? estimate
        return Seam(stream: stream, previousSeconds: track.previousRaw, rawSeconds: rawSeconds,
                    offsetSeconds: track.offset, adopted: adopted)
    }
}
