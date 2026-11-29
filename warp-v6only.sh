#!/usr/bin/env bash
# warp-v6only.sh —— 给纯 IPv6 主机套一个 WARP IPv4 出口
# v2.5.1 | Linux + systemd + bash
#
# 铁律：绝不碰 IPv6。
#   隧道只收 0.0.0.0/0；配置里没有 DNS 键，不会改写 /etc/resolv.conf；
#   链路起来后立刻复测 IPv6，不通就整体回滚。
#
# 用法： sudo warp            # 打开管理面板
#        sudo warp install    # 命令行用法
set -euo pipefail
umask 077

VERSION='2.5.1'
SELF=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")

IFACE='warp'
WG_DIR='/etc/wireguard'
CONF="$WG_DIR/${IFACE}.conf"
ACC="$WG_DIR/warp-account.json"
SVC='/etc/systemd/system/warp-v6only.service'
BIN_LINK='/usr/local/bin/warp'

REG_BASE='https://api.cloudflareclient.com/v0a2158'
REG_URL="$REG_BASE/reg"
TRACE_URL='https://www.cloudflare.com/cdn-cgi/trace'
UA='okhttp/3.12.1'
CF_VER='a-6.10-2158'
WARP_PORT='2408'
GITHUB_PROXY=('https://v6.gh-proxy.org/' 'https://gh-proxy.com/')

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

# -------------------------------------------------------------- IPv6 探活
# 唯一判据：IPv6 能不能出网。安装、重启、开机自检都靠它兜底。

v6_alive() {
  curl -6 -fsS --connect-timeout 5 --max-time 10 -o /dev/null "$TRACE_URL" 2>/dev/null
}

