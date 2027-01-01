import Foundation

/// Codexで選べるモデル。
public struct CodexModel: Equatable, Sendable, Identifiable {
    public let slug: String, name: String, efforts: [String]
    public var id: String { slug }

    /// 選んだモデルで使えるeffort。モデルを指定しなければ、設定で何が選ばれるか分からないので、どのモデルにもあるものだけにする。
    public static func efforts(of model: String?, in models: [CodexModel]) -> [String] {
        guard let model else { return AgentCommand.efforts }
        return models.first { $0.slug == model }?.efforts ?? AgentCommand.efforts
    }

    /// Codexに一覧を尋ねる。取得できなければ空にし、モデルを指定せずに始められるようにする。
    public static func load(environment: [String: String], timeout: TimeInterval = 20) -> [CodexModel] {
        guard let codex = AgentEnvironment.locate("codex", in: environment),
              let result = try? Command.run(codex, ["debug", "models"], environment: environment, timeout: timeout),
              result.status == 0 else { return [] }
        return parse(result.output)
    }

    /// `codex debug models` はdebug用で形が変わることがあるので、読める項目だけを使う。
    static func parse(_ data: Data) -> [CodexModel] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["models"] as? [Any] else { return [] }
        return models.compactMap { value in
            guard let model = value as? [String: Any], model["visibility"] as? String == "list",
                  let slug = model["slug"] as? String, (try? AgentCommand.validate(.codex, model: slug, effort: nil)) != nil else { return nil }
            let levels = model["supported_reasoning_levels"] as? [Any] ?? []
            return CodexModel(
                slug: slug, name: model["display_name"] as? String ?? slug,
                efforts: levels.compactMap { ($0 as? [String: Any])?["effort"] as? String }
                    .filter { (try? AgentCommand.validate(.codex, model: nil, effort: $0)) != nil }
            )
        }
    }
}
