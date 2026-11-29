import AppKit
import Foundation
import MacdowsCore
import Testing

// adr/0026 lane L4: the App side of the clipboard, driven offline. `ClipboardSync` runs on a fake
// session port (the three senders, take / discard and `teardownInitiated`, recorded) over a named
// private pasteboard of each test's own, with the observation timer and the App's active state in
// the test's hands. One suite drives the real (unconnected) `CRSession`. No host, no App.

// MARK: - Doubles

/// A stand-in for one `CRClipboardEvent`: the port's calls name it.
private final class FakeEventToken: NSObject {}

/// The session port, recorded. Mimics the bridge's settle rule: `deliver` calls the handler and
/// then, like the drain, counts a RemoteData event whose entry was neither taken nor discarded
/// INSIDE that call as unconsumed.
@MainActor
private final class FakePort: ClipboardSessionPort {
    var teardownInitiated = false
    var announced: [UInt32] = []
    var requested: [UInt32] = []
    var responses: [(event: ObjectIdentifier, bytes: Data?)] = []
    var taken: [ObjectIdentifier] = []
    var discarded: [ObjectIdentifier] = []
    /// What a take hands over, per event; a take of an event without bytes fails.
    var storedBytes: [ObjectIdentifier: [UInt8]] = [:]
    var unconsumed = 0
    var bridgeCounters: [Int: UInt64] = [:]

    func announce(formatId: UInt32) -> Bool { announced.append(formatId); return true }
    func request(formatId: UInt32) -> Bool { requested.append(formatId); return true }
    func respond(to event: AnyObject, bytes: Data?) -> Bool {
        responses.append((ObjectIdentifier(event), bytes))
        return true
    }
    func takeRemoteData(of event: AnyObject) -> [UInt8]? {
        let id = ObjectIdentifier(event)
        taken.append(id)
        return storedBytes.removeValue(forKey: id)
    }
    func discardRemoteData(of event: AnyObject) {
        let id = ObjectIdentifier(event)
        discarded.append(id)
        storedBytes.removeValue(forKey: id)
    }
    func bridgeCounter(_ raw: Int) -> UInt64 { bridgeCounters[raw] ?? 0 }

    var commandCount: Int { announced.count + requested.count + responses.count }

    /// The drain's view of one event: the handler, then the settle check.
    func deliver(_ event: ClipboardSyncEvent, to sync: ClipboardSync) {
        sync.handle(event)
        if event.kind == .remoteData && event.status == .ok {
            let id = ObjectIdentifier(event.source)
            if !taken.contains(id) && !discarded.contains(id) {
                unconsumed += 1
                storedBytes.removeValue(forKey: id)
            }
        }
    }
}

/// The real pasteboard adapter over a named private pasteboard, with every read counted.
@MainActor
private final class CountingPasteboard: ClipboardPasteboard {
    let system: SystemClipboardPasteboard
    var typeReads = 0
    var textReads = 0
    var writes = 0
    var preparedOptions: [NSPasteboard.ContentsOptions] = []

    init(name: String) {
        // The test keeps the pasteboard it created; the adapter's own reference is private.
        let named = NSPasteboard(name: NSPasteboard.Name(name))
        pasteboard = named
        system = SystemClipboardPasteboard(named)
        named.clearContents()
        // Gate r1 m-2: weak, with a recorded issue, so a deferred mutant fails cleanly instead of crashing.
        system.preparedOptionsObserver = { [weak self] options in
            guard let self else { Issue.record("the pasteboard double is gone"); return }
            self.preparedOptions.append(options)
        }
    }

    let pasteboard: NSPasteboard
    var changeCount: Int { system.changeCount }
    func typeIdentifiers() -> [String] { typeReads += 1; return system.typeIdentifiers() }
    func readPlainText() -> String? { textReads += 1; return system.readPlainText() }
    /// Gate r1 m-1: a write that fails the way `writeObjects` can -- after the clear.
    var failWrites = false

    func writeRemoteText(_ text: String, sensitive: Bool, markerType: String) -> Int? {
        writes += 1
        if failWrites {
            pasteboard.prepareForNewContents(with: [])
            return nil
        }
        return system.writeRemoteText(text, sensitive: sensitive, markerType: markerType)
    }

    /// A Mac copy: plain text (and any extra types), outside the clipboard code.
    func copyOnMac(_ text: String, extraTypes: [String] = []) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        for type in extraTypes { pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType(type)) }
    }

    var types: [String] { (pasteboard.types ?? []).map(\.rawValue) }
    var text: String? { pasteboard.string(forType: .string) }

    func release() { pasteboard.releaseGlobally() }
}

@MainActor
private final class ManualTimer: ClipboardPollTimer {
    let fire: @MainActor () -> Bool
    var invalidated = false
    init(_ fire: @escaping @MainActor () -> Bool) { self.fire = fire }
    func invalidate() { invalidated = true }
}

/// One `ClipboardSync` with its doubles.
@MainActor
private final class Rig {
    let port = FakePort()
    let pasteboard: CountingPasteboard
    let center = NotificationCenter()
    var active = true
    var clock = ContinuousClock.now
    var timers: [ManualTimer] = []
    var intervals: [TimeInterval] = []
    var logs: [String] = []
    var sync: ClipboardSync!

    init(mode: ClipboardMode = .bidirectional) {
        pasteboard = CountingPasteboard(name: "macdows.tests.clipboard.\(UUID().uuidString)")
        sync = ClipboardSync(mode: mode, port: port, pasteboard: pasteboard,
                             // Gate r1 m-2: weak captures with a recorded issue as the fallback.
                             isAppActive: { [weak self] in
                                 guard let self else { Issue.record("the rig is gone"); return false }
                                 return self.active
                             },
                             notificationCenter: center,
                             now: { [weak self] in
                                 guard let self else { Issue.record("the rig is gone"); return ContinuousClock.now }
                                 return self.clock
                             },
                             scheduleTimer: { [weak self] interval, fire in
                                 let timer = ManualTimer(fire)
                                 guard let self else { Issue.record("the rig is gone"); return timer }
                                 self.timers.append(timer)
                                 self.intervals.append(interval)
                                 return timer
                             },
                             log: { [weak self] line in
                                 guard let self else { Issue.record("the rig is gone"); return }
                                 self.logs.append(line)
                             })
    }

