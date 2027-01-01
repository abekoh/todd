import AppKit
import Network
import ToddCore
import UniformTypeIdentifiers
import WebKit

/// Noteを表示するページの設定。外部への通信は、どのページでもすべて止める。
///
/// AIや同期を通して書かれたJavaScriptが、開いただけで動く。Noteの内容を外へ送れないように、
/// 止める仕組みを重ね、1つでも用意できなければ表示しない。
@MainActor
enum NoteWeb {
    /// Markdownを表示するページと、その部品や添付の画像
    static let markdownScheme = "todd-note"
    /// HTMLのNote
    static let htmlScheme = "todd-html"

    static func configuration(_ handler: any WKURLSchemeHandler, for scheme: String) async throws -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: scheme)
        configuration.websiteDataStore = .nonPersistent()
        configuration.websiteDataStore.proxyConfigurations = [deadEnd]
        configuration.userContentController.add(try await blocker())
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        try disablePeerConnection(configuration.preferences)
        return configuration
    }

    /// テストで差し替える。
    static var deadEndPort: NWEndpoint.Port = 9

    /// 何も受け付けない、行き止まりのプロキシ。WebKitは、リンクが押されると、移動を止めるより先に相手へ接続する。
    /// 名前の問い合わせも含めてここに向け、ホスト名に載せた内容が外へ出ないようにする。
    /// 自分のMac宛ての接続だけは、プロキシを通らない。
    private static var deadEnd: ProxyConfiguration {
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: deadEndPort))
        proxy.allowFailover = false
        return proxy
    }

    private static var compiledBlocker: WKContentRuleList?

    /// 自分のスキームとページの中のデータのほかは、すべて止める。CSPで止まらない、事前接続なども対象になる。
    private static func blocker() async throws -> WKContentRuleList {
        if let compiledBlocker { return compiledBlocker }
        let allowed = [markdownScheme, htmlScheme, "data", "blob", "about"].map {
            #"{"trigger":{"url-filter":"^\#($0):"},"action":{"type":"ignore-previous-rules"}}"#
        }
        let rules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},"# + allowed.joined(separator: ",") + "]"
        guard let store = WKContentRuleListStore.default(),
              let list = try await store.compileContentRuleList(forIdentifier: "todd-note", encodedContentRuleList: rules)
        else { throw ToddError(.failed, "通信を止める設定を用意できません") }
        compiledBlocker = list
        return list
    }

    /// WebRTCは、CSPでもルールでも止まらない。公開のAPIには止める手段がないので、WebKitの内部の設定を使う。
    private static func disablePeerConnection(_ preferences: WKPreferences) throws {
        guard preferences.responds(to: NSSelectorFromString("_setPeerConnectionEnabled:")) else {
            throw ToddError(.failed, "このmacOSでは、WebRTCの通信を止められません")
        }
        preferences.setValue(false, forKey: "peerConnectionEnabled")
    }
}

/// Noteを表示するWebViewに共通の動き。ページの移動を止め、クリックしたリンクだけを知らせる。
class NoteWebView: WKWebView, WKNavigationDelegate, WKUIDelegate {
    private let home: URL
    private var homeLoad: CheckedContinuation<Void, any Error>?
    /// 表示していたプロセスが止まったことを知らせる。
    var stopped: () -> Void = {}

    init(home: URL, configuration: WKWebViewConfiguration) {
        self.home = home
        super.init(frame: .zero, configuration: configuration)
        navigationDelegate = self
        uiDelegate = self
        allowsLinkPreview = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    /// 最初のページを読み終えるまで待つ。
    func loadHome() async throws {
        try await withCheckedThrowingContinuation { continuation in
            finishLoading(.failure(CancellationError()))
            homeLoad = continuation
            load(URLRequest(url: home))
        }
    }

    func cancelLoading() {
        stopLoading()
        finishLoading(.failure(CancellationError()))
    }

    private func finishLoading(_ result: Result<Void, any Error>) {
        homeLoad?.resume(with: result)
        homeLoad = nil
    }

    func clicked(_ url: URL) {}

    private func isHome(_ url: URL) -> Bool {
        url.absoluteString.prefix { $0 != "#" } == home.absoluteString
    }

    // MARK: ページの移動

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if let target = action.targetFrame, !action.shouldPerformDownload {
            if target.isMainFrame, isHome(url) { return .allow }
            // `srcdoc` などの、ページの中だけで作られる枠。ここにも同じCSPがかかる。
            if !target.isMainFrame, url.scheme == "about" { return .allow }
        }
        if action.navigationType == .linkActivated { clicked(url) }
        return .cancel
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? { nil }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishLoading(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finishLoading(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finishLoading(.failure(error)) }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading(.failure(ToddError(.failed, "ページの表示が止まりました")))
        stopped()
    }

    // MARK: メニュー

    /// ページを移動したり、読み込み直したり、保存したりする項目は動かないので、出さない。
    private static let unavailableItems = [
        "Reload", "GoBack", "GoForward", "OpenLinkInNewWindow", "OpenImageInNewWindow", "OpenFrameInNewWindow", "OpenMediaInNewWindow",
        "DownloadLinkedFile", "DownloadImage", "DownloadMedia",
    ]

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        for item in menu.items where Self.unavailableItems.contains(where: { item.identifier?.rawValue == "WKMenuItemIdentifier\($0)" }) {
            menu.removeItem(item)
        }
    }
}

