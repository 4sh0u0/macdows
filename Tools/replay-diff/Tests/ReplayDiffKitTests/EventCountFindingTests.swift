import Foundation
import Testing
@testable import ReplayDiffKit

/// What an `eventCountChanged` finding says about the bucket it reports: both occurrence counts,
/// the line each side points at, and the identity text. The identity is capped for display at
/// `DifferOptions.maxValueLength`; the bucket key itself is never cut. In-memory streams only.
@Suite("eventCountChanged finding attribution")
struct EventCountFindingTests {
    static func countFindings(
        baseline: [String], candidate: [String], options: DifferOptions = DifferOptions()
    ) -> [Difference] {
        let report = SemanticDiffer(options: options).diff(
            baseline: TitleAnchoredIdentityTests.stream(baseline, label: "baseline"),
            candidate: TitleAnchoredIdentityTests.stream(candidate, label: "candidate")
        )
        return report.differences.filter { $0.diffClass == .eventCountChanged }
    }

    /// One titled window with two icons on the baseline side and one on the candidate side; the
    /// returned key is the identity string `match` buckets the icons under.
    static func titledIconFindings(titleLength: Int, maxValueLength: Int = 120) -> (key: String, findings: [Difference]) {
        let title = String(repeating: "W", count: titleLength)
        let create = TitleAnchoredIdentityTests.windowCreate(tMs: 10, id: 101, title: title)
        let findings = countFindings(
            baseline: [create, TitleAnchoredIdentityTests.windowIcon(tMs: 11, id: 101),
                       TitleAnchoredIdentityTests.windowIcon(tMs: 12, id: 101)],
            candidate: [create, TitleAnchoredIdentityTests.windowIcon(tMs: 11, id: 101)],
            options: DifferOptions(maxValueLength: maxValueLength)
        )
        return ("windowId=\"window@\(title)\"", findings)
    }

    @Test("the finding carries both counts, the first unpaired line and the shorter side's first line")
    func countsAndLines() throws {
        let a: UInt32 = 197_612
        let create = ClassPartitionedIdentityTests.create(10, a)
        let icon = { (tMs: Int) in TitleAnchoredIdentityTests.windowIcon(tMs: tMs, id: a) }
        let findings = Self.countFindings(
            baseline: [create, icon(11), icon(12), icon(13)],
            candidate: [create, icon(11), icon(12)]
        )
        #expect(findings.count == 1, "\(findings)")
        let only = try #require(findings.first)
        #expect(only.eventName == "WindowIcon")
        #expect(only.baselineValue == "3 occurrence(s)")
        #expect(only.candidateValue == "2 occurrence(s)")
        #expect(only.baselineLine == 4)
        #expect(only.candidateLine == 2)
        #expect(only.detail == "identity windowId=\"\(ClassPartitionedIdentityTests.classToken320)#0\"")
    }

    @Test("an identity one character past the cap is cut at the cap and states its full length")
    func identityPastTheCapIsCut() throws {
        let (key, findings) = Self.titledIconFindings(titleLength: 103)
        #expect(key.count == 121)
        #expect(findings.count == 1, "\(findings)")
        let only = try #require(findings.first)
        #expect(only.detail == "identity " + String(key.prefix(120)) + "\u{2026}(121 chars)")
    }

    @Test("an identity exactly at the cap is shown whole")
    func identityAtTheCapIsWhole() throws {
        let (key, findings) = Self.titledIconFindings(titleLength: 102)
        #expect(key.count == 120)
        #expect(findings.count == 1, "\(findings)")
        let only = try #require(findings.first)
        #expect(only.detail == "identity " + key)
    }

    @Test("a disabled cap shows a long identity whole")
    func disabledCapShowsTheIdentityWhole() throws {
        let (key, findings) = Self.titledIconFindings(titleLength: 103, maxValueLength: 0)
        #expect(key.count == 121)
        #expect(findings.count == 1, "\(findings)")
        let only = try #require(findings.first)
        #expect(only.detail == "identity " + key)
    }

    @Test("an event with no identifier field is counted under the dash identity")
    func noIdentifierFieldReadsAsDash() throws {
        let preConnect = { (tMs: Int) in #"{"t_ms":\#(tMs),"tid":"0x1f6be3540","ev":"PreConnect"}"# }
        let findings = Self.countFindings(baseline: [preConnect(0), preConnect(5)], candidate: [preConnect(0)])
        #expect(findings.count == 1, "\(findings)")
        let only = try #require(findings.first)
        #expect(only.eventName == "PreConnect")
        #expect(only.detail == "identity -")
    }
}
