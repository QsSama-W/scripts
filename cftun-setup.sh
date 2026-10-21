#!/bin/bash
set -e

# ============== Cloudflare Tunnel 一键安装 ==============
# 使用 cloudflared tunnel login 浏览器授权（无需绑卡）
# 支持多个子域名，可随时用 cftun add 添加
# 安装目录: /opt/cloudflared/

# ============== 可调整配置 ==============
INSTALL_DIR="/opt/cloudflared"          # 安装目录
CONFIG_DIR="${INSTALL_DIR}/config"      # 配置目录
CONFIG_FILE="${CONFIG_DIR}/config.yml"  # 隧道配置文件
PROXIED="true"                          # DNS 代理: true/false
# =======================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[✗]${NC} $1"; exit 1; }

[ "$(id -u)" -ne 0 ] && error "请用 root 用户运行: sudo bash $0"

# 检查是否已安装
if command -v cloudflared &>/dev/null && [ -f "/etc/systemd/system/cloudflared.service" ] && [ -f "$CONFIG_FILE" ]; then
    warn "检测到已安装 Cloudflare Tunnel"
    echo ""
    echo "  1) 重新安装（覆盖配置）"
    echo "  2) 只添加子域名"
    echo "  3) 查看当前状态"
    echo "  0) 取消"
    echo ""
    read -p "  请选择 [0-3]: " CHOICE
    case "$CHOICE" in
        1)
            echo "  继续重新安装..."
            echo ""
            ;;
        2)
            read -p "  子域名: " SUB
            [ -z "$SUB" ] && error "子域名不能为空"
            cftun add "$SUB"
            exit 0
            ;;
        3)
            cftun list
            systemctl status cloudflared --no-pager
            exit 0
            ;;
        *)
            info "已取消"
            exit 0
            ;;
    esac
fi

# 1. 安装 cloudflared
if ! command -v cloudflared &>/dev/null; then
    info "正在安装 cloudflared..."
    ARCH=$(uname -m); [ "$ARCH" = "x86_64" ] && ARCH="amd64"; [ "$ARCH" = "aarch64" ] && ARCH="arm64"
    
    # 尝试多个下载源
    DOWNLOADED=false

    # 方法1: Cloudflare 官方 apt 仓库
    if ! $DOWNLOADED; then
        info "尝试 apt 安装..."
        if command -v apt-get &>/dev/null; then
            curl -fsSL --connect-timeout 10 https://pkg.cloudflare.com/cloudflare-main.gpg | gpg --dearmor -o /usr/share/keyrings/cloudflare-main.gpg 2>/dev/null
            echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared $(lsb_release -cs) main" > /etc/apt/sources.list.d/cloudflared.list
            apt-get update -qq 2>/dev/null && apt-get install -y -qq cloudflared 2>/dev/null && DOWNLOADED=true || true
        fi
    fi

    # 方法2: gh-proxy.com 镜像
    if ! $DOWNLOADED; then
        info "尝试 gh-proxy.com 镜像..."
        curl -fsSL --connect-timeout 10 "https://gh-proxy.com/https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}" -o /usr/local/bin/cloudflared 2>/dev/null && DOWNLOADED=true || true
    fi
    # 方法3: ghproxy.net 镜像
    if ! $DOWNLOADED; then
        info "尝试 ghproxy 镜像..."
        curl -fsSL --connect-timeout 10 "https://ghproxy.net/https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}" -o /usr/local/bin/cloudflared 2>/dev/null && DOWNLOADED=true || true
    fi

    # 方法4: GitHub 直连
    if ! $DOWNLOADED; then
        info "尝试 GitHub 直连..."
        curl -fsSL --connect-timeout 10 "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}" -o /usr/local/bin/cloudflared 2>/dev/null && DOWNLOADED=true || true
    fi
    
    $DOWNLOADED || { rm -f /usr/local/bin/cloudflared; error "所有下载源都失败了，请手动安装 cloudflared"; }
    
    chmod +x /usr/local/bin/cloudflared
    export PATH="/usr/local/bin:$PATH"
    hash -r 2>/dev/null || true
