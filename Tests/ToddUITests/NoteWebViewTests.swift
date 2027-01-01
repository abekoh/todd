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
