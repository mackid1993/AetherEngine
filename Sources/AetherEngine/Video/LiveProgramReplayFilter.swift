import CryptoKit
import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Removes what a live source sends again when its connection is replaced shortly after a clock restart.
///
/// A new connection starts some seconds in the past. Right after a clock restart that is the program
/// BEFORE the restart, on that program's clock, and the source then crosses the restart a second time.
/// `LivePacketReplayGuard` looks for a repeat behind the current clock position, so it saw one more
/// clock step here, and the end of the old program and the start of the new one were played again.
///
/// This filter sits in front of it and remembers packets across clock steps. It acts only after the
/// connection was replaced, and only when the source lands in an earlier program of its history with
/// pictures that match exactly, timestamps and bytes. Then every packet up to the place that was already
/// read is dropped, the second crossing included, so what follows never sees it.
///
/// Timestamps are compared modulo 2^33: libavformat can present one source time with or without its wrap
/// correction. One read loop owns an instance.
final class LiveProgramReplayFilter<Element> {
    /// Source time remembered. Connections have been seen to resume up to half a minute in the past.
    static var historySeconds: Double { 60 }
    static var maximumEntries: Int { 20_000 }
    /// How long after a new connection a repeat is looked for.
    static var reconnectWindowSeconds: Double { 30 }
    /// Pictures that have to match before anything is dropped.
    static var matchesToConfirm: Int { 2 }
    /// Pictures inside the remembered span that may differ while none has matched, and pictures that may
    /// carry on where the old connection ended, before a check is given up.
    static var maximumMismatches: Int { 8 }
    /// How long packets are held without that proof. A new connection gets its backlog at once.
    static var checkSeconds: Double { 10 }
    static var maximumOutgoingPictures: Int { 64 }

    private static var wrap: Int64 { HLSSegmentProducer.mpegTSWrapTicks }
    private static var second: Int64 { 90_000 }
    private static var stepTicks: Int64 { Int64(HLSSegmentProducer.discontinuityThresholdSeconds) * second }
    private static var historyTicks: Int64 { Int64(historySeconds) * second }

    private struct Key: Hashable { let stream: Int32; let dts: Int64; let pts: Int64 }
    private struct Entry { let key: Key; let at: Int64 }
    /// One run of a stream's clock, by its oldest remembered and its newest timestamp.
    private struct Program { var first: Int64; var last: Int64 }
    private enum Kind { case new, exact, changed, unseen }
    private enum Phase { case idle, checking, dropping }

    private let isActive: Bool
    private let mainStream: Int32
    private let packetOf: (Element) -> UnsafeMutablePointer<AVPacket>

    private var entries: [Entry] = []
    private var firstEntry = 0
    private var digests: [Key: SHA256.Digest] = [:]
    private var programs: [Int32: [Program]] = [:]
    private var clock: Int64 = 0

    private var phase = Phase.idle
    private var armedUntil = -Double.infinity
    private var checkingSince = 0.0
    private var seenReconnect: Date?
    private var pending: [(element: Element, drops: Bool)] = []
    private var pendingBytes = 0
    private var ready: [Element] = []
    private var readyIndex = 0
    private var rolledBack: Set<Int32> = []
    private var matches = 0, mismatches = 0, outgoing = 0, dropped = 0
    private var mainPassedAt: Int64?

    /// `isTransportClock`: the source counts on the 90 kHz clock of MPEG-TS. Any other passes through.
    /// `mainStream` is the video stream, or the audio stream of a source without video.
    init(isTransportClock: Bool, mainStream: Int32, packet: @escaping (Element) -> UnsafeMutablePointer<AVPacket>) {
        isActive = isTransportClock && mainStream >= 0
        self.mainStream = mainStream
        packetOf = packet
    }

    deinit { release() }

    /// A repeat is being checked or dropped, so nothing may come out for a while.
    var isWorking: Bool { phase != .idle }

    /// The next packet that was held and turned out to be new.
    func nextReady() -> Element? {
        guard readyIndex < ready.count else { return nil }
        let element = ready[readyIndex]
        readyIndex += 1
        if readyIndex == ready.count { ready.removeAll(keepingCapacity: true); readyIndex = 0 }
        return element
    }

