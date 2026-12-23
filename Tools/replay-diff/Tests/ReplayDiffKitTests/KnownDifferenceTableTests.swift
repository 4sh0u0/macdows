import Foundation
import Testing
@testable import ReplayDiffKit

/// `KnownDifferenceTable` merging, the initializer's handling of two declarations with one event name,
/// the hand-written entry decoder and the file loader, all from tables built in the test itself:
/// nothing here reads a shipped table file or a sample capture.
@Suite("KnownDifferenceTable merging, decoding and loading")
struct KnownDifferenceTableTests {
    @Test("merging lets a right-hand entry replace a pre-seeded entry with the same event name")
    func mergingRightHandEntryReplacesPreSeededEntry() {
        let other = KnownDifferenceTable(entries: [
            KnownDifferenceEntry(
                eventName: "GfxCapsAdvertise", expectedSide: .baseline,
                cause: "right-hand", reference: "unit test"
            )
        ])
        let merged = KnownDifferenceTable.preSeeded.merging(other)
        #expect(merged.entries.count == 3)
        #expect(merged.entries["GfxCapsAdvertise"]?.cause == "right-hand")
        #expect(merged.explanation(for: "GfxCapsAdvertise", presentOnlyOn: .candidate) == nil)
        #expect(merged.explanation(for: "GfxCapsAdvertise", presentOnlyOn: .baseline) != nil)
        #expect(merged.entries["GfxCapsConfirm"]?.expectedSide == .candidate)
    }

    @Test("merging lets a right-hand declaration replace a pre-seeded declaration with the same event name")
    func mergingRightHandDeclarationReplacesPreSeededDeclaration() {
        let other = KnownDifferenceTable(newFieldDeclarations: [
            NewFieldDeclaration(eventName: "WindowCreate", side: .baseline, fields: ["k"], cause: "c", reference: "r")
        ])
        let merged = KnownDifferenceTable.preSeeded.merging(other)
        #expect(merged.newFieldDeclarations.count == 2)
        #expect(merged.newFieldDeclaration(for: "WindowCreate")?.fields == ["k"])
        #expect(merged.newFieldDeclaration(for: "WindowCreate")?.side == .baseline)
        #expect(merged.newFieldDeclaration(for: "WindowUpdate")?.fields.count == 8)
        #expect(merged.entries.count == 3)
    }

    @Test("the initializer keeps the last of two declarations with the same event name")
    func initializerKeepsTheLastOfTwoDeclarations() {
        let table = KnownDifferenceTable(newFieldDeclarations: [
            NewFieldDeclaration(eventName: "X", side: .candidate, fields: ["a"], cause: "first", reference: "r"),
            NewFieldDeclaration(eventName: "X", side: .candidate, fields: ["b"], cause: "second", reference: "r"),
        ])
        #expect(table.newFieldDeclarations.count == 1)
        #expect(table.newFieldDeclaration(for: "X")?.fields == ["b"])
        #expect(table.newFieldDeclaration(for: "X")?.cause == "second")
        #expect(table.entries.isEmpty)
    }

    @Test("an entry decodes supersedes and newFields when present and defaults them when absent")
    func entryDecodesTheOptionalKeys() throws {
        let full = #"{"eventName":"X","expectedSide":"candidate","supersedes":"Y","#
            + #""newFields":["a","b"],"cause":"c","reference":"r"}"#
        let entry = try JSONDecoder().decode(KnownDifferenceEntry.self, from: Data(full.utf8))
        #expect(entry.eventName == "X")
        #expect(entry.expectedSide == .candidate)
        #expect(entry.supersedes == "Y")
        #expect(entry.newFields == ["a", "b"])
        #expect(entry.cause == "c")
        #expect(entry.reference == "r")

        let bare = #"{"eventName":"X","expectedSide":"candidate","cause":"c","reference":"r"}"#
        let bareEntry = try JSONDecoder().decode(KnownDifferenceEntry.self, from: Data(bare.utf8))
        #expect(bareEntry.supersedes == nil)
        #expect(bareEntry.newFields == [])
    }

    @Test("an entry without cause or without reference does not decode")
    func entryWithoutCauseOrReferenceDoesNotDecode() {
        let noCause = #"{"eventName":"X","expectedSide":"candidate","reference":"r"}"#
        let noReference = #"{"eventName":"X","expectedSide":"candidate","cause":"c"}"#
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(KnownDifferenceEntry.self, from: Data(noCause.utf8))
        }
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(KnownDifferenceEntry.self, from: Data(noReference.utf8))
        }
    }

    @Test("a loaded table carries its entries and no appended-key declarations")
    func loadedTableCarriesNoDeclarations() throws {
        let root = try TemporaryDirectory()
        let file = root.url.appendingPathComponent("table.json")
        try #"[{"eventName":"X","expectedSide":"candidate","cause":"c","reference":"r"}]"#
            .write(to: file, atomically: true, encoding: .utf8)
        let table = try KnownDifferenceTable.load(fromJSONAt: file)
        #expect(table.entries.count == 1)
        #expect(table.entries["X"]?.expectedSide == .candidate)
        #expect(table.newFieldDeclarations.isEmpty)
        #expect(table.newFieldDeclaration(for: "WindowCreate") == nil)
    }
}
