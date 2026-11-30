#!/usr/bin/env bash
# warp-v6only.sh —— 给纯 IPv6 主机套一个 WARP IPv4 出口
# v2.6.1 | Linux + systemd + bash
#
# 铁律：绝不碰 IPv6。
#   隧道只收 0.0.0.0/0；配置里没有 DNS 键，不会改写 /etc/resolv.conf；
#   只有在 IPv6 确认可用之后才动隧道，不通就整体回滚。
#
# 用法： sudo warp            # 打开管理面板
#        sudo warp install    # 命令行用法
#
# v2.6.0 修复（重启后不自启）：
#   1. 脚本固化到 /usr/local/sbin/warp-v6only，unit 不再引用 /tmp 或家目录里的临时副本
#   2. unit 加 Restart=on-failure + StartLimitIntervalSec=0，失败会自己重试而不是停在 failed
#   3. 新增看门狗 timer（每 2 分钟 ensure），oneshot 停在 active 也不再代表"隧道真的在跑"
#   4. 开机先等 IPv6 就绪（最多 120s）再拉起，避免把 IPv4 打进死隧道
#   5. 出口长时间不通自动重新注册设备（换新密钥/新 IP），不需要人工重装
#   6. 修掉 ExecStartPost 里 $SELF 被 systemd 展开成空串、自检从未执行的 bug
# v2.6.1 修复：
#   systemctl is-enabled/is-active 只认 unit 名，传绝对路径会失败，
#   导致 autostart 明明成功却报"自启状态异常"（假警报）
set -euo pipefail
umask 077

VERSION='2.6.1'
SELF=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")

IFACE='warp'
WG_DIR='/etc/wireguard'
CONF="$WG_DIR/${IFACE}.conf"
ACC="$WG_DIR/warp-account.json"
SVC='/etc/systemd/system/warp-v6only.service'
WD_SVC='/etc/systemd/system/warp-v6only-watchdog.service'
WD_TMR='/etc/systemd/system/warp-v6only-watchdog.timer'
# systemctl is-enabled / is-active 只认 unit 名，传绝对路径会直接失败（老版本踩过）
SVC_NAME='warp-v6only.service'
WD_SVC_NAME='warp-v6only-watchdog.service'
WD_TMR_NAME='warp-v6only-watchdog.timer'
BIN_LINK='/usr/local/bin/warp'
SELF_PIN='/usr/local/sbin/warp-v6only'
LOCK='/run/warp-v6only.lock'

FAIL_FILE="$WG_DIR/warp-fail"
REG_TS="$WG_DIR/warp-last-reg"

REG_BASE='https://api.cloudflareclient.com/v0a2158'
REG_URL="$REG_BASE/reg"
TRACE_URL='https://www.cloudflare.com/cdn-cgi/trace'
UA='okhttp/3.12.1'
CF_VER='a-6.10-2158'
WARP_PORT='2408'
GITHUB_PROXY=('https://v6.gh-proxy.org/' 'https://gh-proxy.com/')

# 重注册节流：同一台机 30 分钟内最多一次，避免设备列表被刷爆
REG_COOLDOWN=1800
# 开机等待 IPv6 的上限；超过就交还给看门狗，不硬拉隧道
BOOT_V6_WAIT=120

INSTALL_OK=0

# ---------------------------------------------------------------- 输出与工具

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  _G=$'\033[32m' _Y=$'\033[33m' _R=$'\033[31m' _B=$'\033[1m' _Z=$'\033[0m'
else
  _G='' _Y='' _R='' _B='' _Z=''
fi
log()  { printf '%s[+]%s %s\n' "$_G" "$_Z" "$*"; }
warn() { printf '%s[!]%s %s\n' "$_Y" "$_Z" "$*"; }
die()  { printf '%s[x]%s %s\n' "$_R" "$_Z" "$*" >&2; exit 1; }

has()        { command -v "$1" >/dev/null 2>&1; }
root_check() { if [ "$(id -u)" -ne 0 ]; then die '需要 root 权限，请用 sudo 运行'; fi; }

# 互斥：systemd 的 oneshot 和看门狗 timer 可能同时醒，手工命令也会插进来
lock_take() {
  has flock || return 0
  exec 9>"$LOCK" 2>/dev/null || return 0
  if ! flock -n 9; then
    warn '已有 warp 任务在运行，本次跳过'
    exit 0
  fi
}

# -------------------------------------------------------------- 状态小文件

_num() {  # 读一个只允许数字的状态文件，非法值一律当 0
  local v='0'
  if [ -f "$1" ]; then v=$(cat "$1" 2>/dev/null || printf '0'); fi
  case "$v" in ''|*[!0-9]*) v=0 ;; esac
  printf '%s' "$v"
}

fail_count() { _num "$FAIL_FILE"; }
bump_fail()  { local n; n=$(( $(fail_count) + 1 )); [ "$n" -gt 99 ] && n=99; printf '%s' "$n" > "$FAIL_FILE"; }
reset_fail() { rm -f "$FAIL_FILE"; }

# -------------------------------------------------------------- IPv6 探活
# 唯一判据：IPv6 能不能出网。安装、开机、自愈都靠它兜底。
# 开机早期 DNS 往往还没就绪，所以第一次失败后再用字面量 IPv6 直连一次，
# 避免"其实 v6 通、只是解析不出来"造成的误判。

