import AppKit
import Foundation
import Testing

// Help ▸ Acknowledgements, offline: the menu item's route to the Hosts window's controller, one
// window however often it is chosen, the notices text as it is in the file, the missing-file line,
// the read-only text view, Close Window, and source pins. The test bundle does not carry
// THIRD_PARTY_NOTICES.md, so every controller built in these cases is given an explicit URL: the
// repository's tracked copy, a file this test writes, a path in the temporary directory that is
// never written, or none. The one exception is the controller the menu route reaches
// (`hosts.acknowledgements`): `MainWindowController` builds it with no argument, so it takes the
// default URL, and that case does not check what the URL gives. The real ⌘W and the bundled
// resource's path are only visible in a running App and are not checked here.

private func ackRepoRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

private func ackSource(_ relative: String) throws -> String {
    try String(contentsOf: ackRepoRoot().appendingPathComponent(relative), encoding: .utf8)
}

/// Line comments removed, whitespace folded (the same stripping as `MainMenuTests`).
private func ackCodeOnly(_ text: String) -> String {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
        guard let marker = line.range(of: "//") else { return line }
        return line[line.startIndex..<marker.lowerBound]
    }
    return lines.joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

private func ackOccurrences(of needle: String, in haystack: String) -> Int {
    haystack.components(separatedBy: needle).count - 1
}

/// A window whose key state the test decides (the xctest host cannot make a window key).
private final class AckKeyStateWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor
@Suite("Help ▸ Acknowledgements — the third-party notices window, offline", .serialized)
struct AcknowledgementsWindowTests {
    static var noticesURL: URL { ackRepoRoot().appendingPathComponent("THIRD_PARTY_NOTICES.md") }

    static func temporaryFile(_ bytes: [UInt8]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ack-\(UUID().uuidString).md")
        try Data(bytes).write(to: url)
        return url
    }

    // MARK: - Menu route

    @Test("Help ▸ Acknowledgements reaches showAcknowledgements: on the bound Hosts controller; choosing it twice shows one window")
    func menuRouteOpensOneWindow() throws {
        _ = NSApplication.shared
        let hosts = MainWindowControllerTests.controller(records: [])
        defer { hosts.window?.orderOut(nil); hosts.acknowledgements.window?.orderOut(nil) }
        #expect(MainWindowController.instancesRespond(to: MainMenu.acknowledgementsAction))

        let menus = MainMenu.build()
        let help = try #require(menus.mainMenu.items[5].submenu)
        let item = help.items[2]
        #expect(item.action == MainMenu.acknowledgementsAction)
        #expect(item.target == nil, "built nil-target")
        #expect(item.keyEquivalent.isEmpty && item.keyEquivalentModifierMask.isEmpty, "no key equivalent")
        #expect(MainMenu.bindShowHosts(in: menus.mainMenu, to: hosts))
        #expect(item.target === hosts, "bound: reachable while no Macdows window is key")
        #expect(hosts.validateMenuItem(item))

        let title = AcknowledgementsStrings.title
        let before = NSApp.windows.filter { $0.title == title && $0.isVisible }.count
        #expect(NSApp.sendAction(MainMenu.acknowledgementsAction, to: item.target, from: item))
        let first = try #require(hosts.acknowledgements.window)
        #expect(first.isVisible)
        #expect(NSApp.sendAction(MainMenu.acknowledgementsAction, to: item.target, from: item))
        let second = try #require(hosts.acknowledgements.window)
        #expect(first === second, "the same window, not a second one")
        #expect(NSApp.windows.filter { $0.title == title && $0.isVisible }.count == before + 1)

        first.close()
        #expect(!first.isVisible)
        #expect(NSApp.sendAction(MainMenu.acknowledgementsAction, to: item.target, from: item))
        #expect(first.isVisible, "chosen again after closing: the same window comes back")
        #expect(hosts.acknowledgements.window === first)
    }

    // MARK: - Shape and text

    @Test("the window is titled m_ack, resizable, released-on-close off; the text view is read-only, selectable, plain, monospaced, scrolling")
    func windowShape() throws {
        let controller = AcknowledgementsWindowController(noticesURL: Self.noticesURL)
        let window = try #require(controller.window)
        #expect(window.title == AcknowledgementsStrings.title)
        #expect(window.accessibilityLabel() == AcknowledgementsStrings.title)
        #expect(window.styleMask.contains(.resizable))
        #expect(window.styleMask.contains(.closable) && window.styleMask.contains(.titled))
        #expect(!window.isReleasedWhenClosed)
        #expect(window.minSize == AcknowledgementsWindowController.minimumSize)
        let text = controller.textView
        #expect(!text.isEditable)
        #expect(text.isSelectable)
        #expect(!text.isRichText)
        #expect(text.font == NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular))
        #expect(text.textColor == NSColor.textColor)
        #expect(text.backgroundColor == NSColor.textBackgroundColor)
        #expect(text.drawsBackground)
        #expect(text.enclosingScrollView != nil && text.enclosingScrollView === window.contentView)
        controller.show()
        #expect(window.isVisible)
        window.orderOut(nil)
    }

