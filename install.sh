#!/usr/bin/env bash

set -Eeuo pipefail

readonly CLOUDFLARED_BIN="/usr/local/bin/cloudflared"
readonly CLOUDFLARED_DIR="/root/.cloudflared"
readonly CONFIG_FILE="${CLOUDFLARED_DIR}/config.yml"
readonly SERVICE_FILE="/etc/systemd/system/cloudflared.service"

TEMP_FILE=""

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
cyan='\033[0;36m'
plain='\033[0m'

info() { echo -e "${cyan}[信息]${plain} $*"; }
success() { echo -e "${green}[成功]${plain} $*"; }
warn() { echo -e "${yellow}[提示]${plain} $*"; }
fail() { echo -e "${red}[错误]${plain} $*" >&2; exit 1; }

cleanup() {
  if [[ -n "${TEMP_FILE}" && -f "${TEMP_FILE}" ]]; then
    rm -f -- "${TEMP_FILE}"
  fi
}

trap cleanup EXIT
trap 'fail "脚本在第 ${LINENO} 行执行失败。"' ERR

require_environment() {
  [[ "${EUID}" -eq 0 ]] || fail "请使用 root 用户运行此脚本。"
  [[ "$(uname -s)" == "Linux" ]] || fail "此脚本仅支持 Linux 系统。"
  command -v systemctl >/dev/null 2>&1 || fail "当前系统不支持 systemd。"
}

download_file() {
  local url="$1"
  local output="$2"

  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --connect-timeout 15 "${url}" -o "${output}"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "${output}" "${url}"
  else
    fail "系统中未找到 curl 或 wget，请先安装其中一个。"
  fi
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armv7) echo "arm" ;;
    *) fail "暂不支持当前 CPU 架构：$(uname -m)" ;;
  esac
}

install_cloudflared() {
  local arch download_url
  arch="$(detect_arch)"
  download_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${arch}"

  info "正在安装 cloudflared（${arch}）..."
  TEMP_FILE="$(mktemp)"
  download_file "${download_url}" "${TEMP_FILE}"
  install -m 0755 "${TEMP_FILE}" "${CLOUDFLARED_BIN}"
  rm -f -- "${TEMP_FILE}"
  TEMP_FILE=""
  mkdir -p "${CLOUDFLARED_DIR}"
  "${CLOUDFLARED_BIN}" --version
  success "cloudflared 安装完成。"
}

login_cloudflare() {
  local relogin=""
  if [[ -s "${CLOUDFLARED_DIR}/cert.pem" ]]; then
    chmod 600 "${CLOUDFLARED_DIR}/cert.pem"
    read -r -p "检测到已有授权文件，是否重新登录？[y/N]: " relogin
    if [[ ! "${relogin}" =~ ^[Yy]$ ]]; then
      info "继续使用现有授权文件。"
      return
    fi
  fi

  warn "接下来会显示授权网址，请在浏览器中打开并完成 Cloudflare 授权。"
  "${CLOUDFLARED_BIN}" tunnel login
  [[ -s "${CLOUDFLARED_DIR}/cert.pem" ]] || fail "未找到 cert.pem，授权可能没有完成。"
  chmod 600 "${CLOUDFLARED_DIR}/cert.pem"
  success "Cloudflare 授权完成。"
}

