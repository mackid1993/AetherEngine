import Foundation

/// Notices that the audio stream a software live session plays has stopped arriving while another audio
/// stream of the source carries on.
///
/// A live MPEG-TS source can restart its clock for a program whose audio streams differ from the ones the
/// session opened with: two tracks before, one of them after. The session then played on without sound.
///
/// It is fed in read order with times that are already folded onto the session timeline, so a clock restart
/// does not read as silence. A stream that never delivered is never reported, and neither is a source whose
/// audio stops altogether: there is nothing to move to. Demux thread only.
struct LiveAudioWatch: Sendable {
    enum Event: Equatable, Sendable {
        /// The played stream's last packet was at `atSeconds`; `delivering` carried on since. `behindClockStep`
        /// says the picture crossed a clock step the played stream has not followed: it is absent from
        /// what came after, not merely pausing.
        case lost(atSeconds: Double, delivering: [Int32], behindClockStep: Bool)
        /// The played stream came back after a `lost`.
        case resumed
    }

    /// Video time without the played stream before it counts as gone. Longer than the sound of a program
    /// stays away around a clock restart, short of what a viewer takes for a fault that will not mend.
    static let silenceSeconds = 3.0
    /// Packets another stream must deliver in that time to count as carrying the sound (about a second of AAC).
    static let deliveringPackets = 48
    /// How far before the place the played stream ended the session acts on it. A ring-fed session's clock
    /// stops a little short of that place, because it waits for sound that does not come: the stream's last
    /// packet is read behind the picture it belongs to, and a program's sound can end before its picture.
    static let actEarlySeconds = 2.0

    /// How far before the picture's first packet behind a clock step a packet of the played stream may lie
    /// and still be behind the step itself. Sound and picture are interleaved well inside this.
    static let stepSlackSeconds = 1.0

    /// Whether a playhead at `currentSeconds` has come to the place where the played stream ended.
    static func playheadReached(lossAtSeconds: Double, currentSeconds: Double) -> Bool {
        currentSeconds >= lossAtSeconds - actEarlySeconds
    }

    private var videoSeconds = Double.nan
    private var playedUntil = Double.nan
    private var playedDelivered = false
    private var others: [Int32: Int] = [:]
    private var reported = false
    /// A loss was reported and the stream has not come back since.
    private var isLost = false
    /// Silence counts from here at the earliest.
    private var windowStart = -Double.infinity
    private var clockStepAt = Double.nan

    /// The picture crossed a clock step; its first packet behind it is at `seconds`.
    mutating func videoCrossedClockStep(atSeconds seconds: Double) {
        guard seconds.isFinite else { return }
        clockStepAt = seconds
        // Silence before the step was only a pause. Whether the stream follows is a new question, and it gets the
        // whole time to answer.
        reported = false
        windowStart = seconds
        others.removeAll(keepingCapacity: true)
    }

    /// A video packet at `seconds`.
    mutating func video(atSeconds seconds: Double) -> Event? {
        guard seconds.isFinite else { return nil }
        videoSeconds = seconds
        guard playedDelivered else { return nil }
        if playedUntil.isNaN || seconds < playedUntil { playedUntil = seconds }
        if seconds < windowStart { windowStart = seconds }
        guard !reported, seconds - max(playedUntil, windowStart) >= Self.silenceSeconds else { return nil }
        let delivering = others.filter { $0.value >= Self.deliveringPackets }.keys.sorted()
        guard !delivering.isEmpty else { return nil }
        reported = true
        isLost = true
        return .lost(atSeconds: playedUntil, delivering: delivering, behindClockStep: !clockStepAt.isNaN)
    }

    /// A packet of the stream the session plays, at `seconds`. One of the old program that trails the picture
    /// across a clock step lies before the step and does not end the wait for the stream to follow.
    mutating func played(atSeconds seconds: Double) -> Event? {
        playedDelivered = true
        playedUntil = videoSeconds
        others.removeAll(keepingCapacity: true)
        if !seconds.isFinite || seconds >= clockStepAt - Self.stepSlackSeconds { clockStepAt = .nan }
        reported = false
        guard isLost else { return nil }
        isLost = false
        return .resumed
    }

    /// A packet of another audio stream.
    mutating func other(_ stream: Int32) {
        others[stream, default: 0] += 1
    }
}
