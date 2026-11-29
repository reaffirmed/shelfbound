import ShelfCore
import SwiftUI
import WebKit

/// A web page inside the app, sharing cookies with the sites' bot checks and sign-ins.
/// When an installed source knows the page as a work, "Open in Shelfbound" goes to it.
@MainActor
struct InAppBrowser: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let link: BrowserLink
    @State private var browser = BrowserState()
    @State private var found: WorkKey?
    @State private var lookedUp: URL?

    var body: some View {
        NavigationStack {
            BrowserWebView(link: link, state: browser)
                .ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) {
                    if browser.progress < 1 {
                        ProgressView(value: browser.progress)
                            .progressViewStyle(.linear)
                            .accessibilityLabel("Loading")
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let found {
                        Button {
                            openWork(found)
                        } label: {
                            Label("Open in Shelfbound", systemImage: "books.vertical")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.bar)
                    }
                }
                .navigationTitle(browser.title.isEmpty ? (browser.url?.host ?? link.url.host ?? "") : browser.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button { browser.webView?.goBack() } label: { Image(systemName: "chevron.backward") }
                            .disabled(!browser.canGoBack)
                            .accessibilityLabel("Back")
                        Spacer()
                        Button { browser.webView?.goForward() } label: { Image(systemName: "chevron.forward") }
                            .disabled(!browser.canGoForward)
                            .accessibilityLabel("Forward")
                        Spacer()
                        Button {
                            if browser.progress < 1 { browser.webView?.stopLoading() } else { browser.webView?.reload() }
                        } label: { Image(systemName: browser.progress < 1 ? "xmark" : "arrow.clockwise") }
                            .accessibilityLabel(browser.progress < 1 ? "Stop loading" : "Reload")
                        Spacer()
                        if model.settings.allowSharing, let url = browser.url {
                            ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                                .accessibilityLabel("Share")
                            Spacer()
                        }
                        Button { openURL(browser.url ?? link.url) } label: { Image(systemName: "safari") }
                            .accessibilityLabel("Open in Safari")
                    }
                }
        }
        .task(id: browser.url) { await lookUp(browser.url) }
    }

    /// Asks the installed sources whether they know the page, once per address.
    private func lookUp(_ url: URL?) async {
        guard let url, url != lookedUp else { return }
        lookedUp = url
        found = nil
        // Let the address settle; redirects come in quick succession.
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard !Task.isCancelled else { return }
        let key = await model.findWork(at: url)
        guard !Task.isCancelled else { return }
        withAnimation { found = key }
    }

    private func openWork(_ key: WorkKey) {
        model.openFoundWork(key, title: browser.title)
        dismiss()
    }
}

/// What the browser's toolbar shows, kept up to date by the web view.
@MainActor
@Observable
final class BrowserState {
    var title = ""
    var url: URL?
    var progress: Double = 0
    var canGoBack = false
    var canGoForward = false
    @ObservationIgnored weak var webView: WKWebView?
}

struct BrowserWebView: UIViewRepresentable {
    let link: BrowserLink
    let state: BrowserState

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.allowsBackForwardNavigationGestures = true
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        context.coordinator.watch(view)
        state.webView = view
        var request = URLRequest(url: link.url)
        for (name, value) in link.headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        view.load(request)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.observations.removeAll()
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let state: BrowserState
        var observations: [NSKeyValueObservation] = []

        init(state: BrowserState) { self.state = state }

        func watch(_ view: WKWebView) {
            let state = state
            observations = [
                view.observe(\.title, options: [.initial, .new]) { view, _ in
                    MainActor.assumeIsolated { state.title = view.title ?? "" }
                },
                view.observe(\.url, options: [.initial, .new]) { view, _ in
                    MainActor.assumeIsolated { state.url = view.url }
                },
                view.observe(\.estimatedProgress, options: [.initial, .new]) { view, _ in
                    MainActor.assumeIsolated { state.progress = view.isLoading ? view.estimatedProgress : 1 }
                },
                view.observe(\.isLoading, options: [.new]) { view, _ in
                    MainActor.assumeIsolated { state.progress = view.isLoading ? view.estimatedProgress : 1 }
                },
                view.observe(\.canGoBack, options: [.initial, .new]) { view, _ in
                    MainActor.assumeIsolated { state.canGoBack = view.canGoBack }
                },
                view.observe(\.canGoForward, options: [.initial, .new]) { view, _ in
                    MainActor.assumeIsolated { state.canGoForward = view.canGoForward }
                },
            ]
        }

        /// Links that open a new window load here instead.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }

        /// Other apps' links (mail, the App Store) go to the system.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .allow }
            if ["http", "https", "about", "data", "blob"].contains(scheme) { return .allow }
            if scheme == DeepLink.scheme {
                AppModel.shared.handle(url: url)
                return .cancel
            }
            await UIApplication.shared.open(url)
            return .cancel
        }
    }
}
