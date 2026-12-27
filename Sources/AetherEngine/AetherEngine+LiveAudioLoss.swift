import Foundation

extension AetherEngine {
    /// The stream a live session moves to when the one it plays has ended: the same language first,
    /// then the same codec and channel count, then the earliest. Nil when none of the streams that
    /// still deliver is a track of this session. With `sameLanguageOnly` a stream tagged with another
    /// language is no successor: the played one is only pausing, and its language is the viewer's choice.
    nonisolated static func liveAudioSuccessor(tracks: [TrackInfo], active: TrackInfo?, delivering: [Int],
                                               sameLanguageOnly: Bool = false) -> Int? {
        func language(_ track: TrackInfo?) -> String? {
            guard let tag = track?.language?.lowercased(), !tag.isEmpty, tag != "und" else { return nil }
            return tag
        }
        let candidates = tracks.filter { track in
            guard delivering.contains(track.id), track.id != active?.id else { return false }
            guard sameLanguageOnly, let own = language(active), let other = language(track) else { return true }
            return own == other
        }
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
    /// session keeps takes over in place. Otherwise the host gets the session back for a fresh open,
    /// which probes the source as it is now. Either way it does not play on silent.
    ///
    /// Without a clock step (`behindClockStep` false) only a stream of the played one's language takes
    /// over, and the session is not given back: the played stream may be back in a moment.
    ///
    /// Requests for a fresh session are kept apart as on the native path (`LiveAudioLossSpacing`). When one is not
    /// due yet, this returns the seconds after which to call again, and the picture goes on until then.
    @discardableResult
    func handleLiveAudioLost(delivering: [Int32], behindClockStep: Bool, host: SoftwarePlaybackHost) -> Double? {
        // A stream the source added after the open becomes a track of the session when it is needed.
        let known = Set(audioTracks.map(\.id))
        audioTracks += host.liveAudioTrackInfos.filter { !known.contains($0.id) && delivering.contains(Int32($0.id)) }
        let active = audioTracks.first { $0.id == activeAudioTrackIndex }
        let inPlace = delivering.filter { host.canSwitchLiveAudioInPlaceOnceTheClockStarts(to: $0) }.map { Int($0) }
        if let next = Self.liveAudioSuccessor(tracks: audioTracks, active: active, delivering: inPlace,
                                              sameLanguageOnly: !behindClockStep) {
            EngineLog.emit(
                "[AetherEngine] live audio stream \(active?.id ?? -1) ended while others carry on; "
                + "moving to stream \(next) in place",
                category: .engine)
            selectAudioTrack(index: next)
        } else if behindClockStep {
            let wait = liveAudioLossSpacing.secondsUntilMayAsk()
            guard wait == 0 else { return wait }
            let refusals = delivering
                .map { "stream \($0): \(host.liveAudioSwitchRefusalReason(to: $0) ?? "not a track of this session")" }
                .joined(separator: "; ")
            EngineLog.emit(
                "[AetherEngine] live audio stream \(active?.id ?? -1) ended and the sound is on a stream "
                + "this session cannot take in place (\(refusals)); publishing liveSourceReset to host",
                category: .engine)
            liveAudioLossSpacing.noteAsked()
            liveSourceReset.send()
        }
        return nil
    }
}
