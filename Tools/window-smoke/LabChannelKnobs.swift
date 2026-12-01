// LabChannelKnobs.swift -- window-smoke's three lab-channel experiment knobs (lane smoke-clip-audio):
//
//   WINDOW_SMOKE_CLIPBOARD   unset/empty = today's connection (the session stays Unmanaged), off, on
//   WINDOW_SMOKE_AUDIO       unset/empty = today's connection (Unmanaged), off, on
//   WINDOW_SMOKE_CLIP_OFFER  unset/empty/0 = no text offer, 1 = offer one fixed ASCII test text
//                            once (only together with WINDOW_SMOKE_CLIPBOARD=on)
//
// THIS IS THE ONE FILE UNDER Tools/ THAT NAMES THE SESSION'S CLIPBOARD AND AUDIO MODE PROPERTIES
// (adr/0026: harnesses stay Unmanaged by default; this explicit lab knob is the reserved exception).
// MacdowsAppTests' ClipboardBridgeTests / AudioPlaybackBridgeTests pin that the set of Tools/ files
// naming either mode is exactly this file, and that in this file every occurrence of the four
// session property names sits in one of five frozen places: the protocol below, the body of
// `apply` (each write inside the branch of a knob that is set), the body of `applyBeforeStart`,
// `readoutLines` (one read) and the self-test's recording double. main.swift only calls the
// functions exported here, under names that do not spell either property. The behaviour half: the
// self-test drives `LabClipboardTally.applyBeforeStart` -- the very function main.swift calls before
// the first `-start` and before every cycle restart -- on a double that records every setter call,
// and asserts zero calls with all knobs unset.
//
// Never reads or writes this Mac's pasteboard: the clipboard handler only counts events, discards
// remote bytes in the very call that received them, and answers a data request with a fixed test text.
// The readout lines carry fixed identifiers and numbers only -- no clipboard content, no format name.

import Foundation
import MacdowsCore

/// The writable surface `apply` touches. `CRSession` conforms; the self-test's recording double
/// conforms too, so "an unset knob touches nothing" is asserted on every setter call, not on values.
protocol LabChannelSettable: AnyObject {
    var clipboardMode: CRClipboardMode { get set }
    var clipboardByteLimit: UInt { get set }
    var clipboardEventHandler: ((CRClipboardEvent) -> Void)? { get set }
    var audioPlaybackMode: CRAudioPlaybackMode { get set }
}

/// One clipboard event as the handler reads it. `CRClipboardEvent` has no public initializer, so
/// the handler takes these fields plus the event as an opaque object the session's calls are about
/// (the product's ClipboardSync does the same); the self-test drives it with a stand-in object.
struct LabClipboardEventFields: Equatable {
    var kind: CRClipboardEventKind
    var flags: UInt32
    var formatId: UInt32
}

/// What the handler and the readout call on the session, besides `LabChannelSettable`.
protocol LabClipboardSessionPort: LabChannelSettable {
    var labTeardownInitiated: Bool { get }
    func labDiscard(_ event: AnyObject)
    func labAnnounce(_ formatId: UInt32) -> Bool
    func labRespond(to event: AnyObject, bytes: Data?) -> Bool
    func labCounter(_ counter: CRClipboardCounter) -> UInt64
}

extension CRSession: LabClipboardSessionPort {
    var labTeardownInitiated: Bool { teardownInitiated }
    func labDiscard(_ event: AnyObject) {
        if let event = event as? CRClipboardEvent { discardClipboardRemoteData(event) }
    }
    func labAnnounce(_ formatId: UInt32) -> Bool { announceClipboardFormat(formatId) }
    func labRespond(to event: AnyObject, bytes: Data?) -> Bool {
        guard let event = event as? CRClipboardEvent else { return false }
        return respond(toClipboardDataRequest: event, bytes: bytes)
    }
    func labCounter(_ counter: CRClipboardCounter) -> UInt64 { clipboardCounter(counter) }
}

enum LabChannelKnobs {
    enum Knob: String, Equatable { case unset, off, on }

    struct Parsed: Equatable {
        var clipboard: Knob
        var audio: Knob
        var offer: Bool
    }

    enum ParseResult: Equatable {
        case ok(Parsed)
        /// The variable name and why, never the raw value.
        case invalid(String)
    }

