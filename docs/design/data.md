# データ設計

## 配置

データは、クラウドで同期するフォルダと、各Macに残すフォルダに分ける。

同期フォルダの既定は `~/todd` で、DropboxやOneDriveの中に変えられる。

```text
~/todd/
  tasks/<UUIDv7>.md       タスクとサブタスク
  daily/YYYY-MM-DD.md     Daily Note
  attachments/<UUIDv7>/   タスクの添付ファイル
  attachments/YYYY-MM-DD/ Daily Noteの添付ファイル
  trash/<UUIDv7>.md       削除したタスク
  trash/attachments/<UUIDv7>/   削除したタスクの添付ファイル
  config.yaml             共有する設定
  repositories.yaml       リポジトリの索引
  sync/<machineId>.sqlite 各MacのDBの複製
  AGENTS.md, CLAUDE.md, .claude/, .agents/   AI向けの指示とスキル。TODDが更新する
  instructions.md         AIへのオーナーの指示。TODDは書き換えない
```

各Macのフォルダは `~/Library/Application Support/TODD` とする。

```text
  local.json              machineId、機体の識別子、選択中のタスク、CLIが頼んだ完了の画面
  index-<版>.sqlite       Markdownから作る索引。版の違うTODDが同時に動いても壊れないように、形を変えたら別のファイルにする
  state.sqlite            タイムライン、チャットと作業のAIの状態などの記録
  locks/                  ロックファイル
  recovered/              保存できなかった編集内容
  favicons/               リンク先のサイトのアイコン。消しても取り直す
  tmp/                    書き込み途中のファイル
```

AIやTODDが実行するものは、Codexのチャットから書き換えられないように、このフォルダの外に置く。Claude Codeに渡すスキルは、隣の `TODD-claude-plugin` に置く。使用中の端末プラグインは、隣の `TODD-settings/terminal-in-use.json` に記録する。同期フォルダの場所も、隣の `TODD-settings/location.json` に書く。チャットの作業フォルダになる場所なので、書き換えられると、Codexが次の起動で書き込める範囲を広げられるためである。追加したプラグインは、隣の `TODD-plugins/<id>/` に置き、取り込み元を `TODD-settings/plugin-sources.json` に記録する。

worktreeは `~/worktrees/<リポジトリ>/<ブランチ>` に、リポジトリのないタスクの作業フォルダは `~/workspaces/` に作り、同期フォルダには入れない。どちらにも、タスクのIDとリポジトリの名前を書いた `.todd` を置く。ブランチ名の `/` は、フォルダ名では `-` に置き換える。以前の版が同期フォルダの `work/<UUIDv7>/` に作ったフォルダは、移さずに使い続ける。`~/Library/Application Support` に置かないのは、空白を含む場所では動かない開発ツールがあるためである。

## ID

タスク、カスタムグループ、タイムライン項目、チャットタブ、MacのIDにはUUIDv7を使う。SQLite内部でIDが必要な場合も同じである。UUIDv7は先頭が時刻なので、CLIの短縮指定には**末尾**の文字を使う。

## タスクのファイル

タスクとサブタスクは同じ形式で、1件を1ファイルに保存する。

```markdown
---
id: 0193b2c4-7a10-7c3e-9f52-3d1e8a6b4c07
title: UIを実装する
type: coding
group: scheduled
scheduledOn: 2026-12-12
order: a0V
waiting: ai
workspaces:
- repository: github.com/example/app
  branch: feature/login
  worktree: ~/worktrees/github.com/example/app/feature-login
github:
- https://github.com/example/app/pull/12
registeredAt: 2026-12-11T10:30:00+09:00
---
## Context
## Goal
## Links
- [仕様](https://example.com/spec)
## Status
## Next Action
## Logs
| Timestamp | From | Detail |
|---|---|---|
| 2026-12-11 10:30 | TODD | タスクを作成した |

---
# Note

---
# Plan
#ai-generated

1. APIを追加する
```

