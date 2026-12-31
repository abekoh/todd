import Foundation
import UniformTypeIdentifiers

/// 保存先にコピーした添付ファイル。
public struct Attachment: Equatable, Sendable {
    /// 添付先。それぞれに1つのフォルダを使う。
    public enum Target: Equatable, Sendable {
        case task(String)
        case daily(LocalDate)

        var folder: String {
            switch self {
            case .task(let id): id
            case .daily(let date): date.description
            }
        }
    }

    public let name: String
    public let url: URL
    /// 本文に入れるMarkdownのリンク
    public let link: String

    init(url: URL, in folder: String) {
        (name, self.url) = (url.lastPathComponent, url)
        link = TaskBody.link(url: Self.linkPrefix + Self.encoded(folder) + "/" + Self.encoded(url.lastPathComponent), title: url.lastPathComponent)
    }

    /// 本文のファイル(`tasks/` か `daily/` の中)から見た、添付のフォルダ
    public static let linkPrefix = "../attachments/"

    /// 日本語は読めるように残し、Markdownのリンクが途切れる文字を置き換える。
    private static func encoded(_ component: String) -> String {
        component.unicodeScalars.map { scalar in
            let isSafe = scalar.isASCII
                ? scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "-._~".unicodeScalars.contains(scalar)
                : !scalar.properties.isWhitespace && !CharacterSet.controlCharacters.contains(scalar)
            return isSafe ? String(scalar) : String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
        }.joined()
    }

    /// 保存先で使う名前。パスとして解釈される文字と、本文の行を壊す文字を取り除く。
    static func fileName(_ original: String) throws -> String {
        let name = String(String.UnicodeScalarView(original.precomposedStringWithCanonicalMapping.unicodeScalars.map {
            $0 == "/" || CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? "-" : $0
        }))
        guard !name.isEmpty, name != ".", name != ".." else { throw ToddError(.invalidInput, "ファイル名が正しくありません: \(original)") }
        return name
    }

    /// 同名のファイルを上書きしない場所。`図.png` があれば `図-2.png` とする。
    static func available(_ name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension, suffix = (name as NSString).pathExtension
        var candidate = name, number = 2
        while (try? FileManager.default.attributesOfItem(atPath: folder.appending(path: candidate).path)) != nil {
            candidate = "\(base)-\(number)" + (suffix.isEmpty ? "" : ".\(suffix)")
            number += 1
        }
        return folder.appending(path: candidate, directoryHint: .notDirectory)
    }

    // MARK: 開く

    /// クリックで開いてよい形式か。
    ///
    /// 添付とリンクは、同期やAIを通してほかから書き込まれることがある。プログラムを動かしたり、
    /// 設定を変えたり、別の場所を開いたりする形式は、クリックだけでは開かない。
    public static func opensDirectly(_ url: URL) -> Bool {
        if blockedExtensions.contains(url.pathExtension.lowercased()) { return false }
        guard let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isExecutableKey]), let type = values.contentType else { return false }
        // このMacで種類の分からない拡張子は、何が起きるか決められない。
        if type.isDynamic { return false }
        // 拡張子のないファイルは、実行権限があるとターミナルで実行される。
        if values.isExecutable == true, type == .data { return false }
        return !blockedTypes.contains { type.conforms(to: $0) }
    }

    private static let blockedTypes: [UTType] = [
        .executable, .script, .application, .bundle, .package, .diskImage, .aliasFile, .symbolicLink, .internetLocation, .systemPreferencesPane,
        // ブラウザーで開くと、中のスクリプトが動く。
        .html, .svg, .webArchive,
    ]
    private static let blockedExtensions: Set<String> = [
        "command", "tool", "terminal", "sh", "bash", "zsh", "csh", "ksh", "fish", "py", "pyc", "pyw", "pyz", "rb", "pl", "php", "js", "jse", "vbs", "ps1", "bat", "cmd", "exe",
        "scpt", "scptd", "applescript", "workflow", "action", "shortcut", "jar", "jnlp", "class", "app", "pkg", "mpkg", "dmg", "iso", "xip",
        "mobileconfig", "configprofile", "prefpane", "saver", "kext", "webloc", "inetloc", "fileloc", "afploc", "ftploc", "vncloc", "url",
        "html", "htm", "xhtml", "xht", "shtml", "svg", "svgz", "webarchive", "mht", "mhtml", "xml", "xsl", "xslt",
    ]
}

extension UTType {
    fileprivate static let systemPreferencesPane = UTType(importedAs: "com.apple.systempreference.prefpane")
}

extension ToddPaths {
    var attachments: URL { dataRoot.appending(path: "attachments", directoryHint: .isDirectory) }
    var trashedAttachments: URL { trash.appending(path: "attachments", directoryHint: .isDirectory) }

    /// 本文のリンクが指す添付ファイル。添付のフォルダの外を指すものは、リンクをたどった先も含めて断る。
    public func attachment(at link: String) throws -> URL {
        guard link.hasPrefix(Attachment.linkPrefix), let path = link.dropFirst(Attachment.linkPrefix.count).removingPercentEncoding,
              case let parts = path.split(separator: "/", omittingEmptySubsequences: false),
              !path.contains("\0"), parts.count > 1, !parts.contains(where: { ["", ".", ".."].contains($0) })
        else { throw ToddError(.invalidInput, "添付ファイルのリンクが正しくありません: \(link)") }
        guard let root = Files.realPath(dataRoot), let file = Files.realPath(attachments.appending(path: path)) else {
            throw ToddError(.notFound, "添付ファイルが見つかりません。同期が終わっていないか、移動または削除されています: \(path)")
        }
        guard file.hasPrefix(root + "/attachments/") else {
            throw ToddError(.invalidInput, "安全のため、添付のフォルダの外にあるファイルは開きません: \(path)")
        }
        return URL(filePath: file)
    }
}
