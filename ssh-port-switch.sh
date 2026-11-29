#!/usr/bin/env bash
# ==========================================================================
# ssh-port-switch.sh -- 修改 OpenSSH 端口（延迟切换，重启后旧端口才失效）
#
# 适用: Debian 11/12/13, Ubuntu 20.04/22.04/24.04（含 socket activation）
#
# 用法:
#   sudo bash ssh-port-switch.sh                     # 交互面板
#   sudo bash ssh-port-switch.sh setup   31412       # 应用配置，不重启
#   sudo bash ssh-port-switch.sh commit              # 重启 ssh，旧端口失效
#   sudo bash ssh-port-switch.sh status
#   sudo bash ssh-port-switch.sh setup   31412 --old 2222
#   sudo bash ssh-port-switch.sh rollback
#   sudo bash ssh-port-switch.sh all     31412
#
# 目标端口来自命令行 / 配置文件 / 面板输入，脚本内不写死。
# 旧端口自动探测；探测不准时用 --old 覆盖。
#
# setup 只落盘不重启，连接不受影响；重启服务器后旧端口才失效。
# ==========================================================================

set -uo pipefail

NEW_PORT=""
OLD_OVERRIDE=""
OPEN_FIREWALL=1
BACKUP_DIR=/var/backups/ssh-port-switch
CONF_FILE=/etc/ssh-port-switch.conf
PREV_PORT=""

if [ -f "$CONF_FILE" ]; then
  . "$CONF_FILE" 2>/dev/null
fi
NEW_PORT="${NEW_PORT:-}"
PREV_PORT="${PREV_PORT:-}"
OPEN_FIREWALL="${OPEN_FIREWALL:-1}"

SSHD_CFG=/etc/ssh/sshd_config
SSHD_BIN=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
STAMP=$(date +%Y%m%d-%H%M%S)
BAK="$BACKUP_DIR/$STAMP"
OLD_PORT=""

ACTION="menu"
case "${1:-}" in
  setup|commit|status|cleanup|rollback|all|menu|help|-h|--help)
    ACTION="$1"; shift ;;
esac
while [ $# -gt 0 ]; do
  case "$1" in
    --old)    OLD_OVERRIDE="${2:-}"; shift 2 2>/dev/null || shift ;;
    --old=*)  OLD_OVERRIDE="${1#*=}"; shift ;;
    ''|*[!0-9]*) shift ;;
    *)        NEW_PORT="$1"; shift ;;
  esac
done