fi
command -v cloudflared &>/dev/null || error "cloudflared 未找到，请重新登录 shell 或手动添加 /usr/local/bin 到 PATH"
info "cloudflared: $(cloudflared --version 2>&1 | head -1)"

# 2. 创建安装目录
mkdir -p "$CONFIG_DIR"

# 3. 收集基础信息
echo ""
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${CYAN}  CloudFlare Tunnel安装向导${NC}"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"

echo -e "\n${YELLOW}[1/4] 浏览器授权登录${NC}"
echo "  接下来会生成一个授权链接"
echo "  请复制链接在本地浏览器打开，登录 Cloudflare 账号并授权"
echo "  选择要使用的域名"
echo "  授权完成后 cloudflared 会自动下载证书"
echo ""
echo "  按回车生成授权链接..."
read -p ""

# 浏览器授权 - 直接运行，URL 会显示在终端
echo ""
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${YELLOW}复制下方链接在浏览器中打开，完成授权:${NC}"
echo ""
cloudflared tunnel login
echo ""
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

# 检查证书
CERT_DIR=$(find /root /home -name "cert.pem" -path "*/.cloudflared/*" 2>/dev/null | head -1)
[ -z "$CERT_DIR" ] && error "授权失败，未找到 cert.pem，请确认已完成浏览器授权"
CRED_DIR=$(dirname "$CERT_DIR")
info "授权成功，证书路径: ${CERT_DIR}"

echo -e "\n${YELLOW}[2/4] 创建隧道${NC}"
read -p "  给隧道起个名字（如 my-tunnel）: " TUNNEL_NAME
[ -z "$TUNNEL_NAME" ] && error "隧道名称不能为空"

# 检查同名隧道是否已存在（按第二列隧道名精确匹配，避免 N5105Tunnel2 之类前缀撞车）
EXISTS=$(cloudflared tunnel list 2>/dev/null | awk -v n="$TUNNEL_NAME" 'NR>1 && $2==n' || true)
if [ -n "$EXISTS" ]; then
    warn "隧道 '${TUNNEL_NAME}' 已存在，复用"
    # 同名多条时不许猜，直接让人确认
    DUPS=$(printf '%s\n' "$EXISTS" | wc -l)
    [ "$DUPS" -gt 1 ] && error "存在 ${DUPS} 条同名隧道，请先到 Dashboard 删除多余的：$(printf '%s\n' "$EXISTS" | awk '{print $1}' | tr '\n' ' ')"
else
    cloudflared tunnel create "$TUNNEL_NAME"
    info "隧道 '${TUNNEL_NAME}' 创建成功"
fi

# 获取隧道 UUID：按隧道名精确取第一列，不靠 head -1 撞运气
TUNNEL_UUID=$(cloudflared tunnel list 2>/dev/null | awk -v n="$TUNNEL_NAME" '$2==n {print $1; exit}')
[ -z "$TUNNEL_UUID" ] && error "无法获取隧道 '${TUNNEL_NAME}' 的 UUID"
echo "$TUNNEL_UUID" | grep -qE '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' \
    || error "隧道 UUID 格式异常: ${TUNNEL_UUID}"
TUNNEL_CNAME="${TUNNEL_UUID}.cfargotunnel.com"
info "隧道 UUID: ${TUNNEL_UUID}"
info "隧道 CNAME: ${TUNNEL_CNAME}"

echo -e "\n${YELLOW}[3/4] 主域名${NC}"
echo "  请输入主域名（不要带子域名，如 example.com）"
read -p "  域名: " DOMAIN
[ -z "$DOMAIN" ] && error "域名不能为空"

# 可选：API Token（用于自动配置 DNS）
echo -e "\n${YELLOW}[3.5/4] API Token（可选，回车跳过）${NC}"
echo "  如果想自动配置 DNS 记录，请提供 API Token"
echo "  创建地址: https://dash.cloudflare.com/profile/api-tokens"
echo "  权限选择: Zone → DNS → Edit"
echo "  （跳过的话需要手动去 Dashboard 添加 CNAME 记录）"
read -p "  API Token（留空跳过）: " API_TOKEN

