# プラグイン設計

プラグインは、マニフェストと実行ファイルからなる外部プロセスである([ADR 0003](../adr/0003-plugins-as-external-processes.md))。種類は2つある。

| `kind` | 役割 | 同梱 | 使える数 |
|---|---|---|---|
| `timeline`(既定) | 外部のサービスから取得し、タイムラインに流す | Gmail、GitHub | いくつでも |
| `terminal` | AIの端末を動かす | Herdr(`hc`) | 1つ |

## 配置

同梱のプラグインはアプリの中に、追加したプラグインは `~/Library/Application Support/TODD-plugins/<id>/` に置く。フォルダの名前は `id` と同じにする。同期フォルダと `~/Library/Application Support/TODD` には置かない。前者は別の端末やサービスから、後者はチャットのCodexから書き込めるため、実行ファイルを差し替えられるおそれがある。設定は `config.yaml` で共有する。

タイムラインのプラグインは、有効にするまで動かさない。取得した内容がMacに保存され、チャットのAIからも読めるようになるためである。有効かどうかは `config.yaml` の `enabled` に書き、すべてのMacで共通とする。設定が変わったら、確認を挟まずに使う。AIや別の端末からの書き換えだけで取得が始まったり、範囲が広がったりしうるが、受け入れる([ADR 0012](../adr/0012-share-settings-in-config-yaml.md))。

`todd plugin enable` は、設定を見せてから有効にする。改行や見えない文字は `\u{202E}` のような形で見せる。確認の方法は、実行する人によって変わる。

| 実行する人 | 確認の方法 |
|---|---|
| オーナー | ターミナルで `y` を入力する |
| チャットのClaude Code | ツールの許可で確認する。`todd plugin set` も同じである |
| チャットのCodex | 断る。コマンド単位の許可を渡せず、確認なしで実行されるためである |

## マニフェスト

`plugin.yaml` に書く。

```yaml
id: gmail
name: Gmail
version: 0.1.0
protocolVersion: 1
icon: envelope
iconImage: ./gmail.svg
executable: ./gmail-plugin
requires: [gws]
fetchInterval: 300
settings:
  - key: query
    label: 検索条件
    type: string
    default: "in:inbox"
  - key: account
    label: ブラウザーで開くときのアカウントの番号
    type: number
    default: 0
links:
  - pattern: "https://mail.google.com/*"
    label: Gmail
```

