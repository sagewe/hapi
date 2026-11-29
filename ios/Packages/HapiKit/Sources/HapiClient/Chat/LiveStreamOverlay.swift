import Foundation
import HapiProtocol

/// Pure state machine reconciling live `GET /v1/sessions/{id}/stream` token
/// deltas with persisted/Phase-A `WindowMessage` rows.
///
/// Key guarantees:
/// - Segments are keyed independently by `(segmentId, kind)` (or `(turnId, kind)`
///   when unsegmented) so `thinking` and `text` streams never collide.
/// - In-place reconciliation: when a Phase A `meta.streaming == true` row already
///   exists in `messages` with a matching `meta.segmentId`, `applying(to:)` updates
///   that row **in place** at its original chronological `seq` instead of relocating
///   it to `maxSeq + 100_000`.
/// - Zero-race seal handoff: `applying(to:)` scans non-streaming rows in the
///   passed-in `messages` immediately, dropping any live overlay segment whose
///   sealed row is already present even if `reconcile(with:)` has not run yet.
/// - Stable `streamId`: both live overlay synthetic rows and in-place merged rows
///   carry `seg:<segmentId>:<kind>` (matching `DecryptedMessage` / Web
///   `v1Adapters`), keeping `ChatBlock.id` and `TranscriptRow.id` constant across
///   live → Phase A → sealed transitions.
/// - Mid-turn join protection: any Phase A `meta.streaming == true` segment
///   already present on `/stream` connect is recorded in
///   `preExistingStreamingSegmentIds` and stays Phase-A-authoritative until sealed
///   or `turn_done`.
/// - Unsegmented stream hygiene: for providers without `segmentId` (Codex / Claude
///   CLI), `tool_use` / `assistant_message` frames mark open unsegmented segments
///   completed so subsequent deltas start fresh instead of concatenating the entire
///   turn, and `hasSealedAssistantCoverage` prunes them once persisted rows land.
public struct LiveStreamOverlay: Equatable, Sendable {
    public enum SegmentKind: String, Equatable, Sendable {
        case thinking
        case text
    }

    public struct Segment: Equatable, Sendable {
        public var key: String
        public var turnId: String
        public var segmentId: String?
        public var kind: SegmentKind
        public var text: String
        public var createdAt: Int
        /// Last message ID in the window when an unsegmented stream began.
        public var anchorMessageId: String?
        /// Non-nil once a tool/assistant boundary closed an unsegmented segment.
        public var completedAt: Int?

        public var totalLength: Int { text.count }

        public var streamId: String {
            if let segmentId {
                return Self.buildSegmentStreamId(segmentId: segmentId, kind: kind)
            }
            return "stream:\(turnId):\(kind.rawValue)"
        }

        public static func buildSegmentStreamId(
            segmentId: String,
            kind: SegmentKind,
            index: Int = 0
        ) -> String {
            index == 0
                ? "seg:\(segmentId):\(kind.rawValue)"
                : "seg:\(segmentId):\(kind.rawValue):\(index)"
        }
    }

    public private(set) var isConnected = false
    public private(set) var segments: [Segment] = []
    public private(set) var preExistingStreamingSegmentIds: Set<String> = []
    private var sealedSegmentIds: Set<String> = []
    private var awaitingInitialWindowSnapshot = false

    public init() {}

    public var hasActiveContent: Bool {
        segments.contains { !$0.text.isEmpty }
    }

