import AppKit
import Foundation
import MacdowsCore
import Testing

// adr/0026 lane L4: the App side of the clipboard, pinned as source on a closed syntax, plus the
// handler on a real (unconnected) `CRSession`. `AppDelegate` is not in this bundle, so its writes
// are pinned as source and what they call is driven in ClipboardSyncTests.

// MARK: - The closed Swift scanner

/// A Swift source as the lexer sees it, for the shapes it models: one pass over Unicode scalars
/// with five states -- code, `//` comment, `/* */` comment (nested, as Swift nests them), string
/// literal (escapes kept, `\( ... )` interpolations scanned as code) and character literal (Swift
/// has none; a `'` outside a string is refused). Comments become one space. `blanked` drops the
/// contents of string literals (the quotes and the interpolated code stay), so a string can neither
/// stand in for code nor hide a statement; `literal` keeps them. Both are whitespace-folded.
/// Refused outright: multi-line strings (`"""`), raw strings and regex literals (`#"`, `#/`),
/// a comment inside an interpolation, a newline inside a string, an unterminated literal or
/// comment. A string inside an interpolation is scanned as a string again (a stack of frames).
struct ClipSwiftScan {
    var blanked = ""
    var literal = ""
    var refused: [String] = []
}

func clipSwiftScan(_ text: String) -> ClipSwiftScan {
    // A stack of open literals: a string, or an interpolation inside one (with its open parentheses).
    enum Frame { case string, interpolation(parens: Int) }
    enum Comment { case none, line, block(depth: Int) }
    let s = Array(text.unicodeScalars)
    var out = ClipSwiftScan()
    var blanked = String.UnicodeScalarView()
    var literal = String.UnicodeScalarView()
    var stack: [Frame] = []
    var comment = Comment.none
    var i = 0
    func at(_ k: Int) -> Unicode.Scalar? { k < s.count ? s[k] : nil }
    func emit(_ c: Unicode.Scalar, blank: Bool = false) {
        literal.append(c)
        if !blank { blanked.append(c) }
    }
    while i < s.count {
        let c = s[i]
        switch comment {
        case .line:
            if c == "\n" { emit(" "); comment = .none }
            i += 1
            continue
        case .block(let depth):
            if c == "/" && at(i + 1) == "*" { comment = .block(depth: depth + 1); i += 2; continue }
            if c == "*" && at(i + 1) == "/" {
                i += 2
                if depth == 1 { emit(" "); comment = .none } else { comment = .block(depth: depth - 1) }
                continue
            }
            i += 1
            continue
        case .none:
            break
        }
        if case .string? = stack.last {
            if c == "\n" { out.refused.append("newline in string"); return out }
            if c == "\\" {
                guard let next = at(i + 1) else { out.refused.append("unterminated string"); return out }
                if next == "(" {
                    emit(c); emit(next)
                    stack.append(.interpolation(parens: 1)); i += 2; continue
                }
                emit(c, blank: true); emit(next, blank: true); i += 2; continue
            }
            if c == "\"" { emit(c); stack.removeLast(); i += 1; continue }
            emit(c, blank: true); i += 1
            continue
        }
        // Code: top level or inside an interpolation.
        let inInterpolation = !stack.isEmpty
        if c == "/" && (at(i + 1) == "/" || at(i + 1) == "*") {
            if inInterpolation { out.refused.append("comment in interpolation"); return out }
            comment = at(i + 1) == "/" ? .line : .block(depth: 1); i += 2; continue
        }
        if c == "#" && (at(i + 1) == "\"" || at(i + 1) == "/" || at(i + 1) == "#") {
            out.refused.append("raw string or regex literal"); return out
        }
        if c == "'" { out.refused.append("character literal"); return out }
        if c == "\"" {
            if at(i + 1) == "\"" && at(i + 2) == "\"" { out.refused.append("multi-line string"); return out }
            emit(c); stack.append(.string); i += 1; continue
        }
        if case .interpolation(let parens)? = stack.last {
            if c == "(" { stack[stack.count - 1] = .interpolation(parens: parens + 1) }
            if c == ")" {
                if parens == 1 { emit(c); stack.removeLast(); i += 1; continue }
                stack[stack.count - 1] = .interpolation(parens: parens - 1)
            }
        }
        emit(c); i += 1
    }
    if !stack.isEmpty { out.refused.append("unterminated literal") }
    if case .block = comment { out.refused.append("unterminated comment") }
    func fold(_ v: String.UnicodeScalarView) -> String {
        String(v).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
    out.blanked = fold(blanked)
    out.literal = fold(literal)
    return out
}

private func isIdentifierScalar(_ u: Unicode.Scalar) -> Bool {
    u == "_" || CharacterSet.alphanumerics.contains(u)
}

/// How often `scan` names the session property `property` (camel case, e.g. `clipboardMode`), in
/// ANY spelling and case, strings included -- the dot syntax, `setClipboardMode:`, `_clipboardMode`,
/// a key path, `#selector(setter:)`, a KVC key or selector string -- counted on the view with string
/// contents kept, less the TYPE names that spell the same letters in code: `<Type>` and `CR<Type>`
/// at an identifier boundary, case-sensitive, counted on the view without string contents, so a
/// string spelling of the type name (a KVC key `"ClipboardMode"` reaches `setClipboardMode:`)
/// still counts.
func clipPropertyMentions(_ property: String, typeName: String?, in scan: ClipSwiftScan) -> Int {
    let lowered = scan.literal.lowercased()
    let any = lowered.components(separatedBy: property.lowercased()).count - 1
    guard let typeName else { return any }
    var types = 0
    let code = Array(scan.blanked.unicodeScalars)
    let needle = Array(typeName.unicodeScalars)
    var i = 0
    while i + needle.count <= code.count {
        if Array(code[i..<(i + needle.count)]) == needle {
            let after = i + needle.count < code.count ? code[i + needle.count] : " "
            var start = i
            if start >= 2 && code[start - 2] == "C" && code[start - 1] == "R" { start -= 2 }
            let before = start > 0 ? code[start - 1] : " "
            if !isIdentifierScalar(before) && !isIdentifierScalar(after) { types += 1 }
            i += needle.count
        } else {
            i += 1
        }
    }
    return any - types
}

/// Counts of `needle` as a whole identifier token in `code`.
func clipSwiftTokenCount(_ needle: String, in code: String) -> Int {
    let parts = code.components(separatedBy: needle)
    guard parts.count > 1 else { return 0 }
    var count = 0
    for k in 0..<(parts.count - 1) {
        let before = parts[k].unicodeScalars.last
        let after = parts[k + 1].unicodeScalars.first
        if !(before.map(isIdentifierScalar) ?? false) && !(after.map(isIdentifierScalar) ?? false) { count += 1 }
    }
    return count
}

private func clipOccurrences(_ needle: String, in haystack: String) -> Int {
    haystack.components(separatedBy: needle).count - 1
}

/// The App's product Swift sources: every directory under App/ but the tests and the bridge.
private func clipAppProductSwiftFiles() throws -> [String] {
    try clipSourceFiles(under: "App").filter {
        $0.hasSuffix(".swift") && !$0.hasPrefix("App/MacdowsAppTests/") && !$0.hasPrefix("App/CRBridge/")
    }
}

private func clipScanned(_ relative: String) throws -> ClipSwiftScan {
    let scan = clipSwiftScan(try clipSource(relative))
    #expect(scan.refused.isEmpty, "\(relative): \(scan.refused)")
    return scan
}

/// For the walk: the scan, or -- for a file the scanner refuses -- the file's white-space-separated
/// words joined with single spaces as the literal view and NOTHING as the code view, so a count
/// can only come out higher (comments included, no type name subtracted), never lower.
private func clipScannedOrRaw(_ relative: String) throws -> ClipSwiftScan {
    let text = try clipSource(relative)
    let scan = clipSwiftScan(text)
    if scan.refused.isEmpty { return scan }
    let folded = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return ClipSwiftScan(blanked: "", literal: folded, refused: [])
}

/// Calls of the bare function `name(` -- not `x.name(`, not `othername(`.
func clipBareCallCount(_ name: String, in code: String) -> Int {
    let parts = code.components(separatedBy: name + "(")
    guard parts.count > 1 else { return 0 }
    return (0..<(parts.count - 1)).filter { k in
        guard let before = parts[k].unicodeScalars.last else { return true }
        return !isIdentifierScalar(before) && before != "."
    }.count
}

private let appDelegatePath = "App/Macdows/AppDelegate.swift"
private let syncPath = "App/SessionControl/ClipboardSync.swift"
private let preferencesPath = "App/UI/Clipboard/ClipboardPreferences.swift"

/// The three session properties, with the type name each must not be confused with.
private let clipProperties: [(name: String, typeName: String?, writes: Int)] = [
    ("clipboardMode", "ClipboardMode", 2),
    ("clipboardByteLimit", nil, 2),
    ("clipboardEventHandler", nil, 1),
]

private let startRun = "newSession.audioPlaybackMode = AudioPlaybackPreferences.shared.sessionMode "
    + "newSession.clipboardMode = ClipboardPreferences.shared.sessionMode "
    + "newSession.clipboardByteLimit = ClipboardPreferences.sessionByteLimit "
    + "let clipboard = ClipboardSync.forSession(newSession, mode: ClipboardPreferences.shared.policyMode) "
    + "newSession.clipboardEventHandler = ClipboardSync.eventHandler(for: clipboard) "
    + "session = newSession"

private let hookRun = "driver.topologyRefresh = { [weak self, unowned newSession, clipboard] in guard let self else { return nil } "
    + "newSession.audioPlaybackMode = AudioPlaybackPreferences.shared.sessionMode "
    + "newSession.clipboardMode = ClipboardPreferences.shared.sessionMode "
    + "newSession.clipboardByteLimit = ClipboardPreferences.sessionByteLimit "
    + "clipboard.resetForReconnect(mode: ClipboardPreferences.shared.policyMode) "
    + "return ReconnectTopologyRefresh.refreeze(session: newSession, topology: self.displayTopology) }"

@Suite("adr/0026 L4 — the App's clipboard wiring, pinned as source on a closed syntax")
struct ClipboardAppPinTests {
    /// Counts the contiguous text `remote-clipboard` and the previous prefix in each App product
    /// `.swift` file (under App/, not App/MacdowsAppTests/ and not App/CRBridge/), in two views:
    /// the scanner's literal view (or, for a file the scanner refuses, the file's white-space-
    /// separated words joined with single spaces) and the file text itself, so a comment counts
    /// too. It does not look at other file types (plist, xcstrings, scripts), at MacdowsCore, or at
    /// a name built by joining pieces (for example `"remote" + "-clipboard"`). The Core pins
    /// (ClipboardRedactionTests) count the contiguous new name once and the previous prefix zero
    /// times, in the Clipboard sources of MacdowsCore only.
    @Test("the pasteboard marker name is not spelled in any App product source")
    func markerNameIsNotSpelledInTheApp() throws {
        let files = try clipAppProductSwiftFiles()
        #expect(files.count >= 20, "the walk must find the App's product sources")
        let previous = "dev." + "macdows"
        for file in files {
            let view = try clipScannedOrRaw(file).literal
            let raw = try clipSource(file)
            for text in [view, raw] {
                #expect(clipOccurrences("remote-clipboard", in: text) == 0, "\(file) spells the marker name")
                #expect(clipOccurrences(previous, in: text) == 0, "\(file) spells the previous prefix")
            }
        }
    }

    @Test("the scanner itself: comments (nested), strings, interpolations, and the refused shapes")
    func theScannerSeesWhatTheCompilerSees() {
        let scan = clipSwiftScan("a /* x /* y */ z */ b // c\n\"s.clipboardMode\" \"\\(x.clipboardMode) q\" \"e\\\"f\"")
        #expect(scan.refused.isEmpty)
        #expect(scan.blanked == "a b \"\" \"\\(x.clipboardMode)\" \"\"", "\(scan.blanked)")
        #expect(scan.literal == "a b \"s.clipboardMode\" \"\\(x.clipboardMode) q\" \"e\\\"f\"", "\(scan.literal)")
        // A string inside an interpolation is scanned as a string again.
        let nested = clipSwiftScan("x = \"a\\(f(\"s.clipboardMode\", y.clipboardMode))b\" // z")
        #expect(nested.refused.isEmpty && nested.blanked == "x = \"\\(f(\"\", y.clipboardMode))\"", "\(nested.blanked)")
        for refused in ["let a = \"\"\"\nx\n\"\"\"", "let r = #\"x\"#", "let c = 'x'", "\"\\(f(/* c */ x))\"", "\"a\nb\"", "/* open", "\"open"] {
            #expect(!clipSwiftScan(refused).refused.isEmpty, "\(refused)")
        }
        // The property counter: every spelling the rule must see counts once, the type names not.
        let decoys = [
            "newSession.clipboardMode = x", "newSession.clipboardMode=x", "s.setClipboardMode(x)",
            "s.perform(Selector(\"setClipboardMode:\"), with: x)", "s.setValue(2, forKey: \"clipboardMode\")",
            "s.setValue(2, forKey: \"ClipboardMode\")", "let k = \\CRSession.clipboardMode",
            "_ = #selector(setter: CRSession.clipboardMode)", "self._clipboardMode = x", "[s setClipboardMode:x];",
            "x = \"\\(s.clipboardMode)\"",
        ]
        for decoy in decoys {
            #expect(clipPropertyMentions("clipboardMode", typeName: "ClipboardMode", in: clipSwiftScan(decoy)) == 1, "\(decoy)")
        }
        for typeUse in ["let m: ClipboardMode = .off", "CRClipboardMode(rawValue: 1)", "ClipboardMode.forUserSetting(enabled: true)",
                        "-> CRClipboardMode {", "MacdowsCore.ClipboardMode.off", "// newSession.clipboardMode = x"] {
            #expect(clipPropertyMentions("clipboardMode", typeName: "ClipboardMode", in: clipSwiftScan(typeUse)) == 0, "\(typeUse)")
        }
        #expect(clipSwiftTokenCount("Task", in: "Task { } x.Task y") == 2)
        #expect(clipSwiftTokenCount("Task", in: "TaskGroup myTask") == 0)
    }

    /// B-1 / H-8: who writes the three properties. The walk covers every product Swift file under
    /// App/; Tools/ is ClipboardBridgeTests' for the mode only (there exactly
    /// `Tools/window-smoke/LabChannelKnobs.swift` names it); the limit and the handler have no
    /// name check across Tools/.
    @Test("B-1: in the App only AppDelegate names the three session properties: mode 2, limit 2, handler 1, in any spelling")
    func theWriters() throws {
        var walked = 0
        var mentions: [String: [String: Int]] = [:]
        for file in try clipAppProductSwiftFiles() {
            walked += 1
            let scan = try clipScannedOrRaw(file)
            for property in clipProperties {
                let count = clipPropertyMentions(property.name, typeName: property.typeName, in: scan)
                if count != 0 { mentions[property.name, default: [:]][file] = count }
            }
        }
        #expect(walked > 50, "the walk found the sources (\(walked))")
        // The files the scanner refuses (the walk above counts them on their words joined with
        // single spaces): never one of the clipboard's.
        var refused: [String] = []
        for file in try clipAppProductSwiftFiles() where !clipSwiftScan(try clipSource(file)).refused.isEmpty {
            refused.append(file)
        }
        for file in [appDelegatePath, syncPath, preferencesPath, "App/UI/Settings/SettingsPages.swift"] {
            #expect(!refused.contains(file), "\(file) must scan")
        }
        for property in clipProperties {
            #expect(mentions[property.name] == [appDelegatePath: property.writes], "\(property.name): \(mentions[property.name] ?? [:])")
        }
    }

    /// B-1 / B-4: where the writes are -- one contiguous run before the session is kept (and so
    /// before the driver and `-start`), and one inside the reconnect hook, which also resets.
    @Test("B-1 / B-4: the session-start run and the reconnect-hook run, each once, both before newSession.start()")
    func theWritesAreBeforeStart() throws {
        let code = try clipScanned(appDelegatePath).blanked
        #expect(clipOccurrences(startRun, in: code) == 1)
        #expect(clipOccurrences(hookRun, in: code) == 1)
        let begin = try #require(code.range(of: "private func beginSession("))
        let first = try #require(code.range(of: startRun))
        let driver = try #require(code.range(of: "let driver = ReconnectDriver("))
        let hook = try #require(code.range(of: hookRun))
        let start = try #require(code.range(of: "newSession.start()"))
        #expect(clipOccurrences("newSession.start()", in: code) == 1)
        #expect(begin.upperBound <= first.lowerBound && first.upperBound <= driver.lowerBound)
        #expect(driver.upperBound <= hook.lowerBound && hook.upperBound <= start.lowerBound)
        #expect(clipOccurrences("ClipboardSync.forSession(", in: code) == 1 && clipOccurrences("resetForReconnect(", in: code) == 1)
    }

    /// B-4: the reset is the state machine's, called once, in the reconnect method.
    @Test("B-4: resetForReconnect calls ClipboardSession.reset() -- the file's one call of it")
    func resetIsCalled() throws {
        let code = try clipScanned(syncPath).blanked
        #expect(clipOccurrences("reset()", in: code) == 1)
        let method = try #require(code.range(of: "func resetForReconnect(mode: ClipboardMode) {"))
        let call = try #require(code.range(of: "session.reset()"))
        let next = try #require(code[method.upperBound...].range(of: "func "))
        #expect(method.upperBound <= call.lowerBound && call.upperBound <= next.lowerBound)
    }

    /// The KVC / runtime-selector spellings the mention count cannot follow (a key built at run
    /// time) are kept out of the three clipboard files altogether.
    @Test("no setValue(, NSSelectorFromString, perform( or string Selector( in the three clipboard files")
    func noRuntimeSpellings() throws {
        for file in [appDelegatePath, syncPath, preferencesPath] {
            let code = try clipScanned(file).literal
            for needle in ["setValue(", "NSSelectorFromString", "perform(", "Selector(\"", "value(forKey", "#selector(setter:"] {
                #expect(clipOccurrences(needle, in: code) == 0, "\(file): \(needle)")
            }
        }
    }

    /// B-2: the handler to the event's disposal is synchronous code: nothing in the file hands
    /// work to another execution context, and the handler block is the one-line hop it must be.
    @Test("B-2: ClipboardSync has no Task, queue, await or delayed perform; the handler calls handle in the same call")
    func theHandlerPathIsSynchronous() throws {
        let code = try clipScanned(syncPath).blanked
        for token in ["Task", "DispatchQueue", "await", "async", "asyncAfter", "OperationQueue", "RunLoop", "Thread",
                      "afterDelay", "detached", "DispatchWorkItem"] {
            #expect(clipSwiftTokenCount(token, in: code) == 0, "\(token)")
        }
        #expect(clipOccurrences("perform(", in: code) == 0)
        #expect(clipOccurrences("static func eventHandler(for sync: ClipboardSync) -> (CRClipboardEvent) -> Void { "
            + "{ event in MainActor.assumeIsolated { sync.handle(event) } } }", in: code) == 1)
        // The teardown gate is the first statement of the handling.
        #expect(clipOccurrences("func handle(_ event: ClipboardSyncEvent) { if port.teardownInitiated { "
            + "if event.kind == .remoteData { port.discardRemoteData(of: event.source) } return }", in: code) == 1)
    }

    /// B-10: the one log call. The injected sink is what the S9 test reads; this keeps a second,
    /// direct path to the logger out of the file.
    @Test("B-10: ClipboardSync logs in one place: the sink is called once (the counter line), the logger once (the sink's default)")
    func oneLogPath() throws {
        let code = try clipScanned(syncPath).blanked
        #expect(clipOccurrences("logger.", in: code) == 1)
        #expect(clipOccurrences("static func logLine(_ line: String) { logger.notice(\"\\(line, privacy: .public)\") }", in: code) == 1)
        #expect(clipBareCallCount("log", in: code) == 1)
        #expect(clipOccurrences("guard line != lastLoggedLine else { return } lastLoggedLine = line log(line) }", in: code) == 1)
        #expect(clipOccurrences("let line = counterLine", in: code) == 1)
        for other in ["print(", "NSLog(", "os_log(", "Logger(", "debugPrint(", "dump("] {
            #expect(clipOccurrences(other, in: code) == (other == "Logger(" ? 1 : 0), "\(other)")
        }
    }

    /// B-12: the page and the controller, the audio checkbox's shape.
    @Test("B-12: the General page renders the clipboard preference's checkbox and note next to Sound; the controller defaults to .shared")
    func thePageRendersThePreference() throws {
        let pages = try clipScanned("App/UI/Settings/SettingsPages.swift").literal
        #expect(clipOccurrences("Section { SettingsRow(SettingsStrings.clipboard) { VStack(alignment: .leading, spacing: 4) { "
            + "Toggle(isOn: Binding(get: { clipboard.shareClipboard }, set: { clipboard.setShareClipboard($0) })) "
            + "{ Text(verbatim: SettingsStrings.clipboardShare) } .toggleStyle(.checkbox) "
            + "SettingsNote(text: SettingsStrings.clipboardNote) } } }", in: pages) == 1)
        #expect(clipOccurrences("SettingsNote(text: SettingsStrings.soundNote) } } } Section { SettingsRow(SettingsStrings.clipboard)", in: pages) == 1,
                "the section right after Sound's")
        #expect(pages.contains("@ObservedObject var clipboard: ClipboardPreferences"))
        let controller = try clipScanned("App/UI/Settings/SettingsWindowController.swift").literal
        #expect(controller.contains("clipboard: ClipboardPreferences = .shared"))
        #expect(controller.contains("SettingsGeneralPage(startPanel: startPanel, audioPlayback: audioPlayback, clipboard: clipboard)"))
    }

    @Test("B-12: the three strings in en / zh-Hans / ja, word for word; the note is the audio note's, the g_sound* naming")
    func strings() throws {
        let data = try Data(contentsOf: clipRepoRoot().appendingPathComponent("App/Macdows/Localizable.xcstrings"))
        let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: Any])
        func value(_ key: String, _ language: String) -> String? {
            let entry = strings[key] as? [String: Any]
            let localizations = entry?["localizations"] as? [String: Any]
            let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
            return unit?["value"] as? String
        }
        let expected: [String: [String: String]] = [
            "g_clip": ["en": "Clipboard", "zh-Hans": "剪贴板", "ja": "クリップボード"],
            "g_clip_v": ["en": "Share copied text between this Mac and the remote session", "zh-Hans": "在这台 Mac 与远程会话之间共享复制的文本",
                         "ja": "この Mac とリモートセッションの間でコピーしたテキストを共有する"],
            "g_clip_n": ["en": "Applies at the next connection.", "zh-Hans": "下次连接时生效。", "ja": "次回の接続から適用されます。"],
        ]
        for (key, languages) in expected {
            #expect((strings[key] as? [String: Any])?["extractionState"] as? String == "manual", "\(key)")
            for (language, text) in languages {
                #expect(value(key, language) == text, "\(key) \(language)")
            }
        }
        for language in ["en", "zh-Hans", "ja"] {
            #expect(value("g_clip_n", language) == value("g_sound_n", language), "\(language): the same note as Sound's")
        }
        let code = try clipScanned("App/UI/Settings/SettingsStrings.swift").literal
        for (name, key, fallback) in [("clipboard", "g_clip", "Clipboard"), ("clipboardShare", "g_clip_v", "Share copied text between this Mac and the remote session"),
                                      ("clipboardNote", "g_clip_n", "Applies at the next connection.")] {
            #expect(code.contains("static var \(name): String { String(localized: \"\(key)\", defaultValue: \"\(fallback)\""), "\(name)")
        }
    }

    /// fold 0 W-1 (P01, P02): the product wiring. `isAppActive` in `forSession` is the one place
    /// in the product where "Mac -> Windows only while Macdows is active" is decided; no offline
    /// case controls the test process's `NSApp` state, so this is a source pin only.
    @Test("W-1: forSession is the one construction, wires NSApp.isActive and the declared defaults, and nothing else")
    func theProductWiring() throws {
        let code = try clipScanned(syncPath).blanked
        #expect(clipOccurrences("static func forSession(_ crSession: CRSession, mode: ClipboardMode) -> ClipboardSync { "
            + "ClipboardSync(mode: mode, port: CRSessionClipboardPort(session: crSession), "
            + "pasteboard: SystemClipboardPasteboard(.general), isAppActive: { NSApp?.isActive ?? false }) }", in: code) == 1)
        for declared in ["notificationCenter: NotificationCenter = .default,",
                         "now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },",
                         "scheduleTimer: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Bool) -> ClipboardPollTimer = ClipboardSync.scheduledTimer,",
                         "log: @escaping @MainActor (String) -> Void = ClipboardSync.logLine) {"] {
            #expect(clipOccurrences(declared, in: code) == 1, "\(declared)")
        }
        var constructions: [String: Int] = [:]
        for file in try clipAppProductSwiftFiles() {
            let count = clipBareCallCount("ClipboardSync", in: try clipScannedOrRaw(file).literal)
            if count > 0 { constructions[file] = count }
        }
        #expect(constructions == [syncPath: 1], "\(constructions)")
        #expect(clipSwiftTokenCount("NSApp", in: code) == 1)
    }

    /// fold 0 W-3 (P05, P08): the two forwards that need stored bytes, which an unconnected
    /// session has no store for (L3's offline evidence for them is Tools/cliprdr-check), pinned
    /// as statements.
    @Test("W-3: the port's respond and take forward the bytes as given, word for word")
    func thePortForwardsBytes() throws {
        let code = try clipScanned(syncPath).blanked
        #expect(clipOccurrences("return session.respond(toClipboardDataRequest: event, bytes: bytes)", in: code) == 1)
        #expect(clipOccurrences("let took = session.takeClipboardRemoteData(event) { bytes, length in "
            + "if let bytes { taken = Array(UnsafeBufferPointer(start: bytes, count: Int(length))) } else { taken = [] } } "
            + "return took ? taken : nil", in: code) == 1)
    }

    /// fold 0 F-5 (S-2): the poll's memory is assigned in exactly three places.
    @Test("F-5: lastObservedChangeCount is assigned at ready, at a real hand-over and at the reset, nowhere else")
    func theObservationMemory() throws {
        let code = try clipScanned(syncPath).literal
        #expect(clipPropertyMentions("lastObservedChangeCount", typeName: nil, in: try clipScanned(syncPath)) == 5,
                "declaration, three assignments, one comparison")
        #expect(clipOccurrences("lastObservedChangeCount = snapshot.changeCount", in: code) == 2)
        #expect(clipOccurrences("lastObservedChangeCount = nil", in: code) == 1)
        #expect(clipOccurrences("if pasteboard.changeCount != lastObservedChangeCount { handOverSnapshot() }", in: code) == 1)
        #expect(clipOccurrences("let snapshot = takeSnapshot() lastObservedChangeCount = snapshot.changeCount post(session.clipboardReady(", in: code) == 1)
        #expect(clipOccurrences("let snapshot = takeSnapshot() lastObservedChangeCount = snapshot.changeCount post(session.pasteboardChanged(", in: code) == 1)
    }

    /// B-9 / H-4: `NSPasteboard` is named only inside the main-actor adapter.
    @Test("B-9: NSPasteboard appears in the App only inside @MainActor SystemClipboardPasteboard")
    func pasteboardOnlyOnTheMainActor() throws {
        var found: [String: Int] = [:]
        for file in try clipAppProductSwiftFiles() {
            let count = clipOccurrences("NSPasteboard", in: try clipScannedOrRaw(file).literal)
            if count > 0 { found[file] = count }
        }
        #expect(found.keys.sorted() == [syncPath], "\(found)")
        let code = try clipScanned(syncPath).literal
        let head = "@MainActor final class SystemClipboardPasteboard: ClipboardPasteboard {"
        let open = try #require(code.range(of: head))
        // The class body, by brace matching.
        var depthCount = 1
        var end = open.upperBound
        for index in code[open.upperBound...].indices {
            if code[index] == "{" { depthCount += 1 }
            if code[index] == "}" { depthCount -= 1; if depthCount == 0 { end = index; break } }
        }
        let body = code[open.upperBound..<end]
        #expect(clipOccurrences("NSPasteboard", in: String(body)) == found[syncPath], "every mention is inside the adapter")
        #expect(clipOccurrences("class ", in: String(body)) == 0, "no nested type")
        #expect(clipOccurrences("nonisolated", in: String(body)) == 0)
    }

    /// B-5 / R-5: the interval is one named constant, used once.
    @Test("B-5: the observation interval is defined once, 0.5 s, and the only interval the observation schedules with")
    func theIntervalIsOneConstant() throws {
        var definitions = 0
        for file in try clipAppProductSwiftFiles() {
            definitions += clipOccurrences("static let observationInterval", in: try clipScannedOrRaw(file).blanked)
        }
        #expect(definitions == 1)
        let code = try clipScanned(syncPath).blanked
        #expect(clipOccurrences("nonisolated static let observationInterval: TimeInterval = 0.5", in: code) == 1)
        #expect(clipOccurrences("scheduleTimer(", in: code) == 1)
        #expect(clipOccurrences("timer = scheduleTimer(Self.observationInterval)", in: code) == 1)
    }

    /// B-7: the write's options and types, one expression each.
    @Test("B-7: the write: current-host-only only when sensitive, the concealed type only when sensitive")
    func theWriteShape() throws {
        let code = try clipScanned(syncPath).literal
        #expect(clipOccurrences("let options: NSPasteboard.ContentsOptions = sensitive ? .currentHostOnly : []", in: code) == 1)
        #expect(clipOccurrences(".currentHostOnly", in: code) == 1)
        // Gate r1 I-1: the write changes the pasteboard in exactly two calls -- prepare, then one
        // writeObjects of one item holding every type. Calls on the item (`item.`) are allowed.
        // FR-8: the item is built first and each of its three sets is checked; only then the
        // observer, the clear and the one write. CO: the order is concealed type (sensitive only),
        // marker type, text LAST -- one contiguous sequence, so no reordering of the three passes.
        // (A real NSPasteboardItem cannot be made to refuse a set, so the checks are held by this
        // pin only; the order is also held by the type-list cases in ClipboardSyncWriteTests.)
        #expect(clipOccurrences("let item = NSPasteboardItem() "
            + "if sensitive { guard item.setData(Self.markerPayload, forType: Self.concealedType) else { return nil } } "
            + "guard item.setData(Self.markerPayload, forType: NSPasteboard.PasteboardType(markerType)) else { return nil } "
            + "guard item.setString(text, forType: .string) else { return nil } "
            + "preparedOptionsObserver?(options) pasteboard.prepareForNewContents(with: options) "
            + "guard pasteboard.writeObjects([item]) else { return nil } return pasteboard.changeCount }", in: code) == 1)
        #expect(clipOccurrences("item.set", in: code) == 3)
        #expect(clipOccurrences("guard item.set", in: code) == 3, "every set's result is checked")
        #expect(clipOccurrences("preparedOptionsObserver?(", in: code) == 1)
        #expect(clipOccurrences("prepareForNewContents(", in: code) == 1)
        #expect(clipOccurrences("writeObjects(", in: code) == 1)
        #expect(clipOccurrences("NSPasteboardItem()", in: code) == 1)
        for receiverCall in ["pasteboard.setString(", "pasteboard.setData(", "pasteboard.setPropertyList(", "pasteboard.declareTypes(",
                             "pasteboard.addTypes(", "pasteboard.clearContents(", "pasteboard.writeObjects([item, ", "declareTypes(",
                             "addTypes(", "clearContents("] {
            #expect(clipOccurrences(receiverCall, in: code) == 0, "\(receiverCall)")
        }
        for setter in ["setString(", "setData("] {
            #expect(clipOccurrences(setter, in: code) == clipOccurrences("item." + setter, in: code), "\(setter) only on the item")
        }
        #expect(clipOccurrences("concealedType", in: code) == 2, "declared once, written once")
        // Gate r2 m-1: the adapter's pasteboard is private, and no product file extends the adapter.
        #expect(clipOccurrences("private let pasteboard: NSPasteboard", in: code) == 1)
        #expect(clipOccurrences("let pasteboard: NSPasteboard", in: code) == 1, "the one stored reference")
        for file in try clipAppProductSwiftFiles() {
            #expect(clipOccurrences("extension SystemClipboardPasteboard", in: try clipScannedOrRaw(file).literal) == 0, "\(file)")
        }
        #expect(clipOccurrences("if let written = pasteboard.writeRemoteText(", in: code) == 1)
        #expect(clipOccurrences("session.recordOwnWrite(changeCount: written) } else {", in: code) == 1)
        #expect(clipOccurrences("writeFailures += 1", in: code) == 1)
    }
}

