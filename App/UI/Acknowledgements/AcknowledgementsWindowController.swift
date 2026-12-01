import AppKit

/// Help ▸ Acknowledgements: a window that shows the third-party notices the App bundle carries
/// (`THIRD_PARTY_NOTICES.md`, copied into the bundle's resources by `App/project.yml`).
///
/// The text is shown as it is in the file -- the Markdown source, not rendered -- in the
/// monospaced system font, because the licence texts in it are aligned in columns. The text view
/// is read-only and selectable, inside a scroll view, and the window can be resized. Colours are
/// the dynamic system text colours, so they follow the appearance; there is no material.
///
/// `MainWindowController` owns one instance (`acknowledgements`), built on first use, the way it
/// owns the Settings window, so choosing the item again brings the same window forward. Closing
/// only orders the window out (`isReleasedWhenClosed = false`). File ▸ Close Window (⌘W,
/// `MainMenu.closeWindowAction`) closes it while it is key.
///
/// The file is read once, in `init`. When it cannot be read -- no URL, no file, a read error, or
/// bytes that are not UTF-8 -- the window still opens and the text view holds the one line
/// `AcknowledgementsStrings.missing`; no alert is shown.
@MainActor
final class AcknowledgementsWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    /// The notices file's name and extension in the bundle's resources (`App/project.yml`).
    static let resourceName = "THIRD_PARTY_NOTICES"
    static let resourceExtension = "md"
    static let windowSize = NSSize(width: 640, height: 560)
    static let minimumSize = NSSize(width: 420, height: 300)

    /// The notices file in the main bundle's resources, or nil when the bundle has none.
    static var bundledNoticesURL: URL? {
        Bundle.main.url(forResource: resourceName, withExtension: resourceExtension)
    }

    let textView: NSTextView
    /// True when the notices file was read; false when the text view shows the missing line.
    let loadedNotices: Bool

    /// `noticesURL` is the file to show; the default is the main bundle's copy. Tests pass their
    /// own URL, so they do not depend on the test bundle's resources.
    init(noticesURL: URL? = AcknowledgementsWindowController.bundledNoticesURL) {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.autoresizingMask = [.width, .height]
        guard let textView = scrollView.documentView as? NSTextView else {
            fatalError("NSTextView.scrollableTextView() returned no text view")
        }
        self.textView = textView

        let notices = Self.loadText(from: noticesURL)
        loadedNotices = notices != nil
        textView.isRichText = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.string = notices ?? AcknowledgementsStrings.missing

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.windowSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.minSize = Self.minimumSize
        window.title = AcknowledgementsStrings.title
        window.setAccessibilityLabel(AcknowledgementsStrings.title)
        scrollView.frame = NSRect(origin: .zero, size: Self.windowSize)
        window.contentView = scrollView
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The file's text, or nil when there is no URL, the file cannot be read, or its bytes are
    /// not valid UTF-8.
    private static func loadText(from url: URL?) -> String? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Shows the window and makes it key.
    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// File ▸ Close Window (⌘W): the standard close of this window (`performClose`, the red
    /// button's path). Enabled only while this window is key.
    @objc func closeKeyWindow(_ sender: Any?) {
        window?.performClose(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == MainMenu.closeWindowAction else { return true }
        return window?.isKeyWindow == true
    }
}

/// The Acknowledgements window's strings, from `Localizable.xcstrings` (en / zh-Hans / ja). The
/// title reuses the menu item's key `m_ack` with the same default value as `MainMenu.swift`.
enum AcknowledgementsStrings {
    static var title: String { String(localized: "m_ack", defaultValue: "Acknowledgements", comment: "Help menu: Acknowledgements item") }
    static var missing: String { String(localized: "ack_missing", defaultValue: "The third-party notices could not be read from this copy of Macdows.", comment: "Acknowledgements window: shown instead of the notices when the file cannot be read") }
}
