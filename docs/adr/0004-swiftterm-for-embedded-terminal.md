# 端末の表示にlibghosttyではなくSwiftTermを使う

[ADR 0011](0011-ghostty-for-embedded-terminal.md)でこの判断を置き換えた。

当初はlibghosttyを使う予定だった。しかし、描画と入力を含む `ghostty.h` は、macOS版Ghostty専用の内部APIであり外部利用向けではないと、ヘッダーに明記されている。外部向けの `libghostty-vt` は端末の解析と状態管理が中心で、描画、日本語入力、選択を自作する必要がある。SwiftTermはAppKitのビュー、日本語入力、ローカルプロセスの起動までを備えるため、これを採用した。

## Considered Options

- **`ghostty.h` を特定の版に固定して使う**: 描画と入力はそろうが、版を上げるたびにAPIの変更に追従する必要がある。
- **`libghostty-vt` と自作の描画**: 安定したAPIを使えるが、タスク管理と関係のない作業が大きく増える。
