# AIの端末はすべてherdr coreに置く

> `hc` の呼び出しは、[ADR 0008](0008-terminal-tools-as-plugins.md) でプラグインに移した。作業の端末は、[ADR 0010](0010-hand-work-to-herdr-app.md) でTODDに表示しないことにした。

[ADR 0006](0006-chat-in-app-workspaces-in-herdr.md) では、チャットをアプリの子プロセスとして動かし、作業場だけをherdrに置くと決めた。これを改め、チャットも作業も、herdr core(`hc`)の端末で動かす。TODDは `hc attach` で画面につなぐだけにする。

herdrで作業場を実装してみると、作業を見るたびに別のアプリへ移る必要があり、AIの起動方法と状態の調べ方もチャットと作業で二重になった。`hc` なら、1つの仕組みで両方を動かし、同じ画面で見られる。

## Considered Options

- **チャットはアプリの子プロセス、作業はherdr**(以前の決定): チャットに `hc` は要らないが、仕組みが2つになり、TODDを終了するとチャットが止まる。
- **すべてherdrに置く**: worktreeの作成も任せられる。一方、端末の一部だけをほかのアプリに表示できず、チャットをTODDの中に置けない。

## Consequences

- TODDを終了してもAIは動き続ける。
- チャットを使うだけでも `hc` が必要になる。
- worktreeの作成と片付けは、TODDがGitを呼んで行う。
- ほかのターミナルからは `hc attach` で、Herdr.appからはそのまま、同じ端末を開ける。
