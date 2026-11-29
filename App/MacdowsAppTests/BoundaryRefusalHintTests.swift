import AppKit
import Foundation
import MacdowsCore
import Testing

// lane-boundary-refusal-hint (-bh): when the boundary gate refuses a connection for a reason the
// boundary file can fix, the Hosts window shows one banner that names the file, the key and the
// value's shape. The status line `LabBoundary.refusalLine` writes is not touched. The refusals
// here come out of the real gate (`LabBoundary.evaluate` over a fixture file and an injected
// resolver) and through `ConnectFlow.preflight`, not from hand-made values, so a new gate path
// shows up as a test failure instead of a stale model. Fixture networks and addresses are
// documentation ranges only, and the allowed segment is never the banner's own example.

private let hintAllowedSegment = "198.51.100.0/24"
private let hintHostAddress = "203.0.113.77"
private let hintExample = "192.0.2.0/24"
private let hintHome = "/Users/fixture"

private struct HintFixture {
    let directory: URL
    var file: URL { directory.appendingPathComponent("lab-boundary.env") }

    init() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("macdows-bh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func write(_ text: String) throws { try text.write(to: file, atomically: true, encoding: .utf8) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private func hintAddress(_ literal: String) -> LabBoundary.Address {
    guard let address = LabBoundary.Address(literal: literal) else { fatalError("fixture address \(literal)") }
    return address
}

/// One refusal per case, produced by the gate and carried by `ConnectFlow.preflight`.
private func hintRefusals() throws -> [(name: String, refusal: LabBoundary.Refusal, fixable: Bool)] {
    let fixture = try HintFixture()
    defer { fixture.remove() }
    let inside: (String) -> LabBoundary.Resolution = { _ in .resolved([hintAddress("198.51.100.9")]) }
    func run(host: String, path: String, resolve: @escaping (String) -> LabBoundary.Resolution) throws -> LabBoundary.Refusal {
        let result = ConnectFlow.preflight(
            host: HostID(), address: host, recordSaysPinned: false, remembersPassword: false,
            credentials: InMemoryCredentialStore(), pins: InMemoryPinStore(),
            boundary: { LabBoundary.evaluate(host: $0, boundaryFilePath: path, resolve: resolve) })
        guard case .refusedByBoundary(let refusal) = result else { throw HintFixtureError.notRefused(host) }
        return refusal
    }
    var rows: [(String, LabBoundary.Refusal, Bool)] = []
    try fixture.write("MACDOWS_LAB_ALLOWED_NETS=\"\(hintAllowedSegment)\"\n")
    rows.append(("emptyHost", try run(host: "", path: fixture.file.path, resolve: inside), false))
    rows.append(("hostDoesNotResolve", try run(host: "lab.example", path: fixture.file.path, resolve: { _ in .unresolvable }), false))
    rows.append(("hostResolvedToUnparseableAddress",
                 try run(host: "lab.example", path: fixture.file.path, resolve: { _ in .unparseableAnswer }), false))
    rows.append(("hostResolvesToNoAddress", try run(host: "lab.example", path: fixture.file.path, resolve: { _ in .resolved([]) }), false))
    rows.append(("outsideAllowedSegments",
                 try run(host: hintHostAddress, path: fixture.file.path, resolve: { _ in .resolved([hintAddress(hintHostAddress)]) }), true))
    try fixture.write("OTHER_KEY=1\n")
    rows.append(("noAllowedSegments", try run(host: hintHostAddress, path: fixture.file.path, resolve: inside), true))
    try fixture.write("MACDOWS_LAB_ALLOWED_NETS=\"not-a-network\"\n")
    rows.append(("unparseableSegment", try run(host: hintHostAddress, path: fixture.file.path, resolve: inside), true))
    let missing = fixture.directory.appendingPathComponent("absent.env").path
    rows.append(("boundaryFileUnreadable", try run(host: hintHostAddress, path: missing, resolve: inside), true))
    return rows.map { (name: $0.0, refusal: $0.1, fixable: $0.2) }
}

private enum HintFixtureError: Error { case notRefused(String) }

@MainActor
@Suite("lane -bh: the boundary refusal hint banner")
struct BoundaryRefusalHintTests {
    private static let defaultPath = hintHome + "/.config/macdows/lab-boundary.env"

