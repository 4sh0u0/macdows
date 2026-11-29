import AppKit
import MacdowsCore

// adr/0026 lane L4: the App side of the clipboard. `ClipboardSync` owns one `ClipboardSession`
// (MacdowsCore's state machine, which makes every decision) for one `CRSession` object, and does
// the I/O its results ask for: it reads and writes the Mac pasteboard, takes or discards the
// bridge's stored bytes, and calls the session's three clipboard senders. Everything here runs on
// the main thread (S0, H-4): the bridge calls the event handler from `-drainEventsWithHandler:`,
// which the App calls on the main thread, and the observation runs off the main run loop.
//
// The handler is a SYNCHRONOUS contract (CRSession.h, `clipboardEventHandler`): a RemoteData
// event's bytes are taken or discarded inside the very call that received the event, so nothing
// on the path from the handler to the event's disposal may hand it to another execution context
// (a Task, a queue, a later run-loop turn) -- the bridge would find the bytes unsettled when the
// call returns, discard them and count them, and Windows -> Mac would fail without a word.
//
// S9 / H-6: no clipboard text, no Mac pasteboard type identifier and no Windows format name ever
// reaches a log line, an error or a description from here. The one log line this file writes is
// `counterLine`, which carries numbers, the mode's number and the reason enums' fixed tokens.

/// The parts of `CRSession` the clipboard uses, so `ClipboardSync` can be driven without a
/// connection. `event` is the bridge's `CRClipboardEvent` the call is about (opaque here).
@MainActor
protocol ClipboardSessionPort: AnyObject {
    /// `CRSession.teardownInitiated`: YES from the start of `-shutdownAndWait` until the next
    /// `-start` -- the hard gate of ruling R-1.
    var teardownInitiated: Bool { get }
    func announce(formatId: UInt32) -> Bool
    func request(formatId: UInt32) -> Bool
    /// `bytes` nil is a failure answer.
    func respond(to event: AnyObject, bytes: Data?) -> Bool
    /// Takes the event's stored bytes; nil when the take failed (the entry is gone either way).
    func takeRemoteData(of event: AnyObject) -> [UInt8]?
    func discardRemoteData(of event: AnyObject)
    /// One bridge counter (`CRClipboardCounter` raw value).
    func bridgeCounter(_ raw: Int) -> UInt64
}

/// `CRSession` as a `ClipboardSessionPort`. Holds the session weakly: the session holds the
/// event handler, which holds the `ClipboardSync`, which holds this.
@MainActor
final class CRSessionClipboardPort: ClipboardSessionPort {
    private weak var session: CRSession?

    init(session: CRSession) {
        self.session = session
    }

    /// A session that is gone counts as torn down.
    var teardownInitiated: Bool { session?.teardownInitiated ?? true }

    func announce(formatId: UInt32) -> Bool { session?.announceClipboardFormat(formatId) ?? false }

    func request(formatId: UInt32) -> Bool { session?.requestClipboardFormat(formatId) ?? false }

    func respond(to event: AnyObject, bytes: Data?) -> Bool {
        guard let session, let event = event as? CRClipboardEvent else { return false }
        return session.respond(toClipboardDataRequest: event, bytes: bytes)
    }

    func takeRemoteData(of event: AnyObject) -> [UInt8]? {
        guard let session, let event = event as? CRClipboardEvent else { return nil }
        var taken: [UInt8]?
        let took = session.takeClipboardRemoteData(event) { bytes, length in
            if let bytes { taken = Array(UnsafeBufferPointer(start: bytes, count: Int(length))) } else { taken = [] }
        }
        return took ? taken : nil
    }

    func discardRemoteData(of event: AnyObject) {
        guard let session, let event = event as? CRClipboardEvent else { return }
        session.discardClipboardRemoteData(event)
    }

    func bridgeCounter(_ raw: Int) -> UInt64 {
        guard let session, let counter = CRClipboardCounter(rawValue: raw) else { return 0 }
        return session.clipboardCounter(counter)
    }
}

