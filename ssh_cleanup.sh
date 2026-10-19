#!/usr/bin/env bash
# ssh_cleanup.sh — 清除被注入的 SSH 授权密钥 + sshd 后门检查 + 可选加固
#
# 用法:
#   ./ssh_cleanup.sh                       # 默认: 移除已知恶意密钥(blob/指纹/注释任一匹配)
#   ./ssh_cleanup.sh check                 # 只体检, 不改动任何文件
#   ./ssh_cleanup.sh strict                # 清空所有 authorized_keys(锁死密钥登录)
#   ./ssh_cleanup.sh strict -k keys.txt    # 只保留 keys.txt 里的公钥, 其余全删
#   ./ssh_cleanup.sh remove --harden       # 删恶意密钥后加固 sshd
#   ./ssh_cleanup.sh remove --kill-online  # 顺手踢掉非白名单的在线 SSH 会话
#
# 选项:
#   -k FILE       白名单公钥文件(strict 模式用), 每行一个公钥
#   --harden      加固 sshd(禁密码登录/禁 root 密码/限制尝试次数)
#   --kill-online 踢掉不在 ALLOW_IPS 白名单内的在线会话
#   -y            全自动, 不询问
#
# 全程备份到 /root/ssh-cleanup-<时间戳>/, 日志同目录 cleanup.log

set -uo pipefail

# ============ 恶意密钥特征(与你机器上被注入的一致) ============
BAD_BLOB='AAAAC3NzaC1lZDI1NTE5AAAAIOxGD9tRuRV1n3jOHb6cpcoz9MmmFyyDGz2LbM229WEY'
BAD_FP='SHA256:juoX68SG4rUyUokyOyVl8+2xihlsQHXYVUuqEya4fck'
BAD_CMT='svc-backup@cloudzy'
# 若还有别的注入密钥, 把它们的注释/指纹追加进下面两个数组
BAD_CMTS=("$BAD_CMT")
BAD_FPS=("$BAD_FP")

MODE='remove'
KEEP_FILE=''
HARDEN=0
KILL_ONLINE=0
ASSUME_YES=0
ALLOW_IPS=''      # 空格分隔, 除本机当前连接外允许保留的源 IP

while [ $# -gt 0 ]; do
  case "$1" in
    check|remove|strict) MODE="$1";;
    -k|--keep) KEEP_FILE="${2:-}"; shift;;
    --harden) HARDEN=1;;
    --kill-online) KILL_ONLINE=1;;
    -y|--yes) ASSUME_YES=1;;
    -h|--help) sed -n '2,25p' "$0"; exit 0;;
    *) echo "未知参数: $1 (用 -h 看帮助)"; exit 2;;
  esac
  shift
done

TS="$(date +%Y%m%d-%H%M%S)"
BK="/root/ssh-cleanup-${TS}"
LOG="${BK}/cleanup.log"
C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_0=$'\033[0m'

mkdir -p "$BK" 2>/dev/null || { echo "无法创建备份目录 $BK"; exit 1; }
: > "$LOG"

_logf(){ printf '%s\n' "$*" >>"$LOG"; }
log(){  printf '%s\n' "$*"; _logf "$*"; }
ok(){   printf '%s[+] %s%s\n' "$C_G" "$*" "$C_0"; _logf "[+] $*"; }
warn(){ printf '%s[!] %s%s\n' "$C_Y" "$*" "$C_0"; _logf "[!] $*"; }
err(){  printf '%s[x] %s%s\n' "$C_R" "$*" "$C_0"; _logf "[x] $*"; }
sec(){  printf '\n%s===== %s =====%s\n' "$C_G" "$1" "$C_0"; _logf ""; _logf "===== $1 ====="; }

[ "$(id -u)" -eq 0 ] || { err "必须 root 运行"; exit 1; }

sec "环境"
log "主机: $(hostname)  内核: $(uname -r)"
log "时间: $(date '+%F %T %Z')  模式: ${MODE}"
log "备份: ${BK}"

