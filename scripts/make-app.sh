#!/usr/bin/env bash
# Build FinderDuo.app — a double-clickable, ad-hoc-signed macOS bundle.
# Usage: scripts/make-app.sh   (output: dist/FinderDuo.app)
set -euo pipefail
cd "$(dirname "$0")/.."

APP=dist/FinderDuo.app

echo "==> swift build -c release"
swift build -c release --product FinderDuo

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/FinderDuo "$APP/Contents/MacOS/FinderDuo"
cp icon/Ferry.icns "$APP/Contents/Resources/FinderDuo.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>FinderDuo</string>
  <key>CFBundleDisplayName</key><string>FinderDuo</string>
  <key>CFBundleIdentifier</key><string>com.qiangxu.finderduo</string>
  <key>CFBundleExecutable</key><string>FinderDuo</string>
  <key>CFBundleIconFile</key><string>FinderDuo</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
  <key>NSAppleEventsUsageDescription</key><string>FinderDuo 读取 Finder 最前窗口的目录，同步到最近访问。</string>
  <!-- Appear in Finder's "打开方式" for folders as an alternate (not default) handler. -->
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Folder</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.folder</string></array>
    </dict>
  </array>
  <!-- Right-click a folder → Services → "用 FinderDuo 打开". -->
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>用 FinderDuo 打开</string></dict>
      <key>NSMessage</key><string>openWithFinderDuo</string>
      <key>NSPortName</key><string>FinderDuo</string>
      <key>NSSendFileTypes</key><array><string>public.folder</string></array>
    </dict>
  </array>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>com.finderduo.pane-items</string>
      <key>UTTypeDescription</key><string>FinderDuo pane items</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> ad-hoc codesign"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"

echo "==> done: $APP"
echo "    Install: drag dist/FinderDuo.app into /Applications (or ~/Applications)."
