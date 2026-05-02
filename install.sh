#!/usr/bin/env bash
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

export DEBIAN_FRONTEND="${DEBIAN_FRONTEND:-noninteractive}"

INSTALL_DIR="/opt/signalx"
BIN_PATH="$INSTALL_DIR/signalx-server"
CFG_PATH="$INSTALL_DIR/server.json"
CERT_PATH="$INSTALL_DIR/cert.pem"
KEY_PATH="$INSTALL_DIR/key.pem"
SERVICE_FILE="/etc/systemd/system/signalx.service"
SERVICE_NAME="signalx"

PKG_MGR=""
SERVER_NAME=""

info() { echo -e "${GREEN}[+]${RESET} $*"; }
warn() { echo -e "${YELLOW}[!]${RESET} $*"; }
error() { echo -e "${RED}[-]${RESET} $*" >&2; }
header() { echo -e "\n${BOLD}${CYAN}$*${RESET}"; }

confirm() {
    local answer=""
    read -rp "$(echo -e "${YELLOW}$* [y/N]: ${RESET}")" answer
    [[ "${answer,,}" == "y" ]]
}

require_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        error "请用 root 运行此脚本，例如: sudo bash newdeploy.sh"
        exit 1
    fi
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

detect_os() {
    if [[ -f /etc/debian_version ]]; then
        PKG_MGR="apt-get"
    elif [[ -f /etc/redhat-release ]]; then
        PKG_MGR="yum"
    elif [[ -f /etc/arch-release ]]; then
        PKG_MGR="pacman"
    else
        error "暂不支持当前系统"
        exit 1
    fi
}

install_base_deps() {
    header "安装运行依赖"
    case "$PKG_MGR" in
        apt-get)
            apt-get update -qq
            apt-get install -y -qq curl tar openssl ca-certificates
            ;;
        yum)
            yum install -y -q curl tar openssl ca-certificates
            ;;
        pacman)
            pacman -Sy --noconfirm curl tar openssl ca-certificates
            ;;
    esac
    info "运行依赖已就绪"
}

detect_arch() {
    local arch=""
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)
            error "暂不支持当前架构: $arch"
            echo "请准备 signalx-server-linux-amd64.tar.gz 或 signalx-server-linux-arm64.tar.gz 对应架构包" >&2
            exit 1
            ;;
    esac
}

expected_package_name() {
    echo "signalx-server-linux-$(detect_arch).tar.gz"
}

read_package_url() {
    local default_url="${1:-}"
    local expected=""
    local url=""
    local clean_url=""
    expected="$(expected_package_name)"

    if [[ -n "$default_url" ]]; then
        url="$default_url"
    fi

    while [[ -z "$url" ]]; do
        read -rp "$(echo -e "${YELLOW}请输入编译包链接，必须以 $expected 结尾: ${RESET}")" url
        url="${url//[[:space:]]/}"
    done

    clean_url="${url%%\?*}"
    clean_url="${clean_url%%#*}"
    if [[ "$(basename "$clean_url")" != "$expected" ]]; then
        error "包名不匹配，当前机器需要: $expected"
        error "你输入的是: $(basename "$clean_url")"
        exit 1
    fi

    echo "$url"
}

download_and_install_binary() {
    local package_url="${1:-}"
    local expected=""
    local tmp_dir=""
    local archive_path=""
    local binary_path=""
    local backup_path=""

    expected="$(expected_package_name)"
    package_url="$(read_package_url "$package_url")"

    header "下载编译包"
    tmp_dir="$(mktemp -d)"
    archive_path="$tmp_dir/$expected"

    curl -fL --retry 3 --connect-timeout 15 -o "$archive_path" "$package_url"
    tar -tzf "$archive_path" >/dev/null
    tar -xzf "$archive_path" -C "$tmp_dir"

    binary_path="$tmp_dir/${expected%.tar.gz}/signalx-server"
    if [[ ! -f "$binary_path" ]]; then
        binary_path="$(find "$tmp_dir" -type f -name signalx-server | head -n1 || true)"
    fi

    if [[ -z "$binary_path" || ! -f "$binary_path" ]]; then
        rm -rf "$tmp_dir"
        error "压缩包里没有找到 signalx-server"
        exit 1
    fi

    mkdir -p "$INSTALL_DIR"
    if [[ -f "$BIN_PATH" ]]; then
        backup_path="$BIN_PATH.bak.$(date +%Y%m%d%H%M%S)"
        cp "$BIN_PATH" "$backup_path"
        info "旧程序已备份: $backup_path"
    fi

    install -m 755 "$binary_path" "$BIN_PATH.new"
    mv -f "$BIN_PATH.new" "$BIN_PATH"
    rm -rf "$tmp_dir"
    info "程序已安装到 $BIN_PATH"
}