| 項目 | 必須 | 内容 |
|---|---|---|
| `id` | ○ | ファイル名と同じ値 |
| `title` | ○ | タイトル |
| `type` | ○ | 種類の識別子 |
| `parent` | | サブタスクの場合に、親のID |
| `group` | 親のみ | `draft`、`scheduled`、`later`、またはカスタムグループのID |
| `scheduledOn` | | 予定日。`group: scheduled` のときに必須 |
| `order` | ○ | 同じグループ、または同じ親の中での並び順を表す文字列 |
| `waiting` | | `ai`、`others`、`owner`。なければ待ちなし |
| `workspaces` | | [作業場](#作業場の記録)のリスト |
| `github` | | タスクで進めるGitHubのIssueとPRのURLのリスト |
| `outputs` | | PR以外の成果物のリスト。要素には `url`、`title`、登録したAIが受け持つ `repository`、確認した日時の `confirmedAt` を書く |
| `registeredAt` | ○ | 登録日時 |
| `doneAt` | | 完了日時。あれば完了とみなす |
| `deletedAt` | | 削除日時。ゴミ箱のファイルにだけ付ける。同時に削除したサブタスクを一緒に戻すことと、7日後に自動で消すことに使う。なければ自動では消さない |

- Today、Tomorrow、Doneは `group` の値にしない。TodayとTomorrowは `scheduledOn` から、Doneは `doneAt` から決まるので、日付が変わってもファイルを書き換えずに済む。
- `order` には、2つの値の間に新しい値を作れる文字列(fractional indexing)を使う。並べ替えで書き換えるのは、動かしたタスクだけになる。同じ値になったらIDの順とする。
- サブタスクは `group` を持たず、親に従う。サブタスクの下にサブタスクは作れない。
- 知らないfrontmatterの項目は、消さずに残す。
- 親のファイルがないサブタスクと、定義のないグループのタスクは、見失わないようにLaterに表示する。

### 本文

本文は、コードブロックの外にある `---` で区切る。最初の区切りより前が固定項目、後ろがNoteで、区切るたびに次のNoteになる。

- 固定項目の中では `---` と、固定項目と同じ見出しを使えない。保存する前に調べ、あればエラーにする。閉じていないコードブロックも、後ろの項目を巻き込むので断る。
- `Links` は箇条書きにする。タスクへのリンクは `- [[ID|題名]]` と書く。リンクとして読めない行は、消さずに残す。
- `Logs` は表にする。内容の `|` と `\` はエスケープし、改行は空白に置き換える。日時に時差は書かない。GitHubの出来事の行では、内容のリンク先を出来事のURLにする。TODDはこのURLで、書いたかどうかを見分ける。ファイルと一緒に同期されるので、2台のMacで動かしても重ならない。
- 最初のNoteはオーナー専用で、見出しを `# Note` とする。ファイルになければ、画面では空のNoteとして補う。
- 先頭の見出しのすぐ下に `#ai-generated` があるNoteを、AIのNoteとみなす。Noteの題名は、最初の見出しから取る。

### 添付ファイルのリンク

添付ファイルへは、本文のファイルからの相対パス `../attachments/<タスクIDか日付>/<ファイル名>` でリンクする。`tasks/` と `daily/` のどちらからも同じ形になり、保存先の場所がMacごとに違っても通じる。空白、括弧、`%`、`#` などはパーセントエンコードし、日本語はそのまま書く。

添付するときは、同期フォルダの外にコピーしてから、ロックを取って移す。大きいファイルのコピー中も、ほかの保存を待たせないためである。添付のフォルダが別の場所へのリンクに置き換えられていたら、添付も、タスクの削除と復元も断る。

### 作業場の記録

`workspaces` の要素には、次の項目を書く。同じリポジトリは、1つのタスクに1つだけ登録できる。

| 項目 | 内容 |
|---|---|
| `repository` | ghqのrootから見たリポジトリの場所。rootの場所がMacごとに違っても通じる |
| `branch` | ブランチの名前。なければ、作業を始めるときに `todd/<タスクIDの末尾8文字>` とする |
| `worktree` | worktreeの場所。作ったときに書く |
| `folder` | リポジトリを使わない作業フォルダの場所。ほかの3つとは一緒に書かない |

`worktree` と `folder` の場所は、Macによってはない。ない場合は、作業を始めるときに作り直す。片付けても記録は消さない。

### プラグインの専用キー

[プラグインが宣言した専用キー](../plugin-guide.md#タスクの画面と操作を足す)は、`jira:` のようにfrontmatterの最上位に置く。中身の形はプラグインが決め、TODDは解釈しない。知らないキーと同じように、TODDの操作で消えることはない。

### 作成中のタスク

作成中や作成失敗という状態は、ファイルには書かない。対応するチャットタブの記録から判断する。

## SQLite

| DB | 内容 | 失ったとき |
|---|---|---|
| `index-<版>.sqlite` | タスクのメタ情報、リンク、Links | Markdownから作り直す |
| `state.sqlite` | 下の表の記録 | 他のMacの複製があれば取り込む。なければ失われる |

`state.sqlite` の主なテーブルは次のとおりである。

| テーブル | 内容 | 他のMacから取り込むか |
|---|---|---|
| `timeline_items` | タイムライン項目。プラグインIDと外部IDの組を一意とする | する |
| `timeline_marks` | お気に入り、タスクにした記録 | する |
| `chat_tabs` | タブの種類、対象のタスクとリポジトリ、依頼、AIの種類と会話ID、モデル、終了宣言・完了の宣言・失敗・許可待ちの有無、待ち状態の最後の判定 | しない |
| `pull_requests` | タスクに登録したPRの、最後に調べた状態 | しない |
| `agent_messages` | 作業のAIに送った出来事。同じものを2度送らないために使い、タブと一緒に消す | しない |
| `plugin_events` | プラグインが知らせた、IssueやPRの節目の出来事。30日で消す | しない |
| `plugin_cursors` | プラグインが次に取得する位置、最後に取得した時刻、失敗の回数と理由 | しない |
| `plugin_views`、`plugin_view_attempts` | プラグインが返した欄とツリーの内容、定期取得した時刻 | しない |
| `plugin_outbox` | まだプラグインに知らせていない出来事 | しない |
| `plugin_failures` | 通知や表示の、最後の失敗 | しない |
| `sync_state` | 各Macの複製を最後に読み書きした時刻、内容を見分ける値、読めなかった理由 | しない |

お気に入りを項目本体と別のテーブルにするのは、再取得による更新で上書きされるのを防ぐためである。

## Mac間の同期

Markdownと `config.yaml` は、クラウドストレージがそのまま同期する。`index-<版>.sqlite` は同じMarkdownから各Macで作れるので、同期しなくても内容がそろう。

`state.sqlite` は、使用中のファイルを同期フォルダに置くと破損するおそれがあるため、複製を介して同期する([ADR 0005](../adr/0005-sync-sqlite-via-replicas.md))。

**書き出し**: 変更が30秒間落ち着いたときと、アプリの終了時に行う。各Macのフォルダで `VACUUM INTO` により複製を作り、取り込みの対象でない表を取り除いてから、`sync/<machineId>.sqlite` を置き換える。前に書き出したときから内容が変わっていなければ、クラウドへの送信を増やさないように、何もしない。

**取り込み**: 同期フォルダが変わったときと5分ごとに、他のMacの複製を調べる。前に読んだときから大きさか更新時刻が変わっていれば、手元にコピーして `PRAGMA quick_check` で検査し、行ごとに新しい方を採用する。項目の内容は `updatedAt` で、お気に入りとタスクにした記録は、それぞれ `favoriteAt` と `taskAt` で比べる。検査に失敗したら取り込まず、次の変更を待つ。理由は設定画面に表示する。

- お気に入りの解除は、行を消さず解除済みとして残す。行を消すと、他のMacの古い行で復活してしまう。解除の記録は1年残す。
- 期限を過ぎた項目のお気に入りを解除しても、1日は一覧に残し、元に戻せるようにする。
- 2台が同じメールを取得すると、IDの異なる同じ項目ができる。その場合は小さい方のIDにそろえ、参照を付け替える。
- 新しさは各Macの時計で比べるため、時計がずれていると古い変更が残ることがある。先の時刻が書かれていれば、取り込んだ時刻に直す。
- 自分の複製は、手元のDBを失ったときだけ読む。
- 新しいMacに環境を移すと `local.json` も複製され、2台が同じ名前の複製を書いてしまう。`local.json` に機体の識別子も記録し、違うMacで動いたら `machineId` を作り直す。

複製は、別の端末やAIからも書き換えられる。取り込むときは、プラグインの出力と同じように文字列の長さと制御文字を直し、形式の合わない行は捨てる。

クラウドストレージが作った競合コピーは、`<UUIDv7>.md` 以外のファイル名で同じ `id` を持つことから検出する。正しい名前のファイルを使い続け、競合コピーがあることをタスクに表示する。内容の統合は、オーナーが必要に応じてAIに頼む。

ファイルの実体がクラウドにしかない状態では読み込みに時間がかかるため、同期フォルダは「常にこのデバイスに保持」する設定を推奨する。

## リポジトリの索引

`repositories.yaml` は、AIとオーナーがタスクの作業場を決めるときに読む。

```yaml
repositories:
- repository: github.com/example/app
  origin: git@github.com:example/app.git
  summary: 家計簿アプリのAPI。明細の取り込みや集計を変えるときに選ぶ。
  technologies: [Go, PostgreSQL]
  note: 本番環境で使っている
  commit: 1a2b3c4d…
```

- `summary` と `technologies` はAIが書き、更新のたびに上書きする。`note` はオーナーが書き、TODDは変えない。
- `commit` は要約したときのコミットで、いまの `HEAD` と違えば要約し直す。
- `origin` に認証情報が含まれていれば、取り除いて書く。HTTPSかSSHの決まった形でなければ書かない。
- 更新の途中で書かれた `note` を消さないように、1件ずつ最新のファイルを読んで書き換える。

要約には、コミット済みのファイルのうち、README、依存の定義、ファイル名の一覧だけを使う。`.env` など、ほかのファイルの中身は読まない。資料に指示が仕込まれていても実行できないように、`claude -p` にはツールを与えない。Bedrockなどの認証の指定を読めるように `--setting-sources user` でオーナー自身の設定だけを読ませ、hookは `disableAllHooks` で止める。

## Logsから作るタイムライン項目

タスクの再読み込み時とCLIの一覧取得時に、直近30日分のLogsを `timeline_items` に取り込む。プラグインIDの `todd` はこの用途に予約する。GitHubや他のタイムラインプラグインの名前がFromにある行は除く。

外部IDはタスクID、Logsの行のSHA-256をBase64で表した文字列、同じ行の出現回数をコロンでつなぐ。日時は初回に現地時間として読み、再取り込みでは件名だけを更新する。タスクを削除したときは、同期で項目が復活しても表示されないように、一覧を読むときにタスクの有無を確かめる。

## 設定

`showToddEvents` はTODDの出来事を表示するかどうかを表す。既定値は `true`。

`config.yaml` にはグループ、種類、外観、開閉と表示、日付の切り替え時刻、既定のAI、AIの端末に使うツール、プラグインの有効化と設定を書く。同期されるファイルなので、パスワードやトークンは書かない。認証は `gws` や `gh` など、プラグインが使う道具に任せる。

プラグイン、端末のツール、タイムラインのタブの順、開閉と表示は、次の形で書く。どれも省略できる。

```yaml
terminal: hc          # AIの端末に使うプラグイン。省くと同梱の hc
plugins:
- id: gmail
  enabled: true       # 省くと無効
  settings:
    query: in:inbox
timelineTabs:         # タイムラインのタブの順。並べ替えるまで書かない
- gmail
- todd
layout:
  showTimeline: true
  collapsedSections:  # 閉じている、タスク詳細の見出し
  - Frontmatter
  collapsedRows:      # 閉じている、ツリーの行
  - group:done
```

`timelineTabs` には、`todd` かプラグインのIDを左から順に書く。表示するタブのうち、ここにないものは、TODD、プラグインのフォルダ順の順で末尾に置く。タブを動かすときは、表示中でここにないタブを末尾に加えてから動かす。無効にしたプラグイン、非表示のTODD、このMacにないプラグインのIDは消さないので、また表示したときに同じ順になる。

開閉の操作は画面にすぐ反映し、0.5秒落ち着いてからまとめて書く。書くときは、最新のファイルに操作の分だけを加え、待っている間に届いたほかのMacの変更を残す。

以前の版は、有効にしたプラグインを `TODD-settings/plugins.json` に、端末のツールを `TODD-settings/terminal.json` に、開閉と表示をUserDefaultsに記録していた。アプリの起動時に、`config.yaml` にまだない項目だけを移し、書き込みに成功したら古い記録を消す。`plugins.json` があるMacでは、有効でないプラグインにも `enabled: false` と書く。書かないと、別のMacの移行で有効に戻ってしまうためである。有効にしたあとで設定が変わり、確認を待っていたものも `false` とする。

外観は次の形で書く。どれも省略でき、知らない値は既定とみなす。

```yaml
appearance:
  mode: system      # system、light、dark
  theme: standard   # standard、sepia、ocean、forest、catppuccin-latte、catppuccin-frappe、catppuccin-macchiato、catppuccin-mocha、custom
  accent: system    # system、blue、purple、pink、red、orange、yellow、green、gray
  colors:           # custom で使う色
    background: "#1E1E2E"
    sidebar: "#181825"
    text: "#CDD6F4"
    accent: "#CBA6F7"
    selectionText: "#1E1E2E"
    attention: "#FAB387"
```

`standard` から `forest` までは、明るさに合わせて色が変わる。それ以外は色が決まっているので、`mode` は使わず、背景の色に合わせてライトかダークにする。`accent` は `custom` では使わない。

配色は、カンマで区切った文字列でまとめて指定できる。6色なら上の `colors` の順、8色か10色ならSlackの順とみなす。Slackの配色は、次のように対応させる。

| TODDの色 | Slackの色 |
|---|---|
| `background`、`sidebar` | 1番目。サイドバーの背景 |
| `accent` | 3番目。選択中の項目 |
| `selectionText` | 4番目。選択中の項目の文字 |
| `text` | 6番目。文字 |
| `attention` | 8番目。通知のバッジ |

Slackの文字の色はサイドバーの上で読めるように選ばれているので、TODDでは本文の背景にもサイドバーの色を使う。