ZONE_ID=""
if [ -n "$API_TOKEN" ]; then
    VALIDATE=$(curl -s "https://api.cloudflare.com/client/v4/user/tokens/verify" -H "Authorization: Bearer ${API_TOKEN}" 2>/dev/null)
    if echo "$VALIDATE" | grep -q '"success":true'; then
        ZONE_ID=$(curl -s "https://api.cloudflare.com/client/v4/zones?name=${DOMAIN}" \
            -H "Authorization: Bearer ${API_TOKEN}" 2>/dev/null | \
            python3 -c "import sys,json; d=json.load(sys.stdin); print(d['result'][0]['id'] if d.get('result') else '')" 2>/dev/null)
        if [ -z "$ZONE_ID" ]; then
            warn "未找到域名 ${DOMAIN}，跳过自动 DNS 配置"
        else
            info "域名: ${DOMAIN}, Zone ID: ${ZONE_ID}"
        fi
    else
        warn "API Token 验证失败，跳过自动 DNS 配置"
        API_TOKEN=""
    fi
fi

echo -e "\n${YELLOW}[4/4] 子域名配置${NC}"
echo "  输入子域名，所有子域名统一转发到 Nginx（端口 80）"
echo "  请确保 Nginx 已配置好对应的反代规则"
echo "  输入空行结束"
echo ""
echo "  示例: panel, hykj, blog, api.bbs"
echo ""

declare -A SUBDOMAINS
IDX=1
while true; do
    read -p "  子域名 ${IDX} (留空结束): " SUB
    [ -z "$SUB" ] && break
    SUBDOMAINS["$SUB"]="80"
    info "  ${SUB}.${DOMAIN} → localhost:80 (Nginx)"
    ((IDX++))
done

