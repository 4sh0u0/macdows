import Foundation
import Testing
@testable import ReplayDiffKit

/// W2 batch 2 (D10 noise-vocabulary/pairing review): **payload-anchored identity**, the
/// "real fix" the ordinal-shift-cascade limitation deferred here by name (the old
/// `SemanticDiffer` Known-limitations note, `Tools/replay-diff/README.md`, and
/// review-L5-r1 §a.4 all said: title-keyed where a title is present, W2 batch 2).
///
/// The mechanism under test: `window`-namespace handles whose stream carries a non-empty
/// `title` for them (any WindowCreate/WindowUpdate order, first non-empty title wins) are
/// canonicalized to a title-anchored token instead of a first-appearance ordinal — so an
/// extra or missing window EARLY in the stream no longer shifts every later window's
/// identity, **for windows whose title is unique**. Same-title duplicates disambiguate by
/// a per-side first-appearance `#k` — the ordinal mechanism reduced to the group, with
/// the group's residual cascade intact (review W2b-r1 F2). Untitled handles and the
/// `surface`/`notifyIcon` namespaces (no payload to anchor on) keep plain ordinals: the
/// cascade is *collapsed where a unique title exists*, not abolished —
/// `untitledResidualCascades` and `sameTitleGroupChangeRaisesNote` below pin the honest
/// residuals.
@Suite("W2b2 title-anchored identity collapses the ordinal-shift cascade")
struct TitleAnchoredIdentityTests {
    // MARK: - Fixture builders (fixtures live in Tests/, never samples/ — U7)

    static func windowCreate(tMs: Int, id: UInt32, title: String, width: Int = 320) -> String {
        """
        {"t_ms":\(tMs),"tid":"0x1f6be3540","ev":"WindowCreate","windowId":\(id),\
        "fieldFlags":13567,"windowOffsetX":0,"windowOffsetY":0,"windowWidth":\(width),\
        "windowHeight":240,"numVisibilityRects":1,"style":382664704,"styleEx":256,\
        "show":5,"title":"\(title)"}
        """
    }

    static func windowIcon(tMs: Int, id: UInt32) -> String {
        #"{"t_ms":\#(tMs),"tid":"0x1f6be3540","ev":"WindowIcon","windowId":\#(id)}"#
    }

    static func stream(_ lines: [String], label: String) -> ReplayStream {
        ReplayStream.parse(contents: lines.joined(separator: "\n") + "\n", label: label)
    }

    // MARK: - The documented experiment, titled variant