    /// The fixed ASCII text this harness answers a CF_UNICODETEXT request with. Not anyone's data.
    static let offerText = "macdows-smoke-clip-7f3a"
    /// CF_UNICODETEXT, the one format the bridge moves.
    static let unicodeTextFormat: UInt32 = 13
    /// The refusal exit code of these knobs (2 credentials, 3 declared desktop, 4 advertised scale,
    /// 77 certificate pin, 78 boundary gate).
    static let refusalExitCode: Int32 = 5

    private static func knob(_ raw: String?) -> Knob? {
        guard let raw, !raw.isEmpty else { return .unset }
        switch raw {
        case "off": return .off
        case "on": return .on
        default: return nil
        }
    }

    static func parse(clipboard: String?, audio: String?, offer: String?) -> ParseResult {
        guard let c = knob(clipboard) else { return .invalid("WINDOW_SMOKE_CLIPBOARD must be off or on (or unset)") }
        guard let a = knob(audio) else { return .invalid("WINDOW_SMOKE_AUDIO must be off or on (or unset)") }
        let o: Bool
        switch offer ?? "" {
        case "", "0": o = false
        case "1": o = true
        default: return .invalid("WINDOW_SMOKE_CLIP_OFFER must be 0 or 1 (or unset)")
        }
        if o && c != .on { return .invalid("WINDOW_SMOKE_CLIP_OFFER=1 needs WINDOW_SMOKE_CLIPBOARD=on") }
        return .ok(Parsed(clipboard: c, audio: a, offer: o))
    }

    /// What `apply` writes: nil = not touched.
    struct Plan: Equatable {
        var clipboard: CRClipboardMode?
        var byteLimit: UInt?
        var installsHandler: Bool
        var audio: CRAudioPlaybackMode?
    }

    static func plan(for parsed: Parsed) -> Plan {
        var plan = Plan(clipboard: nil, byteLimit: nil, installsHandler: false, audio: nil)
        switch parsed.clipboard {
        case .unset: break
        case .off: plan.clipboard = .off
        case .on:
            plan.clipboard = .bidirectional
            // The same source the App uses (ClipboardPreferences.sessionByteLimit); a directed mode
            // without a limit is refused by the bridge.
            plan.byteLimit = UInt(ClipboardLimits.defaultMaxBytes)
            plan.installsHandler = true
        }
        switch parsed.audio {
        case .unset: break
        case .off: plan.audio = .off
        case .on: plan.audio = .on
        }
        return plan
    }

    /// The only place under Tools/ that writes the four session properties. Every write sits inside
    /// the branch of a set knob; with both knobs unset nothing is called on `session` at all.
    static func apply<S: LabChannelSettable>(_ plan: Plan, to session: S, handler: @escaping (CRClipboardEvent) -> Void) {
        if let mode = plan.clipboard {
            session.clipboardMode = mode
            if let limit = plan.byteLimit {
                session.clipboardByteLimit = limit
            }
            if plan.installsHandler {
                session.clipboardEventHandler = handler
            }
        }
        if let mode = plan.audio {
            session.audioPlaybackMode = mode
        }
    }

    /// What the handler does with one event: pure, so the self-test can drive it.
    enum Action: Equatable {
        case none
        case discard
        case announce(UInt32)
        case respond(withText: Bool)
    }

    static func decide(kind: CRClipboardEventKind, teardown: Bool, offerEnabled: Bool, offeredAlready: Bool, formatId: UInt32) -> Action {
        if teardown { return kind == .remoteData ? .discard : .none }
        switch kind {
        case .ready: return .announce(offerEnabled && !offeredAlready ? unicodeTextFormat : 0)
        case .remoteFormats: return .none
        case .remoteData: return .discard
        case .dataRequest: return .respond(withText: formatId == unicodeTextFormat)
        @unknown default: return .none
        }
    }