    var liveTimer: ManualTimer? { timers.last.flatMap { $0.invalidated ? nil : $0 } }

    /// One timer firing, as the run loop would.
    func poll() {
        if let timer = liveTimer { _ = timer.fire() }
    }

    func deliver(_ event: ClipboardSyncEvent) { port.deliver(event, to: sync) }

    @discardableResult
    func event(_ kind: ClipboardSyncEvent.Kind, flags: UInt32 = 0, formatId: UInt32 = 0, byteCount: UInt32 = 0,
               status: ClipboardSyncEvent.Status = .ok, bytes: [UInt8]? = nil) -> ClipboardSyncEvent {
        let token = FakeEventToken()
        if let bytes { port.storedBytes[ObjectIdentifier(token)] = bytes }
        let event = ClipboardSyncEvent(kind: kind, flags: flags, formatId: formatId,
                                       byteCount: byteCount, status: status, source: token)
        deliver(event)
        return event
    }

    /// Ready, then a Windows list offering text (flags), so a request is in flight.
    func readyAndOffer(flags: UInt32 = ClipboardRemoteFormats.offersUnicodeTextFlag) {
        event(.ready)
        event(.remoteFormats, flags: flags)
    }

    /// A Windows answer with `text` (UTF-16LE + NUL).
    @discardableResult
    func answer(_ text: String) -> ClipboardSyncEvent {
        let bytes = ClipboardTextCodec.encodeUnicodeText(text).bytes
        return event(.remoteData, byteCount: UInt32(bytes.count), status: .ok, bytes: bytes)
    }

    func release() { pasteboard.release() }
}

private let unicodeFlag = ClipboardRemoteFormats.offersUnicodeTextFlag
private let excludedFlags = ClipboardRemoteFormats.offersUnicodeTextFlag | ClipboardRemoteFormats.remoteExcludedFlag
private let markerType = PasteboardOwnership.defaultMarkerType
private let concealedType = "org.nspasteboard.ConcealedType"

// MARK: - The handler

