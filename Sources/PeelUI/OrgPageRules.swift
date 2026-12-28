import Foundation

/// What an `OrgPageRequest`'s web view may save, and how it words a page
/// that did not load: plain rules, without WebKit's types, which the iPhone's
/// sheet (`OrgPageSheet`) and the Mac's strut pages (`StrutPage`) apply.
public enum OrgPageRules {
    /// Whether a navigation may become a download: only strut's own page
    /// (the main frame, started by the main frame, on the server's strut's UI),
    /// never a frame in it, which holds what the server or an agent wrote.
    public static func mayDownload(isMainFrame: Bool, sourceIsMainFrame: Bool, served: Bool) -> Bool {
        isMainFrame && sourceIsMainFrame && served
    }

    /// Whether a frame in strut's `page` holds a page of the web, as strut's
    /// side panel opens beside an app, by the frame's origin
    /// (`PageMedia.origin`). An app's frame, or a file's, has none, and
    /// strut's own has the page's.
    public static func isWeb(frame origin: String?, in page: URL?) -> Bool {
        guard let origin, origin.hasPrefix("https://") || origin.hasPrefix("http://") else { return false }
        return page.flatMap(OrgPageRequest.origin(of:)).map { $0 != origin } ?? false
    }

    /// The name a download is saved as: what a server suggested, cut to its
    /// last path component, so it cannot leave its folder; `download` when
    /// nothing usable is left.
    public static func filename(_ suggested: String) -> String {
        let last = suggested
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map { String($0.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }) }?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return last.isEmpty || last == "." || last == ".." ? "download" : String(last.prefix(200))
    }

    /// Why a main-frame answer with this HTTP `status` is not shown, or nil
    /// when it is one the page may show.
    public static func failure(status: Int) -> String? {
        guard status >= 400 else { return nil }
        switch status {
        case 401, 403: return String(localized: "The server did not let this device open it (HTTP \(status)).", table: "Shared")
        case 404: return String(localized: "The server has nothing there (HTTP 404).", table: "Shared")
        case 500...: return String(localized: "The server had a problem answering (HTTP \(status)).", table: "Shared")
        default: return String(localized: "The server answered with HTTP \(status).", table: "Shared")
        }
    }
}