    /// The bridge's 18 counters, in CRSession.h order, with fixed readout names.
    static let bridgeCounters: [(name: String, counter: CRClipboardCounter)] = [
        ("capabilities-send-failed", .capabilitiesSendFailed),
        ("format-list-response-send-failed", .formatListResponseSendFailed),
        ("event-post-failed", .eventPostFailed),
        ("remote-data-not-stored", .remoteDataNotStored),
        ("remote-data-flags-unexpected", .remoteDataFlagsUnexpected),
        ("format-list-without-long-names", .formatListWithoutLongNames),
        ("callback-argument-missing", .callbackArgumentMissing),
        ("command-dropped-no-channel", .commandDroppedNoChannel),
        ("command-dropped-stale", .commandDroppedStale),
        ("response-withheld-by-mode", .responseWithheldByMode),
        ("command-send-failed", .commandSendFailed),
        ("response-bytes-unavailable", .responseBytesUnavailable),
        ("remote-data-unconsumed", .remoteDataUnconsumed),
        ("respond-stored-as-failure", .respondStoredAsFailure),
        ("command-post-failed", .commandPostFailed),
        ("stall-remote-data-post-failed", .stallRemoteDataPostFailed),
        ("stall-request-post-failed", .stallRequestPostFailed),
        ("stall-request-dropped", .stallRequestDropped),
    ]

    /// The tool's own event counts, run-cumulative (cycle restarts included).
    struct Counts: Equatable {
        var ready = 0
        var initialEmptyPosted = 0
        var initialEmptyRefused = 0
        var offerPosted = 0
        var offerRefused = 0
        var remoteFormats = 0
        var remoteFormatsExcluded = 0
        var remoteData = 0
        var dataRequests = 0
        var responsesPosted = 0
        var responsesRefused = 0
        var teardownEvents = 0
        var offerToFirstRequestMs: Int?
    }

    /// `[smoke-clip]`: fixed identifiers and numbers only. `bridge` is the 18 counter values in
    /// `bridgeCounters` order (ignored when the knob is unset: that line carries the knob alone).
    static func clipboardReadout(knob: Knob, offer: Bool, counts c: Counts, bridge: [UInt64]) -> String {
        guard knob != .unset else { return "[smoke-clip] knob=unset" }
        var fields = [
            "knob=\(knob.rawValue)", "offer=\(offer ? 1 : 0)", "ready=\(c.ready)",
            "initial-empty-posted=\(c.initialEmptyPosted)", "initial-empty-refused=\(c.initialEmptyRefused)",
            "offer-posted=\(c.offerPosted)", "offer-refused=\(c.offerRefused)",
            "remote-formats=\(c.remoteFormats)", "remote-formats-excluded=\(c.remoteFormatsExcluded)",
            "remote-data=\(c.remoteData)", "data-requests=\(c.dataRequests)",
            "responses-posted=\(c.responsesPosted)", "responses-refused=\(c.responsesRefused)",
            "teardown-events=\(c.teardownEvents)",
            "offer-to-first-request-ms=\(c.offerToFirstRequestMs.map(String.init) ?? "none")",
        ]
        for (index, entry) in bridgeCounters.enumerated() {
            fields.append("bridge-\(entry.name)=\(index < bridge.count ? bridge[index] : 0)")
        }
        return "[smoke-clip] " + fields.joined(separator: " ")
    }

    static func audioReadout(knob: Knob, sessionValue: CRAudioPlaybackMode?) -> String {
        guard knob != .unset, let sessionValue else { return "[smoke-audio] knob=unset" }
        let shown: String
        switch sessionValue {
        case .unmanaged: shown = "unset"
        case .off: shown = "off"
        case .on: shown = "on"
        @unknown default: shown = "other"
        }
        return "[smoke-audio] knob=\(knob.rawValue) session=\(shown)"
    }

    /// The bytes answered for a CF_UNICODETEXT request: MacdowsCore's encoder, UTF-16LE plus NUL.
    static func offerBytes() -> Data {
        Data(ClipboardTextCodec.encodeUnicodeText(offerText).bytes)
    }
}

/// The clipboard handler's state, one per run. Lives on the main thread, where window-smoke drains.
@MainActor
final class LabClipboardTally {
    let parsed: LabChannelKnobs.Parsed
    private(set) var counts = LabChannelKnobs.Counts()
    private var offeredAlready = false
    private var offerPostedAt: Date?
    private weak var session: (any LabClipboardSessionPort)?

    init(parsed: LabChannelKnobs.Parsed) { self.parsed = parsed }

