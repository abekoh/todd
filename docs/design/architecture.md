# アーキテクチャ

## 全体構成

```text
TODD.app ──┐                    ┌─ Markdown / 設定(同期フォルダ)
           ├── ToddCore ────────┤
todd CLI ──┘                    └─ SQLite(各Mac)
   ▲
   │ 呼び出し
Claude Code / Codex
   ├─ チャット: TODD.appの子プロセス
   └─ 作業場:   herdrの端末(TODD.appが状態を監視)

TODD.app ── プラグイン(外部プロセス)
```

GUIとCLIは、どちらもToddCoreを使って保存先を直接読み書きする。アプリが起動していなくてもCLIは動く([ADR 0002](../adr/0002-no-daemon-shared-core.md))。

次の処理はアプリの起動中だけ動く。

- プラグインの定期実行
- 待ち状態の自動判定
- 他のMacのデータの取り込み
- チャットのAIと、タブを自動で閉じる処理

## モジュール

Swift Packageとして構成する。

| モジュール | 役割 |
|---|---|
| ToddCore | タスクの操作、ファイル形式、索引、同期。UIに依存しない |
| ToddHerdr | herdrのCLIとソケットAPIの呼び出し |
| ToddPluginHost | プラグインの検出と実行 |
| ToddCLI | `todd` コマンド |
| ToddApp | SwiftUIとAppKitによるGUI |
| GmailPlugin | 同梱するGmailプラグイン |

外部ライブラリは次を使う。

| ライブラリ | 用途 |
|---|---|
| SwiftTerm | 端末の表示と入力([ADR 0004](../adr/0004-swiftterm-for-embedded-terminal.md)) |
| GRDB | SQLite |
| Yams | YAML |
| swift-argument-parser | CLIの引数 |

## GUIの部品

ウィンドウ、ツールバー、設定、タイムラインはSwiftUIで作る。次の3つはAppKitを使う。

| 部品 | 実装 | 理由 |
|---|---|---|
| タスクツリー | `NSOutlineView` | 階層をまたぐ並べ替えと、外部からのドロップを細かく制御する |
| Markdown編集 | `NSTextView`(TextKit 2) | 日本語入力を保ったまま、装飾と固定項目の開閉を実現する |
| 端末 | SwiftTermの `LocalProcessTerminalView` | Claude CodeやCodexを子プロセスとして動かす |

## 変更の伝わり方

CLIや外部エディタがファイルを変えると、GUIはFSEventsで検知し、変わったファイルだけを索引に反映して表示を更新する。

CLIがSQLiteだけを変えた場合、ファイルの監視では検知できない。そのため、CLIは書き込み後にDarwin Notificationを送る。通知には内容を含めず、受け取ったGUIがDBを読み直す。

選択中のタスクはGUIがローカルの状態ファイルに記録し、`todd current` がそれを読む。

## 書き込みの競合

- ファイルは、同期フォルダの外の一時ファイルに書いてから置き換える。読み手が書きかけの内容を見ることはない。
- 同じMacのGUIとCLIは、共通のロックを取ってから「読み込み、変更、書き込み」を行う。親子の完了や並べ替えは複数のタスクにまたがるため、ロックはタスクごとに分けず、保存先全体で1つとする。ロックファイルは同期フォルダの外に置く。
- CLIのメタ情報の変更は、最新のファイルを読み直して該当項目だけを書き換える。GUIで本文を編集している間にAIがグループを変えても、両方の変更が残る。
- 同じ本文を同時に編集した場合は、後から保存した内容を採用し、確認は出さない。
- GUIに未保存の編集がなければ、外部の変更をすぐに読み込む。

## 外部コマンドの場所

Finderから起動したアプリには、シェルのPATHが渡らない。`herdr`、`claude`、`codex`、`gws` は、起動時にログインシェルから取得したPATHで探す。チャットのAIにも、このPATHを含む環境変数を渡す。見つからないコマンドは設定画面に表示し、そのコマンドを使う機能だけを無効にする。