    /// Apply one `/stream` lifecycle or wire event. Returns `true` when visible
    /// overlay output may have changed.
    @discardableResult
    public mutating func apply(
        _ event: SessionStreamClientEvent,
        now: Int,
        persistedMessages: [WindowMessage] = []
    ) -> Bool {
        switch event {
        case .connected:
            guard !isConnected else { return false }
            isConnected = true
            capturePreExistingStreaming(from: persistedMessages)
            return true

        case .disconnected:
            let changed = isConnected || !segments.isEmpty
            isConnected = false
            segments.removeAll()
            sealedSegmentIds.removeAll()
            preExistingStreamingSegmentIds.removeAll()
            awaitingInitialWindowSnapshot = false
            return changed

        case .event(let wire):
            switch wire {
            case .connected:
                guard !isConnected else { return false }
                isConnected = true
                capturePreExistingStreaming(from: persistedMessages)
                return true

            case .thinkingDelta(let turnId, let segmentId, let delta):
                guard !delta.isEmpty else { return false }
                if let segmentId,
                   sealedSegmentIds.contains(segmentId) || preExistingStreamingSegmentIds.contains(segmentId) {
                    return false
                }
                appendDelta(
                    turnId: turnId,
                    segmentId: segmentId,
                    kind: .thinking,
                    delta: delta,
                    now: now,
                    persistedMessages: persistedMessages
                )
                return true

            case .textDelta(let turnId, let segmentId, let delta):
                guard !delta.isEmpty else { return false }
                if let segmentId,
                   sealedSegmentIds.contains(segmentId) || preExistingStreamingSegmentIds.contains(segmentId) {
                    return false
                }
                appendDelta(
                    turnId: turnId,
                    segmentId: segmentId,
                    kind: .text,
                    delta: delta,
                    now: now,
                    persistedMessages: persistedMessages
                )
                return true

            case .toolUse(let turnId), .assistantMessage(let turnId):
                var changed = false
                for idx in segments.indices {
                    guard segments[idx].segmentId == nil else { continue }
                    if let turnId, !turnId.isEmpty, segments[idx].turnId != turnId { continue }
                    if segments[idx].completedAt == nil {
                        segments[idx].completedAt = now
                        changed = true
                    }
                }
                let before = segments.count
                segments.removeAll { seg in
                    seg.segmentId == nil && Self.hasSealedAssistantCoverage(persistedMessages, segment: seg)
                }
                if segments.count != before {
                    changed = true
                }
                return changed

            case .toolResult:
                return false

            case .turnDone(let turnId, _):
                let before = segments.count
                let hadPreExisting = !preExistingStreamingSegmentIds.isEmpty
                if turnId.isEmpty {
                    segments.removeAll()
                } else {
                    segments.removeAll { $0.turnId == turnId }
                }
                preExistingStreamingSegmentIds.removeAll()
                if segments.isEmpty {
                    sealedSegmentIds.removeAll()
                }
                return segments.count != before || hadPreExisting

            case .error(_, _, let resync):
                guard resync, !segments.isEmpty else { return false }
                segments.removeAll()
                sealedSegmentIds.removeAll()
                return true

            case .other:
                return false
            }
        }
    }

    /// Reconcile against authoritative window messages (called when `windowState`
    /// updates). Drops any live segment whose sealed `WindowMessage` has landed,
    /// clears sealed IDs from `preExistingStreamingSegmentIds`, captures mid-turn
    /// pre-existing streaming rows if the initial window landed after `/stream`
    /// connected, and prunes unsegmented segments already covered by persisted rows.
    @discardableResult
    public mutating func reconcile(with messages: [WindowMessage]) -> Bool {
        var removedAny = false
        var sealedNow = Set<String>()
        for row in messages {
            guard !Self.isStreamingRow(row), let segmentId = Self.segmentId(of: row) else { continue }
            sealedNow.insert(segmentId)
            sealedSegmentIds.insert(segmentId)
            preExistingStreamingSegmentIds.remove(segmentId)
            let before = segments.count
            segments.removeAll { $0.segmentId == segmentId }
            if segments.count != before {
                removedAny = true
            }
        }

        if isConnected && !messages.isEmpty {
            for row in messages where Self.isStreamingRow(row) {
                guard let sid = Self.segmentId(of: row),
                      !sealedNow.contains(sid),
                      !sealedSegmentIds.contains(sid),
                      !preExistingStreamingSegmentIds.contains(sid) else {
                    continue
                }
                var hasLive = false
                var liveLen = 0
                for seg in segments where seg.segmentId == sid {
                    hasLive = true
                    liveLen += seg.totalLength
                }
                let persistedLen = Self.assistantTextLength(of: row)
                let shouldProtect: Bool
                if awaitingInitialWindowSnapshot {
                    shouldProtect = !hasLive || (persistedLen > liveLen)
                } else if hasLive {
                    shouldProtect = persistedLen > liveLen
                } else {
                    shouldProtect = false
                }
                if shouldProtect {
                    preExistingStreamingSegmentIds.insert(sid)
                    let before = segments.count
                    segments.removeAll { $0.segmentId == sid }
                    if segments.count != before {
                        removedAny = true
                    }
                }
            }
            if awaitingInitialWindowSnapshot {
                awaitingInitialWindowSnapshot = false
            }
        }

        let beforeUnsegmented = segments.count
        segments.removeAll { seg in
            seg.segmentId == nil && Self.hasSealedAssistantCoverage(messages, segment: seg)
        }
        if segments.count != beforeUnsegmented {
            removedAny = true
        }

        return removedAny
    }

