import AppKit
import PeelAgent
import PeelCore
import PeelUI
import SwiftUI
import WebKit

/// A Strut app in a window of its own, in a regular window (not full screen), so the person
/// need not go back and forth between the app and the conversation. Same rules as `AppPage`: a store that keeps nothing, `WebPane.limit`. Opening the same app again brings its window forward. Never described with its address, which holds strut's key.
@MainActor
final class StrutAppWindows {
    static let shared = StrutAppWindows()

    private var open: [String: Entry] = [:]
    private var boxOpen: [String: BoxEntry] = [:]

    private struct Entry {
        let window: NSWindow
        let coordinator: AppPage.Coordinator
        let view: InputWebView
        let closing: NSObjectProtocol
    }

    private struct BoxEntry {
        let window: NSWindow
        let coordinator: BoxPageView.Coordinator
        let view: InputWebView
        let page: OrgPageRequest
        let closing: NSObjectProtocol
    }

    func show(_ page: StrutPage, link: OpenURLAction, model: AppModel?, openApp: @escaping (StrutAppLink) -> Void) {
        let baseKey = page.shownApp.map { "\($0.peer ?? "")/\($0.app?.name ?? page.name)" } ?? page.name
        let input = page.server.appLink(page.url, from: nil)?.input
        let key = input.map { "\(baseKey)?\($0)" } ?? baseKey
        if let existing = open[key] {
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        WebPane.limit(configuration)
        let coordinator = AppPage.Coordinator(page: page, open: link, moved: { _ in }, openApp: openApp)
        let wallet = StrutWalletBridge.install(in: configuration, for: page, model: model)
        let view = InputWebView(frame: .zero, configuration: configuration)
        wallet?.attach(view)
        coordinator.wallet = wallet
        view.navigationDelegate = coordinator
        view.uiDelegate = coordinator
        view.allowsLinkPreview = false
        coordinator.watch(view)
        view.load(URLRequest(url: page.url))

        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = NSSize(width: min(1100, screen.width), height: min(760, screen.height))
        let frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = page.name
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentView = view
        window.center()
        let closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.closed(key) }
        }
        open[key] = Entry(window: window, coordinator: coordinator, view: view, closing: closing)
        window.makeKeyAndOrderFront(nil)
    }

    /// Opens a linked box's app page (`OrgPageRequest`) authenticated as that
    /// box's member in a new Peel window, using a non-persistent data store and
    /// `page.handOver` + bearer auth (`BoxPageView.Coordinator`). Opening the
    /// exact same URL again brings its window forward.
    func show(_ page: OrgPageRequest, link: OpenURLAction) {
        let key = page.url.absoluteString
        if let existing = boxOpen[key] {
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(
            WKUserScript(source: page.handOver, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        WebPane.limit(configuration)
        let coordinator = BoxPageView.Coordinator(page: page, open: link, failed: {})
        let view = InputWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = coordinator
        view.uiDelegate = coordinator
        view.allowsLinkPreview = false
        view.load(page.request)

        let title = page.title.flatMap { $0.isEmpty ? nil : "\($0) · \(page.workspace)" } ?? page.workspace
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = NSSize(width: min(1100, screen.width), height: min(760, screen.height))
        let frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentView = view
        window.center()
        let closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.boxClosed(key) }
        }
        boxOpen[key] = BoxEntry(window: window, coordinator: coordinator, view: view, page: page, closing: closing)
        window.makeKeyAndOrderFront(nil)
    }

    /// Closes any open box app window whose box is no longer linked, dropping its token.
    func boxesChanged(_ boxes: Boxes) {
        let gone = boxOpen.values.filter { !boxes.shows($0.page) }
        for entry in gone { entry.window.close() }
    }

    private func closed(_ key: String) {
        guard let entry = open.removeValue(forKey: key) else { return }
        NotificationCenter.default.removeObserver(entry.closing)
        entry.coordinator.wallet?.detach()
        entry.view.stopLoading()
        entry.view.navigationDelegate = nil
        entry.view.uiDelegate = nil
    }

    private func boxClosed(_ key: String) {
        guard let entry = boxOpen.removeValue(forKey: key) else { return }
        NotificationCenter.default.removeObserver(entry.closing)
        entry.view.stopLoading()
        entry.view.navigationDelegate = nil
        entry.view.uiDelegate = nil
    }
}