    private static func model(_ refusal: LabBoundary.Refusal, home: String = hintHome) -> BannerView.Model? {
        BoundaryRefusalHint.model(for: refusal, defaultPath: defaultPath, home: home, dismiss: {})
    }

    @Test("the eight refusals are the gate's own, and the classification is the brief's: four show the hint, four do not")
    func classification() throws {
        let rows = try hintRefusals()
        #expect(rows.count == 8)
        #expect(Set(rows.map { $0.name }).count == 8)
        #expect(rows.filter { $0.fixable }.map { $0.name }.sorted()
                == ["boundaryFileUnreadable", "noAllowedSegments", "outsideAllowedSegments", "unparseableSegment"])
        for row in rows {
            #expect(BoundaryRefusalHint.fileCanFix(row.refusal) == row.fixable, "\(row.name)")
            #expect((Self.model(row.refusal) != nil) == row.fixable, "\(row.name)")
        }
        // The names above are the real cases: each refusal's own reason text matches its row.
        let byName = Dictionary(uniqueKeysWithValues: rows.map { ($0.name, $0.refusal) })
        #expect(byName["emptyHost"] == .emptyHost)
        #expect(byName["hostDoesNotResolve"] == .hostDoesNotResolve)
        #expect(byName["hostResolvedToUnparseableAddress"] == .hostResolvedToUnparseableAddress)
        #expect(byName["hostResolvesToNoAddress"] == .hostResolvesToNoAddress)
        #expect(byName["outsideAllowedSegments"] == .outsideAllowedSegments)
        #expect(byName["noAllowedSegments"] == .noAllowedSegments)
        #expect(byName["unparseableSegment"] == .unparseableSegment)
        if case .boundaryFileUnreadable? = byName["boundaryFileUnreadable"] {} else { Issue.record("unreadable") }
    }

