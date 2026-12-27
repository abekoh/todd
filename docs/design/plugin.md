# プラグイン設計

プラグインは、マニフェストと実行ファイルからなる外部プロセスである([ADR 0003](../adr/0003-plugins-as-external-processes.md))。

## 配置

同梱のプラグインはアプリの中に、追加したプラグインは `~/Library/Application Support/TODD-plugins/<id>/` に置く。フォルダの名前は `id` と同じにする。同期フォルダと `~/Library/Application Support/TODD` には置かない。前者は別の端末やサービスから、後者はチャットのCodexから書き込めるため、実行ファイルを差し替えられるおそれがある。設定は `config.yaml` で共有する。

有効かどうかはMacごとに、`~/Library/Application Support/TODD-settings/plugins.json` に記録する。`config.yaml` は、チャットのAIや別の端末からも書き換えられるためである。記録には有効にしたときの設定も含め、`config.yaml` の設定がそれと変わったら取得を止め、オーナーに確認する。検索条件を書き換えて、取得する範囲を広げられるのを防ぐ。

有効にできるのは、タイムラインの画面と、オーナーがターミナルで直接実行した `todd plugin enable` だけである。どちらも設定を見せてから確認し、見せた設定だけを承認する。改行や見えない文字は `\u{202E}` のような形で見せる。チャットからの `todd plugin enable` は断る。チャットから `todd plugin set` で変えた設定も、オーナーが認めるまで使わない。

プラグインは、オーナーが有効にするまで動かさない。取得した内容がこのMacに保存され、チャットのAIからも読めるようになるためである。チャットのAIが `todd plugin enable` や `todd plugin set` を実行するときは、オーナーに確認する。

## マニフェスト

`plugin.yaml` に書く。

```yaml
id: gmail
name: Gmail
version: 0.1.0
protocolVersion: 1
icon: envelope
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

- `icon` はSF Symbolsの名前で、タイムラインのタブと項目に使う。
- `settings` から設定画面を作る。型は `string`、`number`、`boolean`、`choice` とする。
- `executable` には、プラグインのフォルダの中にある実行ファイルだけを指定できる。
- `requires` のコマンドが見つからなければ、実行せずに失敗とする。
- `fetchInterval` の単位は秒で、最短は60秒とする。
- `links` は、参考リンクに対する「Open Gmail」のような表示名を決める。

## 通信

TODDは実行のたびにプロセスを起動し、標準入力にJSONを1つ書いて閉じる。プラグインは標準出力にJSONを1つ書いて終了する。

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

## Obsidianプラグイン(v0.2)

指定したvaultのファイルの更新を調べ、更新されたノートをタイムラインに流す。
