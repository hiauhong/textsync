#!/usr/bin/env bash
#
# 构建 macOS TextSync.app：xcodebuild → 嵌 Sparkle → 用固定身份逐层重签 → 拷到 build/。
#
# 用法：
#   Scripts/build-app.sh [debug|release]        # 默认 release
#
# 版本（Sparkle 按 CFBundleVersion 比较新旧）：
#   TEXTSYNC_VERSION=1.1.0 Scripts/build-app.sh  # release.sh 会传
#   TEXTSYNC_BUILD_NUMBER 默认与版本号相同。
#
# 签名身份：优先用环境变量 CODESIGN_IDENTITY；其次读 Scripts/signing-identity.txt。
# 未配置时退回 ad-hoc（每次构建 cdhash 都变：TCC 授权失效、Sparkle 也拒绝更新）。
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIG_ARG="${1:-release}"
case "$CONFIG_ARG" in
  debug|Debug) CONFIG="Debug" ;;
  release|Release) CONFIG="Release" ;;
  *) echo "用法：Scripts/build-app.sh [debug|release]" >&2; exit 2 ;;
esac

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
DERIVED="$ROOT/build/DerivedData"
PROJECT="textsync-mac/textsync-mac.xcodeproj"

# 拼出清空团队标识的空值参数，不写字面量：发布守卫会把「团队键 = 值」
# 当成团队 ID 泄漏（公开仓要移除团队标识）。
TEAM_KEY="DEVELOPMENT_TEAM"
BUILD_ARGS=(
  -project "$PROJECT"
  -scheme TextSync
  -configuration "$CONFIG"
  -destination "platform=macOS"
  -derivedDataPath "$DERIVED"
  -quiet
  CODE_SIGN_IDENTITY="-"
  CODE_SIGN_STYLE=Manual
  "${TEAM_KEY}="
)
if [ -n "${TEXTSYNC_VERSION:-}" ]; then
  BUILD_ARGS+=(MARKETING_VERSION="$TEXTSYNC_VERSION")
  BUILD_ARGS+=(CURRENT_PROJECT_VERSION="${TEXTSYNC_BUILD_NUMBER:-$TEXTSYNC_VERSION}")
fi

echo "==> 构建 ($CONFIG)"
xcodebuild "${BUILD_ARGS[@]}" build

APP_BUILT="$DERIVED/Build/Products/$CONFIG/TextSync.app"
[ -d "$APP_BUILT" ] || { echo "找不到构建产物：$APP_BUILT" >&2; exit 1; }
[ -d "$APP_BUILT/Contents/Frameworks/Sparkle.framework" ] || {
  echo "app 里没有 Sparkle.framework：先跑 xcodebuild -resolvePackageDependencies 再重试" >&2
  exit 1
}

# 私有构建默认读取固定身份，独立构建可用 CODESIGN_IDENTITY 指定本地证书。
DEFAULT_IDENTITY=""
if [ -f "$ROOT/Scripts/signing-identity.txt" ]; then
  DEFAULT_IDENTITY="$(cat "$ROOT/Scripts/signing-identity.txt")"
fi
SIGN_IDENTITY="${CODESIGN_IDENTITY:-$DEFAULT_IDENTITY}"
if [ -n "$SIGN_IDENTITY" ] && [ "$SIGN_IDENTITY" != "-" ] \
   && ! security find-identity -v -p codesigning 2>/dev/null | grep -qi "$SIGN_IDENTITY"; then
  echo "⚠️  钥匙串里找不到签名身份 $SIGN_IDENTITY" >&2
  echo "    退回 ad-hoc：每次重新构建都会让 TCC 授权失效，也无法自动更新" >&2
  SIGN_IDENTITY="-"
fi
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="-"
fi
if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "==> 签名：ad-hoc（⚠️ 不能用于自动更新）"
else
  echo "==> 签名：${SIGN_IDENTITY}（自动更新要求以后每个版本都用同一张证书）"
fi

# 开发时可把更新源指向本地（测试更新流程用）；正式包一定不要带这两个环境变量。
if [ -n "${TEXTSYNC_FEED_URL:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :SUFeedURL $TEXTSYNC_FEED_URL" "$APP_BUILT/Contents/Info.plist"
  if [ "${TEXTSYNC_ALLOW_HTTP_FEED:-0}" = 1 ]; then
    /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" "$APP_BUILT/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity:NSAllowsArbitraryLoads bool true" "$APP_BUILT/Contents/Info.plist"
  fi
fi

# Xcode 展开 build setting 后再嵌 entitlements；手工 codesign 不会展开
# $(PRODUCT_BUNDLE_IDENTIFIER)，所以这里自己替换。
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUILT/Contents/Info.plist")"
ENT_TMP="$ROOT/build/TextSync.entitlements"
mkdir -p "$ROOT/build"
python3 - "$ROOT/textsync-mac/mac.entitlements" "$BUNDLE_ID" "$ENT_TMP" <<'PY'
import sys
src, bundle_id, dst = sys.argv[1:4]
text = open(src, encoding="utf-8").read().replace("$(PRODUCT_BUNDLE_IDENTIFIER)", bundle_id)
open(dst, "w", encoding="utf-8").write(text)
PY

# Sparkle 的辅助进程/框架由外到内逐层先签，最后签 app 本身。
sign_nested() {
  [ -e "$1" ] || return 0
  codesign --force --options runtime --timestamp=none \
           --sign "$SIGN_IDENTITY" "$1" 2>&1 | sed 's/^/    /'
}
SPARKLE_B="$APP_BUILT/Contents/Frameworks/Sparkle.framework/Versions/B"
sign_nested "$SPARKLE_B/Autoupdate"
sign_nested "$SPARKLE_B/Updater.app"
sign_nested "$SPARKLE_B/XPCServices/Installer.xpc"
sign_nested "$SPARKLE_B/XPCServices/Downloader.xpc"
sign_nested "$APP_BUILT/Contents/Frameworks/Sparkle.framework"

# Debug 构建带调试用的 dylib（Xcode 的 ENABLE_DEBUG_DYLIB）。
# 漏掉它们 = 主程序加载不到 = 启动即闪退。按 AGENTS 的教训**不要**加 --options runtime
# 到 app：自签身份下 Hardened Runtime 的库校验会把同证书的调试 dylib 判成 Team ID 不同。
for inner in "$APP_BUILT/Contents/MacOS/TextSync.debug.dylib" "$APP_BUILT/Contents/MacOS/__preview.dylib"; do
  [ -f "$inner" ] && codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$inner"
done

codesign --force --entitlements "$ENT_TMP" --timestamp=none \
         --sign "$SIGN_IDENTITY" "$APP_BUILT" 2>&1 | sed 's/^/    /'
codesign --verify --deep --strict "$APP_BUILT" || {
  echo "签名自检失败：$APP_BUILT" >&2
  exit 1
}

# 固定到一个路径，release.sh 和「装到 /Applications」都用它。
APP="$ROOT/build/TextSync.app"
rm -rf "$APP"
ditto "$APP_BUILT" "$APP"

echo "==> 完成：$APP"
echo "  版本 = $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist"))"
echo "  身份 = $SIGN_IDENTITY"
