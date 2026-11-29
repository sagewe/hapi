import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import HapiClient
@testable import HapiProtocol

@Suite("Reins Phase B — Live Stream, Queue/Steer, and Usage Projection")
struct ReinsPhaseBTests {

    // MARK: - 1. meta.usage -> DecryptedMessage -> Normalize -> Reduce -> LatestUsage

    @Test("StoredMessage meta.usage projects context_tokens and context_window to LatestUsage")
    func metaUsageProjectsToLatestUsage() throws {
        let json = """
        {
          "id": "msg-usage-1",
          "seq": 10,
          "role": "assistant",
          "created_at": 1730000010000,
          "blocks": [{"type": "text", "text": "Done checking."}],
          "meta": {
            "model": "claude-opus-4-6",
            "usage": {
              "input_tokens": 12000,
              "output_tokens": 850,
              "cache_read_input_tokens": 30000,
              "context_tokens": 42000,
              "context_window": 200000
            }
          }
        }
        """
        let decoded = try HapiJSON.decoder.decode(DecryptedMessage.self, from: Data(json.utf8))
        let normalized = try #require(normalizeDecryptedMessage(decoded))
        #expect(normalized.model == "claude-opus-4-6")
        #expect(normalized.usage?.inputTokens == 12000)
        #expect(normalized.usage?.outputTokens == 850)
        #expect(normalized.usage?.cacheReadInputTokens == 30000)
        #expect(normalized.usage?.contextTokens == 42000)
        #expect(normalized.usage?.contextWindow == 200000)

        let reduced = reduceChatBlocks([normalized], agentState: nil)
        let latest = try #require(reduced.latestUsage)
        #expect(latest.contextSize == 42000)
        #expect(latest.contextWindow == 200000)
        #expect(latest.inputTokens == 12000)
        #expect(latest.outputTokens == 850)
        #expect(latest.cacheRead == 30000)
    }

    // MARK: - 2. /v1/sessions/{id}/stream decoding & LiveStreamOverlay reconciliation

    @Test("SessionStreamEvent decodes connected, thinking_delta, text_delta, tool/assistant boundaries, turn_done, error, and unknown")
    func sessionStreamEventDecoding() throws {
        let samples: [(String, SessionStreamEvent)] = [
            (#"{"type":"connected"}"#, .connected),
            (#"{"type":"thinking_delta","turnId":"t1","segmentId":"seg-1","delta":"plan..."}"#,
             .thinkingDelta(turnId: "t1", segmentId: "seg-1", delta: "plan...")),
            (#"{"type":"text_delta","turnId":"t1","segmentId":"seg-2","delta":"Hello"}"#,
             .textDelta(turnId: "t1", segmentId: "seg-2", delta: "Hello")),
            (#"{"type":"tool_use","turnId":"t1","id":"call-1"}"#, .toolUse(turnId: "t1")),
            (#"{"type":"tool_result","turnId":"t1","id":"call-1"}"#, .toolResult(turnId: "t1")),
            (#"{"type":"assistant_message","turnId":"t1","text":"done"}"#, .assistantMessage(turnId: "t1")),
            (#"{"type":"turn_done","turnId":"t1","aborted":false}"#,
             .turnDone(turnId: "t1", aborted: false)),
            (#"{"type":"error","turnId":"t1","message":"lagged","resync":true}"#,
             .error(turnId: "t1", message: "lagged", resync: true)),
            (#"{"type":"future_event","x":1}"#, .other(type: "future_event")),
        ]
        for (raw, expected) in samples {
            let decoded = try HapiJSON.decoder.decode(SessionStreamEvent.self, from: Data(raw.utf8))
            #expect(decoded == expected)
        }
    }

    @Test("LiveStreamOverlay updates Phase A rows in-place, preserves chronological order, and hands off on seal / turn_done")
    func liveStreamOverlayReconciliation() throws {
        var overlay = LiveStreamOverlay()
        let c0 = overlay.apply(.connected, now: 1000)
        #expect(c0)
        let c1 = overlay.apply(.event(.thinkingDelta(turnId: "t1", segmentId: "seg-1", delta: "Think ")), now: 1001)
        #expect(c1)
        let c2 = overlay.apply(.event(.thinkingDelta(turnId: "t1", segmentId: "seg-1", delta: "step")), now: 1002)
        #expect(c2)
        let c3 = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: "seg-2", delta: "Hello ")), now: 1003)
        #expect(c3)
        let c4 = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: "seg-2", delta: "world")), now: 1004)
        #expect(c4)

