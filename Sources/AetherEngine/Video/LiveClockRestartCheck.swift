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

    private var order: [SHA256.Digest] = []
    private var next = 0
    private var counts: [SHA256.Digest: Int] = [:]
    /// A restart was seen on a packet that was not a keyframe, so the next keyframe decides.
    private(set) var isAwaitingKeyframe = false

    /// The clock restarted on a packet that cannot decide. The next `verdict(forKeyframe:)` does.
    mutating func restartSeen() {
        isAwaitingKeyframe = true
    }

    /// Whether the first keyframe after a restart was played before it. Ends the wait.
    mutating func verdict(forKeyframe payload: UnsafeRawBufferPointer) -> Verdict {
        isAwaitingKeyframe = false
        return counts[SHA256.hash(data: payload)] != nil ? .replay : .newMedia
    }

    /// A keyframe the pump has accepted.
    mutating func remember(keyframe payload: UnsafeRawBufferPointer) {
        let digest = SHA256.hash(data: payload)
        if order.count < Self.rememberedKeyframes {
            order.append(digest)
        } else {
            let expired = order[next]
            if let count = counts[expired], count > 1 {
                counts[expired] = count - 1
            } else {
                counts.removeValue(forKey: expired)
            }
            order[next] = digest
            next = (next + 1) % Self.rememberedKeyframes
        }
        counts[digest, default: 0] += 1
    }
}