keyblob(){ printf '%s\n' "$1" | grep -oE '[A-Za-z0-9+/=]{40,}' | head -1; }
keyfp(){   printf '%s\n' "$1" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}'; }
is_bad(){
  local line="$1" blob fp c
  blob="$(keyblob "$line")"; fp="$(keyfp "$line")"
  [ -n "$blob" ] && [ "$blob" = "$BAD_BLOB" ] && return 0
  for c in "${BAD_FPS[@]}"; do [ -n "$fp" ] && [ "$fp" = "$c" ] && return 0; done
  for c in "${BAD_CMTS[@]}"; do case "$line" in *"$c"*) return 0;; esac; done
  return 1
}
is_keep(){
  local line="$1" blob k
  [ -z "$KEEP_FILE" ] && return 1
  blob="$(keyblob "$line")"; [ -z "$blob" ] && return 1
  while IFS= read -r k; do
    case "$k" in ''|\#*) continue;; esac
    [ "$(keyblob "$k")" = "$blob" ] && return 0
  done < "$KEEP_FILE"
  return 1
}

# ============ 1. 收集所有 authorized_keys ============
sec "1. 扫描授权密钥文件"
mapfile -t FILES < <(
  { find / -xdev \( -name authorized_keys -o -name authorized_keys2 \) -type f 2>/dev/null;
    ls -1 /etc/ssh/authorized_keys* 2>/dev/null; } | sort -u
)
if [ "${#FILES[@]}" -eq 0 ]; then warn "未找到任何 authorized_keys 文件"; else
  for f in "${FILES[@]}"; do log "  $f  ($(stat -c '%y' "$f" | cut -c1-19), $(stat -c '%s' "$f") bytes, $(stat -c '%U:%a' "$f"))"; done
fi

# ============ 2. 逐文件体检 / 清理 ============
sec "2. 密钥明细与处理"
TOTAL_BAD=0
for f in "${FILES[@]}"; do
  [ -f "$f" ] || continue
  cp -a "$f" "${BK}/$(printf '%s' "$f" | tr '/' '_')" 2>/dev/null
  log "--- $f"
  idx=0
  while IFS= read -r line || [ -n "$line" ]; do
    idx=$((idx+1))
    case "$line" in ''|'#'*) continue;; esac
    fp="$(keyfp "$line")"; cm="$(printf '%s\n' "$line" | awk '{print $NF}')"
    tag='KEEP'; act=0
    if is_bad "$line"; then tag='MALICIOUS'; act=1; TOTAL_BAD=$((TOTAL_BAD+1))
    elif [ "$MODE" = 'strict' ]; then
      if is_keep "$line"; then tag='KEEP(白名单)'; else tag='UNKNOWN'; act=1; fi
    fi
    log "  [${tag}] fp=${fp:-无法解析} cmt=${cm}"
    printf '%s\n' "$line" >> "${BK}/keys-seen.txt"
    [ $act -eq 1 ] && printf '%s\n' "$line" >> "${BK}/keys-removed.txt"
  done < "$f"
done

if [ "$MODE" = 'check' ]; then
  sec "结果(只体检)"
  if [ "$TOTAL_BAD" -gt 0 ]; then err "发现 ${TOTAL_BAD} 条恶意密钥 —— 执行 ./ssh_cleanup.sh remove 清理"; else ok "未发现已知恶意密钥"; fi
  log "体检明细: ${BK}/keys-seen.txt"
  exit 0
fi

# ---- 真正写回 ----
if [ "$MODE" = 'remove' ] || [ "$MODE" = 'strict' ]; then
  sec "3. 写回清理结果"
  for f in "${FILES[@]}"; do
    [ -f "$f" ] || continue
    tmp="$(mktemp)"; kept=0; rm_n=0
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ''|'#'*) printf '%s\n' "$line" >>"$tmp"; continue;; esac
      drop=0
      is_bad "$line" && drop=1
      if [ "$MODE" = 'strict' ] && [ $drop -eq 0 ]; then is_keep "$line" || drop=1; fi
      if [ $drop -eq 1 ]; then rm_n=$((rm_n+1)); else printf '%s\n' "$line" >>"$tmp"; kept=$((kept+1)); fi
    done < "$f"
    if [ "$rm_n" -eq 0 ]; then log "  $f: 无需改动 (保留 $kept 条)"; rm -f "$tmp"; continue; fi
    owner="$(stat -c '%u:%g' "$f" 2>/dev/null)"; [ -z "$owner" ] && owner='0:0'
    chattr -i "$f" 2>/dev/null
    cat "$tmp" > "$f"; rm -f "$tmp"
    chown "$owner" "$f" 2>/dev/null
    chmod 600 "$f"
    ok "  $f: 删除 $rm_n 条, 保留 $kept 条"
  done
