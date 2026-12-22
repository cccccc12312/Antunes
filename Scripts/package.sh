#!/bin/bash
# 发行产物：build/latest/Antunes-<version>.apk / .ipa
# 用法：Scripts/package.sh [android|ios|all|clean]（默认 all）；iOS 需 KUMONE_TEAM_ID
# 旧产物按 build/history/ 归档，文件名不再带 -android / -ios-unsigned 后缀。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="$ROOT/src"
LATEST="$ROOT/build/latest"
HISTORY="$ROOT/build/history"
[ -f /Users/y/toolchains/env.sh ] && . /Users/y/toolchains/env.sh

if [ "${1:-all}" = clean ]; then
  mkdir -p "$ROOT/.cache"
  # 保留 README.md：它是「这里放什么、可以整目录删」的说明，本身也是零成本文件。
  find "$ROOT/.cache" -mindepth 1 -maxdepth 1 ! -name README.md -exec rm -rf {} +
  exit 0
fi

VERSION="$(grep -o "versionName '[^']*'" "$SRC/android/app/build.gradle" | head -1 | sed "s/.*'\(.*\)'/\1/")"
[ -n "$VERSION" ] || { echo "读不到 versionName" >&2; exit 1; }

mkdir -p "$LATEST" "$HISTORY"
archive_old() { # 只归档本次平台，历史同名包永不覆盖。
  local extension="$1" archive="" f
  for f in "$LATEST"/Antunes-*."$extension"; do
    [ -f "$f" ] || continue
    if [ -z "$archive" ]; then
      archive="$(mktemp -d "$HISTORY/$(date +%Y%m%d-%H%M%S)-XXXXXX")"
    fi
    mv "$f" "$archive/"
  done
}

build_android() {
  ( cd "$SRC/android" && /Users/y/toolchains/bin/gradle assembleRelease -q )
  local apk="$SRC/android/app/build/outputs/apk/release/app-release.apk"
  [ -f "$apk" ] || { echo "release apk 不存在" >&2; exit 1; }
  archive_old apk
  cp "$apk" "$LATEST/Antunes-$VERSION.apk"
  echo "APK: $LATEST/Antunes-$VERSION.apk"
}

ios_version() {
  sed -n 's/^MARKETING_VERSION = //p' "$SRC/ios/Config/Shared.xcconfig" | tr -d '[:space:]'
}

# One sideload artifact. The Xcode build and any Apple-issued profile stay intact.
# Only the disposable Payload copy may be re-signed for distribution to signing tools.
prepare_carplay_payload() {
  local app="$1" stage="$2" key="com.apple.developer.carplay-audio"
  local ent="$stage/entitlements.plist" role="CPTemplateApplicationSceneSessionRoleApplication"
  local plist="$app/Info.plist" buddy=/usr/libexec/PlistBuddy
  [ "$("$buddy" -c "Print :UISupportsCarPlay" "$plist")" = true ] || return 1
  local delegate
  delegate=$("$buddy" -c "Print :UIApplicationSceneManifest:UISceneConfigurations:$role:0:UISceneDelegateClassName" "$plist")
  case "$delegate" in
    *'$('*|.CarPlaySceneDelegate) echo "CarPlay 场景模块名未展开" >&2; return 1 ;;
    *.CarPlaySceneDelegate) ;;
    *) echo "CarPlay 场景配置缺失" >&2; return 1 ;;
  esac
  /usr/bin/codesign -d --entitlements :- "$app" > "$ent" 2>/dev/null
  /usr/bin/plutil -lint -s "$ent"
  if [ "$("$buddy" -c "Print :$key" "$ent" 2>/dev/null || true)" != true ]; then
    # Do not present a new entitlement as authorized by an unrelated profile.
    # This ad-hoc artifact needs an installer that signs it for the target device.
    "$buddy" -c "Delete :$key" "$ent" 2>/dev/null || true
    "$buddy" -c "Add :$key bool true" "$ent"
    "$buddy" -c 'Delete :get-task-allow' "$ent" 2>/dev/null || true
    rm -f "$app/embedded.mobileprovision"
    /usr/bin/codesign --force --sign - --generate-entitlement-der --entitlements "$ent" "$app"
    echo "单一侧载 IPA，普通证书安装时需按描述文件重签。"
  fi
  /usr/bin/codesign --verify --strict "$app"
  /usr/bin/codesign -d --entitlements :- "$app" > "$ent" 2>/dev/null
  [ "$("$buddy" -c "Print :$key" "$ent")" = true ] || { echo "CarPlay 音频权限未写入侧载包" >&2; return 1; }
}