    /// Safety net when session `thinking` transitions `true -> false` without a
    /// `turn_done` frame arriving on `/stream`: clears active segments while
    /// keeping the live SSE connection alive for subsequent turns.
    @discardableResult
    public mutating func handleThinkingEnded() -> Bool {
        let changed = !segments.isEmpty || !preExistingStreamingSegmentIds.isEmpty
        segments.removeAll()
        preExistingStreamingSegmentIds.removeAll()
        if segments.isEmpty {
            sealedSegmentIds.removeAll()
        }
        return changed
    }

    /// Clear all active overlay segments and connection state (e.g. on deactivate).
    @discardableResult
    public mutating func reset() -> Bool {
        let changed = isConnected || !segments.isEmpty || !sealedSegmentIds.isEmpty || !preExistingStreamingSegmentIds.isEmpty
        isConnected = false
        segments.removeAll()
        sealedSegmentIds.removeAll()
        preExistingStreamingSegmentIds.removeAll()
        awaitingInitialWindowSnapshot = false
        return changed
    }

    /// Project the live overlay onto a window message list for `ChatPipeline`.
    public func applying(to messages: [WindowMessage]) -> [WindowMessage] {
        guard isConnected, hasActiveContent else { return messages }

        // Immediately detect any sealed segments already present in `messages`,
        // eliminating dual-observer races where `applying(to:)` runs before
        // `reconcile(with:)` finishes on the sibling AsyncStream.
        var sealedInWindow = sealedSegmentIds
        for row in messages where !Self.isStreamingRow(row) {
            if let sid = Self.segmentId(of: row) {
                sealedInWindow.insert(sid)
            }
        }

        var overlayBySegmentAndKind: [String: Segment] = [:]
        var unsegmentedLiveMaxLength = 0
        var hasUnsegmentedLive = false
        for seg in segments where seg.totalLength > 0 {
            if let sid = seg.segmentId {
                if !preExistingStreamingSegmentIds.contains(sid) && !sealedInWindow.contains(sid) {
                    overlayBySegmentAndKind["\(sid):\(seg.kind.rawValue)"] = seg
                }
            } else if !Self.hasSealedAssistantCoverage(messages, segment: seg) {
                hasUnsegmentedLive = true
                if seg.totalLength > unsegmentedLiveMaxLength {
                    unsegmentedLiveMaxLength = seg.totalLength
                }
            }
        }

        var consumedKeys = Set<String>()
        var suppressUnsegmentedOverlays = false
        var result: [WindowMessage] = []
        result.reserveCapacity(messages.count + segments.count)

        for row in messages {
            guard Self.isStreamingRow(row) else {
                result.append(row)
                continue
            }
            if let sid = Self.segmentId(of: row) {
                if preExistingStreamingSegmentIds.contains(sid) {
                    if let t = overlayBySegmentAndKind["\(sid):text"] { consumedKeys.insert(t.key) }
                    if let th = overlayBySegmentAndKind["\(sid):thinking"] { consumedKeys.insert(th.key) }
                    result.append(row)
                    continue
                }
                if sealedInWindow.contains(sid) {
                    // Authoritative sealed row is already in `messages`; drop stale streaming copy.
                    continue
                }
                let textOverlay = overlayBySegmentAndKind["\(sid):text"]
                let thinkingOverlay = overlayBySegmentAndKind["\(sid):thinking"]
                if textOverlay != nil || thinkingOverlay != nil {
                    // Merge live delta text IN PLACE at the row's original chronological
                    // position (preserving `id`, `seq`, `createdAt`, `invokedAt`), so
                    // segments never teleport past later tool/result rows.
                    let merged = Self.mergingOverlaysInPlace(
                        into: row,
                        segmentId: sid,
                        textOverlay: textOverlay,
                        thinkingOverlay: thinkingOverlay,
                        consumedKeys: &consumedKeys
                    )
                    result.append(merged)
                    continue
                }
                result.append(row)
            } else if hasUnsegmentedLive {
                if Self.assistantTextLength(of: row) > unsegmentedLiveMaxLength {
                    suppressUnsegmentedOverlays = true
                    result.append(row)
                }
                continue
            } else {
                result.append(row)
            }
        }

        let baseSeq = (result.compactMap(\.seq).max() ?? 0) + 100_000
        for (idx, seg) in segments.enumerated() where seg.totalLength > 0 {
            if consumedKeys.contains(seg.key) { continue }
            if let sid = seg.segmentId {
                if preExistingStreamingSegmentIds.contains(sid) || sealedInWindow.contains(sid) {
                    continue
                }
            } else {
                if suppressUnsegmentedOverlays || Self.hasSealedAssistantCoverage(messages, segment: seg) {
                    continue
                }
            }
            result.append(Self.makeWindowMessage(from: seg, syntheticSeq: baseSeq + idx))
        }
        return result
    }