@MainActor
@Suite("adr/0026 L4 — ClipboardSync: each event is settled in the call that received it", .serialized)
struct ClipboardSyncHandlerTests {
    /// B-2: a RemoteData the session expects is taken in its own call, and written.
    @Test("B-2: an expected RemoteData is taken inside its own handler call, once; the drain finds it settled")
    func expectedRemoteDataIsTaken() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer()
        #expect(rig.port.requested == [13], "the offer was requested")
        #expect(rig.sync.session.expectsRemoteData)
        let event = rig.answer("fixture one")
        #expect(rig.port.taken == [ObjectIdentifier(event.source)], "taken once, by the handler")
        #expect(rig.port.discarded.isEmpty)
        #expect(rig.port.unconsumed == 0, "nothing left for the drain")
        #expect(rig.pasteboard.text == "fixture one")
    }

    /// B-2: a RemoteData nobody asked for is discarded, never taken.
    @Test("B-2: a RemoteData the session does not expect is discarded in its own call, never taken")
    func unexpectedRemoteDataIsDiscarded() {
        let rig = Rig()
        defer { rig.release() }
        rig.event(.ready)
        #expect(!rig.sync.session.expectsRemoteData)
        let before = rig.pasteboard.changeCount
        let event = rig.answer("fixture two")
        #expect(rig.port.taken.isEmpty)
        #expect(rig.port.discarded == [ObjectIdentifier(event.source)])
        #expect(rig.port.unconsumed == 0)
        #expect(rig.pasteboard.changeCount == before, "nothing written")
    }

    /// B-2: two events of one drain, each settled in its own call.
    @Test("B-2: formats then data in one drain, and two data events in a row: each settled in its own call")
    func consecutiveEventsSettleOneByOne() {
        let rig = Rig()
        defer { rig.release() }
        rig.event(.ready)
        rig.event(.remoteFormats, flags: unicodeFlag)
        let first = rig.answer("fixture three")
        #expect(rig.port.taken == [ObjectIdentifier(first.source)])
        // A second answer with nothing in flight: discarded in its own call, written nowhere.
        let count = rig.pasteboard.changeCount
        let second = rig.answer("fixture four")
        #expect(rig.port.discarded == [ObjectIdentifier(second.source)])
        #expect(rig.port.unconsumed == 0)
        #expect(rig.pasteboard.changeCount == count)
        #expect(rig.pasteboard.text == "fixture three")
    }

    /// B-2: a take that fails is not retried and the answer is dropped.
    @Test("B-2: a failed take is answered as bytes-unavailable: no write, no second take")
    func failedTakeDrops() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer()
        let before = rig.pasteboard.changeCount
        let event = rig.event(.remoteData, byteCount: 12, status: .ok, bytes: nil)
        #expect(rig.port.taken == [ObjectIdentifier(event.source)])
        #expect(rig.port.discarded == [ObjectIdentifier(event.source)], "settled again, a no-op on the bridge")
        #expect(rig.pasteboard.changeCount == before)
        #expect(rig.sync.session.counters.count(ClipboardInboundDropReason.bytesUnavailable) == 1)
    }

    /// B-3 / R-1: the teardown gate.
    @Test("B-3: while teardownInitiated, RemoteData is discarded and the other three events do nothing at all")
    func teardownGate() {
        let rig = Rig()
        defer { rig.release() }
        rig.pasteboard.copyOnMac("fixture mac text")
        rig.port.teardownInitiated = true
        let before = rig.pasteboard.changeCount
        let reads = (rig.pasteboard.typeReads, rig.pasteboard.textReads)
        rig.event(.ready)
        rig.event(.remoteFormats, flags: excludedFlags)
        let data = rig.answer("fixture teardown")
        rig.event(.dataRequest, formatId: 13)
        #expect(rig.port.discarded == [ObjectIdentifier(data.source)], "the RemoteData, discarded in its call")
        #expect(rig.port.taken.isEmpty)
        #expect(rig.port.unconsumed == 0)
        #expect(rig.port.commandCount == 0, "no announce, request or answer")
        #expect(rig.pasteboard.changeCount == before)
        #expect(rig.pasteboard.typeReads == reads.0 && rig.pasteboard.textReads == reads.1, "the pasteboard was not read")
        #expect(rig.pasteboard.writes == 0)
        #expect(!rig.sync.session.isReady, "the state machine was not told")
        #expect(rig.sync.session == ClipboardSession(policy: ClipboardPolicy(mode: .bidirectional)))
        #expect(rig.timers.isEmpty, "no observation started")
        // The activation check is gated too.
        rig.sync.applicationBecameActive()
        #expect(rig.port.commandCount == 0 && rig.pasteboard.typeReads == reads.0)
    }

    /// B-6: `.noAnswer` posts nothing.
    @Test("B-6: Mac -> Windows not allowed: the data request gets no answer at all, and nothing is read")
    func noAnswerPostsNothing() {
        let rig = Rig(mode: .remoteToLocalOnly)
        defer { rig.release() }
        rig.pasteboard.copyOnMac("fixture text")
        rig.event(.ready)
        rig.event(.dataRequest, formatId: 13)
        #expect(rig.port.responses.isEmpty, "the channel has answered; a second answer aborts the process")
        #expect(rig.pasteboard.textReads == 0)
        #expect(rig.sync.session.counters.count(ClipboardNoAnswerReason.directionNotAllowed) == 1)
    }

    /// B-6: refused requests read no content.
    @Test("B-6: inactive, a format other than 13, a sensitive marker: a failure answer, and the content is never read")
    func refusedRequestsReadNoContent() {
        let rig = Rig()
        defer { rig.release() }
        rig.pasteboard.copyOnMac("fixture secret")
        rig.event(.ready)
        let typeReadsAfterReady = rig.pasteboard.typeReads
        rig.active = false
        let inactive = rig.event(.dataRequest, formatId: 13)
        rig.active = true
        let otherFormat = rig.event(.dataRequest, formatId: 1)
        #expect(rig.pasteboard.typeReads == typeReadsAfterReady, "rules 1 and 2 read nothing")
        rig.pasteboard.copyOnMac("fixture secret", extraTypes: [concealedType])
        let sensitive = rig.event(.dataRequest, formatId: 13)
        #expect(rig.pasteboard.textReads == 0, "no refused request read the content")
        #expect(rig.port.responses.map(\.event) == [inactive, otherFormat, sensitive].map { ObjectIdentifier($0.source) })
        #expect(rig.port.responses.allSatisfy { $0.bytes == nil }, "all three are failure answers")
    }

    /// B-6: the limit, from the constant.
    @Test("B-6: exactly at the Mac -> Windows limit is answered with the bytes; one code unit over is a failure")
    func limitEdges() {
        let rig = Rig()
        defer { rig.release() }
        let limit = ClipboardLimits.defaultMaxBytes
        // UTF-16LE: two bytes a unit plus the two of the NUL.
        let atLimit = String(repeating: "a", count: limit / 2 - 1)
        rig.pasteboard.copyOnMac(atLimit)
        rig.event(.ready)
        rig.event(.dataRequest, formatId: 13)
        rig.pasteboard.copyOnMac(atLimit + "a")
        rig.event(.dataRequest, formatId: 13)
        #expect(rig.port.responses.count == 2)
        #expect(rig.port.responses.first?.bytes?.count == limit)
        #expect(rig.port.responses.last.map { $0.bytes == nil } == true)
        #expect(rig.sync.session.counters.count(ClipboardRespondFailureReason.tooLarge) == 1)
    }

    @Test("B-6: an active request for text is answered with the S7 encoding")
    func activeRequestAnswered() {
        let rig = Rig()
        defer { rig.release() }
        rig.pasteboard.copyOnMac("fixture reply")
        rig.event(.ready)
        rig.event(.dataRequest, formatId: 13)
        #expect(rig.port.responses.first?.bytes == Data(ClipboardTextCodec.encodeUnicodeText("fixture reply").bytes))
        #expect(rig.pasteboard.textReads == 1)
    }
}

// MARK: - Windows -> Mac writes

