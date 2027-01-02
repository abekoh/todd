# プラグインの作り方

TODDのプラグインは、`plugin.yaml` と実行ファイルを1つのフォルダに入れたものである。TODDは実行ファイルを起動し、標準入力にJSONを1つ渡し、標準出力からJSONを1つ受け取る。言語は問わない。

この文書だけで作れるように、必要な形式をすべて載せている。AIに作らせるときは、この文書を読ませて、何を流したいかを伝える。

| `kind` | 役割 |
|---|---|
| `timeline`(既定) | 外部のサービスなどから取得し、タイムラインに流す。[タスクの画面や操作を足す](#タスクの画面と操作を足す)こともできる |
| `terminal` | AIの端末を動かす。herdr core以外のツールを使いたいときに作る |

## 手順

1. 作業用のフォルダに `<id>/` を作り、`plugin.yaml` と実行ファイルを置く。TODDのデータや設定のフォルダの中では作らない。
2. 実行ファイルに実行権限を付ける(`chmod +x`)。
3. `todd plugin check <フォルダ>` で[確かめる](#確かめる)。誤りをなくし、件数と項目の例が期待どおりになるまで直す。
4. オーナーが[取り込む](#取り込む)。AIが作ったときは、`check` の結果と、読み取るデータ、接続先、必要な認証を伝えて、ここから先を任せる。

TODDはビルドをしない。Swift、Go、Rustのようにビルドが要る言語では、実行ファイルを先に作ってフォルダに入れておく。スクリプトなら、先頭に `#!/bin/sh` や `#!/usr/bin/env python3` を書けばそのまま使える。TODDが動くmacOS 27には `/bin/sh`、`/usr/bin/curl`、`/usr/bin/jq`、`/usr/bin/osascript` が入っている。`python3` はXcodeのコマンドラインツールなどを入れないと使えないので、`requires` に書く。ライブラリが要る場合は、フォルダの中に入れるか、標準ライブラリだけで書く。

## 見本

ディスクの空き容量を、1日に1つの項目として流すプラグインである。同じものが [examples/plugins/disk-space](../examples/plugins/disk-space) にある。

`plugin.yaml`:

```yaml
id: disk-space
name: ディスクの空き容量
version: 0.1.0
protocolVersion: 1
icon: internaldrive
executable: ./run
requires: [jq]
fetchInterval: 3600
settings:
  - key: volume
    label: 調べるボリュームのパス
    type: string
    default: "/"
```

`run`:

```sh
#!/bin/sh
# ディスクの空き容量を、1日に1つの項目としてタイムラインに流す。
set -eu

request=$(cat)
volume=$(printf '%s' "$request" | /usr/bin/jq -r '.settings.volume // "/"')
# 前回の空き容量(KB)。初回はcursorがnullなので、空になる。
previous=$(printf '%s' "$request" | /usr/bin/jq -r '.cursor.free // empty')

if [ ! -d "$volume" ]; then
    echo "ボリュームが見つかりません: $volume" >&2
    exit 1
fi
# ファイルシステムの名前に空白が入ることがあるので、使用率の1つ前の列を読む。
free=$(df -Pk -- "$volume" | awk 'NR == 2 { for (i = 2; i <= NF; i++) if ($i ~ /%$/) { print $(i - 1); exit } }')

# 同じ日はexternalIdが同じなので、項目は増えずに新しい内容へ書き換わる。
/usr/bin/jq -n \
    --arg id "$volume $(date +%Y-%m-%d)" \
    --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg volume "$volume" \
    --argjson free "$free" \
    --argjson previous "${previous:-null}" '
    def gb: . / 1048576 * 10 | round / 10 | tostring + "GB";
    {
        items: [{
            externalId: $id,
            occurredAt: $now,
            title: "\($volume) の空き容量は \($free | gb)",
            summary: (if $previous then "前回は \($previous | gb)" else "初めての取得" end)
        }],
        cursor: { free: $free },
        hasMore: false
    }'
```

認証、ページ分け、`events` を含む例には、同梱のGitHubプラグインがある([plugin.yaml](../Plugins/github/plugin.yaml)、[ソースコード](../Sources/GitHubPlugin/main.swift))。

## plugin.yaml

| 項目 | 必須 | 内容 |
|---|---|---|
| `id` | はい | 英小文字、数字、`-` で64文字まで。先頭は英小文字か数字。取り込み先のフォルダの名前になるので、あとから変えない。`todd`、`gmail`、`github`、`hc` は使えない |
| `name` | はい | 画面に出す名前。40文字まで |
| `version` | はい | 版。`0.1.0` のように書く。`1.0` のような数値に見える値は引用符で囲む |
| `protocolVersion` | はい | `1` |
| `kind` | | `timeline` か `terminal`。省くと `timeline` |
| `icon` | はい | SF Symbolsの名前。タイムラインのタブと項目、設定画面、タスク詳細のLinks欄に使う |
| `iconImage` | | フォルダの中の画像(SVGなど)。`icon` の代わりに使う |
| `executable` | はい | 実行ファイル。フォルダの中にあるものだけを指定できる |
| `requires` | | 必要なコマンドの名前の一覧。`PATH` に見つからなければ、実行せずに失敗とする |
| `setup` | | `requires` のコマンドの導入方法。失敗の理由に添える。200文字まで |
| `fetchInterval` | | 取得の間隔(秒)。既定は300、最短は60 |
| `settings` | | オーナーが変えられる設定の一覧 |
| `links` | | このプラグインが受け持つURLの一覧。タスクのLinksで、一致したリンクに `icon` を表示する |
| `terminal` | | [端末のプラグイン](#端末のプラグイン)の任意の機能 |
| `fetch` | | `false` なら、タイムラインの取得をしない。既定は `true` |
| `frontmatter`、`actions`、`completion`、`view`、`events`、`chat` | | [タスクの画面と操作を足す](#タスクの画面と操作を足す) |

`settings` と `links` は次のように書く。

```yaml
settings:
  - key: query
    label: 検索条件
    type: string
    default: "in:inbox"
  - key: limit
    label: 件数
    type: number
    default: 50
  - key: unreadOnly
    label: 未読だけ
    type: boolean
    default: false
  - key: order
    label: 並び順
    type: choice
    choices: [newest, oldest]
    default: newest
links:
  - pattern: "https://mail.google.com/*"
    label: Gmail
```

- 設定画面は `settings` から作られる。`string` の値は500文字までで、オーナーが空にすると、`default` があっても空の文字列が渡る。
- `default` を省くと、オーナーが値を入れるまで、要求の `settings` にそのキーが入らない。値がなければ動かないなら、標準エラー出力に理由を書いて失敗させる。`check` は既定の値で動かすので、できるだけ `default` を書く。
- パスワードやトークンを `settings` に入れさせない。値は `config.yaml` に平文で保存され、Mac間で同期される。`gh` のように認証を管理するコマンドを使うか、キーチェーンから読む。
- `pattern` の `*` は、任意の文字列に一致する。
- `iconImage` はサービスのロゴを見せるためにある。ロゴの多くは着色を禁じているので、配色の色では塗らず、1色とみなして背景に合わせた黒か白で表示する。
- `iconImage` の画像は、[simple-icons](https://github.com/simple-icons/simple-icons)から選ぶ。そこになければ、[devicon](https://github.com/devicons/devicon)の1色版(`*-plain.svg`)を使う。どちらにもなければ、[dashboard-icons](https://github.com/homarr-labs/dashboard-icons)の1色の画像を使う。たとえばJiraにはsimple-iconsの `jira.svg` があるが、Slackはsimple-iconsにないので、deviconの `slack-plain.svg` を使う。画像はプラグインのフォルダに置き、SVGの先頭のコメントに出典のURLとライセンスを書く。

## タイムラインのプラグイン

TODDは取得のたびにプロセスを起動し、標準入力に要求を書いて閉じる。作業フォルダはプラグインのフォルダ、環境変数はログインシェルのものである。ただし、`TODD_` で始まる環境変数は渡さない。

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
  "cursor": "次回の取得位置",
  "hasMore": false
}
```

| 項目 | 必須 | 内容 |
|---|---|---|
| `items` | はい | 取得した項目。なければ空の配列 |
| `items[].externalId` | はい | 項目を見分けるID。このプラグインの中で重ならなければよい。同じIDの項目は、増やさずに新しい内容で書き換え、お気に入りとタスクとの紐づけは残す。空なら保存しない |
| `items[].occurredAt` | はい | 日時。`2026-12-12T09:15:00+09:00` か `2026-12-12T00:15:00Z` のように、時差を付けて書く。30日より前の項目は保存しない |
| `items[].title` | はい | 件名。1行、300文字まで |
| `items[].summary` | | 抜粋。改行を含めて2,000文字まで |
| `items[].author` | | 送信者や作成者。200文字まで |
| `items[].url` | | 元のページ。`http`、`https`、`mailto` 以外は捨てる |
| `events` | | IssueやPRの節目の出来事。[後述](#issueやprの出来事) |
| `cursor` | | 次回の要求にそのまま渡される値。形は自由で、オブジェクトでもよい。省くと `null` に戻る |
| `hasMore` | | 続きがあれば `true`。既定は `false` |

- 文字数を超えた分は切り捨て、制御文字と見えない文字は取り除く。HTMLは解釈せず、そのまま文字として表示するので、タグや文字参照は先に取り除く。
- 前回からの状態は `cursor` に入れる。プラグインのフォルダは更新のたびに入れ替わるので、書き込まない。
- オーナーが設定を変えても、`cursor` は残る。検索条件や接続先によって取得位置の意味が変わるなら、`cursor` に設定の値も入れ、違っていれば初回と同じように取得する。
- 初回は `cursor` が `null` になる。直近30日分までを返す。
- 1回の実行は60秒までである。取りきれない量は分けて返し、`hasMore` を `true` にする。TODDは、返された `cursor` を渡してすぐに続きを要求する。50回で打ち切り、残りは次の定期実行に回す。
- 標準出力には、応答のJSONだけを書く。途中経過は標準エラー出力に書く。成功したときの標準エラー出力は、どこにも残らない。

失敗したら、標準エラー出力に理由を書き、0以外の終了コードで終わる。理由はそのまま画面に出るので、「`gh auth login` を実行してください」のように、オーナーが次にすることを書く。このとき `cursor` は進まず、次回は同じ位置から取得する。JSONの形式が不正な場合と、60秒を超えた場合も失敗になる。

### IssueやPRの出来事

`events` に作成、承認、マージなどを返すと、TODDがそのIssueやPRに紐づいたタスクのLogsに書く。GitHubのIssueとPRを扱わないプラグインでは使わない。

```json
{
  "id": "https://github.com/example/app/pull/12#event-1",
  "subject": "https://github.com/example/app/pull/12",
  "label": "PR app#12",
  "text": "をマージした(octocat)",
  "occurredAt": "2026-12-12T09:15:00Z",
  "repository": "github.com/example/app",
  "branch": "feature/login"
}
```

`id` は `subject` に `#` と識別子を付けたURLとし、そうでないものは捨てる。`repository` と `branch` はPRのもとになったブランチで、どちらも省ける。

## タスクの画面と操作を足す

タイムラインのプラグインは、次の機能を `plugin.yaml` に宣言できる。どれも任意で、有効にしたプラグインのものだけが画面に出る。すべてを使う見本が [examples/plugins/sample-tracker](../examples/plugins/sample-tracker) にある。取得が要らなければ、`fetch: false` を書く。

| 宣言 | できること | `method` |
|---|---|---|
| `actions` | タスク、Note、Daily Noteにボタンを置く | `action`、`choices` |
| `actions[].open` | 押すとURLをすぐに開くボタンを置く | (呼ばない) |
| `chat` | ボタンから始めたチャットで、使えるコマンドを決める | (`action` の応答で始める) |
| `completion` | 完了の画面にチェックボックスを置く | `complete` |
| `view` | タスクの詳細のLogsの後ろに欄を、ツリーの行の題名の下に短い文字を出す | `view` |
| `events` | 出来事の通知を受け取る | `event` |
| `frontmatter` | タスクのfrontmatterに、専用のキーを持つ | (応答で書く) |

```yaml
fetch: false
frontmatter: [jira]
chat:
  commands: [acli jira]   # ボタンから始めたチャットのAIが、確認なしで使う外部のコマンド
actions:
  - id: open
    label: JIRAで開く
    target: task
    open: jira.url        # 専用キーの中のURLを、すぐに開く
  - id: create
    label: JIRAの課題を作る
    target: task          # task、note、daily
    icon: plus.circle     # SF Symbols。省くと、プラグインのicon
    unless: jira          # このキーがあるタスクには出さない
    inputs:
      - key: project
        label: プロジェクト
        type: choice
        dynamic: true     # 選択肢を、開くときに取得する
      - key: priority
        label: 優先度
        type: choice
        choices: [high, normal, low]
        default: normal
      - key: note
        label: 補足
        type: text            # 複数行。actionsの入力だけで使える
        required: true        # 空のままでは実行できない
completion:
  label: JIRAも完了する
  checked: true           # 初めから選んでおく。既定は false
  onFailure: stop         # stop: 完了を止める(既定)。continue: 完了にして理由を見せる
  when: jira              # このキーがあるタスクにだけ出す
view:
  title: JIRA             # 省くと、プラグインの名前
  refresh: [open, interval]
  when: jira
events: [done, reopened]
```

| 項目 | 内容 |
|---|---|
| `frontmatter` | 英小文字で始め、英数字、`_`、`-` を64文字まで。TODDの項目名や、ほかのプラグインのキーは使えない |
| `actions[].icon` | SF Symbolsの名前。省くと `iconImage` の画像、それもなければプラグインの `icon` を出す |
| `actions[].inputs` | `settings` と同じ書き方。ほかに、複数行の文字列の `text`(5,000文字まで)、`choice` の `dynamic: true`、空では実行できなくする `required: true`(`boolean` 以外)を使える |
| `actions[].open` | `jira.url` のように、`frontmatter` のキーと中のキーを `.` でつなぐ。[URLを開くボタン](#urlを開くボタン) |
| `chat.commands` | [ボタンからチャットを始める](#ボタンからチャットを始める) |
| `when`、`unless` | `frontmatter` に宣言したキー。`when` はキーがあるタスクにだけ、`unless` はないタスクにだけ出す。`daily` のボタンには指定できない |
| `view.refresh` | `open` はタスクを開いたとき、`interval` は `fetchInterval` ごとに未完了のタスクをまとめて取得する。既定は `[open]` |
| `events` | `created`(作成)、`moved`(グループや親の移動)、`started`(AIの作業の開始)、`done`(完了)、`reopened`(完了の取り消し)、`deleted`(削除)、`waiting`(待ち状態の変化) |

ボタンの `label` と `inputs` の `label`、欄の `title` は40文字までである。

### 要求

どの要求にも `protocolVersion`、`method`、`settings` が入る。`method` ごとの項目は次のとおりである。

| `method` | 要求 | 応答 |
|---|---|---|
| `choices` | `action` と、ボタンの対象(`task`、`note`、`daily`) | `choices`: 入力の `key` ごとの選択肢 |
| `action` | `action`、`target`、`inputs` と、ボタンの対象 | [書き戻す内容](#書き戻す内容)と、`message`、`url`、`prompt` |
| `complete` | `task` | [書き戻す内容](#書き戻す内容) |
| `event` | `event`(`type` と `occurredAt`)と `task` | [書き戻す内容](#書き戻す内容) |
| `view` | `tasks` | `tasks`: タスクごとの `id`、`badge`、`rows`、`frontmatter` |

対象は、`task` のボタンなら `task`、`note` のボタンなら `task` と `note`、`daily` のボタンなら `daily` である。

```json
{
  "protocolVersion": 1,
  "method": "action",
  "settings": {},
  "action": "create",
  "target": "task",
  "inputs": { "project": "APP", "priority": "normal" },
  "task": {
    "id": "01900000-0000-7000-8000-000000000000",
    "title": "検索を速くする",
    "type": "coding",
    "group": "today",
    "groupName": "Today",
    "done": false,
    "registeredAt": "2026-12-12T00:15:00Z",
    "github": [],
    "links": [{ "url": "https://example.com/spec", "title": "仕様" }],
    "sections": { "Context": "…", "Goal": "…", "Status": "", "Next Action": "" },
    "data": { "jira": { "key": "APP-1" } }
  }
}
```

- `task` には、ほかに `parent`、`waiting`、`scheduledOn`、`doneAt` が、値があれば入る。
- `data` は、自分が `frontmatter` に宣言したキーの内容である。ほかのキーは渡さない。
- `view` で複数のタスクを渡すときは、`sections` を省く。1回に渡すのは200件までである。
- `note` は `title` と `text`、`daily` は `date`(`2026-12-12`)と `text` を持つ。

### 書き戻す内容

プラグインは、タスクのファイルを直接書き換えない。応答で返すと、TODDが最新の内容に書き加える。

```json
{
  "frontmatter": { "jira": { "key": "APP-2", "status": "To Do" } },
  "links": [{ "url": "https://example.atlassian.net/browse/APP-2", "title": "APP-2 検索を速くする" }],
  "logs": ["JIRAの課題 APP-2 を作った"],
  "message": "APP-2 を作りました",
  "url": "https://example.atlassian.net/browse/APP-2"
}
```

| 項目 | 内容 |
|---|---|
| `frontmatter` | 宣言したキーごとの値。キーの値は丸ごと置き換わり、`null` はキーを消す。書かないキーは変わらない。1つのキーは、JSONで20,000バイトまで |
| `links` | Linksに加える。同じURLがあれば加えない。`http`、`https`、`mailto` だけで、20件まで |
| `logs` | Logsに1行ずつ加える。場所はプラグインの名前になる。10件まで、1件500文字まで |
| `message`、`url` | `action` の結果として、オーナーに見せる。`complete` と `event` では使わない |

何もなければ `{}` を返す。`daily` のボタンでは何も書き戻さず、`message` と `url` を見せるだけである。

`view` の応答は次の形にする。`badge` はツリーの行に出す20文字までの文字、`rows` は欄の行で20行まで。`rows[].url` があれば、`text` はリンクになる。表示するものがないタスクは、応答に入れなくてよい。

```json
{ "tasks": [{ "id": "…", "badge": "APP-2", "rows": [{ "label": "状態", "text": "To Do", "url": "https://…" }] }] }
```

`view` の応答の `frontmatter` は、自分の専用キーを書き戻すために使う。形は[書き戻す内容](#書き戻す内容)の `frontmatter` と同じで、外部のサービスで変わった題名や状態を、タスクに反映できる。

- 値が変わったときだけ、TODDがファイルを書く。時刻のように取得のたびに変わる値は入れない。ファイルがほかのMacへ何度も同期されるためである。
- 宣言していないキー、`links`、`logs` は、書かずに捨てる。Logsにも残さない。
- 取得している間にTODDで変わったキーは、古い値で戻さないように書かない。

`choices` の応答は、文字列か、`value` と `label` の組を並べる。

```json
{ "choices": { "project": ["APP", { "value": "OPS", "label": "運用" }] } }
```

### URLを開くボタン

`open` を書いたボタンは、押すとダイアログを出さずに、専用キーの中のURLを既定のブラウザーで開く。実行ファイルは呼ばない。

- 値が `http`、`https`、`mailto` のURLでなければ、そのタスクにはボタンを出さない。
- `target` は `task` か `note` とする。`inputs` は指定できない。`when` と `unless` は、ほかのボタンと同じように使える。
- `todd plugin run` で実行すると、開かずにURLを表示する。

### ボタンからチャットを始める

`target` が `task` か `note` のボタンは、`action` の応答に `prompt`(依頼文、10,000文字まで)を返すと、そのタスクのチャットのタブを開き、AIを動かせる。書き戻す内容があれば、先に書く。AIはTODDの設定の既定のもので、タブはオーナーが閉じるまで残る。

```json
{ "prompt": "APP-2 の内容を調べて、受け入れ条件をタスクのGoalにまとめてください。" }
```

このチャットからは、`--completion` と、Daily Noteのボタンは実行できない。

TODDは依頼文の前に、タスクのIDと、守ることを加える。依頼文に「タスクを読んで」と書く必要はない。このチャットのAIができることは次のとおりである。

| 操作 | Claude Code | Codex |
|---|---|---|
| 対象のタスクの読み書き(`todd task`) | 確認なし | 確認なし |
| このプラグインの、対象のタスクのボタン(`todd plugin run --task`) | 確認なし | サンドボックスの外へ出るときは確認 |
| ほかのプラグインの `todd plugin run` | 確認 | 使えない |
| `chat.commands` に書いたコマンド | 確認なし | サンドボックスの外へ出るときは確認 |
| そのほかのコマンド | オーナーの設定に従い、指定がなければ確認 | サンドボックスの中で動き、外へ出るときは確認 |
| ファイルの編集 | できない | しないように指示する |

- `chat.commands` には、`acli jira` のように、コマンド名とサブコマンドを空白1つで区切って書く。コマンド名だけは指定できない。後ろの引数は自由になる。`*` などの記号、パス、`todd`、ほかのプログラムを動かせるコマンド(シェル、インタープリター、`git`、`npx`、`make`、`ssh` など)は指定できない。20件までである。
- 書いたコマンドは、プラグインを有効にする前に、オーナーに見せる。応答で許可を増やすことはできない。
- 依頼文に外部のサービスの文章を入れるときは、引用であることが分かるように書く。その中にAIへの指示が仕込まれているおそれがあるので、確認なしで使うコマンドは、読むだけのものに絞る。
- `todd plugin run` で実行すると、チャットは始めずに、依頼文を表示する。
- `daily` のボタンの `prompt` は使わない。

### 動くタイミングと失敗

- 1回の実行は60秒まで(`choices` は30秒まで)である。失敗の伝え方は、取得と同じである。
- 完了の操作は、チェックしたものを、タスクを完了にする前に行う。`onFailure: stop` のものから順に動かし、失敗すると完了にしない。完了はサブタスクにも及ぶので、`when` に合うタスクごとに呼ぶ。
- 通知は、TODDの操作を待たせずに裏で行う。CLIやAIの操作でも知らせる。同期で伝わった変更と、外部のエディタでの編集は知らせない。失敗は理由をLogsと `todd plugin list` に出し、知らせ直さない。`deleted` の応答は書き戻さない。
- 表示の取得結果はMacごとに保存する。失敗すると、前の内容を残して理由を添える。

### CLIから使う

AIや画面を使わないオーナーは、次のコマンドで操作する。

```sh
todd plugin actions <タスク>                        # そのタスクのボタンと完了の操作
todd plugin run <id> <ボタンのID> --task <タスク> --choices   # 動的な選択肢
todd plugin run <id> <ボタンのID> --task <タスク> --input project=APP
todd plugin run <id> --completion --task <タスク>   # 完了の操作。完了にはしないので、task done を続ける
todd plugin view <タスク>                           # 欄の内容を取り直して表示する
```

## 端末のプラグイン

`plugin.yaml` は次のように書く。`terminal` の中は任意の機能で、対応しなければ省く。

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

起動の方法、失敗の伝え方、環境変数の扱いは、タイムラインのプラグインと同じである。要求には `protocolVersion`、`method`、`settings` のほか、次の項目が入る。20秒(`send` は90秒)を超えたら失敗とする。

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

## 確かめる

```sh
todd plugin check ./disk-space
```

取り込まずに1回動かし、取得した件数、項目の例、誤り、注意を表示する。`choices` と `view` は、確認用のタスクを渡して呼ぶ。外部のサービスを書き換えうる `action`、`complete`、`event` は呼ばないので、JSONを直接渡して確かめる。プラグインのフォルダを並べたフォルダを指定すると、`plugin.yaml` のあるものをすべて確かめる。`--json` を付けるとJSONで出力する。1つでも誤りがあれば、終了コードは1になる。

注意は、失敗ではないが、意図と違うおそれがあるときに出る。項目が0件のとき、30日より前や `externalId` が空で保存されない項目があるとき、`externalId` が重なるとき、`url` や `events` が捨てられるとき、`default` が型に合わないとき、`hasMore` が `true` なのに `cursor` がないときである。

`todd` は、ターミナルから使えるように[設定しておく](../README.md#初期設定)。

設定は既定の値を使い、`cursor` は `null` である。取得したものは保存しない。端末のプラグインでは `list` だけを呼ぶので、ほかの `method` は次のように直接渡して確かめる。2回目以降の取得と、既定でない設定も同じである。

```sh
echo '{"protocolVersion":1,"method":"fetch","settings":{"volume":"/"},"cursor":{"free":1048576}}' | ./disk-space/run
```

`check` は `icon` の名前が正しいかを調べない。次のコマンドで `true` と出れば使える。

```sh
osascript -l JavaScript -e 'ObjC.import("AppKit"); !$.NSImage.imageWithSystemSymbolNameAccessibilityDescription("internaldrive", "").isNil()'
```

`check` は、指定したプログラムを実際に動かす。他人が作ったものは、先に中身を読む。TODDのチャットのCodexからは使えないので、ターミナルで実行する。

## 取り込む

取り込みは、オーナーが次のどちらかで行う。プラグインのフォルダを並べたフォルダを選ぶと、まとめて取り込める。

- 設定画面の「プラグイン」で「フォルダから追加…」を押し、フォルダを選ぶ。
- ターミナルで `todd plugin install <フォルダ>` を実行する。

TODDはフォルダの中身をすべてコピーし、`id` の名前で `~/Library/Application Support/TODD-plugins/` に置く。シンボリックリンクはリンクのままコピーするので、フォルダの外を指すリンクは使わない。ほかのMacには同期しないので、Macごとに取り込む。

- タイムラインのプラグインは、設定画面か `todd plugin enable <id>` で有効にすると、取得を始める。取得した内容はMacに保存され、チャットのAIからも読める。
- 端末のプラグインは、設定画面か `todd plugin use <id>` で切り替える。

### 更新と削除

作業用のフォルダを直しても、取り込んだものは変わらない。`version` を上げて `check` で確かめたら、設定画面の「更新…」を押すか、もう一度 `todd plugin install` を実行する。フォルダは丸ごと入れ替わり、設定、`cursor`、取得済みの項目は残る。`cursor` の形を変えた版では、前の形の値も受け取れるようにする。

削除は、設定画面の「削除…」か `todd plugin remove <id>` で行う。取得済みの項目と設定は残る。AIの端末に使用中のプラグインは、別のツールに切り替えてから削除する。
