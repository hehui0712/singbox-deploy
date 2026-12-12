#!/usr/bin/env bash
# singbox-deploy —— Sing-box 服务端一键部署脚本
# 交互式部署 SS / HY2 / TUIC / VLESS Reality / AnyTLS Reality，
# 并安装 peizhi 管理面板。需以 root 运行。
set -euo pipefail

CONFIG_DIR="/etc/sing-box"
CONFIG_PATH="${CONFIG_DIR}/config.json"
CACHE_FILE="${CONFIG_DIR}/.config_cache"
PROTOCOL_FILE="${CONFIG_DIR}/.protocols"
URI_FILE="${CONFIG_DIR}/uris.txt"
CERT_DIR="${CONFIG_DIR}/certs"
PANEL_PATH="/usr/local/bin/peizhi"

info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }

# ---------------------------------------------------------------- 系统检测
OS="unknown"
detect_os() {
    local id="" like=""
    if [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        id="${ID:-}"; like="${ID_LIKE:-}"
    fi
    case " ${id} ${like} " in
        *alpine*)                OS="alpine" ;;
        *debian*|*ubuntu*)       OS="debian" ;;
        *centos*|*rhel*|*fedora*) OS="redhat" ;;
        *)                       OS="unknown" ;;
    esac
    info "检测到系统: ${OS} (${id:-unknown})"
}

check_root() {
    if [ "$(id -u)" != "0" ]; then
        err "此脚本需要 root 权限，请切换到 root 后重新运行"
        exit 1
    fi
}

install_deps() {
    info "安装系统依赖..."
    case "$OS" in
        alpine)
            apk update || { err "apk update 失败"; exit 1; }
            apk add --no-cache bash curl ca-certificates openssl openrc jq iproute2 \
                || { err "依赖安装失败"; exit 1; }
            ;;
        debian)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y || { err "apt-get update 失败"; exit 1; }
            apt-get install -y curl ca-certificates openssl jq iproute2 \
                || { err "依赖安装失败"; exit 1; }
            ;;
        redhat)
            yum install -y curl ca-certificates openssl jq iproute \
                || { err "依赖安装失败"; exit 1; }
            ;;
        *)
            warn "未识别的系统类型，尝试继续（需自行确保 curl/openssl/jq 可用）"
            ;;
    esac
}

# ---------------------------------------------------------------- 通用工具
# 覆盖文件前备份（带时间戳），无文件时跳过
backup_file() {
    local f="$1"
    if [ -f "$f" ]; then
        local bak="${f}.bak.$(date +%Y%m%d%H%M%S)"
        cp -a "$f" "$bak"
        chmod 600 "$bak" 2>/dev/null || true
        info "已备份原文件: ${bak}"
        echo "$bak"
    fi
}

# 含密钥/链接的文件统一收紧权限
secure_file() {
    [ -f "$1" ] && chmod 600 "$1"
}

ensure_config_dir() {
    mkdir -p "$CONFIG_DIR" "$CERT_DIR"
    chmod 700 "$CONFIG_DIR" "$CERT_DIR"
}

rand_pass() { openssl rand -base64 16 | tr -d '\n\r'; }
rand_uuid() { cat /proc/sys/kernel/random/uuid; }

# ---------------------------------------------------------------- 端口冲突检查
# 检查端口是否已被占用（TCP 或 UDP 任一占用即视为冲突）
port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        # ss 输出的本地地址列形如 *:443 / 0.0.0.0:443 / [::]:443
        if ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"; then
            return 0
        fi
        if ss -uln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"; then
            return 0
        fi
        return 1
    elif command -v netstat >/dev/null 2>&1; then
        if netstat -tuln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"; then
            return 0
        fi
        return 1
    else
        # 兜底：读 /proc/net/{tcp,tcp6,udp,udp6}，端口为十六进制
        local hex f
        hex=$(printf '%04X' "$port")
        for f in /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; do
            [ -r "$f" ] || continue
            if awk -v h=":${hex}" '$2 ~ h"$" {found=1} END {exit !found}' "$f"; then
                return 0
            fi
        done
        return 1
    fi
}