build_ios() {
  : "${KUMONE_TEAM_ID:?请设置 KUMONE_TEAM_ID，以本机开发签名构建 iOS 应用}"
  local version; version="$(ios_version)"
  [ -n "$version" ] || { echo "读不到 iOS MARKETING_VERSION" >&2; exit 1; }
  # 构建号直接取 Shared.xcconfig，改多少打多少；不再有按版本锁定的文件。
  local build; build="$(sed -n 's/^CURRENT_PROJECT_VERSION = //p' "$SRC/ios/Config/Shared.xcconfig" | tr -d '[:space:]')"
  [ -n "$build" ] || { echo "读不到 iOS CURRENT_PROJECT_VERSION" >&2; exit 1; }
  echo "iOS $version (build $build)"
  mkdir -p "$ROOT/.cache"
  local stage; stage="$(mktemp -d "$ROOT/.cache/package-ios-XXXXXX")"
  "$SRC/Scripts/configure-ios.sh" --scene-output "$stage/Info-CarPlay.plist"
  local dd="$SRC/ios/DerivedData"
  ( cd "$SRC" && /Users/y/toolchains/bin/xcodebuild -project ios/Antunes.xcodeproj -scheme Antunes -configuration Release \
      -sdk iphoneos -destination 'generic/platform=iOS' \
      CURRENT_PROJECT_VERSION="$build" KUMONE_INFOPLIST_FILE="$stage/Info-CarPlay.plist" \
      ANTUNES_SIDELOAD_FLAGS=ANTUNES_SIDELOAD \
      DEVELOPMENT_TEAM="$KUMONE_TEAM_ID" CODE_SIGN_STYLE=Automatic -allowProvisioningUpdates \
      -derivedDataPath "$dd" -quiet build )
  local app="$dd/Build/Products/Release-iphoneos/Antunes.app"
  [ -d "$app" ] || { echo "iOS .app 不存在" >&2; exit 1; }
  mkdir -p "$stage/Payload"
  cp -R "$app" "$stage/Payload/"
  prepare_carplay_payload "$stage/Payload/Antunes.app" "$stage"
  local ipa="$stage/Antunes-$version.ipa"
  ( cd "$stage" && zip -qry "$ipa" Payload )
  archive_old ipa
  mv "$ipa" "$LATEST/Antunes-$version.ipa"
  rm -rf "$stage"
  echo "IPA: $LATEST/Antunes-$version.ipa"
}

# 发布快照：把本版安装包同步进 git 仓库的 dist/（分支里带上安装包，见 ~/.dsh/AGENTS.md）
sync_dist() {
  local version; version="$(ios_version)"
  mkdir -p "$SRC/dist"
  local f
  for f in "$LATEST"/Antunes-"$version".apk "$LATEST"/Antunes-"$version".ipa; do
    [ -f "$f" ] && cp -f "$f" "$SRC/dist/" && echo "DIST: $SRC/dist/$(basename "$f")"
  done
  [ -d "$SRC/dist" ] && echo "提示：dist/ 里的安装包需要随源码一起提交到同版本名分支（脚本不自动提交）。"
}

case "${1:-all}" in
  android) build_android; sync_dist ;;
  ios) build_ios; sync_dist ;;
  all) build_android; build_ios; sync_dist ;;
  *) echo "用法：$0 [android|ios|all]" >&2; exit 1 ;;
esac
