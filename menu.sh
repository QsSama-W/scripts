#!/bin/sh
# ==========================================
# 一键脚本管理器
# 兼容 Debian(dash) / Alpine(busybox ash)
#
# 用法:
#   sh menu.sh              交互菜单
#   sh menu.sh --list       只列出脚本编号
#   sh menu.sh --run 12     直接执行第 12 项
#   QS_README=/path/README.md sh menu.sh   用本地 README（离线调试）
# ==========================================

VERSION="v2.0.0"

RAW="https://raw.githubusercontent.com/QsSama-W/scripts/main"
# GitHub raw 直连不通时的加速前缀（按顺序尝试）
MIRRORS="https://ghfast.top/ https://gh-proxy.com/ https://ghproxy.net/"

# 临时目录：优先 /tmp（Windows 下 TMPDIR 可能是带反斜杠的路径，rm 会失败）
if [ -d /tmp ] && [ -w /tmp ]; then
    BASE_DIR="/tmp"
else
    BASE_DIR="${TMPDIR:-.}"
fi
BASE_DIR=${BASE_DIR%/}
DIR="${BASE_DIR}/qs-menu.$$"
WORK="$DIR/work"
ITEMS="$DIR/items.tsv"
CMDS="$DIR/cmds.tsv"

# dash 没有 RANDOM，README 里的命令用 ?t=$RANDOM 做防缓存
[ -n "${RANDOM:-}" ] || RANDOM=$(date +%s 2>/dev/null || echo 1)

# 颜色：非终端自动关闭，避免日志里全是转义符
if [ -t 1 ]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; DIM=''; NC=''
fi

die()  { printf '%b\n' "${RED}错误: $*${NC}" >&2; exit 1; }
ok()   { printf '%b\n' "${GREEN}[+]${NC} $*"; }
warn() { printf '%b\n' "${YELLOW}[!]${NC} $*"; }
info() { printf '%b\n' "${BOLD}[*]${NC} $*"; }

# ---------- 清理（变量先初始化，绝不动未定义路径）----------
cleanup() {
    [ -d "$DIR" ] && rm -rf "$DIR" 2>/dev/null
    [ "$0" = "/tmp/menu.sh" ] && rm -f /tmp/menu.sh 2>/dev/null
    return 0
}
trap cleanup EXIT HUP INT TERM

mkdir -p "$WORK" || die "无法创建临时目录 $WORK"

# 顺手清掉 1 小时前异常退出残留的临时目录
find "$BASE_DIR" -maxdepth 1 -name 'qs-menu.*' -mmin +60 -exec rm -rf {} + 2>/dev/null || true

# ---------- 下载 README ----------
fetch_readme() {
    if [ -n "${QS_README:-}" ]; then
        [ -f "$QS_README" ] || return 1
        cp "$QS_README" "$DIR/README.md" 2>/dev/null || return 1
        return 0
    fi
    URL="${RAW}/README.md?t=$(date +%s 2>/dev/null || echo 0)"
    for prefix in "" $MIRRORS; do
        u="${prefix}${URL}"
        if command -v curl >/dev/null 2>&1; then
            curl -fsSL --connect-timeout 8 --max-time 30 "$u" -o "$DIR/README.md" 2>/dev/null \
                && [ -s "$DIR/README.md" ] && return 0
        fi
        if command -v wget >/dev/null 2>&1; then
            wget -q -T 15 -O "$DIR/README.md" "$u" 2>/dev/null \
                && [ -s "$DIR/README.md" ] && return 0
        fi
    done
    return 1
}

# ---------- 解析：脚本清单（分组/文件名/说明）----------
parse_items() {
    awk -F'|' '
        BEGIN { OFS="\t"; cat="其他" }
        { sub(/\r$/, "") }
        /^\|[[:space:]]*\*\*/ {
            c = $2
            gsub(/[*[:space:]]/, "", c)
            if (c != "") cat = c
            next
        }
        $2 ~ /`[^`]+\.sh`/ {
            n = $2; d = $3
            gsub(/`/, "", n)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", n)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", d)
            if (n ~ /\.sh$/) print cat, n, d
        }
    ' "$DIR/README.md" > "$ITEMS"
}

