#!/bin/sh
# TODD.appをビルドし、/Applications に入れて開く。更新にも同じコマンドを使う。
# AIはherdr coreの端末で動くので、アプリを入れ替えても止まらない。
set -eu
cd "$(dirname "$0")/.."

target=/Applications/TODD.app
staged=/Applications/.TODD.app.new
previous=/Applications/.TODD.app.old

running() { pgrep -x ToddApp >/dev/null; }

scripts/build-app.sh release

# 先に隣へ写しておき、入れ替えは名前の変更だけで済ませる。途中で失敗しても、前のアプリが残る。
rm -rf "$staged" "$previous"
ditto .build/TODD.app "$staged"
codesign --verify --deep "$staged"

if running; then
    # 編集中の内容を保存できるように、強制終了ではなく、終了を頼む。
    osascript -e 'tell application id "dev.todd.TODD" to quit' >/dev/null
    count=0
    while running; do
        count=$((count + 1))
        if [ "$count" -gt 75 ]; then
            rm -rf "$staged"
            echo "TODDが終了しません。手動で終了してから、もう一度実行してください" >&2
            exit 1
        fi
        sleep 0.2
    done
fi

if [ -e "$target" ]; then mv "$target" "$previous"; fi
if ! mv "$staged" "$target"; then
    if [ -e "$previous" ]; then mv "$previous" "$target"; fi
    exit 1
fi
rm -rf "$previous"
env -u NO_COLOR open "$target"
echo "$target"