// MARK: Markdown

/// 同梱のページでMarkdownを表示する。本文の中のHTMLは動かないので、クリックしたリンクは確認せずに開く。
final class MarkdownWebView: NoteWebView {
    private let openLink: (URL) -> Void

    init(paths: ToddPaths, openLink: @escaping (URL) -> Void) async throws {
        self.openLink = openLink
        let configuration = try await NoteWeb.configuration(MarkdownPageHandler(paths: paths), for: NoteWeb.markdownScheme)
        super.init(home: URL(string: "\(NoteWeb.markdownScheme)://note/index.html")!, configuration: configuration)
        // 添付とドロップは、編集しているときだけ受け取る。
        unregisterDraggedTypes()
        // 読み込むまでの間に、白い背景を見せない。
        if responds(to: NSSelectorFromString("_setDrawsBackground:")) { setValue(false, forKey: "drawsBackground") }
        try await loadHome()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    override func clicked(_ url: URL) {
        guard url.scheme == MarkdownStyler.attachmentScheme else { return openLink(url) }
        // ページでは、リンクの全体を置き換えて渡している。編集欄のリンクと同じ形に戻す。
        let link = url.absoluteString.dropFirst(MarkdownStyler.attachmentScheme.count + 1)
        if let original = link.removingPercentEncoding.flatMap({ URL(string: "\(MarkdownStyler.attachmentScheme):\($0)") }) { openLink(original) }
    }

    /// `id` が前と同じなら、読んでいた位置を保つ。
    func show(_ text: String, id: String, colors: NoteColors) async throws {
        _ = try await callAsyncJavaScript(
            "await showNote(note)", arguments: ["note": ["id": id, "text": text, "colors": colors.values, "isDark": colors.isDark] as [String: Any]],
            contentWorld: .page
        )
    }
}

/// 同梱のページと、添付の画像を渡す。
private final class MarkdownPageHandler: NSObject, WKURLSchemeHandler {
    private static let policy = "default-src 'none'; script-src \(NoteWeb.markdownScheme):; style-src \(NoteWeb.markdownScheme): 'unsafe-inline'; "
        + "img-src \(NoteWeb.markdownScheme): data:; base-uri 'none'; form-action 'none'"

    private let paths: ToddPaths
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(paths: ToddPaths) { self.paths = paths }

