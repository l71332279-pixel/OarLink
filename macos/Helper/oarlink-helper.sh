#!/bin/bash
# OarLink privileged helper v1.1.4 (runs as root via scoped sudoers rule)
set -euo pipefail
umask 022

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
unset INODE_PROXY HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy

INODE_BIN="/Library/PrivilegedHelperTools/oarlink-inode"
STATE_DIR="/var/run/oarlink"
# DNS backup lives on persistent storage so a crash + reboot can still be healed.
PERSIST_DIR="/Library/Application Support/OarLink"
PID_FILE="$STATE_DIR/inode.pid"
HELPER_PID_FILE="$STATE_DIR/helper.pid"
SESSION_FILE="$STATE_DIR/session.info"
OUT_LOG="$STATE_DIR/inode.out"
LOCK_DIR="$STATE_DIR/lock"
DNS_FILE="$PERSIST_DIR/dns.state"
SELF_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
LOCK_HELD=0

log() { printf '%s\n' "$*" >&2 || true; }

prepare_dir() {
  local d="$1"
  if [ -L "$d" ] || { [ -e "$d" ] && [ ! -d "$d" ]; }; then
    rm -f "$d"
  fi
  mkdir -p "$d"
  if [ "$(id -u)" -eq 0 ]; then
    chown root:wheel "$d"
  fi
  chmod 755 "$d"
}
prepare_dir "$STATE_DIR"
prepare_dir "$PERSIST_DIR"
# Migrate DNS backup written by helper <= v1.1.3
if [ -f "$STATE_DIR/dns.state" ] && [ ! -L "$STATE_DIR/dns.state" ] && [ ! -f "$DNS_FILE" ]; then
  mv -f "$STATE_DIR/dns.state" "$DNS_FILE"
fi
rm -f "$STATE_DIR/dns.state"

is_valid_ipv4() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS='.'
  local -a octets=($ip)
  local o
  for o in "${octets[@]}"; do
    [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    [ "$o" -le 255 ] || return 1
  done
  return 0
}

