#!/bin/bash
# コマンドが時間内に終わらなければ、子孫プロセスのスタックを出して失敗させる。
# 使い方: scripts/watchdog.sh <秒> <コマンド> [引数...]
set -u
set -m # コマンドを別のプロセスグループにして、まとめて止められるようにする。

limit=$1
shift

descendants() {
  local child
  for child in $(pgrep -P "$1"); do
    echo "$child"
    descendants "$child"
  done
}

"$@" &
pid=$!

while kill -0 "$pid" 2>/dev/null; do
  if ((SECONDS >= limit)); then
    echo "::error::${limit}秒以内に終わりませんでした: $*"
    for p in "$pid" $(descendants "$pid"); do
      echo "::group::sample $p $(ps -o command= -p "$p" | cut -c1-200)"
      sample "$p" 3 -file /dev/stdout || true
      echo "::endgroup::"
    done
    kill -KILL -- "-$pid"
    exit 1
  fi
  sleep 1
done
wait "$pid"
