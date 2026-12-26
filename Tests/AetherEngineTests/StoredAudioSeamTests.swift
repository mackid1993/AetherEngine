import Testing
@testable import AetherEngine

/// A stored-only audio track (AE#1100) that reaches a clock restart before the picked track.
struct StoredAudioSeamTests {
    private static let jump = 8_589_934_592.0 / 90_000 - 1_344

    @Test("a stored track that crosses first stays on the session timeline")
    func storedTrackCrossesFirst() {
        var fold = LiveTimelineFold()
        for i in 0..<20 {
            let t = 1_343 + Double(i) * 0.04
            for s in [LiveTimelineFold.Stream.video, .audio, .alternate(2)] { fold.observe(s, rawSeconds: t) }
        }
        let seam = fold.observe(.alternate(2), rawSeconds: 1_343.8 + Self.jump)
        #expect(seam != nil)
        #expect(abs(1_343.8 + Self.jump - fold.offsetSeconds(for: .alternate(2)) - 1_343.8) < 0.1)
        #expect(fold.offsetSeconds(for: .audio) == 0)
        fold.observe(.video, rawSeconds: 1_343.8 + Self.jump)
        fold.observe(.audio, rawSeconds: 1_343.8 + Self.jump)
        #expect(fold.offsetSeconds(for: .audio) == fold.offsetSeconds(for: .alternate(2)))
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
    }

    @Test("a track that stopped early before the seam still lands on the shared offset")
    func earlyEndingTrackAdoptsTheSharedOffset() {
        var fold = LiveTimelineFold()
        for i in 0..<20 {
            let t = 1_343 + Double(i) * 0.04
            fold.observe(.video, rawSeconds: t)
            if t < 1_343.5 { fold.observe(.audio, rawSeconds: t) }
        }
        // The picture runs on to 1344.41; the audio stopped at 1343.48, 1.01 s short with its spacing.
        fold.observe(.video, rawSeconds: 1_344.41)
        fold.observe(.video, rawSeconds: 1.44 + Self.jump + 1_344)
        fold.observe(.video, rawSeconds: 1.48 + Self.jump + 1_344)
        let seam = fold.observe(.audio, rawSeconds: 1.42 + Self.jump + 1_344)
        #expect(seam?.adopted == true)
        #expect(fold.offsetSeconds(for: .audio) == fold.offsetSeconds(for: .video))
    }
}
