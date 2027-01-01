# todd

個人のタスクを、人間とAIエージェントが同じ手段で管理するmacOS用のツール。仕様と設計は [docs/](docs/README.md) にある。

現在は、[ロードマップ](docs/roadmap.md)のv0.1の機能をひととおり実装し、CLIと、タスクツリー、詳細、チャット、タイムライン、作業場、設定画面を備えたアプリを使える。保存先をクラウドストレージに置くと、Mac間で同期する。

## インストール

Apple Silicon搭載のMacと、macOS 27以降が必要になる。

1. [TODD.dmg](https://github.com/abekoh/todd/releases/latest/download/TODD.dmg)をダウンロードして開き、TODDをApplicationsに入れる。
2. TODDを開く。公証していないので、初回は警告が出て開けない。
3. システム設定の「プライバシーとセキュリティ」で「このまま開く」を押す。

更新するときは、TODDを終了してから、新しいdmgで同じ手順を繰り返す。過去の版は[Releases](https://github.com/abekoh/todd/releases)にある。

### ソースからビルドする

macOS 27とXcode 27を使う。初回は[mise](https://mise.jdx.dev)(2026.12.2以降)でZigなどのツールを入れ、Metal ToolchainとGhosttyKitを用意する。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
mise trust
mise install
xcodebuild -downloadComponent MetalToolchain
mise run install
```

ビルドしたTODD.appを `/Applications` に入れて開く。更新するときも同じコマンドを使う。起動中のTODDは終了させて入れ替えるが、動いているAIは止めない。

### 初期設定

設定画面の「連携」で次のものを登録する。

- **todd コマンド**: `~/.local/bin/todd` にリンクを作る。`~/.local/bin` にPATHを通しておく。
- **Claude CodeとCodexのスキル**: どのフォルダで開いたAIにも、TODDのタスクの作成や整理を頼めるようにする。
- **Claude CodeとCodexのhook**: 作業のAIの状態を受け取り、待ち状態の判定と会話の再開に使う。Codexでは、登録したあとに `/hooks` を開いて信頼する。
- **.todd**: 作業場に置く目印を、Gitの対象から外す。
- **Herdr.appのmod**: Herdr.appのスペースからタスクを開き、成果物の確認と完了をできるようにする。Herdr.appを開いてから登録する。

CLIでの変更は、開いているアプリにすぐ反映される。

```sh
todd task add --title "UIを実装する" --group today
todd task list
todd --help
```

## 開発

作業はmiseのタスクで行う。mise 2026.12.2以降を使い、`mise install` で必要なツールを入れておく。

| コマンド | すること |
|---|---|
| `mise run build` | `.build/TODD.app` を作る。`mise run build debug` ではデバッグビルドになる |
| `mise run dmg` | 配布用の `.build/TODD.dmg` を作る |
| `mise run test` | すべてのテストを実行する |
| `mise run lint` | ワークフローの誤りと、Gitの履歴に含まれる秘密情報を調べる |
| `mise run install` | `/Applications` に入れて開く |

miseのタスクは、`DEVELOPER_DIR` がなければ `/Applications/Xcode.app` を使う。`swift` を直接使うときは、`DEVELOPER_DIR` を設定するか、`xcode-select` でXcodeを選んでおく。

新しいworktreeで `swift build` や `swift test` を直接使うときは、先に `mise exec -- scripts/build-ghostty.sh` を実行する。初回はGhostty v1.4.0をビルドする。ほかのworktreeでもビルド条件が同じなら、`~/Library/Caches/todd/ghostty` から成果物をコピーする。

PRを作るかmainにpushすると、GitHub Actionsがlint、デバッグビルド、すべてのテストを実行する。チャットのテストには `hc` が必要で、`hc` がない環境では飛ばされる。CIとmiseのタスクでは、`mise.toml` で版を固定した `hc` を使う。

依存の更新は、[Renovate](https://docs.renovatebot.com)が土曜にPRを作る。Swiftのパッケージ、GitHub Actions、miseのツールは、メジャー更新でなければ、CIが通ると自動でマージされる。Ghosttyと `hc` の更新は、内容を見て手でマージする。ZigはGhosttyに合わせて手で上げ、CIのXcodeも手で上げる。設定は `.github/renovate.json5` にある。

mainへのpushでは、すべて通ったあとにdmgを作り、GitHub Releasesに公開する。タグは `v2027.1.1-42` の形で、マージした日(日本時間)とCIの実行番号からなる。runnerの不足などで失敗したときは、GitHub Actionsの画面から再実行する。

## チャット

埋め込み端末にはGhostty v1.4.0を使う。`~/.config/ghostty/config` があれば、フォント、Optionキーの扱い、Shift+Enterで送る文字列などを引き継ぐ。背景と文字色はTODDの配色に従う。端末からクリップボードを読み書きする要求は拒否する。選択した文字のコピーと貼り付けには⌘Cと⌘Vを使える。

AIの端末は [herdr core](https://herdr.dev) の `hc` コマンドで動かすので、先にインストールしておく。TODDを終了しても、AIは動き続ける。

AIにはClaude CodeまたはCodexを使う。どちらもあらかじめインストールしてログインしておく。既定はClaude Codeで、`todd config set agent codex` で切り替えられる。

Herdr.appを開くと、TODDが起動した作業のAIが表示され、続きを操作できる。TODDの「Open with Herdr」でも開ける。チャットはTODDにだけ表示する。Herdr.appでタブを閉じると、AIも終了する。

`hc` を使う部分はプラグインになっていて、別のツールに替えられる。作り方は [プラグインの作り方](docs/plugin-guide.md#端末のプラグイン) にある。追加したプラグインには、`todd plugin use <id>` で切り替える。

初めて使うときは、AIからの確認に答える。

- **Claude Code**: チャットに表示される、フォルダを信頼するかの質問に答える。
- **Codex**: チャットで `/hooks` を開き、TODDのhookを信頼する。信頼するまでは、作成やGrillが終わってもタブが自動で閉じない。

AIに守らせたいことは、データのフォルダの `instructions.md` に書く。

### TODDの外のAIに頼む

「連携」でスキルを登録すると、別のリポジトリなどで開いたClaude CodeとCodexにも、「この件をTODDに記録して」のように頼める。使えるスキルは次の4つである。

| スキル | 内容 |
|---|---|
| `todd` | タスクの作成、参照、更新 |
| `todd-grill` | タスクの方針と完了条件を、質問を繰り返して詰める |
| `todd-draft` | タスクの内容を、依頼をもとに書く。TODDの「AIで作成」では、タイトルなどを整えるだけにする |
| `todd-prioritize` | 優先度と、今日やることの整理 |

どれも `instructions.md` の指示に従う。Codexはフォルダの外への書き込みを制限しているので、`todd` を実行するときに確認を求めることがある。

## 作業

作業は、チャットではなく、タスクごとの作業場で別のAIが行う。始めるには、タスクの詳細で「Start with Herdr」を押すか、常駐チャットで頼む。リポジトリは[ghq](https://github.com/x-motemen/ghq)で管理しているものから選び、1つのタスクで複数を使える。

リポジトリを選ぶと、新しいブランチのworktreeを `~/worktrees/github.com/example/app/<ブランチ>` のような場所に作り、リポジトリごとに別のAIが作業する。選ばなければ、`~/workspaces/` にタスク用のフォルダを作る。AIの端末はHerdr.appで開く。確認や質問で止まるか、応答を終えると、ツリーではオーナー待ちになる。同じ作業場で自分で開いたAIも同じである。作業のAIについてはmacOSの通知を出さないので、必要ならHerdrの側で設定する。TODDが通知するのは、Grillや作成などのチャットのAIが止まったときである。

「タスク」メニューの「リポジトリの索引を更新」を実行すると、各リポジトリの概要と利用技術を `~/todd/repositories.yaml` にまとめる。AIはこの索引を読んで、タスクの作業場を提案する。要約のために、READMEなどの抜粋を、非公開のリポジトリの分もClaudeに送る。

AIの種類、モデル、effortは、Startの画面で選べる。Codexのモデルの一覧は、手元の `codex` から取得する。モデルとeffortを選ばなければ、Claude Codeの `settings.json` など、AI自身の設定に従う。

PRをマージするか、AIが登録した成果物を「Confirm」で確認すると、TODDがそれをAIに知らせる。AIは残りがなければ完了を宣言し、タスクは完了の候補になる。PRの状態は `gh` で調べる。

「Done」を押すと完了の画面が開き、PR、成果物、未完了のサブタスクを確かめられる。「Complete」を押すと、作業のAIを終了し、worktreeを削除して、タスクを完了にする。未コミットの変更があればworktreeは削除できないが、残したまま完了にできる。ブランチは常に残す。

「連携」でHerdr.appのmodを登録すると、Herdr.appからも操作できる。スペースの行にマウスを載せると出るマークで、そのタスクをTODDで開ける。端末の右下のカードでは、PRと成果物の状態を見て、成果物を確認済みにできる。タスクが完了の候補になると、カードの「Done」から完了の画面を開ける。

## タイムライン

右側に、Gmailのメールと、GitHubのIssue・PRの更新を新しい順に表示する。取得には次のコマンドを使うので、先に認証しておく。

| プラグイン | コマンド | 認証 |
|---|---|---|
| Gmail | [gws](https://github.com/googleworkspace/cli) | `gws auth login` |
| GitHub | [gh](https://cli.github.com) | `gh auth login` |

どちらも初めは無効になっている。設定画面の「プラグイン」か、次のコマンドで有効にすると、すべてのMacで取得を始め、直近30日分の件名、送信者、抜粋などを保存する。

### Gmail

既定では受信トレイのメールを取得する。

```sh
todd plugin enable gmail
todd plugin set gmail query "in:inbox -category:promotions"
```

### GitHub

既定では、自分が関わるIssue・PRと、自分がレビューを依頼されたPRを取得する。

```sh
todd plugin enable github
todd plugin set github query "involves:@me OR repo:example/app"
```

タスクのブランチから作ったPRは自動でタスクに紐づいてLinksに加わり、承認やマージがLogsに残る。手で紐づけるには `todd task github add <タスク> --url <PRのURL>` を使う。

接続先は1つだけ選べる。GitHub Enterpriseを使うなら、そのホストで認証してから切り替える。Enterpriseの実機では、まだ動作を確かめていない。

```sh
gh auth login --hostname ghe.example.com
todd plugin set github host ghe.example.com
```

### プラグインを作る

ほかのサービスから取得するプラグインは、自分で作って追加できる。タスクのボタンや完了の画面のチェックなど、[タスクの画面と操作を足す](docs/plugin-guide.md#タスクの画面と操作を足す)こともできる。[プラグインの作り方](docs/plugin-guide.md) をAIに読ませて、流したいものを伝えると作らせられる。作ったものは `todd plugin check <フォルダ>` で確かめ、設定画面の「プラグイン」で「フォルダから追加…」を押して取り込む。

### 項目からタスクを作る

項目をツリーに落とすとタスクになり、既存のタスクに落とすとLinksに加わる。タスクにするとき、AIが整えるのはタイトル、種類、リポジトリ、Linksまでである。本文はGrillで詰める。

## データの保存先

データは `~/todd` に保存する。別のフォルダを使うには、フォルダを作ってから `todd config set dataRoot <フォルダ>` を実行する。
