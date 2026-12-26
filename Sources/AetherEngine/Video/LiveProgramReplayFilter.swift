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
    /// Pictures of a proven repeat that may be missing from the history in a row (the first connection lost
    /// them), and how long they are held for a match behind them. Past either it is other media and goes on.
    static var maximumMissingPictures: Int { 128 }
    static var missingSeconds: Double { 5 }

    private static var wrap: Int64 { HLSSegmentProducer.mpegTSWrapTicks }
    private static var second: Int64 { 90_000 }
    private static var stepTicks: Int64 { Int64(HLSSegmentProducer.discontinuityThresholdSeconds) * second }
    private static var historyTicks: Int64 { Int64(historySeconds) * second }

    /// `run` counts a stream's programs: files that all start at the same time share timestamps.
    private struct Key: Hashable { let stream: Int32; var run: Int; let dts: Int64; let pts: Int64 }
    private struct Entry { let key: Key; let at: Int64 }
    /// One run of a stream's clock, by its oldest remembered and its newest timestamp.
    private struct Program { let run: Int; var first: Int64; var last: Int64; var lastKey: Key }
    private enum Kind { case new, exact(run: Int), changed, unseen }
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
    /// Per stream that was sent back: the program its last match was in, nil before the first, and that match.
    private var rolledBack: [Int32: (run: Int, dts: Int64)?] = [:]
    private var missing = 0, missingSince = 0.0
    private var runs: [Int32: Int] = [:]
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
            return route(element, drops: rolledBack[mainStream] != nil)
        }
        let key = Key(stream: stream, run: 0, dts: packet.pointee.dts & (Self.wrap - 1),
                      pts: packet.pointee.pts == Int64.min ? Int64.min : packet.pointee.pts & (Self.wrap - 1))
        let digest = SHA256.hash(data: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
        let isDamaged = (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0

        if phase == .idle {
            guard now < armedUntil else {
                if !isDamaged { remember(key, digest) }
                return element
            }
            guard (programs[mainStream]?.count ?? 0) > 1 || (programs[stream]?.count ?? 0) > 1,
                  isDamaged || landsInAnEarlierProgram(key, digest) else {
                if !isDamaged { remember(key, digest) }
                // The new connection carries on with new pictures. A file that comes again later is no repeat.
                if stream == mainStream {
                    outgoing += 1
                    if outgoing >= Self.maximumOutgoingPictures { endWork() }
                }
                return element
            }
            // The old connection's last packet is cut in two and comes out damaged once the new one
            // delivers. It waits too: the new connection sends it again in one piece.
            phase = .checking
            outgoing = 0
            checkingSince = now
        }

        let kind = isDamaged && rolledBack[stream] == nil ? .new : classify(key, digest)
        if case .new = kind {
            if rolledBack.removeValue(forKey: stream) != nil, stream == mainStream {
                mainPassedAt = clock
                endMissing()
            }
            if !isDamaged { remember(key, digest) }
            if stream == mainStream, matches == 0 { outgoing += 1 }
        } else {
            if case .exact(let run) = kind {
                rolledBack[stream] = .some((run: run, dts: key.dts))
            } else if rolledBack[stream] == nil {
                rolledBack[stream] = .some(nil)
            }
            if stream == mainStream {
                switch kind {
                case .exact:
                    matches += 1
                    endMissing()
                default:
                    if case .changed = kind { mismatches += 1 }
                    if missing == 0 { missingSince = now }
                    missing += 1
                }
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
        if !pending.isEmpty { giveUp() }
        return readyIndex < ready.count
    }

    /// Explicit positioning or a new load: nothing read before says anything about what comes.
    func reset() {
        release()
        entries.removeAll(); firstEntry = 0; digests.removeAll(); programs.removeAll(); runs.removeAll(); clock = 0
        endWork()
    }

    /// Goes on with what `predecessor` read on a connection this one replaces. `accepted` is the last timestamp of
    /// each played stream that was used. What was read behind it went down with the predecessor and has to come again.
    func continueHistory(from predecessor: LiveProgramReplayFilter, accepted: [Int32: Int64],
                         now: Double = ProcessInfo.processInfo.systemUptime) {
        guard isActive, predecessor.isActive, mainStream == predecessor.mainStream else { return }
        entries = predecessor.entries; firstEntry = predecessor.firstEntry
        digests = predecessor.digests; programs = predecessor.programs; clock = predecessor.clock
        runs = predecessor.runs
        for (stream, dts) in accepted where dts != Int64.min { forgetEverything(of: stream, behind: dts & (Self.wrap - 1)) }
        armedUntil = now + Self.reconnectWindowSeconds
    }

    // MARK: - Private

    /// `a - b` on a clock that wraps at 2^33.
    private static func distance(_ a: Int64, _ b: Int64) -> Int64 {
        let half = wrap / 2
        return ((a - b + half) & (wrap - 1)) - half
    }

    private func landsInAnEarlierProgram(_ key: Key, _ digest: SHA256.Digest) -> Bool {
        guard let programs = programs[key.stream], let current = programs.last else { return false }
        let ahead = Self.distance(key.dts, current.last)
        if abs(ahead) >= Self.stepTicks { return programs.dropLast().contains { Self.isNear(key.dts, $0) } }
        // Files that start at the same time read close to each other, so only an exact match tells them apart.
        // Right behind the last packet it is the program going on, and so it is in a file that plays twice.
        guard ahead <= 0 || ahead > Self.second, digests[at(key, current.run)] != digest else { return false }
        return programs.dropLast().contains {
            digests[at(key, $0.run)] == digest && digests[at(current.lastKey, $0.run)] != digests[current.lastKey]
        }
    }

    private func at(_ key: Key, _ run: Int) -> Key {
        var key = key
        key.run = run
        return key
    }

    /// Inside a program, or in the part of it that was gone or never remembered.
    private static func isNear(_ dts: Int64, _ program: Program) -> Bool {
        distance(dts, program.first) >= -historyTicks && distance(dts, program.last) <= second
    }

    private func classify(_ key: Key, _ digest: SHA256.Digest) -> Kind {
        guard let programs = programs[key.stream], let current = programs.last else { return .new }
        let ahead = Self.distance(key.dts, current.last)
        let place = rolledBack[key.stream] ?? nil
        let exact = programs.map(\.run).filter { digests[at(key, $0)] == digest }
        if let place {
            // One file can be in the history twice. The repeat runs forward through it, program by program.
            let onwards = Self.distance(key.dts, place.dts) >= 0
            if let run = exact.first(where: { onwards ? $0 >= place.run : $0 > place.run }) ?? exact.last { return .exact(run: run) }
            if place.run == current.run, ahead > 0 || abs(ahead) >= Self.stepTicks { return .new }
        } else {
            if let run = exact.last(where: { $0 != current.run }) ?? exact.last { return .exact(run: run) }
            if ahead > 0, ahead < Self.stepTicks { return .new }
        }
        // Inside the remembered span every packet is known, so another one there is other media, or was lost before.
        if programs.contains(where: { Self.distance(key.dts, $0.first) >= 0 && Self.distance(key.dts, $0.last) <= 0 }) { return .changed }
        return place != nil || programs.contains { Self.isNear(key.dts, $0) } ? .unseen : .new
    }

    private func remember(_ key: Key, _ digest: SHA256.Digest) {
        var list = programs[key.stream] ?? []
        if let current = list.last, abs(Self.distance(key.dts, current.last)) < Self.stepTicks {
            let step = Self.distance(key.dts, current.last)
            if step > 0 {
                list[list.count - 1].last = key.dts
                list[list.count - 1].lastKey = at(key, current.run)
                if key.stream == mainStream { clock += step }
            }
        } else {
            let run = (runs[key.stream] ?? 0) + 1
            runs[key.stream] = run
            list.append(Program(run: run, first: key.dts, last: key.dts, lastKey: at(key, run)))
        }
        programs[key.stream] = list
        let key = at(key, list[list.count - 1].run)
        if digests.updateValue(digest, forKey: key) == nil { entries.append(Entry(key: key, at: clock)) }
        while firstEntry < entries.count, entries[firstEntry].at < clock - Self.historyTicks
                || entries.count - firstEntry > Self.maximumEntries {
            forget(entries[firstEntry].key)
            firstEntry += 1
        }
        if firstEntry > 2_048 { entries.removeFirst(firstEntry); firstEntry = 0 }
    }

    private func forget(_ key: Key) {
        guard digests.removeValue(forKey: key) != nil, var list = programs[key.stream],
              let index = list.firstIndex(where: { $0.run == key.run }) else { return }
        if key.dts == list[index].last, index < list.count - 1 { list.remove(at: index) }
        else if Self.distance(key.dts, list[index].first) > 0 { list[index].first = key.dts }
        programs[key.stream] = list
    }

    private func forgetEverything(of stream: Int32, behind dts: Int64) {
        guard var list = programs[stream], let index = list.lastIndex(where: {
            Self.distance(dts, $0.first) >= 0 && Self.distance(dts, $0.last) <= 0
        }) else { return }
        let run = list[index].run
        let gone = entries.dropFirst(firstEntry).map(\.key).filter {
            $0.stream == stream && ($0.run > run || ($0.run == run && Self.distance($0.dts, dts) > 0))
        }
        for key in gone { digests.removeValue(forKey: key) }
        list.removeSubrange((index + 1)...)
        list[index].last = dts
        if let last = entries.dropFirst(firstEntry).last(where: { $0.key.stream == stream && $0.key.run == run && $0.key.dts == dts }) {
            list[index].lastKey = last.key
        }
        programs[stream] = list
    }

    private func route(_ element: Element, drops: Bool) -> Element? {
        if phase == .checking {
            hold(element, drops: drops)
            return nil
        }
        guard drops else { return element }
        if missing > 0 { hold(element, drops: true) } else { free(element) }
        return nil
    }

    private func hold(_ element: Element, drops: Bool) {
        pending.append((element, drops))
        pendingBytes += Int(max(packetOf(element).pointee.size, 0))
    }

    /// The picture matches again, or has passed the place it was read to: what was held for it is a repeat.
    private func endMissing() {
        missing = 0
        guard phase == .dropping else { return }
        for entry in pending { free(entry.element) }
        pending.removeAll(); pendingBytes = 0
    }

    private func settle(now: Double) {
        if phase == .checking {
            if matches >= Self.matchesToConfirm {
                phase = .dropping
                missing = 0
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
        if phase == .dropping, missing > Self.maximumMissingPictures
            || (missing > 0 && now - missingSince > Self.missingSeconds)
            || pendingBytes > LivePacketReplayGuard.maximumPendingBytes {
            giveUp()
            return
        }
        guard phase == .dropping, let mainPassedAt,
              rolledBack.isEmpty || (rolledBack[mainStream] == nil && clock - mainPassedAt > 5 * Self.second) else { return }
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
            remember(Key(stream: packet.pointee.stream_index, run: 0, dts: packet.pointee.dts & (Self.wrap - 1),
                         pts: packet.pointee.pts == Int64.min ? Int64.min : packet.pointee.pts & (Self.wrap - 1)),
                     SHA256.hash(data: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))))
        }
    }

    private func endWork() {
        phase = .idle
        armedUntil = -.infinity
        rolledBack.removeAll()
        pendingBytes = 0
        missing = 0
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
