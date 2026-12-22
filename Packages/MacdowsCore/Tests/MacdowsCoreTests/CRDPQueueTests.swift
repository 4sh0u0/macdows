import CRDPQueue
import Foundation
import Testing

// MARK: - Test helpers

/// Thread-safe counter used both as a schedule_drain/wakeup call counter and as a
/// generation allocator for the concurrency tests below. Not exposed by the C API —
/// purely a test harness helper, passed to C callbacks via `Unmanaged`.
final class CRDPQAtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt32 = 0

    func increment() -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }

    var current: UInt32 {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// Per-producer record of "the generation this producer published last for each
/// surfaceId", plus how many of its publishes the C layer rejected. Each producer fills
/// its own entry from its own thread, where its publishes are sequential, so the value is
/// exact. The frame-lane stress test uses these to bound each slot's settled value to
/// the two producers' last publishes to it; on its own that bound does not catch a whole
/// producer's writes being dropped (the survivor's last publish is still in the set),
/// which the test's sequential follow-up publish from the joining thread covers (that
/// step also catches a lane that overwrites only with a higher generation).
///
/// Why not "the highest generation ever published": taking a generation and publishing
/// it are two separate steps, so a producer can take a lower generation, be preempted
/// while the other producer takes and publishes a higher one, and only then publish its
/// own. The slot then legitimately holds the lower one (last writer wins, not highest
/// generation wins), which a max-based oracle misreports as a failure.
final class CRDPQLastPublishLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lastByProducer: [Int: [UInt32: UInt32]] = [:]
    private var rejectedByProducer: [Int: Int] = [:]

    func store(producer: Int, lastPublished: [UInt32: UInt32], rejected: Int) {
        lock.lock(); defer { lock.unlock() }
        lastByProducer[producer] = lastPublished
        rejectedByProducer[producer] = rejected
    }

    func lastPublished(producer: Int) -> [UInt32: UInt32]? {
        lock.lock(); defer { lock.unlock() }
        return lastByProducer[producer]
    }

    func rejected(producer: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return rejectedByProducer[producer]
    }
}

/// The C queue types (`OpaquePointer`, wrapping `crdpq_control_t`/`crdpq_frames_t`) are
/// genuinely safe to share across threads — that's the entire point of this library's
/// internal locking — but Swift's strict concurrency checker has no way to know that
/// about an opaque C pointer. This box tells it what the C API's own contract already
/// guarantees, scoped to exactly the stress tests below that need to capture a queue
/// pointer into a `@Sendable` closure running on `DispatchQueue.global()`.
///
/// Not `private`: `CRDPQueueHardeningTests.swift`'s own stress tests reuse this (and the
/// other helpers below) rather than duplicating the same unsafe-but-justified pattern a
/// second time.
struct UnsafeSendableBox<Wrapped>: @unchecked Sendable {
    let value: Wrapped
}

func crdpqCounterCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    _ = Unmanaged<CRDPQAtomicCounter>.fromOpaque(ctx).takeUnretainedValue().increment()
}

/// Builds a well-formed WindowCreate event. `generation` is intentionally left at 0 —
/// crdpq_post always overwrites it with the queue's own current generation (see crdpq.h);
/// setting it here would just be silently discarded, which is itself part of what
/// `generationSnapshotIsStampedByPost` asserts.
func makeWindowCreateEvent(windowId: UInt32, title: String = "") -> CrdpEvent {
    var ev = CrdpEvent()
    ev.type = CRDPQ_EVENT_WINDOW_CREATE
    ev.payload.windowOrder.windowId = windowId
    ev.payload.windowOrder.fieldFlags = 0
    ev.payload.windowOrder.offsetX = 0
    ev.payload.windowOrder.offsetY = 0
    ev.payload.windowOrder.width = 0
    ev.payload.windowOrder.height = 0
    ev.payload.windowOrder.style = 0
    ev.payload.windowOrder.styleEx = 0
    ev.payload.windowOrder.show = 0
    title.withCString { cstr in
        crdpq_text_set(&ev.payload.windowOrder.title, cstr, strlen(cstr))
    }
    return ev
}

/// Builds a SURFACE_MAPPED event. One event type carries BOTH GFX map PDUs (phase3 M1 U4):
/// `targetWidth`/`targetHeight` left at `nil` produces the PLAIN variant, whose documented
/// sentinel is `(0, 0)` — "no target hint accompanied this map" — and any non-nil pair
/// produces the SCALED variant. Written to mirror the two `crb_gfx_map_surface_to_*_window`
/// callbacks in CRSession.mm exactly: same field set, same deliberate absence of a
/// `target := mapped` fallback on the plain path.
func makeSurfaceMappedEvent(
    surfaceId: UInt32,
    windowId: UInt64,
    mappedWidth: UInt32,
    mappedHeight: UInt32,
    target: (width: UInt32, height: UInt32)? = nil
) -> CrdpEvent {
    var ev = CrdpEvent()
    ev.type = CRDPQ_EVENT_SURFACE_MAPPED
    ev.payload.surfaceMapped.surfaceId = surfaceId
    ev.payload.surfaceMapped.windowId = windowId
    ev.payload.surfaceMapped.mappedWidth = mappedWidth
    ev.payload.surfaceMapped.mappedHeight = mappedHeight
    if let target {
        ev.payload.surfaceMapped.targetWidth = target.width
        ev.payload.surfaceMapped.targetHeight = target.height
    }
    return ev
}

/// L3 (W3 review): `outPtr` is only valid for the synchronous, non-escaping duration of
/// `withUnsafeMutablePointer`'s closure. That's safe here ONLY because crdpq_drain's
/// contract (crdpq.h's threading contract comment) guarantees the visitor callback runs
/// synchronously, on the calling thread, and never escapes past the call that invoked it
/// — crdpq_drain itself returns before `withUnsafeMutablePointer` does. Do not copy this
/// "stash a live Swift pointer behind an opaque C context" pattern into any code path
/// where the C API might call back asynchronously or after this function has returned;
/// there, `outPtr` would already be dangling. (An explicit-lifetime `ContiguousArray` +
/// `withUnsafeMutableBufferPointer` rewrite was considered and is not required here — the
/// synchronous-callback contract already makes this correct — but keep that alternative in
/// mind if this pattern needs to survive a future crdpq_drain that isn't synchronous.)
func drainToArray(_ q: OpaquePointer!) -> [CrdpEvent] {
    var out: [CrdpEvent] = []
    withUnsafeMutablePointer(to: &out) { outPtr in
        _ = crdpq_drain(
            q,
            { ev, vctx in
                let outPtr = vctx!.assumingMemoryBound(to: [CrdpEvent].self)
                outPtr.pointee.append(ev!.pointee)
            },
            UnsafeMutableRawPointer(outPtr)
        )
    }
    return out
}

