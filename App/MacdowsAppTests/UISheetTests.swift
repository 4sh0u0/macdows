import AppKit
import MacdowsCore
import Testing

// UI slice ① (UI-1 spec §5.1 / §5.2): the three-state certificate sheet's gating, the Password
// sheet's defaults and the Host Editor's defaults and validation, built offline (no sheet is begun).

@MainActor
@Suite("UI slice ① — Certificate sheet (UI-1 §5.2)")
struct CertificateSheetTests {
    @Test("first use: Trust and Pin is the default button and stays disabled until cf_check is ticked; Esc is Cancel")
    func firstUse() throws {
        let sheet = CertificateSheet(variant: .firstUse(presented: TestFingerprints.a, subject: "CN=pc", issuer: "CN=pc"),
                                     hostTitle: "Office PC", address: "workstation.example", port: 3389, userName: "user")
        let box = try #require(sheet.checkBox)
        #expect(sheet.confirmButton.title == UIStrings.trust)
        #expect(sheet.confirmButton.keyEquivalent == "\r")
        #expect(!sheet.confirmButton.isEnabled)
        #expect(sheet.cancelButton?.keyEquivalent == "\u{1b}")
        box.performClick(nil)
        #expect(sheet.confirmButton.isEnabled)
        box.performClick(nil)
        #expect(!sheet.confirmButton.isEnabled)
        #expect(sheet.window.onCancel != nil)
    }

    @Test("changed: Cancel is the default button (Return cancels); Replace has no key equivalent and needs cc_check")
    func changed() throws {
        for (old, source) in [(TestFingerprints.a, CertificateDecision.OldSource.pin), (TestFingerprints.a, .preset)] as [(CertificateFingerprint?, CertificateDecision.OldSource)] + [(nil, .lost)] {
            let sheet = CertificateSheet(variant: .changed(old: old, oldSource: source, presented: TestFingerprints.b, subject: "CN=pc", issuer: "CN=pc"),
                                         hostTitle: "Office PC", address: "workstation.example", port: 3389, userName: "user")
            let cancel = try #require(sheet.cancelButton)
            #expect(cancel.keyEquivalent == "\r")
            #expect(sheet.window.defaultButtonCell === cancel.cell)
            #expect(sheet.confirmButton.title == UIStrings.replace)
            #expect(sheet.confirmButton.keyEquivalent == "")
            #expect(!sheet.confirmButton.isEnabled)
            try #require(sheet.checkBox).performClick(nil)
            #expect(sheet.confirmButton.isEnabled)
            #expect(sheet.window.onCancel != nil, "Esc cancels too")
        }
    }

    @Test("details: read-only, Done only")
    func details() {
        let sheet = CertificateSheet(variant: .details(pinned: TestFingerprints.a, pinnedAt: Date(), subject: nil, issuer: nil),
                                     hostTitle: "Office PC", address: "workstation.example", port: 3389, userName: "user")
        #expect(sheet.checkBox == nil)
        #expect(sheet.cancelButton == nil)
        #expect(sheet.confirmButton.title == UIStrings.done)
        #expect(sheet.confirmButton.isEnabled)
    }

    /// Every string a text field in the sheet's window shows.
    private static func texts(in sheet: CertificateSheet) -> [String] {
        var found: [String] = []
        func walk(_ view: NSView) {
            if let field = view as? NSTextField { found.append(field.stringValue) }
            view.subviews.forEach(walk)
        }
        if let content = sheet.window.contentView { walk(content) }
        return found
    }