// MARK: - The handler on a real CRSession

/// A `CRClipboardEvent` made in the test: the class's `init` is unavailable to Swift by design
/// (only the drain builds one), so the runtime's `new` makes a zeroed one and KVC sets the fields
/// the drain would. Test code only (the App files may not use KVC, pinned above).
private func makeBridgeEvent(kind: Int, flags: UInt32 = 0, formatId: UInt32 = 0, byteCount: UInt32 = 0, status: Int = 0) throws -> CRClipboardEvent {
    let made = (CRClipboardEvent.self as AnyObject).perform(Selector(("new")))?.takeRetainedValue()
    let event = try #require(made as? CRClipboardEvent)
    event.setValue(kind, forKey: "kind")
    event.setValue(flags, forKey: "flags")
    event.setValue(formatId, forKey: "formatId")
    event.setValue(byteCount, forKey: "byteCount")
    event.setValue(status, forKey: "status")
    return event
}

@MainActor
@Suite("adr/0026 L4 — the handler on a real, unconnected CRSession", .serialized)
struct ClipboardSyncRealSessionTests {
    @Test("the installed handler maps the four kinds: ready and a text offer post (and are refused on an idle session), a data event is settled")
    func handlerOnARealSession() throws {
        let session = CRSession(host: "", user: "", passwordBytes: Data(), program: "")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("macdows.tests.clipboard.real.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("fixture real", forType: .string)
        let sync = ClipboardSync(mode: .bidirectional, port: CRSessionClipboardPort(session: session),
                                 pasteboard: SystemClipboardPasteboard(pasteboard), isAppActive: { true },
                                 notificationCenter: NotificationCenter(),
                                 scheduleTimer: { _, _ in Timer() }, log: { _ in })
        session.clipboardEventHandler = ClipboardSync.eventHandler(for: sync)
        let handler = try #require(session.clipboardEventHandler)
        #expect(!session.teardownInitiated)

        let ready = try makeBridgeEvent(kind: CRClipboardEventKind.ready.rawValue)
        #expect(ready.kind == .ready)
        handler(ready)
        #expect(sync.session.isReady, "ready reached the state machine")
        #expect(session.clipboardCounter(.commandPostFailed) == 1, "the initial announcement was posted (no lane: refused, counted)")

        let formats = try makeBridgeEvent(kind: CRClipboardEventKind.remoteFormats.rawValue, flags: 1)
        handler(formats)
        #expect(sync.session.isRequestInFlight, "flags 1 decoded as a text offer")
        #expect(session.clipboardCounter(.commandPostFailed) == 2, "the request was posted")
        #expect(session.clipboardCounter(.stallRequestPostFailed) == 1)

        let data = try makeBridgeEvent(kind: CRClipboardEventKind.remoteData.rawValue, byteCount: 4,
                                       status: CRClipboardDataStatus.OK.rawValue)
        #expect((data.value(forKey: "entrySettled") as? Bool) == false)
        handler(data)
        #expect((data.value(forKey: "entrySettled") as? Bool) == true, "settled inside the handler call")
        #expect(!sync.session.isRequestInFlight, "the answer reached the state machine")
        #expect(sync.session.counters.count(ClipboardInboundDropReason.bytesUnavailable) == 1, "an OK event whose take failed")
        #expect(session.clipboardCounter(.remoteDataUnconsumed) == 0)

        // The two other statuses, each after a fresh offer.
        handler(try makeBridgeEvent(kind: CRClipboardEventKind.remoteFormats.rawValue, flags: 1))
        handler(try makeBridgeEvent(kind: CRClipboardEventKind.remoteData.rawValue, byteCount: UInt32(ClipboardLimits.defaultMaxBytes + 2),
                                    status: CRClipboardDataStatus.notStored.rawValue))
        #expect(sync.session.counters.count(ClipboardInboundDropReason.tooLarge) == 1, "NotStored keeps its wire length")
        handler(try makeBridgeEvent(kind: CRClipboardEventKind.remoteFormats.rawValue, flags: 1))
        handler(try makeBridgeEvent(kind: CRClipboardEventKind.remoteData.rawValue, status: CRClipboardDataStatus.failed.rawValue))
        #expect(sync.session.counters.count(ClipboardInboundDropReason.remoteFailure) == 1, "Failed is a failure")

        // A data request: its format number reaches the state machine (1 is refused as a format).
        handler(try makeBridgeEvent(kind: CRClipboardEventKind.dataRequest.rawValue, formatId: 1))
        #expect(sync.session.counters.count(ClipboardRespondFailureReason.unsupportedFormat) == 1)
        handler(try makeBridgeEvent(kind: CRClipboardEventKind.dataRequest.rawValue, formatId: 13))
        #expect(sync.session.counters.count(ClipboardRespondFailureReason.unsupportedFormat) == 1)
        #expect(sync.session.counters.nonZeroEntries.allSatisfy { !$0.token.hasPrefix("respond.") || $0.token == "respond.format" },
                "13 with text on the pasteboard is answered, not refused")
    }
}

