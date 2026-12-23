#!/bin/bash
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
  echo "请用 sudo 运行此卸载脚本" >&2
  exit 1
fi

if [ -x /Library/PrivilegedHelperTools/oarlink-helper ]; then
  /Library/PrivilegedHelperTools/oarlink-helper disconnect || true
fi

rm -f /etc/sudoers.d/oarlink
rm -f /Library/PrivilegedHelperTools/oarlink-helper
rm -f /Library/PrivilegedHelperTools/oarlink-inode
rm -rf /var/run/oarlink
rm -rf "/Library/Application Support/OarLink"

echo "OK: OarLink helper 与免密规则已卸载"