v6_alive() {
  curl -6 -fsS --connect-timeout 5 --max-time 10 -o /dev/null "$TRACE_URL" 2>/dev/null && return 0
  curl -6 -kfsS --connect-timeout 5 --max-time 10 -o /dev/null \
    -H 'accept: application/dns-json' \
    'https://[2606:4700:4700::1111]/dns-query?name=one.one.one.one&type=A' 2>/dev/null
}

wait_v6() {  # $1=最长等待秒数
  local deadline
  deadline=$(( $(date +%s) + ${1:-60} ))
  while :; do
    if v6_alive; then return 0; fi
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep 3
  done
}

require_v6_inet() {
  if ! wait_v6 20; then
    die '本机 IPv6 不通（curl -6 失败），先修好 IPv6/DNS 再装'
  fi
  log 'IPv6 出网正常'
}

# ------------------------------------------------------------------ 依赖

ensure_deps() {
  local c missing=()

  for c in curl python3 ip wg wg-quick; do
    if ! has "$c"; then missing+=("$c"); fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then return 0; fi

  warn "缺少工具: ${missing[*]}，尝试用系统包管理器安装"
  if has apt-get; then
    apt-get update -qq &&
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        wireguard-tools curl python3 iproute2
  elif has dnf; then
    dnf install -y wireguard-tools curl python3 iproute2
  elif has yum; then
    yum install -y wireguard-tools curl python3 iproute2
  elif has apk; then
    apk add --no-cache wireguard-tools curl python3 iproute2
  else
    die '未识别的包管理器，请手工安装 wireguard-tools curl python3 iproute2'
  fi || die '依赖安装失败，先检查 IPv6 软件源/DNS 再重试'

  for c in curl python3 ip wg wg-quick; do
    if ! has "$c"; then die "仍缺少依赖: $c"; fi
  done
}

# ------------------------------------------------------------ 注册 Cloudflare
# 每次注册现场生成密钥并匿名注册一台设备，不共享、不复用。
# 重新注册是有代价的（新设备 + 新出口 IP），所以由调用方控制频率。

rand_alnum() {  # $1=长度；避开 tr|head 的 SIGPIPE，pipefail 下也安全
  local n="$1" pool
  pool=$(head -c 1024 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
  printf '%s' "${pool:0:n}"
}

acc_get() {  # $1=账号文件里的点号路径
  python3 - "$ACC" "$1" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
v = d
for part in sys.argv[2].split('.'):
    if not isinstance(v, dict):
        v = ''
        break
    v = v.get(part, '')
print(v if isinstance(v, (str, int, float)) else '')
PY
}

reg_account() {
  local priv pub iid fcm ts body resp http tmp id token

  priv=$(wg genkey) || die 'wg genkey 失败'
  pub=$(printf '%s' "$priv" | wg pubkey) || die 'wg pubkey 失败'
  iid=$(rand_alnum 22)
  if [ "${#iid}" -ne 22 ]; then die '生成 install_id 失败'; fi
  fcm="${iid}:APA91b$(rand_alnum 134)"
  ts=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)

  body=$(python3 - "$pub" "$iid" "$fcm" "$ts" <<'PY'
import json, sys
pub, iid, fcm, ts = sys.argv[1:5]
print(json.dumps({
    "key": pub, "install_id": iid, "fcm_token": fcm, "tos": ts,
    "model": "PC", "serial_number": iid, "locale": "en-US",
}))
PY
)

  log '正在通过 IPv6 注册 WARP 设备'
  resp=$(curl -sS -6 --connect-timeout 10 --max-time 30 \
      -X POST "$REG_URL" \
      -H "User-Agent: $UA" \
      -H "CF-Client-Version: $CF_VER" \
      -H 'Content-Type: application/json' \
      --data "$body" \
      -w '\n%{http_code}' 2>/dev/null) || die '注册请求失败（网络/DNS）'

  http=${resp##*$'\n'}
  resp=${resp%$'\n'*}
  case "$http" in
    200|201) ;;
    *) die "注册被拒: HTTP ${http:-none} $(printf '%s' "$resp" | head -c 200)" ;;
  esac

  # 响应走临时文件：绝不能把数据管道喂给用 heredoc 提供源码的解释器，
  # 那样 stdin 会被 heredoc 顶掉，json.load 直接读到 EOF。
  tmp=$(mktemp)
  printf '%s' "$resp" > "$tmp"
  if ! python3 - "$tmp" "$ACC" "$priv" <<'PY'
import json, os, sys, base64

src, dst, priv = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(src))
d['private_key'] = priv

cid = (d.get('config') or {}).get('client_id') or ''
if cid:
    try:
        d['reserved'] = list(base64.urlsafe_b64decode(cid + '=' * (-len(cid) % 4)))
    except Exception:
        d['reserved'] = []
    # reserved 只当元数据留着，绝不写进 wg 配置：
    # wg setconf 遇到未知键会报 "Line unrecognized"，wg-quick 随即中断。

out = dst + '.tmp'
with open(out, 'w') as f:
    json.dump(d, f, separators=(',', ':'))
os.replace(out, dst)
PY
  then
    rm -f "$tmp"
    die '账号数据处理失败'
  fi
  rm -f "$tmp"

  id=$(acc_get id) || die '账号文件无法解析'
  token=$(acc_get token) || die '账号文件无法解析'
  if [ -z "$id" ] || [ -z "$token" ]; then die '注册响应里没有 id/token'; fi

  log '正在为新设备开启 WARP'
  http=$(curl -sS -6 --max-time 20 -o /dev/null -w '%{http_code}' \
      -X PATCH "$REG_BASE/reg/$id" \
      -H "User-Agent: $UA" \
      -H "CF-Client-Version: $CF_VER" \
      -H 'Content-Type: application/json' \
      -H "Authorization: Bearer $token" \
      --data '{"warp_enabled":true}' 2>/dev/null) || die 'PATCH 请求失败（网络）'
  if [ "$http" != '200' ]; then
    rm -f "$ACC"
    die "开启 WARP 失败: HTTP ${http:-none}"
  fi
  log "账号就绪（$(acc_get config.interface.addresses.v4)）"
}