// MARK: - Control lane: single-threaded semantics

@Suite("CRDPQueue control lane (single-threaded)")
struct CRDPQueueControlSingleThreadedTests {
    @Test("FIFO order is preserved across a single drain")
    func orderPreserved() {
        let q = crdpq_control_create(nil, nil)
        defer { crdpq_control_destroy(q) }

        for i: UInt32 in 0..<1000 {
            var ev = makeWindowCreateEvent(windowId: i)
            #expect(crdpq_post(q, &ev))
        }

        let drained = drainToArray(q)
        #expect(drained.count == 1000)
        for (i, ev) in drained.enumerated() {
            #expect(ev.payload.windowOrder.windowId == UInt32(i))
        }
    }

    @Test("order is preserved across multiple post/drain cycles, growing the buffer along the way")
    func orderPreservedAcrossGrowth() {
        // Initial capacity is 256 (see crdpq_control.c) — post enough to force at least
        // two growth doublings (256 -> 512 -> 1024) within a single undrained batch.
        let q = crdpq_control_create(nil, nil)
        defer { crdpq_control_destroy(q) }

        for i: UInt32 in 0..<900 {
            var ev = makeWindowCreateEvent(windowId: i)
            #expect(crdpq_post(q, &ev))
        }
        let drained = drainToArray(q)
        #expect(drained.count == 900)
        #expect(drained.map(\.payload.windowOrder.windowId) == Array(0..<900))
        #expect(crdpq_high_water_mark(q) == 900)
    }

    @Test("drain is scheduled at most once per undrained batch")
    func drainScheduledOnce() {
        let counter = CRDPQAtomicCounter()
        let ctx = Unmanaged.passUnretained(counter).toOpaque()
        let q = crdpq_control_create(crdpqCounterCallback, ctx)
        defer { crdpq_control_destroy(q) }

        for i: UInt32 in 0..<50 {
            var ev = makeWindowCreateEvent(windowId: i)
            #expect(crdpq_post(q, &ev))
        }
        #expect(counter.current == 1, "schedule_drain should fire exactly once for a whole undrained batch")

        _ = drainToArray(q) // clears drainScheduled

        var ev = makeWindowCreateEvent(windowId: 999)
        #expect(crdpq_post(q, &ev))
        #expect(counter.current == 2, "a post after a drain should schedule again exactly once")
    }

    @Test("seal rejects all further posts, without enqueueing them")
    func sealRejectsPosts() {
        let q = crdpq_control_create(nil, nil)
        defer { crdpq_control_destroy(q) }

        var ev1 = makeWindowCreateEvent(windowId: 1)
        #expect(crdpq_post(q, &ev1))
        #expect(!crdpq_is_sealed(q))

        crdpq_seal(q)
        #expect(crdpq_is_sealed(q))

        var ev2 = makeWindowCreateEvent(windowId: 2)
        #expect(!crdpq_post(q, &ev2))

        let drained = drainToArray(q)
        #expect(drained.count == 1)
        #expect(drained[0].payload.windowOrder.windowId == 1)

        // Idempotent.
        crdpq_seal(q)
        #expect(crdpq_is_sealed(q))

        // Exactly one post was rejected above, and sealing twice is not itself a rejection.
        #expect(crdpq_seal_rejected_count(q) == 1)
        // ...and it landed in the seal counter rather than the overflow one: crdpq.h states
        // the two partition every rejected post, which is only true if neither absorbs the
        // other's cause.
        #expect(crdpq_dropped_count(q) == 0)

        // Width pin, symmetric with the outbound lane's own (see
        // `sealRejectedCountCountsExactlySealRejections` in the outbound suite below).
        // `sizeof` on the C struct cannot pin a member's width -- a narrower field can hide
        // inside the same padding -- so this pins what a caller actually receives: the
        // getter's return value, which must stay 64-bit. A `size_t`/`uint32_t` slip here
        // would silently change the ABI behind CRSession's `uint64_t` property reads.
        #expect(MemoryLayout.size(ofValue: crdpq_seal_rejected_count(q)) == 8)
    }

    @Test("crdpq_post stamps the queue's current generation into the event, ignoring whatever the caller set")
    func generationSnapshotIsStampedByPost() {
        let q = crdpq_control_create(nil, nil)
        defer { crdpq_control_destroy(q) }

        var ev0 = makeWindowCreateEvent(windowId: 1)
        ev0.generation = 999 // must be ignored/overwritten by crdpq_post
        #expect(crdpq_post(q, &ev0))

        let g1 = crdpq_generation_bump(q)
        #expect(g1 == 1)
        var ev1 = makeWindowCreateEvent(windowId: 2)
        #expect(crdpq_post(q, &ev1))

        let g2 = crdpq_generation_bump(q)
        #expect(g2 == 2)
        var ev2 = makeWindowCreateEvent(windowId: 3)
        #expect(crdpq_post(q, &ev2))

        #expect(crdpq_current_generation(q) == 2)

        let drained = drainToArray(q)
        #expect(drained.map(\.generation) == [0, 1, 2])
    }

