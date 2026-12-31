# データ設計

## 配置

データは、クラウドで同期するフォルダと、各Macに残すフォルダに分ける。

同期フォルダの既定は `~/todd` で、DropboxやOneDriveの中に変えられる。

```text
~/todd/
  tasks/<UUIDv7>.md       タスクとサブタスク
  daily/YYYY-MM-DD.md     Daily Note
  trash/<UUIDv7>.md       削除したタスク
  work/<UUIDv7>/          リポジトリのないタスクの作業フォルダ
  config.yaml             共有する設定
  sync/<machineId>.sqlite 各MacのDBの複製
  AGENTS.md, CLAUDE.md, .claude/, .agents/   AI向けの指示とスキル。TODDが更新する
  instructions.md         AIへのオーナーの指示。TODDは書き換えない
```

各Macのフォルダは `~/Library/Application Support/TODD` とする。

```text
  local.json              machineId、選択中のタスク、ウィンドウの状態
  index.sqlite            Markdownから作る索引
  state.sqlite            タイムラインなどの記録
  locks/                  ロックファイル
  recovered/              保存できなかった編集内容
  tmp/                    書き込み途中のファイル
```

AIやTODDが実行するものは、Codexのチャットから書き換えられないように、このフォルダの外に置く。Claude Codeに渡すスキルは、隣の `TODD-claude-plugin` に置く。有効にしたプラグインの記録は隣の `TODD-settings/plugins.json` に、AIの端末に使うプラグインは `TODD-settings/terminal.json` に書く。同期フォルダの場所も、隣の `TODD-settings/location.json` に書く。チャットの作業フォルダになる場所なので、書き換えられると、Codexが次の起動で書き込める範囲を広げられるためである。オーナーが選んだリポジトリは `TODD-settings/repositories.json` に、作業場の場所は `TODD-settings/workspaces.json` に書く。追加したプラグインは、隣の `TODD-plugins/<id>/` に置く。

worktreeは `~/.todd/worktrees/` に作り、同期フォルダには入れない。`~/Library/Application Support` に置かないのは、空白を含む場所では動かない開発ツールがあるためである。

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
repository: ~/src/github.com/example/app
registeredAt: 2026-12-11T10:30:00+09:00
---
## 背景
## ゴール
## 状況
## Next Action
## 参考リンク
## ログ

---

メモ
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
| `repository` | | 作業対象のリポジトリ |
| `registeredAt` | ○ | 登録日時 |
| `doneAt` | | 完了日時。あれば完了とみなす |
| `deletedAt` | | 削除日時。ゴミ箱のファイルにだけ付け、同時に削除したサブタスクを一緒に戻すために使う |

- Today、Tomorrow、Doneは `group` の値にしない。TodayとTomorrowは `scheduledOn` から、Doneは `doneAt` から決まるので、日付が変わってもファイルを書き換えずに済む。
- `order` には、2つの値の間に新しい値を作れる文字列(fractional indexing)を使う。並べ替えで書き換えるのは、動かしたタスクだけになる。同じ値になったらIDの順とする。
- サブタスクは `group` を持たず、親に従う。サブタスクの下にサブタスクは作れない。
- 知らないfrontmatterの項目は、消さずに残す。
- 親のファイルがないサブタスクと、定義のないグループのタスクは、見失わないようにLaterに表示する。
- メモは、`## ログ` より後で、コードブロックの外にある最初の `---` から始まる。このためログの中では `---` を使わない。
- `repository` のフォルダがそのMacにない場合は、場所を尋ねて `state.sqlite` に記録する。

作成中や作成失敗という状態は、ファイルには書かない。対応するチャットタブの記録から判断する。

## SQLite

| DB | 内容 | 失ったとき |
|---|---|---|
| `index.sqlite` | タスクのメタ情報、リンク、参考リンク | Markdownから作り直す |
| `state.sqlite` | 下の表の記録 | 他のMacの複製があれば取り込む。なければ失われる |

`state.sqlite` の主なテーブルは次のとおりである。

| テーブル | 内容 | 他のMacから取り込むか |
|---|---|---|
| `timeline_items` | タイムライン項目。プラグインIDと外部IDの組を一意とする | する |
| `timeline_marks` | お気に入り、タスクにした記録 | する |
| `chat_tabs` | タブの種類、対象タスク、依頼、AIの種類と会話ID、モデル、終了宣言・失敗・許可待ちの有無、待ち状態の最後の判定 | しない |
| `plugin_cursors` | プラグインが次に取得する位置、最後に取得した時刻、失敗の回数と理由 | しない |

お気に入りを項目本体と別のテーブルにするのは、再取得による更新で上書きされるのを防ぐためである。

## Mac間の同期

Markdownと `config.yaml` は、クラウドストレージがそのまま同期する。`index.sqlite` は同じMarkdownから各Macで作れるので、同期しなくても内容がそろう。

`state.sqlite` は、使用中のファイルを同期フォルダに置くと破損するおそれがあるため、複製を介して同期する([ADR 0005](../adr/0005-sync-sqlite-via-replicas.md))。

**書き出し**: 変更が30秒間落ち着いたときと、アプリの終了時に行う。各Macのフォルダで `VACUUM INTO` により複製を作り、`sync/<machineId>.sqlite` を置き換える。

**取り込み**: 他のMacの複製が変わったら、手元にコピーして `PRAGMA quick_check` で検査する。正常なら行ごとに比べ、`updatedAt` の新しい方を採用する。検査に失敗したら取り込まず、次の変更を待つ。

- お気に入りの解除は、行を消さず解除済みとして残す。行を消すと、他のMacの古い行で復活してしまう。
- 2台が同じメールを取得すると、IDの異なる同じ項目ができる。その場合は小さい方のIDにそろえ、参照を付け替える。
- 新しさは各Macの時計で比べるため、時計がずれていると古い変更が残ることがある。

クラウドストレージが作った競合コピーは、`<UUIDv7>.md` 以外のファイル名で同じ `id` を持つことから検出する。正しい名前のファイルを使い続け、競合コピーがあることをタスクに表示する。内容の統合は、オーナーが必要に応じてAIに頼む。

ファイルの実体がクラウドにしかない状態では読み込みに時間がかかるため、同期フォルダは「常にこのデバイスに保持」する設定を推奨する。

## 設定

`config.yaml` にはグループ、種類、外観、日付の切り替え時刻、使用するAI、プラグインの設定を書く。同期されるファイルなので、パスワードやトークンは書かない。認証は `gws` など、プラグインが使う道具に任せる。