- `kind` は、省くと `timeline` になる。
- `icon` はSF Symbolsの名前で、タイムラインのタブと項目、設定画面、タスク詳細のLinks欄に使う。
- `iconImage` に、プラグインのフォルダの中にある画像(SVGなど)を指定すると、`icon` の代わりに使う。サービスのロゴを見せるためにある。ロゴの多くは着色を禁じているので、配色の色では塗らない。画像はどれも1色とみなし、背景に合わせて黒か白で表示する。画像を読み取れなければ `icon` を使う。
- `iconImage` の画像は、[simple-icons](https://github.com/simple-icons/simple-icons)から選ぶ。そこになければ、[devicon](https://github.com/devicons/devicon)の1色版(`*-plain.svg`)を使う。どちらにもなければ、[dashboard-icons](https://github.com/homarr-labs/dashboard-icons)の1色の画像を使う。たとえばJiraにはsimple-iconsの `jira.svg` があるが、Slackはsimple-iconsにないので、deviconの `slack-plain.svg` を使う。画像はプラグインのフォルダに置き、SVGの先頭のコメントに出典のURLとライセンスを書く。
- `settings` から設定画面を作る。型は `string`、`number`、`boolean`、`choice` とする。設定画面でオーナーが変えた値は、有効なプラグインにはすぐに反映する。端末のプラグインには、切り替えを確認してから反映する。
- `executable` には、プラグインのフォルダの中にある実行ファイルだけを指定できる。
- `requires` のコマンドが見つからなければ、実行せずに失敗とする。`setup` に導入の方法を書いておくと、失敗の理由に添える。
- `fetchInterval` の単位は秒で、最短は60秒とする。
- `links` は、プラグインが受け持つURLを決める。Linksでは、一致したリンクにプラグインの `icon` を表示する。

## 通信

TODDは実行のたびにプロセスを起動し、標準入力にJSONを1つ書いて閉じる。プラグインは標準出力にJSONを1つ書いて終了する。失敗したら、標準エラー出力に理由を書き、0以外の終了コードで終わる。

### タイムラインのプラグイン

要求:

```json
{
  "protocolVersion": 1,
  "method": "fetch",
  "settings": { "query": "in:inbox" },
  "cursor": null
}
```

応答:

```json
{
  "items": [
    {
      "externalId": "18c2f0a1b2c3d4e5",
      "occurredAt": "2026-12-12T09:15:00+09:00",
      "title": "設計レビューのお願い",
      "summary": "本文の抜粋",
      "author": "送信者",
      "url": "https://mail.google.com/..."
    }
  ],
  "events": [
    {
      "id": "https://github.com/example/app/pull/12#event-1",
      "subject": "https://github.com/example/app/pull/12",
      "label": "PR app#12",
      "text": "をマージした(octocat)",
      "occurredAt": "2026-12-12T09:15:00Z",
      "repository": "github.com/example/app",
      "branch": "feature/login"
    }
  ],
  "cursor": "次回の取得位置",
  "hasMore": false
}
```

- `events` は、IssueやPRの節目の出来事である。省いてもよい。TODDは30日間残し、[紐づいたタスク](../spec.md#githubとの紐づけ)のLogsに書く。`id` は `subject` に `#` と識別子を付けたURLとし、そうでないものは捨てる。`repository` と `branch` はPRのもとになったブランチで、タスクの作業場と比べるために使う。

- `cursor` の中身はプラグインが自由に決める。TODDは保存し、次の要求にそのまま渡す。
- `hasMore` が `true` なら、続きを取得するためにすぐ次の要求を送る。1回で取りきれない量を、60秒の制限の中で分けて取得するためにある。
- 同じ `externalId` の項目は、新しい内容で更新する。
- 終了コードが0以外、JSONの形式が不正、または60秒を超えた場合は失敗とする。`cursor` は進めず、標準エラー出力をタイムラインの上部と `todd plugin list` に表示する。
- 失敗が続く間は、実行間隔を最大1時間まで延ばす。
- Gmailプラグインは、Gmailの1分あたりの利用上限に達したら、取得できた分だけを返し、残りを次の定期実行で取得する。1件も取得できなければ失敗とする。
- 件名、抜粋、送信者は外部から来た文字列なので、制御文字と見えない文字を取り除いて保存する。`url` は `http`、`https`、`mailto` 以外なら捨てる。
- GUIとCLIが同時に取得しようとしても、同じプラグインは1つずつ動かす。

## Gmailプラグイン

`gws gmail users messages` を呼び出し、検索条件に合うメールを5分ごとに取得する。既定の条件は受信トレイとする。初回は直近30日分を対象にする。

1回の要求で取得するのは、新しい順に200件までとする。続きがあれば `hasMore` で知らせる。30日分をまとめて取得すると、メールが多い場合に60秒を超えるためである。取得済みのメールは `cursor` に記録し、次回は1日前から調べ直して、まだ取得していないものだけを読む。

取得するのは件名、送信者、日時、抜粋である。本文は取得しない。既読などの状態も変えない。

認証は `gws` が管理し、TODDは認証情報を扱わない。未認証なら、`gws auth login` の実行を案内する。

## GitHubプラグイン

`gh api graphql` を呼び出し、検索条件に合うIssueとPRを5分ごとに取得する。初回は、直近30日の間に更新されたものを対象にする。

| 設定 | 既定 |
|---|---|
| `host` | `github.com`。GitHub Enterpriseなら、そのホスト名。接続先は1つだけとする |
| `query` | `involves:@me OR review-requested:@me` |

IssueかPRの1件を、1つの項目にする。`externalId` はURLで、`occurredAt` は最後に更新された日時である。更新されると同じ項目が書き換わり、タイムラインの先頭に移る。自分の操作による更新も流す。

抜粋には、リポジトリと番号、最新の出来事を書く。出来事はコメント、レビュー、コミット、マージ、クローズ、ラベルや担当者の変更などで、`author` はそれを行った人とする。ほかのIssueからの参照は、更新日時が変わらないので除く。プロジェクトの項目の変更など、対象にしていない出来事で更新されたときは、その前の出来事が抜粋に残る。

検索には、`OR` と括弧を使える `ISSUE_ADVANCED` を指定する。GitHub Enterpriseの古い版でこれを使えるかは、確かめていない。

1回の要求で取得するのは、更新の新しい順に50件までとし、続きがあれば `hasMore` で知らせる。GitHubの検索が返すのは1,000件までなので、初回にそれを超えた分は取得しない。検索への反映が遅れた更新を拾えるように、次回は1日前から調べ直し、更新日時が変わったものだけを返す。ホストか検索条件が変わったら、30日前から取り直す。

作成、承認、変更の依頼、マージ、クローズ、再オープンは、`events` としても返す。PRのもとのリポジトリには、forkから作られたPRならforkの方を入れる。他人のforkに同じ名前のブランチがあっても、タスクと取り違えないためである。TODDは、PRを出した先も `subject` から確かめる。

認証は `gh` が管理し、TODDはトークンを扱わない。未認証なら、設定したホストを付けて `gh auth login` の実行を案内する。GitHubへの書き込みや、通知を既読にする操作はしない。

## 端末プラグイン

AIの端末を動かす。`plugin.yaml` は次のように書く。`terminal` の中は任意の機能で、対応しなければ省く。

```yaml
id: hc
name: Herdr
version: 0.1.0
protocolVersion: 1
kind: terminal
icon: terminal
iconImage: ./herdr.svg
executable: ./hc-plugin
requires: [hc]
setup: herdr core(https://herdr.dev)をインストールしてください
terminal:
  arrange: true
  openLabel: Open with Herdr
  idVariable: HC_TERMINAL_ID
  send: true
```

`idVariable` は、端末の中で動くプログラムが自分の端末のIDを知る環境変数の名前である。オーナーが自分で開いたAIの端末を、外のアプリで開くために使う。

### 選択

使うプラグインは、`config.yaml` の `terminal` に書く。書かれていなければ、同梱の `hc` を使う。同じIDのプラグインが追加されていても、`terminal` に書かれるまでは使わない。選ばれたものがそのMacになければ、代わりを使わずにエラーを表示し、AIを起動しない。

動いているAIは、起動したプラグインでしか止められない。そのため、使用中のプラグインと設定を `TODD-settings/terminal-in-use.json` に記録し、`config.yaml` が変わっても、[切り替える](ai-and-herdr.md#ツールの切り替え)まではそちらを使う。

画面の選択肢は、端末プラグインが2つ以上あるときに出る。`todd plugin use` でも切り替えられ、確認の方法は `todd plugin enable` と同じである。ただし、チャットのAIが実行したときは `config.yaml` に書くだけで、切り替えはアプリが行う。コマンドの中でAIを止めると、実行しているAI自身も途中で止まるためである。

### 要求と応答

要求には `protocolVersion`、`method`、`settings` のほか、次の項目を入れる。20秒(`send` は90秒)を超えたら失敗とする。

| `method` | 必須 | 要求 | 応答 |
|---|---|---|---|
| `list` | はい | なし | `terminals`: TODDが作った端末の一覧。終わったものも含む |
| `start` | はい | `start` | `terminal`: 作った端末 |
| `stop` | はい | `tab` | `{}`。そのタブの端末をすべて止め、一覧から消す。なければ何もしない |
| `arrange` | `arrange: true` のとき | `tabs`: 動いているタブの `tab`、`group`、`title`。`group` のないものは、外のアプリに並んでいれば外す | `isComplete`: まだ反映できない分が残っていれば `false` |
| `send` | `send: true` のとき | `tab` と `text` | `isSent`: AIが動き出したか許可を待っていて、送らなかったら `false`。文を入力し、送信まで行う |
| `open` | `openLabel` があるとき | `tab` と `group`。TODDのタブでない端末なら `terminal` だけ | `{}`。外のアプリで、その端末を前面に出す |

`start` の内容:

```json
{
  "tab": "タブのID",
  "group": { "id": "todd-<タスクのID>", "name": "タスク名" },
  "name": "todd-work-1a2b3c4d",
  "command": ["/usr/local/bin/claude", "--model", "sonnet"],
  "folder": "/Users/me/workspaces/2026-01-01_タスク名",
  "environment": { "TODD_TAB_ID": "タブのID" },
  "unsetEnvironment": ["CLAUDECODE"],
  "size": { "cols": 100, "rows": 24 }
}
```

端末1つの内容:

```json
{
  "id": "t1",
  "tab": "タブのID",
  "isLive": true,
  "exitCode": null,
  "wasKilled": false,
  "state": "working",
  "attach": ["/usr/local/bin/hc", "attach", "t1"]
}
```

- 端末は、TODDやプラグインが終了しても動き続けなければならない。
- `isLive` は、起動したコマンドが動いているかを表す。
- `wasKilled` は、終わった端末が外から止められたものかを表す。`true` なら異常終了とみなさない。省いてもよい。
- `state` は `idle`(まだ応答していない)、`working`、`blocked`(許可や回答を待っている)、`done`(応答を終えた)のどれかとする。分からなければ省く。省かれたら、TODDがAIのhookの記録から判断する。
- `attach` は、端末の表示と入力をつなぐコマンドで、必ず返す。TODDはチャットの表示に、内蔵の端末でこれを実行する。このコマンドが終わっても、AIは止めない。
- `unsetEnvironment` は、ツールが起動元から引き継いでいても、AIには渡さない環境変数である。
- `group` は、外のアプリで端末をまとめる単位を表す。worktreeなら、もとのリポジトリの `name` と `folder` を持つ `parent` が付く。TODDだけで見るチャットには付けないので、その端末は外のアプリに並べない。

### Herdrプラグイン

`hc` の端末に `todd.tab` のラベルを付け、どのタブのものかを見分ける。

- 呼び出しには `hc connect` を使い、APIに1行のJSONを送る。`hc run` には環境変数を渡す引数がなく、`hc ls` の出力にはラベルが含まれないためである。
- `hc` が起動する常駐プロセスは、呼び出し元の出力を開いたままにする。パイプでは読み終わらないので、ファイルで受け取る。
- 作業の端末には `herdr.space` と `herdr.tab` のラベルも付けるので、Herdr.appに現れる。名前は、Herdr.appが端末を表示したあとに `herdr-app do` で付ける。タスクのタイトルが変わったときだけ付け直すので、オーナーがHerdrで付けた名前は、それまで残る。
- 以前の版は、チャットにも同じラベルを付けていた。残っていれば、`herdr-app do terminal.park` で端末を動かしたまま画面から外し、ラベルを消す。オーナーが自分でHerdr.appに出した端末は外さない。
- Herdr.appは、もとのリポジトリを開いたスペースがあるときだけ、worktreeのスペースをその下に並べる。そのため、worktreeの端末を初めて並べるときと「Open with Herdr」のときに、リポジトリのスペースがなければ作る。オーナーが閉じたスペースは、それまで開き直さない。
- 「Open with Herdr」は、Herdr.appが動いていなければ起動する。オーナーが画面から外した端末は、元の場所に戻してから前面に出す。
- Herdr.appでタブやスペースを閉じると、AIも終了する。TODDの記録は残り、会話を再開できる。
- Herdr.appが表示した端末は、AIが異常終了すると、同じ端末のままシェルに置き換わる。起動したコマンドで見分け、AIが終了したものとして返す。

## Obsidianプラグイン(v0.2)

指定したvaultのファイルの更新を調べ、更新されたノートをタイムラインに流す。
