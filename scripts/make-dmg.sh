#!/bin/zsh
# 建置 ad-hoc 簽章的 RemoteFinder.app 並打包成 DMG（ADR-12）
#
# 用法：scripts/make-dmg.sh
# 產出：build/RemoteFinder-<版本>.dmg（內含 RemoteFinder.app 與 /Applications 捷徑）
#
# 經 AirDrop／瀏覽器傳到使用機時會帶 quarantine 屬性，首次開啟需「系統設定 → 隱私權與安全性 → 強制開啟」，
# 或執行 xattr -dr com.apple.quarantine /Applications/RemoteFinder.app（見計畫 R10）。

set -euo pipefail

ROOT="${0:A:h:h}"
BUILD="$ROOT/build"
ARCHIVE="$BUILD/RemoteFinder.xcarchive"
STAGING="$BUILD/dmg-staging"

cd "$ROOT"

echo "→ 產生 Xcode 專案"
xcodegen generate --quiet

echo "→ 建置 Release archive"
rm -rf "$ARCHIVE"
xcodebuild archive \
  -project RemoteFinder.xcodeproj \
  -scheme RemoteFinder \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$ARCHIVE" \
  -derivedDataPath "$BUILD/DerivedData" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  -quiet

APP="$ARCHIVE/Products/Applications/RemoteFinder.app"
[[ -d "$APP" ]] || { echo "找不到 $APP" >&2; exit 1; }

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
BUILD_NUMBER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")
DMG="$BUILD/RemoteFinder-$VERSION.dmg"

echo "→ ad-hoc 簽章並驗證（$VERSION，build $BUILD_NUMBER）"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "→ 打包 DMG"
rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"
ditto "$APP" "$STAGING/RemoteFinder.app"
ln -s /Applications "$STAGING/Applications"
# 散布二進位檔時須一併附上授權條款
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.txt" "$STAGING/"
hdiutil create -volname "RemoteFinder $VERSION" -srcfolder "$STAGING" -fs APFS -format UDZO -ov "$DMG" -quiet
rm -rf "$STAGING"

echo "✓ $DMG"