    // MARK: - Helpers

    private mutating func capturePreExistingStreaming(from messages: [WindowMessage]) {
        preExistingStreamingSegmentIds.removeAll()
        for row in messages where Self.isStreamingRow(row) {
            if let sid = Self.segmentId(of: row), !sealedSegmentIds.contains(sid) {
                preExistingStreamingSegmentIds.insert(sid)
            }
        }
        if !preExistingStreamingSegmentIds.isEmpty {
            segments.removeAll { seg in
                guard let sid = seg.segmentId else { return false }
                return preExistingStreamingSegmentIds.contains(sid)
            }
        }
        awaitingInitialWindowSnapshot = messages.isEmpty
    }

    private mutating func appendDelta(
        turnId: String,
        segmentId: String?,
        kind: SegmentKind,
        delta: String,
        now: Int,
        persistedMessages: [WindowMessage]
    ) {
        // When a new turn begins, drop lingering completed segments from prior turns.
        segments.removeAll { $0.turnId != turnId && $0.completedAt != nil }

        let key = segmentId.map { Segment.buildSegmentStreamId(segmentId: $0, kind: kind) }
            ?? "stream:\(turnId):\(kind.rawValue)"

        if let idx = segments.firstIndex(where: { $0.key == key }),
           !(segments[idx].segmentId == nil && segments[idx].completedAt != nil) {
            segments[idx].text += delta
            segments[idx].completedAt = nil
            return
        }

        // Replace an already-completed unsegmented segment in place or append a fresh segment.
        let anchorId = segmentId == nil ? persistedMessages.last?.id : nil
        let fresh = Segment(
            key: key,
            turnId: turnId,
            segmentId: segmentId,
            kind: kind,
            text: delta,
            createdAt: now,
            anchorMessageId: anchorId,
            completedAt: nil
        )
        if let idx = segments.firstIndex(where: { $0.key == key }) {
            segments[idx] = fresh
        } else {
            segments.append(fresh)
        }
    }

    private static func mergingOverlaysInPlace(
        into row: WindowMessage,
        segmentId: String,
        textOverlay: Segment?,
        thinkingOverlay: Segment?,
        consumedKeys: inout Set<String>
    ) -> WindowMessage {
        guard var envelope = row.content.objectValue,
              var inner = envelope["content"]?.objectValue,
              var data = inner["data"]?.objectValue,
              var message = data["message"]?.objectValue,
              let blocks = message["content"]?.arrayValue else {
            return row
        }

        var changed = false
        var sawText = false
        var sawThinking = false
        var nextBlocks: [JSONValue] = []
        nextBlocks.reserveCapacity(blocks.count + 2)

        for blk in blocks {
            guard var obj = blk.objectValue, let type = obj["type"]?.stringValue else {
                nextBlocks.append(blk)
                continue
            }
            if type == "text", let existingText = obj["text"]?.stringValue, !sawText, let textOverlay {
                sawText = true
                consumedKeys.insert(textOverlay.key)
                let desiredStreamId = Segment.buildSegmentStreamId(segmentId: segmentId, kind: .text)
                let nextText = textOverlay.text.count >= existingText.count ? textOverlay.text : existingText
                if nextText != existingText || obj["streamId"]?.stringValue != desiredStreamId {
                    obj["text"] = .string(nextText)
                    obj["streamId"] = .string(desiredStreamId)
                    changed = true
                }
                nextBlocks.append(.object(obj))
                continue
            }
            if type == "thinking", let existingThinking = obj["thinking"]?.stringValue, !sawThinking, let thinkingOverlay {
                sawThinking = true
                consumedKeys.insert(thinkingOverlay.key)
                let desiredStreamId = Segment.buildSegmentStreamId(segmentId: segmentId, kind: .thinking)
                let nextThinking = thinkingOverlay.text.count >= existingThinking.count ? thinkingOverlay.text : existingThinking
                if nextThinking != existingThinking || obj["streamId"]?.stringValue != desiredStreamId {
                    obj["thinking"] = .string(nextThinking)
                    obj["streamId"] = .string(desiredStreamId)
                    changed = true
                }
                nextBlocks.append(.object(obj))
                continue
            }
            nextBlocks.append(blk)
        }

        if let thinkingOverlay, !sawThinking {
            consumedKeys.insert(thinkingOverlay.key)
            changed = true
            nextBlocks.insert(.object([
                "type": .string("thinking"),
                "thinking": .string(thinkingOverlay.text),
                "streamId": .string(Segment.buildSegmentStreamId(segmentId: segmentId, kind: .thinking)),
            ]), at: 0)
        }
        if let textOverlay, !sawText {
            consumedKeys.insert(textOverlay.key)
            changed = true
            nextBlocks.append(.object([
                "type": .string("text"),
                "text": .string(textOverlay.text),
                "streamId": .string(Segment.buildSegmentStreamId(segmentId: segmentId, kind: .text)),
            ]))
        }

        guard changed else { return row }
        message["content"] = .array(nextBlocks)
        data["message"] = .object(message)
        inner["data"] = .object(data)
        envelope["content"] = .object(inner)
        return WindowMessage(
            contentRevision: row.contentRevision,
            id: row.id,
            seq: row.seq,
            localId: row.localId,
            content: .object(envelope),
            createdAt: row.createdAt,
            invokedAt: row.invokedAt,
            scheduledAt: row.scheduledAt,
            status: row.status
        )
    }

