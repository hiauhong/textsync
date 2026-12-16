#!/usr/bin/env bash
#
# 发一个 TextSync 的 macOS 版本：构建 → 打包 → EdDSA 签名 → 生成 appcast → 镜像公开仓 → 发 GitHub Release。
#
# 用法：
#   CODESIGN_IDENTITY=<证书哈希> Scripts/release.sh 1.1.0
#   CODESIGN_IDENTITY=<证书哈希> Scripts/release.sh 1.1.0 --notes-file docs/releases/1.1.0.md
#   Scripts/release.sh 1.1.0 --local-feed http://127.0.0.1:8765/   # 只打包供本地更新测试
#   Scripts/release.sh 1.1.0 --dry-run                              # 构建+打包+appcast，不发布
#
# 不显式给 CODESIGN_IDENTITY 时读取 Scripts/signing-identity.txt（私仓里那份）。
# 自动更新要求新旧版本用同一张证书：ad-hoc 的 cdhash 每次构建都变，Sparkle 会拒绝更新。
#
# 发布前置条件（正式发布时）：
#   - 工作区干净、在 main 上；gh 已登录且有 hiauhong/textsync 权限
#   - 已用 xcodebuild -resolvePackageDependencies 拉过 Sparkle
#   - 公开仓的 latest release 会带 appcast.xml；App 的 SUFeedURL 指向
#     https://github.com/hiauhong/textsync/releases/latest/download/appcast.xml
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
REPO="hiauhong/textsync"
VERSION=""
NOTES_FILE=""
DRY_RUN=0
LOCAL_FEED=""
ALLOW_SIGNING_CHANGE=0

usage() {
  sed -n '2,29p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --notes-file) NOTES_FILE="${2:-}"; shift 2 ;;
    --local-feed) LOCAL_FEED="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --allow-signing-change) ALLOW_SIGNING_CHANGE=1; shift ;;
    -h|--help) usage 0 ;;
    -*) echo "未知参数：$1" >&2; usage 2 ;;
    *) [ -z "$VERSION" ] || { echo "只能给一个版本号" >&2; exit 2; }; VERSION="$1"; shift ;;
  esac
done

[ -n "$VERSION" ] || usage 2
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "版本号要写成 X.Y.Z（Sparkle 按段比较）：$VERSION" >&2
  exit 2
}
TAG="v$VERSION"

if [ -n "$LOCAL_FEED" ]; then
  [[ "$LOCAL_FEED" == */ ]] || LOCAL_FEED="$LOCAL_FEED/"
fi

STAGE_ONLY=0
[ -n "$LOCAL_FEED" ] && STAGE_ONLY=1
[ "$DRY_RUN" = 1 ] && STAGE_ONLY=1

if [ "$STAGE_ONLY" = 0 ]; then
  [ -z "$(git -C "$ROOT" status --porcelain)" ] || {
    echo "工作区有未提交改动，先提交再发布：" >&2
    git -C "$ROOT" status --short >&2
    exit 1
  }
  [ "$(git -C "$ROOT" branch --show-current)" = "main" ] || {
    echo "正式发布要在 main 上" >&2; exit 1
  }
  if git -C "$ROOT" rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    echo "本地已经有 tag $TAG" >&2; exit 1
  fi
  if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
    echo "公开仓已经有 release $TAG" >&2; exit 1
  fi
fi

IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ] && [ -f "$ROOT/Scripts/signing-identity.txt" ]; then
  IDENTITY="$(cat "$ROOT/Scripts/signing-identity.txt")"
fi
[ -n "$IDENTITY" ] || {
  echo "没有签名身份：设置 CODESIGN_IDENTITY 或在 Scripts/signing-identity.txt 写入证书 SHA-1" >&2
  exit 1
}

SPARKLE_BIN="$ROOT/build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
if [ ! -x "$SPARKLE_BIN/generate_appcast" ]; then
  echo "==> 拉取 Sparkle 工具"
  export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
  xcodebuild -resolvePackageDependencies \
    -project "$ROOT/textsync-mac/textsync-mac.xcodeproj" \
    -scheme TextSync -derivedDataPath "$ROOT/build/DerivedData" -quiet
fi
[ -x "$SPARKLE_BIN/generate_appcast" ] || {
  echo "找不到 Sparkle 工具，先跑 xcodebuild -resolvePackageDependencies" >&2
  exit 1
}

echo "==> 构建 TextSync $VERSION"
TEXTSYNC_VERSION="$VERSION" CODESIGN_IDENTITY="$IDENTITY" Scripts/build-app.sh release

APP="$ROOT/build/TextSync.app"
GOT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
[ "$GOT_VERSION" = "$VERSION" ] || {
  echo "CFBundleVersion=${GOT_VERSION}，与发布版本 ${VERSION} 不一致" >&2
  exit 1
}
FEED_URL="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist")"
EXPECTED_FEED="https://github.com/$REPO/releases/latest/download/appcast.xml"
[ "$FEED_URL" = "$EXPECTED_FEED" ] || {
  echo "SUFeedURL 不对：$FEED_URL" >&2
  echo "正式包的更新源必须是 ${EXPECTED_FEED}" >&2
  exit 1
}
echo "    更新源：$FEED_URL"

codesign --verify --deep --strict "$APP" || {
  echo "签名自检失败：$APP" >&2; exit 1
}

