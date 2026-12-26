import Foundation

/// Notices that the audio stream a live session plays has stopped arriving while another audio
/// stream of the source carries on. Files played back to back as one channel do this: the next file
/// can leave a track out, or carry its sound in another format.
///
/// It is fed in read order with times that are already folded onto the session timeline, so a clock
/// restart does not read as silence. A stream that never delivered is never reported, and neither is
/// a source whose audio stops altogether: there is nothing to move to.
struct LiveAudioWatch: Sendable {
    enum Event: Equatable, Sendable {
        /// The played stream's last packet was at `atSeconds`; `delivering` carried on since.
        case lost(atSeconds: Double, delivering: [Int32])
        /// The played stream came back after a `lost`.
        case resumed
    }

    /// Video time without the played stream before it counts as gone. Past the hand-over gaps of a
    /// splice, short of what a viewer takes for a fault that will not mend.
    static let silenceSeconds = 3.0
    /// Packets another stream must deliver in that time to count as carrying the sound (about a
    /// second of AAC).
    static let deliveringPackets = 48
    /// How far before the place the played stream ended the session acts on it. The clock stops a
    /// little short of that place, because it waits for sound that does not come: the stream's last
    /// packet is read behind the picture it belongs to, and a file's sound can end before its picture.
    static let actEarlySeconds = 2.0

    /// Whether a playhead at `currentSeconds` has come to the place where the played stream ended.
    static func playheadReached(lossAtSeconds: Double, currentSeconds: Double) -> Bool {
        currentSeconds >= lossAtSeconds - actEarlySeconds
    }

    private var videoSeconds = Double.nan
    private var playedUntil = Double.nan
    private var playedDelivered = false
    private var others: [Int32: Int] = [:]
    private var reported = false

    /// A video packet at `seconds`.
    mutating func video(atSeconds seconds: Double) -> Event? {
        guard seconds.isFinite else { return nil }
        videoSeconds = seconds
        guard playedDelivered else { return nil }
        if playedUntil.isNaN || seconds < playedUntil { playedUntil = seconds }
        guard !reported, seconds - playedUntil >= Self.silenceSeconds else { return nil }
        let delivering = others.filter { $0.value >= Self.deliveringPackets }.keys.sorted()
        guard !delivering.isEmpty else { return nil }
        reported = true
        return .lost(atSeconds: playedUntil, delivering: delivering)
    }

    /// A packet of the stream the session plays.
    mutating func played() -> Event? {
        playedDelivered = true
        playedUntil = videoSeconds
        others.removeAll(keepingCapacity: true)
        guard reported else { return nil }
        reported = false
        return .resumed
    }

    /// The played stream now carries another codec than the session decodes (the next file of a
    /// channel can keep a track's place and change its format). Reported once, as a loss with
    /// nothing to move to.
    mutating func playedFormatChanged() -> Event? {
        guard !reported else { return nil }
        reported = true
        return .lost(atSeconds: videoSeconds.isNaN ? 0 : videoSeconds, delivering: [])
    }

    /// A packet of another audio stream.
    mutating func other(_ stream: Int32) {
        others[stream, default: 0] += 1
    }
}
