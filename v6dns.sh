#!/usr/bin/env bash
# ==============================================================================
#  v6dns · 纯 IPv6 环境 DNS64 / NAT64 管理器          v2.0
#  目标平台：Debian 11/12 · Ubuntu 20.04/22.04/24.04（其它发行版未测试）
#
#  相比 v1 修复的问题：
#   1. 不再用 ping6 判断 DNS 可用性
#      —— ping 通只说明 ICMP 可达，与"能不能做 DNS64 / 有没有 NAT64 网关"无关，
#         且大量 DNS 服务器禁 ICMP，会把好节点误判为不可用。
#   2. 纯 V6 环境下绝不再混入不带 NAT64 网关的公共 DNS
#      —— v1 会把 2001:4860:4860::8888 / 2606:4700:4700::1111 无条件追加进
#         resolv.conf，这两个只做递归、不做 DNS64，也不配 NAT64 网关。
#         一旦 glibc 轮询到它们，纯 v4 域名直接解析失败或返回不可路由前缀。
#   3. 每个节点做三级真实验证：DNS 响应 → DNS64 合成 → NAT64 实际转发
#   4. 写入前备份，写入后复验，失败自动回滚
#   5. 补上 options timeout/attempts，避免坏节点造成数十秒阻塞
#
#  用法：
#    ./v6dns.sh            显示面板（交互）
#    ./v6dns.sh apply      自动优选并应用（适合 cron）
#    ./v6dns.sh list       只打印当前状态，不进入交互
#    ./v6dns.sh restore    恢复装脚本前的 resolv.conf
# ==============================================================================

# 用 sh 调用时自动转到 bash（dash 不支持下面用到的数组/mapfile）
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi

set -o pipefail

VERSION="2.0"
STATE_DIR="/etc/v6dns"
LOG_FILE="/var/log/v6dns.log"
RESOLV="/etc/resolv.conf"
BACKUP="$STATE_DIR/resolv.conf.orig"
CACHE="$STATE_DIR/probe.cache"

# ------------------------------------------------------------------------------
# 公开 DNS64 + NAT64 节点表
# 来源：nat64.xyz 官方清单（2026-11 核对），均为"自带 NAT64 网关"的 DNS64
# 格式： DNS地址 | 运营商 | 地区 | NAT64前缀
# ------------------------------------------------------------------------------
NODES=(
  "2602:fc59:b0:9e::64|ZTVI|US-Fremont|2602:fc59:b0:64::/96"
  "2602:fc59:11:1::64|ZTVI|US-Chicago|2602:fc59:11:64::/96"
  "2001:67c:2960::64|level66|DE-Anycast|2001:67c:2960:6464::/96"
  "2001:67c:2960::6464|level66|DE-Anycast|2001:67c:2960:6464::/96"
  "2a00:1098:2b::1|Kasper|DE-Nuernberg|2a00:1098:2b::/96"
  "2a00:1098:2c::1|Kasper|UK-London|2a00:1098:2c:1::/96"
  "2a01:4f8:c2c:123f::1|Kasper|FI-Helsinki|2a01:4f8:c2c:123f:64::/96"
  "2a01:4f9:c010:3f02::1|Kasper|DE-Hetzner|2a01:4f9:c010:3f02:64::/96"
  "2001:67c:2b0::4|Trex|FI-Tampere|2001:67c:2b0:db32:0:1::/96"
  "2001:67c:2b0::6|Trex|FI-Tampere|2001:67c:2b0:db32:0:1::/96"
)

# NAT64 端到端探测目标：必须是"只有 A 记录、没有 AAAA"的域名，
# 这样 DNS64 才会合成地址，测出来才是真正的 NAT64 转发能力。
PROBES=(
  "captive.apple.com|/hotspot-detect.html"
  "www.msftconnecttest.com|/connecttest.txt"
  "api.github.com|/"
)

# ------------------------------------------------------------------------------
# 颜色
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
  R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; B=$'\033[36m'
  M=$'\033[35m'; D=$'\033[2m'; BD=$'\033[1m'; N=$'\033[0m'
