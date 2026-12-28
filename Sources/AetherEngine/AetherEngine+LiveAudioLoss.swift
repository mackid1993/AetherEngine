import Foundation

extension AetherEngine {
    /// The stream a live session moves to when the one it plays is absent: the same language first, no audio
    /// description unless one was playing, then the same codec and channel count, then the earliest. Nil when none
    /// of the streams that still deliver is a track of this session.
    nonisolated static func liveAudioSuccessor(tracks: [TrackInfo], active: TrackInfo?, delivering: [Int]) -> Int? {
        func language(_ track: TrackInfo) -> String {
            let tag = track.language?.lowercased() ?? ""
            return tag == "und" ? "" : tag
        }
        func rank(_ track: TrackInfo) -> Int {
            guard let active else { return 0 }
            return (language(track) == language(active) ? 0 : 8)
                + (track.isVisualImpaired && !active.isVisualImpaired ? 4 : 0)
                + (track.codec == active.codec ? 0 : 2) + (track.channels == active.channels ? 0 : 1)
        }
        return tracks.filter { delivering.contains($0.id) && $0.id != active?.id }
            .min { (rank($0), $0.id) < (rank($1), $1.id) }?.id
    }

    /// The native track moved to another stream without a pick, or back to the chosen one.
    func noteLiveAudioStreamChanged(to stream: Int, chosen: Int, tracks: [TrackInfo]) {
        if !audioTracks.contains(where: { $0.id == stream }) { audioTracks += tracks.filter { $0.id == stream } }
        liveAudioStandInFor = stream == chosen ? nil : chosen
        if activeAudioTrackIndex != stream { activeAudioTrackIndex = stream }
    }

    /// The stream a software live session plays is absent behind a clock step of the source while `delivering`
    /// carry on. One the session keeps takes over in place: the chosen one when another stood in for it, or else
    /// the closest to it. Otherwise the host gets the session back for a fresh open, which probes the source as it
    /// is now. Either way it does not play on silent.
    ///
    /// Requests for a fresh session are kept apart as on the native path (`LiveAudioLossSpacing`). When one is not
    /// due yet, this returns the seconds after which to call again, and the picture goes on until then.
    @discardableResult
    func handleLiveAudioLost(delivering: [Int32], host: SoftwarePlaybackHost) -> Double? {
        // A stream the source added after the open becomes a track of the session when it is needed.
        let known = Set(audioTracks.map(\.id))
        audioTracks += host.liveAudioTrackInfos.filter { !known.contains($0.id) && delivering.contains(Int32($0.id)) }
        let active = audioTracks.first { $0.id == activeAudioTrackIndex }
        let chosen = audioTracks.first { $0.id == chosenAudioTrackIndex }
        let inPlace = delivering.filter { host.canSwitchLiveAudioInPlaceOnceTheClockStarts(to: $0) }.map { Int($0) }
        let successor = inPlace.first { $0 == liveAudioStandInFor }
            ?? Self.liveAudioSuccessor(tracks: audioTracks, active: chosen ?? active, delivering: inPlace)
        if let next = successor {
            EngineLog.emit(
                "[AetherEngine] live audio stream \(active?.id ?? -1) ended while others carry on; "
                + "moving to stream \(next) in place",
                category: .engine)
            moveLiveAudio(to: next, host: host)
            return nil
        }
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
        return nil
    }

    /// The chosen stream delivers steadily again while another one stands in for it.
    func handleChosenLiveAudioBack(host: SoftwarePlaybackHost) {
        guard let chosen = liveAudioStandInFor else { return }
        EngineLog.emit(
            "[AetherEngine] the chosen live audio stream delivers again; moving to stream \(chosen) in place",
            category: .engine)
        moveLiveAudio(to: chosen, host: host)
    }

    /// Switches a software live session in place without touching the choice. A pick of the viewer goes first: one
    /// that is under way keeps this from starting, and one that comes in meanwhile runs right after it.
    private func moveLiveAudio(to next: Int, host: SoftwarePlaybackHost) {
        guard audioSelectionTask == nil else { return }
        let chosen = chosenAudioTrackIndex
        let epoch = audioSelectionEpoch
        audioSelectionTask = Task { @MainActor [weak self] in
            if !host.canSwitchLiveAudioInPlace(to: Int32(next)) {
                _ = await host.clockStarts(within: Self.liveAudioSwitchClockWaitSeconds)
            }
            let outcome = await host.switchLiveAudioInPlace(to: Int32(next))
            guard let self, self.audioSelectionEpoch == epoch else { return }
            self.audioSelectionTask = nil
            guard !Task.isCancelled, self.softwareHost === host else { return }
            if outcome == .switched {
                self.noteLiveAudioSwitchedInPlace(host: host)
                self.liveAudioStandInFor = next == chosen ? nil : chosen
            }
            if let pick = self.pendingAudioSelection {
                self.pendingAudioSelection = nil
                self.selectAudioTrack(index: pick)
            }
        }
    }
}