# 签名身份检查：ad-hoc 的 cdhash 会让 Sparkle 拒绝安装更新。
REQ="$(codesign -d -r- "$APP" 2>/dev/null | sed -n 's/^designated => //p')"
case "$REQ" in
  *cdhash*)
    echo "签名仍是 ad-hoc（${REQ}），Sparkle 无法验证更新。检查 CODESIGN_IDENTITY 后重试。" >&2
    exit 1 ;;
  "") echo "读不到 designated requirement" >&2; exit 1 ;;
esac

# 与用户机器上已装的版本比对证书，防止换证书把更新链断掉。
if [ -d "/Applications/TextSync.app" ] && [ "$STAGE_ONLY" = 0 ]; then
  OLD_REQ="$(codesign -d -r- /Applications/TextSync.app 2>/dev/null | sed -n 's/^designated => //p' || true)"
  if [ -n "$OLD_REQ" ] && [ "$OLD_REQ" != "$REQ" ]; then
    case "$OLD_REQ" in
      *cdhash*) echo "    注意：已装版本是 ad-hoc，这次换成证书签名，用户要重新授权辅助功能一次。" ;;
      *)
        if [ "$ALLOW_SIGNING_CHANGE" != 1 ]; then
          echo "这次构建的签名证书与已装版本不同：" >&2
          echo "  已装：$OLD_REQ" >&2
          echo "  本次：$REQ" >&2
          echo "换证书会让已有用户的更新校验失败。确认要换再加 --allow-signing-change。" >&2
          exit 1
        fi ;;
    esac
  fi
fi

STAGE="$ROOT/build/release/$VERSION"
rm -rf "$STAGE"
mkdir -p "$STAGE"
ZIP="$STAGE/TextSync-v$VERSION.zip"
echo "==> 打包 $ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

if [ -n "$NOTES_FILE" ]; then
  [ -f "$NOTES_FILE" ] || { echo "找不到发布说明：$NOTES_FILE" >&2; exit 1; }
  cp "$NOTES_FILE" "$STAGE/TextSync-v$VERSION.md"
fi

if [ -n "$LOCAL_FEED" ]; then
  DOWNLOAD_PREFIX="$LOCAL_FEED"
else
  DOWNLOAD_PREFIX="https://github.com/$REPO/releases/download/$TAG/"
fi
echo "==> 生成 appcast（下载前缀 ${DOWNLOAD_PREFIX}）"
"$SPARKLE_BIN/generate_appcast" --download-url-prefix "$DOWNLOAD_PREFIX" "$STAGE" 2>&1 | sed 's/^/    /'

grep -q "<sparkle:version>$VERSION</sparkle:version>" "$STAGE/appcast.xml" || {
  echo "appcast 里没有版本 $VERSION" >&2; exit 1
}
grep -q "sparkle:edSignature" "$STAGE/appcast.xml" || {
  echo "appcast 没有 EdDSA 签名" >&2; exit 1
}

if [ "$STAGE_ONLY" = 1 ]; then
  echo "==> 已生成（未发布）"
  echo "    $ZIP"
  echo "    $STAGE/appcast.xml"
  if [ -n "$LOCAL_FEED" ]; then
    echo "    本地测试：cd $STAGE && python3 -m http.server 8765"
  fi
  exit 0
fi

echo "==> 镜像公开仓并打 tag"
Scripts/publish.sh --release "$TAG"

echo "==> 创建 GitHub Release"
ASSETS=("$ZIP" "$STAGE/appcast.xml")
[ -n "$NOTES_FILE" ] && ASSETS+=("$STAGE/TextSync-v$VERSION.md")
if [ -n "$NOTES_FILE" ]; then
  gh release create "$TAG" -R "$REPO" --verify-tag \
    --title "TextSync $TAG" --notes-file "$NOTES_FILE" "${ASSETS[@]}"
else
  gh release create "$TAG" -R "$REPO" --verify-tag \
    --title "TextSync $TAG" --notes "TextSync $TAG" "${ASSETS[@]}"
fi

# 私有仓也留一个 tag，方便以后按版本回看源码（公开仓由 pubmirror 打 tag）。
if ! git -C "$ROOT" rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  git -C "$ROOT" tag "$TAG"
  git -C "$ROOT" push origin "$TAG"
fi

echo "==> 校验线上 appcast"
VERSIONED_FEED="https://github.com/$REPO/releases/download/$TAG/appcast.xml"
VERIFIED=0
for _ in $(seq 1 10); do
  if curl -fsSL "$VERSIONED_FEED" 2>/dev/null \
       | grep -q "<sparkle:version>${VERSION}</sparkle:version>"; then
    echo "    $TAG 的 appcast 已是 ${VERSION}"
    VERIFIED=1
    break
  fi
  sleep 2
done
[ "$VERIFIED" = 1 ] || {
  echo "⚠️ Release 已创建，但读不到 $TAG 的 appcast：$VERSIONED_FEED" >&2
  exit 1
}

LATEST_FEED="https://github.com/$REPO/releases/latest/download/appcast.xml"
LATEST_OK=0
for _ in $(seq 1 15); do
  if curl -fsSL "${LATEST_FEED}?textsync=${VERSION}&t=$(date +%s)" 2>/dev/null \
       | grep -q "<sparkle:version>${VERSION}</sparkle:version>"; then
    LATEST_OK=1
    break
  fi
  sleep 2
done
if [ "$LATEST_OK" = 1 ]; then
  echo "    latest 的 appcast 已指向 ${VERSION}"
else
  echo "⚠️ latest 的 appcast 暂时还指向旧版（GitHub CDN 缓存），通常几分钟内自动生效：" >&2
  echo "   $LATEST_FEED" >&2
fi

echo "==> 完成：https://github.com/$REPO/releases/tag/$TAG"
