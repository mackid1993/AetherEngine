import CryptoKit
import Foundation

/// Tells the two things a live MPEG-TS source can mean by starting its 33-bit clock again from zero.
///
/// An origin that restarted its stream sends media this session has already played, under new
/// timestamps (#405). A source that carries on with new media restarts its clock the same way: at a
/// file boundary on a channel made of files, or in the middle of a program when the origin's encoder
/// or muxer starts again. The timestamps are the same in both cases, so the pictures decide: a
/// keyframe that arrives after the restart with the same bytes as one that was played before it is
/// a replay, and any other keyframe is new media.
///
/// An origin that restarts can begin a little before the place where this session joined, with media
/// that was never played here. So behind a restart that looked new the next keyframes are compared
/// too: two in a row that repeat two that were played in a row are a replay. One alone is not, it can
/// be a station ident, and neither is a still picture, whose keyframes are all the same.
///
/// Pump-thread-only. It keeps digests of the latest keyframes, never their payloads.
struct LiveClockRestartCheck {
    enum Verdict: Equatable, Sendable {
        /// The source sends media again that this session has played.
        case replay
        /// The source carries on with media this session has not played.
        case newMedia
    }

    /// Keyframes remembered. At a keyframe every 0.5 s that is over a minute of source, and an
    /// origin that restarts from its buffer goes back seconds, not minutes.
    static let rememberedKeyframes = 128
    /// Keyframes behind a restart that are still compared with the ones played before it.
    static let followedKeyframes = 16

    private var order: [SHA256.Digest] = []
    private var next = 0
    /// When each remembered keyframe was played last, counted in keyframes.
    private var playedAt: [SHA256.Digest: Int] = [:]
    private var played = 0
    /// A restart was seen on a packet that was not a keyframe, so the next keyframe decides.
    private(set) var isAwaitingKeyframe = false
    private var followed = LiveClockRestartCheck.followedKeyframes
    private var previousMatch: (digest: SHA256.Digest, playedAt: Int)?

    /// The clock restarted on a packet that cannot decide. The next `verdict(forKeyframe:)` does.
    mutating func restartSeen() {
        isAwaitingKeyframe = true
    }

    /// Whether the first keyframe after a restart was played before it. Ends the wait.
    mutating func verdict(forKeyframe payload: UnsafeRawBufferPointer) -> Verdict {
        isAwaitingKeyframe = false
        followed = 0
        previousMatch = nil
        return playedAt[SHA256.hash(data: payload)] != nil ? .replay : .newMedia
    }

    /// The verdict on a keyframe the pump is about to accept: the one a restart is waiting for, or one
    /// of the keyframes that follow a restart. Call it before `remember(keyframe:)`.
    mutating func repeatsPlayedMedia(keyframe payload: UnsafeRawBufferPointer) -> Bool {
        if isAwaitingKeyframe { return verdict(forKeyframe: payload) == .replay }
        guard followed < Self.followedKeyframes else { return false }
        followed += 1
        let digest = SHA256.hash(data: payload)
        let match = playedAt[digest].map { (digest: digest, playedAt: $0) }
        defer { previousMatch = match }
        guard let match, let previousMatch else { return false }
        return match.playedAt == previousMatch.playedAt + 1 && match.digest != previousMatch.digest
    }

    /// A keyframe the pump has accepted.
    mutating func remember(keyframe payload: UnsafeRawBufferPointer) {
        let digest = SHA256.hash(data: payload)
        played += 1
        if order.count < Self.rememberedKeyframes {
            order.append(digest)
        } else {
            let expired = order[next]
            if let last = playedAt[expired], last <= played - Self.rememberedKeyframes {
                playedAt.removeValue(forKey: expired)
            }
            order[next] = digest
            next = (next + 1) % Self.rememberedKeyframes
        }
        playedAt[digest] = played
    }
}