deregister() {
  local id token http
  if [ ! -f "$ACC" ]; then return 0; fi
  id=$(acc_get id || true)
  token=$(acc_get token || true)
  if [ -z "${id:-}" ] || [ -z "${token:-}" ]; then
    warn '账号文件里没有 id/token，跳过设备注销'
    return 0
  fi
  log '正在注销 Cloudflare 设备'
  http=$(curl -sS -6 --max-time 20 -o /dev/null -w '%{http_code}' \
      -X DELETE "$REG_BASE/reg/$id" \
      -H "User-Agent: $UA" \
      -H "CF-Client-Version: $CF_VER" \
      -H "Authorization: Bearer $token" 2>/dev/null || true)
  case "$http" in
    200|202|204) log '设备已注销' ;;
    *) warn "注销返回 HTTP ${http:-none}（设备可能残留在 Cloudflare 侧）" ;;
  esac
}

# 出口长期黑掉时换一台新设备：CF 侧注册失效、设备被清、密钥被拉黑都靠这个恢复。
reregister() {
  local now last age

  v6_alive || { warn 'IPv6 不通，无法重新注册'; return 1; }

  now=$(date +%s)
  last=$(_num "$REG_TS")
  if [ "$last" -ne 0 ]; then
    age=$(( now - last ))
    if [ "$age" -lt "$REG_COOLDOWN" ]; then
      warn "上次重新注册在 $(( age / 60 )) 分钟前，$(( (REG_COOLDOWN - age) / 60 )) 分钟内不再重试"
      return 1
    fi
  fi

  log '出口异常，重新注册设备（旧的直接丢弃）'
  wg_purge
  rm -f "$ACC"
  reg_account || return 1
  write_conf >/dev/null || return 1
  printf '%s' "$now" > "$REG_TS"
  reset_fail
  log '设备已重新注册'
}

# -------------------------------------------------------------- 生成配置

write_conf() {
  local ep
  ep=$(python3 - "$ACC" "$CONF" "$WARP_PORT" <<'PY'
import ipaddress, json, os, sys

acc, dst, default_port = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(acc))
cfg = d['config']
peer = cfg['peers'][0]
ep = peer.get('endpoint') or {}

def split_host_port(s):
    """Return (host, port|None): bare addr, [addr]:port, addr:port."""
    s = (s or '').strip()
    if not s:
        return None, None
    if s.startswith('['):
        try:
            host, rest = s[1:].split(']', 1)
        except ValueError:
            return None, None
        return host, (rest.lstrip(':') or None)
    try:
        ipaddress.IPv6Address(s)     # bare address, no port
        return s, None
    except ValueError:
        pass
    if ':' in s:
        host, _, port = s.rpartition(':')
        return host, (port or None)
    return s, None

host, port = split_host_port(ep.get('v6'))
if not host:
    sys.exit('registration returned no IPv6 endpoint; a v6-only host cannot '
             'reach an IPv4 WARP endpoint')
try:
    ipaddress.IPv6Address(host)
except ValueError:
    sys.exit('endpoint v6 %r is not a valid IPv6 address' % host)

if not (port and port.isdigit() and 0 < int(port) < 65536):
    port = default_port
endpoint = '[%s]:%s' % (host, port)

v4 = str(cfg['interface']['addresses']['v4']).split('/')[0]
ipaddress.IPv4Address(v4)

# AllowedIPs 只留 IPv4。加上 ::/0 会把整条 IPv6 默认路由拽进 1280 MTU 的隧道，
# 这台机器当场失联。
conf = """[Interface]
PrivateKey = {priv}
Address = {v4}/32
MTU = 1280

[Peer]
PublicKey = {pub}
AllowedIPs = 0.0.0.0/0
Endpoint = {ep}
PersistentKeepalive = 25
""".format(priv=d['private_key'], v4=v4, pub=peer['public_key'], ep=endpoint)

tmp = dst + '.tmp'
with open(tmp, 'w') as f:
    f.write(conf)
os.replace(tmp, dst)
print(endpoint)
PY
) || die '生成配置失败'

  chmod 600 "$CONF"
  log "配置已写入: $CONF"
  log "对端: $ep（只收 0.0.0.0/0，无 ::/0，无 DNS 键）"
}

# ------------------------------------------------------------ 隧道生命周期

tunnel_up() {  # 接口存在且拿到了地址，才算"起过"
  wg show "$IFACE" >/dev/null 2>&1 || return 1
  # 不用 grep -q：它会提前退出让上游吃 SIGPIPE，pipefail 下变成假失败
  ip -4 addr show dev "$IFACE" 2>/dev/null |
    awk '/inet /{f=1} END{exit !f}' || return 1
  return 0
}

hs_age() {  # 距上次握手多少秒；没握过打印 none
  local ts now
  ts=$(wg show "$IFACE" latest-handshakes 2>/dev/null | awk 'NR==1{print $2}' || true)
  if [ -z "${ts:-}" ] || [ "$ts" = '0' ]; then printf 'none'; return 0; fi
  now=$(date +%s)
  printf '%s' "$(( now - ts ))"
}