info() { printf '\033[36m[*]\033[0m %s\n' "$*"; }
ok()   { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
err()  { printf '\033[31m[-]\033[0m %s\n' "$*"; }
die()  { err "$*"; exit 1; }

need_root() { [ "$(id -u)" -eq 0 ] || die "需要 root 权限，请用: sudo bash $0"; }

ssh_unit() {
  if systemctl list-unit-files 2>/dev/null | grep -q '^ssh\.service'; then echo ssh; else echo sshd; fi
}

is_socket_activated() {
  systemctl is-enabled --quiet ssh.socket 2>/dev/null && return 0
  systemctl is-active  --quiet ssh.socket 2>/dev/null && return 0
  return 1
}

# 顺序: sshd 进程实际监听端口 -> sshd -T -> sshd_config -> 上次记录
# 用进程监听值优先，是因为改完配置未重启时，磁盘配置已经是新端口了
detect_old_port() {
  local p=""
  p=$( { ss -tlnp 2>/dev/null || netstat -tlnp 2>/dev/null; } | awk -v np="${NEW_PORT}" '
        /sshd/ {
          n = split($4, a, ":");
          c = a[n];
          if (c ~ /^[0-9]+$/ && c != np && !(c in seen)) { seen[c]=1; print c }
        }' | head -1 )
  [ -n "$p" ] && { echo "$p"; return; }

  if [ -x "$SSHD_BIN" ]; then
    p=$("$SSHD_BIN" -T 2>/dev/null | awk '/^port[[:space:]]/{print $2; exit}')
    [ -n "$p" ] && [ "$p" != "${NEW_PORT:-}" ] && { echo "$p"; return; }
  fi

  if [ -f "$SSHD_CFG" ]; then
    p=$(awk '/^[[:space:]]*Port[[:space:]]+[0-9]+/{print $2; exit}' "$SSHD_CFG")
    [ -n "$p" ] && [ "$p" != "${NEW_PORT:-}" ] && { echo "$p"; return; }
  fi

  [ -n "$PREV_PORT" ] && { echo "$PREV_PORT"; return; }
  echo ""
}

resolve_old() {
  if [ -n "$OLD_OVERRIDE" ]; then echo "$OLD_OVERRIDE"; else detect_old_port; fi
}

require_new_port() {
  [ -n "$NEW_PORT" ] || die "未指定目标端口。用法: sudo bash $0 setup <端口>  （或直接运行进入交互面板）"
  case "$NEW_PORT" in *[!0-9]*) die "端口必须是数字: $NEW_PORT" ;; esac
  [ "$NEW_PORT" -ge 1 ] && [ "$NEW_PORT" -le 65535 ] || die "端口超出 1-65535: $NEW_PORT"
  if [ -n "$OLD_PORT" ] && [ "$NEW_PORT" = "$OLD_PORT" ]; then
    die "新端口与当前端口相同（都是 $NEW_PORT），无需切换"
  fi
}

save_backup() {
  mkdir -p "$BAK" || die "无法创建备份目录 $BAK"
  [ -f "$SSHD_CFG" ] && cp -a "$SSHD_CFG" "$BAK/sshd_config"
  [ -d /etc/ssh/sshd_config.d ]           && cp -a /etc/ssh/sshd_config.d "$BAK/"
  [ -d /etc/systemd/system/ssh.socket.d ] && cp -a /etc/systemd/system/ssh.socket.d "$BAK/"
  ok "已备份到 $BAK"
}

save_conf() {
  cat > "$CONF_FILE" <<EOF
NEW_PORT=${NEW_PORT:-}
PREV_PORT=${PREV_PORT:-}
OPEN_FIREWALL=${OPEN_FIREWALL:-1}
EOF
}

patch_sshd_config() {
  [ -f "$SSHD_CFG" ] || die "找不到 $SSHD_CFG"
  sed -i -E "s|^[[:space:]]*#?[[:space:]]*Port[[:space:]]+[0-9]+|Port ${NEW_PORT}|" "$SSHD_CFG"
  grep -qE "^Port[[:space:]]+${NEW_PORT}\$" "$SSHD_CFG" || sed -i "1i Port ${NEW_PORT}" "$SSHD_CFG"

  # drop-in 里的 Port 优先级高于主配置，不改就白改
  if [ -d /etc/ssh/sshd_config.d ]; then
    for f in /etc/ssh/sshd_config.d/*.conf; do
      [ -e "$f" ] || continue
      grep -qE '^[[:space:]]*Port[[:space:]]+' "$f" && \
        sed -i -E "s|^[[:space:]]*Port[[:space:]]+[0-9]+|Port ${NEW_PORT}|" "$f"
    done
  fi
  ok "sshd_config 已指向 ${NEW_PORT}"
}

patch_ssh_socket() {
  is_socket_activated || { info "未启用 socket activation，跳过"; return 0; }
  local d=/etc/systemd/system/ssh.socket.d
  mkdir -p "$d"
  # 空 ListenStream= 用于清掉继承值，否则新旧端口会同时监听
  cat > "$d/10-port.conf" <<CONF
[Socket]
ListenStream=
ListenStream=${NEW_PORT}
CONF
  systemctl daemon-reload
  ok "ssh.socket 已指向 ${NEW_PORT}（未重启，旧端口仍存活）"
}

patch_selinux() {
  command -v selinuxenabled >/dev/null 2>&1 || return 0
  selinuxenabled 2>/dev/null || return 0
  command -v semanage >/dev/null 2>&1 || { warn "SELinux 已开但缺 semanage"; return 0; }
  semanage port -a -t ssh_port_t -p tcp "$NEW_PORT" 2>/dev/null || \
  semanage port -m -t ssh_port_t -p tcp "$NEW_PORT" 2>/dev/null
  ok "SELinux 放行 tcp/${NEW_PORT}"
}

fw_firewalld() { command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; }
fw_ufw()       { command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; }

open_new_port() {
  [ "$OPEN_FIREWALL" -eq 1 ] || { info "OPEN_FIREWALL=0，跳过防火墙"; return 0; }
  if fw_firewalld; then
    firewall-cmd --permanent --add-port=${NEW_PORT}/tcp >/dev/null
    firewall-cmd --reload >/dev/null
    ok "firewalld 放行 ${NEW_PORT}/tcp"; return 0
  fi
  if fw_ufw; then
    ufw allow ${NEW_PORT}/tcp >/dev/null
    ok "ufw 放行 ${NEW_PORT}/tcp"; return 0
  fi
  if command -v iptables >/dev/null 2>&1 && \
     iptables -S INPUT 2>/dev/null | grep -qE -- '-j (DROP|REJECT)|-P INPUT (DROP|REJECT)'; then
    iptables -C INPUT -p tcp --dport "$NEW_PORT" -j ACCEPT 2>/dev/null || \
    iptables -I INPUT -p tcp --dport "$NEW_PORT" -j ACCEPT
    warn "iptables 已放行 ${NEW_PORT}/tcp，重启前需 iptables-save 持久化"; return 0
  fi
  info "未检测到启用的防火墙，跳过（Debian 纯系统默认如此，属正常）"
}

close_old_port() {
  [ "$OPEN_FIREWALL" -eq 1 ] || return 0
  local old="${1:-$OLD_PORT}"
  [ -n "$old" ] || { warn "旧端口未知，跳过防火墙清理"; return 0; }
  local hit=0

  if fw_firewalld; then
    firewall-cmd --permanent --remove-service=ssh >/dev/null 2>&1 && hit=1
    firewall-cmd --permanent --remove-port=${old}/tcp >/dev/null 2>&1 && hit=1
    firewall-cmd --reload >/dev/null
    [ "$hit" -eq 1 ] && ok "firewalld 已撤掉 ${old}"
  fi
  if fw_ufw; then
    ufw delete allow ${old}/tcp >/dev/null 2>&1 && hit=1
    ufw delete allow OpenSSH >/dev/null 2>&1 && hit=1
    [ "$hit" -eq 1 ] && ok "ufw 已撤掉 ${old}"
  fi
  if command -v iptables >/dev/null 2>&1; then
    if iptables -C INPUT -p tcp --dport "$old" -j ACCEPT 2>/dev/null; then
      iptables -D INPUT -p tcp --dport "$old" -j ACCEPT 2>/dev/null
      ok "iptables 已撤掉 ${old}"; hit=1
    fi
  fi
  [ "$hit" -eq 0 ] && info "防火墙里没有 ${old} 的放行规则需要清理"
}

check_config() {
  "$SSHD_BIN" -t -f "$SSHD_CFG" || die "配置有语法错误，未重启任何服务，请检查 $SSHD_CFG"
  local eff
  eff=$("$SSHD_BIN" -T -f "$SSHD_CFG" 2>/dev/null | awk '/^port /{print $2; exit}')
  ok "语法通过，配置端口 = ${eff:-未知}"
}

port_listening() {
  { ss -tln 2>/dev/null || netstat -tln 2>/dev/null; } | grep -qE "[:.]${1}[[:space:]]"
}

auto_cleanup() {
  [ -n "$PREV_PORT" ] || return 0
  port_listening "$PREV_PORT" && return 0
  info "旧端口 ${PREV_PORT} 已关闭，顺带清理防火墙残留"
  close_old_port "$PREV_PORT"
}

verify_listen() {
  local out
  out=$( { ss -tln 2>/dev/null || netstat -tln 2>/dev/null; } | grep -E "[:.]${NEW_PORT}[[:space:]]" )
  [ -n "$out" ] && { ok "端口 ${NEW_PORT} 已在监听"; return 0; }
  err "端口 ${NEW_PORT} 没有监听"; return 1
}

do_setup() {
  need_root
  OLD_PORT=$(resolve_old)
  require_new_port
  [ -n "$OLD_PORT" ] && info "自动探测到当前端口: ${OLD_PORT}" \
                     || warn "未探测到旧端口（可用 --old 指定）"

  auto_cleanup
  save_backup
  patch_sshd_config
  patch_ssh_socket
  patch_selinux
  check_config
  open_new_port

  PREV_PORT="$OLD_PORT"
  save_conf
  echo
  ok "端口已改为 ${NEW_PORT}，防火墙已放行"
  [ -n "$OLD_PORT" ] && ok "旧端口 ${OLD_PORT} 现在仍然可用，当前会话不会断"
  echo
  info "重启后才生效: sudo reboot"
  [ -n "$OLD_PORT" ] && info "重启后 ${OLD_PORT} 自动关闭"
  warn "云服务器记得去控制台安全组放行 ${NEW_PORT}"
}

do_commit() {
  need_root
  OLD_PORT=$(resolve_old)
  require_new_port
  check_config
  info "重启 SSH 服务"
  if is_socket_activated; then
    systemctl daemon-reload
    systemctl restart ssh.socket 2>/dev/null
    systemctl restart ssh.service 2>/dev/null
  else
    systemctl restart "$(ssh_unit)" 2>/dev/null || service ssh restart 2>/dev/null
  fi
  sleep 2
  verify_listen || die "新端口未监听，立刻回滚: sudo bash $0 rollback"
  close_old_port "$OLD_PORT"
  ok "已切换完成，${OLD_PORT} 立即失效"
}

do_cleanup() {
  need_root
  OLD_PORT="${PREV_PORT:-$(detect_old_port)}"
  [ -n "$OLD_PORT" ] && info "清理 ${OLD_PORT} 的防火墙放行规则" || die "不知道旧端口，用 --old 指定"
  close_old_port "$OLD_PORT"
}

do_status() {
  need_root
  local cur
  cur=$(detect_old_port)
  echo "目标端口: ${NEW_PORT:-未设置}"
  echo "自动探测的当前端口: ${cur:-探测不到}"
  echo "上次切换前端口: ${PREV_PORT:-无记录}"
  echo "socket activation: $(is_socket_activated && echo yes || echo no)"
  echo "ssh 服务状态: $(systemctl is-active "$(ssh_unit)" 2>/dev/null || echo unknown)"
  echo
  echo "sshd_config 中的 Port 行:"
  grep -nE '^[[:space:]]*Port' "$SSHD_CFG" 2>/dev/null | sed 's/^/  /' || echo "  (无)"
  echo
  echo "当前 SSH 相关监听:"
  { ss -tlnp 2>/dev/null || netstat -tlnp 2>/dev/null; } | grep sshd | sed 's/^/  /' || echo "  (无)"
}

do_rollback() {
  need_root
  local last
  last=$(ls -1d "$BACKUP_DIR"/*/ 2>/dev/null | sort | tail -1)
  [ -n "$last" ] || die "找不到任何备份"
  info "回滚来源: $last"
  [ -f "${last}sshd_config" ] && cp -a "${last}sshd_config" "$SSHD_CFG"
  [ -d "${last}sshd_config.d" ] && cp -a "${last}sshd_config.d/." /etc/ssh/sshd_config.d/
  if [ -d "${last}ssh.socket.d" ]; then
    cp -a "${last}ssh.socket.d/." /etc/systemd/system/ssh.socket.d/
  else
    rm -rf /etc/systemd/system/ssh.socket.d
  fi
  systemctl daemon-reload
  systemctl restart "$(ssh_unit)" 2>/dev/null || service ssh restart 2>/dev/null
  ok "已回滚并重启 ssh"
  do_status
}