else
  R=''; G=''; Y=''; B=''; M=''; D=''; BD=''; N=''
fi

log() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE" 2>/dev/null
}

die() { printf '%s%s%s\n' "$R" "$1" "$N"; exit 1; }

# ------------------------------------------------------------------------------
# 依赖
# ------------------------------------------------------------------------------
ensure_deps() {
  local c missing=()
  for c in dig curl; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  ((${#missing[@]} == 0)) && return 0

  bootstrap_dns
  printf '%s缺少命令:%s %s  正在安装...\n' "$Y" "$N" "${missing[*]}"
  command -v apt-get >/dev/null 2>&1 \
    || die "未找到 apt-get，本脚本只支持 Debian/Ubuntu"

  DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1
  # Debian 12+ / Ubuntu 22.04+ 的包名是 bind9-dnsutils，旧版本叫 dnsutils
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq bind9-dnsutils curl >/dev/null 2>&1 \
    || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq dnsutils curl >/dev/null 2>&1

  for c in dig curl; do
    command -v "$c" >/dev/null 2>&1 || die "仍缺少 $c，请执行: apt install -y bind9-dnsutils curl"
  done
}

# resolv.conf 是空的（裸镜像常见）时 apt 连不上，先塞两个节点做引导
bootstrap_dns() {
  local cur
  cur=$(current_ns | head -n1)
  [[ -n "$cur" ]] && return 0
  mkdir -p "$STATE_DIR" 2>/dev/null
  [[ -L "$RESOLV" ]] && rm -f "$RESOLV"
  printf 'nameserver %s\nnameserver %s\noptions timeout:2 attempts:2\n' \
    "2602:fc59:b0:9e::64" "2602:fc59:11:1::64" >"$RESOLV" 2>/dev/null
  log "resolv.conf 为空，已写入引导 DNS 以完成依赖安装"
}

# ------------------------------------------------------------------------------
# 基础检测
# ------------------------------------------------------------------------------
detect_stack() {
  local v4=false v6=false
  ip -4 route show default 2>/dev/null | grep -q . && v4=true
  ip -6 route show default 2>/dev/null | grep -q . && v6=true
  if $v4 && $v6; then echo "dual"
  elif $v6; then echo "ipv6"
  elif $v4; then echo "ipv4"
  else echo "none"; fi
}

local_v6() {
  ip -6 addr show scope global 2>/dev/null \
    | awk '/inet6/{print $2; exit}' | cut -d/ -f1
}

current_ns() {
  [[ -f "$RESOLV" ]] || return 0
  grep -E '^[[:space:]]*nameserver' "$RESOLV" 2>/dev/null | awk '{print $2}'
}

lock_state() {
  if lsattr "$RESOLV" 2>/dev/null | grep -q '^....i'; then echo locked
  else echo unlocked; fi
}

unlock_resolv() { chattr -i "$RESOLV" 2>/dev/null; return 0; }
lock_resolv()   { chattr +i "$RESOLV" 2>/dev/null; return 0; }

is_nat64_node() {
  local ip="$1" node
  for node in "${NODES[@]}"; do
    [[ "${node%%|*}" == "$ip" ]] && return 0
  done
  return 1
}

# ------------------------------------------------------------------------------
# 单节点探测：返回 alive|dns64|e2e|ms
#   alive  DNS 端口有任何响应
#   dns64  ipv4only.arpa 能合成出 AAAA，且不是 64:ff9b::/96
#   e2e    用合成地址真实跑通一次 HTTP，证明 NAT64 网关在转发
# ------------------------------------------------------------------------------
probe_one() {
  local dns="$1"
  local out aaaa t0 t1 ms rc_alive=0 rc_dns64=0 rc_e2e=0

  t0=$(date +%s%3N 2>/dev/null)
  out=$(dig +short +time=2 +tries=1 -t AAAA ipv4only.arpa "@$dns" 2>/dev/null | head -n1)
  t1=$(date +%s%3N 2>/dev/null)
  # busybox 的 date 不支持 %3N，会返回带字母的串，这里兜一下
  [[ "$t0" =~ ^[0-9]+$ ]] || t0=0
  [[ "$t1" =~ ^[0-9]+$ ]] || t1=0
  ms=$((t1 - t0))
  (( ms < 0 || ms > 60000 )) && ms=0

  if [[ -z "$out" ]]; then
    echo "0|0|0|$ms"
    return
  fi
  rc_alive=1
  aaaa="$out"

  # 64:ff9b::/96 是 IANA Well-Known 前缀，公网上不可路由：
  # 只做 DNS64 合成、没有任何网关会转流量，纯 V6 下用了必然连不上。
  if [[ "$aaaa" == 64:ff9b::* ]]; then
    echo "1|0|0|$ms"
    return
  fi
  rc_dns64=1

  local spec host path addr code
  for spec in "${PROBES[@]}"; do
    host="${spec%%|*}"
    path="${spec#*|}"
    addr=$(dig +short +time=2 +tries=1 -t AAAA "$host" "@$dns" 2>/dev/null | head -n1)
    [[ -z "$addr" ]] && continue
    code=$(curl -s -o /dev/null -w '%{http_code}' --noproxy '*' \
            --max-time 6 --resolve "$host:80:[$addr]" \
            "http://$host$path" 2>/dev/null)
    if [[ "$code" =~ ^(200|204|30[0-9])$ ]]; then
      rc_e2e=1
      break
    fi
  done

  echo "$rc_alive|$rc_dns64|$rc_e2e|$ms"
}

# 并行探测全部节点，结果写入 CACHE
probe_all() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  local i=0 dns
  for node in "${NODES[@]}"; do
    dns="${node%%|*}"
    ( probe_one "$dns" >"$STATE_DIR/.probe.$i" 2>/dev/null ) &
    i=$((i + 1))
  done
  wait

  : >"$CACHE"
  local r
  for ((i = 0; i < ${#NODES[@]}; i++)); do
    r=$(cat "$STATE_DIR/.probe.$i" 2>/dev/null)
    [[ -z "$r" ]] && r="0|0|0|0"
    printf '%s|%s\n' "$i" "$r"
  done | sort -t'|' -k4,4nr -k5,5n >"$CACHE"

  rm -f "$STATE_DIR"/.probe.* 2>/dev/null
  log "探测完成"
}

# 取某节点结果字段：result_of <index> -> alive|dns64|e2e|ms
result_of() {
  [[ -f "$CACHE" ]] || { echo "0|0|0|0"; return; }
  awk -F'|' -v want="$1" '$1==want {print $2"|"$3"|"$4"|"$5; exit}' "$CACHE" 2>/dev/null
}

node_field() {  # node_field <index> <field 2..4>
  local n="${NODES[$1]}"
  case "$2" in
    1) echo "${n%%|*}" ;;
    2) local t="${n#*|}"; echo "${t%%|*}" ;;
    3) local t="${n#*|*|}"; echo "${t%%|*}" ;;
    4) echo "${n##*|}" ;;
  esac
}

# ------------------------------------------------------------------------------
# 应用 / 恢复
# ------------------------------------------------------------------------------
apply_dns() {
  local -a list=("$@")
  ((${#list[@]} > 0)) || { printf '%s没有可用节点，未做任何修改%s\n' "$R" "$N"; return 1; }

  mkdir -p "$STATE_DIR" 2>/dev/null

  # 只在第一次改动前备份原始文件
  if [[ ! -f "$BACKUP" ]]; then
    if cp -L "$RESOLV" "$BACKUP" 2>/dev/null; then
      log "已备份原始 resolv.conf -> $BACKUP"
    else
      log "警告：备份原始 resolv.conf 失败"
    fi
  fi

  unlock_resolv

  # systemd-resolved 托管时 /etc/resolv.conf 是符号链接，
  # 直接往里写会落到 /run 里（重启即丢），必须换成实体文件
  if [[ -L "$RESOLV" ]]; then
    local tgt
    tgt=$(readlink -f "$RESOLV" 2>/dev/null)
    printf '%s\n' "$tgt" >"$STATE_DIR/orig.resolv.target" 2>/dev/null
    log "resolv.conf 是符号链接 -> ${tgt:-未知}，改为实体文件"
    rm -f "$RESOLV"
  fi

  {
    printf '# managed by v6dns.sh v%s  %s\n' "$VERSION" "$(date '+%F %T')"
    local d
    for d in "${list[@]}"; do printf 'nameserver %s\n' "$d"; done
    printf 'options timeout:2 attempts:2 single-request-reopen\n'
  } >"$RESOLV"

  # 写入后立刻复验，失败就回滚，避免把机器搞到没 DNS 可用
  local chk
  chk=$(dig +short +time=3 +tries=1 -t AAAA ipv4only.arpa 2>/dev/null | head -n1)
  if [[ -z "$chk" ]]; then
    log "复验失败，自动回滚"
    printf '%s写入后复验失败，已回滚%s\n' "$R" "$N"
    restore_dns
    return 1
  fi

  log "已应用 DNS: ${list[*]}"
  return 0
}

restore_dns() {
  if [[ ! -f "$BACKUP" ]]; then
    printf '%s未找到备份（%s）%s\n' "$R" "$BACKUP" "$N"
    return 1
  fi
  unlock_resolv
  [[ -L "$RESOLV" ]] && rm -f "$RESOLV"
  cp -f "$BACKUP" "$RESOLV" && log "已从备份恢复 resolv.conf"
  printf '%s已恢复原始 resolv.conf%s\n' "$G" "$N"
}

# 自动优选：在 e2e 通过的节点里，按延迟取前两个，且尽量不同运营商
auto_pick() {
  local -a picks=() ops=()
  local idx res alive dns64 e2e ms op
  while IFS= read -r line; do
    idx="${line%%|*}"
    res="${line#*|}"
    IFS='|' read -r alive dns64 e2e ms <<<"$res"
    [[ "$e2e" == "1" ]] || continue
    op=$(node_field "$idx" 2)
    # 同一运营商只取一个，保证有冗余
    [[ " ${ops[*]:-} " == *" $op "* ]] && continue
    picks+=("$(node_field "$idx" 1)")
    ops+=("$op")
    ((${#picks[@]} >= 2)) && break
  done <"$CACHE"

  # 只有一个合格节点时也要能用
  ((${#picks[@]} > 0)) || return 1
  apply_dns "${picks[@]}"
}

# ------------------------------------------------------------------------------
# 面板
# ------------------------------------------------------------------------------
section() { printf '\n  %s▎%s %s%s%s\n' "$B" "$N" "$BD" "$1" "$N"; }
kv()      { printf '    %s  %s\n' "$1" "$2"; }
hr()      { printf '  %s────────────────────────────────────────────────────────────────%s\n' "$D" "$N"; }

render_panel() {
  clear 2>/dev/null || printf '\033[2J\033[H'

  printf '\n  %s▌%s %sv6dns%s %s·%s 纯 IPv6 DNS64 / NAT64 管理器  %sv%s%s\n' \
    "$B" "$N" "$BD" "$N" "$D" "$N" "$D" "$VERSION" "$N"
  hr

  # --- 网络环境 ---
  section "网络环境"
  local stack addr desc
  stack=$(detect_stack)
  addr=$(local_v6)
  case "$stack" in
    ipv6) desc="${G}纯 IPv6（ipv6-only）${N}" ;;
    dual) desc="${G}双栈（IPv4 + IPv6）${N}" ;;
    ipv4) desc="${Y}纯 IPv4（无需 DNS64）${N}" ;;
    *)    desc="${R}未检测到默认路由${N}" ;;
  esac
  kv "网络类型" "$desc"
  kv "本机地址" "${addr:-—}"
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    kv "DNS 管理" "systemd-resolved ${Y}(会覆盖 resolv.conf)${N}"
  else
    kv "DNS 管理" "/etc/resolv.conf 直写"
  fi

  # --- 当前配置 ---
  section "当前 resolv.conf"
  local ls_state ns_bad=0 ns_line
  ls_state=$(lock_state)
  if [[ "$ls_state" == locked ]]; then
    kv "文件状态" "${Y}已锁定（chattr +i）${N}"
  else
    kv "文件状态" "正常（可写）"
  fi

  local -a cur=()
  mapfile -t cur < <(current_ns)
  if ((${#cur[@]} == 0)); then
    kv "nameserver" "${R}（空）${N}"
  else
    local i=0
    for ns_line in "${cur[@]}"; do
      if is_nat64_node "$ns_line"; then
        printf '    %-14s%s✓%s %s\n' "nameserver $((i + 1))" "$G" "$N" "$ns_line"
      else
        printf '    %-14s%s✗%s %s  %s← 不带 NAT64 网关%s\n' \
          "nameserver $((i + 1))" "$R" "$N" "$ns_line" "$R" "$N"
        ns_bad=$((ns_bad + 1))
      fi
      i=$((i + 1))
    done
  fi

  # --- 节点实测 ---
  section "节点实测"
  if [[ ! -f "$CACHE" ]]; then
    printf '    %s尚未实测，按 [2] 开始检测%s\n' "$D" "$N"
  else
    printf '    %s左侧✓ = DNS64 合成正常    右侧✓ = NAT64 端到端转发成功%s\n' "$D" "$N"
    printf '\n'
    local line idx res alive dns64 e2e ms mark_d mark_n mark_ms op area color ok_ct=0 total=0
    while IFS= read -r line; do
      idx="${line%%|*}"
      res="${line#*|}"
      IFS='|' read -r alive dns64 e2e ms <<<"$res"
      total=$((total + 1))

      [[ "$dns64" == "1" ]] && mark_d="${G}✓${N}" || mark_d="${R}✗${N}"
      if [[ "$e2e" == "1" ]]; then
        mark_n="${G}✓${N}"; ok_ct=$((ok_ct + 1)); color="$G"
      else
        mark_n="${R}✗${N}"; color="$D"
      fi
      if [[ "$ms" == "0" ]]; then mark_ms="—"; else mark_ms="$ms"; fi

      op=$(node_field "$idx" 2)
      area=$(node_field "$idx" 3)

      printf '    %s%-24s%s %6sms   %b %b   %s%s · %s%s\n' \
        "$color" "$(node_field "$idx" 1)" "$N" "$mark_ms" "$mark_d" "$mark_n" "$D" "$op" "$area" "$N"
    done <"$CACHE"
    hr
    printf '    NAT64 可用 %s%d%s / %d 个\n' "$G" "$ok_ct" "$N" "$total"
  fi

  # --- 健康结论 ---
  section "结论"
  case "$stack" in
    ipv6)
      if (( ns_bad > 0 )); then
        printf '    %s⚠ resolv.conf 里有 %d 条不带 NAT64 网关的 DNS%s\n' "$Y" "$ns_bad" "$N"
        printf '      glibc 轮询到它们时，纯 v4 域名会解析失败或拿到不可路由前缀。\n'
        printf '      建议按 %s[1]%s 用实测通过的节点重写。\n' "$B" "$N"
      elif ((${#cur[@]} == 0)); then
        printf '    %s⚠ resolv.conf 里没有 nameserver%s\n' "$Y" "$N"
      else
        printf '    %s✓ 当前 DNS 均为自带 NAT64 网关的 DNS64 节点%s\n' "$G" "$N"
      fi
      ;;
    dual)
      printf '    双栈环境，IPv4 可直连，DNS64 不是必需的。\n'
      printf '    若要加固 v6 优先策略，可仍按 %s[1]%s 应用。\n' "$B" "$N"
      ;;
    ipv4)
      printf '    纯 IPv4 环境，本机没有 IPv6 出口，DNS64 无意义。\n'
      ;;
    *)
      printf '    %s未检测到默认路由，请先确认网络已连通。%s\n' "$R" "$N"
      ;;
  esac

  printf '\n'
  printf '    %s[1]%s 自动优选并应用   %s[2]%s 重新实测   %s[3]%s 手动指定\n' "$B" "$N" "$B" "$N" "$B" "$N"
  printf '    %s[4]%s 恢复备份         %s[5]%s 锁定/解锁  %s[6]%s 查看日志   %s[0]%s 退出\n' "$B" "$N" "$B" "$N" "$B" "$N" "$B" "$N"
  printf '\n'
}

manual_select() {
  local idx res alive dns64 e2e ms pick
  printf '\n  输入节点编号（见上表顺序，用空格分隔，留空取消）:\n  > '
  read -r pick || return 1
  [[ -z "$pick" ]] && return 1

  local -a chosen=()
  local n
  for n in $pick; do
    # 用户看到的是表格行号（1 起），映射回真实索引
    idx=$(awk -F'|' -v ln="$n" 'NR==ln{print $1; exit}' "$CACHE")
    [[ -z "$idx" ]] && { printf '  %s无效编号: %s%s\n' "$R" "$n" "$N"; continue; }
    res=$(result_of "$idx")
    IFS='|' read -r alive dns64 e2e ms <<<"$res"
    if [[ "$dns64" != "1" ]]; then
      printf '  %s跳过 %s：不具备 DNS64 能力%s\n' "$Y" "$(node_field "$idx" 1)" "$N"
      continue
    fi
    chosen+=("$(node_field "$idx" 1)")
  done

  ((${#chosen[@]} > 0)) || { printf '  未选择有效节点\n'; return 1; }
  apply_dns "${chosen[@]}" && printf '  %s✓ 已应用%s\n' "$G" "$N"
  sleep 1
}

interactive() {
  local choice
  [[ -f "$CACHE" ]] || probe_all
  while true; do
    render_panel
    printf '  选择: '
    read -r choice || exit 0
    case "$choice" in
      1)
        printf '\n  正在按实测结果优选...\n'
        if auto_pick; then
          printf '  %s✓ 已写入 resolv.conf%s\n' "$G" "$N"
        else
          printf '  %s✗ 没有 NAT64 端到端可达的节点，未做修改%s\n' "$R" "$N"
        fi
        sleep 1
        ;;
      2)
        printf '\n  正在并行实测 %d 个节点...\n' "${#NODES[@]}"
        probe_all
        ;;
      3)
        manual_select
        ;;
      4)
        restore_dns
        sleep 1
        ;;
      5)
        if [[ "$(lock_state)" == locked ]]; then
          unlock_resolv && printf '  %s✓ 已解锁%s\n' "$G" "$N"
        else
          lock_resolv && printf '  %s✓ 已锁定（注意：可能导致 DHCP/cloud-init 无法改写）%s\n' "$Y" "$N"
        fi
        sleep 1
        ;;
      6)
        if [[ -f "$LOG_FILE" ]]; then
          clear 2>/dev/null
          printf '\n  %s最近 40 条日志%s\n' "$BD" "$N"
          hr
          tail -n 40 "$LOG_FILE"
          printf '\n  按 Enter 返回...'
          read -r _ || true
        else
          printf '  %s日志文件不存在%s\n' "$Y" "$N"
          sleep 1
        fi
        ;;
      0|q|Q)
        printf '  已退出。\n'
        exit 0
        ;;
      *)
        ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# 入口
# ------------------------------------------------------------------------------
main() {
  local action="${1:-panel}"

  case "$action" in
    -h|--help|help)
      sed -n '2,30p' "$0"; exit 0 ;;
    --version)
      echo "v6dns.sh $VERSION"; exit 0 ;;
  esac

  [[ $EUID -eq 0 ]] || die "请以 root 运行（需要修改 /etc/resolv.conf）"

  ensure_deps

  case "$action" in
    panel)   interactive ;;
    apply)
      probe_all
      auto_pick && printf '%s✓ 已应用%s\n' "$G" "$N" || { printf '%s✗ 无可用节点%s\n' "$R" "$N"; exit 1; }
      ;;
    list)
      [[ -f "$CACHE" ]] || probe_all
      render_panel
      ;;
    restore) restore_dns ;;
    *) die "未知参数: $action（可用: panel | apply | list | restore）" ;;
  esac
}

main "$@"