    func webView(_ webView: WKWebView, start request: any WKURLSchemeTask) {
        guard let url = request.request.url else { return }
        let id = ObjectIdentifier(request), paths = paths
        tasks[id] = Task {
            // 同期フォルダのファイルは、読むのに時間がかかることがある。
            let result = await Task.detached { Result { try Self.content(of: url, paths) } }.value
            guard !Task.isCancelled else { return }
            tasks[id] = nil
            switch result {
            case .success(let (data, type)): request.respond(data, type: type, policy: Self.policy, to: url)
            case .failure(let error): request.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop request: any WKURLSchemeTask) {
        tasks.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    private nonisolated static func content(of url: URL, _ paths: ToddPaths) throws -> (Data, String) {
        if url.path() == "/attachment" {
            let file = try paths.attachment(at: url.query(percentEncoded: true)?.removingPercentEncoding ?? "")
            guard let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image), let name = type.preferredMIMEType else {
                throw ToddError(.invalidInput, "画像ではありません: \(file.lastPathComponent)")
            }
            return (try Data(contentsOf: file), name)
        }
        let name = url.path().dropFirst()
        guard let folder = resources, name.wholeMatch(of: /(?:vendor\/)?[a-z-]+(?:\.min)?\.(?:html|css|js)/) != nil else { throw URLError(.fileDoesNotExist) }
        let type = switch url.pathExtension {
        case "html": "text/html"
        case "css": "text/css"
        default: "text/javascript"
        }
        return (try Data(contentsOf: folder.appending(path: name)), type)
    }

    /// 同梱した部品の場所。アプリの外で動くテストでは、リポジトリのものを使う。
    private nonisolated static var resources: URL? {
        if let bundled = PluginCatalog.bundledResource("note-view") { return bundled }
        #if DEBUG
        return URL(filePath: #filePath).appending(path: "../../../Resources/note-view").standardizedFileURL
        #else
        return nil
        #endif
    }
}

// MARK: HTML

/// HTMLのNoteを、1枚のページとして表示する。JavaScriptは動くが、通信も、ファイルやアプリの機能の呼び出しもできない。
final class HTMLWebView: NoteWebView {
    private static let policy = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval' data: blob:; style-src 'unsafe-inline' data: blob:; "
        + "img-src data: blob:; font-src data: blob:; media-src data: blob:; worker-src data: blob:; connect-src data: blob:; base-uri 'none'; form-action 'none'"

    private let page = HTMLPageHandler(policy: policy)
    private let openLink: (URL) -> Void
    /// URLを見せて、開いてよいかを尋ねる。テストで差し替える。
    var confirm: (URL) async -> Bool = { _ in false }
    private(set) var source: String?
    private var canAsk = true

    /// Noteごとに別の場所として扱い、保存したデータを、ほかのNoteから読めないようにする。
    init(openLink: @escaping (URL) -> Void) async throws {
        self.openLink = openLink
        let configuration = try await NoteWeb.configuration(page, for: NoteWeb.htmlScheme)
        super.init(home: URL(string: "\(NoteWeb.htmlScheme)://\(UUID().uuidString.lowercased())/")!, configuration: configuration)
        confirm = { [weak self] in await self?.askToOpen($0) ?? false }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    /// 読み直すときは、読んでいた位置に戻す。
    func show(_ html: String) async throws {
        let isFirst = url == nil
        // ページのJavaScriptから書き換えられないように、別の環境で調べる。
        let position = isFirst ? nil : try? await evaluateJavaScript("[scrollX, scrollY]", contentWorld: .defaultClient) as? [Double]
        source = html
        page.html = html
        try await loadHome()
        guard let position, position.count == 2 else { return }
        _ = try? await evaluateJavaScript("scrollTo(\(position[0]), \(position[1]))", contentWorld: .defaultClient)
    }

    // MARK: リンク

    /// JavaScriptは、リンクを自分で押して、URLに載せた内容を外へ送れる。必ず確かめ、操作がないまま続けて尋ねさせない。
    override func clicked(_ url: URL) {
        guard canAsk else { return }
        canAsk = false
        Task {
            if !ExternalLink.isAllowed(url) {
                openLink(url)
            } else if await confirm(url) {
                openLink(url)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        canAsk = true
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        canAsk = true
        super.keyDown(with: event)
    }

    private func askToOpen(_ url: URL) async -> Bool {
        guard let window else { return false }
        let alert = NSAlert()
        alert.messageText = "ブラウザーでリンクを開きますか？"
        alert.informativeText = Self.description(of: url)
        alert.addButton(withTitle: "開く")
        alert.addButton(withTitle: "キャンセル")
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    /// 長いURLは途中を省き、長さを示す。内容を載せて送ろうとしていることに気付けるようにする。
    static func description(of url: URL) -> String {
        let text = url.absoluteString
        return text.count <= 400 ? text : "\(text.prefix(300))…\(text.suffix(60))\n\n(長いURLです。全部で\(text.count)文字あります)"
    }
}

private final class HTMLPageHandler: NSObject, WKURLSchemeHandler {
    private let policy: String
    var html = ""

    init(policy: String) { self.policy = policy }

    func webView(_ webView: WKWebView, start request: any WKURLSchemeTask) {
        guard let url = request.request.url, url.path() == "/" else { return request.didFailWithError(URLError(.fileDoesNotExist)) }
        request.respond(Data(html.utf8), type: "text/html", policy: policy, to: url)
    }

    func webView(_ webView: WKWebView, stop request: any WKURLSchemeTask) {}
}

extension WKURLSchemeTask {
    fileprivate func respond(_ data: Data, type: String, policy: String, to url: URL) {
        let headers = [
            "Content-Type": type.hasPrefix("text/") ? "\(type); charset=utf-8" : type, "Content-Length": String(data.count),
            "Content-Security-Policy": policy, "X-Content-Type-Options": "nosniff", "X-DNS-Prefetch-Control": "off",
            "Referrer-Policy": "no-referrer", "Cache-Control": "no-store",
        ]
        didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
        didReceive(data)
        didFinish()
    }
}

// MARK: 配色

/// ページに渡す色
struct NoteColors: Equatable {
    let isDark: Bool
    let values: [String: String]

    init(_ configuration: AppearanceConfiguration, isDark: Bool) {
        self.isDark = isDark
        var values: [String: String] = [:]
        NSAppearance(named: isDark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            values = [
                "background": configuration.background, "text": configuration.text, "secondary": configuration.secondaryText,
                "border": configuration.tertiaryText.withAlphaComponent(0.25), "field": configuration.field, "attention": configuration.attention,
                "link": configuration.palette == nil ? .linkColor : configuration.accentColor ?? .linkColor,
            ].mapValues(Self.css)
        }
        self.values = values
    }

    private static func css(_ color: NSColor) -> String {
        let color = color.usingColorSpace(.sRGB) ?? .black
        func byte(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return "rgba(\(byte(color.redComponent)), \(byte(color.greenComponent)), \(byte(color.blueComponent)), \(color.alphaComponent))"
    }
}