[ ${#SUBDOMAINS[@]} -eq 0 ] && error "至少需要添加一个子域名"

# 4. 配置 DNS 记录（如果有 API Token）
if [ -n "$API_TOKEN" ] && [ -n "$ZONE_ID" ]; then
    echo ""
    info "正在配置 DNS 记录..."
    for SUB in "${!SUBDOMAINS[@]}"; do
        FULL="${SUB}.${DOMAIN}"

        EXISTING=$(curl -s "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records?name=${FULL}" \
            -H "Authorization: Bearer ${API_TOKEN}" 2>/dev/null)

        RECORD_COUNT=$(echo "$EXISTING" | python3 -c "import sys,json; print(len(json.load(sys.stdin).get('result',[])))" 2>/dev/null || echo "0")

        if [ "$RECORD_COUNT" -gt "0" ]; then
            RECORD_ID=$(echo "$EXISTING" | python3 -c "import sys,json; print(json.load(sys.stdin)['result'][0]['id'])" 2>/dev/null)
            curl -s -X PATCH "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${RECORD_ID}" \
                -H "Authorization: Bearer ${API_TOKEN}" -H "Content-Type: application/json" \
                --data "{\"type\":\"CNAME\",\"name\":\"${SUB}\",\"content\":\"${TUNNEL_CNAME}\",\"proxied\":${PROXIED}}" >/dev/null 2>&1
        else
            curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" \
                -H "Authorization: Bearer ${API_TOKEN}" -H "Content-Type: application/json" \
                --data "{\"type\":\"CNAME\",\"name\":\"${SUB}\",\"content\":\"${TUNNEL_CNAME}\",\"proxied\":${PROXIED}}" >/dev/null 2>&1
        fi
        PROXY_STATUS="代理已开启"
        [ "$PROXIED" = "false" ] && PROXY_STATUS="仅 DNS 解析"
        info "DNS: ${FULL} → ${TUNNEL_CNAME} (${PROXY_STATUS})"
    done
else
    echo ""
    warn "未配置 API Token，DNS 需要手动添加"
    warn "请到 Cloudflare Dashboard → DNS 添加以下 CNAME 记录:"
    for SUB in "${!SUBDOMAINS[@]}"; do
        echo "  ${SUB}.${DOMAIN}  CNAME  ${TUNNEL_CNAME}"
    done
fi

# 5. 生成配置文件
echo ""
info "正在生成配置文件..."

[ -f "$CONFIG_FILE" ] && cp "$CONFIG_FILE" "${CONFIG_FILE}.bak.$(date +%s)"

# 凭证文件必须存在，否则隧道起不来（访问同样是 1033）
if [ ! -f "${CRED_DIR}/${TUNNEL_UUID}.json" ]; then
    error "凭证文件不存在: ${CRED_DIR}/${TUNNEL_UUID}.json —— 若是复用别处创建的隧道，请先 cloudflared tunnel token ${TUNNEL_UUID} 导入凭证"
fi

cat > "$CONFIG_FILE" << EOF
# Cloudflare Tunnel 配置文件
# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')
# 本机 tunnel UUID：cftun 所有 DNS 绑定都以这里为准（唯一权威来源）

tunnel: ${TUNNEL_UUID}
credentials-file: ${CRED_DIR}/${TUNNEL_UUID}.json

ingress:
EOF

for SUB in "${!SUBDOMAINS[@]}"; do
    FULL="${SUB}.${DOMAIN}"
    cat >> "$CONFIG_FILE" << EOF
  - hostname: ${FULL}
    service: http://localhost:80
EOF
done

cat >> "$CONFIG_FILE" << EOF
  - service: http_status:404
EOF

info "配置文件: ${CONFIG_FILE}"

# 6. 绑定 DNS 并启动隧道
echo ""
info "正在绑定 DNS..."
for SUB in "${!SUBDOMAINS[@]}"; do
    H="${SUB}.${DOMAIN}"
    OUT=$(cloudflared tunnel route dns --overwrite-dns "$TUNNEL_UUID" "$H" 2>&1 || true)
    if echo "$OUT" | grep -qiE 'Added CNAME|already configured to route'; then
        info "DNS 已绑定: ${H} → ${TUNNEL_UUID}"
    else
        warn "DNS 绑定 ${H} 失败: $(echo "$OUT" | head -2 | tr '\n' ' ')"
    fi
done

# 创建 systemd 服务（开机自启）
info "正在配置 systemd 服务..."
cat > /etc/systemd/system/cloudflared.service << EOF
[Unit]
Description=Cloudflare Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/cloudflared tunnel --config ${CONFIG_FILE} run
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable cloudflared 2>/dev/null
systemctl start cloudflared 2>/dev/null
sleep 5
if systemctl is-active --quiet cloudflared; then
    info "隧道服务已启动并设置开机自启"
    CONN=$(cloudflared tunnel info "$TUNNEL_UUID" 2>/dev/null | grep -cE '^[0-9a-f]{8}-[0-9a-f]{4}-')
    if [ "$CONN" -gt 0 ]; then
        info "隧道已建立 ${CONN} 条连接"
    else
        warn "隧道暂无 connector，浏览器访问会报 Error 1033，执行 cftun logs 排查"
    fi
else
    warn "服务启动失败，执行 cftun logs 查看原因"
fi

# 7. 创建管理工具 cftun
cat > /usr/local/bin/cftun << 'TOOL'
#!/bin/bash
# Cloudflare Tunnel 管理工具
# 安装目录: /opt/cloudflared/

INSTALL_DIR="/opt/cloudflared"
CONFIG_DIR="${INSTALL_DIR}/config"
CONFIG_FILE="${CONFIG_DIR}/config.yml"
PROXIED="__PROXIED__"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'

get_tunnel_uuid() {
    # 关键：只能返回「当前正在跑的那条隧道」
    # 账号下可能有多条隧道（旧机器、迁移残留等都是 0 连接的死隧道），
    # 一旦 DNS 被绑到死隧道上，访问就是 Cloudflare Error 1033。
    UUID=""

    # 方法1: 当前生效配置文件里的 tunnel 字段（最可信）
    [ -f "$CONFIG_FILE" ] && UUID=$(grep -oP '^\s*tunnel:\s*\K[0-9a-f-]{36}' "$CONFIG_FILE" 2>/dev/null | head -1)
    [ -n "$UUID" ] && echo "$UUID" && return 0

    # 方法2: systemd 服务实际 --config 指定的文件
    CFG=$(systemctl show cloudflared -p ExecStart --value 2>/dev/null | grep -oP -- '--config\s+\K\S+' | head -1)
    [ -n "$CFG" ] && [ -f "$CFG" ] && UUID=$(grep -oP '^\s*tunnel:\s*\K[0-9a-f-]{36}' "$CFG" 2>/dev/null | head -1)
    [ -n "$UUID" ] && echo "$UUID" && return 0

    # 方法3: 凭证文件；多于一个候选时绝不瞎猜，直接报错交给人判断
    LIST=$(ls /root/.cloudflared/*.json /home/*/.cloudflared/*.json 2>/dev/null | grep -oP '[0-9a-f]{8}-[0-9a-f-]{27}' | sort -u)
    CNT=$(echo "$LIST" | grep -c .)
    if [ "$CNT" = "1" ]; then
        echo "$LIST"; return 0
    elif [ "$CNT" -gt 1 ]; then
        echo -e "${RED}[✗]${NC} 找到多条隧道凭证，无法确定目标隧道：" >&2
        echo "$LIST" | sed 's/^/      /' >&2
        echo -e "      请确认 ${CONFIG_FILE} 中的 tunnel: 字段是否正确" >&2
    fi
    return 1
}

# 校验/修复某个主机名的 DNS 是否真的指向目标隧道
ensure_dns() {
    H="$1"; U="$2"; OUT=""

    OUT=$(cloudflared tunnel route dns "$U" "$H" 2>&1 || true)
    if echo "$OUT" | grep -q "already configured to route to your tunnel"; then
        echo -e "      ${GREEN}DNS 已指向本隧道${NC}"
        return 0
    fi

    # 记录不存在、或存在但指向别的隧道 → 强制覆盖
    OUT=$(cloudflared tunnel route dns --overwrite-dns "$U" "$H" 2>&1 || true)
    if echo "$OUT" | grep -qiE 'Added CNAME|already configured to route'; then
        echo -e "      ${GREEN}DNS 已(重新)指向本隧道${NC}"
        return 0
    fi

    echo -e "      ${RED}DNS 绑定失败：${NC}"
    echo "$OUT" | sed 's/^/        /'
    return 1
}

check_config() {
    if [ ! -f "$CONFIG_FILE" ]; then
        echo -e "${RED}[✗]${NC} 配置文件不存在: ${CONFIG_FILE}"
        return 1
    fi
    UUID=$(get_tunnel_uuid)
    if [ -z "$UUID" ]; then
        echo -e "${RED}[✗]${NC} 未找到隧道 UUID"
        return 1
    fi
    return 0
}

add_sub() {
    [ -z "$1" ] && echo "用法: cftun add <子域名|完整域名>" && exit 1
    UUID=$(get_tunnel_uuid); [ -z "$UUID" ] && echo -e "${RED}[✗]${NC} 未找到隧道 UUID" && exit 1

    # 支持直接传完整域名（如 gtz.example.com），避免一级域名被重复拼接
    case "$1" in
        *.*) FULL="$1" ;;
        *)
            DOMAIN=$(grep -m1 "hostname:" "$CONFIG_FILE" 2>/dev/null | sed 's/.*hostname: *//; s#/.*##' | cut -d. -f2-)
            [ -z "$DOMAIN" ] && read -p "域名: " DOMAIN
            FULL="${1}.${DOMAIN}"
            ;;
    esac

    echo -e "${CYAN}[*]${NC} 目标隧道: ${UUID}"

    # 配置里没这条才写入；已存在也要继续校验 DNS，不能提前 return
    if grep -q "hostname: ${FULL}$" "$CONFIG_FILE" 2>/dev/null; then
        echo -e "${YELLOW}[!]${NC} ${FULL} 已在 ingress 中，仅校验/修复 DNS"
        CHANGED=0
    else
        cp "$CONFIG_FILE" "${CONFIG_FILE}.bak.$(date +%s)"
        sed -i "/service: http_status:404/i\\  - hostname: ${FULL}\\n    service: http://localhost:80" "$CONFIG_FILE"
        CHANGED=1
    fi

    ensure_dns "$FULL" "$UUID" || exit 1

    if [ "$CHANGED" = "1" ]; then
        systemctl restart cloudflared
        sleep 3
        if systemctl is-active --quiet cloudflared; then
            echo -e "${GREEN}[✓]${NC} ${FULL} → localhost:80（配置已重载）"
        else
            echo -e "${RED}[✗]${NC} cloudflared 启动失败，执行 cftun logs 查看原因"
            exit 1
        fi
    else
        echo -e "${GREEN}[✓]${NC} ${FULL} → localhost:80（配置无变化，未重启，零中断）"
    fi
}

del_sub() {
    [ -z "$1" ] && echo "用法: cftun del <子域名|完整域名>" && exit 1
    UUID=$(get_tunnel_uuid); [ -z "$UUID" ] && echo -e "${RED}[✗]${NC} 未找到隧道 UUID" && exit 1

    case "$1" in
        *.*) FULL="$1" ;;
        *)
            DOMAIN=$(grep -m1 "hostname:" "$CONFIG_FILE" 2>/dev/null | sed 's/.*hostname: *//; s#/.*##' | cut -d. -f2-)
            FULL="${1}.${DOMAIN}"
            ;;
    esac

    if ! grep -q "hostname: ${FULL}$" "$CONFIG_FILE" 2>/dev/null; then
        echo -e "${YELLOW}[!]${NC} ${FULL} 不在 ingress 中，无需删除"
        return 0
    fi

    cp "$CONFIG_FILE" "${CONFIG_FILE}.bak.$(date +%s)"
    sed -i "/hostname: ${FULL}$/,/service: http:\/\//d" "$CONFIG_FILE"

    systemctl restart cloudflared
    echo -e "${GREEN}[✓]${NC} 已从 ingress 删除 ${FULL}"
    echo -e "${YELLOW}[!]${NC} DNS 里的 CNAME 记录仍在，需到 CF Dashboard 手动删除（无 API Token 时无法代删）"
}

# 一键自检：隧道 / 连接 / 每个域名的 DNS 归属 / 服务状态
check_all() {
    echo -e "${CYAN}=== 1. 目标隧道 ===${NC}"
    UUID=$(get_tunnel_uuid)
    if [ -z "$UUID" ]; then
        echo -e "  ${RED}✗ 无法确定隧道 UUID${NC}"
        return 1
    fi
    echo "  UUID: ${UUID}"
    cloudflared tunnel list 2>/dev/null | grep -E "^${UUID}" | sed 's/^/  /'

    CONN=$(cloudflared tunnel info "$UUID" 2>/dev/null | grep -cE '^[0-9a-f]{8}-[0-9a-f]{4}-')
    if [ "$CONN" -gt 0 ]; then
        echo -e "  ${GREEN}✓ connector ${CONN} 条在线${NC}"
    else
        echo -e "  ${RED}✗ connector 0 条 —— 此时任何域名访问都是 Error 1033${NC}"
    fi

    echo ""
    echo -e "${CYAN}=== 2. 服务状态 ===${NC}"
    if systemctl is-active --quiet cloudflared; then
        echo -e "  ${GREEN}✓ cloudflared 运行中${NC}"
    else
        echo -e "  ${RED}✗ cloudflared 未运行${NC}"
    fi

    echo ""
    echo -e "${CYAN}=== 3. 各域名 DNS 归属 ===${NC}"
    [ -f "$CONFIG_FILE" ] || { echo "  ${RED}配置文件不存在${NC}"; return 1; }
    RC=0
    for H in $(grep -oP '^\s*-\s*hostname:\s*\K\S+' "$CONFIG_FILE"); do
        echo "  ${H}"
        if ! getent ahosts "$H" >/dev/null 2>&1 && ! getent hosts "$H" >/dev/null 2>&1; then
            echo -e "      ${RED}DNS 无记录 —— 需 cftun add 重新绑定${NC}"
            RC=1
            continue
        fi
        ensure_dns "$H" "$UUID" || RC=1
    done

    echo ""
    if [ "$RC" = "0" ] && [ "$CONN" -gt 0 ]; then
        echo -e "${GREEN}全部正常${NC}"
    else
        echo -e "${YELLOW}存在异常项，见上${NC}"
    fi
    return $RC
}

show_list() {
    echo -e "${CYAN}=== 隧道列表 ===${NC}"
    cloudflared tunnel list 2>/dev/null | head -20 || echo "  (无)"

    echo ""
    echo -e "${CYAN}=== 当前配置 ===${NC}"
    if [ -f "$CONFIG_FILE" ]; then
        grep "hostname:" "$CONFIG_FILE" 2>/dev/null | sed 's/  - hostname: /  /' || echo "  (无)"
    else
        echo "  (配置文件不存在)"
    fi

    echo ""
    echo -e "${CYAN}=== 服务状态 ===${NC}"
    systemctl is-active --quiet cloudflared 2>/dev/null && echo "  运行中 ✓" || echo "  未运行 ✗"
}

case "$1" in
  add|a)     add_sub "$2" ;;
  del|d|rm)  del_sub "$2" ;;
  list|ls|l) show_list ;;
  check|doctor|doc) check_all ;;
  dns)
    [ -z "$2" ] && echo "用法: cftun dns <域名>" && exit 1
    UUID=$(get_tunnel_uuid); [ -z "$UUID" ] && echo -e "${RED}[✗]${NC} 未找到隧道 UUID" && exit 1
    echo -e "${CYAN}[*]${NC} 目标隧道: ${UUID}"
    ensure_dns "$2" "$UUID"
    ;;
  start)
    if check_config; then
        systemctl start cloudflared 2>/dev/null
        echo -e "${GREEN}[✓]${NC} 已启动"
    else
        echo -e "${RED}[✗]${NC} 配置检查失败"
        exit 1
    fi
    ;;
  stop)
    systemctl stop cloudflared 2>/dev/null
    echo -e "${GREEN}[✓]${NC} 已停止"
    ;;
  restart)
    if check_config; then
        systemctl restart cloudflared 2>/dev/null
        echo -e "${GREEN}[✓]${NC} 已重启"
    else
        echo -e "${RED}[✗]${NC} 配置检查失败，重启取消"
        exit 1
    fi
    ;;
  status)
    systemctl status cloudflared 2>/dev/null || echo "未运行"
    ;;
  logs)      journalctl -u cloudflared -f --no-pager ;;
  uuid)
    UUID=$(get_tunnel_uuid)
    [ -n "$UUID" ] && echo "隧道 UUID: ${UUID}" || echo "未找到隧道 UUID"
    ;;
  help|--help|-h)
    echo -e "${CYAN}Cloudflare Tunnel 管理工具${NC}"
    echo ""
    echo "子域名管理:"
    echo "  cftun add <子域名|完整域名>      添加子域名（自动校验/修复 DNS）"
    echo "  cftun del <子域名|完整域名>      删除子域名"
    echo "  cftun list                      查看所有"
    echo "  cftun dns <域名>                仅重新绑定 DNS 到本隧道"
    echo ""
    echo "诊断:"
    echo "  cftun check                     一键自检（隧道/连接/DNS/服务），可修 DNS"
    echo ""
    echo "服务控制:"
    echo "  cftun start                     启动服务"
    echo "  cftun stop                      停止服务"
    echo "  cftun restart                   重启服务（自动检查配置）"
    echo "  cftun status                    服务状态"
    echo "  cftun logs                      查看日志"
    echo ""
    echo "其他:"
    echo "  cftun uuid                      查看隧道 UUID"
    ;;
  *) echo "输入 'cftun help' 查看帮助" ;;
esac
TOOL

# 替换变量
sed -i "s|__PROXIED__|${PROXIED}|g" /usr/local/bin/cftun
chmod +x /usr/local/bin/cftun

# 8. 完成
echo ""
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}✅ 安装完成!${NC}"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
echo "安装目录: ${INSTALL_DIR}"
echo "配置文件: ${CONFIG_FILE}"
echo ""
echo "已配置的站点:"
for SUB in "${!SUBDOMAINS[@]}"; do
    echo "  ${YELLOW}https://${SUB}.${DOMAIN}${NC} → localhost:80 (Nginx)"
done
echo ""
echo "快速命令:"
echo "  cftun add wiki                添加子域名"
echo "  cftun del wiki                删除子域名"
echo "  cftun list                    查看所有"
echo "  cftun restart                 重启隧道"
echo "  cftun logs                    查看日志"
echo ""
echo "管理隧道:"
echo "  cloudflared tunnel list                    列出所有隧道"
echo "  cloudflared tunnel delete <name>          删除隧道"
echo "  cloudflared tunnel info <name>            查看隧道详情"
echo ""
