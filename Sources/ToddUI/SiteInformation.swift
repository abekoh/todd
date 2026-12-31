import AppKit
import Observation

/// リンク先のサイトのアイコンと、ページの題名。
///
/// Cookieやログインの情報は送らない。アイコンは、サイト直下の `/favicon.ico` だけを取りに行く。
/// リンクのURLそのものは使わないので、AIが書いたリンクでも、URLに埋め込まれた情報は送られない。
@MainActor
@Observable
final class SiteInformation {
    typealias Load = @Sendable (_ url: URL, _ limit: Int) async -> (data: Data, response: HTTPURLResponse)?

    private var icons: [String: NSImage] = [:]
    @ObservationIgnored private var requested: Set<String> = []
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let load: Load

    init(folder: URL, load: @escaping Load = SiteInformation.download) {
        self.folder = folder
        self.load = load
    }

    /// サイトのアイコン。まだなければ取りに行き、届いたら画面が更新される。
    func icon(for url: URL) -> NSImage? {
        guard let site = Self.site(of: url) else { return nil }
        if let icon = icons[site.key] { return icon }
        guard requested.insert(site.key).inserted else { return nil }
        let file = folder.appending(path: site.key), load = load
        Task {
            // 一度取得したものは、次の起動からファイルを使う。
            if let data = try? Data(contentsOf: file), let icon = NSImage(data: data) { return icons[site.key] = icon }
            guard let (data, response) = await load(site.icon, 256 * 1024), response.statusCode == 200,
                  let icon = NSImage(data: data), icon.isValid else { return }
            icons[site.key] = icon
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        return nil
    }

    private static func site(of url: URL) -> (key: String, icon: URL)? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        var parts = URLComponents()
        (parts.scheme, parts.host, parts.port, parts.path) = (scheme, host, url.port, "/favicon.ico")
        // 名前をファイル名に使うので、区切りになる文字を除く。
        let key = "\(scheme)-\(host)\(url.port.map { "-\($0)" } ?? "")".replacing(/[^a-z0-9.\-]/, with: "_")
        return parts.url.map { (key, $0) }
    }

    /// ページの題名。別のサイトのログイン画面などに移されたときは、そのページの題名ではないので使わない。
    func title(of url: URL) async -> String? {
        guard Self.site(of: url) != nil, let (data, response) = await load(url, 512 * 1024), response.statusCode == 200,
              response.url?.host()?.lowercased() == url.host()?.lowercased() else { return nil }
        return Self.title(in: data, encoding: response.textEncodingName)
    }

    static func title(in data: Data, encoding name: String?) -> String? {
        // ページの中の指定は先頭にあり、その部分は英数字だけで読める。
        let declared = String(decoding: data.prefix(2048), as: UTF8.self).firstMatch(of: /(?i)charset=["']?([a-z0-9_\-]+)/).map { String($0.1) }
        let encoding = (name ?? declared).map { CFStringConvertIANACharSetNameToEncoding($0 as CFString) }
            .flatMap { $0 == kCFStringEncodingInvalidId ? nil : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding($0)) } ?? .utf8
        let html = String(data: data, encoding: encoding) ?? String(decoding: data, as: UTF8.self)
        guard let match = html.firstMatch(of: /(?is)<title[^>]*>(.*?)<\/title>/) else { return nil }
        let text = (CFXMLCreateStringByUnescapingEntities(nil, String(match.1) as CFString, nil) as String?) ?? String(match.1)
        let visible = text.unicodeScalars.filter { $0.properties.generalCategory != .format && ($0.properties.generalCategory != .control || $0.properties.isWhitespace) }
        let title = String(String.UnicodeScalarView(visible)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return title.isEmpty ? nil : String(title.prefix(200))
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }()

    /// `limit` バイトまで読む。
    private static let download: Load = { url, limit in
        guard let (bytes, response) = try? await session.bytes(from: url), let response = response as? HTTPURLResponse else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= limit { break }
            }
        } catch {
            return nil
        }
        bytes.task.cancel()
        return (data, response)
    }
}