/// The Mac pasteboard as the clipboard uses it: the change count and the type list (observation),
/// the plain text (read only when a data request has passed every rule before it), and one write
/// of remote text. Only main-actor types touch `NSPasteboard` (H-4).
@MainActor
protocol ClipboardPasteboard: AnyObject {
    var changeCount: Int { get }
    func typeIdentifiers() -> [String]
    /// The plain text, nil if there is none or it cannot be read.
    func readPlainText() -> String?
    /// Writes remote text with the marker type; `sensitive` adds the concealed type and keeps the
    /// item on this Mac (out of cross-device sync). Returns the change count after the write, or
    /// nil when it failed: either the item could not be built (the pasteboard was not touched) or
    /// the write itself failed (the pasteboard had already been cleared).
    func writeRemoteText(_ text: String, sensitive: Bool, markerType: String) -> Int?
}

/// `NSPasteboard` as a `ClipboardPasteboard`: the general pasteboard in the product, a named
/// private one in the tests.
@MainActor
final class SystemClipboardPasteboard: ClipboardPasteboard {
    /// nspasteboard.org's marker for content that must not be retained or shown
    /// (`PasteboardTypes.sensitive` holds the same name).
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    /// Private (gate r2 m-1): the pasteboard is changed only through `writeRemoteText`'s two calls,
    /// and no extension in another file can reach it.
    private let pasteboard: NSPasteboard
    /// Offline tests only: sees the options each write prepares the pasteboard with (the
    /// pasteboard cannot be asked afterwards whether an item is current-host-only).
    var preparedOptionsObserver: ((NSPasteboard.ContentsOptions) -> Void)?

    init(_ pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    func typeIdentifiers() -> [String] {
        (pasteboard.types ?? []).map(\.rawValue)
    }

    func readPlainText() -> String? {
        pasteboard.string(forType: .string)
    }

    /// The marker and concealed types carry no content: this fixed payload, never derived from it.
    static let markerPayload = Data()

    func writeRemoteText(_ text: String, sensitive: Bool, markerType: String) -> Int? {
        // P-13: sensitive -> this Mac only; ordinary remote text is written as usual (a).
        let options: NSPasteboard.ContentsOptions = sensitive ? .currentHostOnly : []
        // Gate r1 I-1: every type in ONE item, written in ONE call. That write is not atomic for
        // another process: the types become visible one by one, in the order they were set on the
        // item (measured here with a local probe, 2026-11-30; no documented guarantee). So the
        // marker types are set first and the text LAST. In the probe no single read that returned
        // the text lacked the marker types. It does NOT cover a reader that checks the type list
        // first and fetches the text afterwards: the change count moves at prepare, before any
        // type is visible, so that reader can see an empty list, conclude that the content is not
        // concealed, and then fetch the text (6 such samples over 1500 writes in the probe, summed
        // over its two readers of that kind; 21 with the old order). This narrows the window; it
        // does not close it. FR-8: the item is built, and every step checked, before the
        // pasteboard is touched -- an item that could not be completed is never written.
        let item = NSPasteboardItem()
        if sensitive {
            guard item.setData(Self.markerPayload, forType: Self.concealedType) else { return nil }
        }
        guard item.setData(Self.markerPayload, forType: NSPasteboard.PasteboardType(markerType)) else { return nil }
        guard item.setString(text, forType: .string) else { return nil }
        preparedOptionsObserver?(options)
        pasteboard.prepareForNewContents(with: options)
        guard pasteboard.writeObjects([item]) else { return nil }
        return pasteboard.changeCount
    }
}

/// The observation timer, replaceable in tests.
@MainActor
protocol ClipboardPollTimer: AnyObject {
    func invalidate()
}

extension Timer: ClipboardPollTimer {}

/// One clipboard event as plain values plus the bridge object it came from.
struct ClipboardSyncEvent {
    enum Kind: Equatable {
        case ready, remoteFormats, remoteData, dataRequest
    }

    enum Status: Equatable {
        case ok, failed, notStored
    }