# 彻底清理：先让 wg-quick 自己收规则（它还读得到 fwmark），再删接口。
# 顺序反了会留下 suppress_prefixlength 0 的规则，把 IPv4 默认路由一起搞没。
wg_purge() {
  local mark tbl i
  mark=$(wg show "$IFACE" fwmark 2>/dev/null | awk '{print $NF}' || true)
  wg-quick down "$IFACE" >/dev/null 2>&1 || true
  if [ -n "${mark:-}" ] && [ "$mark" != 'off' ]; then
    tbl=$(( mark )) 2>/dev/null || tbl=''
    if [ -n "${tbl:-}" ]; then
      i=0
      while [ "$i" -lt 4 ]; do
        ip -4 rule del table "$tbl" 2>/dev/null || break
        i=$((i + 1))
      done
    fi
  fi
  if ip link show "$IFACE" >/dev/null 2>&1; then
    ip link del "$IFACE" >/dev/null 2>&1 || true
  fi
}

wg_diag() {  # 失败时补一句最可能的病因，省得对着空日志猜
  if has modprobe && ! modprobe -n wireguard >/dev/null 2>&1; then
    warn 'wireguard 内核模块不可用（内核升级后 DKMS 没重建？）：先试 modprobe wireguard'
  fi
}

try_up() {  # 失败就清残留再试，最多 3 轮
  local i=0 err=''
  while [ "$i" -lt 3 ]; do
    if err=$(wg-quick up "$IFACE" 2>&1); then return 0; fi
    if [ "$i" -lt 2 ]; then wg_purge; fi
    i=$((i + 1))
    sleep 2
  done
  [ -n "$err" ] && printf '%s\n' "$err" >&2
  wg_diag
  return 1
}

# 兼容老 unit 的 ExecStart："warp bringup" 仍然可用，语义是先等 v6 再拉起。
bringup() {
  local i=0
  if tunnel_up; then return 0; fi
  while [ "$i" -lt 30 ]; do
    if wg-quick up "$IFACE" >/dev/null 2>&1; then return 0; fi
    i=$((i + 1))
    sleep 2
  done
  warn "60 秒内没能拉起 $IFACE，最后一次输出："
  wg-quick up "$IFACE" || true
  return 1
}

# ------------------------------------------------------------- 出口自测

trace_fetch() {  # $1 = -4 | -6
  curl "$1" -fsS --connect-timeout 6 --max-time 12 "$TRACE_URL" 2>/dev/null || true
}

egress_warp() {
  local w
  w=$(trace_fetch -4 | awk -F= '$1=="warp"{print $2; exit}')
  case "$w" in on|plus) return 0 ;; esac
  return 1
}

wait_egress() {  # $1=最长等待秒数
  local deadline
  deadline=$(( $(date +%s) + ${1:-45} ))
  while :; do
    if egress_warp; then return 0; fi
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep 3
  done
}

verify() {
  local t4='' t6='' ip4='' ip6='' w4='' w6='' i

  for i in 1 2 3 4 5 6; do
    t4=$(trace_fetch -4)
    w4=$(printf '%s\n' "$t4" | awk -F= '$1=="warp"{print $2; exit}')
    case "$w4" in on|plus) break ;; esac
    sleep 2
  done
  ip4=$(printf '%s\n' "$t4" | awk -F= '$1=="ip"{print $2; exit}')

  t6=$(trace_fetch -6)
  ip6=$(printf '%s\n' "$t6" | awk -F= '$1=="ip"{print $2; exit}')
  w6=$(printf '%s\n' "$t6" | awk -F= '$1=="warp"{print $2; exit}')

  printf '  IPv4 出口 : %-44s warp=%s\n' "${ip4:-n/a}" "${w4:-n/a}"
  printf '  IPv6 原生 : %-44s warp=%s\n' "${ip6:-n/a}" "${w6:-n/a}"

  if [ "$w6" = 'on' ] || [ "$w6" = 'plus' ]; then
    warn 'IPv6 也走了 WARP，本应保持原生，检查 ip -6 route'
  fi
  case "$w4" in
    on|plus) log '正常：IPv4 走 WARP，IPv6 未受影响' ;;
    *) warn 'IPv4 还没走 WARP，检查 wg show / ip -4 route'; return 1 ;;
  esac
}

# 手动救援：只有在确认 v6 不通、且隧道正挂着时才撤，避免开机早期误杀。
selfcheck() {
  if wait_v6 20; then
    log '自检：IPv6 正常'
    return 0
  fi
  warn '自检：IPv6 不通'
  if tunnel_up; then
    warn "撤下 $IFACE 以避免 IPv4 打进死隧道"
    wg_purge
    if wait_v6 10; then log 'IPv6 已恢复'; else warn 'IPv6 仍不通，检查 ip -6 route / DNS'; fi
  fi
  return 1
}

# ------------------------------------------------------- 开机 / 自愈（核心）