    /// The exact experiment the old limitation note measured (one extra WindowCreate,
    /// carrying a unique title, prepended to the real 145-line s3-multiapp capture): it
    /// used to yield 98 eventCountChanged findings and ~190 in total, all but one of them
    /// costume. With title anchoring it must collapse to the one finding that is real —
    /// the extra window itself — and the window-namespace cascade note must NOT fire (no
    /// un-anchored handle count changed: the extra window is uniquely titled, and the
    /// IME same-title group's membership is untouched).
    @Test("the documented titled-extra experiment collapses to exactly one real finding")
    func titledExperimentCollapses() throws {
        let url = try #require(PhaseSamples.url(named: "s3-multiapp"))
        let contents = try String(contentsOf: url, encoding: .utf8)
        var lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { lines.removeLast() }
        let extra = Self.windowCreate(tMs: 1, id: 11111, title: "Extra Head Window")
        let mutated = [lines[0], extra] + lines.dropFirst()

        let report = SemanticDiffer().diff(
            baseline: ReplayStream.parse(contents: contents, label: "s3"),
            candidate: ReplayStream.parse(contents: mutated.joined(separator: "\n") + "\n", label: "s3-plus-one")
        )
        #expect(report.differences.count == 1, "expected the cascade to collapse, got: \(report.differences.count)")
        let finding = try #require(report.differences.first)
        #expect(finding.diffClass == .eventCountChanged)
        #expect(finding.eventName == "WindowCreate")
        #expect(!report.notes.contains { $0.hasPrefix("CASCADE RISK") },
                "a uniquely-titled extra window must not raise the cascade note any more")
    }

    // MARK: - Identity theft at the head of a synthetic stream

    /// Baseline opens A then B (an icon lands on B); candidate opens a brand-new C first.
    /// Ordinal identity paired A-with-C and B-with-A and orphaned everything downstream;
    /// title anchoring must keep A↔A and B↔B (icon included) and report exactly the one
    /// genuinely-new window.
    @Test("a new titled window at the head no longer steals every later identity")
    func headInsertionDoesNotStealIdentity() throws {
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 101, title: "Alpha"),
            Self.windowCreate(tMs: 20, id: 202, title: "Beta"),
            Self.windowIcon(tMs: 30, id: 202),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 10, id: 555, title: "Gamma"),
            Self.windowCreate(tMs: 20, id: 666, title: "Alpha"),
            Self.windowCreate(tMs: 30, id: 777, title: "Beta"),
            Self.windowIcon(tMs: 40, id: 777),
        ], label: "cand")

        let report = SemanticDiffer().diff(baseline: baseline, candidate: candidate)
        #expect(report.differences.count == 1, "unexpected: \(report.differences)")
        let finding = try #require(report.differences.first)
        #expect(finding.diffClass == .eventCountChanged)
        #expect(finding.eventName == "WindowCreate")
    }

    // MARK: - Same-title disambiguation must stay observable

    /// Two windows sharing one title must not collapse into one identity. The fixture is
    /// deliberately asymmetric (review W2b-r1 F3 caught the symmetric version as
    /// unfailable — index-wise pairing inside one merged bucket reported zero either
    /// way): an icon sits on the SECOND same-title window in the baseline and on the
    /// FIRST in the candidate. Correct disambiguation reports the migration as two count
    /// findings (`window@Chrome#1` vs `window@Chrome`); a "just key on the title string"
    /// rewrite merges the bucket, pairs the icons, and reports zero — red here. Pairs
    /// 1:1 across sides only while the group's relative order is stable; per-side `#k`
    /// makes no cross-side promise beyond that (see the class doc's same-title residual).
    @Test("same-title windows stay distinct identities — an icon moving between them is reported")
    func sameTitleDisambiguation() {
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 101, title: "Chrome", width: 400),
            Self.windowCreate(tMs: 20, id: 202, title: "Chrome", width: 800),
            Self.windowIcon(tMs: 30, id: 202),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 10, id: 909, title: "Chrome", width: 400),
            Self.windowCreate(tMs: 20, id: 404, title: "Chrome", width: 800),
            Self.windowIcon(tMs: 30, id: 909),
        ], label: "cand")

        let report = SemanticDiffer().diff(baseline: baseline, candidate: candidate)
        let counts = report.differences.filter { $0.diffClass == .eventCountChanged }
        #expect(counts.count == 2, "unexpected: \(report.differences)")
        #expect(counts.allSatisfy { $0.eventName == "WindowIcon" })
    }

    /// Review W2b-r1 F1: a title that literally contains the disambiguator separator must
    /// not forge another window's token. Un-escaped, `Chrome#1` (a perfectly ordinary
    /// Windows title shape) collides with the second `Chrome`'s `window@Chrome#1`, the
    /// two handles merge into one bucket, and a real icon migration between them came
    /// back `PASS`/exit 0 — a silent false negative in a regression gate. With escaping
    /// the migration is reported.
    @Test("a title containing '#' cannot forge a disambiguated token")
    func titleWithHashDoesNotCollide() {
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 101, title: "Chrome", width: 400),
            Self.windowCreate(tMs: 20, id: 202, title: "Chrome", width: 800),
            Self.windowCreate(tMs: 30, id: 303, title: "Chrome#1", width: 640),
            Self.windowIcon(tMs: 40, id: 202),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 10, id: 901, title: "Chrome", width: 400),
            Self.windowCreate(tMs: 20, id: 902, title: "Chrome", width: 800),
            Self.windowCreate(tMs: 30, id: 903, title: "Chrome#1", width: 640),
            Self.windowIcon(tMs: 40, id: 903),
        ], label: "cand")

        let report = SemanticDiffer().diff(baseline: baseline, candidate: candidate)
        let counts = report.differences.filter { $0.diffClass == .eventCountChanged }
        #expect(counts.count == 2, "the icon moved between two REAL windows — must be reported: \(report.differences)")
        #expect(counts.allSatisfy { $0.eventName == "WindowIcon" })
    }

    /// Review W2b-r2 finding R2-2: the class doc and README quote **8** as the same-title
    /// group's only clean single-cause measurement (a pure creation-order swap: equal
    /// handle counts, no surface jitter, no note). Pinned against the real capture, same
    /// N-4 discipline as the untitled residual pins (3 within-class / 1 new-class since untitled
    /// anchoring step 3; 15 after step 2, 49 after step 1, 53 before).
    @Test("a two-line creation-order swap inside the same-title group measures exactly 8 findings, no note")
    func sameTitleGroupSwapMeasuresEight() throws {
        let url = try #require(PhaseSamples.url(named: "s3-multiapp"))
        let contents = try String(contentsOf: url, encoding: .utf8)
        var lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { lines.removeLast() }
        // The group's titles ride WindowUpdate events; `#k` is assigned at each HANDLE's
        // first appearance — its untitled WindowCreate — so the swap that shifts `k` is a
        // swap of the two earliest member CREATES, located via the titled updates.
        let memberIds = Set(lines.compactMap { line -> Substring? in
            guard line.contains(#""title":"Windows 输入体验""#),
                  let match = line.range(of: #""windowId":[0-9]+"#, options: .regularExpression)
            else { return nil }
            return line[match].dropFirst(#""windowId":"#.count)
        })
        #expect(memberIds.count == 5, "the documented IME-overlay group has five members, got \(memberIds.count)")
        let createIndexes = memberIds.compactMap { id in
            lines.firstIndex { $0.contains(#""ev":"WindowCreate""#) && $0.contains("\"windowId\":\(id),") }
        }.sorted()
        #expect(createIndexes.count == 5, "every member needs a WindowCreate, got \(createIndexes.count)")
        var mutated = lines
        mutated.swapAt(createIndexes[0], createIndexes[1])

        let report = SemanticDiffer().diff(
            baseline: ReplayStream.parse(contents: contents, label: "s3"),
            candidate: ReplayStream.parse(contents: mutated.joined(separator: "\n") + "\n", label: "s3-group-swap")
        )
        #expect(report.differences.count == 8, "the documented in-group swap measurement drifted: \(report.differences.count)")
        #expect(!report.notes.contains { $0.hasPrefix("CASCADE RISK") },
                "equal counts — count inequality is the note's only trigger")
    }

    /// Review W2b-r1 F6 / r2 R2-3: the redaction guard must not stay untested dead code.
    /// With `title` redacted, anchoring would copy the very value redaction hides into
    /// four unredacted identifier fields and every `identity …` line — so the prescan
    /// falls back to ordinals wholesale, and no report string may carry a title.
    @Test("redacting 'title' disables anchoring instead of leaking titles through tokens")
    func redactedTitleDisablesAnchoring() {
        var options = DifferOptions()
        options.fieldPolicy.redactedFields.insert("title")
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 101, title: "Chrome", width: 400),
            Self.windowCreate(tMs: 20, id: 202, title: "Chrome", width: 800),
            Self.windowIcon(tMs: 30, id: 202),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 10, id: 909, title: "Chrome", width: 400),
            Self.windowCreate(tMs: 20, id: 404, title: "Chrome", width: 800),
            Self.windowIcon(tMs: 30, id: 909),
        ], label: "cand")

        let report = SemanticDiffer(options: options).diff(baseline: baseline, candidate: candidate)
        // Position-keyed identity still reports the migration — the two windows differ in
        // width, so since untitled anchoring step 3 they are two payload classes
        // (`window+…+400x240#0` vs `window+…+800x240#0`; before step 3, `window#0` vs
        // `window#1`) — redaction costs anchoring quality, never detection.
        let counts = report.differences.filter { $0.diffClass == .eventCountChanged }
        #expect(counts.count == 2, "unexpected: \(report.differences)")
        for difference in report.differences {
            #expect(!difference.detail.contains("window@"), "anchored token leaked under redaction: \(difference.detail)")
            #expect(!difference.detail.contains("Chrome"), "title text leaked under redaction: \(difference.detail)")
        }
    }

    /// Review W2b-r1 F2: a same-title group's `#k` is a per-side first-appearance index —
    /// a membership change in the group shifts the other members' identities, which is a
    /// cascade, and the note must fire for it (the group's members count as un-anchored).
    @Test("a same-title group membership change raises the cascade note")
    func sameTitleGroupChangeRaisesNote() throws {
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 101, title: "IME", width: 400),
            Self.windowCreate(tMs: 20, id: 202, title: "IME", width: 800),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 5, id: 555, title: "IME", width: 320),
            Self.windowCreate(tMs: 10, id: 901, title: "IME", width: 400),
            Self.windowCreate(tMs: 20, id: 902, title: "IME", width: 800),
        ], label: "cand")

        let report = SemanticDiffer().diff(baseline: baseline, candidate: candidate)
        let cascade = try #require(report.notes.first { $0.hasPrefix("CASCADE RISK") })
        #expect(cascade.contains("`window`"))
        #expect(cascade.contains("3 distinct"))
        #expect(cascade.contains("baseline's 2"))
    }

    /// Prescan pin: a handle's first non-empty title is its anchor for the whole stream, so a
    /// later rename on a WindowUpdate does not re-anchor it and shows up as one field change.
    @Test("a later rename does not re-anchor a window: the first non-empty title wins")
    func firstNonEmptyTitleWins() {
        func update(tMs: Int, id: UInt32, title: String) -> String {
            """
            {"t_ms":\(tMs),"tid":"0x1f6be3540","ev":"WindowUpdate","windowId":\(id),\
            "fieldFlags":16777220,"windowOffsetX":0,"windowOffsetY":0,"windowWidth":0,\
            "windowHeight":0,"numVisibilityRects":0,"style":0,"styleEx":0,"show":0,\
            "title":"\(title)"}
            """
        }
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 101, title: "Alpha"),
            update(tMs: 20, id: 101, title: "Beta"),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 10, id: 202, title: "Alpha"),
            update(tMs: 20, id: 202, title: "Gamma"),
        ], label: "cand")

        let report = SemanticDiffer().diff(baseline: baseline, candidate: candidate)
        #expect(!report.differences.contains { $0.diffClass == .unparsableLine }, "\(report.differences)")
        #expect(report.differences.count == 1, "unexpected: \(report.differences)")
        let finding = report.differences.first
        #expect(finding?.diffClass == DiffClass.fieldValueChanged)
        #expect(finding?.eventName == "WindowUpdate")
        #expect(finding?.field == "title")
        #expect(finding?.baselineValue == "\"Beta\"")
        #expect(finding?.candidateValue == "\"Gamma\"")
    }

    /// Prescan pin: a whitespace-only title is judged empty after trimming, so the window keeps
    /// its untitled payload-class token and never becomes a title anchor.
    @Test("a whitespace-only title does not anchor: the window keeps its payload-class token")
    func whitespaceOnlyTitleDoesNotAnchor() {
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 101, title: " "),
            Self.windowIcon(tMs: 20, id: 101),
            Self.windowIcon(tMs: 30, id: 101),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 10, id: 202, title: " "),
            Self.windowIcon(tMs: 20, id: 202),
        ], label: "cand")

        let report = SemanticDiffer().diff(baseline: baseline, candidate: candidate)
        #expect(report.differences.count == 1, "unexpected: \(report.differences)")
        let finding = report.differences.first
        #expect(finding?.diffClass == DiffClass.eventCountChanged)
        #expect(finding?.eventName == "WindowIcon")
        #expect(finding?.detail == "identity windowId=\"window+382664704+256+320x240#0\"")
        #expect(finding?.detail.contains("window@") == false)
    }

    /// Prescan pin: emptiness is judged trimmed but the anchor keeps the title verbatim, so two
    /// titles that differ only in a trailing space stay two unique anchors, each paired by title.
    @Test("titles that differ only in whitespace stay distinct anchors")
    func titleAnchorKeepsWhitespaceVerbatim() {
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 101, title: "Doc"),
            Self.windowCreate(tMs: 20, id: 202, title: "Doc "),
            Self.windowIcon(tMs: 30, id: 202),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 10, id: 302, title: "Doc "),
            Self.windowCreate(tMs: 20, id: 301, title: "Doc"),
            Self.windowIcon(tMs: 30, id: 302),
        ], label: "cand")

        let report = SemanticDiffer().diff(baseline: baseline, candidate: candidate)
        #expect(!report.differences.contains { $0.diffClass == .unparsableLine }, "\(report.differences)")
        // The two creates swap places in the main lane; that order drift is not asserted here.
        #expect(!report.differences.contains { $0.diffClass == .eventCountChanged }, "\(report.differences)")
        #expect(!report.differences.contains { $0.diffClass == .fieldValueChanged }, "\(report.differences)")
    }

    /// Token-escape pin: `%` is escaped before `#`, so a title that literally spells the escaped
    /// form of another title (`Chrome%231` against `Chrome#1`) cannot forge that title's token.
    @Test("a title spelling another title's escaped form cannot forge its token")
    func percentInTitleCannotForgeEscapedToken() {
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 101, title: "Chrome#1", width: 400),
            Self.windowCreate(tMs: 20, id: 202, title: "Chrome%231", width: 800),
            Self.windowIcon(tMs: 30, id: 202),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 10, id: 901, title: "Chrome#1", width: 400),
            Self.windowCreate(tMs: 20, id: 902, title: "Chrome%231", width: 800),
            Self.windowIcon(tMs: 30, id: 901),
        ], label: "cand")

        let report = SemanticDiffer().diff(baseline: baseline, candidate: candidate)
        let counts = report.differences.filter { $0.diffClass == .eventCountChanged }
        #expect(counts.count == 2, "the icon moved between two distinct windows: \(report.differences)")
        #expect(counts.allSatisfy { $0.eventName == "WindowIcon" })
    }

    /// Prescan pin: the null handle 0 never enters the title map, so a titled window that shares
    /// its title only with handle 0 stays uniquely titled and raises no cascade note.
    @Test("a title on the null handle does not turn a unique title into a same-title group")
    func nullHandleTitleIsNotAnAnchor() {
        let baseline = Self.stream([
            Self.windowCreate(tMs: 10, id: 0, title: "Solo"),
            Self.windowCreate(tMs: 20, id: 101, title: "Solo"),
        ], label: "base")
        let candidate = Self.stream([
            Self.windowCreate(tMs: 10, id: 0, title: "Solo"),
        ], label: "cand")

        let report = SemanticDiffer().diff(baseline: baseline, candidate: candidate)
        #expect(report.differences.count == 1, "unexpected: \(report.differences)")
        #expect(!report.notes.contains { $0.hasPrefix("CASCADE RISK") }, "\(report.notes)")
    }

    // MARK: - The honest residual

    /// The same head-insertion experiment with an *untitled* extra window. Since untitled
    /// anchoring step 3 the outcome depends on the extra window's PAYLOAD CLASS: a window of a
    /// class the capture does not contain costs exactly one finding (itself); a window of an
    /// EXISTING class shifts that class's members — the residual the note keeps naming. Both
    /// halves are pinned against the real capture; if either moves, the note text and the
    /// README's Known-limitations section must move with it. History: 53 while the
    /// `0xFFFFFFFF` no-active-window constant was still ordinalised; 49 since untitled
    /// anchoring step 1 made it a constant (`IdentifierConstantTests`); **15** since step 2
    /// keyed untitled windows by WindowCreate order and moved never-created handles into the
    /// `window?` pool (`CreationOrderedIdentityTests`) — the extra head window still shifts
    /// every CREATED untitled window by one (that is the residual by construction), but the
    /// referenced-only handles no longer move with it (step 2 total 118 → 121: count 49 → 15,
    /// order 51 → 71, field 18 → 35 — re-paired events now report drift instead of counts).
    /// Step 1's per-class account, kept for the record: the
    /// synthetic experiment moved MonitoredDesktop 2 → 0 and WindowCreate 9 → 7 in this
    /// class — but this experiment carries the constant on BOTH sides, which is not the
    /// scenario step 1 targets, and its TOTAL rose 87 → 118 (eventOrderChanged 22 → 51, of
    /// which MonitoredDesktop 0 → 18 — the constant's occurrences now pair instead of being
    /// leftovers, so their positional drift is reported; WindowCreate fieldValueChanged
    /// 12 → 18 — all six from the injected synthetic window now MIS-pairing with a real
    /// untitled one and comparing payloads instead of being a leftover).
    /// The step's own measurement is the real frozen×re-record corpus, quoted in the class
    /// doc: 946 → 879. Step 3 (payload-class partition): the fixture builder's window is a class
    /// s3 does not contain, so that experiment collapses to **1**; the within-class residual is
    /// measured by cloning a member of an EXISTING class at the head, and its size depends on
    /// how distinguishable the class-mates are — so four classes are pinned, the two endpoints
    /// by count and the two by total (review untitled-step3-r1 I1: pinning only the mildest
    /// multi-member class read as if it were the residual): the 4-member 136x39 tray-helper
    /// class, **11 eventCountChanged / 34 findings**; the 5-member 0x0 class, **3 / 52**; two
    /// singleton classes, **1 / 24** and **3 / 64**. The note quotes the range 1–11 / 24–64.
    ///
    /// U-7 2x rebaseline (2026-09-21): this experiment deliberately keeps reading the
    /// RETIRED 1x capture, by path, gated on it still being present. Everything pinned
    /// below — the 145-line count, the four payload classes it clones (136x39, 0x0, 396x0),
    /// the 1–11 / 24–64 endpoints — is a MEASUREMENT of that corpus, and the runtime
    /// CASCADE-RISK note quotes those same endpoints verbatim. The 2x corpus has different
    /// classes (262x71 instead of 136x39, 2530x4 instead of 396x0) and 144 lines in s3, so
    /// re-pointing this at the new default would silently replace a measured claim with an
    /// unmeasured one and leave the note's quoted range unbacked. Re-measuring the cascade
    /// range on the 2x corpus and updating the note is a separate, reviewed change.
    @Test(
        "an untitled extra head window still cascades — the residual the note keeps naming (retired 1x corpus)",
        .enabled(if: PhaseSamples.legacy1xAvailable,
                 "the retired 1x capture directory is absent — the measured cascade residual cannot be re-checked")
    )
    func untitledResidualCascades() throws {
        let url = try #require(PhaseSamples.legacy1xURL(named: "s3-multiapp"))
        let contents = try String(contentsOf: url, encoding: .utf8)
        var lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { lines.removeLast() }
        // The prose (this suite's doc, the class doc, the README, the runtime note) names
        // a 145-line capture; the number stays pinned here, with the 15 it produces
        // (review W2b-r1 F4 — the pin rode the deleted 98-experiment test and must not
        // be lost with it).
        #expect(lines.count == 145, "the documented experiment names a 145-line capture, got \(lines.count)")
        let baseline = ReplayStream.parse(contents: contents, label: "s3")

        // (a) A window of a payload class the capture does NOT contain (the fixture builder's
        // 382664704/256/320x240): exactly one finding, the window itself. The note still fires
        // — the created pool grew by one — but nothing else moved.
        let newClass = SemanticDiffer().diff(
            baseline: baseline,
            candidate: ReplayStream.parse(
                contents: ([lines[0], Self.windowCreate(tMs: 1, id: 11111, title: "")] + lines.dropFirst()).joined(separator: "\n") + "\n",
                label: "s3-plus-new-class")
        )
        #expect(newClass.differences.filter { $0.diffClass == .eventCountChanged }.count == 1,
                "a new-class untitled window shifts nothing: \(newClass.differences.map(\.detail))")
        #expect(newClass.differences.count == 1, "unexpected: \(newClass.differences)")
        #expect(newClass.notes.contains { $0.hasPrefix("CASCADE RISK") })

        // (b) A window of an EXISTING class: clone that class's first untitled WindowCreate with a
        // fresh handle at the head; its class-mates shift by one. Four classes pinned — the
        // harshest and mildest multi-member classes by count, and the two singleton classes that
        // bound the total — so the range the note quotes is measured at both ends.
        func headInsertion(style: Int, styleEx: Int, width: Int, height: Int) throws -> (count: Int, total: Int, notes: [String]) {
            let member = try #require(lines.first {
                $0.contains("\"ev\":\"WindowCreate\"") && $0.contains("\"title\":\"\"")
                    && $0.contains("\"windowWidth\":\(width),\"windowHeight\":\(height)")
                    && $0.contains("\"style\":\(style),\"styleEx\":\(styleEx)")
            }, "s3-multiapp must still contain the \(width)x\(height) class this pin clones")
            let clone = member
                .replacingOccurrences(of: #""windowId":\d+"#, with: "\"windowId\":11111", options: .regularExpression)
                .replacingOccurrences(of: #""t_ms":\d+"#, with: "\"t_ms\":1", options: .regularExpression)
            #expect(clone != member)
            let report = SemanticDiffer().diff(
                baseline: baseline,
                candidate: ReplayStream.parse(contents: ([lines[0], clone] + lines.dropFirst()).joined(separator: "\n") + "\n",
                                              label: "s3-plus-\(width)x\(height)")
            )
            #expect(!report.differences.contains { $0.diffClass == .unparsableLine }, "\(report.differences)")
            return (report.differences.filter { $0.diffClass == .eventCountChanged }.count, report.differences.count, report.notes)
        }
        // Exact pins, per round-2 finding N-4's lesson (pin against the real capture the prose
        // names) — these are the numbers the CASCADE note quotes, so they must move together.
        let trayHelpers = try headInsertion(style: 2_148_204_544, styleEx: 134_217_864, width: 136, height: 39)
        #expect(trayHelpers.count == 11 && trayHelpers.total == 34,
                "the harshest within-class residual (4-member 136x39 class) drifted: \(trayHelpers.count) / \(trayHelpers.total)")
        let zeroByZero = try headInsertion(style: 2_147_483_648, styleEx: 134_217_856, width: 0, height: 0)
        #expect(zeroByZero.count == 3 && zeroByZero.total == 52,
                "the mildest multi-member residual (5-member 0x0 class) drifted: \(zeroByZero.count) / \(zeroByZero.total)")
        let strip = try headInsertion(style: 2_147_483_648, styleEx: 136, width: 396, height: 0)
        #expect(strip.count == 1 && strip.total == 24, "the lowest-total singleton class drifted: \(strip.count) / \(strip.total)")
        let desktopLike = try headInsertion(style: 2_147_483_648, styleEx: 134_217_864, width: 0, height: 0)
        #expect(desktopLike.count == 3 && desktopLike.total == 64, "the highest-total singleton class drifted: \(desktopLike.count) / \(desktopLike.total)")
        let note = try #require(trayHelpers.notes.first { $0.hasPrefix("CASCADE RISK") },
                                "an untitled handle-count change must still raise the note")
        #expect(note.contains("1–11 eventCountChanged / 24–64 findings"),
                "the note's quoted range must match the measured endpoints: \(note)")
    }
}
