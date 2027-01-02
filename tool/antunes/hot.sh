#!/bin/sh
# 模拟器热更新：把 web 资源推入设备 files/hot/，再刷新 WebView。不重装、不清数据。
#   ./hot.sh            推播放器、注音词典和页面资源
#   ./hot.sh app.js     只推一个
set -e
ADB="${ADB:-/Users/y/toolchains/bin/adb}"
PKG=com.antunes.app
HERE=$(cd "$(dirname "$0")" && pwd)
ASSETS="$HERE/../../android/app/src/main/assets"
READINGS="$HERE/../../Sources/Kumone/Resources/LyricReadings"
cd "$ASSETS"
FILES="${*:-chorus.mjs chorus.js pronunciation.mjs lyric-readings.js jyutping.js koroman.js kirimoji/*.js kirimoji/models/m.js kirimoji/LICENSE kirimoji/NOTICE.md jyutping-LICENSE.txt koroman-LICENSE.txt artwork-palette.mjs icons.mjs track-matching.mjs player-overlays.css i18n.js app.js app.css core.mjs index.html}"
"$ADB" shell run-as "$PKG" mkdir -p files/hot
for f in $FILES; do
  # 每个文件用独立的临时名，并逐字节校验：共用同一个 tmp 名时，
  # 上一次的残留会被 cp 进去（曾经把 app.css 当成 app.js 推上去，整页白屏）。
  src="$ASSETS/$f"
  if [ -f "$READINGS/$f" ]; then src="$READINGS/$f"; fi
  case "$f" in
    */*) "$ADB" shell run-as "$PKG" mkdir -p "files/hot/${f%/*}" ;;
  esac
  tmp="hot_upload_$$_${f##*/}"
  "$ADB" push "$src" "/data/local/tmp/$tmp" >/dev/null
  "$ADB" shell run-as "$PKG" cp "/data/local/tmp/$tmp" "files/hot/$f"
  "$ADB" shell rm -f "/data/local/tmp/$tmp"
  want=$(wc -c <"$src" | tr -d ' ')
  got=$("$ADB" shell run-as "$PKG" wc -c "files/hot/$f" | tr -d '\r' | awk '{print $1}')
  if [ "$want" != "$got" ]; then
    echo "push failed: $f ($got/$want bytes)" >&2
    exit 1
  fi
  echo "pushed $f ($got bytes)"
done
cd "$HERE" && /Users/y/toolchains/bin/node reload.mjs