    /// Applies the knobs to `session` before a `-start` (the first one and every cycle restart).
    /// With every knob unset this calls no setter on `session` (the self-test asserts it on a
    /// recording double, through this very function).
    func applyBeforeStart<S: LabClipboardSessionPort>(to session: S) {
        self.session = session
        let handler: (CRClipboardEvent) -> Void = { [weak self] event in
            let fields = LabClipboardEventFields(kind: event.kind, flags: event.flags, formatId: event.formatId)
            MainActor.assumeIsolated { self?.handle(fields, event: event) }
        }
        LabChannelKnobs.apply(LabChannelKnobs.plan(for: parsed), to: session, handler: handler)
    }

    /// One event. `event` is the object the session's calls are about (the `CRClipboardEvent`).
    func handle(_ fields: LabClipboardEventFields, event: AnyObject) {
        guard let session else { return }
        let teardown = session.labTeardownInitiated
        if teardown { counts.teardownEvents += 1 }
        switch fields.kind {
        case .ready where !teardown: counts.ready += 1
        case .remoteFormats where !teardown:
            counts.remoteFormats += 1
            if fields.flags & ClipboardRemoteFormats.remoteExcludedFlag != 0 { counts.remoteFormatsExcluded += 1 }
        case .remoteData where !teardown: counts.remoteData += 1
        case .dataRequest where !teardown: counts.dataRequests += 1
        default: break
        }
        switch LabChannelKnobs.decide(kind: fields.kind, teardown: teardown, offerEnabled: parsed.offer,
                                      offeredAlready: offeredAlready, formatId: fields.formatId) {
        case .none: break
        case .discard: session.labDiscard(event)
        case .announce(let format):
            let posted = session.labAnnounce(format)
            if format == LabChannelKnobs.unicodeTextFormat {
                if posted { counts.offerPosted += 1; offeredAlready = true; offerPostedAt = Date() } else { counts.offerRefused += 1 }
            } else {
                if posted { counts.initialEmptyPosted += 1 } else { counts.initialEmptyRefused += 1 }
            }
        case .respond(let withText):
            if let at = offerPostedAt, counts.offerToFirstRequestMs == nil {
                counts.offerToFirstRequestMs = Int(Date().timeIntervalSince(at) * 1000)
            }
            let posted = session.labRespond(to: event, bytes: withText ? LabChannelKnobs.offerBytes() : nil)
            if posted { counts.responsesPosted += 1 } else { counts.responsesRefused += 1 }
        }
    }

    /// The two readout lines (printed once, at the end of the run).
    func readoutLines(session: (any LabClipboardSessionPort)?) -> [String] {
        let bridge = LabChannelKnobs.bridgeCounters.map { session?.labCounter($0.counter) ?? 0 }
        return [
            LabChannelKnobs.clipboardReadout(knob: parsed.clipboard, offer: parsed.offer, counts: counts, bridge: bridge),
            LabChannelKnobs.audioReadout(knob: parsed.audio, sessionValue: session?.audioPlaybackMode),
        ]
    }
}

// MARK: - Self-test cases (run by WINDOW_SMOKE_SELFTEST=1 through main.swift)

/// Records every setter call (and every port call), so "untouched" means "no call", not "the
/// default value again". The getters of the two modes do not read what was set: a case reads the
/// record, never the property.
private final class LabChannelRecordingDouble: LabClipboardSessionPort {
    enum Call: Equatable {
        case mode(CRClipboardMode), limit(UInt), handler, audio(CRAudioPlaybackMode)
        case discard, announce(UInt32), respond(byteCount: Int?)
    }
    var calls: [Call] = []
    var teardown = false
    var refuses = false
    private var audioValue = CRAudioPlaybackMode.unmanaged
    private var handlerValue: ((CRClipboardEvent) -> Void)?
    var clipboardMode: CRClipboardMode { get { .unmanaged } set { calls.append(.mode(newValue)) } }
    var clipboardByteLimit: UInt { get { 0 } set { calls.append(.limit(newValue)) } }
    var clipboardEventHandler: ((CRClipboardEvent) -> Void)? { get { handlerValue } set { calls.append(.handler); handlerValue = newValue } }
    var audioPlaybackMode: CRAudioPlaybackMode { get { audioValue } set { calls.append(.audio(newValue)); audioValue = newValue } }
    var labTeardownInitiated: Bool { teardown }
    func labDiscard(_ event: AnyObject) { calls.append(.discard) }
    func labAnnounce(_ formatId: UInt32) -> Bool { calls.append(.announce(formatId)); return !refuses }
    func labRespond(to event: AnyObject, bytes: Data?) -> Bool { calls.append(.respond(byteCount: bytes?.count)); return !refuses }
    func labCounter(_ counter: CRClipboardCounter) -> UInt64 { UInt64(counter.rawValue) + 100 }
}