fi

# ============ 4. sshd 侧后门检查 ============
sec "4. sshd 配置后门检查"
CFG_HITS=0
check_cfg(){
  local pattern="$1" why="$2" hit
  hit="$(grep -rhE "^[[:space:]]*${pattern}" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null | grep -vE '^\s*#')"
  if [ -n "$hit" ]; then err "危险配置 ${why}:"; printf '%s\n' "$hit" | sed 's/^/     /' | tee -a "$LOG"; CFG_HITS=$((CFG_HITS+1)); fi
}
check_cfg 'AuthorizedKeysCommand' 'AuthorizedKeysCommand(可用外部命令塞钥匙)'
check_cfg 'TrustedUserCAKeys' 'TrustedUserCAKeys(CA 可签任意用户证书)'
check_cfg 'AuthorizedPrincipalsFile' 'AuthorizedPrincipalsFile'
check_cfg 'AuthorizedKeysFile' 'AuthorizedKeysFile 自定义路径(可能指向隐藏文件)'
check_cfg 'ForceCommand' 'ForceCommand'
check_cfg 'PermitRootLogin[[:space:]]+yes' 'PermitRootLogin yes'
check_cfg 'PasswordAuthentication[[:space:]]+yes' 'PasswordAuthentication yes'
[ $CFG_HITS -eq 0 ] && ok "sshd 配置未发现异常指令"