    @Test("the notices file's text is shown byte for byte, unrendered")
    func showsTheNotices() throws {
        let expected = try String(contentsOf: Self.noticesURL, encoding: .utf8)
        #expect(expected.contains("FreeRDP"), "the repository's notices file was read")
        let controller = AcknowledgementsWindowController(noticesURL: Self.noticesURL)
        #expect(controller.loadedNotices)
        #expect(controller.textView.string == expected)
        #expect(controller.textView.string.contains("## "), "Markdown headings stay as text")

        let small = try Self.temporaryFile(Array("# Title\n\n*kept* as text\n".utf8))
        defer { try? FileManager.default.removeItem(at: small) }
        #expect(AcknowledgementsWindowController(noticesURL: small).textView.string == "# Title\n\n*kept* as text\n")
    }

    @Test("no URL, a missing file or non-UTF-8 bytes: the window still opens and shows only ack_missing")
    func missingNotices() throws {
        #expect(!AcknowledgementsStrings.missing.isEmpty)
        let invalid = try Self.temporaryFile([0x41, 0xFF, 0xFE, 0x42])
        defer { try? FileManager.default.removeItem(at: invalid) }
        let absent = FileManager.default.temporaryDirectory.appendingPathComponent("ack-absent-\(UUID().uuidString).md")
        for url in [nil, absent, invalid] as [URL?] {
            let controller = AcknowledgementsWindowController(noticesURL: url)
            #expect(!controller.loadedNotices)
            #expect(controller.textView.string == AcknowledgementsStrings.missing, "\(String(describing: url))")
            #expect(!controller.textView.isEditable && controller.textView.isSelectable)
            controller.show()
            #expect(controller.window?.isVisible == true)
            controller.window?.orderOut(nil)
        }
        let empty = try Self.temporaryFile([])
        defer { try? FileManager.default.removeItem(at: empty) }
        let fromEmpty = AcknowledgementsWindowController(noticesURL: empty)
        #expect(fromEmpty.loadedNotices, "an empty file is read, not missing")
        #expect(fromEmpty.textView.string == "")
    }

    // MARK: - Close Window

    @Test("Close Window validates only while this window is key and orders the window out")
    func closeWindow() throws {
        let close = try #require(MainMenu.build().mainMenu.items[1].submenu?.items.last)
        #expect(close.action == MainMenu.closeWindowAction)
        let other = NSMenuItem(title: "other", action: NSSelectorFromString("someUnrelatedAction:"), keyEquivalent: "")
        let controller = AcknowledgementsWindowController(noticesURL: nil)
        #expect(controller.validateMenuItem(close) == false, "not key")
        #expect(controller.validateMenuItem(other) == true, "validates nothing else")
        controller.show()
        #expect(controller.window?.isVisible == true)
        controller.closeKeyWindow(nil)
        #expect(controller.window?.isVisible == false, "performClose ordered it out")
        #expect(controller.window != nil)
        let key = AckKeyStateWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
        key.isReleasedWhenClosed = false
        controller.window = key
        #expect(controller.validateMenuItem(close) == true, "key: enabled")
    }

    // MARK: - Source pins

    @Test("source pins: the selector is named once in MainMenu, the resource name matches project.yml, AppDelegate stays untouched")
    func sourcePins() throws {
        let menu = ackCodeOnly(try ackSource("App/Macdows/MainMenu.swift"))
        #expect(ackOccurrences(of: "\"showAcknowledgements:\"", in: menu) == 1)
        let controller = ackCodeOnly(try ackSource("App/UI/Acknowledgements/AcknowledgementsWindowController.swift"))
        #expect(!controller.contains("\"showAcknowledgements:\""))
        #expect(!controller.contains("\"closeKeyWindow:\""))
        #expect(controller.contains("static let resourceName = \"THIRD_PARTY_NOTICES\""))
        #expect(controller.contains("static let resourceExtension = \"md\""))
        let main = ackCodeOnly(try ackSource("App/UI/Main/MainWindowController.swift"))
        #expect(main.contains("private(set) lazy var acknowledgements = AcknowledgementsWindowController()"))
        #expect(main.contains("@objc func showAcknowledgements(_ sender: Any?) { acknowledgements.show() }"))
        #expect(ackOccurrences(of: "AcknowledgementsWindowController(", in: main) == 1, "built in one place only")
        #expect(!main.contains("\"showAcknowledgements:\""))

        let project = try ackSource("App/project.yml")
        #expect(project.contains("- path: ../\(AcknowledgementsWindowController.resourceName).\(AcknowledgementsWindowController.resourceExtension)"))
        #expect(FileManager.default.fileExists(atPath: Self.noticesURL.path))

        let delegate = ackCodeOnly(try ackSource("App/Macdows/AppDelegate.swift"))
        #expect(!delegate.contains("Acknowledgements"))
    }
}