# 开机路径。顺序很重要：先等 IPv6，再动隧道。
# 之前的版本一上来就 wg-quick up，然后 8 秒后自检，两个动作都在 v6 就绪前发生，
# 结果要么把 IPv4 打进死隧道，要么把自己的隧道撤掉，重启后就成了"没自启"。
boot() {
  root_check
  lock_take

  if [ ! -f "$CONF" ]; then
    if [ -f "$ACC" ]; then
      log '配置缺失，从账号文件重建'
      write_conf >/dev/null || return 1
    else
      log '未安装 WARP，跳过'
      return 0
    fi
  fi

  if ! wait_v6 "$BOOT_V6_WAIT"; then
    # 返回 0 而不是 1：v6 没起来是网络的事，交给看门狗慢慢等，
    # 否则 Restart=on-failure 会以 15 秒间隔反复重跑，白刷日志。
    warn "开机 ${BOOT_V6_WAIT} 秒仍无可用 IPv6，本轮不动隧道（看门狗会继续重试）"
    return 0
  fi
  log 'IPv6 就绪'

  if tunnel_up; then
    if wait_egress 30; then
      reset_fail
      log "隧道在运行，IPv4 出口正常（握手 $(hs_age)s 前）"
      return 0
    fi
    warn '隧道在运行但出口不通，重建'
    wg_purge
  fi

  if try_up && wait_egress 60; then
    reset_fail
    log 'IPv4 出口已就绪'
    return 0
  fi

  warn '重建后出口仍不通，尝试重新注册设备'
  if reregister && try_up && wait_egress 60; then
    log '已重新注册，IPv4 出口就绪'
    return 0
  fi

  bump_fail
  warn '开机拉起失败，看门狗 2 分钟后会再试'
  return 1
}

# 看门狗心跳：每 2 分钟一次，只做"修"不做"拆"。
ensure() {
  root_check
  lock_take

  if [ ! -f "$CONF" ]; then
    if [ -f "$ACC" ]; then write_conf >/dev/null 2>&1 || true; fi
    return 0
  fi

  if ! v6_alive; then
    log 'IPv6 不通，本轮跳过'
    return 0
  fi

  if tunnel_up && egress_warp; then
    reset_fail
    return 0
  fi

  if tunnel_up; then
    warn '隧道在但出口不通，重建'
    wg_purge
  else
    log "隧道未运行（握手 $(hs_age 2>/dev/null || printf none)），拉起"
  fi

  if try_up && wait_egress 30; then
    reset_fail
    log '自愈成功'
    return 0
  fi

  bump_fail
  local n; n=$(fail_count)
  warn "自愈失败（连续 $n 次）"

  if [ "$n" -ge 2 ]; then
    if reregister && try_up && wait_egress 45; then
      log '重新注册后自愈成功'
      return 0
    fi
  fi
  return 1
}

# ------------------------------------------------------------ 开机服务

# 把脚本冻到固定位置：/tmp 会被清、家目录会变，unit 引用临时副本必然失效。
pin_self() {
  local dir
  dir=$(dirname "$SELF_PIN")
  mkdir -p "$dir"
  if [ "$SELF" = "$SELF_PIN" ]; then
    chmod 755 "$SELF_PIN" 2>/dev/null || true
    return 0
  fi
  if ! install -m 755 "$SELF" "$SELF_PIN" 2>/dev/null; then
    warn "无法固化到 $SELF_PIN，开机自启可能不可靠"
    return 1
  fi
  log "脚本已固化: $SELF_PIN"
}

enable_service() {
  local wgq run
  if ! has systemctl; then
    warn '没有 systemctl，跳过开机自启（重启后不会自动拉起）'
    return 0
  fi
  wgq=$(command -v wg-quick) || die '找不到 wg-quick'

  pin_self || true
  if [ -x "$SELF_PIN" ]; then run="$SELF_PIN"; else run="$SELF"; fi

  # Type=oneshot 起过一次就一直 active，所以"active"不代表隧道还在。
  # Restart=on-failure 让启动失败自己重来；看门狗 timer 兜运行期掉线。
  cat > "$SVC" <<EOF
[Unit]
Description=WARP IPv4 egress for IPv6-only host ($IFACE)
Documentation=https://github.com/QsSama-W/scripts
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/bin/bash "$run" boot
ExecStop=-$wgq down $IFACE
Restart=on-failure
RestartSec=15s
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
EOF

  cat > "$WD_SVC" <<EOF
[Unit]
Description=WARP IPv4 egress watchdog tick
After=network-online.target
ConditionPathExists=$CONF

[Service]
Type=oneshot
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/bin/bash "$run" ensure
TimeoutStartSec=240
Nice=10
EOF

  cat > "$WD_TMR" <<EOF
[Unit]
Description=WARP IPv4 egress watchdog (every 2min)

[Timer]
OnBootSec=45s
OnUnitInactiveSec=120s
AccuracySec=10s
Unit=warp-v6only-watchdog.service

[Install]
WantedBy=timers.target
EOF

  chmod 644 "$SVC" "$WD_SVC" "$WD_TMR"
  systemctl daemon-reload
  systemctl enable "$SVC_NAME" >/dev/null 2>&1 || warn '开机自启设置失败'
  if systemctl enable --now "$WD_TMR_NAME" >/dev/null 2>&1; then
    log '看门狗已启用（每 2 分钟自愈一次）'
  else
    systemctl enable "$WD_TMR_NAME" >/dev/null 2>&1 || warn '看门狗启用失败'
  fi
  log '开机服务已安装: warp-v6only.service + warp-v6only-watchdog.timer'
}

unit_stale() {  # 缺 unit 或还是老版本（没有 boot / 看门狗）都要重建
  [ -f "$CONF" ] || return 1
  [ -f "$SVC" ] || return 0
  if ! grep -q 'warp-v6only-watchdog' "$WD_TMR" 2>/dev/null; then return 0; fi
  if ! grep -qE 'ExecStart=.* (boot|ensure)' "$SVC" 2>/dev/null; then return 0; fi
  return 1
}