for p in /etc/ssh/sshrc /root/.ssh/rc /home/*/.ssh/rc /etc/pam.d/sshd; do
  [ -f "$p" ] || continue
  case "$p" in /etc/pam.d/sshd) continue;; esac
  [ -s "$p" ] && { warn "存在登录脚本 $p:"; sed 's/^/     /' "$p" | head -20 | tee -a "$LOG"; }
done
[ -f /root/.ssh/rc ] && cp -a /root/.ssh/rc "$BK/" 2>/dev/null

# ============ 5. 其它持久化快速排查 ============
sec "5. 其它持久化项(仅提示)"
print_if(){ local out; out="$(eval "$1" 2>/dev/null)"; [ -n "$out" ] && { warn "$2"; printf '%s\n' "$out" | sed 's/^/     /' | tee -a "$LOG"; }; }
print_if "crontab -l 2>/dev/null | grep -vE '^\s*(#|$)' | grep -vE 'e2scrub'" 'root crontab 非空'
print_if "grep -rhvE '^\s*(#|$)' /etc/cron.d/ 2>/dev/null | grep -v e2scrub" '/etc/cron.d 有自定义任务'
print_if "ls -1 /var/spool/cron/crontabs/ 2>/dev/null" '存在用户 crontab'
print_if "cat /etc/ld.so.preload 2>/dev/null" 'ld.so.preload 非空(用户态 rootkit)'
print_if "ls -1 /etc/systemd/system/*.service /usr/lib/systemd/system/*.service 2>/dev/null | xargs -r grep -lE 'ExecStart=.*(/tmp/|/dev/shm|/var/tmp)' 2>/dev/null" '服务从临时目录执行'
print_if "ps aux 2>/dev/null | grep -aiE 'xmrig|kinsing|kdevtmpfsi|kthreaddi|/tmp/[a-z]|/dev/shm/[a-z]' | grep -v grep" '可疑进程'
ok "第 5 节仅提示, 需人工确认是否为自己的程序"

# ============ 6. 在线会话 ============
sec "6. 在线 SSH 会话"
log "$(who 2>/dev/null || echo '无')"
OWN_IP="${SSH_CLIENT%% *}"; OWN_IP="${OWN_IP:-none}"
log "当前连接源 IP(不会踢): ${OWN_IP}"
if [ "$KILL_ONLINE" -eq 1 ]; then
  bad_pids=()
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    pid="$(printf '%s' "$line" | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)"
    peer="$(printf '%s' "$line" | awk '{print $4}')"
    ip="${peer%:*}"; ip="${ip##*[}"; ip="${ip%]}"
    [ -z "$pid" ] && continue
    case "$ip" in "$OWN_IP"|127.*|::1|'') continue;; esac
    keep=0
    for a in $ALLOW_IPS; do [ "$a" = "$ip" ] && keep=1; done
    [ $keep -eq 1 ] && continue
    bad_pids+=("${pid}:${ip}")
  done < <(ss -tnpH state established '( sport = :22 )' 2>/dev/null)
  if [ "${#bad_pids[@]}" -eq 0 ]; then ok "无需要踢除的会话"; else
    warn "将断开: ${bad_pids[*]}"
    if [ "$ASSUME_YES" -eq 1 ]; then
      for x in "${bad_pids[@]}"; do kill -9 "${x%%:*}" 2>/dev/null && ok "已断开 pid ${x%%:*} (${x##*:})"; done
    else warn "已跳过(需 -y 确认)"; fi
  fi
else
  warn "未踢除在线会话(加 --kill-online 启用); 未被踢掉的会话即使删了钥匙依然在线"
fi

# ============ 7. 加固 ============
if [ "$HARDEN" -eq 1 ]; then
  sec "7. sshd 加固"
  REMAIN=0
  for f in "${FILES[@]}"; do [ -f "$f" ] && REMAIN=$((REMAIN + $(grep -cvE '^\s*(#|$)' "$f" 2>/dev/null || echo 0))); done
  if [ "${REMAIN:-0}" -eq 0 ]; then
    err "当前没有任何授权公钥, 禁用密码登录会让你无法登录 —— 已跳过加固"
    err "先把自己的公钥写进 /root/.ssh/authorized_keys 再执行 --harden"
  else
    cp -a /etc/ssh/sshd_config "$BK/sshd_config.bak"
    cat > /etc/ssh/sshd_config.d/99-hardening.conf <<'EOF'
# added by ssh_cleanup.sh
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
X11Forwarding no
AllowAgentForwarding no
EOF
    if sshd -t 2>>"$LOG"; then
      systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || service ssh reload 2>/dev/null
      ok "已加固: 禁密码登录 / 禁 root 密码登录 / MaxAuthTries 3"
      warn "确认能用自己的钥匙登录后再关当前窗口!"
    else
      rm -f /etc/ssh/sshd_config.d/99-hardening.conf
      err "sshd 配置校验失败, 已回滚"
    fi
  fi
fi

# ============ 8. 结果核对 ============
sec "8. 清理后现状"
LEFT_BAD=0
for f in "${FILES[@]}"; do
  [ -f "$f" ] || continue
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue;; esac
    n=$((n+1)); is_bad "$line" && { LEFT_BAD=$((LEFT_BAD+1)); err "残留恶意密钥: $f"; }
    log "  $(keyfp "$line")"
  done < "$f"
  log "  $f -> 共 $n 条"
done
[ "$LEFT_BAD" -eq 0 ] && ok "恶意密钥已清除" || err "仍有 ${LEFT_BAD} 条残留, 请手工检查"

sec "下一步(务必执行)"
cat <<'EOF'
1) 立刻改 root 密码:  passwd  (旧密码已在聊天/日志中暴露, 视为已泄露)
2) 换掉面板/服务里保存的所有密码与 API Key: sing-box uris、monitor 面板、cloud-init 里的账号
3) 攻击者今天 09:54 注入密钥、13:25 用该密钥成功登录过 => 已有 root 执行能力
   建议直接重装系统, 只清理密钥不保证干净
4) 22 端口不要裸奔公网: 换高端口 / 只放行自己的 IP / 装 fail2ban
   本机 14 天内已遭 18405 次暴力破解, 主要来自 77.83.39.0/24
5) 用本脚本在其它机器上复跑: ./ssh_cleanup.sh check
备份与日志: 
EOF
log "  $BK"