require_v6_inet() {
  if ! v6_alive; then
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
# 每次安装现场生成密钥并匿名注册一台设备，不共享、不复用。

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

# ------------------------------------------------------------ 开机服务

# 幂等拉起：已经起来就直接成功；开机时网络没就绪就最多重试 60 秒。
# unit 的 ExecStart 用它，所以 "手动起过" 和 "systemd 起过" 状态不会打架。
bringup() {
  local i=0
  if wg show "$IFACE" >/dev/null 2>&1; then
    return 0
  fi
  while [ "$i" -lt 30 ]; do
    if wg-quick up "$IFACE" 2>/dev/null; then
      return 0
    fi
    i=$((i + 1))
    sleep 2
  done
  warn "60 秒内没能拉起 $IFACE，最后一次输出："
  wg-quick up "$IFACE" || true
  return 1
}

enable_service() {
  local wgq startcmd post
  if ! has systemctl; then
    warn '没有 systemctl，跳过开机自启（重启后不会自动拉起）'
    return 0
  fi
  wgq=$(command -v wg-quick) || die '找不到 wg-quick'

  # 默认走脚本自己的 bringup（幂等 + 等网络），脚本不在了才退回裸 wg-quick。
  # ExecStartPost 是开机兜底：8 秒后自检，IPv6 断了就撤，失败也不影响 unit 状态。
  startcmd="$wgq up $IFACE"
  post=''
  if [ -f "$SELF" ]; then
    startcmd="/bin/bash \"$SELF\" bringup"
    post="ExecStartPost=/bin/sh -c 'sleep 8; /bin/bash \"$SELF\" selfcheck || true'"
  fi

  cat > "$SVC" <<EOF
[Unit]
Description=WARP IPv4 egress for IPv6-only host ($IFACE)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$startcmd
$post
ExecStop=-$wgq down $IFACE
TimeoutStartSec=120

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$SVC"
  systemctl daemon-reload
  systemctl enable "$SVC" >/dev/null 2>&1 || warn '开机自启设置失败'
  log '开机服务已安装: warp-v6only.service'
}

# 让 systemd 的视角和真实状态对齐：有 unit 就走 systemctl start，
# 这样 oneshot 会进入 active (exited)，面板不会再出现"已连接 + inactive"。
start_service() {
  if has systemctl && [ -f "$SVC" ]; then
    if systemctl start warp-v6only.service 2>/dev/null; then
      return 0
    fi
    warn 'systemctl start 没成功，改为直接拉起'
  fi
  bringup
}

# ---------------------------------------------------------- 出口自测

trace_fetch() {  # $1 = -4 | -6
  curl "$1" -fsS --connect-timeout 6 --max-time 12 "$TRACE_URL" 2>/dev/null || true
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

# IPv6 断了就把隧道撤掉：宁可丢 v4 出口，也要保住能连上机器。
selfcheck() {
  if v6_alive; then
    log '自检：IPv6 正常'
    return 0
  fi
  warn '自检：IPv6 不通（此时隧道仍挂着）'
  if wg show "$IFACE" >/dev/null 2>&1; then
    warn "撤下 $IFACE 以恢复 IPv6"
    wg-quick down "$IFACE" >/dev/null 2>&1 || true
    if v6_alive; then log 'IPv6 已恢复'; else warn 'IPv6 仍不通，手工检查 ip -6 route / DNS'; fi
  fi
  return 1
}

# ------------------------------------------------------------ 安装 / 卸载

cleanup_partial() {
  warn '回滚中'
  wg-quick down "$IFACE" >/dev/null 2>&1 || true
  if has systemctl && [ -f "$SVC" ]; then
    systemctl disable "$SVC" >/dev/null 2>&1 || true
    rm -f "$SVC"
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  rm -f "$CONF" "$ACC" "$CONF.tmp" "$ACC.tmp"
}

# 把本脚本挂到 PATH，让终端里能直接敲 warp
link_entry() {
  local cur
  mkdir -p "$(dirname "$BIN_LINK")"

  if [ -L "$BIN_LINK" ]; then
    cur=$(readlink -f "$BIN_LINK" 2>/dev/null || true)
    if [ -n "$cur" ] && [ "$cur" != "$SELF" ]; then
      warn "$BIN_LINK 已指向别的程序（$cur），不覆盖"
      return 1
    fi
    if ln -sfn "$SELF" "$BIN_LINK"; then
      log "warp 命令已更新: $BIN_LINK -> $SELF"
      return 0
    fi
    warn "创建符号链接失败，可手工执行: ln -sfn $SELF $BIN_LINK"
    return 1
  fi
  if [ -e "$BIN_LINK" ]; then
    warn "$BIN_LINK 已存在且不是符号链接，不覆盖"
    return 1
  fi
  if ln -s "$SELF" "$BIN_LINK"; then
    log "warp 命令已就绪: $BIN_LINK -> $SELF，终端输入 warp 打开面板"
    return 0
  fi
  warn "创建符号链接失败，可手工执行: ln -s $SELF $BIN_LINK"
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
  if has systemctl && [ -f "$SVC" ]; then
    systemctl disable --now "$SVC" >/dev/null 2>&1 || true
    rm -f "$SVC"
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  if wg show "$IFACE" >/dev/null 2>&1; then
    wg-quick down "$IFACE" >/dev/null 2>&1 || warn 'wg-quick down 失败'
  fi
  deregister
  rm -f "$CONF" "$ACC" "$CONF.tmp" "$ACC.tmp"
  log '已卸载：服务、配置、设备注册都已清除'
  if ! v6_alive; then warn 'IPv6 仍不通，这不是本脚本造成的，检查网络'; fi
}

status() {
  if [ "$(id -u)" -ne 0 ]; then
    warn '非 root 运行，接口信息可能读不到，建议 sudo warp'
  fi
  if wg show "$IFACE" >/dev/null 2>&1; then
    wg show "$IFACE"
    if has systemctl; then
      printf '  服务: %s\n' "$(systemctl is-active warp-v6only.service 2>/dev/null || true)"
    fi
  else
    warn "$IFACE 未运行"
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
  if wg show "$IFACE" >/dev/null 2>&1; then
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
    wg-quick down "$IFACE" >/dev/null 2>&1 || true
    die '拉起后 IPv6 不通，已撤下'
  fi
  log 'IPv6 正常'
  link_entry || true
  verify || true
}

restart_warp() {
  root_check
  if has systemctl && [ -f "$SVC" ]; then
    log '通过 systemd 重启'
    if ! systemctl restart warp-v6only.service 2>/dev/null; then
      warn 'systemctl restart 失败，改为直接重启'
      if wg show "$IFACE" >/dev/null 2>&1; then wg-quick down "$IFACE" || true; fi
      bringup || die "拉起 $IFACE 失败"
    fi
  else
    if wg show "$IFACE" >/dev/null 2>&1; then
      log "关闭 $IFACE"
      wg-quick down "$IFACE"
    fi
    bringup || die "拉起 $IFACE 失败"
  fi
  sleep 1
  if ! v6_alive; then
    wg-quick down "$IFACE" >/dev/null 2>&1 || true
    die '重启后 IPv6 不通，已撤下隧道'
  fi
  log 'IPv6 正常'
  verify || true
}

# 只重建开机自启，不碰账号（unit 被误删/被 disable 时用）
autostart() {
  root_check
  if [ ! -f "$CONF" ]; then
    die "还没有安装，先执行: warp install"
  fi
  if ! has systemctl; then
    die '本机没有 systemd，请自己写 init 脚本或 crontab @reboot 拉起 wg-quick up warp'
  fi
  enable_service
  start_service || warn '自启已注册，但本次拉起失败；稍后可用: warp restart'
  if systemctl is-enabled warp-v6only.service >/dev/null 2>&1; then
    log "开机自启已启用: $(systemctl is-enabled warp-v6only.service 2>/dev/null)"
  else
    warn '自启状态异常，检查: systemctl status warp-v6only.service'
  fi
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
  local up='未连接' svc='未安装' ip4 ip6

  if wg show "$IFACE" >/dev/null 2>&1; then up='已连接'; fi
  if [ -f "$SVC" ]; then
    if has systemctl; then
      svc=$(systemctl is-active warp-v6only.service 2>/dev/null || true)
    fi
    if [ -z "$svc" ]; then svc='未知'; fi
  fi

  ip4=$(ip -4 addr show "$IFACE" 2>/dev/null | awk '$1=="inet"{print $2; exit}' || true)
  ip6=$(ip -6 addr show scope global 2>/dev/null | awk '$1=="inet6"{print $2; exit}' || true)

  printf '%s\n' '──────────────────────────────────────────────────────────────'
  printf '  %s\n' "${_B}warp-v6only v$VERSION${_Z}   IPv4 出口管理"
  printf '%s\n' '──────────────────────────────────────────────────────────────'
  printf '  隧道        %s\n' "$up"
  printf '  开机服务    %s\n' "$svc"
  printf '  IPv4 地址   %s\n' "${ip4:-—}"
  printf '  本机 IPv6   %s\n' "${ip6:-—}"
  printf '%s\n\n' '──────────────────────────────────────────────────────────────'
  printf '%s\n' '  1) 安装并启动 IPv4 出口'
  printf '%s\n' '  2) 查看状态（含出口自测）'
  printf '%s\n' '  3) 只测出口'
  printf '%s\n' '  4) 重启隧道'
  printf '%s\n' '  5) IPv6 自检 / 救援'
  printf '%s\n' '  6) 重建开机自启（unit）'
  printf '%s\n' '  7) 卸载（停服务 + 注销设备）'
  printf '%s\n' '  8) 安装 warp 命令到 /usr/local/bin'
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
      7) ask_uninstall ;;
      8) run_action link_entry ;;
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
  warp install           注册 + 写配置 + 开机自启 + 启动
  warp uninstall         停服务、删配置、注销设备
  warp status            接口状态 + 出口自测
  warp verify            只测出口
  warp restart           重启隧道
  warp start             幂等拉起隧道（systemd 的 ExecStart 调的就是它）
  warp autostart         只重建开机自启（unit 丢了或被 disable 时用）
  warp selfcheck         IPv6 不通就撤下隧道
  warp link              把 warp 命令装到 $BIN_LINK
  warp fetch <url> <dst> 下载单个静态文件

IPv6 安全约定：
  * AllowedIPs 只有 0.0.0.0/0，没有 ::/0，不碰任何 ip6 路由/规则
  * 配置里没有 DNS 键，不会改写 /etc/resolv.conf
  * 链路起来后立即复测 IPv6，失败自动整体回滚；开机 8 秒后再测一次
EOF
}

# ------------------------------------------------------------------ 入口

args=()
for a in "$@"; do
  case "$a" in
    *) args+=("$a") ;;
  esac
done

arg() { if [ "${#args[@]}" -gt "$1" ]; then printf '%s' "${args[$1]}"; fi; }

if [ "${#args[@]}" -eq 0 ]; then cmd='panel'; else cmd="${args[0]}"; fi

case "$cmd" in
  panel|menu)         panel ;;
  install|i)          install_warp ;;
  uninstall|u|remove) uninstall_warp ;;
  status|s)           status ;;
  verify|v)           verify ;;
  restart|r)          restart_warp ;;
  bringup|start)      bringup ;;
  autostart|enable)   autostart ;;
  selfcheck|check)    selfcheck ;;
  link)               link_entry ;;
  fetch)              gh_fetch "$(arg 1)" "$(arg 2)" ;;
  help|-h|--help)     usage ;;
  *)                  usage; die "未知命令: $cmd" ;;
esac
