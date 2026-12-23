import Foundation
import Testing
@testable import ReplayDiffKit

/// How `SemanticDiffer.diff(baseline:candidate:)` assembles one report: which side a parse failure
/// is charged to, an appended-key declaration on the baseline side, a substituted pair in the order
/// check, the notes, and the labels and event counts. Every stream is built in memory from
/// `CaptureFixture` and the literal lines below: no file, no shared mutable state.
@Suite("SemanticDiffer assembly of one report")
struct SemanticDifferAssemblyTests {
    // MARK: - Literal lines and options

    /// A `WindowIcon` whose `windowId` is a string, so MacdowsCore cannot decode the line.
    static let malformedLine = #"{"t_ms":2100,"tid":"0x1f6be3540","ev":"WindowIcon","windowId":"NOT-A-NUMBER"}"#

    /// An `ev` name MacdowsCore does not model.
    static let unmodelledLine = #"{"t_ms":2100,"tid":"0x1f6be3540","ev":"SomeFutureProbeEvent","someField":7}"#

    /// A titled `WindowCreate`. Two windows on one side need two different ids.
    static func titledCreate(tMs: Int, id: Int, title: String) -> String {
        """
        {"t_ms":\(tMs),"tid":"0x1f6be3540","ev":"WindowCreate","windowId":\(id),\
        "fieldFlags":13567,"windowOffsetX":0,"windowOffsetY":0,"windowWidth":320,\
        "windowHeight":240,"numVisibilityRects":1,"style":382664704,"styleEx":256,\
        "show":5,"title":"\(title)"}
        """
    }

    /// `CaptureFixture.baseline` with its plain surface map replaced by the scaled variant (same
    /// surface, same window, same mapped size) and moved to the head of the stream.
    static func scaledMapFirst() -> [String] {
        var lines = CaptureFixture.baseline
        lines.remove(at: CaptureFixture.Line.gfxMapSurfaceToWindow.rawValue)
        return [CaptureFixture.scaledMapLine(tMs: 905, targetWidth: 1600, targetHeight: 1200)] + lines
    }

    /// One appended-key declaration whose newer probe is on the BASELINE side, and nothing else.
    static func baselineSideDeclaration() -> DifferOptions {
        var options = DifferOptions()
        options.knownDifferenceTable = KnownDifferenceTable(newFieldDeclarations: [
            NewFieldDeclaration(
                eventName: "WindowCreate",
                side: .baseline,
                fields: ["clientOffsetX"],
                cause: "fixture cause",
                reference: "fixture ref"
            )
        ])
        return options
    }

    /// The scaled-map entry mirrored: the scaled variant is the baseline-side type.
    static func mirroredOptions() -> DifferOptions {
        var options = DifferOptions()
        options.knownDifferenceTable = KnownDifferenceTable(entries: [
            KnownDifferenceEntry(
                eventName: "GfxMapSurfaceToScaledWindow",
                expectedSide: .baseline,
                supersedes: "GfxMapSurfaceToWindow",
                newFields: ["targetWidth", "targetHeight"],
                cause: "fixture cause",
                reference: "fixture ref"
            )
        ])
        return options
    }

    // MARK: - Step 1: parse failures, per side

    @Test("a baseline line that does not parse is an unparsableLine finding charged to the baseline")
    func baselineParseFailureIsChargedToTheBaseline() {
        let baseline = CaptureFixture.stream(CaptureFixture.baseline + [Self.malformedLine], label: "bad-base")
        #expect(baseline.parseFailures.count == 1)
        let report = SemanticDiffer().diff(baseline: baseline, candidate: CaptureFixture.baselineStream())
        #expect(report.differences.count == 1, "unexpected: \(report.differences)")
        let finding = report.differences.first
        #expect(finding?.diffClass == .unparsableLine)
        #expect(finding?.baselineLine == 8)
        #expect(finding?.candidateLine == nil)
        #expect(finding?.eventName == nil)
        #expect(finding?.detail == "baseline: not a well-formed RailEvent")
        #expect(report.hasRegressions)
    }

    @Test("a candidate line that does not parse names the candidate side in its detail")
    func candidateParseFailureNamesTheCandidate() {
        let candidate = CaptureFixture.stream(CaptureFixture.baseline + [Self.malformedLine], label: "bad-cand")
        let report = SemanticDiffer().diff(baseline: CaptureFixture.baselineStream(), candidate: candidate)
        #expect(report.differences.count == 1, "unexpected: \(report.differences)")
        let finding = report.differences.first
        #expect(finding?.diffClass == .unparsableLine)
        #expect(finding?.candidateLine == 8)
        #expect(finding?.baselineLine == nil)
        #expect(finding?.detail == "candidate: not a well-formed RailEvent")
    }

    // MARK: - Steps 4 and 5: an appended-key declaration on the baseline side

