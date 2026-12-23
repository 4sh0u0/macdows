import Foundation
import Testing
@testable import ReplayDiffKit

/// `DiffReportSet.textReport()` rendered from hand-made values: no capture, no file, no shared state.
/// The other suites read the report with `contains`; this one holds whole outputs, so the blank-line
/// layout, the ordering of differences and the per-difference suffixes are pinned byte for byte.
@Suite("DiffReportSet text rendering")
struct ReportRenderingTests {
    /// A report with no difference unless `differences` says otherwise.
    static func report(
        _ differences: [Difference] = [],
        notes: [String] = [],
        baseline: String = "base",
        candidate: String = "cand",
        baselineEvents: Int = 3,
        candidateEvents: Int = 3
    ) -> DiffReport {
        DiffReport(
            baselineLabel: baseline,
            candidateLabel: candidate,
            baselineEventCount: baselineEvents,
            candidateEventCount: candidateEvents,
            differences: differences,
            notes: notes
        )
    }

    /// The lines joined the way `textReport()` joins them: a newline between, one at the end.
    static func text(_ lines: String...) -> String {
        lines.joined(separator: "\n") + "\n"
    }

    @Test("UNPAIRED lines: names sorted, one blank line before the first and none between the two")
    func unpairedLines() {
        let candidateOnly = DiffReportSet(reports: [Self.report()], unpairedCandidates: ["b.jsonl", "a.jsonl"])
        #expect(candidateOnly.textReport() == Self.text(
            "=== base -> cand ===",
            "  events: baseline 3, candidate 3",
            "  clean: no differences",
            "",
            "UNPAIRED (candidate side only): a.jsonl, b.jsonl",
            "",
            "=== totals ===",
            "  captures compared : 1",
            "  differences       : 0",
            "  regressions       : 0",
            "  expected (local)  : 0",
            "  verdict           : FAIL"
        ))

        let bothSides = DiffReportSet(
            reports: [Self.report()],
            unpairedBaselines: ["z.jsonl", "y.jsonl"],
            unpairedCandidates: ["b.jsonl"]
        )
        #expect(bothSides.textReport() == Self.text(
            "=== base -> cand ===",
            "  events: baseline 3, candidate 3",
            "  clean: no differences",
            "",
            "UNPAIRED (baseline side only): y.jsonl, z.jsonl",
            "UNPAIRED (candidate side only): b.jsonl",
            "",
            "=== totals ===",
            "  captures compared : 1",
            "  differences       : 0",
            "  regressions       : 0",
            "  expected (local)  : 0",
            "  verdict           : FAIL"
        ))
    }

    @Test("differences print by class, then baseline line, candidate line and field, with suffixes, detail and legend")
    func differenceOrderSuffixesAndLegend() {
        let differences = [
            Difference(diffClass: .knownLocalDifference, eventName: "SurfaceMap", baselineLine: 8,
                       detail: "cause: local scaling\nreference: note-1"),
            Difference(diffClass: .fieldValueChanged, eventName: "WindowCreate", field: "windowY",
                       baselineValue: "5", candidateValue: "6", baselineLine: 20, candidateLine: 20),
            Difference(diffClass: .fieldPresenceChanged, eventName: "WindowCreate", field: "windowX",
                       baselineValue: "1", baselineLine: 5, candidateLine: 5),
            Difference(diffClass: .fieldValueChanged, eventName: "WindowCreate", field: "windowZ",
                       baselineValue: "7", candidateValue: "8", baselineLine: 12, candidateLine: 11),
            Difference(diffClass: .fieldValueChanged, eventName: "WindowCreate", field: "windowWidth",
                       baselineValue: "800", candidateValue: "900", baselineLine: 12, candidateLine: 12),
            Difference(diffClass: .fieldValueChanged, eventName: "WindowCreate", field: "windowHeight",
                       baselineValue: "600", candidateValue: "700", baselineLine: 12, candidateLine: 12),
            Difference(diffClass: .unparsableLine, candidateLine: 7, detail: "line is not valid JSON"),
        ]
        let set = DiffReportSet(reports: [Self.report(differences, baselineEvents: 30, candidateEvents: 31)])
        #expect(set.textReport() == Self.text(
            "=== base -> cand ===",
            "  events: baseline 30, candidate 31",
            "  7 difference(s) [fieldValueChanged=4, fieldPresenceChanged=1, knownLocalDifference=1, unparsableLine=1]",
            "  [fieldValueChanged] WindowCreate.windowZ: 7 -> 8 (baseline line 12, candidate line 11)",
            "  [fieldValueChanged] WindowCreate.windowHeight: 600 -> 700 (baseline line 12, candidate line 12)",
            "  [fieldValueChanged] WindowCreate.windowWidth: 800 -> 900 (baseline line 12, candidate line 12)",
            "  [fieldValueChanged] WindowCreate.windowY: 5 -> 6 (baseline line 20, candidate line 20)",
            "  [fieldPresenceChanged] WindowCreate.windowX: 1 -> <absent> (baseline line 5, candidate line 5)",
            "  [knownLocalDifference](expected) SurfaceMap (baseline line 8)",
            "      cause: local scaling",
            "      reference: note-1",
            "  [unparsableLine] (candidate line 7)",
            "      line is not valid JSON",
            "",
            "=== totals ===",
            "  captures compared : 1",
            "  differences       : 7",
            "  regressions       : 6",
            "  expected (local)  : 1",
            "  verdict           : FAIL",
            "",
            "=== class legend ===",
            "  fieldValueChanged: \(DiffClass.fieldValueChanged.summary)",
            "  fieldPresenceChanged: \(DiffClass.fieldPresenceChanged.summary)",
            "  knownLocalDifference: \(DiffClass.knownLocalDifference.summary)",
            "  unparsableLine: \(DiffClass.unparsableLine.summary)"
        ))
    }

    @Test("clean reports: notes before the clean line, a blank line between reports, no legend, verdict PASS")
    func cleanReportsNotesAndSeparators() {
        let set = DiffReportSet(reports: [
            Self.report(notes: ["canonicalization: ordinal"]),
            Self.report(baseline: "base2", candidate: "cand2", baselineEvents: 4, candidateEvents: 4),
        ])
        #expect(set.textReport() == Self.text(
            "=== base -> cand ===",
            "  events: baseline 3, candidate 3",
            "  note: canonicalization: ordinal",
            "  clean: no differences",
            "",
            "=== base2 -> cand2 ===",
            "  events: baseline 4, candidate 4",
            "  clean: no differences",
            "",
            "=== totals ===",
            "  captures compared : 2",
            "  differences       : 0",
            "  regressions       : 0",
            "  expected (local)  : 0",
            "  verdict           : PASS"
        ))
    }
}
