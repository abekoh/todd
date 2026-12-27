# todd

個人のタスクを、人間とAIエージェントが同じ手段で管理するmacOS用のツール。仕様と設計は [docs/](docs/README.md) にある。

現在は、[ロードマップ](docs/roadmap.md)の4段階目まで進み、CLIと、タスクツリー、詳細、チャット、タイムラインを備えたアプリを使える。作業場と設定画面はまだない。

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

## チャット

Claude CodeまたはCodexを使う。どちらもあらかじめインストールしてログインしておく。既定はClaude Codeで、`todd config set agent codex` で切り替えられる。

初めて使うときは、AIからの確認に答える。

- **Claude Code**: チャットに表示される、フォルダを信頼するかの質問に答える。
- **Codex**: チャットで `/hooks` を開き、TODDのhookを信頼する。信頼するまでは、作成やGrillが終わってもタブが自動で閉じない。

AIに守らせたいことは、データのフォルダの `instructions.md` に書く。

## タイムライン

右側に、Gmailのメールを新しい順に表示する。取得には [gws](https://github.com/googleworkspace/cli) を使うので、先に `gws auth login` で認証しておく。

初めは無効になっている。タイムラインの「Gmailを有効にする」を押すか、次のコマンドで有効にすると、受信トレイの直近30日分の件名、送信者、抜粋をこのMacに保存する。

```sh
todd plugin enable gmail
todd plugin set gmail query "in:inbox -category:promotions"
```

項目をツリーに落とすとタスクになり、既存のタスクに落とすと参考リンクになる。

## データの保存先

データは `~/todd` に保存する。別のフォルダを使うには、フォルダを作ってから `todd config set dataRoot <フォルダ>` を実行する。