# 让 systemd 的视角和真实状态对齐：有 unit 就走 systemctl start，
# 这样 oneshot 会进入 active (exited)，面板不会再出现"已连接 + inactive"。
start_service() {
  if has systemctl && [ -f "$SVC" ]; then
    if systemctl start "$SVC_NAME" 2>/dev/null; then
      return 0
    fi
    warn 'systemctl start 没成功，改为直接拉起'
  fi
  bringup
}

# ------------------------------------------------------------ 安装 / 卸载

cleanup_partial() {
  warn '回滚中'
  wg_purge
  if has systemctl; then
    systemctl disable --now "$WD_TMR_NAME" >/dev/null 2>&1 || true
    systemctl disable "$SVC_NAME" >/dev/null 2>&1 || true
    rm -f "$SVC" "$WD_SVC" "$WD_TMR"
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  rm -f "$CONF" "$ACC" "$CONF.tmp" "$ACC.tmp" "$FAIL_FILE" "$REG_TS"
}

# 把本脚本挂到 PATH，让终端里能直接敲 warp
link_entry() {
  local cur target
  target="$SELF_PIN"
  if [ ! -x "$target" ]; then target="$SELF"; fi
  mkdir -p "$(dirname "$BIN_LINK")"

  if [ -L "$BIN_LINK" ]; then
    cur=$(readlink -f "$BIN_LINK" 2>/dev/null || true)
    if [ -n "$cur" ] && [ "$cur" != "$target" ] && [ "$cur" != "$SELF" ]; then
      warn "$BIN_LINK 已指向别的程序（$cur），不覆盖"
      return 1
    fi
    if ln -sfn "$target" "$BIN_LINK"; then
      log "warp 命令已更新: $BIN_LINK -> $target"
      return 0
    fi
    warn "创建符号链接失败，可手工执行: ln -sfn $target $BIN_LINK"
    return 1
  fi
  if [ -e "$BIN_LINK" ]; then
    warn "$BIN_LINK 已存在且不是符号链接，不覆盖"
    return 1
  fi
  if ln -s "$target" "$BIN_LINK"; then
    log "warp 命令已就绪: $BIN_LINK -> $target，终端输入 warp 打开面板"
    return 0
  fi
  warn "创建符号链接失败，可手工执行: ln -s $target $BIN_LINK"
  return 1
}

install_warp() {
  root_check
  ensure_deps

  if [ -e "$CONF" ]; then
    die "$CONF 已存在，先执行: warp status / warp uninstall"
  fi

  require_v6_inet

  trap 'if [ "$INSTALL_OK" -ne 1 ]; then cleanup_partial; fi' EXIT

  mkdir -p "$WG_DIR"
  chmod 700 "$WG_DIR"

  reg_account
  write_conf
  enable_service

  log "拉起 $IFACE（全程不碰 IPv6）"
  start_service || die "拉起 $IFACE 失败，检查: journalctl -xe"

  # 兜底：隧道不能以 IPv6 为代价，一旦发现立刻整体回滚。
  sleep 1
  if ! v6_alive; then
    die '拉起隧道后 IPv6 不通，正在整体回滚'
  fi
  log 'IPv6 仍然可达'

  INSTALL_OK=1
  trap - EXIT

  link_entry || true
  verify || warn 'IPv4 自测没通过，隧道已起，可执行: warp status'
}

uninstall_warp() {
  root_check
  if has systemctl; then
    systemctl disable --now "$WD_TMR_NAME" >/dev/null 2>&1 || true
    if [ -f "$SVC" ]; then
      systemctl disable --now "$SVC_NAME" >/dev/null 2>&1 || true
      rm -f "$SVC"
    fi
    rm -f "$WD_SVC" "$WD_TMR"
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  if wg show "$IFACE" >/dev/null 2>&1; then
    wg_purge || warn 'wg-quick down 失败'
  fi
  deregister
  rm -f "$CONF" "$ACC" "$CONF.tmp" "$ACC.tmp" "$FAIL_FILE" "$REG_TS"
  log '已卸载：服务、看门狗、配置、设备注册都已清除'
  log "脚本副本仍保留在 $SELF_PIN（如需删除: rm -f $SELF_PIN $BIN_LINK）"
  if ! v6_alive; then warn 'IPv6 仍不通，这不是本脚本造成的，检查网络'; fi
}

status() {
  if [ "$(id -u)" -ne 0 ]; then
    warn '非 root 运行，接口信息可能读不到，建议 sudo warp'
  fi
  if tunnel_up; then
    wg show "$IFACE"
    printf '  握手指数   %s 秒前\n' "$(hs_age)"
    if has systemctl; then
      printf '  服务       %s\n' "$(systemctl is-active "$SVC_NAME" 2>/dev/null || true)"
      printf '  看门狗     %s\n' "$(systemctl is-active "$WD_TMR_NAME" 2>/dev/null || true)"
    fi
  else
    warn "$IFACE 未运行"
  fi
  if unit_stale; then
    warn '开机服务是旧版本（没有看门狗/开机等待），执行: warp autostart 升级'
  fi
  verify || true
}