prompt_settings() {
  while [[ -z "${TUNNEL_NAME:-}" ]]; do
    read -r -p "请输入隧道名称: " TUNNEL_NAME
  done
  while [[ -z "${TUNNEL_DOMAIN:-}" ]]; do
    read -r -p "请输入隧道域名（例如 login.example.com）: " TUNNEL_DOMAIN
  done
  read -r -p "请输入需要转发的路径 [默认 /newlogin/login.do]: " INGRESS_PATH
  INGRESS_PATH="${INGRESS_PATH:-/newlogin/login.do}"
  [[ "${INGRESS_PATH}" == /* ]] || INGRESS_PATH="/${INGRESS_PATH}"
  read -r -p "请输入本地服务地址 [默认 http://127.0.0.1:8880]: " LOCAL_SERVICE
  LOCAL_SERVICE="${LOCAL_SERVICE:-http://127.0.0.1:8880}"
}

create_tunnel() {
  local create_output
  info "正在创建隧道 ${TUNNEL_NAME}..."
  if ! create_output="$("${CLOUDFLARED_BIN}" tunnel create "${TUNNEL_NAME}" 2>&1)"; then
    echo "${create_output}"
    fail "隧道创建失败。如果该名称已存在，请换一个名称后重新运行脚本。"
  fi
  echo "${create_output}"

  TUNNEL_UUID="$(grep -Eo '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}' <<<"${create_output}" | tail -n 1)"
  [[ -n "${TUNNEL_UUID}" ]] || fail "无法从创建结果中获取隧道 UUID。"
  [[ -f "${CLOUDFLARED_DIR}/${TUNNEL_UUID}.json" ]] || fail "未找到隧道凭据文件。"
  success "隧道创建完成，UUID：${TUNNEL_UUID}"
  info "当前已创建的隧道列表："
  "${CLOUDFLARED_BIN}" tunnel list
}

write_config() {
  local escaped_path
  escaped_path="$(printf '%s' "${INGRESS_PATH}" | sed 's/[][(){}.^$*+?|\\/]/\\&/g')"

  tee "${CONFIG_FILE}" >/dev/null <<EOF
tunnel: ${TUNNEL_UUID}
credentials-file: ${CLOUDFLARED_DIR}/${TUNNEL_UUID}.json

ingress:
  - hostname: ${TUNNEL_DOMAIN}
    path: '^${escaped_path}$'
    service: ${LOCAL_SERVICE}
  - service: http_status:404
EOF

  chmod 600 "${CONFIG_FILE}" "${CLOUDFLARED_DIR}/${TUNNEL_UUID}.json"
  info "正在验证 ingress 配置..."
  "${CLOUDFLARED_BIN}" tunnel --config "${CONFIG_FILE}" ingress validate
  success "配置文件已生成并通过验证。"
}

route_dns() {
  info "正在将 ${TUNNEL_DOMAIN} 指向隧道..."
  "${CLOUDFLARED_BIN}" tunnel route dns "${TUNNEL_NAME}" "${TUNNEL_DOMAIN}"
  success "隧道域名解析已创建。"
}

install_service() {
  tee "${SERVICE_FILE}" >/dev/null <<EOF
[Unit]
Description=Cloudflare Tunnel Service
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=root
ExecStart=${CLOUDFLARED_BIN} tunnel --config ${CONFIG_FILE} run ${TUNNEL_NAME}
Restart=always
RestartSec=5
TimeoutStopSec=30
KillSignal=SIGTERM

[Install]
WantedBy=multi-user.target
EOF

  chown root:root "${SERVICE_FILE}"
  chmod 644 "${SERVICE_FILE}"
  systemctl daemon-reload
  systemctl reset-failed cloudflared >/dev/null 2>&1 || true
  systemctl enable cloudflared
  systemctl restart cloudflared

  if ! systemctl is-active --quiet cloudflared; then
    systemctl status cloudflared --no-pager -l || true
    fail "cloudflared 服务启动失败，请查看上方日志。"
  fi
  systemctl status cloudflared --no-pager -l
  success "cloudflared 服务已启动并设置为开机自启。"
}

show_result() {
  echo
  echo -e "${green}================ 安装完成 ================${plain}"
  echo "隧道名称：${TUNNEL_NAME}"
  echo "隧道 UUID：${TUNNEL_UUID}"
  echo "访问地址：https://${TUNNEL_DOMAIN}${INGRESS_PATH}"
  echo "本地服务：${LOCAL_SERVICE}"
  echo "配置文件：${CONFIG_FILE}"
  echo
  echo "查看状态：systemctl status cloudflared"
  echo "查看日志：journalctl -u cloudflared -f"
  echo -e "${green}==========================================${plain}"
}

main() {
  clear 2>/dev/null || true
  echo "=========================================="
  echo "       Cloudflare Tunnel 一键安装脚本"
  echo "=========================================="
  echo "1. 开始安装"
  echo "2. 退出脚本"
  read -r -p "请选择 [1-2]: " choice

  case "${choice}" in
    1)
      require_environment
      install_cloudflared
      login_cloudflare
      prompt_settings
      create_tunnel
      write_config
      route_dns
      install_service
      show_result
      ;;
    2) info "已退出安装。" ;;
    *) fail "输入无效，请重新运行脚本并选择 1 或 2。" ;;
  esac
}

main "$@"