# 本次安装已分配的端口，避免协议之间互相撞
USED_PORTS=""
port_reserved() {
    case " ${USED_PORTS} " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# 生成随机端口：查冲突，撞了自动换，最多重试 100 次
rand_port() {
    local port try
    for try in $(seq 1 100); do
        port=$(shuf -i 10000-60000 -n 1 2>/dev/null || echo $((RANDOM % 50001 + 10000)))
        if ! port_in_use "$port" && ! port_reserved "$port"; then
            echo "$port"
            return 0
        fi
    done
    err "随机端口连续冲突，请手动指定端口"
    return 1
}

# 询问端口：支持环境变量预设；手动输入查冲突并提示重输；留空随机
# 用法: ask_port <协议名> <环境变量名>，结果写入全局 ASK_PORT
ASK_PORT=""
ask_port() {
    local label="$1" env_name="$2" preset="${!2:-}" input=""
    if [ -n "$preset" ]; then
        if port_in_use "$preset"; then
            warn "${label} 环境变量指定端口 ${preset} 已被占用，改为随机端口"
            ASK_PORT=$(rand_port)
        else
            ASK_PORT="$preset"
        fi
    else
        while true; do
            read -r -p "请输入 ${label} 端口（留空则随机 10000-60000）: " input
            if [ -z "$input" ]; then
                ASK_PORT=$(rand_port)
                break
            fi
            if ! [[ "$input" =~ ^[0-9]+$ ]] || [ "$input" -lt 1 ] || [ "$input" -gt 65535 ]; then
                warn "端口必须是 1-65535 的数字，请重新输入"
                continue
            fi
            if port_in_use "$input" || port_reserved "$input"; then
                warn "端口 ${input} 已被占用或已被本次安装的其他协议使用，请换一个"
                continue
            fi
            ASK_PORT="$input"
            break
        done
    fi
    USED_PORTS="${USED_PORTS} ${ASK_PORT}"
    info "${label} 端口: ${ASK_PORT}"
}

url_encode() {
    printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's/+/%2B/g' \
        -e 's/\//%2F/g' -e 's/=/%3D/g'
}

get_public_ip() {
    local url ip
    for url in "https://api.ipify.org" "https://ipinfo.io/ip" \
               "https://ifconfig.me" "https://icanhazip.com"; do
        ip=$(curl -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"; return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------- sing-box 下载与校验
# Debian/RedHat：从 GitHub Releases 下载 tar.gz，用 API 返回的 sha256 digest 校验
# Alpine：走 https 的 edge 仓库（apk 自带签名校验）
install_singbox_binary() {
    if [ "$OS" = "alpine" ]; then
        info "通过 Alpine edge 仓库（https）安装 sing-box..."
        apk add --no-cache \
            --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community \
            sing-box || { err "sing-box 安装失败"; exit 1; }
        return 0
    fi

    local arch
    case "$(uname -m)" in
        x86_64|amd64)  arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) err "不支持的架构: $(uname -m)（仅支持 amd64 / arm64）"; exit 1 ;;
    esac

    info "查询 sing-box 最新版本（GitHub Releases）..."
    local api_json tag asset_name asset_url asset_digest
    api_json=$(curl -fsSL --max-time 30 \
        https://api.github.com/repos/SagerNet/sing-box/releases/latest) \
        || { err "无法访问 GitHub API，请检查网络"; exit 1; }
    tag=$(echo "$api_json" | jq -r '.tag_name // empty')
    asset_name=$(echo "$api_json" | jq -r --arg a "$arch" \
        '.assets[] | select(.name | test("linux-" + $a + "\\.tar\\.gz$")) | .name' | head -n1)
    asset_url=$(echo "$api_json" | jq -r --arg n "$asset_name" \
        '.assets[] | select(.name == $n) | .browser_download_url' | head -n1)
    asset_digest=$(echo "$api_json" | jq -r --arg n "$asset_name" \
        '.assets[] | select(.name == $n) | .digest // empty' | head -n1)

    if [ -z "$tag" ] || [ -z "$asset_name" ] || [ -z "$asset_url" ]; then
        err "未在 GitHub Releases 找到 linux-${arch} 的安装包"
        exit 1
    fi
    if [ -z "$asset_digest" ]; then
        err "GitHub API 未返回 ${asset_name} 的 sha256 digest，拒绝安装未校验的二进制"
        exit 1
    fi

    local tmpdir tarball expected actual
    tmpdir=$(mktemp -d)
    tarball="${tmpdir}/${asset_name}"
    info "下载 sing-box ${tag} (${asset_name})..."
    curl -fsSL --max-time 300 -o "$tarball" "$asset_url" \
        || { err "下载失败: ${asset_url}"; rm -rf "$tmpdir"; exit 1; }

    expected="${asset_digest#sha256:}"
    actual=$(sha256sum "$tarball" | awk '{print $1}')
    if [ "$actual" != "$expected" ]; then
        err "sha256 校验失败！期望 ${expected}，实际 ${actual}，中止安装"
        rm -rf "$tmpdir"
        exit 1
    fi
    info "sha256 校验通过"

    tar -xzf "$tarball" -C "$tmpdir" || { err "解压失败"; rm -rf "$tmpdir"; exit 1; }
    local bin
    bin=$(find "$tmpdir" -type f -name sing-box | head -n1)
    if [ -z "$bin" ]; then
        err "压缩包内未找到 sing-box 二进制"
        rm -rf "$tmpdir"; exit 1
    fi
    install -m 755 "$bin" /usr/bin/sing-box
    rm -rf "$tmpdir"
    info "sing-box 安装成功: $(sing-box version 2>/dev/null | head -n1)"
}

install_singbox() {
    if command -v sing-box >/dev/null 2>&1; then
        warn "检测到已安装 sing-box: $(sing-box version 2>/dev/null | head -n1)"
        local ans=""
        read -r -p "是否重新安装/更新到最新版？(y/N): " ans
        if [[ ! "$ans" =~ ^[Yy]$ ]]; then
            info "跳过 sing-box 安装"
            return 0
        fi
    fi
    install_singbox_binary
}

# ---------------------------------------------------------------- 交互选择
ENABLE_SS=false; ENABLE_HY2=false; ENABLE_TUIC=false
ENABLE_REALITY=false; ENABLE_ANYTLS=false
NODE_SUFFIX=""; CUSTOM_IP=""; REALITY_SNI="addons.mozilla.org"
SS_METHOD="2022-blake3-aes-128-gcm"

ask_node_name() {
    local name=""
    read -r -p "请输入节点名称后缀（留空则不加后缀）: " name
    if [ -n "$name" ]; then
        NODE_SUFFIX="-${name}"
        ensure_config_dir
        echo "$NODE_SUFFIX" > "${CONFIG_DIR}/.node_suffix"
        secure_file "${CONFIG_DIR}/.node_suffix"
    fi
}

select_protocols() {
    info "=== 选择要部署的协议（可多选）==="
    echo "1) Shadowsocks (SS)"
    echo "2) Hysteria2 (HY2)"
    echo "3) TUIC"
    echo "4) VLESS Reality"
    echo "5) AnyTLS Reality"
    local input="" num
    read -r -p "请输入协议编号（多个用空格分隔，如: 1 2 4）: " input
    for num in $input; do
        case "$num" in
            1) ENABLE_SS=true ;;
            2) ENABLE_HY2=true ;;
            3) ENABLE_TUIC=true ;;
            4) ENABLE_REALITY=true ;;
            5) ENABLE_ANYTLS=true ;;
            *) warn "无效选项: ${num}" ;;
        esac
    done
    if ! $ENABLE_SS && ! $ENABLE_HY2 && ! $ENABLE_TUIC \
       && ! $ENABLE_REALITY && ! $ENABLE_ANYTLS; then
        err "未选择任何协议，退出安装"
        exit 1
    fi
    info "已选择协议:"
    $ENABLE_SS      && echo "  - Shadowsocks"
    $ENABLE_HY2     && echo "  - Hysteria2"
    $ENABLE_TUIC    && echo "  - TUIC"
    $ENABLE_REALITY && echo "  - VLESS Reality"
    $ENABLE_ANYTLS  && echo "  - AnyTLS Reality"
    return 0
}

select_ss_method() {
    $ENABLE_SS || return 0
    info "=== 选择 Shadowsocks 加密方式 ==="
    echo "1) 2022-blake3-aes-128-gcm（推荐）"
    echo "2) aes-128-gcm"
    local choice=""
    read -r -p "请输入选择（默认 1）: " choice
    case "${choice:-1}" in
        1) SS_METHOD="2022-blake3-aes-128-gcm" ;;
        2) SS_METHOD="aes-128-gcm" ;;
        *) warn "无效选择，使用默认 2022-blake3-aes-128-gcm" ;;
    esac
    info "SS 加密方式: ${SS_METHOD}"
}

ask_connection_info() {
    read -r -p "请输入节点连接 IP 或 DDNS 域名（留空默认出口 IP）: " CUSTOM_IP
    CUSTOM_IP="$(echo "$CUSTOM_IP" | tr -d '[:space:]')"
    if $ENABLE_REALITY || $ENABLE_ANYTLS; then
        local sni=""
        read -r -p "请输入 Reality 的 SNI（留空默认 addons.mozilla.org）: " sni
        REALITY_SNI="$(echo "${sni:-addons.mozilla.org}" | tr -d '[:space:]')"
    fi
}

# 各协议端口与凭据
PORT_SS=""; PSK_SS=""
PORT_HY2=""; PSK_HY2=""
PORT_TUIC=""; UUID_TUIC=""; PSK_TUIC=""
PORT_REALITY=""; UUID_REALITY=""
PORT_ANYTLS=""; ANYTLS_USER=""; ANYTLS_PSK=""

collect_credentials() {
    if $ENABLE_SS; then
        ask_port "Shadowsocks" SINGBOX_PORT_SS; PORT_SS="$ASK_PORT"
        PSK_SS=$(rand_pass)
    fi
    if $ENABLE_HY2; then
        ask_port "Hysteria2" SINGBOX_PORT_HY2; PORT_HY2="$ASK_PORT"
        PSK_HY2=$(rand_pass)
    fi
    if $ENABLE_TUIC; then
        ask_port "TUIC" SINGBOX_PORT_TUIC; PORT_TUIC="$ASK_PORT"
        UUID_TUIC=$(rand_uuid); PSK_TUIC=$(rand_pass)
    fi
    if $ENABLE_REALITY; then
        ask_port "VLESS Reality" SINGBOX_PORT_REALITY; PORT_REALITY="$ASK_PORT"
        UUID_REALITY=$(rand_uuid)
    fi
    if $ENABLE_ANYTLS; then
        ask_port "AnyTLS Reality" SINGBOX_PORT_ANYTLS; PORT_ANYTLS="$ASK_PORT"
        ANYTLS_USER=$(openssl rand -hex 4); ANYTLS_PSK=$(rand_pass)
    fi
    info "端口与凭据已生成"
}