# 面板里的"安装/启动"：已装了就只负责拉起来
menu_install() {
  root_check
  if [ ! -f "$CONF" ]; then
    install_warp
    return 0
  fi
  # 老版本升上来时顺手把 unit 换成带 boot + 看门狗的新版，
  # 否则"重启不自启"这个毛病在老 unit 上依旧存在。
  if unit_stale && has systemctl; then
    warn '检测到旧版开机服务，正在升级'
    enable_service
    # 文件换了不等于在跑的是新逻辑：oneshot 已是 active 时 start 是空操作
    systemctl restart "$SVC_NAME" >/dev/null 2>&1 || true
    log '运行中的服务已切到新逻辑'
  fi
  if tunnel_up; then
    log '配置已存在，隧道已在运行'
    start_service || true      # 顺手把 systemd 状态对齐
    link_entry || true
    verify || true
    return 0
  fi
  log "配置已存在，拉起 $IFACE"
  start_service || die "拉起 $IFACE 失败，检查: journalctl -xe"
  sleep 1
  if ! v6_alive; then
    wg_purge
    die '拉起后 IPv6 不通，已撤下'
  fi
  log 'IPv6 正常'
  link_entry || true
  verify || true
}

restart_warp() {
  root_check
  # 不能在这里抢锁：systemctl restart 会拉起 ExecStart(boot)，boot 自己也抢锁，
  # 父进程持锁就成了自锁，boot 会直接判定"有任务在跑"然后什么都不做。
  if has systemctl && [ -f "$SVC" ]; then
    log '通过 systemd 重启'
    if ! systemctl restart "$SVC_NAME" 2>/dev/null; then
      warn 'systemctl restart 失败，改为直接重启'
      wg_purge
      bringup || die "拉起 $IFACE 失败"
    fi
  else
    if tunnel_up; then
      log "关闭 $IFACE"
      wg-quick down "$IFACE"
    fi
    bringup || die "拉起 $IFACE 失败"
  fi
  sleep 1
  if ! v6_alive; then
    wg_purge
    die '重启后 IPv6 不通，已撤下隧道'
  fi
  log 'IPv6 正常'
  verify || true
}

# 只重建开机自启，不碰账号（unit 被误删/被 disable 时用）
autostart() {
  local was_stale=0
  root_check
  if [ ! -f "$CONF" ]; then
    die "还没有安装，先执行: warp install"
  fi
  if ! has systemctl; then
    die '本机没有 systemd，请自己写 init 脚本或 crontab @reboot 拉起 wg-quick up warp'
  fi
  if unit_stale; then was_stale=1; fi
  enable_service
  if [ "$was_stale" -eq 1 ]; then
    # unit 文件更新了，但 oneshot 处于 active 时 systemctl start 是空操作，
    # 不 restart 就还在跑旧逻辑（这正是"面板显示成功、重启后照样不自启"的来源）。
    log '运行中的是旧版服务，重启以切换'
    systemctl restart "$SVC_NAME" >/dev/null 2>&1 || true
  fi
  if systemctl is-enabled "$SVC_NAME" >/dev/null 2>&1; then
    log "开机自启已启用: $(systemctl is-enabled "$SVC_NAME" 2>/dev/null)"
  else
    warn "自启未生效，执行: systemctl enable $SVC_NAME && systemctl status $SVC_NAME"
  fi
  log "看门狗状态: $(systemctl is-active "$WD_TMR_NAME" 2>/dev/null || printf 'inactive')"
  start_service || warn '自启已注册，但本次拉起失败；稍后可用: warp restart'
}

do_reregister() {
  root_check
  lock_take
  if [ ! -f "$CONF" ]; then die "还没有安装，先执行: warp install"; fi
  rm -f "$REG_TS"                # 手工触发的重新注册不受节流限制
  reregister || die '重新注册失败'
  try_up || die "拉起 $IFACE 失败"
  wait_egress 45 || warn '出口还没通，稍后用: warp status'
  verify || true
}

# ------------------------------------------------------------- 下载助手

gh_fetch() {
  local url="${1:-}" dest="${2:-}" p
  if [ -z "$url" ] || [ -z "$dest" ]; then die '用法: warp fetch <url> <dest>'; fi
  if curl -fsSL --connect-timeout 8 --max-time 120 "$url" -o "$dest"; then
    log "已保存: $dest（未校验）"
    return 0
  fi
  for p in "${GITHUB_PROXY[@]}"; do
    if curl -fsSL --connect-timeout 8 --max-time 120 "${p}${url}" -o "$dest"; then
      log "经 $p 保存: $dest（第三方镜像，未校验）"
      return 0
    fi
  done
  die "下载失败: $url"
}

# ------------------------------------------------------------- 管理面板

panel_state() {
  local up='未连接' svc='未安装' wd='未安装' ip4 ip6 hs

  if tunnel_up; then up='已连接'; fi
  if [ -f "$SVC" ]; then
    if has systemctl; then
      svc=$(systemctl is-active "$SVC_NAME" 2>/dev/null || true)
      wd=$(systemctl is-active "$WD_TMR_NAME" 2>/dev/null || true)
    fi
    if [ -z "$svc" ]; then svc='未知'; fi
    if [ -z "$wd" ]; then wd='未知'; fi
  fi

  ip4=$(ip -4 addr show "$IFACE" 2>/dev/null | awk '$1=="inet"{print $2; exit}' || true)
  ip6=$(ip -6 addr show scope global 2>/dev/null | awk '$1=="inet6"{print $2; exit}' || true)
  hs=$(hs_age 2>/dev/null || printf '-')

  printf '%s\n' '──────────────────────────────────────────────────────────────'
  printf '  %s\n' "${_B}warp-v6only v$VERSION${_Z}   IPv4 出口管理"
  printf '%s\n' '──────────────────────────────────────────────────────────────'
  printf '  隧道        %s\n' "$up"
  printf '  开机服务    %s\n' "$svc"
  printf '  看门狗      %s\n' "$wd"
  printf '  握手        %s\n' "$hs"
  printf '  IPv4 地址   %s\n' "${ip4:-—}"
  printf '  本机 IPv6   %s\n' "${ip6:-—}"
  printf '%s\n\n' '──────────────────────────────────────────────────────────────'
  printf '%s\n' '  1) 安装并启动 IPv4 出口'
  printf '%s\n' '  2) 查看状态（含出口自测）'
  printf '%s\n' '  3) 只测出口'
  printf '%s\n' '  4) 重启隧道'
  printf '%s\n' '  5) IPv6 自检 / 救援'
  printf '%s\n' '  6) 重建开机自启 + 看门狗'
  printf '%s\n' '  7) 重新注册设备（换新出口 IP）'
  printf '%s\n' '  8) 安装 warp 命令到 /usr/local/bin'
  printf '%s\n' '  9) 卸载（停服务 + 注销设备）'
  printf '%s\n\n' '  q) 退出'
}