    let kind: Kind
    let flags: UInt32
    let formatId: UInt32
    let byteCount: UInt32
    let status: Status
    /// The `CRClipboardEvent` (or a test's stand-in) the port's calls are about.
    let source: AnyObject
}

extension ClipboardSyncEvent {
    /// The bridge event's kind and fields. Nil for a kind this side does not know.
    init?(_ event: CRClipboardEvent) {
        let kind: Kind
        switch event.kind {
        case .ready: kind = .ready
        case .remoteFormats: kind = .remoteFormats
        case .remoteData: kind = .remoteData
        case .dataRequest: kind = .dataRequest
        @unknown default: return nil
        }
        let status: Status
        switch event.status {
        case .OK: status = .ok
        case .failed: status = .failed
        case .notStored: status = .notStored
        @unknown default: status = .failed
        }
        self.init(kind: kind, flags: event.flags, formatId: event.formatId, byteCount: event.byteCount,
                  status: status, source: event)
    }
}

/// See the top of this file.
@MainActor
final class ClipboardSync: NSObject {
    /// Ruling R-5 (ADR §4.1, 0.5-1 s): how often the change count is read while Macdows is active.
    nonisolated static let observationInterval: TimeInterval = 0.5

    /// The bridge counters `counterLine` always names: the three drops that stall Windows -> Mac
    /// (`CRClipboardCounterStall*`).
    nonisolated static let stallCounters = [15, 16, 17]
    /// How many bridge counters there are (`CRClipboardCounter` 0...17).
    nonisolated static let bridgeCounterCount = 18
    /// The App's own counter in the counter line: a failed pasteboard write.
    nonisolated static let writeFailedToken = "write-failed"

    private(set) var session: ClipboardSession
    private let port: ClipboardSessionPort
    private let pasteboard: ClipboardPasteboard
    private let isAppActive: @MainActor () -> Bool
    private let now: () -> ContinuousClock.Instant
    private let scheduleTimer: @MainActor (TimeInterval, @escaping @MainActor () -> Bool) -> ClipboardPollTimer
    private let log: @MainActor (String) -> Void

    private var timer: ClipboardPollTimer?
    /// The change count read last by the observation (or at ready): the poll hands a count over
    /// only when it differs from this, so an unchanged pasteboard costs one integer read.
    ///
    /// Invariant (ruling S-2): assigned in exactly three places -- at ready, when a snapshot is
    /// really handed over, and set to nil by the reconnect reset -- and never read or updated while
    /// Macdows is inactive (the poll stops first). So every count the poll skips is one the
    /// session itself would judge `.unchanged`: the decisions are those of
    /// `ClipboardSession.pasteboardChanged`, whose doc asks for EVERY observed count. This narrows
    /// that letter on purpose: handing over each unchanged poll would add one
    /// `announce.unchanged` every 0.5 s and change the counter line every time.
    private var lastObservedChangeCount: Int?
    /// Counts of earlier `ClipboardSession` values of this object (replaced when the mode changed
    /// at a reconnect), by token.
    private var retiredCounts: [String: Int] = [:]
    private var lastLoggedLine: String?
    /// Failed pasteboard writes of remote text (`writeFailedToken`).
    private var writeFailures = 0

    /// `notificationCenter` posts the App's activation notifications (`.default` in the product).
    init(mode: ClipboardMode, port: ClipboardSessionPort, pasteboard: ClipboardPasteboard,
         isAppActive: @escaping @MainActor () -> Bool, notificationCenter: NotificationCenter = .default,
         now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
         scheduleTimer: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Bool) -> ClipboardPollTimer = ClipboardSync.scheduledTimer,
         log: @escaping @MainActor (String) -> Void = ClipboardSync.logLine) {
        session = ClipboardSession(policy: ClipboardPolicy(mode: mode))
        self.port = port
        self.pasteboard = pasteboard
        self.isAppActive = isAppActive
        self.now = now
        self.scheduleTimer = scheduleTimer
        self.log = log
        super.init()
        // Selector-based observers are removed by the center when this object goes away.
        notificationCenter.addObserver(self, selector: #selector(applicationDidBecomeActive(_:)),
                                       name: NSApplication.didBecomeActiveNotification, object: nil)
        notificationCenter.addObserver(self, selector: #selector(applicationDidResignActive(_:)),
                                       name: NSApplication.didResignActiveNotification, object: nil)
    }

    /// The product's: the general pasteboard, the App's active state, the main run loop.
    static func forSession(_ crSession: CRSession, mode: ClipboardMode) -> ClipboardSync {
        ClipboardSync(mode: mode, port: CRSessionClipboardPort(session: crSession),
                      pasteboard: SystemClipboardPasteboard(.general), isAppActive: { NSApp?.isActive ?? false })
    }