    @Test("titles over 256 bytes are truncated at a UTF-8 boundary, never out of bounds")
    func titleTruncation() {
        // 300 ASCII bytes: unambiguous, no multi-byte sequence to worry about splitting.
        let longTitle = String(repeating: "x", count: 300)
        let ev = makeWindowCreateEvent(windowId: 1, title: longTitle)
        #expect(ev.payload.windowOrder.title.truncated)
        #expect(ev.payload.windowOrder.title.length == UInt16(CRDPQ_TEXT_BUF_SIZE - 1))
        let recovered = withUnsafeBytes(of: ev.payload.windowOrder.title.bytes) { raw -> String in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        #expect(recovered.utf8.count == Int(CRDPQ_TEXT_BUF_SIZE) - 1)

        // A short title must not be flagged truncated and must round-trip exactly.
        let shortEv = makeWindowCreateEvent(windowId: 2, title: "hello")
        #expect(!shortEv.payload.windowOrder.title.truncated)
        #expect(shortEv.payload.windowOrder.title.length == 5)

        // A title whose 256-byte cut point lands mid-UTF-8-sequence must back up to a
        // codepoint boundary rather than splitting a multi-byte character. Each "关" is
        // 3 UTF-8 bytes; 90 of them is 270 bytes, so the naive byte-255 cut point lands
        // inside the 86th character's 3-byte sequence.
        let cjkTitle = String(repeating: "关", count: 90)
        let cjkEv = makeWindowCreateEvent(windowId: 3, title: cjkTitle)
        #expect(cjkEv.payload.windowOrder.title.truncated)
        let cjkRecovered = withUnsafeBytes(of: cjkEv.payload.windowOrder.title.bytes) { raw -> String in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        // Must be valid UTF-8 (String(cString:) would produce replacement characters or
        // truncate garbage on an invalid split — asserting an exact multiple of 3 bytes
        // and a whole number of "关" characters proves the cut landed on a boundary).
        #expect(cjkRecovered.utf8.count % 3 == 0)
        #expect(cjkRecovered.allSatisfy { $0 == "关" })
        #expect(Int(cjkEv.payload.windowOrder.title.length) == cjkRecovered.utf8.count)
    }

    /// phase3 M1 F2/U4: the `target*` promotion's own round trip. `crdpq_post` deep-copies an
    /// event under lock and `crdpq_drain` hands a different copy back, so "the struct grew two
    /// fields" and "those two fields actually survive the lane" are separate claims — this
    /// asserts the second one, which is the only one a consumer can rely on.
    ///
    /// Every value below is distinct from every other, deliberately: a field-order slip
    /// (`target*` written where `mapped*` is read, or the pair swapped between themselves), a
    /// copy that shifted the payload, or an offset mistake cannot produce a passing result by
    /// symmetry the way it could with placeholder values like 0/1/1/0. The same reasoning the
    /// outbound lane's `notifyEventRoundTrip` already records.
    @Test("phase3 F2: a SCALED surface-map's targetWidth/Height survive post/drain intact")
    func surfaceMappedTargetRoundTrip() {
        let q = crdpq_control_create(nil, nil)
        defer { crdpq_control_destroy(q) }

        // Shaped like a real scaled map: a 64-aligned target alongside a smaller mapped
        // sub-rect (the only relationship observed live to date), so the test reads as the
        // thing it is measuring rather than as an arbitrary bit pattern.
        var scaled = makeSurfaceMappedEvent(
            surfaceId: 0x0000_002A, windowId: 0x0011_2233_4455_6677,
            mappedWidth: 1600, mappedHeight: 900, target: (width: 1664, height: 960))
        #expect(crdpq_post(q, &scaled))

        // The PLAIN variant through the SAME event type: its documented (0, 0) sentinel must
        // come back as (0, 0), never silently filled in with mapped* -- crdpq.h forbids this
        // layer applying upstream's `target := mapped` default, because that would erase the
        // one distinction the promotion exists to expose.
        var plain = makeSurfaceMappedEvent(
            surfaceId: 0x0000_002B, windowId: 0x7766_5544_3322_1100,
            mappedWidth: 1280, mappedHeight: 720)
        #expect(crdpq_post(q, &plain))

        // A saturated pair, covering the narrowing this struct's own _Static_assert cannot see:
        // sizeof would be unmoved by `target*` becoming uint16_t (the lost bytes absorbed by the
        // struct's 8-byte alignment padding). Note the mechanism honestly -- against a uint16_t
        // field this goes red at COMPILE time, not as a truncated runtime value: the helper's
        // `UInt32` assignment and the 0xFFFF_FFFF literal below both stop type-checking. The
        // width pins in the layout suite are the gate that would state the narrowing directly.
        var saturated = makeSurfaceMappedEvent(
            surfaceId: 0x0000_002C, windowId: 0xFFFF_FFFF_FFFF_FFFF,
            mappedWidth: 0xFFFF_FFFE, mappedHeight: 0xFFFF_FFFD,
            target: (width: 0xFFFF_FFFF, height: 0xFFFF_FFFC))
        #expect(crdpq_post(q, &saturated))

        let drained = drainToArray(q)
        #expect(drained.count == 3)
        guard drained.count == 3 else { return }

        #expect(drained[0].type == CRDPQ_EVENT_SURFACE_MAPPED)
        #expect(drained[0].payload.surfaceMapped.surfaceId == 0x0000_002A)
        #expect(drained[0].payload.surfaceMapped.windowId == 0x0011_2233_4455_6677)
        #expect(drained[0].payload.surfaceMapped.mappedWidth == 1600)
        #expect(drained[0].payload.surfaceMapped.mappedHeight == 900)
        #expect(drained[0].payload.surfaceMapped.targetWidth == 1664)
        #expect(drained[0].payload.surfaceMapped.targetHeight == 960)

        #expect(drained[1].type == CRDPQ_EVENT_SURFACE_MAPPED)
        #expect(drained[1].payload.surfaceMapped.surfaceId == 0x0000_002B)
        #expect(drained[1].payload.surfaceMapped.windowId == 0x7766_5544_3322_1100)
        #expect(drained[1].payload.surfaceMapped.mappedWidth == 1280)
        #expect(drained[1].payload.surfaceMapped.mappedHeight == 720)
        #expect(drained[1].payload.surfaceMapped.targetWidth == 0)
        #expect(drained[1].payload.surfaceMapped.targetHeight == 0)

        #expect(drained[2].type == CRDPQ_EVENT_SURFACE_MAPPED)
        #expect(drained[2].payload.surfaceMapped.surfaceId == 0x0000_002C)
        #expect(drained[2].payload.surfaceMapped.windowId == 0xFFFF_FFFF_FFFF_FFFF)
        #expect(drained[2].payload.surfaceMapped.mappedWidth == 0xFFFF_FFFE)
        #expect(drained[2].payload.surfaceMapped.mappedHeight == 0xFFFF_FFFD)
        #expect(drained[2].payload.surfaceMapped.targetWidth == 0xFFFF_FFFF)
        #expect(drained[2].payload.surfaceMapped.targetHeight == 0xFFFF_FFFC)
    }
}

// MARK: - Frame lane: single-threaded semantics

@Suite("CRDPQueue frame lane (single-threaded)")
struct CRDPQueueFramesSingleThreadedTests {
    @Test("last-writer-wins: a second publish before consume overwrites, doesn't queue")
    func lastWriterWins() {
        let f = crdpq_frames_create(nil, nil)
        defer { crdpq_frames_destroy(f) }

        crdpq_frame_publish(f, 7, 1)
        crdpq_frame_publish(f, 7, 2)
        crdpq_frame_publish(f, 7, 3)

        var visitCount = 0
        var lastGen: UInt32 = 0
        withUnsafeMutablePointer(to: &visitCount) { countPtr in
            _ = crdpq_frame_consume(
                f,
                { surfaceId, generation, vctx in
                    let p = vctx!.assumingMemoryBound(to: Int.self)
                    p.pointee += 1
                },
                UnsafeMutableRawPointer(countPtr)
            )
        }
        #expect(visitCount == 1, "three publishes to the same surface before any consume must yield exactly one visit")

        var found = false
        lastGen = crdpq_frame_peek(f, 7, &found)
        #expect(found)
        #expect(lastGen == 3)
    }

    @Test("consume clears dirty but keeps the last generation as the surface's current value")
    func consumeClearsDirtyNotValue() {
        let f = crdpq_frames_create(nil, nil)
        defer { crdpq_frames_destroy(f) }

        crdpq_frame_publish(f, 1, 10)
        _ = crdpq_frame_consume(f, nil, nil)

        var found = false
        let gen = crdpq_frame_peek(f, 1, &found)
        #expect(found)
        #expect(gen == 10)

        // Nothing dirty now — a second consume with no intervening publish visits nothing.
        var visits = 0
        withUnsafeMutablePointer(to: &visits) { p in
            _ = crdpq_frame_consume(
                f,
                { _, _, vctx in vctx!.assumingMemoryBound(to: Int.self).pointee += 1 },
                UnsafeMutableRawPointer(p)
            )
        }
        #expect(visits == 0)
    }

    @Test("many distinct surfaces grow the slot table correctly (capacity starts at 64)")
    func manySurfacesGrowTable() {
        let f = crdpq_frames_create(nil, nil)
        defer { crdpq_frames_destroy(f) }

        for surfaceId: UInt32 in 0..<500 {
            crdpq_frame_publish(f, surfaceId, surfaceId + 1)
        }
        for surfaceId: UInt32 in 0..<500 {
            var found = false
            let gen = crdpq_frame_peek(f, surfaceId, &found)
            #expect(found)
            #expect(gen == surfaceId + 1)
        }
    }
}

// MARK: - Outbound lane: single-threaded semantics

@Suite("CRDPQueue outbound lane (single-threaded)")
struct CRDPQueueOutboundSingleThreadedTests {
    private static func makeExecuteCommand(program: String) -> CrdpCommand {
        var cmd = CrdpCommand()
        cmd.type = CRDPQ_CMD_EXECUTE
        program.withCString { cstr in
            crdpq_text_set(&cmd.payload.execute.program, cstr, strlen(cstr))
        }
        return cmd
    }

    @Test("order preserved, seal rejects, matching the control lane's contract")
    func basicSemantics() {
        let q = crdpq_outbound_create(nil, nil)
        defer { crdpq_outbound_destroy(q) }

        for i in 0..<10 {
            var cmd = Self.makeExecuteCommand(program: "C:\\app\\\(i).exe")
            #expect(crdpq_outbound_post(q, &cmd))
        }

        var drained: [CrdpCommand] = []
        withUnsafeMutablePointer(to: &drained) { outPtr in
            _ = crdpq_outbound_drain(
                q,
                { cmd, vctx in
                    vctx!.assumingMemoryBound(to: [CrdpCommand].self).pointee.append(cmd!.pointee)
                },
                UnsafeMutableRawPointer(outPtr)
            )
        }
        #expect(drained.count == 10)

        crdpq_outbound_seal(q)
        var rejected = Self.makeExecuteCommand(program: "should not enqueue")
        #expect(!crdpq_outbound_post(q, &rejected))
    }

    /// adr/0014 §4: the outbound lane's FIRST payload round-trip test -- every outbound case
    /// above this one exercises ordering, sealing, wakeup coalescing and capacity, i.e. the
    /// queue's mechanics, and none of them ever looks at what a drained command actually
    /// CONTAINS. `CRDPQ_CMD_NOTIFY_EVENT` is where that gap stops being acceptable: it is the
    /// only outbound command whose payload is three raw wire scalars with no `crdpq_text_set`
    /// (or equivalent) sanity-checking them on the way in.
    ///
    /// This is the RUNTIME half of the `message` width pin; `reportSizes`'s
    /// `MemoryLayout<crdpq_cmd_notify_event_t>.size == 12` is the static half. The value
    /// choices are what make it a real check rather than a tautology:
    ///
    /// - `message = 0xFFFF_FFFF` is precisely the value that survives a `uint16_t` narrowing
    ///   as `0x0000_FFFF` (the predicted bug for this command -- its `crdpq_cmd_sys_command_t`
    ///   sibling genuinely IS UINT16 (`RAIL_SYSCOMMAND_ORDER.command` in
    ///   `include/freerdp/rail.h`), while `RAIL_NOTIFY_EVENT_ORDER.message` is UINT32 there).
    ///   A 16-bit `message` field would leave `crdpq_command_payload_t`'s own 260B size
    ///   untouched, so nothing else in this file would go red for it.
    /// - `windowId`/`notifyIconId` are asymmetric, byte-distinct patterns, so a field swap, a
    ///   byte-order mistake, or a memcpy that shifted the payload cannot produce a passing
    ///   result by symmetry -- each assertion below can only hold for its own field's bytes.
    @Test("adr/0014: a NOTIFY_EVENT command's three fields survive post/drain bit-exact")
    func notifyEventRoundTrip() {
        let q = crdpq_outbound_create(nil, nil)
        defer { crdpq_outbound_destroy(q) }

        var cmd = CrdpCommand()
        cmd.type = CRDPQ_CMD_NOTIFY_EVENT
        cmd.payload.notifyEvent.windowId = 0xAABB_CCDD
        cmd.payload.notifyEvent.notifyIconId = 0x1122_3344
        cmd.payload.notifyEvent.message = 0xFFFF_FFFF
        #expect(crdpq_outbound_post(q, &cmd))

        var drained: [CrdpCommand] = []
        let visited = withUnsafeMutablePointer(to: &drained) { outPtr in
            crdpq_outbound_drain(
                q,
                { cmd, vctx in
                    vctx!.assumingMemoryBound(to: [CrdpCommand].self).pointee.append(cmd!.pointee)
                },
                UnsafeMutableRawPointer(outPtr)
            )
        }
        #expect(visited == 1)
        #expect(drained.count == 1)
        guard let seen = drained.first else { return }
        #expect(seen.type == CRDPQ_CMD_NOTIFY_EVENT)
        #expect(seen.payload.notifyEvent.windowId == 0xAABB_CCDD)
        #expect(seen.payload.notifyEvent.notifyIconId == 0x1122_3344)
        #expect(seen.payload.notifyEvent.message == 0xFFFF_FFFF)
    }

    /// The other half of the seal contract (crdpq.h's `crdpq_outbound_seal`/
    /// `crdpq_outbound_is_sealed`; post side on `crdpq_outbound_post`), which `basicSemantics` above
    /// only pins from the post side (`crdpq_outbound_post` returning false). A rejected post
    /// must also leave NOTHING behind for a later drain to hand to `crb_outbound_visitor` --
    /// otherwise a command issued after `-shutdownAndWait` could still reach a RAIL context
    /// that teardown has already torn down. Cheap to state, and the tray-click lane
    /// (adr/0014) depends on it: a click landing during shutdown must be dropped, not queued.
    @Test("a post rejected by seal leaves nothing for a later drain")
    func sealedPostDrainsNothing() {
        let q = crdpq_outbound_create(nil, nil)
        defer { crdpq_outbound_destroy(q) }

        crdpq_outbound_seal(q)
        #expect(crdpq_outbound_is_sealed(q))

        var cmd = CrdpCommand()
        cmd.type = CRDPQ_CMD_NOTIFY_EVENT
        cmd.payload.notifyEvent.windowId = 7
        cmd.payload.notifyEvent.notifyIconId = 1
        cmd.payload.notifyEvent.message = 0x0000_0201
        #expect(!crdpq_outbound_post(q, &cmd))

        var drained: [CrdpCommand] = []
        let visited = withUnsafeMutablePointer(to: &drained) { outPtr in
            crdpq_outbound_drain(
                q,
                { cmd, vctx in
                    vctx!.assumingMemoryBound(to: [CrdpCommand].self).pointee.append(cmd!.pointee)
                },
                UnsafeMutableRawPointer(outPtr)
            )
        }
        #expect(visited == 0)
        #expect(drained.isEmpty)
        // A seal-rejected post is expected post-shutdown behavior, not an overflow --
        // crdpq.h excludes it from this counter deliberately, and CRSession's
        // `outboundPostDroppedCount` doc comment depends on that exclusion being real.
        #expect(crdpq_outbound_dropped_count(q) == 0)
        // The other half of that exclusion: excluded from the overflow counter, but NOT
        // invisible -- it is counted here instead. Asserting only the `== 0` above would pass
        // just as happily against the pre-counter behavior, where the rejected post was
        // counted nowhere at all.
        #expect(crdpq_outbound_seal_rejected_count(q) == 1)
    }

    /// The counter that closes the gap the line above used to leave: `crdpq_outbound_post`
    /// returns a bare `bool` and every CRSession outbound method is `void`, so before
    /// `crdpq_outbound_seal_rejected_count` existed a command refused by the seal left no
    /// trace in either outbound counter -- a send issued after `-shutdownAndWait` and a send
    /// that was never issued at all produced identical diagnostics.
    ///
    /// The counts are deliberately unequal (5 accepted, 3 rejected) so a counter wired to the
    /// wrong event -- total posts, successful posts, drains -- cannot pass by coincidence.
    @Test("seal-rejected posts are counted, and nothing else is")
    func sealRejectedCountCountsExactlySealRejections() {
        let q = crdpq_outbound_create(nil, nil)
        defer { crdpq_outbound_destroy(q) }

        let accepted = 5
        for i in 0..<accepted {
            var cmd = Self.makeExecuteCommand(program: "before-seal-\(i)")
            #expect(crdpq_outbound_post(q, &cmd))
        }
        #expect(crdpq_outbound_seal_rejected_count(q) == 0, "a successful post is not a rejection")

        // A drain is not a rejection either -- and it is the operation most likely to be
        // mistaken for one by an implementation that reset or recomputed the tally on swap.
        #expect(crdpq_outbound_drain(q, nil, nil) == accepted)
        #expect(crdpq_outbound_seal_rejected_count(q) == 0)

        crdpq_outbound_seal(q)
        let rejected = 3
        for i in 0..<rejected {
            var cmd = Self.makeExecuteCommand(program: "after-seal-\(i)")
            #expect(!crdpq_outbound_post(q, &cmd), "every post after the seal must be refused")
        }
        #expect(crdpq_outbound_seal_rejected_count(q) == UInt64(rejected))
        #expect(crdpq_outbound_dropped_count(q) == 0, "seal rejections must not leak into the overflow counter")

        // Monotonic across a later drain: the rejected posts enqueued nothing, and draining
        // an empty queue must not disturb the tally.
        #expect(crdpq_outbound_drain(q, nil, nil) == 0)
        #expect(crdpq_outbound_seal_rejected_count(q) == UInt64(rejected))

        // Width pin. `sizeof` on the C struct cannot pin a member's width (a narrower field
        // can hide inside the same padding), so this pins what a caller actually receives:
        // the getter's own return value, which must stay 64-bit -- a `size_t`/`uint32_t`
        // slip here would silently change the ABI CRSession's `uint64_t` property reads.
        #expect(MemoryLayout.size(ofValue: crdpq_outbound_seal_rejected_count(q)) == 8)
    }

    @Test("wakeup fires at most once per undrained batch")
    func wakeupCoalesced() {
        let counter = CRDPQAtomicCounter()
        let ctx = Unmanaged.passUnretained(counter).toOpaque()
        let q = crdpq_outbound_create(crdpqCounterCallback, ctx)
        defer { crdpq_outbound_destroy(q) }

        for i in 0..<20 {
            var cmd = Self.makeExecuteCommand(program: "x\(i)")
            #expect(crdpq_outbound_post(q, &cmd))
        }
        #expect(counter.current == 1)

        _ = crdpq_outbound_drain(q, nil, nil)

        var cmd = Self.makeExecuteCommand(program: "y")
        #expect(crdpq_outbound_post(q, &cmd))
        #expect(counter.current == 2)
    }
}

// MARK: - Multi-threaded stress

@Suite("CRDPQueue multi-threaded stress")
struct CRDPQueueStressTests {
    static let eventsPerProducer = 50_000

    /// Per-producer count of `crdpq_post` calls that returned false. Each slot is written
    /// once, by its own producer thread, just before that thread leaves the dispatch group;
    /// the test reads it only after `DispatchGroup.wait` has returned. The lock is there
    /// to make the class safely `Sendable`.
    final class RejectTally: @unchecked Sendable {
        private let lock = NSLock()
        private var counts = [Int](repeating: 0, count: 2)

        func record(producer: UInt32, rejected: Int) {
            lock.lock(); defer { lock.unlock() }
            counts[Int(producer)] = rejected
        }

        var perProducer: [Int] {
            lock.lock(); defer { lock.unlock() }
            return counts
        }
    }

    /// Starts two producers on global queues, each posting `eventsPerProducer` events and
    /// checking every `crdpq_post` result. Producer p encodes (p, sequence) into windowId:
    /// producer 0 uses [0, 50_000), producer 1 uses [1_000_000, 1_050_000), disjoint ranges
    /// so received events can be attributed back to their producer after interleaving.
    /// Each producer leaves `group` only after its last post, and records its rejections
    /// before leaving.
    static func startProducers(posting q: OpaquePointer, into group: DispatchGroup, tally: RejectTally) {
        let boxedQ = UnsafeSendableBox(value: q)
        for producer: UInt32 in 0..<2 {
            group.enter()
            DispatchQueue.global().async {
                var rejected = 0
                for i: UInt32 in 0..<UInt32(eventsPerProducer) {
                    var ev = makeWindowCreateEvent(windowId: producer * 1_000_000 + i)
                    if !crdpq_post(boxedQ.value, &ev) { rejected += 1 }
                }
                tally.record(producer: producer, rejected: rejected)
                group.leave()
            }
        }
    }

    /// The sequence numbers of `received` that belong to `producer`, in arrival order.
    static func ownSequence(of producer: UInt32, in received: [UInt32]) -> [UInt32] {
        let base = producer * 1_000_000
        return received.compactMap { id -> UInt32? in
            id >= base && id < base + UInt32(eventsPerProducer) ? id - base : nil
        }
    }

    @Test("2 concurrent producers, main-thread draining loop: no loss, per-producer FIFO order preserved")
    func controlLaneStress() throws {
        // The default ceiling (65536 events per back buffer) is below the 100_000 events
        // posted here: crdpq_post rejects and counts a post once the back buffer is at the
        // ceiling and full, and how full it gets depends on how often the draining loop
        // below runs between the producers' posts, which depends on machine load. With the
        // default ceiling "no event lost" is therefore not an invariant of the contract.
        // The ceiling here is the total number of events, so no post is rejected for being
        // at the ceiling whatever the interleaving: neither buffer can hold more than
        // 100_000 events. The only other rejection is a failed buffer growth under memory
        // pressure; crdpq_post then also returns false and counts it in
        // crdpq_dropped_count, so this test would fail on it, with the cause visible.
        let total = 2 * Self.eventsPerProducer
        let q = try #require(crdpq_control_create_with_max_capacity(nil, nil, total))
        defer { crdpq_control_destroy(q) }

        let group = DispatchGroup()
        let tally = RejectTally()
        Self.startProducers(posting: q, into: group, tally: tally)

        var received: [UInt32] = []
        received.reserveCapacity(total)
        while group.wait(timeout: .now()) == .timedOut {
            received.append(contentsOf: drainToArray(q).map(\.payload.windowOrder.windowId))
        }
        // Producers have finished, but there may be a final unflushed batch.
        received.append(contentsOf: drainToArray(q).map(\.payload.windowOrder.windowId))

        #expect(tally.perProducer == [0, 0], "no crdpq_post may be rejected below the ceiling")
        #expect(crdpq_dropped_count(q) == 0, "nothing may be counted as dropped below the ceiling")
        #expect(received.count == total, "no event may be lost or duplicated")

        for producer: UInt32 in 0..<2 {
            let ownSequence = Self.ownSequence(of: producer, in: received)
            #expect(ownSequence.count == Self.eventsPerProducer, "producer \(producer) lost events")
            #expect(ownSequence == Array(0..<UInt32(Self.eventsPerProducer)), "producer \(producer)'s own events must arrive in FIFO order relative to each other, even though interleaved with the other producer's events")
        }
    }

    @Test("2 concurrent producers past a ceiling, drained after both finish: accepted + rejected = posted, rejections counted, accepted events in per-producer order")
    func controlLaneCeilingUnderConcurrency() throws {
        // Nothing drains until both producers have finished, so the back buffer only fills:
        // it doubles from 256 up to the ceiling (the last doubling is clamped to the ceiling
        // when that is not a power of two) and then every further post is rejected. All posts
        // run under the queue's lock, so exactly `ceiling` are accepted and the rest rejected
        // whatever the interleaving of the producers. Two ceilings: the default one
        // (crdpq_control_create, 65536) and an explicit one that is not a power of two.
        let total = 2 * Self.eventsPerProducer
        for ceiling in [65_536, 80_000] {
            let q = try #require(ceiling == 65_536
                ? crdpq_control_create(nil, nil)
                : crdpq_control_create_with_max_capacity(nil, nil, ceiling))
            defer { crdpq_control_destroy(q) }

            let group = DispatchGroup()
            let tally = RejectTally()
            Self.startProducers(posting: q, into: group, tally: tally)
            group.wait()

            let received = drainToArray(q).map(\.payload.windowOrder.windowId)
            let rejected = tally.perProducer

            #expect(received.count == ceiling, "ceiling \(ceiling): the back buffer holds exactly the ceiling when nothing drains")
            #expect(rejected[0] + rejected[1] == total - ceiling, "ceiling \(ceiling): accepted + rejected must equal posted")
            #expect(crdpq_dropped_count(q) == total - ceiling, "ceiling \(ceiling): every rejection must be counted in crdpq_dropped_count")
            #expect(crdpq_seal_rejected_count(q) == 0, "ceiling \(ceiling): an overflow rejection must not leak into the seal counter")

            // Nothing drains while the buffer fills, so a producer's post is accepted only
            // before the buffer is full and every later one is rejected: what a producer got
            // accepted is a prefix of its own sequence, in order, with no gap or repeat.
            for producer: UInt32 in 0..<2 {
                let ownSequence = Self.ownSequence(of: producer, in: received)
                let acceptedCount = Self.eventsPerProducer - rejected[Int(producer)]
                #expect(ownSequence == Array(0..<UInt32(acceptedCount)), "ceiling \(ceiling): producer \(producer)'s accepted events must be its first \(acceptedCount), in order")
            }

            // The drain above swapped the back buffer: producers now write into the other
            // buffer, which has never held an event, while the one that was filled to the
            // ceiling became the front buffer. A post now therefore says nothing about
            // whether the drain reset the filled buffer. So: post once into the other
            // buffer and drain it (that swaps the back buffer back to the filled one), then
            // post once more, which lands in the buffer that was filled to the ceiling, and
            // drain again.
            var first = makeWindowCreateEvent(windowId: 2_000_000)
            #expect(crdpq_post(q, &first), "ceiling \(ceiling): a post after the drain must be accepted")
            let afterFirst = drainToArray(q).map(\.payload.windowOrder.windowId)
            #expect(afterFirst == [2_000_000], "ceiling \(ceiling): the drain after the first re-post must deliver exactly that event")

            var second = makeWindowCreateEvent(windowId: 2_000_001)
            #expect(crdpq_post(q, &second), "ceiling \(ceiling): a post into the buffer that was filled to the ceiling must be accepted once it has been drained")
            let afterSecond = drainToArray(q).map(\.payload.windowOrder.windowId)
            #expect(afterSecond == [2_000_001], "ceiling \(ceiling): the buffer that was filled to the ceiling must hold only the new event")
            #expect(crdpq_dropped_count(q) == total - ceiling, "ceiling \(ceiling): an accepted post must not bump the dropped count")
        }
    }

    @Test("2 concurrent producers publishing to a shared surfaceId set: frame lane settles to the true last writer")
    func frameLaneLastWriterWinsUnderConcurrency() {
        let f = crdpq_frames_create(nil, nil)
        defer { crdpq_frames_destroy(f) }

        let surfaceCount: UInt32 = 16
        let publishesPerProducer = 20_000
        let producerCount = 2
        // Shared and monotonic across both threads, so every publish carries a distinct
        // generation and a settled value can be attributed to exactly one publish.
        let generationSource = CRDPQAtomicCounter()
        // Generations 1...followUpReserve are kept for the follow-up publish below, so the
        // producers start above them: every producer generation is > followUpReserve.
        let followUpReserve: UInt32 = 1_000
        for _ in 0..<followUpReserve { _ = generationSource.increment() }
        let log = CRDPQLastPublishLog()
        let boxedF = UnsafeSendableBox(value: f)

        let group = DispatchGroup()
        for producer in 0..<producerCount {
            group.enter()
            DispatchQueue.global().async {
                var lastPublished: [UInt32: UInt32] = [:]
                var rejected = 0
                for i in 0..<publishesPerProducer {
                    let surfaceId = UInt32(i) % surfaceCount
                    let generation = generationSource.increment()
                    if !crdpq_frame_publish(boxedF.value, surfaceId, generation) {
                        rejected += 1
                    }
                    // Recorded after the publish returns, on the publishing thread: within
                    // one producer, publishes are sequential, so this is exactly the
                    // generation of this producer's last publish to surfaceId.
                    lastPublished[surfaceId] = generation
                }
                log.store(producer: producer, lastPublished: lastPublished, rejected: rejected)
                group.leave()
            }
        }
        group.wait()

        for producer in 0..<producerCount {
            #expect(log.rejected(producer: producer) == 0, "producer \(producer): the frame lane rejected publishes")
        }

        // Once both producers are done, the slot's final write is the last publish to it
        // by one of them, i.e. one producer's last publish to that surfaceId. Which one
        // depends on the interleaving, so this check accepts either. It catches a value
        // nobody published, a value from another surfaceId's slot, and an intermediate
        // (overwritten) generation of either producer. It does NOT catch one producer's
        // writes being dropped as a whole: the other producer's last publish is then
        // still in the set. The follow-up publish below covers that.
        for surfaceId in 0..<surfaceCount {
            var candidates: [UInt32] = []
            for producer in 0..<producerCount {
                guard let last = log.lastPublished(producer: producer)?[surfaceId] else {
                    Issue.record("surface \(surfaceId): producer \(producer) recorded no publish")
                    continue
                }
                candidates.append(last)
            }
            var found = false
            let actual = crdpq_frame_peek(f, surfaceId, &found)
            #expect(found)
            #expect(candidates.contains(actual), "surface \(surfaceId): expected one producer's last publish (one of \(candidates)) to win, got \(actual)")
        }

        // Follow-up writer: after group.wait() both producers have returned from every
        // publish, so this thread is the only writer left and its publish is the last one
        // for every surfaceId; the slot must hold exactly it. Its generation is
        // surfaceId + 1: distinct per surfaceId, and lower than every producer generation
        // (those are all > followUpReserve). Two things fail here:
        // - a frame lane that drops another thread's publish to a slot that is still dirty
        //   from the producers (this runs before consume), e.g. a whole producer's writes;
        // - a frame lane that overwrites only when the new generation is higher, since the
        //   contract is that the last publish overwrites unconditionally.
        var followUp: [UInt32: UInt32] = [:]
        for surfaceId in 0..<surfaceCount {
            let generation = surfaceId + 1
            followUp[surfaceId] = generation
            #expect(crdpq_frame_publish(f, surfaceId, generation), "surface \(surfaceId): follow-up publish rejected")
            var found = false
            let actual = crdpq_frame_peek(f, surfaceId, &found)
            #expect(found)
            #expect(actual == generation, "surface \(surfaceId): follow-up publish (\(generation)) did not take, got \(actual)")
        }

        // consume clears only the dirty flags; the settled value must survive it.
        _ = crdpq_frame_consume(f, nil, nil)
        for surfaceId in 0..<surfaceCount {
            var found = false
            let actual = crdpq_frame_peek(f, surfaceId, &found)
            #expect(found)
            #expect(actual == followUp[surfaceId], "surface \(surfaceId): value changed by consume, expected \(followUp[surfaceId] ?? 0), got \(actual)")
        }
    }
}

// MARK: - POD layout

@Suite("CRDPQueue POD layout")
struct CRDPQueueLayoutTests {
    /// Pinned to the real, measured layout on arm64/Xcode 27 (captured once via a
    /// temporary print in this test, then hard-coded here — see the W3 report for the
    /// full breakdown). A future field addition is expected to move these numbers; a
    /// surprise jump (e.g. accidental struct padding doubling the union, or a stray
    /// pointer-sized field sneaking non-POD-ness in) is exactly what this test exists to
    /// catch, since nothing else in this suite would notice a layout regression.
    ///
    /// adr/0008 §4/§5 grew the union: `crdpq_window_order_t` gained
    /// `numVisibilityRects`/`visibilityRectsTruncated`/`visibilityRects[32]` (300B -> 564B,
    /// still the union's largest member -- adr/0008 §4's deliberate "take 96, not 255" bound
    /// on `crdpq_monitored_desktop_t.windowIds` exists specifically to keep it that way);
    /// `crdpq_monitored_desktop_t` gained `windowIdsTruncated`/`windowIds[96]` (12B -> 400B).
    /// The three new event structs (`crdpq_local_move_size_t`=16B,
    /// `crdpq_min_max_info_t`=36B, `crdpq_zorder_sync_t`=4B) are all far smaller than
    /// `crdpq_window_order_t` and don't move the union's own size. adr/0010 §1 grew it
    /// again: `crdpq_window_order_t` gained `visibleOffsetX/Y` (564B -> 572B). W3 route B step 1
    /// grew it once more: `clientOffsetX/Y` + `windowClientDeltaX/Y`, four INT32 appended at the
    /// tail (572B -> 588B). Every number below was re-measured with clang/arm64 after adding each
    /// ADR's fields (matching crdpq.h's own `_Static_assert`s), not estimated from either ADR's
    /// own illustrative table.
    ///
    /// phase3 M1 F2 grew `crdpq_surface_mapped_t` (24B -> 32B) and left the union and
    /// `CrdpEvent` at 576B/584B. That last clause is the part worth being explicit about: it
    /// is a MEASUREMENT, not the deduction it resembles. "The largest member didn't move, so
    /// the union didn't move" is sound reasoning that is nevertheless wrong the moment a
    /// growth changes the union's *alignment* rather than its maximum member size -- and
    /// `crdpq_surface_mapped_t` is precisely the member that sets this union's 8B alignment
    /// today. So the growth was re-run through both halves of adr/0008 §5's discipline rather
    /// than argued about.
    @Test("CrdpEvent and CrdpCommand match their measured, known-good sizes")
    func reportSizes() {
        #expect(MemoryLayout<crdpq_text_t>.size == 260)
        #expect(MemoryLayout<crdpq_rect_t>.size == 8)
        #expect(MemoryLayout<crdpq_window_order_t>.size == 588)
        #expect(MemoryLayout<crdpq_monitored_desktop_t>.size == 400)
        #expect(MemoryLayout<crdpq_local_move_size_t>.size == 16)
        #expect(MemoryLayout<crdpq_min_max_info_t>.size == 36)
        #expect(MemoryLayout<crdpq_zorder_sync_t>.size == 4)
        // phase3 M1 F2 grew crdpq_surface_mapped_t with targetWidth/targetHeight: 24B -> 32B,
        // re-MEASURED at both steps (clang's own diagnostic reported "expression evaluates to
        // '32 == 24'" against the deliberately-stale assert, then a runtime offsetof probe
        // confirmed the field-by-field layout the offset pins below now hold permanently).
        //
        // THREE INDEPENDENT PIN KINDS, because each is blind to what the next one catches --
        // every claim here was measured by mutating the C header and re-running this test, not
        // reasoned about (r1 review I-1: an earlier version of this block claimed coverage it
        // did not have, which is exactly the failure adr/0008 §5 exists to prevent):
        //   - size/alignment: catches whole-struct growth. Blind to every mutation below --
        //     all three leave sizeof at exactly 32.
        //   - width (`size(ofValue:)`): catches a member changing type. Narrowing target* to
        //     uint16_t hides the 4 lost bytes in the struct's 8B tail padding, and widening
        //     surfaceId to uint64_t fits in the padding that already followed it, so sizeof moves for neither.
        //     `surfaceId` is pinned too and is NOT hypothetical: it is uint32_t here while the wire field is
        //     UINT16 (`RDPGFX_MAP_SURFACE_TO_WINDOW_PDU.surfaceId` in `include/freerdp/channels/rdpgfx.h`), so
        //     a future "make the type honest" edit is a live possibility.
        //   - offset (`offset(of:)`): catches REORDERING, which nothing else here can see --
        //     permuting same-width members changes neither the struct's size nor any member's
        //     width. This is what promotes the one-shot runtime offsetof probe from the F2
        //     report into a standing gate, per adr/0008 §5's "let the compiler find it, not
        //     convention" posture.
        // Same three-kind reasoning crdpq_cmd_notify_event_t records on the outbound side; the
        // union-level expectations further below cannot substitute for any of them, since at
        // 32B this member is nowhere near crdpq_window_order_t's 588B.
        #expect(MemoryLayout<crdpq_surface_mapped_t>.size == 32)
        #expect(MemoryLayout<crdpq_surface_mapped_t>.alignment == 8)
        let surfaceMappedProbe = crdpq_surface_mapped_t()
        #expect(MemoryLayout.size(ofValue: surfaceMappedProbe.surfaceId) == 4)
        #expect(MemoryLayout.size(ofValue: surfaceMappedProbe.windowId) == 8)
        #expect(MemoryLayout.size(ofValue: surfaceMappedProbe.mappedWidth) == 4)
        #expect(MemoryLayout.size(ofValue: surfaceMappedProbe.mappedHeight) == 4)
        #expect(MemoryLayout.size(ofValue: surfaceMappedProbe.targetWidth) == 4)
        #expect(MemoryLayout.size(ofValue: surfaceMappedProbe.targetHeight) == 4)
        #expect(MemoryLayout<crdpq_surface_mapped_t>.offset(of: \.surfaceId) == 0)
        #expect(MemoryLayout<crdpq_surface_mapped_t>.offset(of: \.windowId) == 8)
        #expect(MemoryLayout<crdpq_surface_mapped_t>.offset(of: \.mappedWidth) == 16)
        #expect(MemoryLayout<crdpq_surface_mapped_t>.offset(of: \.mappedHeight) == 20)
        #expect(MemoryLayout<crdpq_surface_mapped_t>.offset(of: \.targetWidth) == 24)
        #expect(MemoryLayout<crdpq_surface_mapped_t>.offset(of: \.targetHeight) == 28)
        // crdpq_window_order_t (588B since W3 route B step 1) is still this union's largest
        // member; crdpq_event_payload_t's OWN alignment is 8 (crdpq_surface_mapped_t's uint64_t
        // windowId sets that, not crdpq_window_order_t), so the union's size pads up from
        // 588 to the next multiple of 8 = 592B. CrdpEvent adds a 4B type tag + 4B
        // generation on top = 600B total (already 8-aligned, no further padding). Re-MEASURED
        // after the four INT32s landed, per adr/0008 §5 -- the arithmetic above is the
        // explanation of the measurement, not its source (M1 F2's own note on why "the largest
        // member didn't move" is unsound reasoning applies in the other direction too).
        #expect(MemoryLayout<crdpq_event_payload_t>.size == 592)
        #expect(MemoryLayout<CrdpEvent>.size == 600)
        #expect(MemoryLayout<CrdpEvent>.alignment == 8)

        // crdpq_cmd_execute_t (crdpq_text_t alone, 260B) is the largest CrdpCommand union
        // member; CrdpCommand adds a 4B type tag = 264B total. Unaffected by adr/0008 --
        // the outbound lane (crdpq_outbound_t) is explicitly out of this ADR's scope (§6).
        #expect(MemoryLayout<crdpq_command_payload_t>.size == 260)
        #expect(MemoryLayout<CrdpCommand>.size == 264)
        // adr/0014 §4: three UINT32s = 12B. Pinned separately because the two union-level
        // expectations above CANNOT see this member at all -- it is nowhere near the 260B
        // `crdpq_cmd_execute_t` maximum. The size pin alone is NOT enough to catch the predicted
        // bug for this command -- narrowing `message` to `uint16_t` (plausible, since its
        // `crdpq_cmd_sys_command_t` sibling really is UINT16 (`RAIL_SYSCOMMAND_ORDER.command` in
        // `include/freerdp/rail.h`) while `RAIL_NOTIFY_EVENT_ORDER.message` is UINT32 there)
        // leaves sizeof at 12 too, the two lost bytes absorbed by tail padding to the struct's 4B
        // alignment. The member-width expectation below is the one that goes red on a narrowing:
        // Swift imports a narrowed field as UInt16, and size(ofValue:) reports 2, not 4.
        #expect(MemoryLayout<crdpq_cmd_notify_event_t>.size == 12)
        let notifyEventProbe = crdpq_cmd_notify_event_t()
        #expect(MemoryLayout.size(ofValue: notifyEventProbe.message) == 4)
        #expect(MemoryLayout.size(ofValue: notifyEventProbe.windowId) == 4)
        #expect(MemoryLayout.size(ofValue: notifyEventProbe.notifyIconId) == 4)
    }
}