    @Test("ADR-0027 D-1: first use shows the account line (user name, address, port) and the password line")
    func firstUseShowsTheAccountLine() {
        let sheet = CertificateSheet(variant: .firstUse(presented: TestFingerprints.a, subject: "CN=pc", issuer: "CN=pc"),
                                     hostTitle: "Office PC", address: "workstation.example", port: 33890, userName: "alice")
        let texts = Self.texts(in: sheet)
        let account = UIStrings.firstAccount(userName: "alice", address: "workstation.example", port: 33890)
        #expect(texts.filter { $0 == account }.count == 1, "\(texts)")
        #expect(account.contains("alice") && account.contains("workstation.example") && account.contains("33890"))
        #expect(texts.filter { $0 == UIStrings.firstPasswordAfterTrust }.count == 1, "\(texts)")
        let empty = CertificateSheet(variant: .firstUse(presented: TestFingerprints.a, subject: "CN=pc", issuer: "CN=pc"),
                                     hostTitle: "Office PC", address: "workstation.example", port: 3389, userName: "")
        #expect(Self.texts(in: empty).contains(UIStrings.firstAccount(userName: "", address: "workstation.example", port: 3389)))
        #expect(UIStrings.firstAccount(userName: "", address: "h", port: 3389).contains("—"), "an empty user name shows as a dash")
    }

    @Test("ADR-0027 D-1: the port is a plain number with no grouping separator (3389, 33890)")
    func accountLinePortHasNoGrouping() {
        let low = UIStrings.firstAccount(userName: "u", address: "h", port: 3389)
        let high = UIStrings.firstAccount(userName: "u", address: "h", port: 33890)
        #expect(low.contains(" 3389") && !low.contains("3,389") && !low.contains("3.389") && !low.contains("3 389"))
        #expect(high.contains(" 33890") && !high.contains("33,890") && !high.contains("33.890") && !high.contains("33 890"))
    }

    @Test("gate r1 m-1: with the en default value the account line reads user name, address, port in that order")
    func accountLineEnglishSentence() {
        #expect(UIStrings.firstAccount(userName: "alice", address: "workstation.example", port: 33890)
                == "Connecting as alice to workstation.example on port 33890.")
    }

    @Test("ADR-0027 D-3 ②: the changed and details sheets carry no account line and no password line")
    func changedAndDetailsCarryNoAccountLine() {
        let variants: [CertificateSheet.Variant] = [
            .changed(old: TestFingerprints.a, oldSource: .pin, presented: TestFingerprints.b, subject: "CN=pc", issuer: "CN=pc"),
            .changed(old: TestFingerprints.a, oldSource: .preset, presented: TestFingerprints.b, subject: "CN=pc", issuer: "CN=pc"),
            .changed(old: nil, oldSource: .lost, presented: TestFingerprints.b, subject: "CN=pc", issuer: "CN=pc"),
            .details(pinned: TestFingerprints.a, pinnedAt: Date(), subject: "CN=pc", issuer: "CN=pc"),
        ]
        for variant in variants {
            let sheet = CertificateSheet(variant: variant, hostTitle: "Office PC", address: "workstation.example", port: 33890, userName: "alice")
            let texts = Self.texts(in: sheet)
            #expect(!texts.contains(UIStrings.firstAccount(userName: "alice", address: "workstation.example", port: 33890)), "\(variant)")
            #expect(!texts.contains(UIStrings.firstPasswordAfterTrust), "\(variant)")
            #expect(!texts.contains { $0.contains("alice") || $0.contains("33890") }, "\(variant)")
        }
    }
}

@MainActor
@Suite("UI slice ① — Password sheet and Host Editor (UI-1 §5.1)")
struct PasswordAndEditorTests {
    @Test("Password sheet: Remember is off by default and the note says the password is not saved; Connect needs text")
    func passwordDefaults() {
        let sheet = PasswordSheet(hostTitle: "Office PC", userName: "user")
        #expect(sheet.rememberBox.state == .off)
        #expect(sheet.noteLabel.stringValue == UIStrings.passwordNotSaved)
        #expect(!sheet.connectButton.isEnabled)
        sheet.rememberBox.performClick(nil)
        #expect(sheet.noteLabel.stringValue == UIStrings.passwordSaved)
    }

    @Test("Host Editor: Remember is on by default, Touch ID is disabled and off (ADR-0024 D-1′ T-1)")
    func editorDefaults() {
        let sheet = HostEditorSheet(mode: .new, presetState: .loaded(nil))
        #expect(sheet.rememberBox.state == .on)
        #expect(!sheet.touchIDBox.isEnabled)
        #expect(sheet.touchIDBox.state == .off)
        #expect(sheet.passwordField.stringValue.isEmpty)
    }

