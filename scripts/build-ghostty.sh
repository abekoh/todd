#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

# tagとcommitは、Renovateが一緒に上げる(.github/renovate.json5)。
# そのPRでは、Ghosttyが求めるZigの版を調べ、zig_versionとmise.tomlを手で合わせる。
tag=v1.4.0
commit=83fb95624b0439ee660c2679b43b38c8b63769cd
zig_version=0.17.1
root="$HOME/Library/Caches/todd/ghostty"
dest=Vendor/Ghostty
mkdir -p "$root" Vendor

# 同じworktreeへのコピーも含めて直列化する。
if [ "${1:-}" != --locked ]; then
    exec lockf -k "$root/build.lock" scripts/build-ghostty.sh --locked
fi
[ "$(uname -m)" = arm64 ] || { echo 'GhosttyKit requires Apple Silicon' >&2; exit 1; }
set -- -Doptimize=fast -Demit-xcframework=true -Dxcframework-target=native \
    -Demit-macos-app=false -Demit-docs=false -Demit-themes=false
xcode=$(xcodebuild -version)
key=$(printf '%s\n' "$tag" "$commit" "$zig_version" "$xcode" "$@" | shasum -a 256 | cut -d' ' -f1)
cache="$root/$key"
if [ ! -d "$cache" ]; then
    [ "$(zig version)" = "$zig_version" ] || { echo "Zig $zig_version required" >&2; exit 1; }
    tmp=$(mktemp -d "$root/build.XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    git clone --depth 1 --branch "$tag" https://github.com/ghostty-org/ghostty.git "$tmp/src"
    [ "$(git -C "$tmp/src" rev-parse HEAD)" = "$commit" ] || { echo 'Unexpected Ghostty revision' >&2; exit 1; }
    (cd "$tmp/src" && zig build "$@")
    mkdir "$tmp/out"
    mv "$tmp/src/macos/GhosttyKit.xcframework" "$tmp/src/zig-out/share" "$tmp/out/"
    echo "$key" > "$tmp/out/.version"
    mv "$tmp/out" "$cache"
fi
if [ "$(cat "$dest/.version" 2>/dev/null || true)" != "$key" ] || [ ! -f "$dest/GhosttyKit.xcframework/Info.plist" ]; then
    stage=$(mktemp -d Vendor/.ghostty.XXXXXXXX)
    cp -R "$cache/." "$stage/"
    rm -rf "$dest"
    mv "$stage" "$dest"
fi
