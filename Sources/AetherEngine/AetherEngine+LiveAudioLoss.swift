import Foundation

extension AetherEngine {
    /// The stream a live session moves to when the one it plays has ended: the same language first,
    /// then the same codec and channel count, then the earliest. Nil when none of the streams that
    /// still deliver is a track of this session.
    nonisolated static func liveAudioSuccessor(tracks: [TrackInfo], active: TrackInfo?, delivering: [Int]) -> Int? {
        let candidates = tracks.filter { delivering.contains($0.id) && $0.id != active?.id }
        func rank(_ track: TrackInfo) -> Int {
            guard let active else { return 0 }
            let language = track.language?.lowercased() == active.language?.lowercased() ? 0 : 4
            let codec = track.codec == active.codec ? 0 : 2
            let channels = track.channels == active.channels ? 0 : 1
            return language + codec + channels
        }
        return candidates.min { (rank($0), $0.id) < (rank($1), $1.id) }?.id
    }

    /// The software host's played live audio stream ended while `delivering` carry on. A stream the
    /// ring holds takes over in place, whatever its format. Otherwise the host gets the session back
    /// for a fresh open, which probes the source as it is now. Either way it does not play on silent.
    func handleLiveAudioLost(delivering: [Int32], host: SoftwarePlaybackHost) {
        let active = audioTracks.first { $0.id == activeAudioTrackIndex }
        let inPlace = delivering.filter { host.canSwitchLiveAudioInPlace(to: $0) }.map { Int($0) }
        if let next = Self.liveAudioSuccessor(tracks: audioTracks, active: active, delivering: inPlace) {
            EngineLog.emit(
                "[AetherEngine] live audio stream \(active?.id ?? -1) ended while others carry on; "
                + "moving to stream \(next) in place",
                category: .engine)
            selectAudioTrack(index: next)
        } else {
            EngineLog.emit(
                "[AetherEngine] live audio stream \(active?.id ?? -1) ended and the sound is on a stream "
                + "this session cannot take in place (\(delivering)); publishing liveSourceReset to host",
                category: .engine)
            liveSourceReset.send()
        }
    }
}