    @Test("Host Editor, edit mode: the saved password is never filled in; the placeholder says it is saved")
    func editorEditMode() {
        let record = HostRecord(displayName: "Office PC", address: "workstation.example", userName: "user", remembersPassword: true)
        let sheet = HostEditorSheet(mode: .edit(record), presetState: .loaded(TestFingerprints.a))
        #expect(sheet.passwordField.stringValue.isEmpty)
        #expect(sheet.passwordField.placeholderString == UIStrings.editorPasswordPlaceholderEdit)
        #expect(CertificateFingerprint.parse(sheet.presetField.stringValue) == .success(TestFingerprints.a))
        let unreadable = HostEditorSheet(mode: .edit(record), presetState: .unavailable)
        #expect(!unreadable.presetField.isEnabled)
    }

    @Test("ADR-0027 D-3: Save in edit mode asks for the pin to be cleared only when the address or the port changed")
    func saveClearsThePinOnlyOnAddressOrPortChange() throws {
        let record = HostRecord(displayName: "Office PC", address: "workstation.example", userName: "user", remembersPassword: true)
        func outcome(_ edit: (HostEditorSheet) -> Void) throws -> HostEditorSheet.Outcome {
            let sheet = HostEditorSheet(mode: .edit(record), presetState: .loaded(nil))
            edit(sheet)
            return try #require(sheet.makeOutcome())
        }
        #expect(try outcome { _ in }.changes.clearPin == false, "nothing changed")
        #expect(try outcome { $0.addressField.stringValue = "other.example" }.changes.clearPin, "address")
        #expect(try outcome { $0.addressField.stringValue = "Workstation.example" }.changes.clearPin, "a change of case counts")
        #expect(try outcome { $0.addressField.stringValue = "  workstation.example " }.changes.clearPin == false, "surrounding spaces do not")
        #expect(try outcome { $0.portField.stringValue = "3390" }.changes.clearPin, "port")
        #expect(try outcome { $0.portField.stringValue = "03389" }.changes.clearPin == false, "the port is compared by value")
        #expect(try outcome { $0.userField.stringValue = "someone" }.changes.clearPin == false, "user name only")
        #expect(try outcome { $0.passwordField.stringValue = "pw" }.changes.clearPin == false, "password only")
        #expect(try outcome { $0.nameField.stringValue = "Renamed" }.changes.clearPin == false, "name only")
        #expect(try outcome { $0.presetField.stringValue = TestFingerprints.b.displayString }.changes.clearPin == false, "preset only")
        let new = HostEditorSheet(mode: .new, presetState: .loaded(nil))
        new.addressField.stringValue = "workstation.example"
        #expect(try #require(new.makeOutcome()).changes.clearPin == false, "a new host has no pin to clear")
    }