    /// The block for `CRSession.clipboardEventHandler`. The bridge calls it on the draining thread,
    /// which in the App is the main thread; it hands the event on in the same call.
    static func eventHandler(for sync: ClipboardSync) -> (CRClipboardEvent) -> Void {
        { event in
            MainActor.assumeIsolated {
                sync.handle(event)
            }
        }
    }

    // MARK: Events

    func handle(_ event: CRClipboardEvent) {
        guard let converted = ClipboardSyncEvent(event) else { return }
        handle(converted)
    }

    func handle(_ event: ClipboardSyncEvent) {
        // R-1: while the session is being torn down nothing happens -- a RemoteData event's bytes
        // are discarded in this call, every other event is ignored; the pasteboard is not read or
        // written, no command is posted, the state machine is not told.
        if port.teardownInitiated {
            if event.kind == .remoteData { port.discardRemoteData(of: event.source) }
            return
        }
        switch event.kind {
        case .ready:
            let snapshot = takeSnapshot()
            lastObservedChangeCount = snapshot.changeCount
            post(session.clipboardReady(snapshot: snapshot))
            if isAppActive() { startObserving() }
        case .remoteFormats:
            let decision = session.remoteFormatsReceived(ClipboardRemoteFormats(flags: event.flags),
                                                         changeCount: pasteboard.changeCount, now: now())
            post(decision.request)
        case .remoteData:
            settleRemoteData(event)
        case .dataRequest:
            let decision = session.dataRequested(formatId: event.formatId, isAppActive: isAppActive(),
                                                 readTypes: { self.pasteboard.typeIdentifiers() },
                                                 readText: { self.pasteboard.readPlainText() })
            switch decision {
            case .respond(let bytes):
                _ = port.respond(to: event.source, bytes: Data(bytes.bytes))
            case .fail:
                _ = port.respond(to: event.source, bytes: nil)
            case .noAnswer:
                // The channel has answered already; a second answer aborts the process.
                break
            }
        }
    }

    /// The RemoteData event, settled in this call: take the bytes when the session can still
    /// write them, discard them otherwise; then the state machine judges the response.
    private func settleRemoteData(_ event: ClipboardSyncEvent) {
        let response: ClipboardDataResponse
        switch event.status {
        case .failed:
            response = .failure
        case .notStored:
            response = .successWithoutBytes(byteCount: Int(event.byteCount))
        case .ok:
            if session.expectsRemoteData, let bytes = port.takeRemoteData(of: event.source) {
                response = .success(ClipboardBytes(bytes))
            } else {
                port.discardRemoteData(of: event.source)
                response = .successWithoutBytes(byteCount: Int(event.byteCount))
            }
        }
        let result = session.remoteDataReceived(response, changeCount: pasteboard.changeCount, now: now())
        switch result.outcome {
        case .write(let text, let sensitive):
            if let written = pasteboard.writeRemoteText(text.value, sensitive: sensitive,
                                                        markerType: session.ownership.markerType) {
                session.recordOwnWrite(changeCount: written)
            } else {
                // Gate r1 m-1 / FR-8: the write failed, in one of two ways: the item could not be
                // built (the pasteboard was not touched), or `writeObjects` failed after the clear
                // (the interface clears first), where P-15 (a)'s "stays as it was" cannot hold.
                // Either way nothing is recorded as an own write, and the failure is counted.
                writeFailures += 1
            }
        case .drop:
            // P-15 (a): the Mac pasteboard stays exactly as it is.
            break
        }
        post(result.request)
    }

    private func post(_ decision: ClipboardAnnounceDecision) {
        if case .announce(let list) = decision { _ = port.announce(formatId: list.announcedFormatId) }
    }

    private func post(_ request: ClipboardDataRequest?) {
        if let request { _ = port.request(formatId: request.formatId) }
    }

    private func takeSnapshot() -> PasteboardSnapshot {
        PasteboardSnapshot(changeCount: pasteboard.changeCount, types: pasteboard.typeIdentifiers())
    }

