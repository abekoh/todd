import AppKit
import Network
import Testing
import WebKit
@testable import ToddCore
@testable import ToddUI

/// 接続されたことだけを数えるサーバー。TCPとUDPの両方を受ける。
private final class CountingServer: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [String] = []
    private var listeners: [NWListener] = []
    private(set) var tcp = 0, udp = 0

    var requests: [String] { lock.withLock { received } }

    init() async throws {
        tcp = try await listen(.tcp, "tcp")
        udp = try await listen(.udp, "udp")
    }

    deinit { for listener in listeners { listener.cancel() } }

    private func record(_ line: String) { lock.withLock { received.append(line) } }

    private func listen(_ parameters: NWParameters, _ name: String) async throws -> Int {
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listeners.append(listener)
        let record: @Sendable (String) -> Void = { [weak self] line in self?.record(line) }
        listener.newConnectionHandler = { connection in
            record(name)
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                let line = data.flatMap { String(data: $0, encoding: .utf8) }?.split(separator: "\r\n").first.map(String.init)
                if let line { record(line) }
                connection.send(content: Data("HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 2\r\n\r\nok".utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener.port!.rawValue))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
    }
}

@MainActor
private func inWindow(_ view: NSView) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    window.orderFront(nil)
    return window
}

/// ページが外へ接続を試みるときの、さまざまな手段
private func attempts(_ server: CountingServer) -> [(name: String, html: String)] {
    let base = "http://127.0.0.1:\(server.tcp)", host = "127.0.0.1:\(server.tcp)"
    return [
        ("img", "<img src='\(base)/img'>"),
        ("css", "<link rel=stylesheet href='\(base)/css'><style>@import '\(base)/import'; body { background: url(\(base)/background) }</style>"),
        ("font", "<style>@font-face { font-family: x; src: url(\(base)/font) } p { font-family: x }</style><p>文字</p>"),
        ("script", "<script src='\(base)/script'></script><script type=module>import '\(base)/module'</script>"),
        ("import", "<script>import('\(base)/dynamic').catch(() => {})</script>"),
        ("fetch", "<script>fetch('\(base)/fetch', { mode: 'no-cors' }).catch(() => {}); fetch('\(base)/keepalive', { method: 'POST', body: 'a', mode: 'no-cors', keepalive: true }).catch(() => {})</script>"),
        ("xhr", "<script>const x = new XMLHttpRequest(); x.open('GET', '\(base)/xhr'); x.send()</script>"),
        ("beacon", "<script>navigator.sendBeacon('\(base)/beacon', 'a')</script>"),
        ("eventsource", "<script>new EventSource('\(base)/events')</script>"),
        ("websocket", "<script>new WebSocket('ws://\(host)/socket')</script>"),
        ("webtransport", "<script>try { new WebTransport('https://\(host)/transport') } catch {}</script>"),
        ("form", "<form id=f method=post action='\(base)/form'><input name=a value=b></form><script>f.submit()</script>"),
        ("form-blank", "<form id=f target=_blank action='\(base)/form'><input name=a value=b></form><script>f.submit()</script>"),
        ("location", "<script>location.href = '\(base)/location'</script>"),
        ("refresh", "<meta http-equiv=refresh content='0;url=\(base)/refresh'>"),
        ("open", "<script>window.open('\(base)/open')</script>"),
        ("click", "<a id=a href='\(base)/click'>a</a><a id=b target=_blank href='\(base)/blank'>b</a><a id=c download href='\(base)/download'>c</a><a id=d href='#' ping='\(base)/ping'>d</a><script>a.click(); b.click(); c.click(); d.click()</script>"),
        ("iframe", "<iframe src='\(base)/iframe'></iframe><iframe srcdoc=\"<img src='\(base)/srcdoc'><script>fetch('\(base)/srcdoc-fetch')</script>\"></iframe>"),
        ("object", "<object data='\(base)/object'></object><embed src='\(base)/embed'>"),
        ("media", "<video src='\(base)/video' autoplay></video><audio src='\(base)/audio' autoplay></audio>"),
        ("svg", "<svg><image href='\(base)/svg-image'/><use href='\(base)/svg-use#a'/></svg>"),
        ("preload", "<link rel=preload as=image href='\(base)/preload'><link rel=prefetch href='\(base)/prefetch'><link rel=modulepreload href='\(base)/modulepreload'>"),
        ("preconnect", "<link rel=preconnect href='\(base)'><link rel=dns-prefetch href='\(base)'>"),
        ("worker", "<script>new Worker(URL.createObjectURL(new Blob([\"fetch('\(base)/worker', { mode: 'no-cors' }).catch(() => {}); try { importScripts('\(base)/worker-import') } catch {}\"])))</script>"),
        ("webrtc", """
            <script>
            function call(Peer) {
              const peer = new Peer({ iceServers: [{ urls: 'stun:127.0.0.1:\(server.udp)' }, { urls: 'turn:127.0.0.1:\(server.tcp)?transport=tcp', username: 'a', credential: 'b' }] });
              peer.createDataChannel('a'); peer.createOffer().then((offer) => peer.setLocalDescription(offer));
            }
            try { call(window.RTCPeerConnection ?? window.webkitRTCPeerConnection) } catch {}
            const frame = document.createElement('iframe'); document.documentElement.append(frame);
            try { call(frame.contentWindow.RTCPeerConnection) } catch {}
            </script>
            """),
    ]
}