    @Test("Host Editor validation: address required, port range, preset 32 bytes, SHA-1 refused with its own message")
    func validation() {
        typealias E = HostEditorSheet
        #expect(E.validate(address: "  ", port: "", preset: "") == .failure(.addressRequired))
        #expect(E.validate(address: "workstation.example", port: "0", preset: "") == .failure(.portInvalid))
        #expect(E.validate(address: "workstation.example", port: "70000", preset: "") == .failure(.portInvalid))
        #expect(E.validate(address: "workstation.example", port: "", preset: String(repeating: "ab", count: 20)) == .failure(.presetSHA1))
        #expect(E.validate(address: "workstation.example", port: "", preset: "zz") == .failure(.presetInvalid))
        #expect(E.validate(address: " 192.0.2.10 ", port: "", preset: TestFingerprints.a.displayString)
                == .success(.init(address: "192.0.2.10", port: 3389, preset: TestFingerprints.a)))
        #expect(E.message(for: .presetSHA1) == UIStrings.editorFingerprintSHA1)
    }

    /// `start`, then the views reached by following `step` up to `count` times; a nil link or the
    /// return to `start` (appended once) ends the walk.
    private static func keyViewWalk(from start: NSView, count: Int, step: (NSView) -> NSView?) -> [ObjectIdentifier] {
        var walk = [ObjectIdentifier(start)]
        var view = start
        for _ in 0..<count {
            guard let next = step(view) else { break }
            walk.append(ObjectIdentifier(next))
            if next === start { break }
            view = next
        }
        return walk
    }

    @Test("F-a1-10: the Host Editor's Tab order is the field order and closes back to Name; Shift-Tab follows it")
    func editorTabOrderIsTheFieldOrder() {
        let record = HostRecord(displayName: "Office PC", address: "workstation.example", userName: "user", remembersPassword: true)
        let modes: [(HostEditorSheet.Mode, HostEditorSheet.PresetState)] = [(.new, .loaded(nil)), (.edit(record), .loaded(TestFingerprints.a))]
        for (mode, preset) in modes {
            let sheet = HostEditorSheet(mode: mode, presetState: preset)
            #expect(sheet.window.initialFirstResponder === sheet.nameField)
            let chain: [NSView] = [sheet.nameField, sheet.addressField, sheet.portField, sheet.userField, sheet.passwordField,
                                   sheet.revealedPasswordField, sheet.revealButton, sheet.rememberBox, sheet.touchIDBox,
                                   sheet.presetField, sheet.cancelButton, sheet.saveButton]
            let walk = Self.keyViewWalk(from: sheet.nameField, count: 12) { $0.nextKeyView }
            #expect(walk == chain.map(ObjectIdentifier.init) + [ObjectIdentifier(sheet.nameField)])
            #expect(sheet.addressField.previousKeyView === sheet.nameField)
            #expect(sheet.nameField.previousKeyView === sheet.saveButton)
        }
    }

    @Test("F-a1-10: the Password sheet's Tab order is password, Remember, Cancel, Connect, and closes back to the field")
    func passwordSheetTabOrder() {
        let sheet = PasswordSheet(hostTitle: "Office PC", userName: "user")
        #expect(sheet.window.initialFirstResponder === sheet.passwordField)
        let chain: [NSView] = [sheet.passwordField, sheet.rememberBox, sheet.cancelButton, sheet.connectButton]
        let walk = Self.keyViewWalk(from: sheet.passwordField, count: 4) { $0.nextKeyView }
        #expect(walk == chain.map(ObjectIdentifier.init) + [ObjectIdentifier(sheet.passwordField)])
        #expect(sheet.rememberBox.previousKeyView === sheet.passwordField)
        #expect(sheet.passwordField.previousKeyView === sheet.connectButton)
    }

    @Test("F-a1-10: Tab skips the hidden password twin and the disabled Touch ID box; revealing swaps which twin it visits")
    func tabOrderSkipsWhatIsNotValid() {
        let sheet = HostEditorSheet(mode: .new, presetState: .loaded(nil))
        let fields: [NSView] = [sheet.nameField, sheet.addressField, sheet.portField, sheet.userField, sheet.passwordField,
                                sheet.revealedPasswordField, sheet.presetField]
        let fieldIDs = Set(fields.map(ObjectIdentifier.init))
        func validWalk() -> [ObjectIdentifier] { Self.keyViewWalk(from: sheet.nameField, count: 20) { $0.nextValidKeyView } }
        func fieldOrder(_ views: [NSView]) -> [ObjectIdentifier] { views.map(ObjectIdentifier.init) }
        // Buttons are valid key views only with Full Keyboard Access (a machine setting), so the walks
        // pin the text fields' order and the two exclusions, never the buttons.

        #expect(sheet.nameField.nextValidKeyView === sheet.addressField)
        let hidden = validWalk()
        #expect(!hidden.contains(ObjectIdentifier(sheet.revealedPasswordField)))
        #expect(!hidden.contains(ObjectIdentifier(sheet.touchIDBox)))
        #expect(hidden.filter(fieldIDs.contains) == fieldOrder([sheet.nameField, sheet.addressField, sheet.portField, sheet.userField,
                                                               sheet.passwordField, sheet.presetField, sheet.nameField]))

        sheet.revealButton.performClick(nil)
        #expect(sheet.passwordField.isHidden)
        #expect(!sheet.revealedPasswordField.isHidden)
        let revealed = validWalk()
        #expect(!revealed.contains(ObjectIdentifier(sheet.passwordField)))
        #expect(!revealed.contains(ObjectIdentifier(sheet.touchIDBox)))
        #expect(revealed.filter(fieldIDs.contains) == fieldOrder([sheet.nameField, sheet.addressField, sheet.portField, sheet.userField,
                                                                 sheet.revealedPasswordField, sheet.presetField, sheet.nameField]))
    }

    /// gate r1 m-4: a window that recalculates its key-view loop rebuilds it from geometry when it is
    /// displayed, overwriting the explicit F-a1-10 chain (and stopping at the selectable labels and
    /// notes the chain leaves out); neither sheet turns it on.
    @Test("gate r1 m-4: neither sheet's window recalculates its key-view loop")
    func sheetsNeverRecalculateTheirKeyViewLoop() {
        let record = HostRecord(displayName: "Office PC", address: "workstation.example", userName: "user", remembersPassword: true)
        #expect(HostEditorSheet(mode: .new, presetState: .loaded(nil)).window.autorecalculatesKeyViewLoop == false)
        #expect(HostEditorSheet(mode: .edit(record), presetState: .loaded(TestFingerprints.a)).window.autorecalculatesKeyViewLoop == false)
        #expect(PasswordSheet(hostTitle: "Office PC", userName: "user").window.autorecalculatesKeyViewLoop == false)
    }

    /// gate r1 m-4, the reviewer's P-2 shape: the walks above run on sheets never shown, so they
    /// would not see a chain that AppKit rebuilds at display. The same `nextKeyView` walk is taken
    /// before and after the window is ordered front and drawn, for both sheets.
    @Test("gate r1 m-4: the explicit Tab chain is unchanged after the sheet's window is ordered front and displayed")
    func theChainSurvivesDisplay() {
        _ = NSApplication.shared
        func walk(_ start: NSView, _ count: Int) -> [ObjectIdentifier] { Self.keyViewWalk(from: start, count: count) { $0.nextKeyView } }
        func displayed(_ window: NSWindow) {
            window.orderFront(nil)
            window.display()
        }

        let editor = HostEditorSheet(mode: .new, presetState: .loaded(nil))
        defer { editor.window.orderOut(nil) }
        let editorBefore = walk(editor.nameField, 12)
        #expect(editorBefore.count == 13 && editorBefore.last == ObjectIdentifier(editor.nameField), "the loop closes before display")
        displayed(editor.window)
        #expect(editor.window.isVisible)
        #expect(walk(editor.nameField, 12) == editorBefore)

        let password = PasswordSheet(hostTitle: "Office PC", userName: "user")
        defer { password.window.orderOut(nil) }
        let passwordBefore = walk(password.passwordField, 4)
        #expect(passwordBefore.count == 5 && passwordBefore.last == ObjectIdentifier(password.passwordField), "the loop closes before display")
        displayed(password.window)
        #expect(password.window.isVisible)
        #expect(walk(password.passwordField, 4) == passwordBefore)
    }
}