    @Test("a shown hint names the key, the abbreviated path and the example, and never an address or a segment")
    func content() throws {
        for row in try hintRefusals() where row.fixable {
            let model = try #require(Self.model(row.refusal), Comment(rawValue: row.name))
            #expect(model.id == BoundaryRefusalHint.bannerID)
            #expect(model.tone == .warning)
            #expect(model.title == UIStrings.boundaryRefusalTitle)
            #expect(model.body.contains(LabBoundary.allowedNetsKey), Comment(rawValue: row.name))
            #expect(model.body.contains("\(LabBoundary.allowedNetsKey)='\(hintExample)'"), Comment(rawValue: row.name))
            #expect(model.body.contains("plain text"), Comment(rawValue: row.name))
            #expect(!model.body.contains(".If you"), Comment(rawValue: row.name))
            if row.name == "outsideAllowedSegments" { #expect(model.body.contains("again. If you entered a name"), Comment(rawValue: row.name)) }
            #expect(model.body.contains("no spaces around ="), Comment(rawValue: row.name))
            // The name sentence belongs to one refusal only.
            let note = UIStrings.boundaryRefusalNameNote
            #expect(model.body.hasSuffix(note) == (row.name == "outsideAllowedSegments"), Comment(rawValue: row.name))
            #expect(model.body.components(separatedBy: note).count == (row.name == "outsideAllowedSegments" ? 2 : 1), Comment(rawValue: row.name))
            for text in [model.title, model.body] {
                #expect(!text.contains(hintAllowedSegment), Comment(rawValue: row.name))
                #expect(!text.contains(hintHostAddress), Comment(rawValue: row.name))
                #expect(!text.contains("198.51.100"), Comment(rawValue: row.name))
                #expect(!text.contains("203.0.113"), Comment(rawValue: row.name))
            }
            #expect(model.actions.map(\.title) == [UIStrings.dismiss])
        }
    }

    @Test("the path is home-abbreviated: the default path for a readable file, the refusal's own path for an unreadable one")
    func path() throws {
        let noAllowed = try #require(Self.model(.noAllowedSegments))
        #expect(noAllowed.body.contains("~/.config/macdows/lab-boundary.env"))
        #expect(!noAllowed.body.contains(hintHome))
        let own = try #require(Self.model(.boundaryFileUnreadable(path: hintHome + "/elsewhere/gate.env")))
        #expect(own.body.contains("~/elsewhere/gate.env"))
        #expect(!own.body.contains("lab-boundary.env"))
        // A boundary file redirected outside home keeps its absolute path.
        let outside = try #require(Self.model(.boundaryFileUnreadable(path: "/var/gate/lab-boundary.env")))
        #expect(outside.body.contains("/var/gate/lab-boundary.env"))
        #expect(!outside.body.contains("~"))
    }

    @Test("abbreviate matches whole path components and leaves other paths alone")
    func abbreviate() {
        let abbreviate = BoundaryRefusalHint.abbreviate(path:home:)
        #expect(abbreviate("/Users/fixture/a/b", "/Users/fixture") == "~/a/b")
        #expect(abbreviate("/Users/fixture/a/b", "/Users/fixture/") == "~/a/b")
        #expect(abbreviate("/Users/fixture", "/Users/fixture") == "~")
        #expect(abbreviate("/Users/fixture2/a", "/Users/fixture") == "/Users/fixture2/a", "a sibling with the same prefix")
        #expect(abbreviate("/Users/other/a", "/Users/fixture") == "/Users/other/a")
        #expect(abbreviate("/a/b", "") == "/a/b")
        #expect(abbreviate("/a/b", "/") == "/a/b")
        #expect(abbreviate("/a/b", "//") == "/a/b")
    }

    @Test("the hint shows through the Hosts window's banner stack and the next press clears it; an allowed press shows none")
    func showAndClear() throws {
        let controller = MainWindowControllerTests.controller(records: [])
        let refusal = try #require(try hintRefusals().first { $0.name == "noAllowedSegments" }).refusal
        var dismissed = 0
        let model = try #require(BoundaryRefusalHint.model(for: refusal, defaultPath: Self.defaultPath, home: hintHome, dismiss: { dismissed += 1 }))
        controller.showBanner(model)
        #expect(controller.bannerIDs == [BoundaryRefusalHint.bannerID])
        let shown = controller.detail.bannerStack.arrangedSubviews.compactMap { $0 as? BannerView }
        #expect(shown.map(\.model.id) == [BoundaryRefusalHint.bannerID])
        shown.first?.buttons.first?.performClick(nil)
        #expect(dismissed == 1)
        controller.showBanner(model)
        controller.showBanner(model)
        #expect(controller.bannerIDs == [BoundaryRefusalHint.bannerID], "the same id replaces itself")
        controller.clearBanners()
        #expect(controller.bannerIDs.isEmpty)
        // An allowed address is not a refusal: preflight yields no refusal and so no banner.
        let result = ConnectFlow.preflight(host: HostID(), address: "198.51.100.9", recordSaysPinned: false, remembersPassword: false,
                                           credentials: InMemoryCredentialStore(), pins: InMemoryPinStore(), boundary: { _ in .allowed })
        if case .refusedByBoundary = result { Issue.record("allowed address was refused") }
        #expect(controller.bannerIDs.isEmpty)
    }
}

// MARK: - Catalog

@Suite("lane -bh: the hint's strings in en / ja / zh-Hans")
struct BoundaryRefusalHintCatalogTests {
    @Test("both keys exist in all three languages, manual, with the two placeholders once each in the body")
    func catalog() throws {
        let strings = try shellCatalogStrings()
        let path = "~/.config/macdows/lab-boundary.env"
        let key = LabBoundary.allowedNetsKey
        for name in ["bh_t", "bh_b", "bh_x"] {
            #expect((strings[name] as? [String: Any])?["extractionState"] as? String == "manual", Comment(rawValue: name))
        }
        for language in ["en", "ja", "zh-Hans"] {
            let title = try #require(shellCatalogValue(strings, "bh_t", language), "bh_t \(language)")
            let body = try #require(shellCatalogValue(strings, "bh_b", language), "bh_b \(language)")
            #expect(!title.isEmpty && !title.contains("%"), Comment(rawValue: language))
            let note = try #require(shellCatalogValue(strings, "bh_x", language), "bh_x \(language)")
            #expect(!note.contains("%") && !note.isEmpty, Comment(rawValue: language))
            #expect(note.hasPrefix(" ") == (language == "en"), Comment(rawValue: "\(language): the join space lives in the en value only"))
            #expect(body.components(separatedBy: "%1$@").count == 2, "\(language): one path placeholder")
            #expect(body.components(separatedBy: "%2$@").count == 2, "\(language): one key placeholder, in the example")
            #expect(body.contains("%2$@='\(hintExample)'"), "\(language): the example uses the key placeholder")
            #expect(placeholderSequence(body) == ["%1$@", "%2$@"], "\(language): the path first, the key second")
            #expect(sentenceCount(body) <= 4, "\(language): at most four sentences")
            // The writing rules sentence, in each language: plain text, no spaces around =, spaces between ranges.
            let rules: [String: [String]] = ["en": ["plain text", "no spaces around =", "separate several ranges with spaces", "replace the example range with the network your host is in",
                                    "straight quotes", "nothing after the closing quote"],
                                             "ja": ["プレーンテキスト", "= の前後に空白を入れず", "スペースで区切り", "ネットワークに置き換え", "半角の引用符", "閉じ引用符のあとには何も書かず"],
                                             "zh-Hans": ["纯文本", "= 两边不留空格", "空格分隔", "换成你的主机所在的网络", "引号用半角", "右引号之后不写任何内容"]]
            for piece in rules[language] ?? ["<no rules for language>"] { #expect(body.contains(piece), Comment(rawValue: "\(language) \(piece)")) }
            let folder = ["en": "folder", "ja": "フォルダ", "zh-Hans": "文件夹"][language] ?? "<none>"
            #expect(body.contains(folder), Comment(rawValue: "\(language): the folder may need creating too"))
            let rendered = String(format: body, path, key)
            #expect(rendered.contains(path), Comment(rawValue: language))
            #expect(rendered.contains(key), Comment(rawValue: language))
            #expect(rendered.contains("\(key)='\(hintExample)'"), Comment(rawValue: language))
            #expect(!rendered.contains("%"), Comment(rawValue: language))
            for text in [title, body] {
                #expect(!text.contains("!") && !text.contains("！"), Comment(rawValue: language))
                #expect(text.range(of: #"\b10\.\d|\b172\.(1[6-9]|2\d|3[01])\.|\b192\.168\."#, options: .regularExpression) == nil, Comment(rawValue: language))
            }
        }
        let en = try #require(shellCatalogValue(strings, "bh_b", "en")) + (try #require(shellCatalogValue(strings, "bh_t", "en")))
            + (try #require(shellCatalogValue(strings, "bh_x", "en")))
        for word in ["soon", "will", "planned", "yet"] { #expect(!en.lowercased().contains(word), Comment(rawValue: word)) }
    }

    /// Every placeholder in every language of every key keeps the English order and set (a swap in
    /// one language fills the key into the path's place). Whole catalog, string units only.
    @Test("placeholders keep the English set in every language of every key, and the bh_ keys the English order")
    func placeholderOrder() throws {
        let strings = try shellCatalogStrings()
        var checked = 0
        for key in strings.keys {
            for language in ["ja", "zh-Hans"] {
                guard let english = shellCatalogValue(strings, key, "en"), let other = shellCatalogValue(strings, key, language) else { continue }
                let want = placeholderSequence(english), got = placeholderSequence(other)
                guard want.contains(where: { $0.contains("$") }) else { continue }
                checked += 1
                // A translation may reorder positional placeholders; the set (each index with its
                // type) must still match. This lane's keys are held to the English order too.
                #expect(want.sorted() == got.sorted(), Comment(rawValue: "\(key) \(language)"))
                if key.hasPrefix("bh_") { #expect(want == got, Comment(rawValue: "\(key) \(language) order")) }
            }
        }
        #expect(checked >= 2, "the walk found the positional keys, bh_b among them")
    }

    @Test("the UIStrings accessors read these keys with the English default, and take the key from the constant")
    func accessors() throws {
        let strings = try shellCatalogStrings()
        let code = try hintCode("App/UI/UIStrings.swift")
        #expect(code.contains("static var boundaryRefusalTitle: String { String(localized: \"bh_t\", defaultValue: \"\(try #require(shellCatalogValue(strings, "bh_t", "en")))\""))
        let english = try #require(shellCatalogValue(strings, "bh_b", "en"))
        #expect(code.contains("forKey: \"bh_b\", value: \"\(english)\""))
        #expect(UIStrings.boundaryRefusalBody(path: "P", key: "K").contains("P") )
        #expect(code.contains("String(localized: \"bh_x\", defaultValue: \"\(try #require(shellCatalogValue(strings, "bh_x", "en")))\""))
        let hint = try hintCode("App/UI/Connect/BoundaryRefusalHint.swift")
        #expect(hint.contains("key: LabBoundary.allowedNetsKey"))
        #expect(!hint.contains("MACDOWS_LAB_ALLOWED_NETS"), "the key is never spelled a second time")
        #expect(!hint.contains("lab-boundary.env"), "the path is never spelled a second time")
    }
}

/// The `%…@` / `%…d` placeholders of `text`, in order of appearance.
private func placeholderSequence(_ text: String) -> [String] {
    guard let regex = try? NSRegularExpression(pattern: #"%(\d+\$)?[@dsfl]+"#) else { return [] }
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
}

/// Sentences by their closing mark (ASCII or full width) followed by a space or the end, so the
/// dots in the example network and the key do not count.
private func sentenceCount(_ text: String) -> Int {
    guard let regex = try? NSRegularExpression(pattern: #"[.。](\s|$)"#) else { return 0 }
    return regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
}

// MARK: - Source pins

private func hintCode(_ relative: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let text = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
        guard let marker = line.range(of: "//") else { return line }
        return line[line.startIndex..<marker.lowerBound]
    }
    return lines.joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

private func hintOccurrences(_ needle: String, in haystack: String) -> Int {
    haystack.components(separatedBy: needle).count - 1
}

@Suite("lane -bh: the AppDelegate branch and the classifier, pinned as source")
struct BoundaryRefusalHintPinTests {
    @Test("the status line stays, the hint follows it in the same arm, and the press clears banners before the gate runs")
    func branch() throws {
        let code = try hintCode("App/Macdows/AppDelegate.swift")
        #expect(hintOccurrences(
            "case .refusedByBoundary(let refusal): self.statusLabel.stringValue = LabBoundary.refusalLine(host: address, refusal: refusal) "
                + "self.showBoundaryRefusalHint(refusal) self.connectButton.isEnabled = true self.chainEnded() case .pinUnavailable",
            in: code) == 1)
        #expect(hintOccurrences("showBoundaryRefusalHint(", in: code) == 2, "one call, one declaration")
        let clear = try #require(code.range(of: "mainWindow.clearBanners()"))
        let gate = try #require(code.range(of: "ConnectFlow.preflight("))
        #expect(clear.lowerBound < gate.lowerBound, "the next press clears the hint before the gate runs")
        #expect(hintOccurrences("mainWindow.clearBanners()", in: code) == 1)
        #expect(hintOccurrences(
            "private func showBoundaryRefusalHint(_ refusal: LabBoundary.Refusal) { let model = BoundaryRefusalHint.model( "
                + "for: refusal, defaultPath: LabBoundary.defaultBoundaryFilePath(), home: NSHomeDirectory(), "
                + "dismiss: { [weak self] in self?.mainWindow.removeBanner(id: BoundaryRefusalHint.bannerID) }) "
                + "if let model { mainWindow.showBanner(model) } }",
            in: code) == 1)
    }

    @MainActor
    @Test("the banner id is the hint's own: no other banner in the App shares it")
    func bannerIDIsUnique() throws {
        #expect(BoundaryRefusalHint.bannerID == "boundary-refusal")
        let others = ["pin-unavailable", "certificate", ShellReconnectPresenter.connectionBannerID, ShellReconnectPresenter.inputBannerID]
        for other in others { #expect(BoundaryRefusalHint.bannerID != other, Comment(rawValue: other)) }
        let code = try hintCode("App/Macdows/AppDelegate.swift")
        #expect(hintOccurrences("id: \"boundary-refusal\"", in: code) == 0, "the id is spelled once, in the hint")
    }

    @Test("the classifier switches over every case with no default, and the hint logs nothing")
    func exhaustive() throws {
        let hint = try hintCode("App/UI/Connect/BoundaryRefusalHint.swift")
        #expect(!hint.contains("default:"))
        #expect(!hint.contains("log."))
        #expect(!hint.contains("Logger"))
        #expect(!hint.contains("print("))
        for name in ["emptyHost", "boundaryFileUnreadable", "noAllowedSegments", "unparseableSegment", "hostDoesNotResolve",
                     "hostResolvedToUnparseableAddress", "hostResolvesToNoAddress", "outsideAllowedSegments"] {
            #expect(hint.contains(".\(name)"), Comment(rawValue: name))
        }
    }
}