# ---------------------------------------------------------------- Reality 密钥与证书
REALITY_PK=""; REALITY_PUB=""; REALITY_SID=""
generate_reality_keys() {
    if ! $ENABLE_REALITY && ! $ENABLE_ANYTLS; then
        return 0
    fi
    info "生成 Reality 密钥对..."
    local keys
    keys=$(sing-box generate reality-keypair) \
        || { err "生成 Reality 密钥失败"; exit 1; }
    REALITY_PK=$(echo "$keys"  | awk '/PrivateKey/ {print $NF}' | tr -d '\r')
    REALITY_PUB=$(echo "$keys" | awk '/PublicKey/  {print $NF}' | tr -d '\r')
    REALITY_SID=$(sing-box generate rand 8 --hex) \
        || { err "生成 Reality ShortID 失败"; exit 1; }
    if [ -z "$REALITY_PK" ] || [ -z "$REALITY_PUB" ] || [ -z "$REALITY_SID" ]; then
        err "Reality 密钥生成结果为空"
        exit 1
    fi
    ensure_config_dir
    printf '%s' "$REALITY_PUB" > "${CONFIG_DIR}/.reality_pub"
    printf '%s' "$REALITY_SID" > "${CONFIG_DIR}/.reality_sid"
    secure_file "${CONFIG_DIR}/.reality_pub"
    secure_file "${CONFIG_DIR}/.reality_sid"
}

generate_cert() {
    if ! $ENABLE_HY2 && ! $ENABLE_TUIC; then
        return 0
    fi
    ensure_config_dir
    if [ -f "${CERT_DIR}/fullchain.pem" ] && [ -f "${CERT_DIR}/privkey.pem" ]; then
        info "HY2/TUIC 证书已存在，沿用现有证书"
    else
        info "生成 HY2/TUIC 自签证书..."
        openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout "${CERT_DIR}/privkey.pem" \
            -out "${CERT_DIR}/fullchain.pem" \
            -days 3650 -subj "/CN=www.bing.com" \
            || { err "证书生成失败"; exit 1; }
    fi
    secure_file "${CERT_DIR}/privkey.pem"
    chmod 644 "${CERT_DIR}/fullchain.pem"
}

# ---------------------------------------------------------------- 生成配置
# 用 jq 拼 JSON，避免 sed 占位符替换被特殊字符破坏
build_inbounds_json() {
    local arr="[]" one
    if $ENABLE_SS; then
        one=$(jq -n --argjson port "$PORT_SS" --arg method "$SS_METHOD" \
            --arg password "$PSK_SS" \
            '{type:"shadowsocks", tag:"ss-in", listen:"::",
              listen_port:$port, method:$method, password:$password}')
        arr=$(echo "$arr" | jq --argjson o "$one" '. + [$o]')
    fi
    if $ENABLE_HY2; then
        one=$(jq -n --argjson port "$PORT_HY2" --arg password "$PSK_HY2" \
            --arg cert "${CERT_DIR}/fullchain.pem" --arg key "${CERT_DIR}/privkey.pem" \
            '{type:"hysteria2", tag:"hy2-in", listen:"::", listen_port:$port,
              users:[{password:$password}],
              tls:{enabled:true, alpn:["h3"],
                   certificate_path:$cert, key_path:$key}}')
        arr=$(echo "$arr" | jq --argjson o "$one" '. + [$o]')
    fi
    if $ENABLE_TUIC; then
        one=$(jq -n --argjson port "$PORT_TUIC" --arg uuid "$UUID_TUIC" \
            --arg password "$PSK_TUIC" \
            --arg cert "${CERT_DIR}/fullchain.pem" --arg key "${CERT_DIR}/privkey.pem" \
            '{type:"tuic", tag:"tuic-in", listen:"::", listen_port:$port,
              users:[{uuid:$uuid, password:$password}],
              congestion_control:"bbr",
              tls:{enabled:true, alpn:["h3"],
                   certificate_path:$cert, key_path:$key}}')
        arr=$(echo "$arr" | jq --argjson o "$one" '. + [$o]')
    fi
    if $ENABLE_REALITY; then
        one=$(jq -n --argjson port "$PORT_REALITY" --arg uuid "$UUID_REALITY" \
            --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
            '{type:"vless", tag:"vless-in", listen:"::", listen_port:$port,
              users:[{uuid:$uuid, flow:"xtls-rprx-vision"}],
              tls:{enabled:true, server_name:$sni,
                   reality:{enabled:true,
                            handshake:{server:$sni, server_port:443},
                            private_key:$pk, short_id:[$sid]}}}')
        arr=$(echo "$arr" | jq --argjson o "$one" '. + [$o]')
    fi
    if $ENABLE_ANYTLS; then
        one=$(jq -n --argjson port "$PORT_ANYTLS" --arg user "$ANYTLS_USER" \
            --arg password "$ANYTLS_PSK" \
            --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
            '{type:"anytls", tag:"anytls-in", listen:"::", listen_port:$port,
              users:[{name:$user, password:$password}], padding_scheme:[],
              tls:{enabled:true, server_name:$sni,
                   reality:{enabled:true,
                            handshake:{server:$sni, server_port:443},
                            private_key:$pk, short_id:[$sid]}}}')
        arr=$(echo "$arr" | jq --argjson o "$one" '. + [$o]')
    fi
    echo "$arr"
}

CONFIG_BACKUP=""
create_config() {
    ensure_config_dir
    info "生成配置文件: ${CONFIG_PATH}"
    CONFIG_BACKUP=$(backup_file "$CONFIG_PATH")

    local inbounds
    inbounds=$(build_inbounds_json)
    jq -n --argjson inbounds "$inbounds" \
        '{log:{level:"info", timestamp:true},
          ntp:{enabled:true, server:"time.apple.com", server_port:123,
               interval:"30m"},
          inbounds:$inbounds,
          outbounds:[{type:"direct", tag:"direct-out"}]}' \
        > "$CONFIG_PATH"
    secure_file "$CONFIG_PATH"

    # 校验失败：恢复备份并中止，不硬启动
    if ! sing-box check -c "$CONFIG_PATH" >/dev/null 2>&1; then
        err "配置文件校验失败（sing-box check 未通过）"
        if [ -n "$CONFIG_BACKUP" ] && [ -f "$CONFIG_BACKUP" ]; then
            cp -a "$CONFIG_BACKUP" "$CONFIG_PATH"
            secure_file "$CONFIG_PATH"
            err "已恢复原配置: ${CONFIG_BACKUP}"
        fi
        exit 1
    fi
    info "配置文件校验通过"

    # 协议标记与凭据缓存（含密钥，权限 600）
    cat > "$PROTOCOL_FILE" <<EOF