@MainActor
@Suite("adr/0026 L4 — ClipboardSync: what is written to the Mac pasteboard, and what is not", .serialized)
struct ClipboardSyncWriteTests {
    @Test("B-7: ordinary remote text: text and the marker, prepared without current-host-only, no concealed type")
    func ordinaryWrite() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer(flags: unicodeFlag)
        rig.answer("fixture ordinary")
        #expect(rig.pasteboard.text == "fixture ordinary")
        #expect(rig.pasteboard.types.contains(markerType))
        #expect(!rig.pasteboard.types.contains(concealedType))
        #expect(rig.pasteboard.preparedOptions == [[]], "P-13 (a): not current-host-only")
    }

    @Test("B-7: text from a list marked excluded: concealed type too, and current-host-only")
    func sensitiveWrite() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer(flags: excludedFlags)
        rig.answer("fixture sensitive")
        #expect(rig.pasteboard.text == "fixture sensitive")
        #expect(rig.pasteboard.types.contains(markerType))
        #expect(rig.pasteboard.types.contains(concealedType))
        #expect(rig.pasteboard.preparedOptions == [.currentHostOnly])
        #expect(PasteboardTypes.sensitive.contains(SystemClipboardPasteboard.concealedType.rawValue))
    }

    @Test("FR-1: after a sensitive write the type list holds the text, the marker and the concealed type together")
    func sensitiveTypesTogether() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer(flags: excludedFlags)
        rig.answer("fixture together")
        let types = Set(rig.pasteboard.types)
        #expect(types.isSuperset(of: [NSPasteboard.PasteboardType.string.rawValue, markerType, concealedType]), "\(types.count) types")
        #expect(rig.pasteboard.pasteboard.pasteboardItems?.count == 1, "one item")
    }

    /// The type list of a written item follows the order the types were set on it (measured on
    /// this system, 2026-11-30, no documented guarantee): the product sets the text last, behind the
    /// marker types. This pins that order only; it does not close the check-then-fetch window.
    @Test("CO-1: sensitive write: the concealed type and the marker come before the text in the type list")
    func sensitiveTypeOrder() throws {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer(flags: excludedFlags)
        rig.answer("fixture order sensitive")
        let types = rig.pasteboard.types
        let text = try #require(types.firstIndex(of: NSPasteboard.PasteboardType.string.rawValue), "\(types)")
        let concealed = try #require(types.firstIndex(of: concealedType), "\(types)")
        let marker = try #require(types.firstIndex(of: markerType), "\(types)")
        #expect(concealed < text, "concealed type before the text: \(types)")
        #expect(marker < text, "marker type before the text: \(types)")
    }

    @Test("CO-2: ordinary write: the marker comes before the text in the type list")
    func ordinaryTypeOrder() throws {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer(flags: unicodeFlag)
        rig.answer("fixture order ordinary")
        let types = rig.pasteboard.types
        let text = try #require(types.firstIndex(of: NSPasteboard.PasteboardType.string.rawValue), "\(types)")
        let marker = try #require(types.firstIndex(of: markerType), "\(types)")
        #expect(marker < text, "marker type before the text: \(types)")
        #expect(!types.contains(concealedType))
    }

    @Test("FR-4: a failed write is not recorded as an own write, is counted, and the next poll announces nothing")
    func failedWrite() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer()
        rig.pasteboard.failWrites = true
        let requests = rig.port.requested
        rig.answer("fixture fails")
        #expect(rig.pasteboard.writes == 1)
        #expect(rig.sync.session.ownership.lastOwnWriteChangeCount == nil, "nothing recorded")
        #expect(rig.sync.counterLine.contains(" app=[\(ClipboardSync.writeFailedToken):1]"), "\(rig.sync.counterLine)")
        #expect(rig.port.requested == requests)
        let announced = rig.port.announced
        rig.poll()
        #expect(rig.port.announced == announced, "the cleared pasteboard has no text to announce")
    }

    @Test("B-7: the change count after the write is recorded; the next observation does not announce it back")
    func ownWriteIsNotAnnounced() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer()
        rig.answer("fixture loop")
        #expect(rig.sync.session.ownership.lastOwnWriteChangeCount == rig.pasteboard.changeCount)
        let announced = rig.port.announced
        rig.poll()
        #expect(rig.port.announced == announced, "no announcement of Windows' own text")
        #expect(rig.sync.session.counters.count(ClipboardAnnounceSkipReason.ownWrite) == 1)
    }

    @Test("B-7 / P-15 (a): every drop leaves the Mac pasteboard as it was -- no 13, over the limit, a decode failure, a stale answer, a failure")
    func dropsLeaveThePasteboardAlone() {
        // No CF_UNICODETEXT: nothing is requested.
        do {
            let rig = Rig()
            defer { rig.release() }
            rig.pasteboard.copyOnMac("fixture mac")
            let before = rig.pasteboard.changeCount
            rig.event(.ready)
            rig.event(.remoteFormats, flags: 0)
            #expect(rig.port.requested.isEmpty)
            #expect(rig.pasteboard.changeCount == before && rig.pasteboard.text == "fixture mac")
        }
        // Over the limit: the bridge did not store it.
        do {
            let rig = Rig()
            defer { rig.release() }
            rig.readyAndOffer()
            let before = rig.pasteboard.changeCount
            rig.event(.remoteData, byteCount: UInt32(ClipboardLimits.defaultMaxBytes + 2), status: .notStored)
            #expect(rig.pasteboard.changeCount == before)
            #expect(rig.sync.session.counters.count(ClipboardInboundDropReason.tooLarge) == 1)
        }
        // A decode failure: an odd byte count.
        do {
            let rig = Rig()
            defer { rig.release() }
            rig.readyAndOffer()
            let before = rig.pasteboard.changeCount
            rig.event(.remoteData, byteCount: 3, status: .ok, bytes: [0x41, 0x00, 0x00])
            #expect(rig.pasteboard.changeCount == before)
            #expect(rig.sync.session.counters.count(ClipboardInboundDropReason.malformed) == 1)
        }
        // A stale answer: a ready came between the request and its answer.
        do {
            let rig = Rig()
            defer { rig.release() }
            rig.readyAndOffer()
            rig.event(.ready)
            let before = rig.pasteboard.changeCount
            let event = rig.answer("fixture stale")
            #expect(rig.pasteboard.changeCount == before)
            #expect(rig.port.discarded == [ObjectIdentifier(event.source)], "not expected any more: discarded")
        }
        // Windows answered with a failure.
        do {
            let rig = Rig()
            defer { rig.release() }
            rig.readyAndOffer()
            let before = rig.pasteboard.changeCount
            rig.event(.remoteData, status: .failed)
            #expect(rig.pasteboard.changeCount == before)
            #expect(rig.sync.session.counters.count(ClipboardInboundDropReason.remoteFailure) == 1)
        }
    }

    @Test("B-7: the Mac copied meanwhile: the answer is dropped and the Mac's copy stays")
    func localNewerDrops() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer()
        rig.pasteboard.copyOnMac("fixture newer")
        let before = rig.pasteboard.changeCount
        rig.answer("fixture older")
        #expect(rig.pasteboard.changeCount == before && rig.pasteboard.text == "fixture newer")
    }
}

