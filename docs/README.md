# TODD ドキュメント

TODDは、個人のタスクを人間とAIエージェントが同じ手段で管理する、macOS用のアプリである。

| 文書 | 内容 |
|---|---|
| [spec.md](spec.md) | 画面と機能の仕様 |
| [design/architecture.md](design/architecture.md) | プロセス構成、モジュール、GUIとCLIの連携 |
| [design/data.md](design/data.md) | ファイル形式、SQLite、Mac間の同期 |
| [design/cli.md](design/cli.md) | `todd` コマンド |
| [design/ai-and-herdr.md](design/ai-and-herdr.md) | AIの端末と切り替え、チャット、作業場、待ち状態の自動判定 |
| [plugin-guide.md](plugin-guide.md) | プラグインの作り方。`plugin.yaml`、通信形式、見本、確かめ方 |
| [design/plugin.md](design/plugin.md) | プラグインの配置、有効化、同梱のプラグイン |
| [roadmap.md](roadmap.md) | リリースの範囲、検証が必要な前提 |
| [adr/](adr/) | 後から変えにくい決定とその理由 |

用語の定義は [GLOSSARY.md](../GLOSSARY.md) にある。
