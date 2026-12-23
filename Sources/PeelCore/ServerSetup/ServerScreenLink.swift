import Foundation

/// `peel://server` opens the screen a server is set up and looked after on
/// (docs/server-setup.md), and does nothing else: it carries nothing, so
/// anyone may write one, Jamie too.
public enum ServerScreenLink {
    public static let text = "peel://server"

    public static func isOne(_ url: URL) -> Bool { url.absoluteString.lowercased() == text }
}