ENABLE_SS=${ENABLE_SS}
ENABLE_HY2=${ENABLE_HY2}
ENABLE_TUIC=${ENABLE_TUIC}
ENABLE_REALITY=${ENABLE_REALITY}
ENABLE_ANYTLS=${ENABLE_ANYTLS}
EOF
    secure_file "$PROTOCOL_FILE"

    {
        echo "ENABLE_SS=${ENABLE_SS}"
        echo "ENABLE_HY2=${ENABLE_HY2}"
        echo "ENABLE_TUIC=${ENABLE_TUIC}"
        echo "ENABLE_REALITY=${ENABLE_REALITY}"
        echo "ENABLE_ANYTLS=${ENABLE_ANYTLS}"
        echo "CUSTOM_IP=${CUSTOM_IP}"
        echo "REALITY_SNI=${REALITY_SNI}"
        $ENABLE_SS      && echo "SS_PORT=${PORT_SS}"           && echo "SS_PSK=${PSK_SS}" && echo "SS_METHOD=${SS_METHOD}"
        $ENABLE_HY2     && echo "HY2_PORT=${PORT_HY2}"         && echo "HY2_PSK=${PSK_HY2}"
        $ENABLE_TUIC    && echo "TUIC_PORT=${PORT_TUIC}"       && echo "TUIC_UUID=${UUID_TUIC}" && echo "TUIC_PSK=${PSK_TUIC}"
        $ENABLE_REALITY && echo "REALITY_PORT=${PORT_REALITY}" && echo "REALITY_UUID=${UUID_REALITY}"
        $ENABLE_ANYTLS  && echo "ANYTLS_PORT=${PORT_ANYTLS}"   && echo "ANYTLS_USER=${ANYTLS_USER}" && echo "ANYTLS_PSK=${ANYTLS_PSK}"
        if $ENABLE_REALITY || $ENABLE_ANYTLS; then
            echo "REALITY_PK=${REALITY_PK}"
            echo "REALITY_PUB=${REALITY_PUB}"
            echo "REALITY_SID=${REALITY_SID}"
        fi
    } > "$CACHE_FILE"
    secure_file "$CACHE_FILE"
}

# ---------------------------------------------------------------- 系统服务
SERVICE_PATH=""
setup_service() {
    info "配置系统服务..."
    if [ "$OS" = "alpine" ]; then
        SERVICE_PATH="/etc/init.d/sing-box"
        backup_file "$SERVICE_PATH" >/dev/null
        cat > "$SERVICE_PATH" <<'OPENRC'
#!/sbin/openrc-run
name="sing-box"
description="Sing-box Proxy Server"
command="/usr/bin/sing-box"
command_args="run -c /etc/sing-box/config.json"
pidfile="/run/${RC_SVCNAME}.pid"
command_background="yes"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"
supervisor=supervise-daemon
supervise_daemon_args="--respawn-max 0 --respawn-delay 5"
depend() {
    need net
    after firewall
}
start_pre() {
    checkpath --directory --mode 0755 /var/log
    checkpath --directory --mode 0755 /run
}
OPENRC
        chmod +x "$SERVICE_PATH"
        rc-update add sing-box default >/dev/null 2>&1 \
            || warn "添加开机自启失败"
        rc-service sing-box restart || {
            err "服务启动失败"
            tail -20 /var/log/sing-box.err 2>/dev/null || true
            exit 1
        }
    else
        SERVICE_PATH="/etc/systemd/system/sing-box.service"
        backup_file "$SERVICE_PATH" >/dev/null
        cat > "$SERVICE_PATH" <<'SYSTEMD'
[Unit]
Description=Sing-box Proxy Server
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target
Wants=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/etc/sing-box
ExecStart=/usr/bin/sing-box run -c /etc/sing-box/config.json
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
SYSTEMD
        systemctl daemon-reload
        systemctl enable sing-box >/dev/null 2>&1
        systemctl restart sing-box || {
            err "服务启动失败"
            journalctl -u sing-box -n 30 --no-pager || true
            exit 1
        }
    fi
    sleep 2
    info "服务已启动: ${SERVICE_PATH}"
}

service_hint() {
    if [ "$OS" = "alpine" ]; then
        echo "   启动: rc-service sing-box start | 停止: rc-service sing-box stop"
        echo "   状态: rc-service sing-box status | 日志: tail -f /var/log/sing-box.log"
    else
        echo "   启动: systemctl start sing-box | 停止: systemctl stop sing-box"
        echo "   状态: systemctl status sing-box | 日志: journalctl -u sing-box -f"
    fi
}

# ---------------------------------------------------------------- 客户端链接
generate_uris() {
    local host="$1"
    if $ENABLE_SS; then
        local userinfo="${SS_METHOD}:${PSK_SS}" b64
        b64=$(printf '%s' "$userinfo" | base64 -w0 2>/dev/null \
              || printf '%s' "$userinfo" | base64 | tr -d '\n')
        echo "=== Shadowsocks (SS) ==="
        echo "ss://$(url_encode "$userinfo")@${host}:${PORT_SS}#ss${NODE_SUFFIX}"
        echo "ss://${b64}@${host}:${PORT_SS}#ss${NODE_SUFFIX}"
        echo ""
    fi
    if $ENABLE_HY2; then
        echo "=== Hysteria2 (HY2) ==="
        echo "hy2://$(url_encode "$PSK_HY2")@${host}:${PORT_HY2}/?sni=www.bing.com&alpn=h3&insecure=1#hy2${NODE_SUFFIX}"
        echo ""
    fi
    if $ENABLE_TUIC; then
        echo "=== TUIC ==="
        echo "tuic://${UUID_TUIC}:$(url_encode "$PSK_TUIC")@${host}:${PORT_TUIC}/?congestion_control=bbr&alpn=h3&sni=www.bing.com&insecure=1#tuic${NODE_SUFFIX}"
        echo ""
    fi
    if $ENABLE_REALITY; then
        echo "=== VLESS Reality ==="
        echo "vless://${UUID_REALITY}@${host}:${PORT_REALITY}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}#reality${NODE_SUFFIX}"
        echo ""
    fi
    if $ENABLE_ANYTLS; then
        echo "=== AnyTLS Reality ==="
        echo "anytls://$(url_encode "$ANYTLS_PSK")@${host}:${PORT_ANYTLS}/?security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}#anytls${NODE_SUFFIX}"
        echo ""
    fi
}

print_summary() {
    local pub_ip
    if [ -n "$CUSTOM_IP" ]; then
        pub_ip="$CUSTOM_IP"
    else
        pub_ip=$(get_public_ip || echo "YOUR_SERVER_IP")
        [ "$pub_ip" = "YOUR_SERVER_IP" ] && warn "无法获取公网 IP，链接中请手动替换"
    fi

    generate_uris "$pub_ip" > "$URI_FILE"
    secure_file "$URI_FILE"

    echo ""
    echo "=========================================="
    info "Sing-box 部署完成!"
    echo "=========================================="
    $ENABLE_SS      && echo "   SS 端口: ${PORT_SS} | 加密: ${SS_METHOD}"
    $ENABLE_HY2     && echo "   HY2 端口: ${PORT_HY2}"
    $ENABLE_TUIC    && echo "   TUIC 端口: ${PORT_TUIC}"
    $ENABLE_REALITY && echo "   VLESS Reality 端口: ${PORT_REALITY} | SNI: ${REALITY_SNI}"
    $ENABLE_ANYTLS  && echo "   AnyTLS Reality 端口: ${PORT_ANYTLS} | SNI: ${REALITY_SNI}"
    echo "   服务器: ${pub_ip}"
    echo ""
    info "文件位置（密钥文件权限均为 600，目录 700）:"
    echo "   配置: ${CONFIG_PATH}"
    echo "   链接: ${URI_FILE}"
    echo "   服务: ${SERVICE_PATH}"
    echo ""
    info "客户端链接:"
    sed 's/^/   /' "$URI_FILE"
    info "管理命令:"
    service_hint
    echo "   管理面板: peizhi"
    echo ""
    warn "请确认云厂商安全组 / 系统防火墙已放行上面用到的端口（HY2/TUIC 为 UDP）"
    echo "=========================================="
}

# ---------------------------------------------------------------- peizhi 管理面板
install_panel() {
    info "安装管理面板: ${PANEL_PATH}（命令: peizhi）"
    cat > "$PANEL_PATH" <<'PEIZHI_EOF'
#!/usr/bin/env bash
# peizhi —— Sing-box 管理面板（由 singbox-deploy 安装）
set -euo pipefail

CONFIG_DIR="/etc/sing-box"
CONFIG_PATH="${CONFIG_DIR}/config.json"
CACHE_FILE="${CONFIG_DIR}/.config_cache"
PROTOCOL_FILE="${CONFIG_DIR}/.protocols"
URI_FILE="${CONFIG_DIR}/uris.txt"

info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }

OS="unknown"
detect_os() {
    local id="" like=""
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        id="${ID:-}"; like="${ID_LIKE:-}"
    fi
    case " ${id} ${like} " in
        *alpine*)                OS="alpine" ;;
        *debian*|*ubuntu*)       OS="debian" ;;
        *centos*|*rhel*|*fedora*) OS="redhat" ;;
        *)                       OS="unknown" ;;
    esac
}
detect_os

secure_file() { [ -f "$1" ] && chmod 600 "$1"; }

backup_file() {
    local f="$1"
    if [ -f "$f" ]; then
        local bak="${f}.bak.$(date +%Y%m%d%H%M%S)"
        cp -a "$f" "$bak"
        chmod 600 "$bak" 2>/dev/null || true
        echo "$bak"
    fi
}

service_start()   { [ "$OS" = "alpine" ] && rc-service sing-box start   || systemctl start sing-box; }
service_stop()    { [ "$OS" = "alpine" ] && rc-service sing-box stop    || systemctl stop sing-box; }
service_restart() { [ "$OS" = "alpine" ] && rc-service sing-box restart || systemctl restart sing-box; }
service_status()  { [ "$OS" = "alpine" ] && rc-service sing-box status  || systemctl status sing-box --no-pager; }

rand_pass() { openssl rand -base64 16 | tr -d '\n\r'; }

# 端口冲突检查（TCP/UDP），与安装脚本同一套逻辑
port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$" && return 0
        ss -uln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$" && return 0
        return 1
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tuln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$" && return 0
        return 1
    else
        local hex f
        hex=$(printf '%04X' "$port")
        for f in /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; do
            [ -r "$f" ] || continue
            awk -v h=":${hex}" '$2 ~ h"$" {found=1} END {exit !found}' "$f" && return 0
        done
        return 1
    fi
}

rand_port() {
    local port try
    for try in $(seq 1 100); do
        port=$(shuf -i 10000-60000 -n 1 2>/dev/null || echo $((RANDOM % 50001 + 10000)))
        port_in_use "$port" || { echo "$port"; return 0; }
    done
    err "随机端口连续冲突，请手动指定"
    return 1
}

url_encode() {
    printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's/+/%2B/g' \
        -e 's/\//%2F/g' -e 's/=/%3D/g'
}