// MARK: - Observation

@MainActor
@Suite("adr/0026 L4 — ClipboardSync: the Mac pasteboard is observed only while Macdows is active", .serialized)
struct ClipboardSyncObservationTests {
    @Test("B-5: ready announces the initial list and starts the 0.5 s observation while active")
    func readyAnnouncesAndObserves() {
        let rig = Rig()
        defer { rig.release() }
        rig.pasteboard.copyOnMac("fixture initial")
        rig.event(.ready)
        #expect(rig.port.announced == [13])
        #expect(rig.intervals == [ClipboardSync.observationInterval])
        #expect(ClipboardSync.observationInterval == 0.5)
        #expect(rig.sync.isObserving)
    }

    @Test("B-5: a copy while active is announced at the next observation; an unchanged count is not handed over again")
    func copyWhileActive() {
        let rig = Rig()
        defer { rig.release() }
        rig.event(.ready)
        #expect(rig.port.announced == [0], "an empty initial list")
        rig.pasteboard.copyOnMac("fixture copy")
        rig.poll()
        #expect(rig.port.announced == [0, 13])
        let skips = rig.sync.session.counters.nonZeroEntries
        rig.poll()
        rig.poll()
        #expect(rig.port.announced == [0, 13])
        #expect(rig.sync.session.counters.nonZeroEntries.map(\.count) == skips.map(\.count), "nothing handed over")
    }

    @Test("B-5: counts seen while inactive are never handed over, and the observation stops")
    func inactiveCountsAreNotHandedOver() {
        let rig = Rig()
        defer { rig.release() }
        rig.event(.ready)
        rig.active = false
        rig.pasteboard.copyOnMac("fixture background")
        let reads = rig.pasteboard.typeReads
        let timer = rig.liveTimer
        rig.poll()
        #expect(rig.port.announced == [0], "a background copy is not announced by a poll")
        #expect(rig.pasteboard.typeReads == reads)
        #expect(timer?.invalidated == true && !rig.sync.isObserving)
    }

    @Test("B-5: the activation notification checks on the spot, before any poll; resigning stops the observation")
    func activationChecksOnTheSpot() {
        let rig = Rig()
        defer { rig.release() }
        rig.active = false
        rig.event(.ready)
        #expect(rig.timers.isEmpty, "not observed while inactive")
        rig.pasteboard.copyOnMac("fixture while away")
        rig.active = true
        rig.center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(rig.port.announced == [0, 13], "announced in the notification itself")
        #expect(rig.sync.isObserving)
        let timer = rig.liveTimer
        rig.center.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(timer?.invalidated == true && !rig.sync.isObserving)
    }

    @Test("B-5: before ready, an activation reads nothing")
    func activationBeforeReady() {
        let rig = Rig()
        defer { rig.release() }
        rig.center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(rig.pasteboard.typeReads == 0 && rig.port.commandCount == 0 && rig.timers.isEmpty)
    }

    @Test("B-8: the observation feeds tick, so a slow answer is counted while nothing else happens")
    func tickCountsSlowAnswers() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer()
        rig.clock = rig.clock.advanced(by: .seconds(10))
        rig.poll()
        #expect(rig.sync.session.counters.count(ClipboardInboundNotice.slowAnswer) == 1)
        #expect(rig.logs.last?.contains("\(ClipboardInboundNotice.slowAnswer.rawValue):1") == true, "\(rig.logs)")
    }
}

// MARK: - Reconnect

@MainActor
@Suite("adr/0026 L4 — ClipboardSync: the reconnect hook resets and follows the mode", .serialized)
struct ClipboardSyncReconnectTests {
    @Test("B-4: resetForReconnect resets the state machine, keeps the anti-loop memory, leaves the pasteboard alone")
    func resetKeepsOwnership() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer()
        rig.answer("fixture before reconnect")
        let own = rig.sync.session.ownership
        let count = rig.pasteboard.changeCount
        rig.event(.remoteFormats, flags: unicodeFlag)
        #expect(rig.sync.session.isRequestInFlight)
        rig.sync.resetForReconnect(mode: .bidirectional)
        #expect(!rig.sync.session.isReady && !rig.sync.session.isRequestInFlight)
        #expect(rig.sync.session.ownership == own)
        #expect(rig.pasteboard.changeCount == count)
        #expect(!rig.sync.isObserving)
        // After the reconnect the ready is handled as usual.
        rig.event(.ready)
        #expect(rig.sync.session.isReady)
        #expect(rig.port.announced.last == 13, "Windows' own text is offered back at ready (S2 (a))")
    }

    @Test("B-4: a mode changed in the settings is followed at the reconnect, with the anti-loop memory and the counts kept")
    func modeFollowsThePreference() {
        let rig = Rig(mode: .off)
        defer { rig.release() }
        rig.sync.handle(ClipboardSyncEvent(kind: .dataRequest, flags: 0, formatId: 13, byteCount: 0, status: .ok,
                                           source: FakeEventToken()))
        #expect(rig.port.responses.isEmpty)
        rig.sync.resetForReconnect(mode: .bidirectional)
        #expect(rig.sync.session.policy.mode == .bidirectional)
        #expect(rig.sync.counterLine.contains("\(ClipboardNoAnswerReason.directionNotAllowed.rawValue):1"), "\(rig.sync.counterLine)")
        rig.pasteboard.copyOnMac("fixture after")
        rig.event(.ready)
        rig.event(.dataRequest, formatId: 13)
        #expect(rig.port.responses.count == 1 && rig.port.responses[0].bytes != nil)
        rig.sync.resetForReconnect(mode: .off)
        #expect(rig.sync.session.policy.mode == .off)
    }
}

