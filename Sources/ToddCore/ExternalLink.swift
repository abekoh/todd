import Foundation

/// タスク本文のリンクを外部で開いてよいかを決める。
///
/// 本文にはAIや外部サービスから来たリンクが入る。`file:` や `smb:`、各アプリの独自スキームは、
/// クリックだけでファイルの実行やサーバーへの接続につながるため、開かない。
public enum ExternalLink {
    private static let allowedSchemes: Set<String> = ["http", "https", "mailto"]

    public static func isAllowed(_ url: URL) -> Bool {
        url.scheme.map { allowedSchemes.contains($0.lowercased()) } ?? false
    }
}
