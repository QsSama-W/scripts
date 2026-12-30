#!/usr/bin/env bash
# =============================================================================
#  宝塔面板 / UFW IPv4 防火墙规则丢失 · 一键修复
#
#  症状：ufw status 里同一端口只剩 (v6) 的 ALLOW 规则，IPv4 的放行规则丢失，
#        宝塔「安全 → 防火墙」里看不到端口放行。
#  原理：UFW 每条规则会同时写入 /etc/ufw/user.rules（IPv4）和
#        /etc/ufw/user6.rules（IPv6）。本脚本读取 user6.rules 里的
#        ### tuple ### 规则，把可对应的 allow/limit 规则补回 IPv4。
#        带 IPv6 专属地址、网卡限定、app 的规则不自动迁移，只列出来。
#
#  用法：
#    bash bt-ipv4-fix.sh              不带参数 → 交互菜单（推荐）
#    bash bt-ipv4-fix.sh --check      只检测，不做任何改动
#    bash bt-ipv4-fix.sh --fix        直接修复（先备份 /etc/ufw 规则）
#    bash bt-ipv4-fix.sh --list       查看当前 ufw 规则
#    bash bt-ipv4-fix.sh --rollback   还原到修复前
# =============================================================================

set -u
PATH="$PATH:/usr/sbin:/sbin"

UFW_DIR="${UFW_DIR:-/etc/ufw}"
USER_RULES="$UFW_DIR/user.rules"
USER6_RULES="$UFW_DIR/user6.rules"
BACKUP_ROOT="${BT_IPV4_FIX_BACKUP_DIR:-/root/ufw-ipv4-fix-backups}"

C_OK=$'\033[32m'; C_ER=$'\033[31m'; C_WA=$'\033[33m'; C_DIM=$'\033[2m'; C_BD=$'\033[1m'; C_END=$'\033[0m'
ok()  { printf '%s[ OK ]%s %s\n' "$C_OK" "$C_END" "$*"; }
er()  { printf '%s[FAIL]%s %s\n' "$C_ER" "$C_END" "$*"; }
wa()  { printf '%s[WARN]%s %s\n' "$C_WA" "$C_END" "$*"; }
inf() { printf '%s       %s%s\n' "$C_DIM" "$*" "$C_END"; }
hr()  { printf '%s%s%s\n' "$C_DIM" "------------------------------------------------------------" "$C_END"; }
step(){ printf '\n%s== %s ==%s\n' "$C_BD" "$*" "$C_END"; }

MODE="fix"
ARGC=$#

while [ $# -gt 0 ]; do
    case "$1" in
        --check)        MODE="check" ;;
        --fix)          MODE="fix" ;;
        --list|--rules) MODE="list" ;;
        --rollback)     MODE="rollback" ;;
        -h|--help)      awk 'NR>1 { if ($0 ~ /^#/) print; else exit }' "$0"; exit 0 ;;
        *)              er "未知参数：$1"; exit 1 ;;
    esac
    shift
done