        // Phase A streaming upsert for seg-2 arrives with shorter prefix -> updated IN PLACE at seq 5 (no relocation!)
        let streamingRow = try makeStoredRow(
            id: "msg-seg-2",
            seq: 5,
            text: "Hello",
            meta: ["streaming": .bool(true), "segmentId": .string("seg-2")]
        )
        let projected = overlay.applying(to: [streamingRow])
        // Expect msg-seg-2 updated in-place at index 0 with "Hello world" + unpersisted seg-1 appended at index 1
        #expect(projected.count == 2)
        #expect(projected[0].id == "msg-seg-2")
        #expect(projected[0].seq == 5)
        #expect(extractFirstBlockText(projected[0]) == "Hello world")
        #expect(projected[1].id == "stream:seg:seg-1:thinking")

        // Sealed message for seg-2 lands -> overlay drops seg-2 cleanly, leaving sealed row + seg-1
        let sealedRow = try makeStoredRow(
            id: "msg-seg-2",
            seq: 5,
            text: "Hello world",
            meta: ["segmentId": .string("seg-2")]
        )
        let reconciled = overlay.reconcile(with: [sealedRow])
        #expect(reconciled)
        let afterSeal = overlay.applying(to: [sealedRow])
        #expect(afterSeal.count == 2)
        #expect(afterSeal.contains { $0.id == "msg-seg-2" })
        #expect(afterSeal.contains { $0.id == "stream:seg:seg-2:text" } == false)