get_public_ip() {
    local url ip
    for url in "https://api.ipify.org" "https://ipinfo.io/ip" "https://ifconfig.me"; do
        ip=$(curl -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"; return 0
        fi
    done
    echo "YOUR_SERVER_IP"
}

# 读取协议标记与凭据缓存；端口以 config.json 为准
ENABLE_SS=false; ENABLE_HY2=false; ENABLE_TUIC=false
ENABLE_REALITY=false; ENABLE_ANYTLS=false
CUSTOM_IP=""; REALITY_SNI="addons.mozilla.org"
read_config() {
    if [ ! -f "$CONFIG_PATH" ]; then
        err "未找到配置文件: ${CONFIG_PATH}（请先运行安装脚本）"
        return 1
    fi
    [ -f "$PROTOCOL_FILE" ] && . "$PROTOCOL_FILE"
    [ -f "$CACHE_FILE" ] && . "$CACHE_FILE"
    REALITY_SNI="${REALITY_SNI:-addons.mozilla.org}"
    if [ "$ENABLE_SS" = "true" ]; then
        SS_PORT=$(jq -r '.inbounds[] | select(.type=="shadowsocks") | .listen_port' "$CONFIG_PATH" | head -n1)
        SS_PSK=$(jq -r '.inbounds[] | select(.type=="shadowsocks") | .password' "$CONFIG_PATH" | head -n1)
        SS_METHOD=$(jq -r '.inbounds[] | select(.type=="shadowsocks") | .method' "$CONFIG_PATH" | head -n1)
    fi
    if [ "$ENABLE_HY2" = "true" ]; then
        HY2_PORT=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .listen_port' "$CONFIG_PATH" | head -n1)
        HY2_PSK=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .users[0].password' "$CONFIG_PATH" | head -n1)
    fi
    if [ "$ENABLE_TUIC" = "true" ]; then
        TUIC_PORT=$(jq -r '.inbounds[] | select(.type=="tuic") | .listen_port' "$CONFIG_PATH" | head -n1)
        TUIC_UUID=$(jq -r '.inbounds[] | select(.type=="tuic") | .users[0].uuid' "$CONFIG_PATH" | head -n1)
        TUIC_PSK=$(jq -r '.inbounds[] | select(.type=="tuic") | .users[0].password' "$CONFIG_PATH" | head -n1)
    fi
    if [ "$ENABLE_REALITY" = "true" ]; then
        REALITY_PORT=$(jq -r '.inbounds[] | select(.type=="vless") | .listen_port' "$CONFIG_PATH" | head -n1)
        REALITY_UUID=$(jq -r '.inbounds[] | select(.type=="vless") | .users[0].uuid' "$CONFIG_PATH" | head -n1)
    fi
    if [ "$ENABLE_ANYTLS" = "true" ]; then
        ANYTLS_PORT=$(jq -r '.inbounds[] | select(.type=="anytls") | .listen_port' "$CONFIG_PATH" | head -n1)
        ANYTLS_USER=$(jq -r '.inbounds[] | select(.type=="anytls") | .users[0].name' "$CONFIG_PATH" | head -n1)
        ANYTLS_PSK=$(jq -r '.inbounds[] | select(.type=="anytls") | .users[0].password' "$CONFIG_PATH" | head -n1)
    fi
    if [ "$ENABLE_REALITY" = "true" ] || [ "$ENABLE_ANYTLS" = "true" ]; then
        REALITY_SID=$(jq -r '.inbounds[] | select(.tls.reality.enabled == true)
                             | .tls.reality.short_id[0]' "$CONFIG_PATH" | head -n1)
        [ -f "${CONFIG_DIR}/.reality_pub" ] && REALITY_PUB=$(cat "${CONFIG_DIR}/.reality_pub")
    fi
    return 0
}

generate_uris() {
    read_config || return 1
    local host suffix=""
    if [ -n "${CUSTOM_IP:-}" ]; then host="$CUSTOM_IP"; else host=$(get_public_ip); fi
    [ -f "${CONFIG_DIR}/.node_suffix" ] && suffix=$(cat "${CONFIG_DIR}/.node_suffix")
    {
        if [ "$ENABLE_SS" = "true" ]; then
            local userinfo="${SS_METHOD}:${SS_PSK}" b64
            b64=$(printf '%s' "$userinfo" | base64 -w0 2>/dev/null \
                  || printf '%s' "$userinfo" | base64 | tr -d '\n')
            echo "=== Shadowsocks (SS) ==="
            echo "ss://$(url_encode "$userinfo")@${host}:${SS_PORT}#ss${suffix}"
            echo "ss://${b64}@${host}:${SS_PORT}#ss${suffix}"
            echo ""
        fi
        if [ "$ENABLE_HY2" = "true" ]; then
            echo "=== Hysteria2 (HY2) ==="
            echo "hy2://$(url_encode "$HY2_PSK")@${host}:${HY2_PORT}/?sni=www.bing.com&alpn=h3&insecure=1#hy2${suffix}"
            echo ""
        fi
        if [ "$ENABLE_TUIC" = "true" ]; then
            echo "=== TUIC ==="
            echo "tuic://${TUIC_UUID}:$(url_encode "$TUIC_PSK")@${host}:${TUIC_PORT}/?congestion_control=bbr&alpn=h3&sni=www.bing.com&insecure=1#tuic${suffix}"
            echo ""
        fi
        if [ "$ENABLE_REALITY" = "true" ]; then
            echo "=== VLESS Reality ==="
            echo "vless://${REALITY_UUID}@${host}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}#reality${suffix}"
            echo ""
        fi
        if [ "$ENABLE_ANYTLS" = "true" ]; then
            echo "=== AnyTLS Reality ==="
            echo "anytls://$(url_encode "$ANYTLS_PSK")@${host}:${ANYTLS_PORT}/?security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}#anytls${suffix}"
            echo ""
        fi
    } > "$URI_FILE"
    secure_file "$URI_FILE"
    info "链接已保存到: ${URI_FILE}（权限 600）"
}

action_view_uri() {
    generate_uris || return 1
    echo ""
    cat "$URI_FILE"
}

action_view_config() { echo "$CONFIG_PATH"; }

action_edit_config() {
    [ -f "$CONFIG_PATH" ] || { err "配置文件不存在: ${CONFIG_PATH}"; return 1; }
    local bak
    bak=$(backup_file "$CONFIG_PATH")
    info "已备份原配置: ${bak}"
    ${EDITOR:-nano} "$CONFIG_PATH" 2>/dev/null || ${EDITOR:-vi} "$CONFIG_PATH"
    secure_file "$CONFIG_PATH"
    if sing-box check -c "$CONFIG_PATH" >/dev/null 2>&1; then
        info "配置校验通过，重启服务"
        service_restart || warn "重启失败"
        generate_uris || true
    else
        err "配置校验失败，恢复备份且不重启服务"
        cp -a "$bak" "$CONFIG_PATH"
        secure_file "$CONFIG_PATH"
    fi
}

# 重置某协议端口：查冲突，备份配置，校验不过恢复
# 用法: reset_port <inbound type> <显示名> <当前端口>
reset_port() {
    local type="$1" label="$2" cur="$3" input="" new_port bak
    while true; do
        read -r -p "输入新的 ${label} 端口（回车保持 ${cur}，输入 r 随机）: " input
        if [ -z "$input" ]; then
            new_port="$cur"; break
        elif [ "$input" = "r" ]; then
            new_port=$(rand_port); break
        elif ! [[ "$input" =~ ^[0-9]+$ ]] || [ "$input" -lt 1 ] || [ "$input" -gt 65535 ]; then
            warn "端口必须是 1-65535 的数字"
        elif [ "$input" != "$cur" ] && port_in_use "$input"; then
            warn "端口 ${input} 已被占用，请换一个"
        else
            new_port="$input"; break
        fi
    done
    [ "$new_port" = "$cur" ] && { info "端口未变更"; return 0; }

    bak=$(backup_file "$CONFIG_PATH")
    service_stop || warn "停止服务失败"
    jq --arg t "$type" --argjson p "$new_port" \
        '.inbounds |= map(if .type == $t then .listen_port = $p else . end)' \
        "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" && mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
    secure_file "$CONFIG_PATH"
    if ! sing-box check -c "$CONFIG_PATH" >/dev/null 2>&1; then
        err "配置校验失败，恢复备份"
        cp -a "$bak" "$CONFIG_PATH"
        secure_file "$CONFIG_PATH"
        service_start || warn "启动服务失败"
        return 1
    fi
    service_start || warn "启动服务失败"
    sleep 1
    generate_uris || warn "生成链接失败"
    info "${label} 端口已更新为 ${new_port}（记得放行防火墙/安全组）"
}

# 更新 sing-box：与安装脚本同一套校验下载逻辑
action_update() {
    info "开始更新 sing-box..."
    if [ "$OS" = "alpine" ]; then
        apk update && apk upgrade --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community sing-box \
            || { err "更新失败"; return 1; }
    else
        local arch
        case "$(uname -m)" in
            x86_64|amd64)  arch="amd64" ;;
            aarch64|arm64) arch="arm64" ;;
            *) err "不支持的架构: $(uname -m)"; return 1 ;;
        esac
        local api_json tag asset_name asset_url asset_digest
        api_json=$(curl -fsSL --max-time 30 \
            https://api.github.com/repos/SagerNet/sing-box/releases/latest) \
            || { err "无法访问 GitHub API"; return 1; }
        tag=$(echo "$api_json" | jq -r '.tag_name // empty')
        asset_name=$(echo "$api_json" | jq -r --arg a "$arch" \
            '.assets[] | select(.name | test("linux-" + $a + "\\.tar\\.gz$")) | .name' | head -n1)
        asset_url=$(echo "$api_json" | jq -r --arg n "$asset_name" \
            '.assets[] | select(.name == $n) | .browser_download_url' | head -n1)
        asset_digest=$(echo "$api_json" | jq -r --arg n "$asset_name" \
            '.assets[] | select(.name == $n) | .digest // empty' | head -n1)
        if [ -z "$asset_name" ] || [ -z "$asset_url" ] || [ -z "$asset_digest" ]; then
            err "未找到可校验的安装包（linux-${arch}），拒绝更新"
            return 1
        fi
        local tmpdir tarball expected actual bin
        tmpdir=$(mktemp -d)
        tarball="${tmpdir}/${asset_name}"
        info "下载 sing-box ${tag} (${asset_name})..."
        curl -fsSL --max-time 300 -o "$tarball" "$asset_url" \
            || { err "下载失败"; rm -rf "$tmpdir"; return 1; }
        expected="${asset_digest#sha256:}"
        actual=$(sha256sum "$tarball" | awk '{print $1}')
        if [ "$actual" != "$expected" ]; then
            err "sha256 校验失败，中止更新"
            rm -rf "$tmpdir"; return 1
        fi
        info "sha256 校验通过"
        tar -xzf "$tarball" -C "$tmpdir" || { err "解压失败"; rm -rf "$tmpdir"; return 1; }
        bin=$(find "$tmpdir" -type f -name sing-box | head -n1)
        [ -n "$bin" ] || { err "压缩包内未找到 sing-box 二进制"; rm -rf "$tmpdir"; return 1; }
        install -m 755 "$bin" /usr/bin/sing-box
        rm -rf "$tmpdir"
    fi
    info "当前版本: $(sing-box version 2>/dev/null | head -n1)"
    service_restart || warn "重启失败"
}

