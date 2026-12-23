import Foundation

/// Pure helpers for the multi-source session timeline (continuation / catch-up mode).
enum TimelineMerger {

    // MARK: Offsets

    /// Orders all backfill tracks (relative order preserved) before live tracks (relative order preserved) and assigns
    /// cumulative `timelineOffset`s. `deltasByTrackID[id] = newOffset - oldOffset` (0 when unchanged).
    static func recomputeTrackOffsets(_ tracks: [AudioSourceTrack]) -> (tracks: [AudioSourceTrack], deltasByTrackID: [UUID: TimeInterval]) {
        let ordered = tracks.filter { $0.kind == .backfillFile } + tracks.filter { $0.kind == .liveRecording }
        var result: [AudioSourceTrack] = []
        var deltas: [UUID: TimeInterval] = [:]
        var cursor: TimeInterval = 0
        for var t in ordered {
            deltas[t.id] = cursor - t.timelineOffset
            t.timelineOffset = cursor
            cursor += max(0, t.duration)
            result.append(t)
        }
        return (result, deltas)
    }

    /// Shifts segment/block times by their track's delta; items without a `sourceTrackID` belong to `legacyLiveTrackID`.
    /// Both arrays are re-sorted by `startTime` (stable).
    static func shiftTimeline(segments: inout [TranscriptSegment], blocks: inout [CleanedBlock],
                              deltasByTrackID: [UUID: TimeInterval], legacyLiveTrackID: UUID?) {
        func delta(for track: UUID?) -> TimeInterval {
            guard let key = track ?? legacyLiveTrackID else { return 0 }
            return deltasByTrackID[key] ?? 0
        }
        for i in segments.indices {
            let d = delta(for: segments[i].sourceTrackID)
            if d != 0 { segments[i].startTime += d; segments[i].endTime += d }
        }
        for i in blocks.indices {
            let d = delta(for: blocks[i].sourceTrackID)
            if d != 0 { blocks[i].startTime += d; blocks[i].endTime += d }
        }
        segments = stableSorted(segments) { $0.startTime }
        blocks = stableSorted(blocks) { $0.startTime }
    }

    private static func stableSorted<T>(_ items: [T], by key: (T) -> TimeInterval) -> [T] {
        items.enumerated().sorted { a, b in
            let ka = key(a.element), kb = key(b.element)
            return ka == kb ? a.offset < b.offset : ka < kb
        }.map(\.element)
    }

    // MARK: Playback

    /// Maps a unified session time to (file, local time). Falls back to `fallbackPath` with the time unchanged.
    static func resolvePlaybackTarget(sessionTime: TimeInterval, tracks: [AudioSourceTrack], fallbackPath: String?) -> (url: URL, localTime: TimeInterval)? {
        let playable = tracks.filter { !$0.filePath.isEmpty }.sorted { $0.timelineOffset < $1.timelineOffset }
        if !playable.isEmpty {
            let t = max(0, sessionTime)
            let chosen = playable.last(where: { $0.timelineOffset <= t }) ?? playable[0]
            var local = max(0, t - chosen.timelineOffset)
            if chosen.duration > 0 { local = min(local, chosen.duration) }
            return (URL(fileURLWithPath: chosen.filePath), local)
        }
        if let path = fallbackPath, !path.isEmpty {
            return (URL(fileURLWithPath: path), max(0, sessionTime))
        }
        return nil
    }

    // MARK: Join de-duplication

    /// IDs of leading live segments that duplicate the tail of the backfilled content (the recording overlap at the join).
    /// A live segment (within `overlapWindowSeconds` of the first live segment) is a duplicate when most of its character
    /// bigrams already occur in the backfill tail (last `overlapWindowSeconds`).
    static func findDuplicateJoinSegmentIDs(backfillSegments: [TranscriptSegment], liveSegments: [TranscriptSegment],
                                            overlapWindowSeconds: TimeInterval = 45,
                                            similarityThreshold: Double = 0.55) -> Set<UUID> {
        let back = backfillSegments.filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let live = liveSegments.filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let backEnd = back.map(\.endTime).max(), let liveStart = live.map(\.startTime).min() else { return [] }
        let tail = back.filter { $0.endTime >= backEnd - overlapWindowSeconds }
        var tailBigrams = Set<String>()
        for s in tail { tailBigrams.formUnion(bigrams(s.text)) }
        guard !tailBigrams.isEmpty else { return [] }
        var duplicates = Set<UUID>()
        for seg in live.sorted(by: { $0.startTime < $1.startTime }) where seg.startTime <= liveStart + overlapWindowSeconds {
            let b = bigrams(seg.text)
            guard b.count >= 6 else { continue }
            let containment = Double(b.intersection(tailBigrams).count) / Double(b.count)
            if containment >= similarityThreshold { duplicates.insert(seg.id) }
        }
        return duplicates
    }

    private static func bigrams(_ s: String) -> Set<String> {
        let chars = s.filter { !$0.isWhitespace && !$0.isNewline && !$0.isPunctuation && !$0.isSymbol }.map { $0 }
        guard chars.count >= 2 else { return [] }
        var set = Set<String>()
        for i in 0..<(chars.count - 1) { set.insert(String(chars[i...i + 1])) }
        return set
    }
}
