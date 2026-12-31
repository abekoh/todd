# 埋め込み端末にGhostty v1.4.0を使う

[ADR 0004](0004-swiftterm-for-embedded-terminal.md)を置き換える。

SwiftTermでClaude CodeやCodexを使うと、日本語の入力やスクロールがしづらく、画面も乱れることがあった。普段使うGhosttyと同じ描画とキー処理を使うため、macOS版Ghosttyの内部API `ghostty.h` を採用する。試作では、`hc attach` でClaude Codeを表示し、オーナーが日本語入力を確認した。

## 版とビルド

内部APIの互換性は保証されない。公式タグ `v1.4.0` とコミットを `scripts/build-ghostty.sh` で固定し、無改造のソースからApple Silicon用のGhosttyKitを作る。ビルドにはZigとXcodeのMetal Toolchainが要る。ビルド条件が同じworktreeでは成果物を共有する。

版を上げるときは、ヘッダーと[移植元のmacOS版](https://github.com/ghostty-org/ghostty/tree/v1.4.0/macos/Sources/Ghostty)の変更を調べる。Claude CodeとCodexで変換候補の位置、確定のEnter、Backspace、全角と罫線、サイズ変更、スクロールを確かめる。

## アプリと端末の責務

TODDはアプリ全体でGhosttyのランタイムを共有し、接続ごとにsurfaceを作る。キーイベントは先にAppKitの入力ソフトに渡す。変換を確定したときは確定文字だけを送り、確定に使ったEnterでAIに送信しない。

設定のうち、フォントやキー入力、スクロールなどはGhosttyから引き継ぐ。起動コマンドは端末プラグイン、配色はTODDが決める。端末からのクリップボード要求は拒否し、オーナーのコピーと貼り付けはAppKitで扱う。リンクはTODDが開ける種類かどうかを判定する。

## 検討した方法

- SwiftTermを修正して使い続ける場合、描画や入力の問題に個別に対応し続ける必要がある。
- 外部向けの `libghostty-vt` では、描画や日本語入力、マウスによる選択をTODD側で実装する必要がある。
