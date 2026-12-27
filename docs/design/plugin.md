# プラグイン設計

プラグインは、マニフェストと実行ファイルからなる外部プロセスである([ADR 0003](../adr/0003-plugins-as-external-processes.md))。

## 配置

同梱のプラグインはアプリの中に、追加したプラグインは、このMacの専用のフォルダに置く(場所は4段階目で決める)。同期フォルダと `~/Library/Application Support/TODD` には置かない。前者は別の端末やサービスから、後者はチャットのCodexから書き込めるため、実行ファイルを差し替えられるおそれがある。設定は `config.yaml` で共有する。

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
links:
  - pattern: "https://mail.google.com/*"
    label: Gmail
```

- `icon` はSF Symbolsの名前で、タイムラインのタブと項目に使う。
- `settings` から設定画面を作る。型は `string`、`number`、`boolean`、`choice` とする。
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
  "cursor": "次回の取得位置"
}
```

- `cursor` の中身はプラグインが自由に決める。TODDは保存し、次の要求にそのまま渡す。
- 同じ `externalId` の項目は、新しい内容で更新する。
- 終了コードが0以外、JSONの形式が不正、または60秒を超えた場合は失敗とする。`cursor` は進めず、標準エラー出力をプラグインの設定画面に表示する。
- 失敗が続く間は、実行間隔を最大1時間まで延ばす。

## Gmailプラグイン

`gws gmail users messages` を呼び出し、検索条件に合うメールを5分ごとに取得する。既定の条件は受信トレイとする。初回は直近30日分を対象にする。

認証は `gws` が管理し、TODDは認証情報を扱わない。未認証なら、設定画面で `gws auth login` の実行を案内する。

## Obsidianプラグイン(v0.2)

指定したvaultのファイルの更新を調べ、更新されたノートをタイムラインに流す。
