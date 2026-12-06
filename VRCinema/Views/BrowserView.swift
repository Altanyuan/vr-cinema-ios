import SwiftUI
import UIKit
import WebKit

// MARK: - 地址栏输入解析

enum BrowserAddressResolver {
    /// 把地址栏输入解析成 URL：完整网址直接用；域名自动补 https（局域网地址补 http）；
    /// 带空格或不像域名的当搜索词，走必应搜索。非 http/https 的 scheme 返回 nil。
    static func resolve(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if text.contains("://") {
            guard let url = URL(string: text),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else { return nil }
            return url
        }

        let hostPart = text.split(separator: "/").first.map(String.init) ?? text
        let hostOnly = hostPart.split(separator: ":").first.map(String.init) ?? hostPart
        let looksLikeHost = !text.contains(" ")
            && (hostOnly.contains(".") || hostOnly == "localhost")
            && hostOnly.rangeOfCharacter(from: .whitespaces) == nil

        if looksLikeHost {
            let scheme = isLocalHost(hostOnly) ? "http" : "https"
            return URL(string: "\(scheme)://\(text)")
        }

        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.bing.com"
        components.path = "/search"
        components.queryItems = [URLQueryItem(name: "q", value: text)]
        return components.url
    }

    private static func isLocalHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" || lower.hasSuffix(".local") { return true }
        let prefixes = ["127.", "192.168.", "10.", "172.16.", "172.17.", "172.18.", "172.19.",
                        "172.20.", "172.21.", "172.22.", "172.23.", "172.24.", "172.25.",
                        "172.26.", "172.27.", "172.28.", "172.29.", "172.30.", "172.31."]
        return prefixes.contains { lower.hasPrefix($0) }
    }
}

// MARK: - 浏览器状态与 WebView 持有者

/// 持有唯一的 WKWebView（切 tab 不重建、不丢页面），汇总导航状态与探测结果。
/// 零收集：不保存浏览历史、不上报；只有用户主动收藏的网址落本地文件。
final class BrowserViewModel: ObservableObject {
    @Published var addressText = ""
    @Published var pageTitle = ""
    @Published var currentURL: URL?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var errorMessage: String?
    @Published private(set) var detected: [DetectedVideo] = []
    @Published private(set) var segmentHintSeen = false
    @Published private(set) var mseSeen = false
    /// 主框架撞上媒体文件（被拦下记入清单）的次数，界面据此自动弹探测清单。
    @Published private(set) var mediaNavigationCount = 0

    var isEditingAddress = false

    let webView: WKWebView
    private let coordinator: BrowserCoordinator
    private var observations: [NSKeyValueObservation] = []

    private static let maxDetected = 100

    init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.applicationNameForUserAgent = "Version/17.0 Safari/605.1.15"

        let script = WKUserScript(source: SnifferScript.source,
                                  injectionTime: .atDocumentStart,
                                  forMainFrameOnly: false)
        config.userContentController.addUserScript(script)

        let coordinator = BrowserCoordinator()
        self.coordinator = coordinator
        // 弱引用代理，避免 webView -> 配置 -> handler -> coordinator -> 本对象 的保留环。
        config.userContentController.add(
            WeakScriptMessageHandler(delegate: coordinator),
            name: SnifferScript.handlerName
        )

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.keyboardDismissMode = .interactive
        coordinator.viewModel = self

