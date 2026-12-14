import AppKit
import WebKit

// 仅向平台自身的页面发起请求。WebKit 管理登录态，不把 Cookie、密码或令牌复制到本地配置。
@MainActor final class PlatformSession: NSObject, WKUIDelegate, WKNavigationDelegate, NSWindowDelegate {
    enum Service { case apple, netease }
    let service: Service
    let view: WKWebView
    private var panel: NSWindow?
    private var popups = [NSWindow]()
    private var loadError: String?
    private var started = false
    private var completion: (() -> Void)?
    private var isApple: Bool { service == .apple }
    private var origin: String { isApple ? "https://music.apple.com" : "https://music.163.com" }

    init(_ service: Service, isolated: Bool = false) {
        self.service = service
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = isolated ? .nonPersistent() : .default()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1090, height: 740), configuration: configuration)
        super.init()
        view.uiDelegate = self
        view.navigationDelegate = self
    }

    private func start() {
        if started && loadError == nil { return }
        loadError = nil
        started = true
        view.load(URLRequest(url: URL(string: origin + (isApple ? "/cn/new" : "/"))!))
    }

    func show(completion: @escaping () -> Void) {
        self.completion = completion
        start()
        if panel == nil {
            let window = makeWindow()
            window.title = isApple ? "Apple Music · music.apple.com" : "网易云音乐 · music.163.com"
            let done = NSButton(title: "完成登录", target: self, action: #selector(finish))
            done.bezelStyle = .rounded
            let reload = NSButton(title: "重新载入", target: self, action: #selector(refresh))
            let tip = NSTextField(labelWithString: "请在官网完成登录，然后点击“完成登录”返回歌单桥。")
            let gap = NSView()
            gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let strip = NSStackView(views: [tip, gap, reload, done])
            strip.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
            let stack = NSStackView(views: [strip,view])
            stack.orientation = .vertical
            stack.spacing = 0
            window.contentView = stack
            strip.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            window.setContentSize(NSSize(width: 1080,height: 730))
            window.center()
            panel = window
        }
        panel?.makeKeyAndOrderFront(nil)
        if !isApple { Task { await self.promptNetEase() } }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 660),
                              styleMask: [.titled,.closable,.resizable,.miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 640, height: 470)
        return window
    }

    @objc private func finish() {
        panel?.close()
        let callback = completion
        completion = nil
        callback?()
    }

    @objc private func refresh() {
        started = false
        start()
        if !isApple { Task { await self.promptNetEase() } }
    }

    private func promptNetEase() async {
        guard (try? await ready()) != nil else { return }
        _ = try? await view.evaluateJavaScript("""
        if (location.origin === 'https://music.163.com') {
            document.querySelector('a[data-action="login"]')?.click();
        }
        """)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === panel {
            for child in Array(popups) { child.close() }
            view.pauseAllMediaPlayback(completionHandler: {})
        } else { popups.removeAll { $0 === window } }
    }

    // 支持 Apple 账户弹出的独立验证窗口，由平台自行处理验证码。
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let popup = WKWebView(frame: .zero, configuration: configuration)
        popup.uiDelegate = self
        popup.navigationDelegate = self
        let window = makeWindow()
        window.title = isApple ? "Apple 账户" : "网易云音乐"
        window.contentView = popup
        window.center()
        popups.append(window)
        window.makeKeyAndOrderFront(nil)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) { webView.window?.close() }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard navigationAction.targetFrame?.isMainFrame != false else { decisionHandler(.allow); return }
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if url.absoluteString == "about:blank" { decisionHandler(.allow); return }
        let domains = isApple ? ["apple.com", "apple.com.cn", "icloud.com"] : ["163.com","netease.com"]
        let host = url.host?.lowercased() ?? ""
        let trusted = domains.contains { host == $0 || host.hasSuffix("." + $0) }
        decisionHandler(url.scheme == "https" && trusted ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === view && (error as NSError).code != NSURLErrorCancelled {
            loadError = "平台连接失败，请检查网络后重新载入。"
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === view { started = false }
    }

    func ready() async throws {
        start()
        let check = isApple ? "typeof window.MusicKit?.getInstance?.()?.api?.music === 'function'" : "document.readyState !== 'loading'"
        let js = "location.origin === '\(origin)' && (\(check))"
        for _ in 0..<120 {
            try Task.checkCancellation()
            if let loadError { throw BridgeError(loadError) }
            if let ok = try? await view.evaluateJavaScript(js) as? Bool, ok { return }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw BridgeError("平台尚未就绪，请在账号窗口重新载入后重试。")
    }

    func netease(_ path: String) async throws -> Data {
        guard !isApple, path.hasPrefix("/api/") else { throw BridgeError("网易云地址无效。") }
        try await ready()
        let script = """
        if (location.origin !== 'https://music.163.com') throw new Error();
        const response = await fetch(path, {credentials:'same-origin',redirect:'error',signal:AbortSignal.timeout(20000)});
        if (!response.ok) throw new Error();
        return await response.text();
        """
        guard let text = try? await view.callAsyncJavaScript(script, arguments: ["path":path], in: nil,
                                                             contentWorld: .defaultClient) as? String else {
            throw BridgeError("网易云未返回歌单，请检查网络或重新登录。")
        }
        return Data(text.utf8)
    }
}

struct Connection: Equatable {
    var region: String
    var authorized: Bool
}

@MainActor protocol Catalog: LibraryAPI {
    func connect() async throws -> Connection
    func search(_ region: String, _ term: String) async throws -> [Song]
}

@MainActor final class AppleCatalog: Catalog {
    typealias Dict = [String: Any]
    let session: PlatformSession

    init(_ session: PlatformSession) { self.session = session }

    func connect() async throws -> Connection {
        try await session.ready()
        let state = """
        if (location.origin !== 'https://music.apple.com') throw new Error();
        const kit = MusicKit.getInstance();
        return {logged:!!kit.isAuthorized,region:kit.storefrontId || 'cn'};
        """
        guard let info = try? await session.view.callAsyncJavaScript(state, arguments: [:], in: nil, contentWorld: .page) as? Dict
        else { throw BridgeError("未能连接 Apple Music，请重新载入。") }
        let logged = info["logged"] as? Bool == true
        var region = info["region"] as? String
        if logged {
            let result = try await request("/v1/me/storefront")
            region = (result["data"] as? [Dict])?.first?["id"] as? String
        }
        guard let region, region.range(of: "^[a-z]{2}$", options: .regularExpression) != nil
        else { throw BridgeError("无法确定 Apple Music 的账号地区。") }
        return Connection(region: region, authorized: logged)
    }

    private func request(_ path: String, params: Dict = [:], body: Dict? = nil) async throws -> Dict {
        // MusicKit 在部分错误状态也会正常返回，须同时核对 HTTP 状态和 errors。204 没有正文。
        let script = """
        if (location.origin !== 'https://music.apple.com') throw new Error();
        const kit = MusicKit.getInstance();
        if (path.startsWith('/v1/me/') && !kit.isAuthorized) return {error:401};
        let timeout;
        try {
            const options = body ? {method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)} : {};
            const result = await Promise.race([kit.api.music(path, params, options),
              new Promise((_,reject) => {timeout = setTimeout(()=>reject(new Error()),30000)})]);
            const status = Number(result?.status);
            if (status >= 400 || result?.data?.errors?.length) return {error:Number(result.data?.errors?.[0]?.status)||status||500};
            return {value:JSON.stringify(result?.data ?? {})};
        } catch(e) { return {error:Number(e?.status || e?.response?.status) || 500}; }
        finally { clearTimeout(timeout); }
        """
        let args: Dict = ["path":path,"params":params,"body":(body as Any?) ?? NSNull()]
        guard let response = try? await session.view.callAsyncJavaScript(script, arguments: args,
                                             in: nil, contentWorld: .page) as? Dict else {
            throw BridgeError("Apple Music 请求未完成，请检查网络和账号状态。")
        }
        if let code = response["error"] as? Int {
            switch code {
            case 401,403: throw BridgeError("请登录 Apple Music，并检查订阅和同步资料库设置。")
            case 404: throw BridgeError("找不到目标歌单，请检查当前的 Apple Music 账号。")
            case 429: throw BridgeError("Apple Music 请求过于频繁，请稍后重试。")
            default: throw BridgeError("Apple Music 请求失败，请稍后重试。")
            }
        }
        guard let value = response["value"] as? String,
              let json = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? Dict
        else { throw BridgeError("Apple Music 的响应格式已改变。") }
        return json
    }

    func search(_ region: String, _ term: String) async throws -> [Song] {
        let response = try await request("/v1/catalog/\(region)/search",
                                         params: ["term":String(term.prefix(180)),"types":"songs","limit":12])
        guard let results = response["results"] as? Dict else { throw BridgeError("未能搜索 Apple Music。") }
        let songs = (results["songs"] as? Dict)?["data"] as? [Dict] ?? []
        return songs.compactMap { song in
            guard let id = song["id"] as? String, let info = song["attributes"] as? Dict,
                  let title = info["name"] as? String, !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
            return Song(id: id, title: title, artist: info["artistName"] as? String ?? "",
                        album: info["albumName"] as? String ?? "", durationMs: info["durationInMillis"] as? Int ?? 0,
                        url: info["url"] as? String ?? "")
        }
    }

    func create(_ name: String) async throws -> String {
        let result = try await request("/v1/me/library/playlists", body: ["attributes":["name":name,"isPublic":false]])
        guard let id = (result["data"] as? [Dict])?.first?["id"] as? String else {
            throw BridgeError("新建结果未知，请先在 Apple Music 检查是否已存在同名歌单。")
        }
        return id
    }

    func append(_ id: String, _ ids: [String]) async throws {
        let entries = ids.map { ["id":$0, "type":"songs"] }
        _ = try await request("/v1/me/library/playlists/\(id)/tracks",body:["data":entries])
    }

    // 资料库 i. 编号与 Apple 曲库数字 ID 不同。仅用目录 ID 核实写入及判断重复。
    static func catalogID(_ track: Dict) -> String? {
        if track["type"] as? String == "songs" { return track["id"] as? String }
        if let play = (track["attributes"] as? Dict)?["playParams"] as? Dict,
           let key = play["catalogId"] { return String(describing: key) }
        let catalog = (track["relationships"] as? Dict)?["catalog"] as? Dict
        return (catalog?["data"] as? [Dict])?.first?["id"] as? String
    }

    func read(_ id: String) async throws -> Set<String> {
        var keys = Set<String>(), offset = 0
        while true {
            let result = try await request("/v1/me/library/playlists/\(id)/tracks",
                                           params:["limit":100,"offset":offset,"include":"catalog"])
            guard let tracks = result["data"] as? [Dict] else { throw BridgeError("Apple Music 未返回目标歌单的曲目。") }
            keys.formUnion(tracks.compactMap(Self.catalogID))
            guard let next = result["next"] as? String else { return keys }
            guard let value = URLComponents(string: next)?.queryItems?.first(where: { $0.name == "offset" })?.value,
                  let n = Int(value), n > offset, n == offset + tracks.count else {
                throw BridgeError("Apple Music 分页异常，已停止读取。")
            }
            offset = n
        }
    }
}