    @Test("a baseline-side declaration exempts a key only the baseline carries and records it once")
    func baselineSideDeclarationExemptsABaselineOnlyKey() {
        let lines = CaptureFixture.addingNumber(
            CaptureFixture.baseline, on: .windowCreate, key: "clientOffsetX", value: 53
        )
        let report = SemanticDiffer(options: Self.baselineSideDeclaration()).diff(
            baseline: CaptureFixture.stream(lines, label: "newer-base"),
            candidate: CaptureFixture.baselineStream()
        )
        #expect(report.differences.count == 1, "unexpected: \(report.differences)")
        let record = report.differences.first
        #expect(record?.diffClass == .knownLocalDifference)
        #expect(record?.severity == .expected)
        #expect(record?.eventName == "WindowCreate")
        #expect(record?.field == "clientOffsetX")
        #expect(record?.baselineValue == "present on 1 matched event(s)")
        #expect(record?.candidateValue == "<absent>")
        #expect(!report.hasRegressions)
    }

    @Test("the declaration record counts the matched pairs, not the pairs that carried the key")
    func declarationDetailCountsMatchedPairsNotHits() {
        let alpha = Self.titledCreate(tMs: 10, id: 2001, title: "Alpha")
        let beta = Self.titledCreate(tMs: 20, id: 2002, title: "Beta")
        let alphaWithKey = String(alpha.dropLast()) + ",\"clientOffsetX\":53}"
        let report = SemanticDiffer(options: Self.baselineSideDeclaration()).diff(
            baseline: CaptureFixture.stream([alphaWithKey, beta], label: "two-base"),
            candidate: CaptureFixture.stream([alpha, beta], label: "two-cand")
        )
        #expect(report.differences.count == 1, "unexpected: \(report.differences)")
        let record = report.differences.first
        #expect(record?.baselineValue == "present on 1 matched event(s)")
        #expect(record?.detail.contains("these 2 matched event(s)") == true)
        #expect(record?.detail.contains("fixture cause") == true)
        #expect(record?.detail.hasSuffix(" [fixture ref]") == true)
    }

    // MARK: - Step 6: the substituted pair is order-checked

    @Test("a scaled map hoisted to the head is an order finding although it substitutes the plain map")
    func substitutedPairEntersTheOrderCheck() {
        let report = SemanticDiffer().diff(
            baseline: CaptureFixture.baselineStream(),
            candidate: CaptureFixture.stream(Self.scaledMapFirst(), label: "scaled-first")
        )
        #expect(report.differences.count == 5, "unexpected: \(report.differences)")
        #expect(report.differences.filter { $0.diffClass == .knownLocalDifference }.count == 4)
        let moved = report.differences.filter { $0.diffClass == .eventOrderChanged }
        #expect(moved.count == 1)
        #expect(moved.first?.eventName == "GfxMapSurfaceToWindow")
        #expect(moved.first?.baselineLine == 5)
        #expect(moved.first?.candidateLine == 1)
        #expect(moved.first?.detail == "moved 4 matched position(s) across lanes, tolerance is 2")
        #expect(report.hasRegressions)
    }

    @Test("mirror: with the scaled variant on the baseline side the substituted pair is still order-checked")
    func mirroredSubstitutedPairEntersTheOrderCheck() {
        let report = SemanticDiffer(options: Self.mirroredOptions()).diff(
            baseline: CaptureFixture.stream(Self.scaledMapFirst(), label: "scaled-first-base"),
            candidate: CaptureFixture.baselineStream()
        )
        #expect(report.differences.count == 5, "unexpected: \(report.differences)")
        #expect(report.differences.filter { $0.diffClass == .knownLocalDifference }.count == 4)
        let moved = report.differences.filter { $0.diffClass == .eventOrderChanged }
        #expect(moved.count == 1)
        #expect(moved.first?.eventName == "GfxMapSurfaceToScaledWindow")
        #expect(moved.first?.baselineLine == 1)
        #expect(moved.first?.candidateLine == 5)
    }

    // MARK: - Notes

    @Test("default notes name the canonicalized namespaces, the ignored fields and both tolerances")
    func notesStateCanonicalizationOnAndIgnoredFields() {
        let fixture = CaptureFixture.baselineStream()
        let report = SemanticDiffer().diff(baseline: fixture, candidate: fixture)
        let onPrefix = "identifier canonicalization ON for namespaces [notifyIcon, surface, window]"
        #expect(report.notes.contains { $0.hasPrefix(onPrefix) })
        let ignored: String = "ignored fields: [sinceConnectMs, t_ms, tid];"
            + " order tolerance: 2 matched position(s) across lanes, 0 within a lane"
        #expect(report.notes.contains(ignored))
    }