extension LabChannelKnobs {
    static func selfTestCases() -> [(Bool, String)] {
        var cases: [(Bool, String)] = []
        let unset = Parsed(clipboard: .unset, audio: .unset, offer: false)
        cases.append((
            parse(clipboard: nil, audio: nil, offer: nil) == .ok(unset)
                && parse(clipboard: "", audio: "", offer: "") == .ok(unset)
                && parse(clipboard: "on", audio: "off", offer: "1") == .ok(Parsed(clipboard: .on, audio: .off, offer: true))
                && parse(clipboard: "off", audio: "on", offer: "0") == .ok(Parsed(clipboard: .off, audio: .on, offer: false)),
            "labChannelKnobsParse: unset/empty = unset, off, on, offer 0/1"
        ))
        let badValues = ["ON", " on", "1", "yes", "true", "on ", "Off"]
        cases.append((
            badValues.allSatisfy { v in
                if case .invalid(let m) = parse(clipboard: v, audio: nil, offer: nil), m.hasPrefix("WINDOW_SMOKE_CLIPBOARD") { return true }
                return false
            } && badValues.allSatisfy { v in
                if case .invalid(let m) = parse(clipboard: nil, audio: v, offer: nil) { return m.hasPrefix("WINDOW_SMOKE_AUDIO") }
                return false
            },
            "labChannelKnobsRefuseOtherValues: any other spelling of either knob is refused, naming the variable"
        ))
        cases.append((
            ["2", "on", "yes", " 1"].allSatisfy { v in
                if case .invalid = parse(clipboard: "on", audio: nil, offer: v) { return true }
                return false
            } && [nil, "off"].allSatisfy { c in
                if case .invalid(let m) = parse(clipboard: c, audio: nil, offer: "1") { return m.contains("needs WINDOW_SMOKE_CLIPBOARD=on") }
                return false
            } && refusalExitCode != 0 && refusalExitCode != 1 && ![2, 3, 4, 77, 78].contains(refusalExitCode),
            "labChannelKnobsOfferCombination: offer must be 0/1, 1 only with clipboard on; own exit code"
        ))
        // B-1 (gate r1): the behaviour half goes through the real entry -- `applyBeforeStart`, which
        // main.swift calls before the first `-start` and before every cycle restart -- twice on the
        // same tally and double, once per call site.
        cases.append(contentsOf: MainActor.assumeIsolated { tallyCases(unset: unset) })
        cases.append((
            decide(kind: .remoteData, teardown: false, offerEnabled: false, offeredAlready: false, formatId: 0) == .discard
                && decide(kind: .remoteData, teardown: true, offerEnabled: true, offeredAlready: false, formatId: 0) == .discard
                && decide(kind: .ready, teardown: true, offerEnabled: true, offeredAlready: false, formatId: 0) == .none
                && decide(kind: .dataRequest, teardown: true, offerEnabled: true, offeredAlready: true, formatId: 13) == .none
                && decide(kind: .remoteFormats, teardown: false, offerEnabled: true, offeredAlready: false, formatId: 0) == .none,
            "labChannelRemoteDataIsDiscardedInTheCall: remote data is discarded, in teardown too; nothing else is posted in teardown"
        ))
        cases.append((
            decide(kind: .ready, teardown: false, offerEnabled: false, offeredAlready: false, formatId: 0) == .announce(0)
                && decide(kind: .ready, teardown: false, offerEnabled: true, offeredAlready: false, formatId: 0) == .announce(13)
                && decide(kind: .ready, teardown: false, offerEnabled: true, offeredAlready: true, formatId: 0) == .announce(0)
                && decide(kind: .dataRequest, teardown: false, offerEnabled: true, offeredAlready: true, formatId: 13) == .respond(withText: true)
                && decide(kind: .dataRequest, teardown: false, offerEnabled: true, offeredAlready: true, formatId: 1) == .respond(withText: false),
            "labChannelOfferOnlyWhenAsked: ready answers the empty initial list unless the offer knob is set and unspent; a request for 13 gets the fixed text, any other a failure"
        ))
        let bytes = offerBytes()
        cases.append((
            bytes == Data(ClipboardTextCodec.encodeUnicodeText(offerText).bytes) && bytes.count == offerText.utf8.count * 2 + 2
                && offerText.unicodeScalars.allSatisfy { $0.isASCII },
            "labChannelOfferBytesAreTheCoreEncoding: UTF-16LE of the fixed ASCII text plus NUL"
        ))
        var counts = Counts()
        counts.ready = 1; counts.offerPosted = 1; counts.dataRequests = 2; counts.offerToFirstRequestMs = 140
        let line = clipboardReadout(knob: .on, offer: true, counts: counts, bridge: Array(repeating: 7, count: 18))
        let noneLine = clipboardReadout(knob: .off, offer: false, counts: Counts(), bridge: [])
        let shape = "^\\[smoke-clip\\]( [a-z0-9-]+=([0-9]+|none|on|off))+$"
        let names = bridgeCounters.map { $0.name }
        cases.append((
            line.range(of: shape, options: .regularExpression) != nil && noneLine.range(of: shape, options: .regularExpression) != nil
                && bridgeCounters.count == 18 && Set(names).count == 18
                && line.components(separatedBy: " bridge-").count == 19 && line.contains(" offer-to-first-request-ms=140 ")
                && noneLine.contains(" offer-to-first-request-ms=none ") && !line.contains(offerText)
                && line.hasPrefix("[smoke-clip] knob=on offer=1 ready=1 initial-empty-posted=0")
                && clipboardReadout(knob: .unset, offer: false, counts: counts, bridge: []) == "[smoke-clip] knob=unset",
            "labChannelReadoutLineShape: fixed identifiers and numbers only, all 18 bridge counters, none for no request, unset carries the knob alone"
        ))
        cases.append((
            audioReadout(knob: .unset, sessionValue: .on) == "[smoke-audio] knob=unset"
                && audioReadout(knob: .on, sessionValue: .on) == "[smoke-audio] knob=on session=on"
                && audioReadout(knob: .off, sessionValue: .off) == "[smoke-audio] knob=off session=off"
                && audioReadout(knob: .on, sessionValue: .unmanaged) == "[smoke-audio] knob=on session=unset"
                && audioReadout(knob: .on, sessionValue: nil) == "[smoke-audio] knob=unset",
            "labChannelAudioReadoutLineShape: knob and the session's value read back"
        ))
        return cases
    }