@MainActor
@Suite("adr/0026 L4 fold 0 W-3 — CRSessionClipboardPort's forwards on a real, unconnected CRSession", .serialized)
struct ClipboardPortRealSessionTests {
    @Test("W-3: bridgeCounter reads the session's counters, and the counter line carries them; the stall numbers are the enum's")
    func countersForward() throws {
        let session = CRSession(host: "", user: "", passwordBytes: Data(), program: "")
        let port = CRSessionClipboardPort(session: session)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("macdows.tests.clipboard.port.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("fixture port", forType: .string)
        let sync = ClipboardSync(mode: .bidirectional, port: port, pasteboard: SystemClipboardPasteboard(pasteboard),
                                 isAppActive: { true }, notificationCenter: NotificationCenter(),
                                 scheduleTimer: { _, _ in Timer() }, log: { _ in })
        ClipboardSync.eventHandler(for: sync)(try makeBridgeEvent(kind: CRClipboardEventKind.ready.rawValue))
        let failed = CRClipboardCounter.commandPostFailed
        #expect(session.clipboardCounter(failed) == 1)
        #expect(port.bridgeCounter(failed.rawValue) == session.clipboardCounter(failed))
        #expect(sync.counterLine.contains("bridge=[\(failed.rawValue):1]"), "\(sync.counterLine)")
        #expect(ClipboardSync.stallCounters == [CRClipboardCounter.stallRemoteDataPostFailed.rawValue,
                                                CRClipboardCounter.stallRequestPostFailed.rawValue,
                                                CRClipboardCounter.stallRequestDropped.rawValue])
        #expect(ClipboardSync.bridgeCounterCount - 1 == CRClipboardCounter.stallRequestDropped.rawValue, "the last counter")
    }

    @Test("W-3: discardRemoteData settles an unsettled RemoteData event on the session")
    func discardForwards() throws {
        let session = CRSession(host: "", user: "", passwordBytes: Data(), program: "")
        let port = CRSessionClipboardPort(session: session)
        let data = try makeBridgeEvent(kind: CRClipboardEventKind.remoteData.rawValue, byteCount: 4,
                                       status: CRClipboardDataStatus.OK.rawValue)
        #expect((data.value(forKey: "entrySettled") as? Bool) == false)
        port.discardRemoteData(of: data)
        #expect((data.value(forKey: "entrySettled") as? Bool) == true)
    }
}
