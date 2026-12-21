#!/usr/bin/env bash

#===============================================================
#          Komari Dashboard Subscription Link Generator
#
# 此脚本为 Komari 面板生成 VLESS 和 VMESS 节点订阅链接
# ---------------------------------------------------------------
# 功能:
#   - 生成 VLESS 节点链接
#   - 生成 VMESS 节点链接 (Base64 编码)
#   - 生成完整的订阅链接并保存到文件
#
# 工作流程：
#   1. 客户端 -> CF_IP:443
#   2. TLS SNI 使用 SUB_SNI，WebSocket Host 使用 SUB_HOST
#   3. Cloudflare 隧道将流量转发到容器内 Caddy
#   4. Caddy 反代到 Komari 面板、订阅文件或 Xray WS 后端
#
# 环境变量说明：
#   - ARGO_DOMAIN: Cloudflare 隧道配置的域名（必需）
#   - UUID: 订阅 UUID（必需）
#   - CF_IP: Cloudflare 等 CDN 的优选 IP 或域名（默认 ip.sb）
#   - SUB_HOST: WebSocket Host，默认 ARGO_DOMAIN
#   - SUB_SNI: TLS SNI/serverName，默认 ARGO_DOMAIN
#===============================================================

info() { echo -e "\033[32m\033[01m$*\033[0m"; }
error() { echo -e "\033[31m\033[01m$*\033[0m"; exit 1; }
hint() { echo -e "\033[33m\033[01m$*\033[0m"; }

fetch_url() {
    local url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --connect-timeout "${HTTP_CONNECT_TIMEOUT:-2}" --max-time "${HTTP_MAX_TIME:-3}" "$url" 2>/dev/null || true
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- -T "${HTTP_MAX_TIME:-3}" "$url" 2>/dev/null || true
    fi
}

get_country_code() {
    local country_code response url
    country_code="UN"
    for url in "http://ipinfo.io/country" "https://ifconfig.co/country" "https://ipapi.co/country"; do
        response=$(fetch_url "$url" | tr -d '\r\n[:space:]' | tr '[:lower:]' '[:upper:]')
        if printf "%s" "$response" | grep -Eq '^[A-Z]{2}$'; then
            country_code="$response"
            break
        fi
    done
    echo "$country_code"
}

valid_uuid() {
    printf "%s" "$1" | grep -Eiq '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
}

valid_endpoint() {
    printf "%s" "$1" | grep -Eq '^([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\]|[0-9A-Fa-f:.]+)$'
}