    /// Takes one packet as it was read. Returns it when it can go on, nil when it is held or was dropped.
    func offer(_ element: Element, reconnectedAt: Date?, now: Double = ProcessInfo.processInfo.systemUptime) -> Element? {
        guard isActive else { return element }
        if let reconnectedAt, reconnectedAt != seenReconnect {
            seenReconnect = reconnectedAt
            armedUntil = now + Self.reconnectWindowSeconds
        }
        let packet = packetOf(element)
        let stream = packet.pointee.stream_index
        guard packet.pointee.dts != Int64.min, packet.pointee.size > 0, let data = packet.pointee.data else {
            guard phase != .idle else { return element }
            // Without a time it goes where the picture goes.
            return route(element, drops: rolledBack.contains(mainStream))
        }
        let key = Key(stream: stream, dts: packet.pointee.dts & (Self.wrap - 1),
                      pts: packet.pointee.pts == Int64.min ? Int64.min : packet.pointee.pts & (Self.wrap - 1))
        let digest = SHA256.hash(data: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
        let isDamaged = (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0

        if phase == .idle {
            guard now < armedUntil, (programs[mainStream]?.count ?? 0) > 1 || (programs[stream]?.count ?? 0) > 1,
                  isDamaged || landsInAnEarlierProgram(key) else {
                if !isDamaged { remember(key, digest) }
                return element
            }
            // The old connection's last packet is cut in two and comes out damaged once the new one
            // delivers. It waits too: the new connection sends it again in one piece.
            phase = .checking
            checkingSince = now
        }

        let kind = isDamaged && !rolledBack.contains(stream) ? .new : classify(key, digest)
        if case .new = kind {
            if rolledBack.remove(stream) != nil, stream == mainStream { mainPassedAt = clock }
            if !isDamaged { remember(key, digest) }
            if stream == mainStream, matches == 0 { outgoing += 1 }
        } else {
            rolledBack.insert(stream)
            if stream == mainStream {
                if case .exact = kind { matches += 1 }
                if case .changed = kind { mismatches += 1 }
            }
        }
        var drops = isDamaged
        if case .new = kind {} else { drops = true }
        let out = route(element, drops: drops)
        settle(now: now)
        return out
    }

    /// The source ended or failed. Packets held without proof are new for all that is known. True when there
    /// are any to hand out first.
    func flush() -> Bool {
        if phase == .checking { giveUp() }
        return readyIndex < ready.count
    }

    /// Explicit positioning or a new load: nothing read before says anything about what comes.
    func reset() {
        release()
        entries.removeAll(); firstEntry = 0; digests.removeAll(); programs.removeAll(); clock = 0
        endWork()
    }

    /// Goes on with what `predecessor` read on a connection this one replaces.
    func continueHistory(from predecessor: LiveProgramReplayFilter, now: Double = ProcessInfo.processInfo.systemUptime) {
        guard isActive, predecessor.isActive, mainStream == predecessor.mainStream else { return }
        entries = predecessor.entries; firstEntry = predecessor.firstEntry
        digests = predecessor.digests; programs = predecessor.programs; clock = predecessor.clock
        armedUntil = now + Self.reconnectWindowSeconds
    }

    // MARK: - Private

    /// `a - b` on a clock that wraps at 2^33.
    private static func distance(_ a: Int64, _ b: Int64) -> Int64 {
        let half = wrap / 2
        return ((a - b + half) & (wrap - 1)) - half
    }

    private func landsInAnEarlierProgram(_ key: Key) -> Bool {
        guard let programs = programs[key.stream], let current = programs.last,
              abs(Self.distance(key.dts, current.last)) >= Self.stepTicks else { return false }
        return programs.dropLast().contains { Self.isNear(key.dts, $0) }
    }

    /// Inside a program, or in the part of it that was gone or never remembered.
    private static func isNear(_ dts: Int64, _ program: Program) -> Bool {
        distance(dts, program.first) >= -historyTicks && distance(dts, program.last) <= second
    }

    private func classify(_ key: Key, _ digest: SHA256.Digest) -> Kind {
        if let known = digests[key] { return known == digest ? .exact : .changed }
        guard let programs = programs[key.stream], let current = programs.last else { return .new }
        let ahead = Self.distance(key.dts, current.last)
        if ahead > 0, ahead < Self.stepTicks { return .new }
        guard let program = ahead <= 0 && Self.isNear(key.dts, current)
                ? current : programs.dropLast().first(where: { Self.isNear(key.dts, $0) }) else { return .new }
        // Inside the remembered span every packet is known, so another timestamp there is other media.
        return Self.distance(key.dts, program.first) >= 0 && Self.distance(key.dts, program.last) <= 0 ? .changed : .unseen
    }

    private func remember(_ key: Key, _ digest: SHA256.Digest) {
        var list = programs[key.stream] ?? []
        if let current = list.last, abs(Self.distance(key.dts, current.last)) < Self.stepTicks {
            let step = Self.distance(key.dts, current.last)
            if step > 0 {
                list[list.count - 1].last = key.dts
                if key.stream == mainStream { clock += step }
            }
        } else {
            list.append(Program(first: key.dts, last: key.dts))
        }
        programs[key.stream] = list
        if digests.updateValue(digest, forKey: key) == nil { entries.append(Entry(key: key, at: clock)) }
        while firstEntry < entries.count, entries[firstEntry].at < clock - Self.historyTicks
                || entries.count - firstEntry > Self.maximumEntries {
            forget(entries[firstEntry].key)
            firstEntry += 1
        }
        if firstEntry > 2_048 { entries.removeFirst(firstEntry); firstEntry = 0 }
    }

    private func forget(_ key: Key) {
        digests.removeValue(forKey: key)
        guard var list = programs[key.stream],
              let index = list.firstIndex(where: { Self.distance(key.dts, $0.first) >= 0 && Self.distance(key.dts, $0.last) <= 0 })
        else { return }
        if key.dts == list[index].last, index < list.count - 1 { list.remove(at: index) } else { list[index].first = key.dts }
        programs[key.stream] = list
    }

    private func route(_ element: Element, drops: Bool) -> Element? {
        if phase == .checking {
            pending.append((element, drops))
            pendingBytes += Int(max(packetOf(element).pointee.size, 0))
            return nil
        }
        guard drops else { return element }
        free(element)
        return nil
    }

    private func settle(now: Double) {
        if phase == .checking {
            if matches >= Self.matchesToConfirm {
                phase = .dropping
                for entry in pending { if entry.drops { free(entry.element) } else { ready.append(entry.element) } }
                pending.removeAll(); pendingBytes = 0
            } else if (matches == 0 && mismatches >= Self.maximumMismatches) || outgoing >= Self.maximumOutgoingPictures
                        || now - checkingSince > Self.checkSeconds
                        || pending.count > LivePacketReplayGuard.maximumPendingPackets
                        || pendingBytes > LivePacketReplayGuard.maximumPendingBytes {
                giveUp()
            }
            return
        }
        // Done when every stream has passed the place it was read to, or the picture has for a while: a stream
        // that is absent from the new program never does.
        guard phase == .dropping, let mainPassedAt,
              rolledBack.isEmpty || (!rolledBack.contains(mainStream) && clock - mainPassedAt > 5 * Self.second) else { return }
        EngineLog.emit("[LiveReplay] the new connection resumed in the program before the last clock restart: dropped "
                       + "\(dropped) packets that were already read (\(matches) pictures matched), the timeline carries on",
                       category: .session)
        endWork()
    }

    private func giveUp() {
        ready.append(contentsOf: pending.map(\.element))
        pending.removeAll()
        endWork()
        // What was held was not entered as read, and its clock is a new program's.
        for element in ready.dropFirst(readyIndex) {
            let packet = packetOf(element)
            guard packet.pointee.dts != Int64.min, packet.pointee.size > 0, let data = packet.pointee.data,
                  (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) == 0 else { continue }
            remember(Key(stream: packet.pointee.stream_index, dts: packet.pointee.dts & (Self.wrap - 1),
                         pts: packet.pointee.pts == Int64.min ? Int64.min : packet.pointee.pts & (Self.wrap - 1)),
                     SHA256.hash(data: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))))
        }
    }

    private func endWork() {
        phase = .idle
        armedUntil = -.infinity
        rolledBack.removeAll()
        pendingBytes = 0
        matches = 0; mismatches = 0; outgoing = 0; dropped = 0
        mainPassedAt = nil
    }

    private func free(_ element: Element) {
        dropped += 1
        var packet: UnsafeMutablePointer<AVPacket>? = packetOf(element)
        trackedPacketFree(&packet)
    }

    private func release() {
        for entry in pending { free(entry.element) }
        for element in ready.dropFirst(readyIndex) { free(element) }
        pending.removeAll(); ready.removeAll(); readyIndex = 0
    }
}