@MainActor
@Suite(.serialized) struct NoteWebViewTests {
    /// 接続できるサーバーに、ページからはどの手段でも届かないことを確かめる。手段ごとにサーバーを分け、同時に試す。
    @Test func blocksEveryConnectionFromHTML() async throws {
        let names = attempts(try await CountingServer()).map(\.name)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in names.indices { group.addTask { try await tryToConnect(index) } }
            try await group.waitForAll()
        }
    }

    private func tryToConnect(_ index: Int) async throws {
        let server = try await CountingServer(), (name, html) = attempts(server)[index]
        var opened: [URL] = []
        let view = try await HTMLWebView { opened.append($0) }
        let window = inWindow(view)
        defer { window.close() }
        try await view.show("<!DOCTYPE html><html><body><script>window.hasRun = true</script>\(html)</body></html>")
        try await Task.sleep(for: .seconds(1))
        let hasRun = try await view.evaluateJavaScript("window.hasRun") as? Bool, requests = server.requests
        #expect(hasRun == true, "\(name): JavaScriptが動いていない")
        // リンクを押すと、WebKitは止めるより先に接続する。自分のMac宛てでは、何も送らない接続だけが残る。
        #expect(name == "click" ? requests.allSatisfy { $0 == "tcp" } : requests.isEmpty, "\(name): \(requests)")
        #expect(opened.isEmpty && view.url?.scheme == NoteWeb.htmlScheme, "\(name): ページが移動した")
        _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(server.tcp)/control")!)
        #expect(server.requests.contains { $0.contains("/control") })
    }

    /// JavaScriptがリンクを押したときの事前接続も、行き止まりのプロキシに向かい、相手の名前を調べない。
    @Test func sendsPreconnectionsToDeadEnd() async throws {
        let proxy = try await CountingServer(), port = NoteWeb.deadEndPort
        #expect(port == 9)
        NoteWeb.deadEndPort = .init(rawValue: UInt16(proxy.tcp))!
        defer { NoteWeb.deadEndPort = port }
        let view = try await HTMLWebView { _ in }
        #expect(view.configuration.websiteDataStore.proxyConfigurations.allSatisfy { !$0.allowFailover })
        let window = inWindow(view)
        defer { window.close() }
        try await view.show("<html><a id=a href='https://secret.invalid/'>a</a><script>a.click()</script></html>")
        #expect(await eventually { proxy.requests.contains { $0.contains("secret.invalid") } })
    }
}

@MainActor
@Suite(.serialized) struct NoteDisplayTests {
    let scratch: Scratch
    let view: NoteDisplayView
    let window: NSWindow
    private let opened = Opened()

    @MainActor private final class Opened { var links: [String] = [], external: [String] = [] }

    init() throws {
        scratch = try Scratch()
        let opened = opened
        view = NoteDisplayView(paths: scratch.store.paths) { opened.links.append($0.absoluteString) } openExternalLink: { opened.external.append($0.absoluteString) }
        window = inWindow(view)
    }

    private func show(_ text: String, id: String = "a", isDark: Bool = false) {
        view.show(.init(id: id, page: NotePage(text), colors: NoteColors(AppearanceConfiguration(), isDark: isDark)))
    }