        observeWebView()
    }

    deinit {
        observations.forEach { $0.invalidate() }
        webView.stopLoading()
        webView.configuration.userContentController
            .removeScriptMessageHandler(forName: SnifferScript.handlerName)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    private func observeWebView() {
        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
                self?.progress = webView.estimatedProgress
            },
            webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
                self?.pageTitle = webView.title ?? ""
            },
            webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
                guard let self else { return }
                self.currentURL = webView.url
                if !self.isEditingAddress, let url = webView.url {
                    self.addressText = url.absoluteString
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] webView, _ in
                self?.canGoBack = webView.canGoBack
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] webView, _ in
                self?.canGoForward = webView.canGoForward
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] webView, _ in
                self?.isLoading = webView.isLoading
            }
        ]
    }

    // MARK: 导航

    func loadAddressBarInput() {
        guard let url = BrowserAddressResolver.resolve(addressText) else {
            errorMessage = "地址看不懂，请输入网址或搜索词（只支持 http/https）"
            return
        }
        load(url)
    }

    func load(_ url: URL) {
        errorMessage = nil
        clearDetected()
        addressText = url.absoluteString
        webView.load(URLRequest(url: url))
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() {
        errorMessage = nil
        webView.reload()
    }
    func stop() { webView.stopLoading() }

    /// 接管播放前先暂停页面里的视频，避免两个声音一起响。
    func pausePageVideos() {
        webView.evaluateJavaScript(
            "document.querySelectorAll('video').forEach(function(v){try{v.pause()}catch(e){}})",
            completionHandler: nil
        )
    }

    // MARK: 探测结果

    /// 展示清单：已有 HLS 主清单时，TS 条目多半是它的分片，折叠掉并计数说明；
    /// 没有主清单时 TS 直链照常列出（标注「也可能是分片」）。
    var visibleDetected: [DetectedVideo] {
        let hasHLS = detected.contains { $0.isHLS }
        guard hasHLS else { return detected }
        return detected.filter { !$0.isTS }
    }

    var foldedSegmentCount: Int {
        detected.count - visibleDetected.count
    }

    var playableCount: Int {
        visibleDetected.filter { $0.isPlayable }.count
    }

    func clearDetected() {
        detected = []
        segmentHintSeen = false
        mseSeen = false
    }

    /// 清空并让页面脚本重新上报（脚本侧去重表也一起清）。
    func clearAndRescan() {
        clearDetected()
        webView.evaluateJavaScript(
            "window.__vrSnifferReset && window.__vrSnifferReset()",
            completionHandler: nil
        )
    }

    func rescan() {
        webView.evaluateJavaScript(
            "window.__vrSnifferScan && window.__vrSnifferScan(true)",
            completionHandler: nil
        )
    }

    /// 处理脚本回传。只认白名单字段与类型，校验长度与 scheme，
    /// 绝不执行页面回传的任何代码。
    func handleScriptMessage(_ body: Any) {
        guard let dict = body as? [String: Any],
              let type = dict["type"] as? String else { return }

        switch type {
        case "segmentHint":
            segmentHintSeen = true
        case "mse":
            mseSeen = true
        case "media":
            guard let urlString = dict["url"] as? String,
                  urlString.count <= 4096 else { return }
            let sourceRaw = (dict["source"] as? String) ?? ""
            let source = DetectedVideo.SourceKind(rawValue: sourceRaw) ?? .network
            let contentType = String(((dict["contentType"] as? String) ?? "").prefix(128))
            let pageTitle = String(((dict["pageTitle"] as? String) ?? "").prefix(300))
            addDetected(urlString: urlString, source: source,
                        contentType: contentType, pageTitle: pageTitle)
        default:
            return
        }
    }

    /// 主框架直接导航到媒体文件时也记一条（导航本身会被取消，留在原页面）。
    func handleMediaNavigation(_ url: URL) {
        addDetected(urlString: url.absoluteString, source: .navigation,
                    contentType: "", pageTitle: pageTitle)
        mediaNavigationCount += 1
    }

    private func addDetected(urlString: String,
                             source: DetectedVideo.SourceKind,
                             contentType: String,
                             pageTitle: String) {
        guard let result = VideoURLClassifier.classify(urlString: urlString,
                                                       contentType: contentType) else { return }
        if result.isSegmentLike {
            segmentHintSeen = true
            return
        }

        if let index = detected.firstIndex(where: { $0.urlString == urlString }) {
            // 同一地址重复命中：保留更可信的来源，标题缺失时补上。
            if source.priority < detected[index].source.priority {
                detected[index].source = source
            }
            if detected[index].pageTitle.isEmpty && !pageTitle.isEmpty {
                detected[index].pageTitle = pageTitle
                detected[index].title = VideoURLClassifier.inferredTitle(
                    urlString: urlString, pageTitle: pageTitle)
            }
            sortDetected()
            return
        }

        guard detected.count < Self.maxDetected else { return }
        let title = result.format == "BLOB"
            ? (pageTitle.isEmpty ? "页面内嵌视频" : pageTitle)
            : VideoURLClassifier.inferredTitle(urlString: urlString, pageTitle: pageTitle)
        detected.append(DetectedVideo(
            urlString: urlString,
            format: result.format,
            source: source,
            pageTitle: pageTitle,
            title: title,
            isPlayable: result.isPlayable,
            isSegmentLike: false,
            firstSeen: Date()
        ))
        sortDetected()
    }

    /// 排序：可播优先，HLS 主清单最前，其次页面视频，再按发现顺序；blob 垫底。
    private func sortDetected() {
        detected.sort { a, b in
            if a.isPlayable != b.isPlayable { return a.isPlayable }
            if a.isHLS != b.isHLS { return a.isHLS }
            if a.source.priority != b.source.priority {
                return a.source.priority < b.source.priority
            }
            return a.firstSeen < b.firstSeen
        }
    }
}