    // MARK: Observation (Mac -> Windows, S2 (b))

    @objc private func applicationDidBecomeActive(_ notification: Notification) {
        applicationBecameActive()
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        stopObserving()
    }

    /// The activation check, on the spot (S2 (b)): the count read now is handed over whether or
    /// not it looks new -- the session decides -- and the observation starts.
    func applicationBecameActive() {
        guard !port.teardownInitiated, session.isReady else { return }
        handOverSnapshot()
        startObserving()
    }

    /// One observation: only while Macdows is active, and only a count that differs from the
    /// last one read is handed over.
    func observe() {
        guard !port.teardownInitiated, session.isReady, isAppActive() else {
            stopObserving()
            return
        }
        session.tick(now: now())
        if pasteboard.changeCount != lastObservedChangeCount { handOverSnapshot() }
        logCountersIfChanged()
    }

    private func handOverSnapshot() {
        let snapshot = takeSnapshot()
        lastObservedChangeCount = snapshot.changeCount
        post(session.pasteboardChanged(snapshot: snapshot))
    }

    private func startObserving() {
        guard timer == nil else { return }
        // The timer holds this object weakly and stops itself once it is gone.
        timer = scheduleTimer(Self.observationInterval) { [weak self] in
            guard let self else { return false }
            self.observe()
            return true
        }
    }

    private func stopObserving() {
        timer?.invalidate()
        timer = nil
    }

    /// Whether the observation timer is running (tests).
    var isObserving: Bool { timer != nil }

    // MARK: Reconnect (R-2, S8)

    /// The reconnect hook, between the shutdown and the next `-start`: the state machine is reset
    /// (the Mac pasteboard is not touched, the anti-loop memory stays) and follows the mode the
    /// next connection is given -- a mode changed in the settings gets a state machine of that
    /// mode, carrying the anti-loop memory; its earlier counts are kept for the counter line.
    func resetForReconnect(mode: ClipboardMode) {
        stopObserving()
        logCountersIfChanged()
        session.reset()
        if session.policy.mode != mode {
            for entry in session.counters.nonZeroEntries { retiredCounts[entry.token, default: 0] += entry.count }
            session = ClipboardSession(policy: ClipboardPolicy(mode: mode), ownership: session.ownership)
        }
        lastObservedChangeCount = nil
    }

    // MARK: Diagnostics (ADR §10)

    /// The counter line: the mode's number, every non-zero count of the state machine (its
    /// reason tokens), every non-zero bridge counter by number, and the three stalling drops
    /// always, then the App's own counter. Numbers and fixed tokens only.
    var counterLine: String {
        var core = retiredCounts
        for entry in session.counters.nonZeroEntries { core[entry.token, default: 0] += entry.count }
        let coreText = core.keys.sorted().map { "\($0):\(core[$0] ?? 0)" }.joined(separator: ",")
        var bridge: [String] = []
        for raw in 0..<Self.bridgeCounterCount where !Self.stallCounters.contains(raw) {
            let value = port.bridgeCounter(raw)
            if value > 0 { bridge.append("\(raw):\(value)") }
        }
        let stall = Self.stallCounters.map { "\($0):\(port.bridgeCounter($0))" }.joined(separator: ",")
        return "[clipboard-counters] mode=\(session.policy.mode.rawValue) core=[\(coreText)] "
            + "bridge=[\(bridge.joined(separator: ","))] stall=[\(stall)] app=[\(Self.writeFailedToken):\(writeFailures)]"
    }

    private func logCountersIfChanged() {
        let line = counterLine
        guard line != lastLoggedLine else { return }
        lastLoggedLine = line
        log(line)
    }

    // MARK: Product defaults

    private static let logger = DiagnosticLogger(subsystem: "es.4sh.macdows", category: "Clipboard")

    static func logLine(_ line: String) {
        logger.notice("\(line, privacy: .public)")
    }

    /// `fire` returns whether to keep going.
    static func scheduledTimer(_ interval: TimeInterval, _ fire: @escaping @MainActor () -> Bool) -> ClipboardPollTimer {
        Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { timer in
            let keepGoing = MainActor.assumeIsolated { fire() }
            if !keepGoing { timer.invalidate() }
        }
    }
}