@MainActor
@Suite("UI slice ① — the Hosts window, offline")
struct MainWindowControllerTests {
    static func controller(records: [HostRecord]) -> MainWindowController {
        let store = HostRecordStore(fileURL: nil)
        for record in records { store.upsert(record) }
        return MainWindowController(store: store, actions: HostActions(credentials: InMemoryCredentialStore(), pins: InMemoryPinStore()))
    }

    @Test("the File / View menu selectors are this controller's")
    func respondsToMenuActions() {
        for selector in [MainMenu.newHostAction, MainMenu.editHostAction, MainMenu.connectAction, MainMenu.showHostsAction] {
            #expect(MainWindowController.instancesRespond(to: selector), "\(selector)")
        }
    }

    @Test("ADR-0024 D-9 M-a-1: exactly one record is pre-selected; zero or several leave nothing selected")
    func preselection() {
        let one = HostRecord(displayName: "A", address: "a.example", userName: "u")
        #expect(Self.controller(records: [one]).selectedHostID == one.id)
        #expect(Self.controller(records: []).selectedHostID == nil)
        let two = HostRecord(displayName: "B", address: "b.example", userName: "u")
        #expect(Self.controller(records: [one, two]).selectedHostID == nil)
    }

    @Test("the empty first screen shows with no records, the detail with one")
    func emptyState() {
        let empty = Self.controller(records: [])
        #expect(!empty.detail.emptyView.isHidden)
        #expect(empty.detail.detailStack.isHidden)
        let one = Self.controller(records: [HostRecord(displayName: "A", address: "a.example", userName: "u")])
        #expect(one.detail.emptyView.isHidden)
        #expect(!one.detail.detailStack.isHidden)
    }

