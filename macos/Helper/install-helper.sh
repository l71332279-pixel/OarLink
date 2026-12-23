#!/bin/bash
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
  echo "请用 sudo 运行此安装脚本" >&2
  exit 1
fi

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
TARGET_USER="${1:-${SUDO_USER:-}}"

if [ -z "$TARGET_USER" ] || [ "$TARGET_USER" = "root" ] || [[ ! "$TARGET_USER" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "无效的用户名: $TARGET_USER" >&2
  exit 1
fi

if [ ! -f "$SRC_DIR/inode" ] || [ ! -f "$SRC_DIR/oarlink-helper.sh" ]; then
  echo "缺少 helper 文件" >&2
  exit 1
fi

mkdir -p /Library/PrivilegedHelperTools
chown root:wheel /Library/PrivilegedHelperTools
chmod 755 /Library/PrivilegedHelperTools

# Atomic replace (new inode + rename) so a running tunnel/helper is never corrupted mid-upgrade.
install_atomic() {
  local src="$1" dst="$2" tmp
  tmp="$(dirname "$dst")/.$(basename "$dst").new.$$"
  install -o root -g wheel -m 755 "$src" "$tmp"
  xattr -d com.apple.quarantine "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$dst"
}
install_atomic "$SRC_DIR/inode" /Library/PrivilegedHelperTools/oarlink-inode
install_atomic "$SRC_DIR/oarlink-helper.sh" /Library/PrivilegedHelperTools/oarlink-helper

TMP_SUDO="$(mktemp /tmp/oarlink-sudoers.XXXXXX)"
trap 'rm -f "$TMP_SUDO"' EXIT
cat > "$TMP_SUDO" <<EOF
# Scoped passwordless helper for OarLink
$TARGET_USER ALL=(root) NOPASSWD: /Library/PrivilegedHelperTools/oarlink-helper connect *, /Library/PrivilegedHelperTools/oarlink-helper disconnect, /Library/PrivilegedHelperTools/oarlink-helper restore-dns, /Library/PrivilegedHelperTools/oarlink-helper status
EOF

visudo -cf "$TMP_SUDO"
install -o root -g wheel -m 440 "$TMP_SUDO" /etc/sudoers.d/oarlink
rm -f "$TMP_SUDO"

echo "OK: OarLink 免密 helper 安装完成（用户: $TARGET_USER）"