    private static func makeWindowMessage(from seg: Segment, syntheticSeq: Int) -> WindowMessage {
        let block: JSONValue = switch seg.kind {
        case .thinking:
            .object([
                "type": .string("thinking"),
                "thinking": .string(seg.text),
                "streamId": .string(seg.streamId),
            ])
        case .text:
            .object([
                "type": .string("text"),
                "text": .string(seg.text),
                "streamId": .string(seg.streamId),
            ])
        }
        var meta: [String: JSONValue] = [
            "streaming": .bool(true),
            "streamTurnId": .string(seg.turnId),
        ]
        if let segmentId = seg.segmentId {
            meta["segmentId"] = .string(segmentId)
        }
        let envelope: JSONValue = .object([
            "role": .string("agent"),
            "content": .object([
                "type": .string("output"),
                "data": .object([
                    "type": .string("assistant"),
                    "message": .object([
                        "role": .string("assistant"),
                        "content": .array([block]),
                    ]),
                ]),
            ]),
            "meta": .object(meta),
        ])
        return WindowMessage(
            id: "stream:\(seg.key)",
            seq: syntheticSeq,
            content: envelope,
            createdAt: seg.createdAt,
            invokedAt: .number(seg.createdAt)
        )
    }

    private static func hasSealedAssistantCoverage(
        _ messages: [WindowMessage],
        segment: Segment
    ) -> Bool {
        var startIndex = 0
        if let anchorId = segment.anchorMessageId,
           let anchorIndex = messages.firstIndex(where: { $0.id == anchorId }) {
            startIndex = anchorIndex + 1
        }
        guard startIndex < messages.count else { return false }
        for idx in startIndex..<messages.count {
            let row = messages[idx]
            if isStreamingRow(row) { continue }
            guard let blocks = assistantOutputBlocks(of: row) else { continue }
            for blk in blocks {
                guard let obj = blk.objectValue, let type = obj["type"]?.stringValue else { continue }
                switch segment.kind {
                case .text:
                    if type == "text", let text = obj["text"]?.stringValue, !text.isEmpty {
                        if segment.completedAt != nil { return true }
                        if text.count >= segment.text.count && text.hasPrefix(segment.text) {
                            return true
                        }
                    }
                case .thinking:
                    if type == "thinking", let thinking = obj["thinking"]?.stringValue, !thinking.isEmpty {
                        if segment.completedAt != nil { return true }
                        if thinking.count >= segment.text.count && thinking.hasPrefix(segment.text) {
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    public static func isStreamingRow(_ row: WindowMessage) -> Bool {
        row.content.objectValue?["meta"]?.objectValue?["streaming"]?.boolValue == true
    }

    public static func segmentId(of row: WindowMessage) -> String? {
        let meta = row.content.objectValue?["meta"]?.objectValue
        let raw = meta?["segmentId"]?.stringValue ?? meta?["segment_id"]?.stringValue
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    private static func assistantOutputBlocks(of row: WindowMessage) -> [JSONValue]? {
        guard let outer = row.content.objectValue,
              outer["role"]?.stringValue == "agent",
              let inner = outer["content"]?.objectValue,
              inner["type"]?.stringValue == "output",
              let data = inner["data"]?.objectValue,
              data["type"]?.stringValue == "assistant",
              let message = data["message"]?.objectValue,
              let blocks = message["content"]?.arrayValue else {
            return nil
        }
        return blocks
    }

    private static func assistantTextLength(of row: WindowMessage) -> Int {
        guard let blocks = assistantOutputBlocks(of: row) else { return 0 }
        var total = 0
        for blk in blocks {
            guard let obj = blk.objectValue else { continue }
            if let t = obj["text"]?.stringValue { total += t.count }
            if let th = obj["thinking"]?.stringValue { total += th.count }
        }
        return total
    }
}