    @Test("Connect and Remove… validate against the selection, the Connect button and the active host")
    func validation() {
        let record = HostRecord(displayName: "A", address: "a.example", userName: "u")
        let controller = Self.controller(records: [record])
        let connect = NSButton(title: "Connect", target: nil, action: nil)
        let disconnect = NSButton(title: "Disconnect", target: nil, action: nil)
        let title = NSTextField(labelWithString: ""), status = NSTextField(labelWithString: "")
        controller.installSessionControls(NSStackView(views: [title, status, connect, disconnect]), title: title, status: status,
                                          connect: connect, disconnect: disconnect)
        #expect(title.stringValue == "A")
        let connectItem = NSMenuItem(title: "Connect", action: MainMenu.connectAction, keyEquivalent: "")
        let removeItem = NSMenuItem(title: "Remove", action: MainWindowController.removeAction, keyEquivalent: "")
        #expect(controller.validateMenuItem(connectItem))
        connect.isEnabled = false
        #expect(!controller.validateMenuItem(connectItem))
        #expect(controller.validateMenuItem(removeItem))
        controller.activeHostID = record.id
        #expect(!controller.validateMenuItem(removeItem), "the active host cannot be removed")
        #expect(connect.superview != nil && disconnect.superview != nil, "both buttons are laid out")
    }

    @Test("the Disconnect button's enablement is reported as session presence")
    func sessionPresence() {
        let controller = Self.controller(records: [])
        let connect = NSButton(title: "Connect", target: nil, action: nil)
        let disconnect = NSButton(title: "Disconnect", target: nil, action: nil)
        disconnect.isEnabled = false
        let title = NSTextField(labelWithString: ""), status = NSTextField(labelWithString: "")
        controller.installSessionControls(NSStackView(views: [title, status, connect, disconnect]), title: title, status: status,
                                          connect: connect, disconnect: disconnect)
        var seen: [Bool] = []
        controller.onSessionPresenceChange = { seen.append($0) }
        disconnect.isEnabled = true
        disconnect.isEnabled = false
        #expect(seen == [true, false])
    }