pause_key() { printf '\n  按回车继续...'; read -r _ || exit 0; }

apply_flow() {
  local p pnum cur
  cur=$(detect_old_port)
  printf '  新端口（回车取消）: '
  read -r p || return 0
  [ -z "$p" ] && { info "已取消"; return 0; }
  case "$p" in *[!0-9]*) warn "只能输入数字"; return 0 ;; esac
  pnum=$((10#$p))
  [ "$pnum" -ge 1 ] && [ "$pnum" -le 65535 ] || { warn "超出 1-65535"; return 0; }
  [ "$pnum" -eq "${cur:-0}" ] && { warn "和当前端口一样，换一个"; return 0; }
  NEW_PORT="$pnum"
  do_setup
}

menu() {
  if [ ! -t 0 ]; then
    err "非交互环境，请用: setup <端口> | commit | status | cleanup | rollback"
    exit 1
  fi
  need_root
  while true; do
    local cur
    cur=$(detect_old_port)
    clear 2>/dev/null || true
    echo "=========================================="
    echo "  SSH 端口切换"
    echo "  当前端口: ${cur:-探测不到}"
    echo "=========================================="
    echo "  1) 修改端口（重启后生效）"
    echo "  2) 查看状态"
    echo "  3) 清理旧端口防火墙规则"
    echo "  4) 回滚到改动前"
    echo "  0) 退出"
    echo "------------------------------------------"
    printf '  选择: '
    read -r ch || { echo; exit 0; }
    case "$ch" in
      1) apply_flow; pause_key ;;
      2) do_status;  pause_key ;;
      3) do_cleanup; pause_key ;;
      4) do_rollback; pause_key ;;
      0|q|Q) echo; exit 0 ;;
      *) ;;
    esac
  done
}

case "$ACTION" in
  ""|menu)  menu ;;
  setup)    do_setup ;;
  commit)   do_commit ;;
  cleanup)  do_cleanup ;;
  status)   do_status ;;
  rollback) do_rollback ;;
  all)      do_setup && { echo; do_commit; } ;;
  -h|--help|help)
    awk 'NR>1 && /^# ={10,}/{c++; if(c==2) exit} NR>1 {sub(/^# ?/,""); print}' "$0"
    ;;
  *)
    echo "未知参数: $ACTION"
    echo "可用: setup <端口> | commit | status | cleanup | rollback | all <端口>"
    exit 1
    ;;
esac