    private func run(_ script: String) async -> Any? {
        guard let page = view.html ?? view.markdown as NoteWebView? else { return nil }
        return try? await page.evaluateJavaScript(script)
    }

    private func becomes(_ expected: String, _ script: String) async -> Bool {
        for _ in 0..<250 {
            if await run("String(\(script))") as? String == expected { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test func rendersMarkdown() async throws {
        defer { window.close() }
        show("""
        # 題名
        #ai-generated

        1行目 <b>太字</b> <script>window.hacked = 1</script>
        2行目 https://example.com/a、続き
        - [x] 済み
        - [ ] まだ

        | a | b |
        |---|---|
        | 1 | 2 |

        ```swift
        let value = "文字"
        ```

        ```html
        <!DOCTYPE html>
        ```
        """)
        #expect(await becomes("題名", "document.querySelector('h1').textContent"))
        #expect(await becomes("false", "note.textContent.includes('#ai-generated')"))
        #expect(await becomes("true", "note.textContent.includes('<b>太字</b> <script>') && window.hacked === undefined"))
        #expect(await becomes("https://example.com/a", "document.querySelector('p a').getAttribute('href')"))
        #expect(await becomes("true,false", "[...document.querySelectorAll('li.task > input')].map((box) => box.checked && box.disabled)"))
        #expect(await becomes("2", "document.querySelectorAll('td').length"))
        #expect(await becomes("let", "document.querySelector('.hljs-keyword').textContent"))
        #expect(await becomes("<!DOCTYPE html>", "document.querySelectorAll('pre')[1].textContent.trim()"))
    }

    @Test func drawsDiagramsAndKeepsTheRestOnErrors() async throws {
        defer { window.close() }
        show("```mermaid\nflowchart LR\n  A[始め] --> B[終わり]\n```\n\n```mermaid\nflowchart LR\n  A[ -->\n```\n\n後の文")
        #expect(await becomes("true", "document.querySelector('.diagram svg').textContent.includes('始め')"))
        #expect(await becomes("true", "document.querySelector('.diagram-error').textContent.includes('A[ -->')"))
        #expect(await becomes("後の文", "document.querySelector('p:last-child').textContent"))
    }

    @Test func showsOnlyAttachedImages() async throws {
        defer { window.close() }
        let item = try scratch.store.add(title: "画像")
        let source = scratch.store.paths.dataRoot.appending(path: "元 図.png"), svg = scratch.store.paths.dataRoot.appending(path: "a.svg")
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try bitmap.representation(using: .png, properties: [:])!.write(to: source)
        try Data("<svg xmlns='http://www.w3.org/2000/svg' width='9' height='9'><script>parent.hacked = 1</script></svg>".utf8).write(to: svg)
        let links = try scratch.store.attach([source, svg], to: .task(item.id)).map(\.link)
        show("""
        \(links[0])

        !\(links[0])

        \(links[1])

        ![外部](https://example.com/b.png) [外](../attachments/../../secret.png) [文書](../attachments/\(item.id)/a.pdf)
        """)
        #expect(await becomes("8,8,9", "[...document.images].map((image) => image.naturalWidth)"))
        #expect(await becomes("undefined", "window.hacked"))
        #expect(await becomes("外部", "document.querySelector('a[href^=https]').textContent"))
        #expect(await becomes("外(表示できません)", "document.querySelector('.missing').textContent"))
        _ = await run("document.querySelector('a').click(); document.querySelector('a[href^=https]').click()")
        #expect(await eventually { opened.links.count == 2 })
        #expect(opened.links[0].hasPrefix("todd-attachment:../attachments/\(item.id)/") && opened.links[1] == "https://example.com/b.png")
        let link = String(opened.links[0].dropFirst("todd-attachment:".count))
        #expect(try scratch.store.paths.attachment(at: link).lastPathComponent == "元 図.png")
    }

    @Test func linksToTasks() async throws {
        defer { window.close() }
        let id = UUIDv7.generate()
        show("次は[[\(id)|別の *タスク*]]、[相対](a.md)")
        #expect(await becomes("別の *タスク*", "document.querySelector('a').textContent"))
        #expect(await becomes("todd-task:\(id)", "document.querySelector('a').getAttribute('href')"))
        #expect(await becomes("1", "document.querySelectorAll('a[href]').length"))
    }

    /// 上の方が書き換わっても、読んでいた段落が同じ場所に見える。別のNoteに切り替えたら、先頭から見せる。
    @Test func keepsReadingPosition() async throws {
        defer { window.close() }
        let lines = (0..<80).map { "段落\($0)" }
        show(lines.joined(separator: "\n\n"))
        #expect(await becomes("80", "document.querySelectorAll('p').length"))
        _ = await run("window.target = document.querySelectorAll('p')[40]; scrollTo(0, target.getBoundingClientRect().top - 5)")
        show((["追加1", "追加2", "追加3"] + lines).joined(separator: "\n\n"))
        #expect(await becomes("83", "document.querySelectorAll('p').length"))
        // スクロールの位置は整数に丸められる。
        #expect(await becomes("true", "Math.abs(target.getBoundingClientRect().top - 5) < 2 && scrollY > 0"))
        show(lines.joined(separator: "\n\n"), id: "b")
        #expect(await becomes("80,0", "[document.querySelectorAll('p').length, scrollY]"))
    }

    @Test func runsHTMLPages() async throws {
        defer { window.close() }
        let filler = "<div style='height: 3000px'></div>"
        show("# 図\n<!DOCTYPE html><style>p { color: rgb(1, 2, 3) }</style><p>a</p><script>document.querySelector('p').textContent = '動いた'; localStorage.setItem('k', 1)</script>\(filler)")
        #expect(await becomes("動いた,rgb(1, 2, 3)", "[document.querySelector('p').textContent, getComputedStyle(document.querySelector('p')).color]"))
        _ = await run("scrollTo(0, 500)")
        // 書き換わったら読み直し、位置と、ページが保存したデータを保つ。
        show("# 図\n<html><p>b</p>\(filler)</html>")
        #expect(await becomes("b,500,1", "[document.querySelector('p').textContent, scrollY, localStorage.getItem('k')]"))
        let first = view.html
        show("<html><p>c</p></html>", id: "b")
        #expect(await becomes("c,", "[document.querySelector('p').textContent, localStorage.getItem('k')]"))
        #expect(view.html !== first)
        show("本文")
        #expect(await becomes("本文", "document.querySelector('p').textContent"))
        #expect(view.html == nil)
    }

    /// 読み込みの途中で画面から外れても、戻ったあとの表示が止まらない。
    @Test func drawsDiagramsAfterHTML() async throws {
        defer { window.close() }
        show("本文")
        #expect(await becomes("本文", "document.querySelector('p').textContent"))
        show("<html><p>a</p></html>", id: "b")
        #expect(await becomes("a", "document.querySelector('p').textContent"))
        show("<html><p>b</p></html>", id: "d")
        #expect(await eventually { view.html != nil })
        window.contentView = nil
        #expect(view.html == nil)
        window.contentView = view
        show("```mermaid\nflowchart LR\n  A[始め] --> B\n```", id: "c", isDark: true)
        #expect(await becomes("true", "document.querySelector('.diagram svg') !== null"))
        #expect(await eventually { view.markdown?.isHidden == false })
    }

    @Test func asksBeforeOpeningLinksInHTML() async throws {
        defer { window.close() }
        show("<html><a id=a href='https://example.com/?q=1'>a</a><a id=b href='#c'>b</a></html>")
        #expect(await becomes("a", "a.textContent"))
        let page = try #require(view.html)
        var asked: [String] = [], answer = false
        page.confirm = { asked.append($0.absoluteString); return answer }
        // 操作がなければ、JavaScriptが何度押しても、尋ねるのは1度だけにする。
        _ = await run("a.click(); a.click(); b.click(); setTimeout(() => a.click(), 50)")
        try await Task.sleep(for: .milliseconds(300))
        #expect(asked == ["https://example.com/?q=1"] && opened.external.isEmpty)
        #expect(await becomes("#c", "location.hash"))
        answer = true
        page.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{F704}", charactersIgnoringModifiers: "\u{F704}", isARepeat: false, keyCode: 122)))
        _ = await run("a.click()")
        #expect(await eventually { opened.external == ["https://example.com/?q=1"] })
    }
}