SELF="$0"
case "$SELF" in /*) ;; *) SELF="$(pwd)/$SELF" ;; esac

ufw_active() {
    ufw status 2>/dev/null | head -n 1 | grep -q '^Status: active'
}

# 打印规则文件里的 ### tuple ### 行（去掉前缀与 comment 后缀）
tuple_lines() {
    [ -r "$1" ] || return 0
    awk '
        /^### tuple ### / {
            line = $0
            sub(/^### tuple ###[ \t]+/, "", line)
            sub(/[ \t]+comment=.*$/, "", line)
            print line
        }
    ' "$1"
}

# 把一条 tuple 解析到 T_* 全局变量
# tuple 字段：action proto dport dst sport src [dapp sapp] ifaces
parse_tuple() {
    local -a f
    read -r -a f <<< "$1"
    local n=${#f[@]}
    (( n >= 6 )) || return 1
    T_ACTION="${f[0]}"
    T_PROTO="${f[1]}"
    T_DPORT="${f[2]}"
    T_DST="${f[3]}"
    T_SPORT="${f[4]}"
    T_SRC="${f[5]}"
    T_DAPP=""; T_SAPP=""; T_IFACES=""
    case "$n" in
        9) T_DAPP="${f[6]}"; T_SAPP="${f[7]}"; T_IFACES="${f[8]}" ;;
        8) T_DAPP="${f[6]}"; T_SAPP="${f[7]}"; T_IFACES="in" ;;
        7) T_IFACES="${f[6]}" ;;
        6) T_IFACES="in" ;;
        *) return 1 ;;
    esac
    [ "$T_DAPP" = "-" ] && T_DAPP=""
    [ "$T_SAPP" = "-" ] && T_SAPP=""
    return 0
}

# 规范化对比键：v6 的 ::/0 视同 v4 的 0.0.0.0/0
canon_tuple() {
    parse_tuple "$1" || return 1
    local src="$T_SRC" dst="$T_DST"
    [ "$src" = "::/0" ] && src="0.0.0.0/0"
    [ "$dst" = "::/0" ] && dst="0.0.0.0/0"
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$T_ACTION" "$T_PROTO" "$T_DPORT" "$dst" "$T_SPORT" "$src" "$T_DAPP" "$T_SAPP" "$T_IFACES"
}

# 判断当前 T_* 是否可自动补回 IPv4；可补返回 0，不可补返回 1 并设置 SKIP_WHY
mirrorable() {
    SKIP_WHY=""
    case "$T_ACTION" in
        allow|limit) ;;
        *) SKIP_WHY="动作 $T_ACTION（只自动迁移 allow/limit）"; return 1 ;;
    esac
    if [ -n "$T_DAPP$T_SAPP" ]; then SKIP_WHY="app 规则"; return 1; fi
    if [ "$T_SRC" != "::/0" ] || [ "$T_DST" != "::/0" ]; then SKIP_WHY="带 IPv6 源/目标地址"; return 1; fi
    if [ "$T_SPORT" != "any" ]; then SKIP_WHY="带源端口"; return 1; fi
    if [ "$T_DPORT" = "any" ]; then SKIP_WHY="全端口规则"; return 1; fi
    case "$T_IFACES" in
        in|out) ;;
        *) SKIP_WHY="带网卡限定（$T_IFACES）"; return 1 ;;
    esac
    case "$T_PROTO" in
        tcp|udp|any) ;;
        *) SKIP_WHY="协议 $T_PROTO"; return 1 ;;
    esac
    return 0
}

# 用当前 T_* 生成 ufw 参数（如 "allow 25/tcp" 或 "allow out 53/udp"）
build_cmd() {
    local spec="$T_DPORT"
    [ "$T_PROTO" != "any" ] && spec="$spec/$T_PROTO"
    if [ "$T_ACTION" = "limit" ]; then
        if [ "$T_IFACES" = "out" ]; then printf 'limit out %s' "$spec"; else printf 'limit %s' "$spec"; fi
    else
        if [ "$T_IFACES" = "out" ]; then printf 'allow out %s' "$spec"; else printf 'allow %s' "$spec"; fi
    fi
}

V4_TOTAL=0
V6_TOTAL=0
V6_MISSING=0
declare -A V4_KEYS=()
TO_ADD=()
TO_ADD_CMD=()
SKIPPED=()
SKIPPED_WHY=()

compute_plan() {
    local t k
    V4_KEYS=()
    V4_TOTAL=0
    while IFS= read -r t; do
        [ -z "$t" ] && continue
        V4_TOTAL=$((V4_TOTAL + 1))
        k=$(canon_tuple "$t") || continue
        V4_KEYS["$k"]=1
    done < <(tuple_lines "$USER_RULES")

    V6_TOTAL=0
    V6_MISSING=0
    TO_ADD=(); TO_ADD_CMD=(); SKIPPED=(); SKIPPED_WHY=()
    local -A seen=()
    while IFS= read -r t; do
        [ -z "$t" ] && continue
        V6_TOTAL=$((V6_TOTAL + 1))
        k=$(canon_tuple "$t") || continue
        [ -n "${V4_KEYS[$k]+x}" ] && continue
        [ -n "${seen[$k]+x}" ] && continue
        seen["$k"]=1
        V6_MISSING=$((V6_MISSING + 1))
        parse_tuple "$t" || continue
        if mirrorable; then
            TO_ADD+=("$t")
            TO_ADD_CMD+=("$(build_cmd)")
        else
            SKIPPED+=("$t")
            SKIPPED_WHY+=("$SKIP_WHY")
        fi
    done < <(tuple_lines "$USER6_RULES")
}

print_report() {
    printf '  IPv4 规则（user.rules）：%s 条\n' "$V4_TOTAL"
    printf '  IPv6 规则（user6.rules）：%s 条\n' "$V6_TOTAL"
    if [ "$V6_TOTAL" -eq 0 ]; then
        wa "user6.rules 里没有读到 ### tuple ### 规则，无法比对"
        return 0
    fi
    if [ "$V6_MISSING" -eq 0 ]; then
        ok "IPv4 规则完整：IPv6 里的规则都能在 IPv4 找到对应"
        return 0
    fi
    wa "IPv6 里有 $V6_MISSING 条规则在 IPv4 中找不到对应"
    if [ "${#TO_ADD[@]}" -gt 0 ]; then
        printf '\n  可自动补回的 IPv4 规则（%s 条）：\n' "${#TO_ADD[@]}"
        local i
        for i in "${!TO_ADD[@]}"; do
            printf '    ufw %s\n' "${TO_ADD_CMD[$i]}"
        done
    fi
    if [ "${#SKIPPED[@]}" -gt 0 ]; then
        printf '\n  无法自动对应、需手工处理（%s 条）：\n' "${#SKIPPED[@]}"
        local i
        for i in "${!SKIPPED[@]}"; do
            printf '    [%s] %s\n' "${SKIPPED_WHY[$i]}" "${SKIPPED[$i]}"
        done
    fi
}

do_check() {
    step "第 1 步：ufw 状态"
    ufw status verbose 2>/dev/null | head -n 4 | sed 's/^/  /'
    if ! ufw_active; then
        wa "ufw 当前不是 active（未启用），规则补了也不会生效"
    fi
    if [ ! -r "$USER_RULES" ]; then er "读不到 $USER_RULES"; return 1; fi
    if [ ! -r "$USER6_RULES" ]; then er "读不到 $USER6_RULES"; return 1; fi

    step "第 2 步：对比 IPv4 / IPv6 规则"
    compute_plan
    print_report
    printf '\n'
    hr
    if [ "$V6_TOTAL" -eq 0 ]; then
        return 0
    fi
    if [ "$V6_MISSING" -eq 0 ]; then
        ok "无需修复。"
        return 0
    fi
    if [ "${#TO_ADD[@]}" -eq 0 ]; then
        wa "没有可自动补回的规则，请按上面的清单手工处理。"
        return 0
    fi
    if [ "$MODE" = "check" ]; then
        inf "修复：bash $SELF --fix"
    fi
    return 0
}

do_fix() {
    do_check || return 1
    if [ "$V6_MISSING" -eq 0 ]; then return 0; fi
    if [ "${#TO_ADD[@]}" -eq 0 ]; then er "没有可自动补回的规则"; return 1; fi

    step "第 3 步：备份 /etc/ufw 规则"
    local ts bk
    ts=$(date +%Y%m%d-%H%M%S)
    bk="$BACKUP_ROOT/$ts"
    if ! mkdir -p "$bk"; then er "无法创建备份目录 $bk"; return 1; fi
    if ! cp -a "$USER_RULES" "$bk/user.rules"; then er "备份 user.rules 失败"; return 1; fi
    cp -a "$USER6_RULES" "$bk/user6.rules" 2>/dev/null || true
    ufw status verbose > "$bk/status.before.txt" 2>&1 || true
    ok "已备份 → $bk"

    step "第 4 步：补回 IPv4 规则"
    local i cmd out
    local -a args
    for i in "${!TO_ADD[@]}"; do
        cmd="${TO_ADD_CMD[$i]}"
        read -r -a args <<< "$cmd"
        if out=$(ufw "${args[@]}" 2>&1); then
            ok "ufw $cmd"
        else
            er "ufw $cmd 失败：$out"
        fi
    done

    step "第 5 步：复核"
    compute_plan
    print_report
    printf '\n'
    hr
    if [ "$V6_MISSING" -eq 0 ]; then
        ok "修复完成：IPv4 缺失规则已补回"
        inf "备份：$bk"
        inf "回滚：bash $SELF --rollback"
        inf "验证：ufw status verbose"
        return 0
    fi
    if [ "${#TO_ADD[@]}" -gt 0 ]; then
        er "仍有 ${#TO_ADD[@]} 条可自动补回的规则没有补上，请看上面的清单"
        return 1
    fi
    wa "可自动对应的 IPv4 规则已补回；还有 $V6_MISSING 条需手工处理（见上）"
    inf "备份：$bk"
    inf "回滚：bash $SELF --rollback"
    return 0
}

do_rollback() {
    step "回滚"
    local latest
    latest=$(ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | sort -r | head -n 1)
    if [ -z "$latest" ]; then
        er "没有找到备份（$BACKUP_ROOT）"
        return 1
    fi
    latest="${latest%/}"
    if [ ! -f "$latest/user.rules" ]; then
        er "备份不完整：$latest"
        return 1
    fi
    printf '  使用备份：%s\n' "$latest"
    if ! cp -a "$latest/user.rules" "$USER_RULES"; then er "还原 user.rules 失败"; return 1; fi
    if [ -f "$latest/user6.rules" ]; then
        cp -a "$latest/user6.rules" "$USER6_RULES" 2>/dev/null || true
    fi
    if ufw reload >/dev/null 2>&1; then
        ok "已还原并重载 ufw"
    else
        wa "已还原文件，但 ufw reload 失败，请手动执行：ufw reload"
    fi
    wa "注意：回滚会回到修复前的状态（IPv4 规则仍然缺失），当前 SSH 可能断开"
    return 0
}

menu() {
    local ch
    while :; do
        compute_plan 2>/dev/null || true
        printf '\n'
        printf '============================================================\n'
        printf '  %s宝塔面板 IPv4 防火墙规则修复工具%s\n' "$C_BD" "$C_END"
        printf '============================================================\n'
        if ufw_active; then printf '  ufw：active\n'; else printf '  ufw：未启用 / 不可用\n'; fi
        printf '  IPv4 规则 %s 条 / IPv6 规则 %s 条 / 缺 IPv4 对应 %s 条\n' "$V4_TOTAL" "$V6_TOTAL" "$V6_MISSING"
        printf '%s\n' '------------------------------------------------------------'
        printf '%s\n' '  1) 检测（只读，先跑这个看看）'
        printf '%s\n' '  2) 一键修复（从 IPv6 规则补回 IPv4 放行）'
        printf '%s\n' '  3) 查看 ufw 规则详情'
        printf '%s\n' '  4) 回滚到修复前'
        printf '%s\n' '  0) 退出'
        printf '%s\n' '------------------------------------------------------------'
        printf '请输入序号后回车 [0-4]：'
        read -r ch || exit 0
        case "$ch" in
            1) bash "$SELF" --check ;;
            2) bash "$SELF" --fix ;;
            3) bash "$SELF" --list ;;
            4) bash "$SELF" --rollback ;;
            0|q|Q|"") exit 0 ;;
            *) printf '无效输入，请重新选择\n'; continue ;;
        esac
        printf '\n按回车返回菜单（Ctrl+C 退出）...'
        read -r ch || exit 0
    done
}

if [ "$(id -u)" -ne 0 ]; then
    er "请用 root 执行（或 sudo bash $0）"
    exit 1
fi

if ! command -v ufw >/dev/null 2>&1; then
    er "未找到 ufw 命令（本脚本只支持 ufw 防火墙）"
    exit 1
fi

if [ "$ARGC" -eq 0 ] && [ -t 0 ] && [ "$MODE" = "fix" ]; then
    menu
    exit 0
fi

case "$MODE" in
    check)    do_check ;;
    fix)      do_fix ;;
    list)     ufw status verbose ;;
    rollback) do_rollback ;;
esac
exit $?
