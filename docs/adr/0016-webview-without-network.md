# Noteの表示にWebViewを使い、外部への通信をすべて止める

NoteとDaily Noteに、図や操作できる画面も見られる表示を加える。MermaidもHTMLのNoteもブラウザーの描画エンジンを必要とするので、macOSに含まれる `WKWebView` を使う。

NoteはAIが書き、同期を通してほかのMacからも届く。HTMLのNoteでは、そのJavaScriptがNoteを開いただけで動く。外部と通信できると、書かれた内容を気付かれずに送れてしまうため、通信は例外なく止める。

## 止め方

1つの仕組みでは止まらない経路があるので、重ねて使う。どれかを用意できなければ、Noteを表示せずに理由を示す。

| 仕組み | 止めるもの |
|---|---|
| CSP | 画像、`fetch`、WebSocket、フォームなど、ページからの読み込みと送信 |
| `WKContentRuleList` | 自分のスキームとページの中のデータを除く、すべての読み込み |
| `WKNavigationDelegate` と `WKUIDelegate` | ページの移動、新しいウィンドウ、ダウンロード |
| 接続できないプロキシ | リンクを押したときの事前接続と、相手の名前の問い合わせ |
| WebRTCの無効化 | `RTCPeerConnection` による接続 |

事前接続は、試して初めて分かった。JavaScriptが `<a>` を押すと、WebKitは移動してよいかをアプリに尋ねる前に相手へ接続する。移動を断っても、ホスト名に載せた内容はDNSの問い合わせとして外に出る。データストアに接続できないプロキシを設定すると、問い合わせも含めてそこに向かう。プロキシを通らないのは、自分のMac宛ての接続だけである。

WebRTCを止める公開のAPIはないので、`WKPreferences` の非公開の設定を使う。

MarkdownとHTMLのページは、設定とスキームを分ける。添付の画像を読めるのはMarkdownのページだけで、HTMLのページには、ファイルやアプリの機能を呼び出す手段を渡さない。HTMLのページが保存したデータは、ほかのNoteから読めず、ページを閉じると消える。

## Considered Options

- **HTMLのJavaScriptを止める**: 通信の経路はほとんどなくなる。一方、操作できる画面を作れない。
- **Noteごとに通信を許可する**: CDNのライブラリや外部の画像を使える。一方、許可したあとにAIが書き換えた内容も、そのまま通信できる。
- **MarkdownをSwiftUIで描く**: Markdownの表示にはWebViewが要らなくなる。一方、MermaidとHTMLのためにWebViewは残り、表示の仕組みが2つになる。

## Consequences

- macOSの更新でWebRTCの設定がなくなると、Noteを表示できなくなる。編集は続けられる。
- macOSを上げたら `NoteWebViewTests` を実行する。手元のサーバーに、画像、`fetch`、WebRTCなどの手段で接続を試み、届かないことを確かめる。WebKitに新しい通信の手段が加わったら、このテストにも足す。
- HTMLのNoteでは、ライブラリや画像をNoteの中に含める必要がある。
