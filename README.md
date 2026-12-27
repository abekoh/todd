# todd

個人のタスクを、人間とAIエージェントが同じ手段で管理するmacOS用のツール。仕様と設計は [docs/](docs/README.md) にある。

現在は、[ロードマップ](docs/roadmap.md)の2段階目まで進み、CLIと、タスクツリーと詳細を備えたアプリを使える。チャット、タイムライン、作業場はまだない。

## ビルド

macOS 27とXcode 27が必要になる。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
scripts/build-app.sh
swift test
```

1行目は、`xcode-select` でXcodeを選択していれば要らない。

`.build/TODD.app` ができるので、`/Applications` などに置いて開く。`todd` コマンドは `TODD.app/Contents/Helpers/todd` にあり、PATHの通った場所からシンボリックリンクを張ると使える。CLIでの変更は、開いているアプリにすぐ反映される。

```sh
todd task add --title "UIを実装する" --group today
todd task list
todd --help
```

データは `~/todd` に保存する。別のフォルダを使うには、フォルダを作ってから `todd config set dataRoot <フォルダ>` を実行する。
