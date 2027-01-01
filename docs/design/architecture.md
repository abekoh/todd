# アーキテクチャ

## 全体構成

```text
TODD.app ──┐                    ┌─ Markdown / 設定(同期フォルダ)
           ├── ToddCore ────────┤
todd CLI ──┘                    └─ SQLite(各Mac)
   ▲
   │ 呼び出し
Claude Code / Codex
   └─ AIの端末(TODD.appが端末プラグインを通して起動、表示、状態の監視)

TODD.app ── プラグイン(外部プロセス)
```

GUIとCLIは、どちらもToddCoreを使って保存先を直接読み書きする。アプリが起動していなくてもCLIは動く([ADR 0002](../adr/0002-no-daemon-shared-core.md))。

次の処理はアプリの起動中だけ動く。

- プラグインの定期実行
- 待ち状態の自動判定
- 他のMacのデータの取り込み
- AIの起動と、タブを自動で閉じる処理。起動したAIは、アプリを終了しても動き続ける

## モジュール

Swift Packageとして構成する。

| モジュール | 役割 |
|---|---|
| ToddCore | タスクの操作、ファイル形式、索引、同期、タイムライン、プラグインの検出と実行、Gitとghqの呼び出し、作業場の管理、リポジトリの索引。UIに依存しない |
| ToddCLI | `todd` コマンド |
| ToddUI | SwiftUIとAppKitによるGUIの部品。テストから使えるように、アプリ本体と分ける |
| ToddApp | アプリの起動と終了。`scripts/build-app.sh` が `TODD.app` にまとめ、`todd` コマンドとスキルも同梱する |
| GmailPlugin | 同梱するGmailプラグイン。外部プロセスとして動くため、ToddCoreに依存しない |
| GitHubPlugin | 同梱するGitHubプラグイン。外部プロセスとして動くため、ToddCoreに依存しない |
| HcPlugin | 同梱する端末プラグイン。`hc` とHerdr.appに固有の処理は、すべてここに置く。ToddCoreには依存しない |

外部ライブラリは次を使う。

| ライブラリ | 用途 |
|---|---|
| GhosttyKit v1.4.0 | 端末の表示と入力([ADR 0011](../adr/0011-ghostty-for-embedded-terminal.md)) |
| GRDB | SQLite |
| Yams | YAML |
| swift-argument-parser | CLIの引数 |
| markdown-it、highlight.js、Mermaid | Noteの表示。Markdownの変換、コードの色付け、図の描画を受け持つJavaScript |

JavaScriptのライブラリは、版を固定して `Resources/note-view/vendor` に置き、アプリに同梱する。版は `scripts/update-note-libraries.sh` で上げる。

## GUIの部品

ウィンドウ、ツールバー、設定はSwiftUIで作る。次の部品はAppKitかWebKitを使う。

| 部品 | 実装 | 理由 |
|---|---|---|
| タスクツリー | `NSOutlineView` | 階層をまたぐ並べ替えと、外部からのドロップを細かく制御する |
| タイムラインの一覧 | `NSTableView` | ツリー、編集欄、端末へのドラッグで、落とす先ごとに渡す内容を分ける |
| Markdown編集 | `NSTextView` | 日本語入力を保ったまま装飾する。NoteとDaily NoteはTextKit 2、内容に合わせて高さが変わる固定項目の欄はTextKit 1を使う |
| Noteの表示 | `WKWebView` を持つ `NoteDisplayView` | 図と、HTMLのNoteを表示する。Markdownは同梱のページで変換し、HTMLとは設定とスキームを分ける([ADR 0016](../adr/0016-webview-without-network.md)) |
| Noteのウィンドウ | `NSWindow` | 開いているNoteを追いかけ、同じNoteを2つ開かない。編集欄は1度に1つの文書しか扱わないので、内容はファイルから自分で読む |
| 端末 | Ghosttyのsurfaceを持つ `ChatTerminalView` | 端末プラグインが返した表示用のコマンドを子プロセスとして動かし、AIの端末を表示する |

## 変更の伝わり方

CLIや外部エディタがファイルを変えると、GUIはFSEventsで検知し、変わったファイルだけを索引に反映して表示を更新する。

CLIがSQLiteだけを変えた場合、ファイルの監視では検知できない。そのため、CLIは書き込み後にDarwin Notificationを送る。通知には内容を含めず、受け取ったGUIがDBを読み直す。

選択中のタスクはGUIがローカルの状態ファイルに記録し、`todd current` がそれを読む。

## 書き込みの競合

- ファイルは、同期フォルダの外の一時ファイルに書いてから置き換える。読み手が書きかけの内容を見ることはない。
- 同じMacのGUIとCLIは、共通のロックを取ってから「読み込み、変更、書き込み」を行う。親子の完了や並べ替えは複数のタスクにまたがるため、ロックはタスクごとに分けず、保存先全体で1つとする。ロックファイルは同期フォルダの外に置く。
- CLIのメタ情報の変更は、最新のファイルを読み直して該当項目だけを書き換える。GUIで本文を編集している間にAIがグループを変えても、両方の変更が残る。
- GUIは編集が止まってから0.8秒後に、変えた欄だけを保存する。タスクの切り替え時と終了時にも保存する。frontmatterは、欄を離れたときか⌘Sを押したときに保存する。
- GUIで本文を編集している間に、AIが同じタスクの本文を変えることがある。GUIは保存時に、最新のファイルを読み直し、オーナーが変えた項目とNoteだけを書き換える。frontmatterは、オーナーが変えたキーだけを書き換える。同じ項目を両方が変えた場合は、後から保存した内容を採用し、確認は出さない。
- GUIが本文を保存できなかった場合は、編集内容を同期フォルダの外の `recovered/` に書き出し、その場所を知らせる。
- GUIに未保存の編集がなければ、外部の変更をすぐに読み込む。

## 外部コマンドの場所

Finderから起動したアプリには、シェルのPATHが渡らない。`hc`、`claude`、`codex`、`git`、`ghq`、`gws`、`gh` は、起動時にログインシェルから取得したPATHで探す。チャットのAIにも、このPATHを含む環境変数を渡す。シェルが10秒以内に答えなければ、アプリ自身の環境変数を使う。見つからないコマンドは設定画面に表示し、そのコマンドを使う機能だけを無効にする。
