import Foundation
import MacdowsCore
import Testing

// UI slice ①: host records (ADR-0024 D-3′ `pinned`, D-6 recent log) and the keychain-side host
// operations (UI-1 spec §5.1 ④ Remove order, §5.3 preset edits), offline with the store doubles.

@MainActor
@Suite("UI slice ① — HostRecordStore")
struct HostRecordStoreTests {
    static func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("macdows-hosts-\(UUID().uuidString).json")
    }

    @Test("records round-trip through the JSON file, which carries no password and no fingerprint field")
    func roundTrip() throws {
        let url = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HostRecordStore(fileURL: url)
        let record = HostRecord(displayName: "Office PC", address: "workstation.example", userName: "user")
        store.upsert(record)
        store.setPinned(true, for: record.id)
        let reread = HostRecordStore(fileURL: url)
        #expect(reread.records.count == 1)
        #expect(reread.records.first?.id == record.id)
        #expect(reread.records.first?.pinned == true)
        let text = try String(contentsOf: url, encoding: .utf8)
        for forbidden in ["\"password\"", "sha256", "expected", "fingerprint", "secret"] {
            #expect(!text.lowercased().contains(forbidden), "\(forbidden)")
        }
        #expect(text.contains("\"remembersPassword\""), "only the Remember choice, never the password")
    }

    @Test("the recent log keeps the newest 20 rows per host (ADR-0024 D-6)")
    func recentLimit() {
        let store = HostRecordStore(fileURL: nil)
        let record = HostRecord(displayName: "", address: "192.0.2.10", userName: "user")
        store.upsert(record)
        for index in 0..<25 {
            store.note(.connected, for: record.id, at: Date(timeIntervalSince1970: TimeInterval(index)))
        }
        let recent = store.record(record.id)?.recent ?? []
        #expect(recent.count == HostRecord.recentLimit)
        #expect(recent.first?.date == Date(timeIntervalSince1970: 24), "newest first")
    }

    @Test("after Reset All Pins every record is unpinned and each pinned one logs the reset (ADR-0024 D-6)")
    func resetUnpinsEveryRecord() {
        let store = HostRecordStore(fileURL: nil)
        let pinned = HostRecord(displayName: "A", address: "a.example", userName: "u", pinned: true)
        let unpinned = HostRecord(displayName: "B", address: "b.example", userName: "u")
        store.upsert(pinned)
        store.upsert(unpinned)
        store.noteAllPinsReset()
        #expect(store.records.allSatisfy { !$0.pinned })
        #expect(store.record(pinned.id)?.recent.first?.event == .allPinsReset)
        #expect(store.record(unpinned.id)?.recent.isEmpty == true)
    }
}

@Suite("UI slice ① — HostActions (keychain side of Remove / Save / Reset)")
struct HostActionsTests {
    @Test("Remove deletes the pin first, then the credential; the record is the caller's last step")
    func removeOrder() {
        let credentials = InMemoryCredentialStore()
        let pins = InMemoryPinStore()
        let host = HostID()
        try? credentials.save(SessionSecret(bytes: [1, 2]), for: host, displayName: "PC")
        pins.seed(PinRecord(sha256: TestFingerprints.a), for: host)
        let actions = HostActions(credentials: credentials, pins: pins)
        #expect((try? actions.removeKeychainItems(for: host).get()) != nil)
        #expect(pins.records[host] == nil)
        #expect(!credentials.has(host))
    }

    @Test("a failed pin delete stops Remove before the credential is touched")
    func removeStopsAtPin() {
        let credentials = InMemoryCredentialStore()
        let pins = InMemoryPinStore()
        pins.deleteFailure = -25293
        let host = HostID()
        try? credentials.save(SessionSecret(bytes: [1]), for: host, displayName: "PC")
        let result = HostActions(credentials: credentials, pins: pins).removeKeychainItems(for: host)
        guard case .failure(.pin(status: -25293)) = result else { Issue.record("\(result)"); return }
        #expect(credentials.deleteCount == 0)
        #expect(credentials.has(host))
    }