setup_tls() {
    header "配置 TLS 证书"

    if [[ -f "$CERT_PATH" && -f "$KEY_PATH" ]]; then
        info "检测到已有证书，继续使用: $CERT_PATH"
        read -rp "$(echo -e "${YELLOW}服务端域名 SNI [回车保持 signalx.local]: ${RESET}")" SERVER_NAME
        SERVER_NAME="${SERVER_NAME:-signalx.local}"
        return
    fi

    mkdir -p "$INSTALL_DIR"
    echo "请选择证书方式:"
    echo -e "  ${CYAN}1)${RESET} Let's Encrypt 自动申请"
    echo -e "  ${CYAN}2)${RESET} 生成自签名证书"
    echo -e "  ${CYAN}3)${RESET} 使用已有证书文件"
    read -rp "$(echo -e "${YELLOW}请选择 [1-3，默认 2]: ${RESET}")" cert_choice
    cert_choice="${cert_choice:-2}"

    case "$cert_choice" in
        1)
            local domain=""
            read -rp "$(echo -e "${YELLOW}请输入证书域名: ${RESET}")" domain
            [[ -n "$domain" ]] || { error "域名不能为空"; exit 1; }
            case "$PKG_MGR" in
                apt-get) apt-get install -y -qq certbot ;;
                yum) yum install -y -q certbot ;;
                pacman) pacman -Sy --noconfirm certbot ;;
            esac
            systemctl stop "$SERVICE_NAME" 2>/dev/null || true
            certbot certonly --standalone -d "$domain" --non-interactive --agree-tos --register-unsafely-without-email
            cp "/etc/letsencrypt/live/$domain/fullchain.pem" "$CERT_PATH"
            cp "/etc/letsencrypt/live/$domain/privkey.pem" "$KEY_PATH"
            mkdir -p /etc/letsencrypt/renewal-hooks/deploy
            cat > "/etc/letsencrypt/renewal-hooks/deploy/signalx.sh" <<EOF
#!/bin/bash
cp /etc/letsencrypt/live/$domain/fullchain.pem $CERT_PATH
cp /etc/letsencrypt/live/$domain/privkey.pem $KEY_PATH
systemctl restart $SERVICE_NAME
EOF
            chmod +x "/etc/letsencrypt/renewal-hooks/deploy/signalx.sh"
            SERVER_NAME="$domain"
            ;;
        2)
            local domain=""
            read -rp "$(echo -e "${YELLOW}请输入证书域名或 IP [默认 signalx.local]: ${RESET}")" domain
            domain="${domain:-signalx.local}"
            openssl req -x509 -newkey rsa:4096 -keyout "$KEY_PATH" -out "$CERT_PATH" \
                -days 3650 -nodes -subj "/CN=$domain" >/dev/null 2>&1
            SERVER_NAME="$domain"
            warn "已生成自签名证书，客户端需要信任证书或关闭严格校验"
            ;;
        3)
            local user_cert=""
            local user_key=""
            local domain=""
            read -rp "$(echo -e "${YELLOW}证书文件路径 (.pem): ${RESET}")" user_cert
            read -rp "$(echo -e "${YELLOW}私钥文件路径 (.pem): ${RESET}")" user_key
            [[ -f "$user_cert" ]] || { error "证书文件不存在: $user_cert"; exit 1; }
            [[ -f "$user_key" ]] || { error "私钥文件不存在: $user_key"; exit 1; }
            cp "$user_cert" "$CERT_PATH"
            cp "$user_key" "$KEY_PATH"
            read -rp "$(echo -e "${YELLOW}服务端域名 SNI [默认 signalx.local]: ${RESET}")" domain
            SERVER_NAME="${domain:-signalx.local}"
            ;;
        *)
            error "无效选择"
            exit 1
            ;;
    esac

    chmod 600 "$KEY_PATH"
}

detect_public_host() {
    curl -s4 ifconfig.me 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}'
}

generate_config_if_missing() {
    if [[ -f "$CFG_PATH" ]]; then
        info "检测到已有配置，继续使用: $CFG_PATH"
        if [[ ! -f "$CERT_PATH" || ! -f "$KEY_PATH" ]]; then
            warn "配置存在，但证书文件不完整，将重新配置 TLS 证书"
            setup_tls
        fi
        return
    fi

    setup_tls

    header "生成服务端配置"
    local port=""
    local secret=""
    local auto_secret=""
    read -rp "$(echo -e "${YELLOW}监听端口 [默认 443]: ${RESET}")" port
    port="${port:-443}"
    auto_secret="$(openssl rand -hex 32)"
    read -rp "$(echo -e "${YELLOW}认证密钥 [回车自动生成]: ${RESET}")" secret
    secret="${secret:-$auto_secret}"

    cat > "$CFG_PATH" <<EOF
{
  "listen": "0.0.0.0:$port",
  "secret": "$secret",
  "cert_path": "$CERT_PATH",
  "key_path": "$KEY_PATH",
  "decoy_root": null
}
EOF
    chmod 600 "$CFG_PATH"

    echo ""
    echo -e "${BOLD}========================================${RESET}"
    echo -e "${BOLD}客户端连接信息${RESET}"
    echo -e "${BOLD}========================================${RESET}"
    echo -e "  服务端地址: ${GREEN}$(detect_public_host):$port${RESET}"
    echo -e "  服务端域名: ${GREEN}${SERVER_NAME}${RESET}"
    echo -e "  Secret:     ${GREEN}$secret${RESET}"
    echo -e "${BOLD}========================================${RESET}"
}

