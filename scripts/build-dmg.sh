#!/bin/sh
# 配布用の .build/TODD.dmg を作る。中身は、releaseビルドのTODD.appと、/Applications へのリンク。
# 版の渡し方は build-app.sh と同じ。
set -eu
cd "$(dirname "$0")/.."

dmg=.build/TODD.dmg

scripts/build-app.sh release

staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
ditto .build/TODD.app "$staging/TODD.app"
codesign --verify --deep "$staging/TODD.app"
ln -s /Applications "$staging/Applications"
hdiutil create -volname TODD -srcfolder "$staging" -format UDZO -ov "$dmg"
echo "$dmg"
