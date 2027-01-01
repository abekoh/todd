#!/bin/sh
# TODD.appを .build/TODD.app に作る。引数に debug を渡すとデバッグビルドになる。
# 版は TODD_VERSION と TODD_BUILD で渡す。省略すると、今日の日付(日本時間)と 0 になる。
set -eu
cd "$(dirname "$0")/.."

configuration=${1:-release}
version=${TODD_VERSION:-$(TZ=Asia/Tokyo date +%Y.%-m.%-d)}
build=${TODD_BUILD:-0}
app=.build/TODD.app

# SwiftUIのマクロはXcodeに含まれるため、選択中の開発環境に関係なくXcodeを使う。
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

scripts/build-ghostty.sh
swift build -c "$configuration" --product ToddApp
swift build -c "$configuration" --product todd
for plugin in gmail github hc; do swift build -c "$configuration" --product "$plugin-plugin"; done
binaries=$(swift build -c "$configuration" --show-bin-path)

mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers"
cp -f "$binaries/ToddApp" "$app/Contents/MacOS/ToddApp"
cp -f "$binaries/todd" "$app/Contents/Helpers/todd"
mkdir -p "$app/Contents/Resources"
cp -f Resources/TODD.icns "$app/Contents/Resources/TODD.icns"
cp -R Vendor/Ghostty/share/terminfo Vendor/Ghostty/share/ghostty "$app/Contents/Resources/"
cp Resources/Ghostty-LICENSE "$app/Contents/Resources/"
# 名前を変えたスキルなどが残らないように、写し直す。
rm -rf "$app/Contents/Resources/skills"
cp -R Resources/skills "$app/Contents/Resources/skills"
rm -rf "$app/Contents/Resources/herdr"
cp -R Resources/herdr "$app/Contents/Resources/herdr"
rm -rf "$app/Contents/Resources/note-view"
cp -R Resources/note-view "$app/Contents/Resources/note-view"
rm -rf "$app/Contents/Resources/plugins"
mkdir -p "$app/Contents/Resources/plugins"
for plugin in gmail github hc; do
    cp -R "Plugins/$plugin" "$app/Contents/Resources/plugins/$plugin"
    cp -f "$binaries/$plugin-plugin" "$app/Contents/Resources/plugins/$plugin/$plugin-plugin"
done
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>ja</string>
    <key>CFBundleExecutable</key><string>ToddApp</string>
    <key>CFBundleIconFile</key><string>TODD</string>
    <key>CFBundleIdentifier</key><string>dev.todd.TODD</string>
    <key>CFBundleName</key><string>TODD</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$build</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key><string>27.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>dev.todd.timeline-tab</string>
            <key>UTTypeConformsTo</key><array><string>public.data</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST
codesign --force --sign - "$app/Contents/Helpers/todd"
for plugin in gmail github hc; do codesign --force --sign - "$app/Contents/Resources/plugins/$plugin/$plugin-plugin"; done
codesign --force --sign - "$app"
echo "$app"