    @Test("gate r1 I-2: a closed Hosts window comes back through showHosts, and View ▸ Show Hosts targets the controller")
    func showHostsAfterClose() throws {
        _ = NSApplication.shared
        let controller = Self.controller(records: [])
        let window = try #require(controller.window)
        defer { window.orderOut(nil) }
        #expect(!window.isReleasedWhenClosed, "closing only orders the window out")
        controller.showWindow(nil)
        #expect(window.isVisible)
        window.close()
        #expect(!window.isVisible)
        controller.showHosts(nil)
        #expect(window.isVisible, "showHosts brings the closed window back")
        window.close()

        let menus = MainMenu.build()
        let showHosts = try #require(menus.mainMenu.items.compactMap(\.submenu).flatMap(\.items)
            .first { $0.action == MainMenu.showHostsAction })
        #expect(showHosts.target == nil, "built nil-target (T-1)")
        #expect(MainMenu.bindShowHosts(in: menus.mainMenu, to: controller))
        #expect(showHosts.target === controller, "explicit target: reachable while the window is closed")
        #expect(!window.isVisible)
        NSApp.sendAction(MainMenu.showHostsAction, to: showHosts.target, from: showHosts)
        #expect(window.isVisible, "the bound item's action shows the closed window")
        #expect(!MainMenu.bindShowHosts(in: NSMenu(title: "empty"), to: controller))
    }

    @Test("gate r1 m-13: Connect to is ignored while the Connect button is disabled (a preflight or a session), selection untouched")
    func connectToIgnoredWhileBusy() throws {
        _ = NSApplication.shared
        let first = HostRecord(displayName: "A", address: "a.example", userName: "u")
        let second = HostRecord(displayName: "B", address: "b.example", userName: "u")
        let controller = Self.controller(records: [first, second])
        defer { controller.window?.orderOut(nil) }
        let connect = NSButton(title: "Connect", target: nil, action: nil)
        let disconnect = NSButton(title: "Disconnect", target: nil, action: nil)
        let title = NSTextField(labelWithString: ""), status = NSTextField(labelWithString: "")
        controller.installSessionControls(NSStackView(views: [title, status, connect, disconnect]), title: title, status: status,
                                          connect: connect, disconnect: disconnect)
        controller.select(first.id)
        connect.isEnabled = false
        controller.connect(to: second.id)
        #expect(controller.selectedHostID == first.id, "the sidebar keeps the host being dialled")
        connect.isEnabled = true
        controller.connect(to: second.id)
        #expect(controller.selectedHostID == second.id)
    }

    /// Source pin, gate r1 I-3. In `MainWindowController.swift` with `//` comments removed and
    /// white space folded, ` CertificateSheet(` (with the space before it, so `presentCertificateSheet(`
    /// is not counted) occurs once; within its argument list (up to the
    /// matching `)`), `port: record.port` and `userName: record.userName` each occur once. A text
    /// pin: it does not show the sheet. Not held: a `record` rebound to another value before the
    /// call, a `CertificateSheet` built in another file, a counted substring that is followed by a
    /// further rewrite of the argument (for example `port: record.port &+ 1`), and anything after a
    /// `//` inside a string literal on the same line (the cut is per line, as in
    /// `uiSheetSourceCode`). The pin is sensitive to white space and to the argument order and
    /// names: an equivalent rewrite can turn it red without a behaviour change.
    @Test("gate r1 I-3: the certificate sheet is built with the record's own port and user name (source pin)")
    func certificateSheetTakesTheRecordsPortAndUser() throws {
        let code = try uiSheetSourceCode("App/UI/Main/MainWindowController.swift")
        #expect(code.components(separatedBy: " CertificateSheet(").count - 1 == 1)
        let start = try #require(code.range(of: " CertificateSheet("))
        var depth = 1, end = start.upperBound
        while end < code.endIndex, depth > 0 {
            if code[end] == "(" { depth += 1 } else if code[end] == ")" { depth -= 1 }
            end = code.index(after: end)
        }
        #expect(depth == 0)
        let arguments = String(code[start.upperBound..<end])
        #expect(arguments.components(separatedBy: "port: record.port").count - 1 == 1, "\(arguments)")
        #expect(arguments.components(separatedBy: "userName: record.userName").count - 1 == 1, "\(arguments)")
    }

    @Test("banners stack by id; the same id replaces its banner")
    func banners() {
        let controller = Self.controller(records: [])
        controller.showBanner(.init(id: "cert", title: "t", body: "b", tone: .error, actions: []))
        controller.showBanner(.init(id: "cert", title: "t2", body: "b", tone: .error, actions: []))
        controller.showBanner(.init(id: "pin", title: "t", body: "b", tone: .warning, actions: []))
        #expect(controller.bannerIDs == ["cert", "pin"])
        controller.removeBanner(id: "cert")
        #expect(controller.bannerIDs == ["pin"])
        controller.clearBanners()
        #expect(controller.bannerIDs.isEmpty)
    }
}

/// An App source file with `//` comments removed and white space folded (source-shape pins).
/// Everything after the first `//` on a line is cut, including a `//` inside a string literal.
private func uiSheetSourceCode(_ relative: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let text = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
        guard let marker = line.range(of: "//") else { return line }
        return line[line.startIndex..<marker.lowerBound]
    }
    return lines.joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}