    @Test("a failed credential delete is reported (the record then stays)")
    func removeStopsAtCredential() {
        let credentials = InMemoryCredentialStore()
        credentials.deleteFailure = -25293
        let result = HostActions(credentials: credentials, pins: InMemoryPinStore()).removeKeychainItems(for: HostID())
        guard case .failure(.credential(status: -25293)) = result else { Issue.record("\(result)"); return }
    }

    @MainActor
    @Test("HostOperations.remove keeps the record when the keychain half fails, and removes it otherwise")
    func removeRecordOnlyOnSuccess() async {
        let store = HostRecordStore(fileURL: nil)
        let record = HostRecord(displayName: "A", address: "a.example", userName: "u")
        store.upsert(record)
        let failingPins = InMemoryPinStore()
        failingPins.deleteFailure = -1
        let failed = await HostOperations.remove(record.id, actions: HostActions(credentials: InMemoryCredentialStore(), pins: failingPins), store: store)
        #expect(failed != nil)
        #expect(store.record(record.id) != nil)
        let ok = await HostOperations.remove(record.id, actions: HostActions(credentials: InMemoryCredentialStore(), pins: InMemoryPinStore()), store: store)
        #expect(ok == nil)
        #expect(store.record(record.id) == nil)
    }

    @Test("Save: Remember off deletes a saved password; a typed password with Remember on is saved and then wiped")
    func editorCredential() {
        let credentials = InMemoryCredentialStore()
        let pins = InMemoryPinStore()
        let host = HostID()
        let actions = HostActions(credentials: credentials, pins: pins)
        let typed = SessionSecret(bytes: Array("pw".utf8))
        #expect(actions.applyEditorChanges(.init(host: host, displayName: "PC", newPassword: typed, remember: true, expected: nil)).isEmpty)
        #expect(credentials.has(host))
        #expect(typed.isWiped)
        #expect(actions.applyEditorChanges(.init(host: host, displayName: "PC", newPassword: nil, remember: false, expected: nil)).isEmpty)
        #expect(!credentials.has(host))
    }

    @Test("Save: a preset edit goes through setExpected and never touches the pin; an unreadable pin item is reported, not overwritten")
    func editorPreset() {
        let pins = InMemoryPinStore()
        let host = HostID()
        pins.seed(PinRecord(sha256: TestFingerprints.a, source: .trusted), for: host)
        let actions = HostActions(credentials: InMemoryCredentialStore(), pins: pins)
        #expect(actions.applyEditorChanges(.init(host: host, displayName: "PC", newPassword: nil, remember: true, expected: .some(TestFingerprints.b))).isEmpty)
        #expect(pins.records[host]?.sha256 == TestFingerprints.a)
        #expect(pins.records[host]?.expected == TestFingerprints.b)
        pins.unreadable = [host]
        let failures = actions.applyEditorChanges(.init(host: host, displayName: "PC", newPassword: nil, remember: true, expected: .some(nil)))
        #expect(failures.presetStatus != nil)
        pins.unreadable = []
        #expect(pins.records[host]?.expected == TestFingerprints.b)
    }