# Wait until pid exits; $2 = max tenths of a second.
wait_gone() {
  local pid="$1" max="$2" i=0
  while [ "$i" -lt "$max" ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  ! kill -0 "$pid" 2>/dev/null
}

# Only signal a pid if it is alive AND its executable prefix matches our binary/script (PID-reuse safe).
is_inode_pid() {
  local pid="$1" args
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  [ "$pid" -gt 1 ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
  [[ "$args" == "$INODE_BIN "* || "$args" == "$INODE_BIN" || "$args" == "/bin/bash $INODE_BIN "* ]]
}

is_helper_pid() {
  local pid="$1" args
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  [ "$pid" -gt 1 ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
  [[ "$args" == "/bin/bash $SELF_PATH "* || "$args" == "bash $SELF_PATH "* || "$args" == "$SELF_PATH "* ]]
}

# SIGTERM (graceful logout), then SIGKILL fallback so no tunnel is ever orphaned.
terminate_pid() {
  local pid="$1" grace="$2"
  kill -TERM "$pid" 2>/dev/null || true
  if ! wait_gone "$pid" "$grace"; then
    kill -KILL "$pid" 2>/dev/null || true
    wait_gone "$pid" 20 || true
  fi
}

acquire_lock() {
  local i=0 owner
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    owner="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [[ "$owner" =~ ^[0-9]+$ ]] && ! kill -0 "$owner" 2>/dev/null; then
      rm -rf "$LOCK_DIR"
      continue
    fi
    i=$((i + 1))
    if [ "$i" -ge 200 ]; then
      rm -rf "$LOCK_DIR"
      i=0
      continue
    fi
    sleep 0.1
  done
  rm -f "$LOCK_DIR/pid"
  printf '%s\n' "$$" > "$LOCK_DIR/pid"
  LOCK_HELD=1
}

release_lock() {
  if [ "$LOCK_HELD" -eq 1 ]; then
    rm -rf "$LOCK_DIR"
    LOCK_HELD=0
  fi
}

get_active_service() {
  local dev svc
  dev="$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}')"
  if [ -z "$dev" ]; then
    return 1
  fi
  svc="$(networksetup -listnetworkserviceorder 2>/dev/null | awk -v d="$dev" '
    /^\([0-9]+\) / { s = substr($0, index($0, ") ") + 2); next }
    /^\(\*\) / { s = ""; next }
    /Device:/ {
      if (s != "" && match($0, /Device: [^)]+\)/)) {
        cur = substr($0, RSTART + 8, RLENGTH - 9)
        if (cur == d) { print s; exit }
      }
    }
  ')"
  if [ -n "$svc" ]; then
    printf '%s\n' "$svc"
    return 0
  fi
  networksetup -listallhardwareports 2>/dev/null | awk -v d="$dev" '
    /^Hardware Port:/ { port = substr($0, 16) }
    /^Device:/ { if ($2 == d) { print port; exit } }
  '
}

save_and_set_dns() {
  local dns_csv="$1"
  [ -z "$dns_csv" ] && return 0
  [ "$dns_csv" = "none" ] && return 0

  local -a servers=()
  local ip OLD_IFS="$IFS"
  IFS=','
  for ip in $dns_csv; do
    if is_valid_ipv4 "$ip"; then
      servers+=("$ip")
    fi
  done
  IFS="$OLD_IFS"
  [ "${#servers[@]}" -eq 0 ] && return 0

  local svc
  svc="$(get_active_service || true)"
  if [ -z "$svc" ]; then
    log "[Helper] 未找到默认网络服务，跳过 DNS 设置"
    return 0
  fi

  if [ ! -f "$DNS_FILE" ]; then
    local current
    current="$(networksetup -getdnsservers "$svc" 2>/dev/null || true)"
    rm -f "$DNS_FILE.tmp"
    {
      printf '%s\n' "$svc"
      if printf '%s\n' "$current" | grep -q "There aren't any DNS Servers"; then
        printf 'EMPTY\n'
      else
        printf '%s\n' "$current"
      fi
    } > "$DNS_FILE.tmp"
    chmod 644 "$DNS_FILE.tmp"
    mv -f "$DNS_FILE.tmp" "$DNS_FILE"
  fi

  networksetup -setdnsservers "$svc" "${servers[@]}" >/dev/null 2>&1 || true
  dscacheutil -flushcache >/dev/null 2>&1 || true
  killall -HUP mDNSResponder >/dev/null 2>&1 || true
  local label
  label="$(printf '%s,' "${servers[@]}")"
  log "[Helper] DNS 已设为: ${label%,} ($svc)"
}

restore_dns() {
  if [ ! -f "$DNS_FILE" ]; then
    return 0
  fi
  local svc rest
  svc="$(head -n 1 "$DNS_FILE" 2>/dev/null || true)"
  rest="$(tail -n +2 "$DNS_FILE" 2>/dev/null || true)"
  rm -f "$DNS_FILE"
  [ -z "$svc" ] && return 0

  local -a old_servers=()
  local line
  if [ "$rest" != "EMPTY" ] && [ -n "$rest" ]; then
    while IFS= read -r line; do
      if is_valid_ipv4 "$line" || [[ "$line" =~ ^[0-9A-Fa-f:.%a-z]+$ ]]; then
        old_servers+=("$line")
      fi
    done <<< "$rest"
  fi
  if [ "${#old_servers[@]}" -gt 0 ]; then
    networksetup -setdnsservers "$svc" "${old_servers[@]}" >/dev/null 2>&1 || true
  else
    networksetup -setdnsservers "$svc" Empty >/dev/null 2>&1 || true
  fi
  dscacheutil -flushcache >/dev/null 2>&1 || true
  killall -HUP mDNSResponder >/dev/null 2>&1 || true
  log "[Helper] DNS 已恢复 ($svc)"
}

stop_existing() {
  local hpid ipid p
  hpid="$(cat "$HELPER_PID_FILE" 2>/dev/null || true)"
  if [ "$hpid" != "$$" ] && is_helper_pid "$hpid"; then
    kill -TERM "$hpid" 2>/dev/null || true
    # The helper's own cleanup waits up to 4s for inode logout; allow 6s before SIGKILL.
    if ! wait_gone "$hpid" 60; then
      kill -KILL "$hpid" 2>/dev/null || true
      wait_gone "$hpid" 10 || true
    fi
  fi
  rm -f "$HELPER_PID_FILE"

  ipid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if is_inode_pid "$ipid"; then
    terminate_pid "$ipid" 40
  fi
  # Sweep any orphaned kernel processes left by crashes (verified via is_inode_pid prefix check).
  for p in $(pgrep -U "$(id -u)" -f "$INODE_BIN" 2>/dev/null || true); do
    if is_inode_pid "$p"; then
      terminate_pid "$p" 40
    fi
  done
  rm -f "$PID_FILE" "$SESSION_FILE" "$OUT_LOG"
  restore_dns
}

cmd="${1:-}"
case "$cmd" in
  connect)
    if [ "$#" -ne 5 ]; then
      log "Error: 参数数量不合法"
      exit 1
    fi
    GATEWAY="$2"
    CERT="$3"
    USER_NAME="$4"
    DNS_CSV="$5"

    if [[ ! "$GATEWAY" =~ ^https://[A-Za-z0-9._-]+(:[0-9]{1,5})?$ ]]; then
      log "Error: 网关地址格式不合法"
      exit 1
    fi
    if [[ "$GATEWAY" =~ :([0-9]{1,5})$ ]]; then
      PORT_NUM="${BASH_REMATCH[1]}"
      if [ "$((10#$PORT_NUM))" -lt 1 ] || [ "$((10#$PORT_NUM))" -gt 65535 ]; then
        log "Error: 网关地址格式不合法"
        exit 1
      fi
    fi
    if [[ ! "$CERT" =~ ^[0-9a-fA-F]{64}$ ]]; then
      log "Error: 证书 SHA-256 指纹必须是 64 位十六进制"
      exit 1
    fi
    if [ -z "$USER_NAME" ] || [ "${#USER_NAME}" -gt 128 ] || [[ "$USER_NAME" =~ [[:cntrl:]] ]] || [[ "$USER_NAME" == -* ]]; then
      log "Error: 账号不合法"
      exit 1
    fi
    if [ -z "$DNS_CSV" ]; then
      DNS_CSV="none"
    fi
    if [ "$DNS_CSV" != "none" ]; then
      if [[ ! "$DNS_CSV" =~ ^[0-9.,]+$ ]]; then
        log "Error: DNS 格式不合法"
        exit 1
      fi
      OLD_IFS="$IFS"
      IFS=','
      for ip in $DNS_CSV; do
        if [ -n "$ip" ] && ! is_valid_ipv4 "$ip"; then
          IFS="$OLD_IFS"
          log "Error: DNS IP 不合法: $ip"
          exit 1
        fi
      done
      IFS="$OLD_IFS"
    fi

    if [ ! -x "$INODE_BIN" ]; then
      log "Error: 未找到内核 $INODE_BIN"
      exit 1
    fi

    VPN_PASS=""
    IFS= read -r VPN_PASS || true
    if [ -z "$VPN_PASS" ]; then
      log "Error: 密码为空"
      exit 1
    fi
    if [ "${#VPN_PASS}" -gt 4000 ]; then
      unset VPN_PASS
      log "Error: 密码过长"
      exit 1
    fi

    INODE_PID=""
    FD4_OPEN=0
    OWNS_STATE=0
    DNS_APPLIED=0
    TUNNEL_READY=0
    PARTIAL=""
    CUR_IF=""
    CUR_IP=""
    CUR_ROUTES=""
    CUR_DNS=""
    STARTED_AT=""

    write_session() {
      rm -f "$SESSION_FILE.tmp"
      {
        printf 'IF=%s\n' "$CUR_IF"
        printf 'IP=%s\n' "$CUR_IP"
        printf 'ROUTES=%s\n' "$CUR_ROUTES"
        printf 'DNS=%s\n' "$CUR_DNS"
        printf 'STARTED_AT=%s\n' "$STARTED_AT"
      } > "$SESSION_FILE.tmp"
      chmod 644 "$SESSION_FILE.tmp"
      mv -f "$SESSION_FILE.tmp" "$SESSION_FILE"
    }

    handle_line() {
      local line="$1"
      log "$line"
      if [[ "$line" == *"Gateway offers routes:"* ]]; then
        CUR_ROUTES="${line#*Gateway offers routes:}"
        CUR_ROUTES="${CUR_ROUTES#"${CUR_ROUTES%%[![:space:]]*}"}"
      fi
      if [[ "$line" == *"Tunnel ready:"* ]] || [[ "$line" == *"Reconnected:"* ]]; then
        if [[ "$line" =~ (utun[0-9]+) ]]; then
          CUR_IF="${BASH_REMATCH[1]}"
        fi
        if [[ "$line" =~ IP[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]]; then
          CUR_IP="${BASH_REMATCH[1]}"
        fi
        if [ "$TUNNEL_READY" -eq 0 ]; then
          TUNNEL_READY=1
          STARTED_AT="$(date +%s)"
        fi
        if [ "$DNS_APPLIED" -eq 0 ] && [ "$DNS_CSV" != "none" ]; then
          DNS_APPLIED=1
          save_and_set_dns "$DNS_CSV"
          CUR_DNS="$DNS_CSV"
        fi
        write_session
      fi
    }

    # Drain inode output; keeps any trailing partial line until its newline arrives.
    drain_output() {
      local line
      while :; do
        line=""
        if IFS= read -r line <&4; then
          handle_line "$PARTIAL$line"
          PARTIAL=""
        else
          PARTIAL="$PARTIAL$line"
          return 0
        fi
      done
    }

    cleanup() {
      trap - EXIT
      trap '' INT TERM HUP PIPE
      if [ -n "$INODE_PID" ] && kill -0 "$INODE_PID" 2>/dev/null; then
        terminate_pid "$INODE_PID" 40
      fi
      if [ "$FD4_OPEN" -eq 1 ]; then
        drain_output || true
        if [ -n "$PARTIAL" ]; then
          handle_line "$PARTIAL" || true
          PARTIAL=""
        fi
        exec 4<&- || true
        FD4_OPEN=0
      fi
      if [ "$OWNS_STATE" -eq 1 ]; then
        rm -f "$PID_FILE" "$HELPER_PID_FILE" "$OUT_LOG" "$SESSION_FILE" "$SESSION_FILE.tmp" "$DNS_FILE.tmp"
        restore_dns || true
      fi
      release_lock
    }
    on_signal() {
      cleanup
      exit "$1"
    }
    trap cleanup EXIT
    trap 'on_signal 130' INT
    trap 'on_signal 143' TERM
    trap 'on_signal 129' HUP
    trap 'on_signal 141' PIPE

    acquire_lock
    stop_existing

    OWNS_STATE=1
    rm -f "$HELPER_PID_FILE" "$OUT_LOG"
    printf '%s\n' "$$" > "$HELPER_PID_FILE"
    chmod 644 "$HELPER_PID_FILE"
    (umask 077 && : > "$OUT_LOG")
    exec 4< "$OUT_LOG"
    FD4_OPEN=1

    # Password is streamed through an anonymous pipe only: it never touches disk or argv.
    printf '%s\n' "$VPN_PASS" | "$INODE_BIN" connect "$GATEWAY" \
      --servercert "$CERT" \
      --user="$USER_NAME" \
      --password-stdin \
      --gateway-routes \
      >"$OUT_LOG" 2>&1 4<&- &
    INODE_PID=$!
    unset VPN_PASS
    rm -f "$PID_FILE"
    printf '%s\n' "$INODE_PID" > "$PID_FILE"
    chmod 644 "$PID_FILE"
    release_lock

    while kill -0 "$INODE_PID" 2>/dev/null; do
      drain_output
      if [ "$TUNNEL_READY" -eq 1 ]; then
        sleep 0.8
      else
        sleep 0.15
      fi
    done
    drain_output

    RC=0
    wait "$INODE_PID" || RC=$?
    exit "$RC"
    ;;

  disconnect)
    [ "$#" -eq 1 ] || { log "Error: 参数数量不合法"; exit 1; }
    trap 'release_lock' EXIT
    acquire_lock
    stop_existing
    release_lock
    log "[Helper] 已断开连接"
    ;;

  restore-dns)
    [ "$#" -eq 1 ] || { log "Error: 参数数量不合法"; exit 1; }
    trap 'release_lock' EXIT
    acquire_lock
    if ! is_inode_pid "$(cat "$PID_FILE" 2>/dev/null || true)"; then
      restore_dns
    fi
    release_lock
    ;;

  status)
    [ "$#" -eq 1 ] || { log "Error: 参数数量不合法"; exit 1; }
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    if is_inode_pid "$pid"; then
      echo "running:$pid"
      exit 0
    fi
    echo "stopped"
    ;;

  *)
    log "Usage: $0 {connect|disconnect|restore-dns|status}"
    exit 1
    ;;
esac