install_service() {
    header "注册 systemd 服务"
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=SignalX Server
After=network.target

[Service]
Type=simple
User=root
ExecStart=$BIN_PATH $CFG_PATH
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME"
    systemctl restart "$SERVICE_NAME"
    sleep 1

    if systemctl is-active --quiet "$SERVICE_NAME"; then
        info "SignalX 服务已启动，并已设置为开机自启"
    else
        error "服务启动失败，请查看: journalctl -u $SERVICE_NAME -n 50"
        exit 1
    fi
}

do_install() {
    require_root
    detect_os

    if [[ -f "$BIN_PATH" ]]; then
        warn "检测到已安装 SignalX"
        confirm "是否覆盖安装程序？已有配置会保留" || return
    fi

    install_base_deps
    download_and_install_binary "${1:-}"
    generate_config_if_missing
    install_service
    info "安装完成"
}

do_update() {
    require_root
    detect_os
    [[ -f "$CFG_PATH" ]] || { error "未检测到配置文件，请先安装"; exit 1; }

    install_base_deps
    download_and_install_binary "${1:-}"
    install_service
    info "更新完成"
}

do_status() {
    header "SignalX 服务状态"
    systemctl status "$SERVICE_NAME" --no-pager -l 2>/dev/null || warn "服务未安装"

    if [[ -f "$CFG_PATH" ]]; then
        echo ""
        header "当前配置"
        echo -e "  监听地址: ${GREEN}$(grep -o '"listen"[^,]*' "$CFG_PATH" | cut -d'"' -f4)${RESET}"
        echo -e "  Secret:   ${GREEN}$(grep -o '"secret"[^,]*' "$CFG_PATH" | cut -d'"' -f4)${RESET}"
    fi
}

do_logs() {
    header "SignalX 实时日志（Ctrl+C 退出）"
    journalctl -u "$SERVICE_NAME" -f --no-pager
}

do_restart() {
    require_root
    systemctl restart "$SERVICE_NAME"
    sleep 1
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        info "服务已重启"
    else
        error "重启失败，请查看: journalctl -u $SERVICE_NAME -n 50"
    fi
}

do_uninstall() {
    require_root
    confirm "确认卸载 SignalX？这会删除程序、配置和服务" || return

    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    rm -f "$SERVICE_FILE"
    systemctl daemon-reload 2>/dev/null || true
    rm -rf "$INSTALL_DIR"
    rm -f "/etc/letsencrypt/renewal-hooks/deploy/signalx.sh"
    info "SignalX 已卸载"
}

main_menu() {
    while true; do
        clear
        echo -e "${BOLD}${CYAN}"
        echo "========================================"
        echo "      SignalX 二进制包部署管理"
        echo "========================================"
        echo -e "${RESET}"

        if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
            echo -e "状态: ${GREEN}运行中${RESET}"
        elif [[ -f "$BIN_PATH" ]]; then
            echo -e "状态: ${RED}已停止${RESET}"
        else
            echo -e "状态: ${YELLOW}未安装${RESET}"
        fi

        echo ""
        echo -e "当前架构需要包名: ${GREEN}$(expected_package_name)${RESET}"
        echo ""
        echo -e "  ${CYAN}1)${RESET} 安装 / 重装"
        echo -e "  ${CYAN}2)${RESET} 查看状态"
        echo -e "  ${CYAN}3)${RESET} 查看实时日志"
        echo -e "  ${CYAN}4)${RESET} 重启服务"
        echo -e "  ${CYAN}5)${RESET} 更新程序"
        echo -e "  ${CYAN}6)${RESET} 卸载"
        echo -e "  ${CYAN}0)${RESET} 退出"
        echo ""
        read -rp "$(echo -e "${YELLOW}请选择 [0-6]: ${RESET}")" choice

        case "$choice" in
            1) do_install; read -rp "按 Enter 继续..." ;;
            2) do_status; read -rp "按 Enter 继续..." ;;
            3) do_logs ;;
            4) do_restart; read -rp "按 Enter 继续..." ;;
            5) do_update; read -rp "按 Enter 继续..." ;;
            6) do_uninstall; read -rp "按 Enter 继续..." ;;
            0) echo "再见"; exit 0 ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

case "${1:-menu}" in
    install) do_install "${2:-}" ;;
    update) do_update "${2:-}" ;;
    status) do_status ;;
    restart) do_restart ;;
    logs) do_logs ;;
    uninstall) do_uninstall ;;
    menu|*) main_menu ;;
esac
