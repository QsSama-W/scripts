#!/usr/bin/env bash
# =============================================================================
#  宝塔面板 IPv6 端口无法访问 · 一键修复
#
#  症状：浏览器访问 https://[IPv6地址]:面板端口 报 ERR_CONNECTION_REFUSED
#  原理：面板默认只绑定 0.0.0.0（IPv4），需要写 ipv6.pl 让它改绑 ::
#
#  流程：检测 IPv4 端口（bt 14 / data/port.pl）→ 自动让面板在该端口监听 IPv6
#        → 自动放行防火墙 → 本机自测 → 打印可直接打开的面板地址
#
#  推荐这样跑（第一条顺带清掉 CRLF，粘到服务器终端里最保险）：
#    sed -i 's/\r$//' bt-ipv6-fix.sh && bash bt-ipv6-fix.sh
#
#  用法：
#    bash bt-ipv6-fix.sh            不带参数 → 进入交互菜单（推荐）
#    bash bt-ipv6-fix.sh --fix      直接执行修复（菜单里的「2) 一键修复」走这个）
#    bash bt-ipv6-fix.sh --check    只检测，不做任何改动
#    bash bt-ipv6-fix.sh --listen   查看端口监听详情
#    bash bt-ipv6-fix.sh --rollback 还原到修复前的状态
#    bash bt-ipv6-fix.sh --port N   手动指定端口
# =============================================================================

set -u

PANEL_DIR="${BT_PANEL_DIR:-/www/server/panel}"
DATA_DIR="$PANEL_DIR/data"
IPV6_FLAG="$DATA_DIR/ipv6.pl"
PORT_FLAG="$DATA_DIR/port.pl"

C_OK=$'\033[32m'; C_ER=$'\033[31m'; C_WA=$'\033[33m'; C_DIM=$'\033[2m'; C_BD=$'\033[1m'; C_END=$'\033[0m'
ok()  { printf '%s[ OK ]%s %s\n' "$C_OK" "$C_END" "$*"; }
er()  { printf '%s[FAIL]%s %s\n' "$C_ER" "$C_END" "$*"; }
wa()  { printf '%s[WARN]%s %s\n' "$C_WA" "$C_END" "$*"; }
inf() { printf '%s       %s%s\n' "$C_DIM" "$*" "$C_END"; }
hr()  { printf '%s%s%s\n' "$C_DIM" "------------------------------------------------------------" "$C_END"; }
step(){ printf '\n%s== %s ==%s\n' "$C_BD" "$*" "$C_END"; }

MODE="fix"
FORCE_PORT=""
PORT_SRC=""
PORT_DETECTED=""
ARGC=$#

