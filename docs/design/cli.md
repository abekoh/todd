# CLI設計

`todd` は、GUIでできる操作をすべて提供する。

## 共通の規則

- `--json` を付けるとJSONで出力する。AI向けの指示では、常に付けるよう求める。
- タスクはIDの全体か、一意に決まる末尾4文字以上で指定する。`current` と書くと、GUIで選択中のタスクになる。
- 本文の全体を渡す `task add` と `task edit` の `--body-file` は、固定項目の6つの見出しが決まった順にそろっていなければ、ひな形を示してエラーにする。
- Goalが1行、StatusとNext Actionが3行を超えたら、標準エラー出力に警告し、書き込みは続ける。`task section` でも同じである。
- 長い本文は `--body-file -` で標準入力から渡す。チャットの中では、ファイルのパスは指定できない。
- 対話的な確認は出さない。確認が必要な操作は、オプションがなければエラーにする。

| 終了コード | 意味 |
|---|---|
| 0 | 成功 |
| 1 | 実行時のエラー |
| 2 | 引数の誤り |
| 3 | 対象が見つからない |
| 4 | 明示的な指定が必要(未完了のサブタスクがあるなど) |

## コマンド

| コマンド | 内容 |
|---|---|
| `todd current` | 選択中のタスク |
| `todd select <task> [--open]` | GUIの選択を変える。`--open` を付けると、TODDを前面に出す |
| `todd task list [--group G] [--waiting W] [--done-on DATE] [--all] [--deleted]` | 一覧。既定では、完了したタスクを含めない |
| `todd task show <task>` | メタ情報と本文 |
| `todd task add --title T [--group G] [--parent P] [--type Y] [--repository R]... [--body-file F]` | 作成。グループの既定はDraft |
| `todd task edit <task> [--title T] [--type Y] [--body-file F]` | 変更 |
| `todd task section <task> <項目> [--append] --body-file F` | 固定項目の1つを置き換えるか、追記する。項目は `Context`、`Goal`、`Links`、`Status`、`Next Action` |
| `todd task section <task> Status --repository R --body-file F` | Statusのうち、リポジトリRの1行だけを置き換える |
| `todd task log <task> --body-file F` | Logsに1行加える。日時と場所はTODDが付ける |
| `todd task note list <task>` | Noteの一覧 |
| `todd task note set <task> --title T [--owner] --body-file F` | 同じ題名のAIのNoteを書き換える。なければ作る。`--owner` を付けると、オーナーのNoteを書き換える |
| `todd task note remove <task> --title T` | AIのNoteを消す |
| `todd task github add <task> --url U` | タスクで進めるIssueかPRの登録。Linksにも加え、取得済みの出来事は、すぐLogsに書く |
| `todd task github remove <task> --url U` | 登録を外す。LinksとLogsに書いたものは残る |
| `todd task output list <task>` | 登録した成果物の一覧 |
| `todd task output add <task> --url U --title T` | PR以外の成果物の登録。同じURLがあれば、題名を変えて未確認に戻す |
| `todd task output confirm <task> --url U` | 成果物を確認済みにし、作業のAIに伝える。AIのタブからは使えない |
| `todd task output remove <task> --url U` | 登録を外す |
| `todd task move <task> [--group G] [--before T \| --after T]` | 移動と並べ替え。未完了のタスクだけを動かせる |
| `todd task move <task> --parent P` | サブタスクにする |
| `todd task done <task> [--with-subtasks]` | 完了。作業のAIと作業場はそのまま残す |
| `todd task reopen <task>` | 完了の取り消し |
| `todd task wait <task> ai\|others\|owner\|none` | 待ち状態の変更 |
| `todd task link <task> --url U [--title T]` | Linksへの追加 |
| `todd task attach <task> <file>...` | ファイルをコピーして添付し、Markdownのリンクを出力する。本文は変えない。AIのタブからは使えない |
| `todd task delete <task>`、`todd task restore <task>` | ゴミ箱への移動と復元 |
| `todd task purge <task> \| --all` | ゴミ箱から完全に消す。サブタスクも消し、作業場を片付ける。片付けられないタスクは残す。`--all` で残したものがあれば、理由を出して終了コード1にする |
| `todd refresh [<task>]` | 状態の再チェック。ファイルを読み直し、作業のAIの状態を端末プラグインに問い合わせる |
| `todd group list\|add\|rename\|move\|delete` | グループの操作 |
| `todd type list\|add\|delete` | タスクの種類の操作 |
| `todd daily show\|edit [DATE]` | Daily Note |
| `todd daily attach <file>... [--date DATE]` | Daily Noteへの添付。日付の既定は今日。出力は `task attach` と同じ |
| `todd timeline list [--plugin P] [--favorite] [--limit N]` | タイムラインの一覧。既定は100件まで。`--plugin todd` で各タスクのLogsから取り込んだ項目に絞る |
| `todd timeline show\|favorite\|unfavorite <item>` | 項目の操作 |
| `todd timeline task <item> [--title T]` | 件名とリンクの入ったタスクをDraftに作る。AIに下書きさせるには、続けて `todd draft start` を使う |
| `todd timeline fetch [--plugin P]` | すぐに取得する |
| `todd workspace list` | このMacにある作業場の一覧 |
| `todd workspace locate <folder>...` | フォルダがどのタスクの作業場にあるか。タスクの記録と合わないものは出力しない |
| `todd workspace set <task> --repository R [--branch B]` | 作業するリポジトリとブランチの記録。作業は始めない |
| `todd workspace unset <task> --repository R` | 記録を消す。このMacにworktreeが残っていれば中止する |
| `todd workspace start <task> [--repository R [--branch B] \| --no-repository] [--agent claude\|codex] [--model M] [--effort E]` | 記録したリポジトリごとに作業場を作り、別のAIに作業させる。記録がなければ、どちらかの指定が要る。AIを省くと既定のAIを使い、モデルとeffortを省くとAI自身の設定に従う。`--effort` はClaude Codeならlow〜max、Codexならモデルが対応する値(ultraなど)を指定する |
| `todd workspace open <task> [--repository R]` | 作業のAIの端末を、外のアプリで開く |
| `todd workspace finish <task>` | 作業の完了の宣言。TODDが始めた作業のAIだけが使える |
| `todd workspace clean <task>` | 作業場の片付け |
| `todd completion show <task> [--refresh]` | 完了の候補かどうかと、PR、成果物、作業のAIの状態。`--refresh` を付けると、PRの状態を `gh` で調べ直す |
| `todd completion open <task>` | TODDを前面に出し、完了の画面を開く。アプリが起動していなければ起動する。AIのタブからは使えない |
| `todd plugin actions [<task>]` | 有効なプラグインのボタンと、完了のときの操作 |
| `todd plugin run <id> <action> [--task T] [--note N] [--date D] [--input k=v]... [--choices]` | ボタンの実行。`--choices` は動的な選択肢の取得だけをする。URLを開くボタンはURLを表示し、依頼文が返ってもチャットは始めずに表示する |
| `todd plugin run <id> --completion --task <task>` | 完了の画面のチェックにあたる操作。タスクは完了にしない |
| `todd plugin view <task> [--plugin P]` | 欄とツリーの内容を取り直して表示する |
| `todd plugin deliver` | まだ知らせていない出来事を知らせる。`todd` が裏で起動する |
| `todd repository list` | リポジトリの索引。索引にまだないものも含む |
| `todd repository get <URL>` | URLのリポジトリを `ghq get` で取得し、場所を返す。このMacにあれば、取得せずに返す。AIが実行するときは、オーナーに確認する |
| `todd repository refresh [--all]` | 索引の更新。`--all` では、変わっていないものも要約し直す |
| `todd grill start <task> [--prompt-file F] [--agent claude\|codex] [--model M] [--effort E]` | Grillの開始。`F` には追加の依頼を書く |
| `todd grill read <task> --repository R...` | GrillのAIが、ghqで管理しているリポジトリを読めるようにする。TODDのタブでは、質問中のGrillからだけ使える。TODDの外では、場所を返すだけになる |
| `todd grill finish <task>` | Grillの終了宣言。TODDの外では、Logsに書くだけになる |
| `todd draft start <task> [--prompt-file F]` | AIによる下書きの開始。タイトル、種類、リポジトリ、Linksを整えさせ、本文は書かせない。依頼を省くと、前回の依頼を使う |
| `todd draft finish <task>` | 下書きか内容作成の終了宣言。TODDの外では、Logsに書くだけになる |
| `todd chat list` | チャットタブの一覧 |
| `todd chat new [--agent claude\|codex]` | 手動のタブを開く |
| `todd chat focus\|close <tab>` | タブを前面に出す、閉じる |
| `todd instructions` | AI向けの指示。本文の書き方と、`instructions.md` の全文を出力する。AIのどのタブからも使える |
| `todd hook [--agent claude\|codex]` | AIのhookから呼ばれる内部用のコマンド。`--agent` は、設定画面で登録したhookが付ける |
| `todd plugin list` | プラグインの一覧、設定、最後のエラー |
| `todd plugin check <フォルダ>` | 作ったプラグインを、取り込まずに1回動かして確かめる。直下に `plugin.yaml` がなければ、1階層下のものをすべて確かめる。何も保存しない。誤りがあれば終了コード1にする。Claude Codeのチャットからは確認し、Codexのチャットからは使えない |
| `todd plugin install <フォルダ>` | フォルダにあるプラグインを、このMacに取り込む。取り込み済みなら置き換える。対象を見せて確認する。Codexのチャットからは使えない |
| `todd plugin remove <id>` | 追加したプラグインを、このMacから削除する。取得済みの項目と設定は残す。確認の方法は `install` と同じである |
| `todd plugin enable\|disable <id>` | 有効にする、無効にする。すべてのMacに反映する。有効にするときは設定を見せて確認する。Codexのチャットからは有効にできない |
| `todd plugin use <id>` | AIの端末を動かすプラグインを切り替える。止めるAIを見せて確認する。Claude Codeのチャットからは選ぶだけで、アプリが確認して切り替える。Codexのチャットからは使えない |
| `todd plugin set <id> <key> [<value>]` | 設定を変える。値を省くと既定に戻す |
| `todd config get\|set` | 設定。項目は `showToddEvents`、`dayStartHour`、`agent`、`mode`、`theme`、`accent`、`colors`、`dataRoot`。`showToddEvents` を `false` にすると画面とCLIの一覧からTODDの項目を除く。`colors` には[配色の文字列](data.md#設定)を渡す |
| `todd sync` | タイムラインの記録を、ほかのMacとすぐに合わせる。アプリの起動中は自動で行う |
| `todd doctor` | 外部コマンド、索引、競合コピーの検査。`--rebuild-index` で索引を作り直す |

`todd completion show --json` と `todd workspace locate --json` は、Herdrのmodなど、TODDの外の画面が使う。前者は次の形で出力する。

```json
{
  "id": "タスクのID",
  "title": "タスク名",
  "done": false,
  "isCandidate": true,
  "pullRequests": [{ "url": "https://github.com/example/app/pull/1", "state": "merged", "isDraft": false, "checkedAt": "2027-01-01T12:00:00+09:00" }],
  "outputs": [{ "url": "https://example.com/doc", "title": "設計書", "confirmed": true }],
  "agents": [{ "repository": "github.com/example/app", "declared": true, "working": false }]
}
```

`state` は `open`、`merged`、`closed`、`unknown`(まだ調べていない)のどれかである。`--refresh` で調べられなかったPRには、理由を `error` に入れる。オーナーが自分で開いたAIには `declared` がない。

`--group` には `draft`、`today`、`tomorrow`、`later`、カスタムグループの名前かIDを指定する。`today` と `tomorrow` は予定日に変換して保存する。

リポジトリは `github.com/example/app` の形で指定する。`app` や `example/app` のような末尾も、このMacのghqで一意に決まれば使える。`--repository` は、`task add` と `workspace start` では複数回指定できる。

AIはアプリが起動するため、`grill start`、`draft start`、`workspace start`、`workspace open`、`chat new`、`chat focus`、`chat close` は、アプリが起動していなければエラーになる。

`task section` と `task note` があるのは、AIがStatusやPlanだけを更新するときに、本文全体を書き戻さずに済ませるためである。全体を書き戻すと、その間にオーナーが書いたNoteを消すおそれがある。
