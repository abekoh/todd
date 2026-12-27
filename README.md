# todd

個人のタスクを、人間とAIエージェントが同じ手段で管理するmacOS用のツール。仕様と設計は [docs/](docs/README.md) にある。

現在は、[ロードマップ](docs/roadmap.md)の1段階目にあたるコアとCLIだけを使える。GUIはまだない。

## ビルド

macOS 27とSwift 6.4が必要になる。

```sh
swift build -c release
swift test
```

`.build/release/todd` をPATHの通った場所に置くと使える。

```sh
todd task add --title "UIを実装する" --group today
todd task list
todd --help
```

データは `~/todd` に保存する。別のフォルダを使うには、フォルダを作ってから `todd config set dataRoot <フォルダ>` を実行する。