/// WKUserContentController 强引用 handler，用弱代理断环。
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - 导航 / UI 代理

final class BrowserCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    weak var viewModel: BrowserViewModel?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == SnifferScript.handlerName else { return }
        viewModel?.handleScriptMessage(message.body)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" || scheme == "about" else {
            // tel:/mailto:/itms-apps: 等外跳一律拦下，不离开 App。
            decisionHandler(.cancel)
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if isMainFrame,
           VideoURLClassifier.isDirectMediaFileURL(url.absoluteString) {
            // 点到了媒体文件本身：不导航过去（会变成一片黑），记入探测清单。
            viewModel?.handleMediaNavigation(url)
            decisionHandler(.cancel)
            return
        }
        if isMainFrame,
           (navigationAction.navigationType == .linkActivated
            || navigationAction.navigationType == .formSubmitted) {
            // 站内点链接去新页面：旧页面的探测结果清掉，避免张冠李戴。
            // 重定向是 .other，不清；后退/前进不清，靠 didFinish 补扫。
            viewModel?.clearDetected()
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // 主框架响应本身是视频/HLS（如无扩展名的直链）：拦下并记入清单。
        if navigationResponse.isForMainFrame,
           let url = navigationResponse.response.url,
           let mime = navigationResponse.response.mimeType,
           VideoURLClassifier.classify(urlString: url.absoluteString,
                                       contentType: mime) != nil {
            viewModel?.handleMediaNavigation(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        viewModel?.errorMessage = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        viewModel?.errorMessage = nil
        // 后退/前进命中缓存时脚本可能不重跑，主动补扫一次（force 绕过去重）。
        viewModel?.rescan()
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        report(error)
    }

    private func report(_ error: Error) {
        let nsError = error as NSError
        // 主动停止 / 被新导航打断 / 媒体响应被我们拦下，都不是错误。
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        viewModel?.errorMessage = "页面加载失败：\(nsError.localizedDescription)"
    }

    // target=_blank / window.open：在当前 WebView 打开，不新建窗口。
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            viewModel?.clearDetected()
            webView.load(navigationAction.request)
        }
        return nil
    }

    // JS alert / confirm / prompt：正常弹窗，找不到呈现者时直接回调，绝不卡死页面。
    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        presentAlert(title: frame.request.url?.host ?? "网页提示",
                     message: message,
                     actions: [("好", .default, { completionHandler() })],
                     fallback: completionHandler)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        presentAlert(title: frame.request.url?.host ?? "网页提示",
                     message: message,
                     actions: [("取消", .cancel, { completionHandler(false) }),
                               ("确定", .default, { completionHandler(true) })],
                     fallback: { completionHandler(false) })
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard let presenter = Self.topViewController() else {
            completionHandler(nil)
            return
        }
        let alert = UIAlertController(title: frame.request.url?.host ?? "网页提示",
                                      message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            completionHandler(nil)
        })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        presenter.present(alert, animated: true)
    }

    private func presentAlert(title: String,
                              message: String,
                              actions: [(String, UIAlertAction.Style, () -> Void)],
                              fallback: @escaping () -> Void) {
        guard let presenter = Self.topViewController() else {
            fallback()
            return
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        for (title, style, handler) in actions {
            alert.addAction(UIAlertAction(title: title, style: style) { _ in handler() })
        }
        presenter.present(alert, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

private struct BrowserWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 浏览器页

/// M4 网页嗅探：内置浏览器 + 视频探测清单 + 网址收藏。
/// 保持竖屏（App 默认方向）；点探测结果用现有 PlayerView 全屏 VR 播放，
/// 播放页自己切横屏、退出恢复竖屏，与媒体库/服务器页一致。
struct BrowserView: View {
    @EnvironmentObject private var store: LibraryStore
    @StateObject private var viewModel = BrowserViewModel()
    @StateObject private var bookmarkStore = BrowserBookmarkStore()
    @FocusState private var addressFocused: Bool
    @State private var showDetected = false
    @State private var showBookmarks = false
    @State private var playing: PlayingContext?

    private let accent = Color(red: 1.0, green: 0.67, blue: 0.24)

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                addressBar
                if viewModel.isLoading {
                    ProgressView(value: min(max(viewModel.progress, 0), 1))
                        .progressViewStyle(.linear)
                        .tint(accent)
                }
                if let error = viewModel.errorMessage {
                    errorBanner(error)
                }
                ZStack {
                    BrowserWebView(webView: viewModel.webView)
                    if viewModel.currentURL == nil {
                        startPage
                    }
                }
                bottomBar
            }
            .navigationTitle(viewModel.pageTitle.isEmpty ? "浏览器" : viewModel.pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showDetected) {
                detectedSheet
            }
            .sheet(isPresented: $showBookmarks) {
                bookmarksSheet
            }
            .fullScreenCover(item: $playing) { context in
                PlayerView(items: context.items, startIndex: context.index, store: store)
            }
            .onChange(of: viewModel.mediaNavigationCount) { _, count in
                if count > 0 { showDetected = true }
            }
            .onChange(of: addressFocused) { _, focused in
                viewModel.isEditingAddress = focused
                if !focused, let url = viewModel.currentURL {
                    viewModel.addressText = url.absoluteString
                }
            }
        }
    }

    // MARK: 地址栏

    private var addressBar: some View {
        HStack(spacing: 8) {
            Button { viewModel.goBack() } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!viewModel.canGoBack)

            Button { viewModel.goForward() } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!viewModel.canGoForward)

            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("输入网址或搜索词", text: $viewModel.addressText)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit {
                        addressFocused = false
                        viewModel.loadAddressBarInput()
                    }
                if addressFocused && !viewModel.addressText.isEmpty {
                    Button {
                        viewModel.addressText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 10))

            if viewModel.isLoading {
                Button { viewModel.stop() } label: {
                    Image(systemName: "xmark")
                }
            } else {
                Button { viewModel.reload() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(viewModel.currentURL == nil)
            }
        }
        .font(.body)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text(message)
                .font(.footnote)
                .lineLimit(2)
            Spacer()
            Button("重试") { viewModel.reload() }
                .font(.footnote.bold())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.yellow.opacity(0.15))
    }

    // MARK: 起始页（未打开任何网页时；不自动联网）

    private var startPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("网页视频探测", systemImage: "globe")
                        .font(.title3.bold())
                    Text("在上方输入网址打开网页，页面里的视频会被自动探测到，点底部「探测」就能用 VR 模式播放。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("说明：普通网页视频（MP4、HLS 等）可以抓；主流流媒体平台的 DRM 加密视频抓不了，本 App 也不做破解。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if !bookmarkStore.bookmarks.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("网址收藏")
                            .font(.headline)
                        ForEach(bookmarkStore.bookmarks) { bookmark in
                            Button {
                                if let url = URL(string: bookmark.url) {
                                    viewModel.load(url)
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "star.fill")
                                        .foregroundStyle(accent)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(bookmark.title)
                                            .lineLimit(1)
                                            .foregroundStyle(.primary)
                                        Text(bookmark.url)
                                            .font(.caption)
                                            .lineLimit(1)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .background(Color(white: 0.15),
                                            in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }
                }
            }
            .padding()
        }
        .background(Color(.systemBackground))
    }

    // MARK: 底部工具栏

    private var bottomBar: some View {
        HStack(spacing: 0) {
            Button { showBookmarks = true } label: {
                toolbarLabel("收藏", systemImage: "star")
            }
            .frame(maxWidth: .infinity)

            Button { toggleBookmark() } label: {
                toolbarLabel(isCurrentBookmarked ? "已收藏" : "收藏本页",
                             systemImage: isCurrentBookmarked ? "star.fill" : "star")
            }
            .frame(maxWidth: .infinity)
            .disabled(viewModel.currentURL == nil)

            Button { showDetected = true } label: {
                ZStack(alignment: .topTrailing) {
                    toolbarLabel("探测视频", systemImage: "play.rectangle.on.rectangle")
                    if viewModel.playableCount > 0 {
                        Text("\(viewModel.playableCount)")
                            .font(.caption2.bold())
                            .foregroundStyle(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent, in: Capsule())
                            .offset(x: 14, y: -6)
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 8)
        .background(Color(white: 0.1))
    }

    private func toolbarLabel(_ title: String, systemImage: String) -> some View {
        VStack(spacing: 3) {
            Image(systemName: systemImage)
                .font(.title3)
            Text(title)
                .font(.caption2)
        }
    }

    private var isCurrentBookmarked: Bool {
        guard let url = viewModel.currentURL else { return false }
        return bookmarkStore.contains(url: url.absoluteString)
    }

    private func toggleBookmark() {
        guard let url = viewModel.currentURL else { return }
        if bookmarkStore.contains(url: url.absoluteString) {
            bookmarkStore.remove(url: url.absoluteString)
        } else {
            bookmarkStore.add(title: viewModel.pageTitle, url: url.absoluteString)
        }
    }

    // MARK: 探测清单

    private var detectedSheet: some View {
        NavigationStack {
            Group {
                if viewModel.visibleDetected.isEmpty {
                    ContentUnavailableView {
                        Label("还没探测到视频", systemImage: "video.slash")
                    } description: {
                        Text(emptyDetectedText)
                    } actions: {
                        Button("重新探测") { viewModel.rescan() }
                    }
                } else {
                    List {
                        Section {
                            ForEach(viewModel.visibleDetected) { video in
                                detectedRow(video)
                            }
                        } header: {
                            Text("探测到 \(viewModel.visibleDetected.count) 条，点一条用 VR 模式播放")
                        } footer: {
                            Text(detectedFooterText)
                        }
                    }
                }
            }
            .navigationTitle("探测到的视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("清空") { viewModel.clearAndRescan() }
                        .disabled(viewModel.visibleDetected.isEmpty
                                  && !viewModel.segmentHintSeen && !viewModel.mseSeen)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("刷新") { viewModel.rescan() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showDetected = false }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var emptyDetectedText: String {
        if viewModel.mseSeen || viewModel.segmentHintSeen {
            return "页面在用分片流（MSE/HLS 分片）播放，但没抓到可直接接管的主清单。可以先在页面里点播放，再回来刷新探测；DRM 加密平台的视频抓不了。"
        }
        return "先打开一个含视频的网页，必要时在页面里点一下播放，再回来刷新。DRM 加密平台（如主流流媒体）的视频抓不了，本 App 不做破解。"
    }

    private var detectedFooterText: String {
        var notes: [String] = []
        if viewModel.foldedSegmentCount > 0 {
            notes.append("另有 \(viewModel.foldedSegmentCount) 条 TS 分片已折叠（已有 HLS 主清单，播主清单即可）。")
        } else if viewModel.segmentHintSeen {
            notes.append("页面还有 HLS/DASH 分片请求，已过滤不逐条列出。")
        }
        if viewModel.mseSeen {
            notes.append("页面用了 MSE 分片播放，blob 地址无法直接接管，优先选清单里的 M3U8/直链。")
        }
        notes.append("HLS 走系统硬解；MKV 等格式走全格式解码。")
        return notes.joined(separator: "\n")
    }

    private func detectedRow(_ video: DetectedVideo) -> some View {
        Button {
            guard video.isPlayable else { return }
            play(video)
        } label: {
            HStack(spacing: 12) {
                Text(video.format)
                    .font(.caption.bold())
                    .foregroundStyle(video.isPlayable ? .black : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(video.isPlayable ? accent : Color(white: 0.25),
                                in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 3) {
                    Text(video.title)
                        .lineLimit(2)
                        .foregroundStyle(video.isPlayable ? .primary : .secondary)
                    Text(video.detailLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(video.urlString)
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if video.isPlayable {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(accent)
                }
            }
        }
        .disabled(!video.isPlayable)
    }

    private func play(_ video: DetectedVideo) {
        viewModel.pausePageVideos()
        let item = MediaItem(source: .remote(url: video.urlString), title: video.title)
        showDetected = false
        // 等 sheet 收起再弹全屏播放，避免两个呈现打架。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            playing = PlayingContext(items: [item], index: 0)
        }
    }

    // MARK: 网址收藏清单

    private var bookmarksSheet: some View {
        NavigationStack {
            Group {
                if bookmarkStore.bookmarks.isEmpty {
                    ContentUnavailableView {
                        Label("还没有网址收藏", systemImage: "star.slash")
                    } description: {
                        Text("打开网页后点底部「收藏本页」，常用网址就会出现在这里，只存在本机。")
                    }
                } else {
                    List {
                        ForEach(bookmarkStore.bookmarks) { bookmark in
                            Button {
                                showBookmarks = false
                                if let url = URL(string: bookmark.url) {
                                    viewModel.load(url)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(bookmark.title)
                                        .lineLimit(1)
                                        .foregroundStyle(.primary)
                                    Text(bookmark.url)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                bookmarkStore.remove(bookmarkStore.bookmarks[index])
                            }
                        }
                    }
                }
            }
            .navigationTitle("网址收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showBookmarks = false }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
}