// MARK: - Preferences

@MainActor
@Suite("adr/0026 L4 — ClipboardPreferences: one key, on by default; never Unmanaged", .serialized)
struct ClipboardPreferencesTests {
    private static func suite() -> (UserDefaults, String) {
        let name = "macdows.tests.clipboard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    @Test("B-12: one key; a domain without it reads ON; a write reads back")
    func defaultsAndWrite() {
        let (defaults, name) = Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ClipboardPreferences.shareClipboardKey == "clipboard.shareWithRemote")
        #expect(ClipboardPreferences.shareClipboardDefault)
        let preferences = ClipboardPreferences(defaults: defaults)
        #expect(preferences.shareClipboard)
        #expect(preferences.policyMode == .bidirectional && preferences.sessionMode == .bidirectional)
        preferences.setShareClipboard(false)
        #expect(defaults.object(forKey: ClipboardPreferences.shareClipboardKey) as? Bool == false)
        #expect(ClipboardPreferences(defaults: defaults).shareClipboard == false)
        #expect(preferences.policyMode == .off && preferences.sessionMode == .off)
    }

    @Test("B-1: the bridge mode has the pure logic's number, and no input gives Unmanaged")
    func neverUnmanaged() {
        #expect(ClipboardPreferences.policyMode(shareClipboard: true) == .bidirectional)
        #expect(ClipboardPreferences.policyMode(shareClipboard: false) == .off)
        for mode in ClipboardMode.allCases {
            let bridge = ClipboardPreferences.sessionMode(for: mode)
            #expect(bridge != .unmanaged, "\(mode)")
            if mode != .unmanaged { #expect(bridge.rawValue == mode.rawValue, "\(mode)") }
        }
        #expect(ClipboardPreferences.sessionMode(for: .unmanaged) == .off)
        #expect(ClipboardPreferences.sessionByteLimit == UInt(ClipboardLimits.defaultMaxBytes))
    }
}

// MARK: - S9 and the counter line

@MainActor
@Suite("adr/0026 L4 — ClipboardSync: no content in logs or descriptions; the counter line", .serialized)
struct ClipboardSyncDiagnosticsTests {
    private static let fixtureText = "zq-fixture-7731-ÆØ-日本"
    private static let fixtureType = "dev.example.fixture-type-8842"

    @Test("B-10: a full round each way with a made-up text and type name; no log line or description carries either")
    func noContentAnywhere() {
        let rig = Rig()
        defer { rig.release() }
        rig.pasteboard.copyOnMac(Self.fixtureText, extraTypes: [Self.fixtureType])
        rig.event(.ready)
        let request = rig.event(.dataRequest, formatId: 13)
        rig.event(.remoteFormats, flags: excludedFlags)
        rig.answer(Self.fixtureText + "-remote")
        rig.clock = rig.clock.advanced(by: .seconds(30))
        rig.poll()
        rig.sync.resetForReconnect(mode: .bidirectional)
        #expect(!rig.logs.isEmpty, "the counter line was written")
        var rendered = rig.logs
        rendered.append(String(describing: rig.sync))
        rendered.append(String(describing: request))
        rendered.append(String(reflecting: request))
        rendered.append(rig.sync.counterLine)
        for text in rendered {
            #expect(!text.contains("zq-fixture"), "\(text.count) characters")
            #expect(!text.contains("fixture-type"), "\(text.count) characters")
            #expect(!text.contains("public.utf8-plain-text") && !text.contains(markerType) && !text.contains("nspasteboard"))
        }
    }