run_action() {
  local rc=0
  ( "$@" ) || rc=$?
  printf '\n'
  if [ "$rc" -ne 0 ]; then warn "操作结束（返回码 $rc）"; fi
  read -rp '  按回车返回菜单...' _ || true
}

ask_uninstall() {
  local a=''
  printf '\n'
  warn '将停止服务、删除配置并注销 Cloudflare 设备，重装会得到新设备和新 IP'
  read -rp '  确认卸载？[y/N] ' a || true
  case "$a" in
    y|Y|yes|YES) run_action uninstall_warp ;;
    *) log '已取消'; sleep 1 ;;
  esac
}

ask_reregister() {
  local a=''
  printf '\n'
  warn '会丢弃当前设备并注册一台新的，出口 IP 会变'
  read -rp '  确认重新注册？[y/N] ' a || true
  case "$a" in
    y|Y|yes|YES) run_action do_reregister ;;
    *) log '已取消'; sleep 1 ;;
  esac
}

panel() {
  if [ ! -t 0 ]; then
    die '当前不是交互终端，请直接用子命令: warp status | install | uninstall'
  fi
  if [ "$(id -u)" -ne 0 ]; then
    if has sudo; then
      warn '需要 root，正在通过 sudo 重新执行'
      exec sudo -- "${BASH:-bash}" "$SELF" panel
    fi
    die '需要 root 权限，请用: sudo warp'
  fi

  trap 'printf "%s" "$_Z"' INT

  local choice
  while true; do
    printf '\033[2J\033[H'
    panel_state
    read -rp '  请选择: ' choice || break
    case "$choice" in
      1) run_action menu_install ;;
      2) run_action status ;;
      3) run_action verify ;;
      4) run_action restart_warp ;;
      5) run_action selfcheck ;;
      6) run_action autostart ;;
      7) ask_reregister ;;
      8) run_action link_entry ;;
      9) ask_uninstall ;;
      q|Q|0) break ;;
      '') ;;
      *) warn '无效输入'; sleep 1 ;;
    esac
  done
  printf '\033[2J\033[H'
}

usage() {
  cat <<EOF
warp-v6only.sh v$VERSION —— 给纯 IPv6 主机套 WARP IPv4 出口

  warp                   打开管理面板（默认）
  warp install           注册 + 写配置 + 开机自启/看门狗 + 启动
  warp uninstall         停服务、删配置、注销设备
  warp status            接口状态 + 出口自测
  warp verify            只测出口
  warp restart           重启隧道
  warp boot              开机路径：等 IPv6 就绪后拉起，必要时重新注册
  warp ensure            自愈一次（看门狗每 2 分钟调的就是它）
  warp start             幂等拉起隧道
  warp autostart         只重建开机自启 + 看门狗
  warp reregister        重新注册设备（换新出口 IP）
  warp selfcheck         IPv6 不通就撤下隧道
  warp link              把 warp 命令装到 $BIN_LINK
  warp fetch <url> <dst> 下载单个静态文件

IPv6 安全约定：
  * AllowedIPs 只有 0.0.0.0/0，没有 ::/0，不碰任何 ip6 路由/规则
  * 配置里没有 DNS 键，不会改写 /etc/resolv.conf
  * 开机先等 IPv6 就绪，链路起来后立即复测，失败自动回滚

自愈机制：
  * warp-v6only.service       开机拉起，失败自动重试（Restart=on-failure）
  * warp-v6only-watchdog.timer 每 2 分钟巡检，隧道/出口掉了自动拉起
  * 连续 2 次修不好 → 重新注册设备（30 分钟内最多一次）
EOF
}

# ------------------------------------------------------------------ 入口

args=("$@")
arg() { if [ "${#args[@]}" -gt "$1" ]; then printf '%s' "${args[$1]}"; fi; }

if [ "${#args[@]}" -eq 0 ]; then cmd='panel'; else cmd="${args[0]}"; fi

case "$cmd" in
  panel|menu)         panel ;;
  install|i)          install_warp ;;
  uninstall|u|remove) uninstall_warp ;;
  status|s)           status ;;
  verify|v)           verify ;;
  restart|r)          restart_warp ;;
  boot)               boot ;;
  ensure|watchdog)    ensure ;;
  bringup|start)      bringup ;;
  autostart|enable)   autostart ;;
  reregister|renew)   do_reregister ;;
  selfcheck|check)    selfcheck ;;
  link)               link_entry ;;
  fetch)              gh_fetch "$(arg 1)" "$(arg 2)" ;;
  help|-h|--help)     usage ;;
  *)                  usage; die "未知命令: $cmd" ;;
esac
