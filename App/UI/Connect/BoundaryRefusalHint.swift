import Foundation
import MacdowsCore

/// The hint banner shown when the boundary gate refuses a connection for a reason the boundary
/// file can fix. The status line `LabBoundary.refusalLine` writes stays as it is; this is the
/// plain-language half: which file, which key, how the value is written.
///
/// A pure function of the refusal and the file's path. It takes neither the host's address nor a
/// resolved address nor the file's contents, so none of them can reach the text.
enum BoundaryRefusalHint {
    /// The banner's id: one hint at a time, replaced where it stands, removed by `clearBanners()`
    /// at the next press like every other banner.
    static let bannerID = "boundary-refusal"

    /// Whether editing the boundary file can change this refusal. Exhaustive on purpose: a new
    /// `LabBoundary.Refusal` case does not compile until someone decides which side it is on.
    static func fileCanFix(_ refusal: LabBoundary.Refusal) -> Bool {
        switch refusal {
        case .boundaryFileUnreadable, .noAllowedSegments, .unparseableSegment, .outsideAllowedSegments:
            return true
        case .emptyHost, .hostDoesNotResolve, .hostResolvedToUnparseableAddress, .hostResolvesToNoAddress:
            return false
        }
    }

    /// Only this refusal can come from a host NAME whose addresses are not all inside the listed
    /// ranges (the gate needs every resolved address inside), so only it gets the extra sentence.
    static func namesEveryResolvedAddress(_ refusal: LabBoundary.Refusal) -> Bool {
        if case .outsideAllowedSegments = refusal { return true }
        return false
    }

    /// `path` with a leading `home` shown as `~`. Matches whole path components only, and leaves
    /// the path alone for an empty or root `home` and for a path outside it.
    static func abbreviate(path: String, home: String) -> String {
        guard !home.isEmpty, home != "/" else { return path }
        let base = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard !base.isEmpty else { return path }
        if path == base { return "~" }
        if path.hasPrefix(base + "/") { return "~" + path.dropFirst(base.count) }
        return path
    }

    /// The banner for `refusal`, or nil when the boundary file cannot help. `defaultPath` is where
    /// the gate looks (`LabBoundary.defaultBoundaryFilePath()`); a refusal that carries the path it
    /// failed to read is shown with that one.
    static func model(for refusal: LabBoundary.Refusal, defaultPath: String, home: String,
                      dismiss: @escaping () -> Void) -> BannerView.Model? {
        guard fileCanFix(refusal) else { return nil }
        let path: String
        if case .boundaryFileUnreadable(let unreadable) = refusal { path = unreadable } else { path = defaultPath }
        return BannerView.Model(
            id: bannerID, title: UIStrings.boundaryRefusalTitle,
            body: UIStrings.boundaryRefusalBody(
                path: abbreviate(path: path, home: home), key: LabBoundary.allowedNetsKey,
                nameNote: namesEveryResolvedAddress(refusal)),
            tone: .warning, actions: [.init(title: UIStrings.dismiss, handler: dismiss)])
    }
}