    @Test("B-11: the counter line carries numbers and fixed tokens only, the three stall counters always")
    func counterLineShape() throws {
        let rig = Rig()
        defer { rig.release() }
        rig.port.bridgeCounters = [12: 2, 16: 1]
        rig.readyAndOffer()
        rig.event(.remoteData, status: .failed)
        let line = rig.sync.counterLine
        #expect(line.hasPrefix("[clipboard-counters] mode=2 "))
        #expect(line.contains("\(ClipboardInboundDropReason.remoteFailure.rawValue):1"))
        #expect(line.contains("bridge=[12:2]"))
        #expect(line.contains("stall=[15:0,16:1,17:0]"))
        #expect(line.hasSuffix(" app=[\(ClipboardSync.writeFailedToken):0]"))
        let allowed = try Regex(#"^\[clipboard-counters\] mode=[0-9] core=\[([a-z.-]+:[0-9]+(,[a-z.-]+:[0-9]+)*)?\] bridge=\[([0-9]+:[0-9]+(,[0-9]+:[0-9]+)*)?\] stall=\[15:[0-9]+,16:[0-9]+,17:[0-9]+\] app=\[[a-z-]+:[0-9]+\]$"#)
        #expect(line.wholeMatch(of: allowed) != nil, "\(line)")
        try Self.checkTokens(line)
    }

    /// Gate r1 I-3: the identifiers a counter line may carry form a closed set -- the six reason
    /// enums' raw values (from `allCases`), bridge numbers below the count and not the stall
    /// three, and the App's one named token.
    static func checkTokens(_ line: String) throws {
        var core = Set<String>()
        core.formUnion(ClipboardAnnounceSkipReason.allCases.map(\.rawValue))
        core.formUnion(ClipboardNoAnswerReason.allCases.map(\.rawValue))
        core.formUnion(ClipboardRespondFailureReason.allCases.map(\.rawValue))
        core.formUnion(ClipboardNoRequestReason.allCases.map(\.rawValue))
        core.formUnion(ClipboardInboundDropReason.allCases.map(\.rawValue))
        core.formUnion(ClipboardInboundNotice.allCases.map(\.rawValue))
        func field(_ name: String) throws -> [Substring] {
            let open = try #require(line.range(of: " \(name)=["))
            let close = try #require(line[open.upperBound...].firstIndex(of: "]"))
            let body = line[open.upperBound..<close]
            return body.isEmpty ? [] : body.split(separator: ",")
        }
        for entry in try field("core") {
            let token = String(entry.split(separator: ":")[0])
            #expect(core.contains(token), "core token \(token) is not a reason raw value")
        }
        for entry in try field("bridge") {
            let number = try #require(Int(entry.split(separator: ":")[0]))
            #expect(number >= 0 && number < ClipboardSync.bridgeCounterCount && !ClipboardSync.stallCounters.contains(number), "bridge \(number)")
        }
        let app = try field("app")
        #expect(app.count == 1 && app.first?.split(separator: ":").first.map(String.init) == ClipboardSync.writeFailedToken)
    }

    /// Gate r1 I-3: nothing about the content reaches the line -- two complete rounds that differ
    /// only in the text's length give the same line, word for word.
    @Test("I-3: rounds that differ only in text length (ordinary, excluded, Mac -> Windows) give identical counter lines")
    func counterLineIgnoresLength() throws {
        func round(_ text: String) throws -> String {
            let rig = Rig()
            defer { rig.release() }
            rig.readyAndOffer(flags: unicodeFlag)
            rig.answer(text)
            rig.event(.remoteFormats, flags: excludedFlags)
            rig.answer(text + text)
            rig.pasteboard.copyOnMac(text)
            rig.poll()
            rig.event(.dataRequest, formatId: 13)
            rig.event(.remoteData, byteCount: UInt32(text.utf16.count * 2 + 2), status: .notStored)
            let line = rig.sync.counterLine
            try Self.checkTokens(line)
            return line
        }
        let short = try round("ab")
        let long = try round(String(repeating: "fixture-length ", count: 40))
        #expect(short == long, "\(short) vs \(long)")
    }

    /// B-11 (fold 0, S-1): the product path -- `ClipboardSync.logLine` writes through its
    /// `DiagnosticLogger` (category "Clipboard", `.notice`, public) into the shared diagnostic
    /// buffer, and the DEFAULT table exports that very line. This appends one line to the test
    /// process's own ring buffer (the product's logger has no other sink); found by its exact text.
    @Test("B-11: the counter line, written by the product logger into the buffer, passes the default export; no type name")
    func counterLineExport() throws {
        let rig = Rig()
        defer { rig.release() }
        rig.pasteboard.copyOnMac(Self.fixtureText, extraTypes: [Self.fixtureType])
        rig.readyAndOffer(flags: excludedFlags)
        rig.event(.remoteData, status: .failed)
        let line = rig.sync.counterLine + " probe=\(UUID().uuidString.prefix(8).filter(\.isHexDigit))"
        ClipboardSync.logLine(line)
        let entry = try #require(DiagnosticLogBuffer.shared.snapshot().last { $0.line.message == line })
        #expect(entry.line.source == .app && entry.line.tag == "Clipboard" && entry.line.level == .info)
        #expect(line.contains(" app=[\(ClipboardSync.writeFailedToken):0]"))
        let exported = DiagnosticExportFilter.export([entry.line], includeAccountAndKeyWitness: false, homeDirectory: nil)
        #expect(exported.exported == ["app Clipboard " + line] && exported.withheld == 0, "the default table exports it")
        #expect(exported.exported.allSatisfy { !$0.contains("fixture") && !$0.contains("nspasteboard") && !$0.contains("public.") })
        // The bridge's own counter lines are WARN lines under its tag: the FreeRDP floor exports them.
        let bridge = DiagnosticExportFilter.Line(source: .freerdp, level: .warn, tag: DiagnosticExportFilter.bridgeTag,
                                                 message: "[clipboard] stall-remote-data-post (detail=0, count=1)")
        #expect(DiagnosticExportFilter.export([bridge], includeAccountAndKeyWitness: false, homeDirectory: nil).exported.count == 1)
    }
}

// MARK: - fold 0

@MainActor
@Suite("adr/0026 L4 fold 0 — the holes the controller's mutants found", .serialized)
struct ClipboardSyncFold0Tests {
    /// Ready, observing, a Mac copy, THEN the teardown flag.
    private static func tornDownAfterReady() -> Rig {
        let rig = Rig()
        rig.event(.ready)
        rig.pasteboard.copyOnMac("fixture after ready")
        rig.port.teardownInitiated = true
        return rig
    }

    @Test("F-2: torn down after ready, with a new Mac copy: the activation notification reads and posts nothing")
    func teardownGatesActivation() {
        let rig = Self.tornDownAfterReady()
        defer { rig.release() }
        let reads = (rig.pasteboard.typeReads, rig.pasteboard.textReads)
        let commands = rig.port.commandCount
        let state = rig.sync.session
        rig.center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(rig.pasteboard.typeReads == reads.0 && rig.pasteboard.textReads == reads.1)
        #expect(rig.port.commandCount == commands)
        #expect(rig.sync.session == state)
    }

    @Test("F-2: torn down after ready, with a new Mac copy: a poll reads and posts nothing, and stops the observation")
    func teardownGatesThePoll() {
        let rig = Self.tornDownAfterReady()
        defer { rig.release() }
        #expect(rig.sync.isObserving)
        let reads = (rig.pasteboard.typeReads, rig.pasteboard.textReads)
        let commands = rig.port.commandCount
        let state = rig.sync.session
        rig.poll()
        #expect(rig.pasteboard.typeReads == reads.0 && rig.pasteboard.textReads == reads.1)
        #expect(rig.port.commandCount == commands)
        #expect(rig.sync.session == state)
        #expect(!rig.sync.isObserving)
    }