    @Test("ADR-0027 D-3: an address or port change clears the pin and keeps the preset; with no preset the item is deleted")
    func editorClearPinKeepsPreset() {
        let pins = InMemoryPinStore()
        let actions = HostActions(credentials: InMemoryCredentialStore(), pins: pins)
        let withPreset = HostID()
        pins.seed(PinRecord(sha256: TestFingerprints.a, expected: TestFingerprints.b, pinnedAt: Date(), source: .trusted,
                            subject: "CN=pc", issuer: "CN=pc", previous: TestFingerprints.c), for: withPreset)
        #expect(actions.applyEditorChanges(.init(host: withPreset, displayName: "PC", newPassword: nil, remember: true,
                                                 expected: nil, clearPin: true)).isEmpty)
        #expect(pins.records[withPreset] == PinRecord(expected: TestFingerprints.b))
        #expect(pins.deleteCount == 0, "an item that still holds a preset is rewritten, not deleted")

        let pinOnly = HostID()
        pins.seed(PinRecord(sha256: TestFingerprints.a, source: .trusted), for: pinOnly)
        #expect(actions.applyEditorChanges(.init(host: pinOnly, displayName: "PC", newPassword: nil, remember: true,
                                                 expected: nil, clearPin: true)).isEmpty)
        #expect(pins.records[pinOnly] == nil)
        #expect(pins.deleteCount == 1)
    }

    @Test("ADR-0027 D-3: without clearPin a Save leaves the pin alone")
    func editorWithoutClearPinKeepsThePin() {
        let pins = InMemoryPinStore()
        let host = HostID()
        pins.seed(PinRecord(sha256: TestFingerprints.a, source: .trusted), for: host)
        let actions = HostActions(credentials: InMemoryCredentialStore(), pins: pins)
        #expect(actions.applyEditorChanges(.init(host: host, displayName: "PC", newPassword: nil, remember: true, expected: nil)).isEmpty)
        #expect(pins.records[host] == PinRecord(sha256: TestFingerprints.a, source: .trusted))
        #expect(pins.writeCount == 0 && pins.deleteCount == 0)
    }

    @Test("ADR-0027 D-3: a failed clear is reported in pinStatus and the item stays as it was")
    func editorFailedClearIsReported() {
        let pins = InMemoryPinStore()
        let actions = HostActions(credentials: InMemoryCredentialStore(), pins: pins)
        let unreadable = HostID()
        pins.seed(PinRecord(sha256: TestFingerprints.a, expected: TestFingerprints.b), for: unreadable)
        pins.unreadable = [unreadable]
        let first = actions.applyEditorChanges(.init(host: unreadable, displayName: "PC", newPassword: nil, remember: true,
                                                     expected: nil, clearPin: true))
        #expect(first.pinStatus == -25308)
        #expect(!first.isEmpty)
        pins.unreadable = []
        #expect(pins.records[unreadable] == PinRecord(sha256: TestFingerprints.a, expected: TestFingerprints.b))

        let stuck = HostID()
        pins.seed(PinRecord(sha256: TestFingerprints.a), for: stuck)
        pins.deleteFailure = -25293
        let second = actions.applyEditorChanges(.init(host: stuck, displayName: "PC", newPassword: nil, remember: true,
                                                      expected: nil, clearPin: true))
        #expect(second.pinStatus == -25293)
        #expect(pins.records[stuck] == PinRecord(sha256: TestFingerprints.a))
        #expect(pins.writeCount == 0)
    }

    @Test("ADR-0027 D-3: after a clear, an unpinned record plans the preset or first use; a record still saying pinned plans pin lost")
    func decisionAfterClear() {
        let pins = InMemoryPinStore()
        let actions = HostActions(credentials: InMemoryCredentialStore(), pins: pins)
        let withPreset = HostID(), pinOnly = HostID()
        pins.seed(PinRecord(sha256: TestFingerprints.a, expected: TestFingerprints.b, source: .trusted), for: withPreset)
        pins.seed(PinRecord(sha256: TestFingerprints.a, source: .trusted), for: pinOnly)
        for host in [withPreset, pinOnly] {
            #expect(actions.applyEditorChanges(.init(host: host, displayName: "PC", newPassword: nil, remember: true,
                                                     expected: nil, clearPin: true)).isEmpty)
        }
        let preset = pins.read(for: withPreset).decisionInput
        let missing = pins.read(for: pinOnly).decisionInput
        #expect(CertificateDecision.plan(pin: preset, recordSaysPinned: false) == .connect(.preset(TestFingerprints.b)))
        #expect(CertificateDecision.plan(pin: missing, recordSaysPinned: false) == .connect(.firstUse))
        #expect(CertificateDecision.plan(pin: preset, recordSaysPinned: true) == .connect(.pinLost))
        #expect(CertificateDecision.plan(pin: missing, recordSaysPinned: true) == .connect(.pinLost))
    }

    @Test("gate r1 I-1: one Save that both edits the preset and clears the pin stores the new preset, clears the pin, reports nothing")
    func editorPresetEditAndClearInOneSave() {
        let pins = InMemoryPinStore()
        let host = HostID()
        pins.seed(PinRecord(sha256: TestFingerprints.a, expected: TestFingerprints.b, source: .trusted), for: host)
        let actions = HostActions(credentials: InMemoryCredentialStore(), pins: pins)
        let failures = actions.applyEditorChanges(.init(host: host, displayName: "PC", newPassword: nil, remember: true,
                                                        expected: .some(TestFingerprints.c), clearPin: true))
        #expect(failures.isEmpty)
        #expect(failures.pinStatus == nil && failures.presetStatus == nil)
        #expect(pins.records[host] == PinRecord(expected: TestFingerprints.c))
    }

    @Test("gate r1 I-2: pinned after Save -- a successful clear unpins, a failed clear keeps pinned and is reported, no clear keeps it")
    func pinnedAfterSaveCombinations() {
        typealias A = HostActions
        for was in [true, false] {
            let cleared = A.pinnedAfterSave(wasPinned: was, clearPin: true, pinStatus: nil)
            #expect(cleared.pinned == false && cleared.reportsFailure == false, "clear succeeded, was \(was)")
            let failed = A.pinnedAfterSave(wasPinned: was, clearPin: true, pinStatus: -25308)
            #expect(failed.pinned == was && failed.reportsFailure == true, "clear failed, was \(was)")
            let untouched = A.pinnedAfterSave(wasPinned: was, clearPin: false, pinStatus: nil)
            #expect(untouched.pinned == was && untouched.reportsFailure == false, "no clear, was \(was)")
            let stray = A.pinnedAfterSave(wasPinned: was, clearPin: false, pinStatus: -25308)
            #expect(stray.pinned == was && stray.reportsFailure == true, "no clear but a pin status, was \(was)")
        }
    }

    /// Source pin, gate r1 I-2. Counts in `MainWindowController.swift` with `//` comments removed
    /// and white space folded: the text `.pinned =` occurs once and `.pinned=` never, and that one
    /// assignment is `record.pinned = pinAfterSave.pinned`; `pinAfterSave` is bound once, to the
    /// call of `HostActions.pinnedAfterSave` with the record's own `pinned`, `changes.clearPin` and
    /// `failures.pinStatus`; `failures.pinStatus` occurs only in that call; `failures` is bound once,
    /// with `let`, to the keychain half's result, and `var failures` does not occur (gate r1 G4: a
    /// `var` copy whose pinStatus is wiped before the call); `pinAfterSave` occurs three times (the
    /// binding, the assignment, the error check); `setPinned(` and `\.pinned` do not occur; the text
    /// `pinned: ` (with one space after the colon) occurs once (the details sheet's argument, so a
    /// rebuilt record that writes `pinned: ` is counted; one that writes `pinned:` with no space
    /// after the colon is not counted).
    /// A text pin: it does not run the editor's completion. Not held: a write to `pinned` through a
    /// spelling it does not count (a helper or extension in another file, a whole-record
    /// replacement such as `record = ...` that does not write `pinned: `, or one that writes
    /// `pinned:` with no space after the colon), a counted substring that
    /// is followed by a further rewrite of the expression (for example `pinAfterSave.pinned && ...`),
    /// an in-place change of `pinned` after the assignment (for example `record.pinned.toggle()`), a
    /// second variable shadowing `failures` or `changes` in an inner scope, and anything the `//`
    /// cut in `hostRecordCode` hides. The pin is sensitive to white space and to variable names: an
    /// equivalent rewrite (a renamed `pinAfterSave`, or a change that alters the white space inside
    /// the call after folding) turns it red without a behaviour change; a line break that folds to
    /// the same single space does not turn it red.
    @Test("ADR-0027 D-3 ruling (a): the editor's completion takes pinned only from HostActions.pinnedAfterSave (source pin)")
    func pinnedOnlyFromPinnedAfterSave() throws {
        let code = try hostRecordCode("App/UI/Main/MainWindowController.swift")
        #expect(hostRecordOccurrences(of: ".pinned =", in: code) == 1)
        #expect(hostRecordOccurrences(of: ".pinned=", in: code) == 0)
        #expect(hostRecordOccurrences(of: "record.pinned = pinAfterSave.pinned", in: code) == 1)
        #expect(hostRecordOccurrences(of: "let pinAfterSave = HostActions.pinnedAfterSave( wasPinned: record.pinned, clearPin: changes.clearPin, pinStatus: failures.pinStatus )", in: code) == 1)
        #expect(hostRecordOccurrences(of: "pinAfterSave", in: code) == 3)
        #expect(hostRecordOccurrences(of: "failures.pinStatus", in: code) == 1)
        #expect(hostRecordOccurrences(of: "let failures = await KeychainQueue.run { actions.applyEditorChanges(changes) }", in: code) == 1)
        #expect(hostRecordOccurrences(of: "failures =", in: code) == 1)
        #expect(hostRecordOccurrences(of: "var failures", in: code) == 0)
        #expect(hostRecordOccurrences(of: "setPinned(", in: code) == 0)
        #expect(hostRecordOccurrences(of: "\\.pinned", in: code) == 0)
        #expect(hostRecordOccurrences(of: "pinned: ", in: code) == 1)
    }

    @MainActor
    @Test("Reset All Pins: presets kept, pins cleared, records unpinned (ADR-0024 D-6′ E-a)")
    func resetAllPins() async throws {
        let store = HostRecordStore(fileURL: nil)
        let record = HostRecord(displayName: "A", address: "a.example", userName: "u", pinned: true)
        store.upsert(record)
        let pins = InMemoryPinStore()
        pins.seed(PinRecord(sha256: TestFingerprints.a, expected: TestFingerprints.b), for: record.id)
        let outcome = await HostOperations.resetAllPins(actions: HostActions(credentials: InMemoryCredentialStore(), pins: pins), store: store)
        #expect(outcome == PinResetOutcome(cleared: [record.id], failed: false))
        #expect(pins.records[record.id] == PinRecord(expected: TestFingerprints.b))
        #expect(store.record(record.id)?.pinned == false)
    }

    @Test("gate r1 m-11: the Remember bit after Save says Saved in Keychain only when a password is known to be there")
    func rememberBitFollowsTheKeychain() {
        typealias A = HostActions
        #expect(A.remembersPassword(remember: true, typedPassword: true, wasRemembering: false, credentialFailed: false))
        #expect(A.remembersPassword(remember: true, typedPassword: false, wasRemembering: true, credentialFailed: false))
        #expect(!A.remembersPassword(remember: true, typedPassword: false, wasRemembering: false, credentialFailed: false),
                "a new host with Remember ticked but no password is asked each time")
        #expect(!A.remembersPassword(remember: true, typedPassword: true, wasRemembering: true, credentialFailed: true),
                "a failed save is not remembered")
        #expect(!A.remembersPassword(remember: false, typedPassword: true, wasRemembering: true, credentialFailed: false))
    }
}

/// An App source file with `//` comments removed and white space folded (source-shape pins).
/// Limit (gate r1 m-4): everything after the first `//` on a line is cut, including a `//` inside
/// a string literal, so text after such a literal on that line is not counted.
private func hostRecordCode(_ relative: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let text = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
        guard let marker = line.range(of: "//") else { return line }
        return line[line.startIndex..<marker.lowerBound]
    }
    return lines.joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

private func hostRecordOccurrences(of needle: String, in code: String) -> Int {
    code.components(separatedBy: needle).count - 1
}
