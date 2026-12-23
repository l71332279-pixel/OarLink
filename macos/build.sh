#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
OUT_APP="$ROOT/build/OarLink.app"
INODE_VER="v0.3.2"
INODE_SHA256="01fe67385f32484eebf0af243485d4467e91aea7dd52d15f2e1e806da073ff4d"
INODE_BIN="${INODE_BIN:-$ROOT/bin/inode}"

if [ ! -f "$INODE_BIN" ]; then
  mkdir -p "$ROOT/bin"
  echo "[0/4] 未找到 $INODE_BIN，正在从 GitHub Release 下载官方 arm64 内核 ($INODE_VER)..."
  curl -fsSL -o "$INODE_BIN" "https://github.com/VocabVictor/inode-cli/releases/download/$INODE_VER/inode-$INODE_VER-aarch64-apple-darwin"
  ACTUAL="$(shasum -a 256 "$INODE_BIN" | awk '{print $1}')"
  if [ "$ACTUAL" != "$INODE_SHA256" ]; then
    echo "Error: SHA-256 校验失败 ($ACTUAL != $INODE_SHA256)" >&2
    rm -f "$INODE_BIN"
    exit 1
  fi
  chmod +x "$INODE_BIN"
fi

rm -rf "$ROOT/build"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources"

echo "[1/4] 生成交叉船桨图标..."
swift "$ROOT/generate_icon.swift" "$ROOT/build"
iconutil -c icns "$ROOT/build/AppIcon.iconset" -o "$OUT_APP/Contents/Resources/AppIcon.icns"

echo "[2/4] 编译原生 arm64 SwiftUI App..."
swiftc \
  -O \
  -strict-concurrency=complete \
  -warnings-as-errors \
  -target arm64-apple-macosx14.0 \
  -framework SwiftUI \
  -framework AppKit \
  -framework Network \
  -framework Security \
  -framework ServiceManagement \
  -o "$OUT_APP/Contents/MacOS/OarLink" \
  "$ROOT/App/KeychainHelper.swift" \
  "$ROOT/App/VPNManager.swift" \
  "$ROOT/App/ContentView.swift" \
  "$ROOT/App/OarLinkApp.swift"

echo "[3/4] 打包资源与 helper..."
cp "$ROOT/Resources/Info.plist" "$OUT_APP/Contents/Info.plist"
cp "$ROOT/build/BrandIcon.png" "$OUT_APP/Contents/Resources/BrandIcon.png"
cp "$ROOT/build/MenuBarIcon.png" "$OUT_APP/Contents/Resources/MenuBarIcon.png"
cp "$ROOT/build/MenuBarIcon@2x.png" "$OUT_APP/Contents/Resources/MenuBarIcon@2x.png"
cp "$INODE_BIN" "$OUT_APP/Contents/Resources/inode"
cp "$ROOT/Helper/oarlink-helper.sh" "$OUT_APP/Contents/Resources/oarlink-helper.sh"
cp "$ROOT/Helper/install-helper.sh" "$OUT_APP/Contents/Resources/install-helper.sh"
cp "$ROOT/Helper/uninstall-helper.sh" "$OUT_APP/Contents/Resources/uninstall-helper.sh"
chmod +x "$OUT_APP/Contents/Resources/inode" "$OUT_APP/Contents/Resources/"*.sh

echo "[4/4] Ad-hoc 签名并校验..."
codesign --force --deep --sign - "$OUT_APP"
codesign --verify --deep --strict "$OUT_APP"
echo "DONE: $OUT_APP"