    @Test("F-3: a mode flip at the reconnect keeps the anti-loop memory of an earlier own write")
    func flipKeepsOwnership() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer()
        rig.answer("fixture own write")
        let own = rig.sync.session.ownership
        #expect(own.lastOwnWriteChangeCount != nil)
        rig.sync.resetForReconnect(mode: .off)
        #expect(rig.sync.session.policy.mode == .off)
        #expect(rig.sync.session.ownership == own)
    }

    @Test("F-4: the reconnect hook writes the counter line once when the counts changed, and not again when they did not")
    func reconnectLogsChangedCounts() {
        let rig = Rig()
        defer { rig.release() }
        rig.readyAndOffer()
        rig.poll()
        let before = rig.logs.count
        rig.event(.remoteData, status: .failed)
        let line = rig.sync.counterLine
        rig.sync.resetForReconnect(mode: .bidirectional)
        #expect(rig.logs.count == before + 1)
        #expect(rig.logs.last == line)
        rig.sync.resetForReconnect(mode: .bidirectional)
        #expect(rig.logs.count == before + 1, "unchanged counts: no second line")
    }

    @Test("W-2: a port whose session is gone is torn down, posts nothing, takes nothing, reads 0; a sync on it stops reading")
    func portWithoutSession() {
        let pasteboard = CountingPasteboard(name: "macdows.tests.clipboard.gone.\(UUID().uuidString)")
        defer { pasteboard.release() }
        var timers: [ManualTimer] = []
        var port: CRSessionClipboardPort!
        var sync: ClipboardSync!
        let center = NotificationCenter()
        autoreleasepool {
            let session = CRSession(host: "", user: "", passwordBytes: Data(), program: "")
            port = CRSessionClipboardPort(session: session)
            #expect(!port.teardownInitiated)
            sync = ClipboardSync(mode: .bidirectional, port: port, pasteboard: pasteboard, isAppActive: { true },
                                 notificationCenter: center,
                                 scheduleTimer: { _, fire in let t = ManualTimer(fire); timers.append(t); return t },
                                 log: { _ in })
            sync.handle(ClipboardSyncEvent(kind: .ready, flags: 0, formatId: 0, byteCount: 0, status: .ok, source: FakeEventToken()))
            #expect(sync.isObserving)
        }
        #expect(port.teardownInitiated, "the session is gone")
        let token = FakeEventToken()
        #expect(!port.announce(formatId: 13) && !port.request(formatId: 13) && !port.respond(to: token, bytes: Data([1, 0])))
        #expect(port.takeRemoteData(of: token) == nil)
        #expect(port.bridgeCounter(14) == 0)
        port.discardRemoteData(of: token)
        pasteboard.copyOnMac("fixture after the session")
        let reads = pasteboard.typeReads
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        if let timer = timers.last, !timer.invalidated { _ = timer.fire() }
        #expect(pasteboard.typeReads == reads && pasteboard.textReads == 0, "nothing read after the session went")
        #expect(!sync.isObserving)
    }

    @Test("W-4: the product timer repeats at the given interval, stops itself when fire says so, and keeps going otherwise")
    func productTimer() throws {
        let going = try #require(ClipboardSync.scheduledTimer(0.5) { true } as? Timer)
        defer { going.invalidate() }
        #expect(going.timeInterval == 0.5, "a repeating timer (a one-shot reports 0)")
        going.fire()
        #expect(going.isValid)
        let stopping = try #require(ClipboardSync.scheduledTimer(0.5) { false } as? Timer)
        defer { stopping.invalidate() }
        stopping.fire()
        #expect(!stopping.isValid)
    }
}

// MARK: - B-14: which text types the App's read is served from

@MainActor
@Suite("adr/0026 L4 — B-14: the plain-text types against the App's read, measured on a named pasteboard", .serialized)
struct ClipboardTextReadTests {
    /// Each type's data in that type's own encoding (UTF-16 with a BOM for the two UTF-16 types).
    private static func data(_ text: String, for type: String) -> Data {
        switch type {
        case "public.utf16-plain-text", "public.utf16-external-plain-text": text.data(using: .utf16)!
        default: Data(text.utf8)
        }
    }

    @Test("B-14: each PasteboardTypes.plainText identifier, written alone: the read gives the text, or the answer is a failure")
    func eachTextType() {
        var readable: [String: Bool] = [:]
        let fixture = "fixture-b14"
        let encoded = Data(ClipboardTextCodec.encodeUnicodeText(fixture).bytes)
        for type in PasteboardTypes.plainText.sorted() {
            let rig = Rig()
            defer { rig.release() }
            rig.pasteboard.pasteboard.clearContents()
            rig.pasteboard.pasteboard.setData(Self.data(fixture, for: type), forType: NSPasteboard.PasteboardType(type))
            rig.event(.ready)
            rig.event(.dataRequest, formatId: 13)
            let answer = rig.port.responses.first
            #expect(answer != nil, "\(type): one answer")
            if let bytes = answer?.bytes { #expect(bytes == encoded, "\(type): the text itself, not something else") }
            readable[type] = answer?.bytes != nil
            if answer?.bytes == nil {
                #expect(rig.sync.session.counters.count(ClipboardRespondFailureReason.noText) == 1, "\(type)")
            }
            // The session goes on either way.
            rig.pasteboard.copyOnMac("fixture-b14")
            rig.event(.dataRequest, formatId: 13)
            #expect(rig.port.responses.last?.bytes != nil, "\(type): the next request is answered")
        }
        // Recorded for the writer report (the measured table), and pinned so a change shows.
        #expect(readable == ClipboardTextReadTests.measured, "\(readable)")
    }

    static let measured: [String: Bool] = [
        "NSStringPboardType": true,
        "public.plain-text": false,
        "public.utf16-external-plain-text": true,
        "public.utf16-plain-text": true,
        "public.utf8-plain-text": true,
    ]
}