        // Late delta for already-sealed seg-2 is ignored
        let lateDelta = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: "seg-2", delta: "!")), now: 1005)
        #expect(lateDelta == false)

        // turn_done clears remaining segments for t1
        let doneChanged = overlay.apply(.event(.turnDone(turnId: "t1", aborted: false)), now: 1006)
        #expect(doneChanged)
        #expect(overlay.hasActiveContent == false)
        #expect(overlay.applying(to: [sealedRow]).count == 1)
    }

    @Test("LiveStreamOverlay updates streaming row in place without moving it past later tool rows")
    func liveStreamOverlayInPlacePreservesOrderBeforeLaterTools() throws {
        var overlay = LiveStreamOverlay()
        _ = overlay.apply(.connected, now: 1000)
        _ = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: "seg-prose", delta: "Uploading to TestFlight...")), now: 1001)

        let streamingText = try makeStoredRow(
            id: "msg-prose",
            seq: 10,
            text: "Uploading",
            meta: ["streaming": .bool(true), "segmentId": .string("seg-prose")]
        )
        let laterTool = WindowMessage(
            id: "msg-tool-11",
            seq: 11,
            content: .object([
                "role": .string("agent"),
                "content": .object([
                    "type": .string("output"),
                    "data": .object([
                        "type": .string("user"),
                        "message": .object([
                            "role": .string("user"),
                            "content": .array([
                                .object([
                                    "type": .string("tool_result"),
                                    "tool_use_id": .string("call-1"),
                                    "content": .string("ok"),
                                    "is_error": .bool(false),
                                ])
                            ]),
                        ]),
                    ]),
                ]),
            ]),
            createdAt: 1002,
            invokedAt: .number(1002)
        )

        let projected = overlay.applying(to: [streamingText, laterTool])
        #expect(projected.count == 2)
        #expect(projected[0].id == "msg-prose")
        #expect(projected[0].seq == 10)
        #expect(projected[1].id == "msg-tool-11")
        #expect(projected[1].seq == 11)
    }

    @Test("LiveStreamOverlay immediately suppresses duplicate overlay when sealed row arrives before reconcile()")
    func liveStreamOverlayZeroRaceSuppressesBeforeReconcile() throws {
        var overlay = LiveStreamOverlay()
        _ = overlay.apply(.connected, now: 1000)
        _ = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: "seg-race", delta: "Final answer")), now: 1001)

        // Simulate ChatModel calling applying(to:) with sealed row BEFORE ChatInteractor calls reconcile(with:).
        let sealedRow = try makeStoredRow(
            id: "msg-race",
            seq: 12,
            text: "Final answer",
            meta: ["segmentId": .string("seg-race")]
        )
        let projected = overlay.applying(to: [sealedRow])
        #expect(projected.count == 1)
        #expect(projected[0].id == "msg-race")
    }

    @Test("LiveStreamOverlay prunes unsegmented deltas on tool boundaries and persisted assistant coverage")
    func liveStreamOverlayUnsegmentedToolBoundaryCleanup() throws {
        var overlay = LiveStreamOverlay()
        _ = overlay.apply(.connected, now: 1000)
        _ = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: nil, delta: "Step 1")), now: 1001)
        _ = overlay.apply(.event(.toolUse(turnId: "t1")), now: 1002)

        // Persisted Step 1 message lands -> applying & reconcile drop unsegmented Step 1.
        let persistedStep1 = try makeStoredRow(id: "m1", seq: 1, text: "Step 1", meta: [:])
        let projected1 = overlay.applying(to: [persistedStep1])
        #expect(projected1.count == 1)
        #expect(projected1[0].id == "m1")

        // Next unsegmented delta starts fresh ("Step 2"), NOT "Step 1Step 2".
        _ = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: nil, delta: "Step 2")), now: 1003, persistedMessages: [persistedStep1])
        let projected2 = overlay.applying(to: [persistedStep1])
        #expect(projected2.count == 2)
        #expect(extractFirstBlockText(projected2[1]) == "Step 2")

        // Safety-net handleThinkingEnded clears lingering segments while keeping SSE connected.
        let cleared = overlay.handleThinkingEnded()
        #expect(cleared)
        #expect(overlay.isConnected)
        #expect(overlay.hasActiveContent == false)
    }

    @Test("Stable streamId keeps ChatBlock.id constant across live overlay, Phase A upsert, and sealed message")
    func stableStreamIdAcrossLivePhaseAAndSealed() async throws {
        var overlay = LiveStreamOverlay()
        _ = overlay.apply(.connected, now: 1000)
        _ = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: "seg-stable", delta: "Hello")), now: 1001)

        let pipeline = ChatPipeline()

        // 1. Live overlay before Phase A lands
        let liveBlocks = await pipeline.run(messages: overlay.applying(to: []), agentState: nil, hasMoreMessages: false)
        #expect(liveBlocks.count == 1)
        let liveId = visibleBlockId(liveBlocks[0])
        #expect(liveId == "seg:seg-stable:text")

        // 2. Phase A streaming upsert merged in-place
        let phaseA = try makeStoredRow(
            id: "uuid-99",
            seq: 20,
            text: "Hello",
            meta: ["streaming": .bool(true), "segmentId": .string("seg-stable")]
        )
        _ = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: "seg-stable", delta: " world")), now: 1002)
        let phaseABlocks = await pipeline.run(messages: overlay.applying(to: [phaseA]), agentState: nil, hasMoreMessages: false)
        #expect(phaseABlocks.count == 1)
        #expect(visibleBlockId(phaseABlocks[0]) == liveId)

        // 3. Sealed stored row
        let sealed = try makeStoredRow(
            id: "uuid-99",
            seq: 20,
            text: "Hello world",
            meta: ["segmentId": .string("seg-stable")]
        )
        _ = overlay.reconcile(with: [sealed])
        let sealedBlocks = await pipeline.run(messages: overlay.applying(to: [sealed]), agentState: nil, hasMoreMessages: false)
        #expect(sealedBlocks.count == 1)
        #expect(visibleBlockId(sealedBlocks[0]) == liveId)
    }

    private func extractFirstBlockText(_ row: WindowMessage) -> String? {
        guard case .object(let envelope) = row.content,
              case .object(let inner) = envelope["content"],
              case .object(let data) = inner["data"],
              case .object(let message) = data["message"],
              case .array(let blocks) = message["content"],
              case .object(let first) = blocks.first,
              case .string(let text) = first["text"] else {
            return nil
        }
        return text
    }

    private func visibleBlockId(_ block: VisibleChatBlock) -> String {
        switch block {
        case .block(let b): return b.id
        case .toolGroup(let g): return g.id
        }
    }

    @Test("LiveStreamOverlay protects mid-turn pre-existing segments from fast bursts while streaming new segments at 60fps")
    func liveStreamOverlayMidTurnPreExistingProtection() throws {
        let shortPrefix = "First 50 chars already streamed before join..."
        let preExistingRow = try makeStoredRow(
            id: "msg-mid",
            seq: 8,
            text: shortPrefix,
            meta: ["streaming": .bool(true), "segmentId": .string("seg-mid")]
        )

        var overlay = LiveStreamOverlay()
        let connected = overlay.apply(.connected, now: 2000, persistedMessages: [preExistingRow])
        #expect(connected)
        // Duplicate wire connected frame must not clear preExistingStreamingSegmentIds.
        let dupConnected = overlay.apply(.event(.connected), now: 2001, persistedMessages: [preExistingRow])
        #expect(dupConnected == false)
        #expect(overlay.preExistingStreamingSegmentIds.contains("seg-mid"))

        // Fast streaming burst exceeding the 46-char Phase A prefix inside an 800ms interval must be ignored.
        let burst = String(repeating: "B", count: 120)
        let burstApplied = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: "seg-mid", delta: burst)), now: 2002)
        #expect(burstApplied == false)
        #expect(overlay.segments.isEmpty)

        // Newly opened segment in the same turn streams at 60fps without disturbing preExistingRow.
        let newSegApplied = overlay.apply(.event(.textDelta(turnId: "t1", segmentId: "seg-new", delta: "Fresh 60fps")), now: 2003)
        #expect(newSegApplied)
        let newSegmentPhaseA = try makeStoredRow(
            id: "msg-new",
            seq: 9,
            text: "Fresh",
            meta: ["streaming": .bool(true), "segmentId": .string("seg-new")]
        )
        let projected = overlay.applying(to: [preExistingRow, newSegmentPhaseA])
        #expect(projected.count == 2)
        #expect(projected[0].id == "msg-mid")
        #expect(projected[1].id == "msg-new")
        #expect(extractFirstBlockText(projected[1]) == "Fresh 60fps")

        // Sealing seg-mid clears it from preExistingStreamingSegmentIds.
        let sealedMid = try makeStoredRow(
            id: "msg-mid",
            seq: 8,
            text: shortPrefix + burst,
            meta: ["segmentId": .string("seg-mid")]
        )
        _ = overlay.reconcile(with: [sealedMid, newSegmentPhaseA])
        #expect(overlay.preExistingStreamingSegmentIds.contains("seg-mid") == false)

        // turn_done clears remaining segments and any remaining pre-existing tracking.
        let doneChanged = overlay.apply(.event(.turnDone(turnId: "t1", aborted: false)), now: 2010)
        #expect(doneChanged)
        #expect(overlay.preExistingStreamingSegmentIds.isEmpty)
        #expect(overlay.hasActiveContent == false)
    }

    @Test("LiveStreamOverlay protects 3000-char mid-turn Phase A prefix when stream connects before initial window arrives")
    func liveStreamOverlayColdOpenMidTurnProtection() throws {
        var overlay = LiveStreamOverlay()
        let connected = overlay.apply(.connected, now: 3000, persistedMessages: [])
        #expect(connected)
        let firstDelta = overlay.apply(.event(.textDelta(turnId: "t2", segmentId: "seg-cold", delta: "x")), now: 3001)
        #expect(firstDelta)

        let phaseA3000 = try makeStoredRow(
            id: "msg-cold",
            seq: 20,
            text: String(repeating: "Z", count: 3000),
            meta: ["streaming": .bool(true), "segmentId": .string("seg-cold")]
        )

        // Reconciling initial window promotes seg-cold to preExistingStreamingSegmentIds and drops the 1-char tail.
        let reconciled = overlay.reconcile(with: [phaseA3000])
        #expect(reconciled)
        #expect(overlay.preExistingStreamingSegmentIds.contains("seg-cold"))
        #expect(overlay.segments.isEmpty)

        // Even a subsequent 5000-char burst stays ignored so Phase A remains authoritative until seal.
        let bigBurst = String(repeating: "Y", count: 5000)
        let burstApplied = overlay.apply(.event(.textDelta(turnId: "t2", segmentId: "seg-cold", delta: bigBurst)), now: 3002)
        #expect(burstApplied == false)
        let projected = overlay.applying(to: [phaseA3000])
        #expect(projected.count == 1)
        #expect(projected.first?.id == "msg-cold")
    }

    // MARK: - 3. Queue / Steer / Cancel / Retry wire shapes

    @Test("QueuedStateResponse decodes dispatchingLocalIds and SyncEvent decodes Phase B queue events")
    func queueAndSteerWireContracts() throws {
        let qsJson = """
        {
          "queuedLocalIds": ["l-1"],
          "indeterminateLocalIds": ["l-2"],
          "dispatchingLocalIds": ["l-3"],
          "invokedLocalMessages": [{"localId": "l-0", "invokedAt": 1730000005000}]
        }
        """
        let qs = try HapiJSON.decoder.decode(QueuedStateResponse.self, from: Data(qsJson.utf8))
        #expect(qs.queuedLocalIds == ["l-1"])
        #expect(qs.indeterminateLocalIds == ["l-2"])
        #expect(qs.dispatchingLocalIds == ["l-3"])
        #expect(qs.invokedLocalMessages == [InvokedLocalMessage(localId: "l-0", invokedAt: 1730000005000)])

        let consumedJson = """
        {"type":"messages_consumed","session_id":"s1","local_ids":["l-1"],"invoked_at":1730000009000,"steered":true}
        """
        let consumed = try HapiJSON.decoder.decode(SyncEvent.self, from: Data(consumedJson.utf8))
        #expect(consumed == .messagesConsumed(namespace: nil, sessionId: "s1", localIds: ["l-1"], invokedAt: 1730000009000))

        let indetJson = """
        {"type":"messages_indeterminate","session_id":"s1","local_ids":["l-2"],"dispatching":true}
        """
        let indet = try HapiJSON.decoder.decode(SyncEvent.self, from: Data(indetJson.utf8))
        #expect(indet == .messagesIndeterminate(namespace: nil, sessionId: "s1", localIds: ["l-2"]))

        let steerResp = try HapiJSON.decoder.decode(
            SteerQueuedMessageResponse.self,
            from: Data(#"{"status":"steered","localId":"l-1"}"#.utf8)
        )
        #expect(steerResp == .steered(localId: "l-1"))

        let cancelResp = try HapiJSON.decoder.decode(
            CancelMessageResponse.self,
            from: Data(#"{"status":"cancelled","localId":"l-1"}"#.utf8)
        )
        #expect(cancelResp == .cancelled(localId: "l-1"))

        let retryResp = try HapiJSON.decoder.decode(
            RetryIndeterminateMessageResponse.self,
            from: Data(#"{"status":"retried","localId":"l-2"}"#.utf8)
        )
        #expect(retryResp.status == "retried")
        #expect(retryResp.localId == "l-2")
    }

    // MARK: - 4. SessionStreamClient end-to-end with mock SSETransport

    @Test("SessionStreamClient connects with Bearer auth to /v1/sessions/{id}/stream and streams events")
    func sessionStreamClientStreamsWithBearerAuth() async throws {
        let transport = MockStreamTransport(chunks: [
            "data: {\"type\":\"connected\"}\n\n",
            "data: {\"type\":\"text_delta\",\"turnId\":\"t9\",\"segmentId\":\"s9\",\"delta\":\"Hi\"}\n\n",
            "data: {\"type\":\"turn_done\",\"turnId\":\"t9\",\"aborted\":false}\n\n",
        ])
        let client = SessionStreamClient(
            baseURL: URL(string: "https://hub.example")!,
            sessionId: "sess-42",
            tokenProvider: { _ in "jwt-abc" },
            transport: transport
        )
        let stream = await client.start()
        var received: [SessionStreamClientEvent] = []
        for await event in stream {
            received.append(event)
            if case .event(.turnDone) = event {
                await client.stop()
                break
            }
        }
        let req = try #require(await transport.lastRequest())
        #expect(req.url?.absoluteString == "https://hub.example/v1/sessions/sess-42/stream")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer jwt-abc")
        #expect(received.contains(.connected))
        #expect(received.contains(.event(.textDelta(turnId: "t9", segmentId: "s9", delta: "Hi"))))
        #expect(received.contains(.event(.turnDone(turnId: "t9", aborted: false))))
    }

    // MARK: - Helpers

    private func makeStoredRow(id: String, seq: Int, text: String, meta: [String: JSONValue]) throws -> WindowMessage {
        let payload: JSONValue = .object([
            "id": .string(id),
            "seq": .number(Double(seq)),
            "role": .string("assistant"),
            "created_at": .number(1730000001000),
            "blocks": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "meta": .object(meta),
        ])
        let data = try HapiJSON.encoder.encode(payload)
        let wire = try HapiJSON.decoder.decode(DecryptedMessage.self, from: data)
        return WindowMessage(wire: wire)
    }
}

private actor MockStreamTransport: SSETransport {
    private let chunks: [String]
    private var captured: URLRequest?

    init(chunks: [String]) {
        self.chunks = chunks
    }

    func lastRequest() -> URLRequest? { captured }

    nonisolated func connect(_ request: URLRequest) -> AsyncThrowingStream<SSETransportEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.record(request)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                continuation.yield(.connected(response))
                for chunk in self.chunks {
                    continuation.yield(.bytes(Data(chunk.utf8)))
                }
                continuation.finish()
            }
        }
    }

    private func record(_ request: URLRequest) {
        captured = request
    }
}