# 生成线路机（中转机）安装脚本：VLESS Reality 入站 -> SS 转发回本机
action_generate_relay() {
    read_config || return 1
    if [ "$ENABLE_SS" != "true" ]; then
        warn "线路机转发需要本机有 SS 入站，当前未启用 SS"
        local ans=""
        read -r -p "是否现在补部署 SS 协议？(y/N): " ans
        if [[ "$ans" =~ ^[Yy]$ ]]; then
            local bak
            SS_PORT=$(rand_port)
            SS_PSK=$(rand_pass)
            SS_METHOD="aes-128-gcm"
            bak=$(backup_file "$CONFIG_PATH")
            service_stop || warn "停止服务失败"
            jq --argjson port "$SS_PORT" --arg psk "$SS_PSK" \
                '.inbounds += [{type:"shadowsocks", tag:"ss-in", listen:"::",
                                listen_port:$port, method:"aes-128-gcm",
                                password:$psk}]' \
                "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                && mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            secure_file "$CONFIG_PATH"
            if ! sing-box check -c "$CONFIG_PATH" >/dev/null 2>&1; then
                err "配置校验失败，恢复备份"
                cp -a "$bak" "$CONFIG_PATH"; secure_file "$CONFIG_PATH"
                service_start || warn "启动服务失败"
                return 1
            fi
            sed -i 's/^ENABLE_SS=.*/ENABLE_SS=true/' "$PROTOCOL_FILE" 2>/dev/null \
                || echo "ENABLE_SS=true" >> "$PROTOCOL_FILE"
            sed -i 's/^ENABLE_SS=.*/ENABLE_SS=true/' "$CACHE_FILE" 2>/dev/null || true
            {
                echo "SS_PORT=${SS_PORT}"
                echo "SS_PSK=${SS_PSK}"
                echo "SS_METHOD=${SS_METHOD}"
            } >> "$CACHE_FILE"
            secure_file "$PROTOCOL_FILE"; secure_file "$CACHE_FILE"
            ENABLE_SS=true
            service_start || warn "启动服务失败"
            sleep 1
            info "SS 已部署，端口: ${SS_PORT}（记得放行防火墙/安全组）"
            read_config || return 1
        else
            err "已取消生成线路机脚本"
            return 1
        fi
    fi

    local inbound_ip
    if [ -n "${CUSTOM_IP:-}" ]; then inbound_ip="$CUSTOM_IP"; else inbound_ip=$(get_public_ip); fi

    local relay_script="/tmp/relay-install.sh"
    info "生成线路机脚本: ${relay_script}（含 SS 密码，权限 600）"
    cat > "$relay_script" <<'RELAY_EOF'
#!/usr/bin/env bash
# 线路机（中转机）安装脚本：VLESS Reality 入站，流量经 SS 转发到落地机
set -euo pipefail
info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }
[ "$(id -u)" != "0" ] && err "必须以 root 运行" && exit 1

OS="unknown"
if [ -f /etc/os-release ]; then
    . /etc/os-release
    case " ${ID:-} ${ID_LIKE:-} " in
        *alpine*) OS="alpine" ;;
        *debian*|*ubuntu*) OS="debian" ;;
        *centos*|*rhel*|*fedora*) OS="redhat" ;;
    esac
fi

info "安装依赖..."
case "$OS" in
    alpine) apk update; apk add --no-cache bash curl ca-certificates openssl openrc jq iproute2 ;;
    debian) export DEBIAN_FRONTEND=noninteractive; apt-get update -y; apt-get install -y curl ca-certificates openssl jq iproute2 ;;
    redhat) yum install -y curl ca-certificates openssl jq iproute ;;
    *) err "未识别的系统类型"; exit 1 ;;
esac

info "安装 sing-box（下载后校验 sha256）..."
if [ "$OS" = "alpine" ]; then
    apk add --no-cache --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community sing-box
else
    case "$(uname -m)" in
        x86_64|amd64) ARCH="amd64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *) err "不支持的架构: $(uname -m)"; exit 1 ;;
    esac
    API_JSON=$(curl -fsSL --max-time 30 https://api.github.com/repos/SagerNet/sing-box/releases/latest)
    ASSET_NAME=$(echo "$API_JSON" | jq -r --arg a "$ARCH" '.assets[] | select(.name | test("linux-" + $a + "\\.tar\\.gz$")) | .name' | head -n1)
    ASSET_URL=$(echo "$API_JSON" | jq -r --arg n "$ASSET_NAME" '.assets[] | select(.name == $n) | .browser_download_url' | head -n1)
    ASSET_DIGEST=$(echo "$API_JSON" | jq -r --arg n "$ASSET_NAME" '.assets[] | select(.name == $n) | .digest // empty' | head -n1)
    if [ -z "$ASSET_NAME" ] || [ -z "$ASSET_URL" ] || [ -z "$ASSET_DIGEST" ]; then
        err "未找到可校验的安装包，拒绝安装"; exit 1
    fi
    TMPDIR=$(mktemp -d)
    curl -fsSL --max-time 300 -o "${TMPDIR}/${ASSET_NAME}" "$ASSET_URL"
    EXPECTED="${ASSET_DIGEST#sha256:}"
    ACTUAL=$(sha256sum "${TMPDIR}/${ASSET_NAME}" | awk '{print $1}')
    if [ "$ACTUAL" != "$EXPECTED" ]; then
        err "sha256 校验失败，中止安装"; rm -rf "$TMPDIR"; exit 1
    fi
    info "sha256 校验通过"
    tar -xzf "${TMPDIR}/${ASSET_NAME}" -C "$TMPDIR"
    BIN=$(find "$TMPDIR" -type f -name sing-box | head -n1)
    install -m 755 "$BIN" /usr/bin/sing-box
    rm -rf "$TMPDIR"
fi

port_in_use() {
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1$" && return 0
        ss -uln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1$" && return 0
        return 1
    fi
    return 1
}
rand_port() {
    local p try
    for try in $(seq 1 100); do
        p=$(shuf -i 20000-65000 -n 1 2>/dev/null || echo $((RANDOM % 45001 + 20000)))
        port_in_use "$p" || { echo "$p"; return 0; }
    done
    err "随机端口连续冲突"; return 1
}

UUID=$(cat /proc/sys/kernel/random/uuid)
KEYS=$(sing-box generate reality-keypair)
REALITY_PK=$(echo "$KEYS" | awk '/PrivateKey/ {print $NF}' | tr -d '\r')
REALITY_PUB=$(echo "$KEYS" | awk '/PublicKey/ {print $NF}' | tr -d '\r')
REALITY_SID=$(sing-box generate rand 8 --hex)

while true; do
    read -r -p "请输入线路机监听端口（留空随机）: " USER_PORT
    if [ -z "$USER_PORT" ]; then
        LISTEN_PORT=$(rand_port); break
    elif ! [[ "$USER_PORT" =~ ^[0-9]+$ ]] || [ "$USER_PORT" -lt 1 ] || [ "$USER_PORT" -gt 65535 ]; then
        echo "端口必须是 1-65535 的数字"
    elif port_in_use "$USER_PORT"; then
        echo "端口 ${USER_PORT} 已被占用，请换一个"
    else
        LISTEN_PORT="$USER_PORT"; break
    fi
done

mkdir -p /etc/sing-box
chmod 700 /etc/sing-box
if [ -f /etc/sing-box/config.json ]; then
    cp -a /etc/sing-box/config.json "/etc/sing-box/config.json.bak.$(date +%Y%m%d%H%M%S)"
    chmod 600 /etc/sing-box/config.json.bak.* 2>/dev/null || true
    info "已备份原配置"
fi

jq -n --argjson port "$LISTEN_PORT" --arg uuid "$UUID" \
    --arg sni "__REALITY_SNI__" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
    --arg server "__INBOUND_IP__" --argjson sport __INBOUND_PORT__ \
    --arg method "__INBOUND_METHOD__" --arg password "__INBOUND_PASSWORD__" \
    '{log:{level:"info", timestamp:true},
      inbounds:[{type:"vless", tag:"vless-in", listen:"::", listen_port:$port,
                 users:[{uuid:$uuid, flow:"xtls-rprx-vision"}],
                 tls:{enabled:true, server_name:$sni,
                      reality:{enabled:true,
                               handshake:{server:$sni, server_port:443},
                               private_key:$pk, short_id:[$sid]}}}],
      outbounds:[{type:"shadowsocks", tag:"relay-out", server:$server,
                  server_port:$sport, method:$method, password:$password},
                 {type:"direct", tag:"direct-out"}],
      route:{rules:[{inbound:"vless-in", outbound:"relay-out"}]}}' \
    > /etc/sing-box/config.json
