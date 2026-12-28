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
        /// The picture crossed a clock step the played stream has not followed: it is absent from what came after.
        /// Its last packet was at `atSeconds`, and `delivering` carried on since. A stream that goes silent without
        /// a step is only pausing, and that is not reported.
        case lost(atSeconds: Double, delivering: [Int32])
        /// The played stream came back after a `lost`.
        case resumed
        /// The chosen stream delivers steadily again, from `atSeconds` on, while another one is played.
        case chosenIsBack(atSeconds: Double)
        /// It stopped again after that.
        case chosenIsGone
    }

    /// Video time without the played stream before it counts as gone. Longer than the sound of a program
    /// stays away around a clock restart, short of what a viewer takes for a fault that will not mend.
    static let silenceSeconds = 3.0
    /// Packets another stream must deliver in that time to count as carrying the sound (about a second of AAC).
    static let deliveringPackets = 48
    /// Video time without a packet of the chosen stream that ends its steady delivery.
    static let steadyGapSeconds = 1.0
    /// How far before the place the played stream ended the session acts on it. A ring-fed session's clock
    /// stops a little short of that place, because it waits for sound that does not come: the stream's last
    /// packet is read behind the picture it belongs to, and a program's sound can end before its picture.
    static let actEarlySeconds = 2.0

    /// How far before the picture's first packet behind a clock step a packet of the played stream may lie
    /// and still be behind the step itself. Sound and picture are interleaved well inside this.
    static let stepSlackSeconds = 1.0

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
    private var chosenPackets = 0
    private var chosenSince = Double.nan
    private var chosenAt = Double.nan
    private var chosenReported = false

    /// The picture crossed a clock step; its first packet behind it is at `seconds`.
    mutating func videoCrossedClockStep(atSeconds seconds: Double) {
        guard seconds.isFinite else { return }
        clockStepAt = seconds
        // Silence before the step was only a pause. Whether the stream follows is a new question, and it gets the
        // whole time to answer.
        reported = false
        windowStart = seconds
        others.removeAll(keepingCapacity: true)
        if !chosenReported { chosenPackets = 0 }
    }

    /// A video packet at `seconds`.
    mutating func video(atSeconds seconds: Double) -> Event? {
        guard seconds.isFinite else { return nil }
        videoSeconds = seconds
        if let loss = lossOfThePlayedStream(atSeconds: seconds) { return loss }
        guard chosenPackets > 0, seconds - chosenAt > Self.steadyGapSeconds else { return nil }
        chosenPackets = 0
        guard chosenReported else { return nil }
        chosenReported = false
        return .chosenIsGone
    }

    private mutating func lossOfThePlayedStream(atSeconds seconds: Double) -> Event? {
        guard playedDelivered else { return nil }
        if playedUntil.isNaN || seconds < playedUntil { playedUntil = seconds }
        if seconds < windowStart { windowStart = seconds }
        guard !reported, !clockStepAt.isNaN, seconds - max(playedUntil, windowStart) >= Self.silenceSeconds
        else { return nil }
        let delivering = others.filter { $0.value >= Self.deliveringPackets }.keys.sorted()
        guard !delivering.isEmpty else { return nil }
        reported = true
        isLost = true
        return .lost(atSeconds: playedUntil, delivering: delivering)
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

    /// A packet of another audio stream. `isChosen` when the played one only stands in for it.
    @discardableResult
    mutating func other(_ stream: Int32, isChosen: Bool = false) -> Event? {
        others[stream, default: 0] += 1
        guard isChosen, !videoSeconds.isNaN else { return nil }
        if chosenPackets == 0 { chosenSince = videoSeconds }
        chosenPackets += 1
        chosenAt = videoSeconds
        guard !chosenReported, chosenPackets >= Self.deliveringPackets else { return nil }
        chosenReported = true
        return .chosenIsBack(atSeconds: chosenSince)
    }
}