    /// The cases that need the main actor: `LabClipboardTally` through its real entry points.
    @MainActor
    private static func tallyCases(unset: Parsed) -> [(Bool, String)] {
        var cases: [(Bool, String)] = []
        let limit = UInt(ClipboardLimits.defaultMaxBytes)
        func twice(_ parsed: Parsed) -> (LabClipboardTally, LabChannelRecordingDouble) {
            let tally = LabClipboardTally(parsed: parsed)
            let double = LabChannelRecordingDouble()
            tally.applyBeforeStart(to: double)   // the first `-start`
            tally.applyBeforeStart(to: double)   // a cycle restart
            return (tally, double)
        }
        let (unsetTally, unsetDouble) = twice(unset)
        cases.append((
            unsetDouble.calls.isEmpty
                && unsetTally.readoutLines(session: unsetDouble) == ["[smoke-clip] knob=unset", "[smoke-audio] knob=unset"]
                && unsetDouble.calls.isEmpty,
            "labChannelUnsetTouchesNothing: all knobs unset -> applyBeforeStart (first start and restart) calls no setter on the session double"
        ))
        let (_, onDouble) = twice(Parsed(clipboard: .on, audio: .on, offer: false))
        let onOnce: [LabChannelRecordingDouble.Call] = [.mode(.bidirectional), .limit(limit), .handler, .audio(.on)]
        cases.append((
            onDouble.calls == onOnce + onOnce,
            "labChannelOnSetsBidirectionalWithTheCoreLimit: on = bidirectional + MacdowsCore's limit + handler, audio on = On, written again at the restart"
        ))
        let (_, offDouble) = twice(Parsed(clipboard: .off, audio: .off, offer: false))
        let (_, audioOnly) = twice(Parsed(clipboard: .unset, audio: .on, offer: false))
        let (_, clipOnly) = twice(Parsed(clipboard: .off, audio: .unset, offer: false))
        cases.append((
            offDouble.calls == [.mode(.off), .audio(.off), .mode(.off), .audio(.off)]
                && audioOnly.calls == [.audio(.on), .audio(.on)] && clipOnly.calls == [.mode(.off), .mode(.off)],
            "labChannelOffIsOffNotOn: off writes Off for each and nothing else; one knob set touches only its own property"
        ))

        // I-2 (gate r1): the handler itself, driven on the double.
        let token = NSObject()
        func event(_ kind: CRClipboardEventKind, flags: UInt32 = 0, format: UInt32 = 0) -> LabClipboardEventFields {
            LabClipboardEventFields(kind: kind, flags: flags, formatId: format)
        }
        let (tally, port) = twice(Parsed(clipboard: .on, audio: .unset, offer: true))
        port.calls = []
        tally.handle(event(.ready), event: token)
        tally.handle(event(.ready), event: token)
        let afterReady = port.calls
        port.calls = []
        tally.handle(event(.remoteFormats, flags: 0x1), event: token)
        tally.handle(event(.remoteFormats, flags: 0x3), event: token)
        let afterFormats = port.calls
        tally.handle(event(.remoteData), event: token)
        let afterData = port.calls
        port.calls = []
        tally.handle(event(.dataRequest, format: unicodeTextFormat), event: token)
        tally.handle(event(.dataRequest, format: 1), event: token)
        let afterRequests = port.calls
        cases.append((
            afterReady == [.announce(unicodeTextFormat), .announce(0)] && afterFormats.isEmpty && afterData == [.discard]
                && afterRequests == [.respond(byteCount: offerBytes().count), .respond(byteCount: nil)]
                && tally.counts.ready == 2 && tally.counts.offerPosted == 1 && tally.counts.initialEmptyPosted == 1
                && tally.counts.remoteFormats == 2 && tally.counts.remoteFormatsExcluded == 1 && tally.counts.remoteData == 1
                && tally.counts.dataRequests == 2 && tally.counts.responsesPosted == 2 && tally.counts.offerToFirstRequestMs != nil
                && tally.counts.teardownEvents == 0,
            "labChannelHandlerCallsTheSession: offer once then the empty list, remote data discarded in the call, 13 gets the fixed text, any other format a failure"
        ))
        port.calls = []
        port.teardown = true
        for kind: CRClipboardEventKind in [.ready, .remoteFormats, .dataRequest, .remoteData] {
            tally.handle(event(kind, format: unicodeTextFormat), event: token)
        }
        cases.append((
            port.calls == [.discard] && tally.counts.teardownEvents == 4 && tally.counts.ready == 2
                && tally.counts.dataRequests == 2 && tally.counts.remoteData == 1,
            "labChannelTeardownOnlyDiscards: during teardown the handler discards remote data and posts nothing else"
        ))
        let (refusing, refusingPort) = twice(Parsed(clipboard: .on, audio: .unset, offer: true))
        refusingPort.refuses = true
        refusing.handle(event(.ready), event: token)
        refusing.handle(event(.dataRequest, format: unicodeTextFormat), event: token)
        refusingPort.refuses = false
        refusing.handle(event(.ready), event: token)
        cases.append((
            refusing.counts.offerRefused == 1 && refusing.counts.offerPosted == 1 && refusing.counts.responsesRefused == 1
                && refusing.counts.offerToFirstRequestMs == nil,
            "labChannelRefusedPostsAreCounted: a refused offer is retried at the next ready, a refused response counted"
        ))
        let lines = tally.readoutLines(session: port)
        cases.append((
            lines.count == 2 && lines[0].hasPrefix("[smoke-clip] knob=on offer=1 ready=2 ")
                && lines[0].hasSuffix(" bridge-stall-request-dropped=\(UInt64(CRClipboardCounter.stallRequestDropped.rawValue) + 100)")
                && lines[1] == "[smoke-audio] knob=unset",
            "labChannelReadoutReadsTheSession: the readout takes the bridge counters from the session it is given"
        ))
        let detached = LabClipboardTally(parsed: Parsed(clipboard: .on, audio: .unset, offer: true))
        detached.handle(event(.ready), event: token)
        cases.append((
            detached.counts == Counts(),
            "labChannelNoSessionNoEffect: before applyBeforeStart the handler does nothing"
        ))
        return cases
    }
}