chmod 600 /etc/sing-box/config.json
sing-box check -c /etc/sing-box/config.json || { err "配置校验失败，中止"; exit 1; }

if [ "$OS" = "alpine" ]; then
    cat > /etc/init.d/sing-box <<'SVC'
#!/sbin/openrc-run
name="sing-box"
command="/usr/bin/sing-box"
command_args="run -c /etc/sing-box/config.json"
command_background="yes"
pidfile="/run/sing-box.pid"
supervisor=supervise-daemon
supervise_daemon_args="--respawn-max 0 --respawn-delay 5"
depend() { need net; after firewall; }
SVC
    chmod +x /etc/init.d/sing-box
    rc-update add sing-box default >/dev/null 2>&1 || true
    rc-service sing-box restart
else
    cat > /etc/systemd/system/sing-box.service <<'SYSTEMD'
[Unit]
Description=Sing-box Relay
After=network.target nss-lookup.target
Wants=network.target
[Service]
Type=simple
User=root
WorkingDirectory=/etc/sing-box
ExecStart=/usr/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=10s
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
SYSTEMD
    systemctl daemon-reload
    systemctl enable sing-box >/dev/null 2>&1
    systemctl restart sing-box
fi

PUB_IP=$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || echo "YOUR_RELAY_IP")
RELAY_URI="vless://${UUID}@${PUB_IP}:${LISTEN_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=__REALITY_SNI__&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}#relay"
echo "$RELAY_URI" > /etc/sing-box/relay_uri.txt
chmod 600 /etc/sing-box/relay_uri.txt
echo ""
info "线路机部署完成，中转节点链接:"
echo "$RELAY_URI"
echo ""
info "链接已保存到 /etc/sing-box/relay_uri.txt（权限 600）"
info "请确认防火墙/安全组已放行端口 ${LISTEN_PORT}"
RELAY_EOF

    sed -i "s|__INBOUND_IP__|${inbound_ip}|g" "$relay_script"
    sed -i "s|__INBOUND_PORT__|${SS_PORT}|g" "$relay_script"
    sed -i "s|__INBOUND_METHOD__|${SS_METHOD}|g" "$relay_script"
    sed -i "s|__INBOUND_PASSWORD__|${SS_PSK}|g" "$relay_script"
    sed -i "s|__REALITY_SNI__|${REALITY_SNI}|g" "$relay_script"
    chmod 600 "$relay_script"

    info "线路机脚本已生成: ${relay_script}"
    echo "把该文件复制到线路机后执行: bash relay-install.sh"
    echo "注意：脚本内含本机 SS 密码，传输时请走安全通道（如 scp），用完删除。"
}

action_uninstall() {
    local confirm=""
    read -r -p "确认卸载 sing-box 及 peizhi 管理面板？(y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        info "已取消"
        return 0
    fi
    info "正在卸载..."
    service_stop || true
    if [ "$OS" = "alpine" ]; then
        rc-update del sing-box default 2>/dev/null || true
        rm -f /etc/init.d/sing-box
        apk del sing-box 2>/dev/null || true
    else
        systemctl disable sing-box 2>/dev/null || true
        rm -f /etc/systemd/system/sing-box.service
        systemctl daemon-reload 2>/dev/null || true
    fi
    rm -rf "$CONFIG_DIR" /var/log/sing-box.log /var/log/sing-box.err
    rm -f /usr/bin/sing-box /usr/local/bin/peizhi /usr/bin/peizhi
    info "卸载完成"
}

show_menu() {
    read_config 2>/dev/null || true
    echo ""
    echo "=========================="
    echo " Sing-box 管理面板 (peizhi)"
    echo "=========================="
    echo "1) 查看协议链接"
    echo "2) 查看配置文件路径"
    echo "3) 编辑配置文件"
    local option=4
    declare -g -A MENU_MAP=()
    if [ "$ENABLE_SS" = "true" ]; then
        echo "${option}) 重置 SS 端口"; MENU_MAP[$option]="reset_ss"; option=$((option + 1))
    fi
    if [ "$ENABLE_HY2" = "true" ]; then
        echo "${option}) 重置 HY2 端口"; MENU_MAP[$option]="reset_hy2"; option=$((option + 1))
    fi
    if [ "$ENABLE_TUIC" = "true" ]; then
        echo "${option}) 重置 TUIC 端口"; MENU_MAP[$option]="reset_tuic"; option=$((option + 1))
    fi
    if [ "$ENABLE_REALITY" = "true" ]; then
        echo "${option}) 重置 VLESS Reality 端口"; MENU_MAP[$option]="reset_reality"; option=$((option + 1))
    fi
    if [ "$ENABLE_ANYTLS" = "true" ]; then
        echo "${option}) 重置 AnyTLS Reality 端口"; MENU_MAP[$option]="reset_anytls"; option=$((option + 1))
    fi
    echo "${option}) 启动服务";   MENU_MAP[$option]="start";   option=$((option + 1))
    echo "${option}) 停止服务";   MENU_MAP[$option]="stop";    option=$((option + 1))
    echo "${option}) 重启服务";   MENU_MAP[$option]="restart"; option=$((option + 1))
    echo "${option}) 查看状态";   MENU_MAP[$option]="status";  option=$((option + 1))
    echo "${option}) 更新 sing-box"; MENU_MAP[$option]="update"; option=$((option + 1))
    echo "${option}) 生成线路机脚本（出口为本机 SS）"; MENU_MAP[$option]="relay"; option=$((option + 1))
    echo "${option}) 卸载 sing-box"; MENU_MAP[$option]="uninstall"
    echo "0) 退出"
    echo "=========================="
}

if [ "$(id -u)" != "0" ]; then
    err "peizhi 需要 root 权限运行"
    exit 1
fi

while true; do
    show_menu
    opt=""
    read -r -p "请输入选项: " opt
    case "$opt" in
        0) exit 0 ;;
        1) action_view_uri || true ;;
        2) action_view_config ;;
        3) action_edit_config || true ;;
        *)
            action="${MENU_MAP[$opt]:-}"
            case "$action" in
                reset_ss)      read_config && reset_port shadowsocks "SS" "$SS_PORT" || true ;;
                reset_hy2)     read_config && reset_port hysteria2 "HY2" "$HY2_PORT" || true ;;
                reset_tuic)    read_config && reset_port tuic "TUIC" "$TUIC_PORT" || true ;;
                reset_reality) read_config && reset_port vless "VLESS Reality" "$REALITY_PORT" || true ;;
                reset_anytls)  read_config && reset_port anytls "AnyTLS Reality" "$ANYTLS_PORT" || true ;;
                start)   service_start && info "已启动" ;;
                stop)    service_stop && info "已停止" ;;
                restart) service_restart && info "已重启" ;;
                status)  service_status || true ;;
                update)  action_update || true ;;
                relay)   action_generate_relay || true ;;
                uninstall) action_uninstall; exit 0 ;;
                *) warn "无效选项: ${opt}" ;;
            esac
            ;;
    esac
    echo ""
done
PEIZHI_EOF
    chmod +x "$PANEL_PATH"
    ln -sf "$PANEL_PATH" /usr/bin/peizhi
    info "管理面板已安装，输入 peizhi 打开"
}

# ---------------------------------------------------------------- 主流程
main() {
    detect_os
    check_root
    install_deps
    ensure_config_dir
    ask_node_name
    select_protocols
    select_ss_method
    ask_connection_info
    collect_credentials
    install_singbox
    generate_reality_keys
    generate_cert
    create_config
    setup_service
    install_panel
    print_summary
}

main "$@"