json_escape() {
    printf "%s" "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

UUID="${UUID:-}"
ARGO_DOMAIN="${ARGO_DOMAIN:-}"
CF_IP="${CF_IP:-ip.sb}"
SUB_HOST="${SUB_HOST:-${ARGO_DOMAIN}}"
SUB_SNI="${SUB_SNI:-${ARGO_DOMAIN}}"
SUB_NAME="${SUB_NAME:-komari}"
OUTPUT_FILE="${OUTPUT_FILE:-/tmp/list.log}"

if [ -z "$UUID" ]; then
    hint "UUID 未设置，跳过生成订阅链接"
    exit 0
fi
if ! valid_uuid "$UUID"; then
    error "UUID 格式不正确，无法生成订阅链接"
fi

if [ -z "$ARGO_DOMAIN" ]; then
    hint "ARGO_DOMAIN 未设置，跳过生成订阅链接"
    exit 0
fi
if ! valid_endpoint "$ARGO_DOMAIN"; then
    error "ARGO_DOMAIN 格式不正确，无法生成订阅链接"
fi

for endpoint_var in CF_IP SUB_HOST SUB_SNI; do
    endpoint_value="${!endpoint_var:-}"
    if [ -z "$endpoint_value" ] || ! valid_endpoint "$endpoint_value"; then
        error "$endpoint_var 格式不正确，无法生成订阅链接"
    fi
done

COUNTRY_CODE=$(get_country_code)
info "检测到国家代码: $COUNTRY_CODE"

# 节点生成参数（可用同名环境变量覆盖）
# FP: uTLS 指纹。不要用 randomized —— Xray/sing-box 会概率性报
#     "tls: CurvePreferences includes unsupported curve"（表现为节点时通时不通）。
FP="${FP:-chrome}"
# VMESS_SECURITY: sing-box 内核不认 auto（握手后被服务端断开），默认用 aes-128-gcm。
VMESS_SECURITY="${VMESS_SECURITY:-aes-128-gcm}"
# 三份订阅的 WebSocket early-data（?ed=）：
#   WS_ED          默认通用版（Xray / sing-box 都能直接连）
#   XRAY_WS_ED     core=xray 版（默认保留 Xray 的 early-data 优化）
#   SINGBOX_WS_ED  core=singbox 版（默认关闭：sing-box 不认 ?ed= 约定，会 404）
WS_ED="${WS_ED:-}"
XRAY_WS_ED="${XRAY_WS_ED:-2048}"
SINGBOX_WS_ED="${SINGBOX_WS_ED:-}"

OUTPUT_DIR="$(dirname "$OUTPUT_FILE")"
OUTPUT_FILE_XRAY="${OUTPUT_FILE_XRAY:-${OUTPUT_DIR}/list-xray.log}"
OUTPUT_FILE_SINGBOX="${OUTPUT_FILE_SINGBOX:-${OUTPUT_DIR}/list-singbox.log}"

NODE_PREFIX="${COUNTRY_CODE}-${SUB_NAME}"
NODE_PREFIX_JSON=$(json_escape "$NODE_PREFIX")

if ! command -v base64 >/dev/null 2>&1; then
    error "base64 命令不可用，无法生成订阅链接"
fi

# 按给定的 ed 值生成一份订阅（base64 后的 vless + vmess 两行）
# 结果写入 GEN_VLESS_URL / GEN_VMESS_URL / GEN_ENCODED_URL
generate_subscription() {
    local ws_ed="$1" vless_path vmess_path vless_path_encoded full_url

    if [ -n "$ws_ed" ]; then
        vless_path="/vls?ed=${ws_ed}"
        vmess_path="/vms?ed=${ws_ed}"
    else
        vless_path="/vls"
        vmess_path="/vms"
    fi
    vless_path_encoded=$(printf '%s' "$vless_path" | sed 's|/|%2F|g; s|?|%3F|g; s|=|%3D|g')

    GEN_VLESS_URL="vless://${UUID}@${CF_IP}:443?encryption=none&security=tls&sni=${SUB_SNI}&fp=${FP}&alpn=http%2F1.1&type=ws&host=${SUB_HOST}&path=${vless_path_encoded}#${NODE_PREFIX}-vl"
    GEN_VMESS_JSON="{ \"v\": \"2\", \"ps\": \"${NODE_PREFIX_JSON}-vm\", \"add\": \"${CF_IP}\", \"port\": \"443\", \"id\": \"${UUID}\", \"aid\": \"0\", \"scy\": \"${VMESS_SECURITY}\", \"net\": \"ws\", \"type\": \"none\", \"host\": \"${SUB_HOST}\", \"path\": \"${vmess_path}\", \"tls\": \"tls\", \"sni\": \"${SUB_SNI}\", \"servername\": \"${SUB_SNI}\", \"alpn\": \"http/1.1\", \"fp\": \"${FP}\", \"allowInsecure\": false }"

    if base64 -w 0 </dev/null >/dev/null 2>&1; then
        GEN_VMESS_URL="vmess://$(printf "%s" "$GEN_VMESS_JSON" | base64 -w 0)"
        full_url="${GEN_VLESS_URL}\n${GEN_VMESS_URL}"
        GEN_ENCODED_URL=$(printf "%b" "$full_url" | base64 -w 0)
    else
        GEN_VMESS_URL="vmess://$(printf "%s" "$GEN_VMESS_JSON" | base64 | tr -d '\n')"
        full_url="${GEN_VLESS_URL}\n${GEN_VMESS_URL}"
        GEN_ENCODED_URL=$(printf "%b" "$full_url" | base64 | tr -d '\n')
    fi
}

write_subscription() {
    mkdir -p "$(dirname "$2")" 2>/dev/null || true
    printf "%s" "$1" > "$2"
}

# 1) 默认通用版
generate_subscription "$WS_ED"
VLESS_URL="$GEN_VLESS_URL"
VMESS_URL="$GEN_VMESS_URL"
write_subscription "$GEN_ENCODED_URL" "$OUTPUT_FILE"

# 2) core=xray 专用版
generate_subscription "$XRAY_WS_ED"
XRAY_VLESS_URL="$GEN_VLESS_URL"
XRAY_VMESS_URL="$GEN_VMESS_URL"
write_subscription "$GEN_ENCODED_URL" "$OUTPUT_FILE_XRAY"

# 3) core=singbox 专用版
generate_subscription "$SINGBOX_WS_ED"
SINGBOX_VLESS_URL="$GEN_VLESS_URL"
SINGBOX_VMESS_URL="$GEN_VMESS_URL"
write_subscription "$GEN_ENCODED_URL" "$OUTPUT_FILE_SINGBOX"

info "订阅链接已生成！"
info "VLESS: $VLESS_URL"
info "VMESS: $VMESS_URL"
hint "完整订阅内容已写入: $OUTPUT_FILE"
hint "core=xray    -> ${OUTPUT_FILE_XRAY} (ws ed=${XRAY_WS_ED:-off})"
hint "core=singbox -> ${OUTPUT_FILE_SINGBOX} (ws ed=${SINGBOX_WS_ED:-off})"