# ---------- 解析：一键命令（按脚本名索引）----------
parse_cmds() {
    awk '
        { sub(/\r$/, "") }
        /```/ {
            if (in_code) {
                in_code = 0
                if (cmd != "") {
                    if (explicit != "") {
                        map[explicit] = cmd
                    } else {
                        n = split(cmd, p, " ")
                        for (i = 1; i <= n; i++) {
                            if (p[i] ~ /\.sh(\?|$)/) {
                                gsub(/\?.*$/, "", p[i])
                                gsub(/.*\//, "", p[i])
                                map[p[i]] = cmd
                                break
                            }
                        }
                    }
                    cmd = ""
                }
            } else {
                in_code = 1
                explicit = ""
            }
            next
        }
        !in_code { next }
        /^[[:space:]]*#/ {
            t = $0
            sub(/^[[:space:]]*#[[:space:]]*/, "", t)
            sub(/[[:space:]]*$/, "", t)
            if (t ~ /\.sh$/) explicit = t
            next
        }
        NF > 0 {
            if (cmd == "") cmd = $0
            else cmd = cmd " && " $0
        }
        END {
            for (k in map) print k "\t" map[k]
        }
    ' "$DIR/README.md" > "$CMDS"
}

# ---------- 渲染菜单 ----------
COUNT=0
show_menu() {
    printf '%b\n' "${CYAN}${BOLD}========================================${NC}"
    printf '%b\n' "${CYAN}${BOLD} 一键脚本管理器 ${VERSION}${NC}"
    printf '%b\n' "${CYAN}${BOLD}========================================${NC}"
    printf '%b\n' "${DIM} 共 ${COUNT} 个脚本${NC}"
    if [ "$(id -u 2>/dev/null || echo 0)" -ne 0 ]; then
        printf '%b\n' "${YELLOW} 注意: 当前非 root，多数脚本需要 root 才能正常执行${NC}"
    fi
    echo ""
    IDX=0
    LAST=""
    while IFS="$(printf '\t')" read -r cat name desc; do
        [ -n "$cat" ] || continue
        IDX=$((IDX + 1))
        if [ "$cat" != "$LAST" ]; then
            printf '\n %b\n' "${BOLD}${CYAN}▌${cat}${NC}"
            LAST="$cat"
        fi
        printf '  %b%2d%b  %-24s %b%s%b\n' \
            "$GREEN" "$IDX" "$NC" "$name" "$DIM" "$desc" "$NC"
    done < "$ITEMS"
    echo ""
    printf '%b\n' "${DIM}----------------------------------------${NC}"
    printf '  %b0%b  退出    %br%b  刷新列表\n' "$RED" "$NC" "$YELLOW" "$NC"
    printf '%b\n' "${DIM}----------------------------------------${NC}"
}

lookup() {
    awk -F'\t' -v n="$1" 'NR==n { print $2 "\t" $3 }' "$ITEMS"
}

find_cmd() {
    awk -F'\t' -v k="$1" '$1 == k { print $2; exit }' "$CMDS"
}

run_item() {
    n="$1"
    [ "$n" -ge 1 ] && [ "$n" -le "$COUNT" ] || { warn "编号超出范围 1-$COUNT"; return 1; }
    row=$(lookup "$n")
    name=$(printf '%s' "$row" | cut -f1)
    cmd=$(find_cmd "$name")
    if [ -z "$cmd" ]; then
        warn "$name 在 README 中没有可执行命令（说明只列了表格，没写代码块）"
        return 1
    fi
    echo ""
    info "执行: $name"
    printf '%b\n' "${DIM}$cmd${NC}"
    echo ""
    # README 里存在 bash 专有语法（进程替换 `<(...)`），优先用 bash 执行
    if command -v bash >/dev/null 2>&1; then
        ( cd "$WORK" && bash -c "$cmd" )
    else
        ( cd "$WORK" && eval "$cmd" )
    fi
    rc=$?
    echo ""
    if [ "$rc" -eq 0 ]; then
        ok "$name 执行结束"
    else
        warn "$name 退出码 $rc"
    fi
    # 清掉本次下载残留
    rm -rf "$WORK"/* "$WORK"/.[!.]* 2>/dev/null
    return 0
}

# ---------- 主流程 ----------
build() {
    printf '%b' "${YELLOW}正在拉取脚本列表...${NC}" >&2
    if ! fetch_readme; then
        printf '\n' >&2
        die "无法获取 README（直连与镜像均失败），请检查网络或用 QS_README 指定本地文件"
    fi
    printf '%b\n' "${GREEN} 完成${NC}" >&2
    parse_items
    parse_cmds
    COUNT=$(awk 'END { print NR }' "$ITEMS")
    [ "$COUNT" -gt 0 ] || die "未能解析到脚本列表，README 格式可能已变更"
}

case "${1:-}" in
    -h|--help)
        sed -n '5,11p' "$0"
        exit 0
        ;;
esac

build

# 非交互模式
case "${1:-}" in
    --list)
        IDX=0
        while IFS="$(printf '\t')" read -r cat name desc; do
            [ -n "$name" ] || continue
            IDX=$((IDX + 1))
            printf '%2d\t%s\t%s\t%s\n' "$IDX" "$cat" "$name" "$desc"
        done < "$ITEMS"
        exit 0
        ;;
    --run)
        run_item "${2:-0}"
        exit $?
        ;;
    --show)
        row=$(lookup "${2:-0}")
        name=$(printf '%s' "$row" | cut -f1)
        cmd=$(find_cmd "$name")
        printf '%s\t%s\n' "${name:-?}" "${cmd:-<无命令>}"
        exit 0
        ;;
esac

if [ ! -t 0 ]; then
    die "当前不是交互终端，请用 --list 查看编号，或 --run N 执行"
fi

while :; do
    show_menu
    printf '请输入编号 [0-%d]: ' "$COUNT"
    if ! read -r choice; then
        echo ""
        exit 0
    fi

    case "$choice" in
        '') continue ;;
        r|R) build; continue ;;
        *[!0-9]*) warn "请输入数字"; continue ;;
    esac

    if [ "$choice" -eq 0 ]; then
        echo "已退出。"
        exit 0
    fi

    if [ "$choice" -gt "$COUNT" ]; then
        warn "编号超出范围 1-$COUNT"
        continue
    fi

    run_item "$choice"

    echo ""
    printf '%b' "${DIM}按 Enter 返回菜单，q 退出: ${NC}"
    read -r again || exit 0
    case "$again" in
        q|Q) echo "已退出。"; exit 0 ;;
    esac
done