    @Test("with canonicalization off the notes say raw handle values are compared literally")
    func notesStateCanonicalizationOff() {
        var options = DifferOptions()
        options.canonicalizeIdentifiers = false
        let fixture = CaptureFixture.baselineStream()
        let report = SemanticDiffer(options: options).diff(baseline: fixture, candidate: fixture)
        let off = "identifier canonicalization OFF \u{2014} raw handle values are compared literally"
        #expect(report.notes.contains(off))
        #expect(!report.notes.contains { $0.hasPrefix("identifier canonicalization ON") })
    }

    @Test("the table note counts its entries in the right grammatical number")
    func notesCountTableEntriesInTheRightNumber() {
        let fixture = CaptureFixture.baselineStream()
        let preSeeded = SemanticDiffer().diff(baseline: fixture, candidate: fixture)
        let three: String = "known-difference table (3 entries): GfxCapsAdvertise expected on candidate;"
            + " GfxCapsConfirm expected on candidate;"
            + " GfxMapSurfaceToScaledWindow expected on candidate, supersedes GfxMapSurfaceToWindow"
        #expect(preSeeded.notes.contains(three))
        var options = DifferOptions()
        options.knownDifferenceTable = KnownDifferenceTable(entries: [
            KnownDifferenceEntry(
                eventName: "WindowDelete", expectedSide: .candidate, cause: "fixture cause", reference: "fixture ref"
            )
        ])
        let single = SemanticDiffer(options: options).diff(baseline: fixture, candidate: fixture)
        #expect(single.notes.contains("known-difference table (1 entry): WindowDelete expected on candidate"))
    }

    @Test("an event name MacdowsCore does not model is noted whichever side carries it")
    func notesNameUnmodelledEventsFromEitherSide() {
        let fixture = CaptureFixture.baselineStream()
        let withFuture = CaptureFixture.stream(CaptureFixture.baseline + [Self.unmodelledLine], label: "future")
        let note: String = "event names MacdowsCore does not model yet (compared structurally, not a difference): "
            + "SomeFutureProbeEvent"
        let onCandidate = SemanticDiffer().diff(baseline: fixture, candidate: withFuture)
        #expect(onCandidate.notes.contains(note))
        let onBaseline = SemanticDiffer().diff(baseline: withFuture, candidate: fixture)
        #expect(onBaseline.notes.contains(note))
    }

    // MARK: - Report header

    @Test("the report carries each side's own label and event count")
    func reportCarriesEachSidesLabelAndEventCount() {
        let candidateLines = CaptureFixture.inserting(
            CaptureFixture.baseline,
            [CaptureFixture.windowDeleteLine],
            atIndex: CaptureFixture.Line.postDisconnect.rawValue
        )
        let report = SemanticDiffer().diff(
            baseline: CaptureFixture.baselineStream(label: "lbl-base"),
            candidate: CaptureFixture.stream(candidateLines, label: "lbl-cand")
        )
        #expect(report.baselineLabel == "lbl-base")
        #expect(report.candidateLabel == "lbl-cand")
        #expect(report.baselineEventCount == 7)
        #expect(report.candidateEventCount == 8)
    }

    @Test("a line that does not parse is not counted as an event")
    func eventCountExcludesParseFailures() {
        let baseline = CaptureFixture.stream(CaptureFixture.baseline + [Self.malformedLine], label: "bad-base")
        let report = SemanticDiffer().diff(baseline: baseline, candidate: CaptureFixture.baselineStream())
        #expect(report.baselineEventCount == 7)
        #expect(report.candidateEventCount == 7)
    }

    // MARK: - Defaults

    @Test("by default a long rendered value is cut and carries its full length")
    func defaultValueCapTruncatesARenderedValue() {
        let longA = String(repeating: "a", count: 130)
        let longB = String(repeating: "b", count: 130)
        let baseline = CaptureFixture.baseline.map { $0.replacingOccurrences(of: "\"rdpdr\"", with: "\"\(longA)\"") }
        let candidate = CaptureFixture.baseline.map { $0.replacingOccurrences(of: "\"rdpdr\"", with: "\"\(longB)\"") }
        let report = SemanticDiffer().diff(
            baseline: CaptureFixture.stream(baseline, label: "long-a"),
            candidate: CaptureFixture.stream(candidate, label: "long-b")
        )
        #expect(report.differences.count == 1, "unexpected: \(report.differences)")
        let changed = report.differences.first
        let cutA: String = "\"" + String(repeating: "a", count: 119) + "\u{2026}(132 chars)"
        let cutB: String = "\"" + String(repeating: "b", count: 119) + "\u{2026}(132 chars)"
        #expect(changed?.diffClass == .fieldValueChanged)
        #expect(changed?.field == "name")
        #expect(changed?.baselineValue == cutA)
        #expect(changed?.candidateValue == cutB)
    }

    @Test("an unmodelled name that starts with Server is ambiguous, not on the server lane")
    func unmodelledServerNameIsAmbiguous() {
        #expect(EventLane.lane(forEventName: "ServerSomethingNew", isModelled: false) == .ambiguous)
    }
}