SELF="$0"
case "$SELF" in /*) ;; *) SELF="$(pwd)/$SELF" ;; esac

while [ $# -gt 0 ]; do
    case "$1" in
        --check)    MODE="check" ;;
        --listen)   MODE="listen" ;;
        --fix)      MODE="fix" ;;
        --rollback) MODE="rollback" ;;
        --port)     FORCE_PORT="${2:-}"; shift ;;
        -h|--help)  awk 'NR>1 { if ($0 ~ /^#/) print; else exit }' "$0"; exit 0 ;;
        *)          er "未知参数：$1"; exit 1 ;;
    esac
    shift
done

# ---------- 端口检测：bt 14 → port.pl → 进程反查 ----------
detect_port() {
    PORT_SRC=""
    PORT_DETECTED=""
    if [ -n "$FORCE_PORT" ]; then PORT_SRC="命令行 --port"; PORT_DETECTED="$FORCE_PORT"; echo "$FORCE_PORT"; return; fi

    local p=""
    if [ -f "$PORT_FLAG" ]; then
        p=$(tr -dc '0-9' < "$PORT_FLAG")
        [ -n "$p" ] && PORT_SRC="面板端口文件 data/port.pl"
    fi

    if [ -z "$p" ] && command -v bt >/dev/null 2>&1; then
        local raw
        raw=$(timeout 8 bt 14 2>/dev/null | tr -d '\r')
        [ -z "$raw" ] && raw=$(timeout 8 bt default 2>/dev/null | tr -d '\r')
        p=$(printf '%s\n' "$raw" | grep -E 'https?://' | grep -oE ':[0-9]{2,5}' \
            | tail -1 | tr -dc '0-9')
        [ -n "$p" ] && PORT_SRC="bt 14 输出的面板地址"
    fi

    if [ -z "$p" ]; then
        p=$(ss -lntp 2>/dev/null \
            | awk '/python|BT-Panel|bt-panel/ {print $4}' \
            | sed 's/.*://' | grep -E '^[0-9]+$' | head -1)
        [ -n "$p" ] && PORT_SRC="面板进程的监听端口"
    fi

    PORT_DETECTED="$p"
    echo "$p"
}

# ---------- 监听状态：v6 / v4 / none ----------
raw_listen() {
    if ss -lntH >/dev/null 2>&1; then
        ss -lntH 2>/dev/null
    else
        netstat -lnt 2>/dev/null | tail -n +3
    fi
}

listen_state() {
    local port="$1" out
    [ -z "$port" ] && { echo "none"; return; }
    out=$(raw_listen | awk -v p=":$port\$" '$4 ~ p {print $4}')
    if [ -z "$out" ]; then echo "none"; return; fi
    if echo "$out" | grep -qE '^(\[::\]|\*):'; then echo "v6"; else echo "v4"; fi
}

show_listen() {
    local port="$1"
    if ss -lntH >/dev/null 2>&1; then
        ss -lntp 2>/dev/null | awk -v p=":$port\$" 'NR==1 || $4 ~ p' | sed 's/^/       /'
    else
        netstat -lntp 2>/dev/null | awk -v p=":$port\$" 'NR<3 || $4 ~ p' | sed 's/^/       /'
    fi
}

wait_v6() {
    local port="$1" i
    for i in $(seq 1 20); do
        if [ "$(listen_state "$port")" = "v6" ]; then return 0; fi
        sleep 1
    done
    return 1
}

restart_bt() {
    if [ -x /etc/init.d/bt ]; then
        /etc/init.d/bt restart >/dev/null 2>&1
    elif command -v systemctl >/dev/null 2>&1 && [ -f /usr/lib/systemd/system/bt.service ]; then
        systemctl restart bt >/dev/null 2>&1
    else
        bt restart >/dev/null 2>&1
    fi
}

# ---------- 本机公网 IPv6 ----------
public_v6() {
    ip -6 addr show scope global 2>/dev/null \
        | awk '/inet6/ {print $2}' | cut -d/ -f1 \
        | grep -vE '^(fe80|fd|fc)' | head -1
}

# ---------- 防火墙 ----------
fw_status() {
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then echo ufw; return; fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then echo firewalld; return; fi
    if command -v ip6tables >/dev/null 2>&1; then echo ip6tables; return; fi
    echo none
}

fw_check() {
    local port="$1" kind
    kind=$(fw_status)
    case "$kind" in
        ufw)
            if ufw status 2>/dev/null | grep -qE "(^|[^0-9])$port(/tcp)?"; then
                ok "ufw 已放行 $port"
            else
                wa "ufw 未放行 $port"
            fi
            if grep -qiE '^IPV6="?yes' /etc/default/ufw 2>/dev/null; then
                ok "ufw 的 IPv6 支持已开启"
            else
                wa "ufw 未启用 IPv6（/etc/default/ufw 的 IPV6=yes）"
                inf "修复：sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw && ufw reload"
            fi
            ;;
        firewalld)
            if firewall-cmd --list-ports 2>/dev/null | tr ' ' '\n' | grep -qx "$port/tcp"; then
                ok "firewalld 已放行 $port/tcp"
            else
                wa "firewalld 未放行 $port/tcp"
            fi
            ;;
        ip6tables)
            if ip6tables -S INPUT 2>/dev/null | grep -q -- "--dport $port"; then
                ok "ip6tables 已有 $port 规则"
            else
                inf "ip6tables 未见 $port 规则（能访问时通常可忽略）"
            fi
            ;;
        *) inf "未检测到本机防火墙" ;;
    esac
    inf "云厂商控制台防火墙需单独放行 ::/0 入站（Hetzner / 阿里云 / 腾讯云都有这一层）"
}

fw_open() {
    local port="$1" kind
    kind=$(fw_status)
    case "$kind" in
        ufw)
            grep -qiE '^IPV6="?yes' /etc/default/ufw 2>/dev/null || {
                wa "ufw 未启用 IPv6，v6 规则不会生效"
                inf "请执行：sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw && ufw reload"
            }
            if ufw status 2>/dev/null | grep -qE "(^|[^0-9])$port(/tcp)?"; then
                ok "ufw 已放行 $port，无需改动"
            elif ufw allow "$port"/tcp >/dev/null 2>&1; then
                ok "已自动执行 ufw allow $port/tcp（同时作用于 IPv4/IPv6）"
                inf "撤销：ufw delete allow $port/tcp"
            else
                wa "ufw 放行失败，请手动执行：ufw allow $port/tcp"
            fi
            ;;
        firewalld)
            if firewall-cmd --list-ports 2>/dev/null | tr ' ' '\n' | grep -qx "$port/tcp"; then
                ok "firewalld 已放行 $port/tcp，无需改动"
            elif firewall-cmd --permanent --add-port="$port"/tcp >/dev/null 2>&1 \
                 && firewall-cmd --reload >/dev/null 2>&1; then
                ok "已自动放行 firewalld $port/tcp"
                inf "撤销：firewall-cmd --permanent --remove-port=$port/tcp && firewall-cmd --reload"
            else
                wa "firewalld 放行失败，请手动执行"
            fi
            ;;
        ip6tables)
            if ip6tables -S INPUT 2>/dev/null | grep -q -- "--dport $port"; then
                ok "ip6tables 已有 $port 规则，无需改动"
            elif ip6tables -I INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; then
                ok "已自动插入 ip6tables 放行 $port/tcp"
                inf "撤销：ip6tables -D INPUT -p tcp --dport $port -j ACCEPT"
                inf "持久化：CentOS 用 service ip6tables save；Debian/Ubuntu 装 iptables-persistent"
            else
                wa "ip6tables 写入失败，请手动执行"
            fi
            ;;
        *) inf "未检测到本机防火墙，跳过" ;;
    esac
}

# ---------- 面板自测 ----------
probe() {
    local url="$1" c
    c=$(curl -g -6 -k -m 5 -o /dev/null -w '%{http_code}' "$url" 2>/dev/null)
    c=$(printf '%s' "$c" | tr -dc '0-9')
    [ -z "$c" ] && c="000"
    printf '%s' "$c"
}

self_test() {
    local port="$1" code
    code=$(probe "https://[::1]:$port")
    case "$code" in
        200|301|302|401|403) ok "本机 https://[::1]:$port 返回 $code，面板正常应答" ;;
        000)  wa "本机 https://[::1]:$port 无应答（面板可能未开 SSL，或尚未监听 IPv6）"
              code=$(probe "http://[::1]:$port")
              if [ "$code" != "000" ]; then ok "本机 http://[::1]:$port 返回 $code，面板正常应答"; fi ;;
        *)    inf "本机 https://[::1]:$port 返回 $code" ;;
    esac
}

# =============================================================================
#  交互菜单
# =============================================================================
menu() {
    local ch port st txt rc
    while :; do
        detect_port >/dev/null
        port="$PORT_DETECTED"
        st=$(listen_state "$port")
        case "$st" in
            v6)   txt="已在监听 IPv6（正常）" ;;
            v4)   txt="只监听 IPv4 —— 需要修复" ;;
            none) txt="端口上没有进程在监听 —— 面板可能没运行" ;;
            *)    txt="未知" ;;
        esac
        printf '\n'
        printf '%s\n' "============================================================"
        printf '  %s宝塔面板 IPv6 修复工具%s\n' "$C_BD" "$C_END"
        printf '%s\n' "============================================================"
        printf '  面板端口：%s   （来源：%s）\n' "${port:-未识别}" "${PORT_SRC:-无}"
        printf '  当前状态：%s\n' "$txt"
        printf '%s\n' "------------------------------------------------------------"
        printf '%s\n' "  1) 检测（只读，先跑这个看看）"
        printf '%s\n' "  2) 一键修复（开 IPv6 监听 + 放行防火墙）"
        printf '%s\n' "  3) 查看端口监听详情"
        printf '%s\n' "  4) 还原到修复前"
        printf '%s\n' "  0) 退出"
        printf '%s\n' "------------------------------------------------------------"
        printf '请输入序号后回车 [0-4]：'
        read -r ch || exit 0
        case "$ch" in
            1) bash "$SELF" --check ;;
            2) bash "$SELF" --fix ;;
            3) bash "$SELF" --listen ;;
            4) bash "$SELF" --rollback ;;
            0|q|Q|"") exit 0 ;;
            *) printf '无效输入，请重新选择\n'; continue ;;
        esac
        rc=$?
        [ "$rc" -ne 0 ] && wa "上一动作退出码 $rc"
        printf '\n按回车返回菜单（Ctrl+C 退出）...'
        read -r ch || exit 0
    done
}

# =============================================================================
#  环境检查
# =============================================================================
if [ "$(id -u)" -ne 0 ]; then
    er "请用 root 执行（或 sudo bash $0）"
    exit 1
fi
if [ ! -d "$PANEL_DIR" ]; then
    er "未找到 $PANEL_DIR，这台机器上可能没装宝塔面板"
    exit 1
fi

if [ "$ARGC" -eq 0 ] && [ -t 0 ] && [ "$MODE" = "fix" ]; then
    menu
    exit 0
fi

# =============================================================================
#  回滚
# =============================================================================
if [ "$MODE" = "rollback" ]; then
    latest=$(ls -1t "$DATA_DIR"/ipv6.pl.bak.* 2>/dev/null | head -1)
    if [ -z "$latest" ]; then
        er "没有找到备份文件（$DATA_DIR/ipv6.pl.bak.*），无法还原"
        exit 1
    fi
    if [ -f "$IPV6_FLAG" ]; then
        cp -p "$IPV6_FLAG" "$DATA_DIR/ipv6.pl.before-rollback.$(date +%Y%m%d%H%M%S)"
    fi
    case "$latest" in
        *.absent) rm -f "$IPV6_FLAG"; ok "原状态为『未开启 IPv6 监听』，已删除 ipv6.pl" ;;
        *)        cp -p "$latest" "$IPV6_FLAG"; ok "已用备份还原：$latest" ;;
    esac
    restart_bt
    sleep 2
    detect_port >/dev/null; PORT="$PORT_DETECTED"
    [ -n "$PORT" ] && { echo "当前监听："; show_listen "$PORT"; }
    exit 0
fi

# =============================================================================
#  查看监听详情
# =============================================================================
if [ "$MODE" = "listen" ]; then
    detect_port >/dev/null; PORT="$PORT_DETECTED"
    if [ -z "$PORT" ]; then er "没识别到端口，请用 --port 指定"; exit 1; fi
    hr
    printf '面板端口：%s（来源：%s）\n' "$PORT" "${PORT_SRC:-未知}"
    printf '监听状态：%s\n' "$(listen_state "$PORT")"
    hr
    show_listen "$PORT"
    hr
    exit 0
fi

# =============================================================================
#  主流程
# =============================================================================
detect_port >/dev/null; PORT="$PORT_DETECTED"
if [ -z "$PORT" ]; then
    er "无法自动确定面板端口，请指定：bash $0 --port 40472"
    exit 1
fi

step "第 1 步：检测"
printf '  面板端口：%s\n' "$PORT"
inf "端口来源：${PORT_SRC:-未知}"
if [ -f "$IPV6_FLAG" ]; then
    inf "ipv6.pl 当前内容：$(head -c 40 "$IPV6_FLAG" 2>/dev/null)"
else
    inf "ipv6.pl 不存在（即从未开启 IPv6 监听）"
fi

if [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" = "1" ]; then
    er "系统层面 IPv6 被禁用（disable_ipv6=1），任何配置都不会生效"
    inf "修复：sysctl -w net.ipv6.conf.all.disable_ipv6=0，并检查 /etc/sysctl.conf"
    exit 1
fi

V6ADDR=$(public_v6)
if [ -n "$V6ADDR" ]; then
    ok "系统公网 IPv6：$V6ADDR"
else
    wa "系统没有取到公网 IPv6 地址，修复后仍然访问不了，需要先在云控制台给机器分配 IPv6"
fi

STATE=$(listen_state "$PORT")
case "$STATE" in
    v6)
        ok "端口 $PORT 已在监听 IPv6，无需修复"
        show_listen "$PORT"
        step "第 2 步：防火墙"; fw_check "$PORT"
        step "第 3 步：本机自测"; self_test "$PORT"
        hr
        printf '打开面板：%shttps://[%s]:%s%s\n' "$C_BD" "${V6ADDR:-你的IPv6}" "$PORT" "$C_END"
        hr
        echo "若浏览器仍打不开，问题不在面板本身："
        inf "1. 本机网络是否有 IPv6 —— 换手机流量热点再试一次"
        inf "2. 云厂商控制台防火墙是否放行 ::/0 的 $PORT 端口"
        exit 0
        ;;
    none)
        er "端口 $PORT 上没有任何进程在监听，面板可能没在运行"
        inf "先执行 bt status 看状态，或 bt start 启动后再跑本脚本"
        exit 2
        ;;
    v4)
        wa "端口 $PORT 只监听 IPv4（0.0.0.0），这就是 IPv6 被拒绝的原因"
        show_listen "$PORT"
        ;;
esac

if [ "$MODE" = "check" ]; then
    step "第 2 步：防火墙"; fw_check "$PORT"
    step "第 3 步：本机自测"; self_test "$PORT"
    hr
    echo "检测完成。选择「2) 一键修复」即可自动处理。"
    exit 0
fi

step "第 2 步：让面板在 $PORT 上监听 IPv6"
BK="$DATA_DIR/ipv6.pl.bak.$(date +%Y%m%d%H%M%S)"
if [ -f "$IPV6_FLAG" ]; then
    cp -p "$IPV6_FLAG" "$BK"
    ok "已备份原配置 → $BK"
else
    BK="$BK.absent"
    : > "$BK"
    ok "原无 ipv6.pl，已做『不存在』标记备份 → $BK"
fi

FIXED=0
for VAL in '::' 'True' '1'; do
    printf '%s' "$VAL" > "$IPV6_FLAG"
    inf "写入 ipv6.pl = '$VAL'，重启面板中 ..."
    restart_bt
    if wait_v6 "$PORT"; then
        ok "端口 $PORT 现在监听 IPv6（ipv6.pl = '$VAL'）"
        FIXED=1
        break
    fi
    wa "写入 '$VAL' 未生效，换下一个格式重试"
done

if [ "$FIXED" -eq 0 ]; then
    er "三种格式均未生效，已还原为修复前状态"
    case "$BK" in
        *.absent) rm -f "$IPV6_FLAG" ;;
        *)        cp -p "$BK" "$IPV6_FLAG" ;;
    esac
    restart_bt
    hr
    echo "可能原因："
    inf "1. 面板版本过老，不支持 IPv6 监听 —— 建议 bt 16 修复面板 / 升级 9.x"
    inf "2. 面板被安全插件接管了监听地址"
    inf "3. 面板进程异常，查看 /www/server/panel/logs/error.log"
    exit 3
fi

step "第 3 步：防火墙放行 $PORT"
fw_open "$PORT"

step "第 4 步：本机自测"
show_listen "$PORT"
self_test "$PORT"

hr
printf '\n  修复完成，打开面板：\n\n'
printf '      %shttps://[%s]:%s%s\n\n' "$C_BD" "${V6ADDR:-你的IPv6}" "$PORT" "$C_END"
inf "打不开时先确认本机有 IPv6（换手机热点试），再查云控制台防火墙的 ::/0 规则"
inf "回滚：bash $0 --rollback"
hr
