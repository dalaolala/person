#!/usr/bin/env bash
# ============================================================
# VLESS + TLS + WebSocket 一键安装/管理脚本 (Nginx + Xray-core + acme.sh)
# 支持：交互式安装 / 查看状态 / 服务管理 / 卸载
# 用法：
#   bash install-vless-tls-ws.sh
#   bash install-vless-tls-ws.sh install [-d 域名] [-e 邮箱] [-p WS路径] [-i 内部端口]
#   bash install-vless-tls-ws.sh status
#   bash install-vless-tls-ws.sh uninstall [-y]
# ============================================================
set -euo pipefail

APP_NAME="VLESS-TLS-WS"
VERSION="1.1.3"

# ---------- 路径常量 ----------
BASE_DIR="/etc/vless-tls-ws"
CONFIG_FILE="${BASE_DIR}/xray.json"
INFO_FILE="${BASE_DIR}/vless-tls-ws.info"
CERT_DIR="${BASE_DIR}/certs"
FULLCHAIN="${CERT_DIR}/fullchain.pem"
PRIVKEY="${CERT_DIR}/key.pem"
WEBROOT="/var/www/vless-tls-ws"
SITE_ROOT="${WEBROOT}/site"
NGINX_CONF="/etc/nginx/conf.d/vless-tls-ws.conf"
NGINX_BIN="$(command -v nginx 2>/dev/null || echo /usr/sbin/nginx)"
SERVICE="xray-vless-ws"
XRAY_BIN="/usr/local/bin/xray"
XRAY_UNIT="/etc/systemd/system/xray-vless-ws.service"
XRAY_LOG_DIR="/var/log/vless-tls-ws"
LOG_FILE="/var/log/vless-tls-ws-install.log"
ACME_HOME="${HOME:-/root}/.acme.sh"
ACME_SH="${ACME_HOME}/acme.sh"
ACME_SERVER="${ACME_SERVER:-letsencrypt}"

# ---------- 默认参数 ----------
DOMAIN=""
EMAIL=""
WS_PATH=""
INTERNAL_PORT="10000"
SITE_TITLE="Nimbus Studio"
CERT_MIN_DAYS="${CERT_MIN_DAYS:-7}"
# 网络监听模式：auto=自动（IPv4，如支持 IPv6 则同时监听），ipv6=纯 IPv6（仅 IPv6 监听，内部回环使用 ::1）
IP_MODE="${IP_MODE:-auto}"

# 可选：自定义下载镜像前缀，例如 XRAY_MIRROR="https://ghfast.top/" bash $0 install
XRAY_MIRROR="${XRAY_MIRROR:-}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
info() { echo -e "${CYAN}[信息]${NC} $*"; }
ok()   { echo -e "${GREEN}[成功]${NC} $*"; }
warn() { echo -e "${YELLOW}[注意]${NC} $*"; }
err()  { echo -e "${RED}[错误]${NC} $*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
  cat <<EOF
${APP_NAME} 管理脚本

用法:
  bash $0                          交互式菜单（推荐）
  bash $0 install [-d 域名] [-e 邮箱] [-p WS路径] [-i 内部端口] [-n 名称] [-6]
  bash $0 status                   查看服务状态、证书与客户端链接
  bash $0 uninstall [-y]           卸载（-y 跳过确认）
  bash $0 -h                       显示帮助

参数:
  -d  服务器域名（需已解析到本机，申请证书必需）
  -e  证书申请邮箱（默认 admin@域名）
  -p  WebSocket 路径，例如 /ws（默认随机生成 /ws-xxxxxxxx）
  -n  客户端链接中显示的节点名称，默认 VLESS-TLS-WS
  -i  Xray 内部监听端口（仅监听本机回环 127.0.0.1 或 ::1，默认 10000，被占用时自动选择空闲端口）
  -6, --ipv6  纯 IPv6 模式：Nginx 仅监听 IPv6，Xray 内部回环使用 ::1（适用于无 IPv4 的主机）
  --auto      自动模式：监听 IPv4，如系统支持 IPv6 则同时监听 IPv6（默认）
  -y  卸载时跳过确认

说明:
  - 自动安装 Nginx + Xray-core，使用 acme.sh 申请 Let's Encrypt 证书
  - 交互式安装时可选择网络模式：自动（IPv4 + IPv6）或纯 IPv6
  - 纯 IPv6 模式下域名必须存在 AAAA 记录，且系统需启用 IPv6 与 ::1 回环地址
  - 若已存在覆盖该域名且剩余有效期不少于 ${CERT_MIN_DAYS} 天的证书，将直接复用，不会重复申请
  - 443 端口由 Nginx 终止 TLS 并伪装为普通网站，WebSocket 路径反向代理到本机 Xray
EOF
}

require_root() {
  [[ "$EUID" -eq 0 ]] || die "请使用 root 运行：sudo bash $0"
}

pause() {
  echo
  read -rp "按回车键返回菜单..." _ || true
}

confirm() {
  local prompt="$1" def="${2:-n}" ans
  if [[ "$def" == "y" ]]; then
    read -rp "$prompt [Y/n]: " ans || true
    ans="${ans:-y}"
  else
    read -rp "$prompt [y/N]: " ans || true
    ans="${ans:-n}"
  fi
  [[ "$ans" =~ ^[Yy]$ ]]
}

# ---------- 状态读取 ----------
has_info()   { [[ -f "$INFO_FILE" ]]; }
get_info()   { grep -E "^${1}=" "$INFO_FILE" 2>/dev/null | head -n1 | cut -d'=' -f2- || true; }
is_active()  { systemctl is-active --quiet "$SERVICE" 2>/dev/null; }
nginx_active() { systemctl is-active --quiet nginx 2>/dev/null; }
xray_exists() { [[ -x "$XRAY_BIN" ]] || command -v xray >/dev/null 2>&1; }
xray_bin() {
  if [[ -x "$XRAY_BIN" ]]; then echo "$XRAY_BIN"; else command -v xray || true; fi
}

ipv6_enabled() {
  [[ -f /proc/net/if_inet6 ]] || return 1
  [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" != "1" ]]
}

ipv6_loopback_available() {
  [[ -f /proc/net/if_inet6 ]] || return 1
  grep -Eq '^0+1[[:space:]]' /proc/net/if_inet6 2>/dev/null
}

# Xray 内部监听/绑定地址（IPv6 模式不加方括号）
current_loopback_host() {
  if [[ "${IP_MODE:-auto}" == "ipv6" ]]; then echo "::1"; else echo "127.0.0.1"; fi
}

# 用于 URL、proxy_pass、curl --resolve 和界面展示的回环地址（IPv6 加方括号）
current_loopback_endpoint() {
  if [[ "${IP_MODE:-auto}" == "ipv6" ]]; then echo "[::1]"; else echo "127.0.0.1"; fi
}

ip_mode_label() {
  if [[ "${IP_MODE:-auto}" == "ipv6" ]]; then
    echo "纯 IPv6（仅监听 IPv6，内部回环 [::1]）"
  else
    echo "自动（IPv4 优先，如支持 IPv6 则同时监听）"
  fi
}

is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
is_ipv6() { [[ "$1" == *:* && "$1" =~ ^[0-9a-fA-F:]+$ ]]; }

valid_domain() {
  local d="${1,,}"
  [[ "$d" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]
}

# 解析域名得到的全部 A/AAAA 地址
resolved_domain_ips() {
  local domain="$1" out=""
  if command -v getent >/dev/null 2>&1; then
    out="$({ getent ahosts "$domain" 2>/dev/null || true; } | awk '{print $1}')"
    if [[ -z "$out" ]]; then
      out="$({ getent hosts "$domain" 2>/dev/null || true; } | awk '{print $1}')"
    fi
  fi
  if [[ -z "$out" ]] && command -v dig >/dev/null 2>&1; then
    out="$({ dig +short A "$domain" 2>/dev/null || true; dig +short AAAA "$domain" 2>/dev/null || true; })"
  fi
  printf '%s\n' "$out" | awk 'NF && ($0 ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ || $0 ~ /:/)' | sort -u
}

# 本机网卡上的全局 IP（排除回环、链路本地与自动私有地址）
local_interface_ips() {
  local ips="" hi=""
  if command -v ip >/dev/null 2>&1; then
    ips="$({ ip -o addr show scope global 2>/dev/null || true; } | awk '{print $4}' | cut -d/ -f1)"
  fi
  if command -v hostname >/dev/null 2>&1; then
    hi="$(hostname -I 2>/dev/null || true)"
    if [[ -n "$hi" ]]; then
      ips="${ips}"$'\n'"$(printf '%s' "$hi" | tr ' ' '\n')"
    fi
  fi
  printf '%s\n' "$ips" | awk 'NF && $0 !~ /^127\./ && $0 != "::1" && $0 !~ /^fe80:/ && $0 !~ /^169\.254\./' | sort -u
}

# 获取本机出站公网 IP（用于云主机 NAT 场景兜底，失败返回空）
outbound_public_ip() {
  local family="$1" ip=""
  command -v curl >/dev/null 2>&1 || return 0
  if [[ "$family" == "ipv6" ]]; then
    ip="$(curl -6 --noproxy '*' -fsS --connect-timeout 2 --max-time 4 https://api64.ipify.org 2>/dev/null || true)"
    if [[ "$ip" == *:* ]]; then printf '%s\n' "$ip"; fi
  elif [[ "$family" == "ipv4" ]]; then
    ip="$(curl -4 --noproxy '*' -fsS --connect-timeout 2 --max-time 4 https://api64.ipify.org 2>/dev/null || true)"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then printf '%s\n' "$ip"; fi
  fi
}

# 检查域名解析结果是否指向本机（family: any / ipv4 / ipv6）
domain_points_to_local() {
  local domain="$1" family="${2:-any}"
  local resolved local_ips ip pub probe_v4=0 probe_v6=0

  resolved="$(resolved_domain_ips "$domain")"
  local_ips="$(local_interface_ips)"

  if [[ "$family" == "ipv6" ]]; then
    resolved="$(printf '%s\n' "$resolved" | awk '/:/')"
    local_ips="$(printf '%s\n' "$local_ips" | awk '/:/')"
  elif [[ "$family" == "ipv4" ]]; then
    resolved="$(printf '%s\n' "$resolved" | awk 'NF && !/:/')"
    local_ips="$(printf '%s\n' "$local_ips" | awk 'NF && !/:/')"
  fi

  if [[ -z "$resolved" ]]; then
    if [[ "$family" == "ipv6" ]]; then
      err "域名 ${domain} 没有可用的 AAAA 解析记录，请先将 AAAA 记录指向本机 IPv6 地址"
    else
      err "域名 ${domain} 当前无法解析到任何 IP 地址，请先配置 DNS 的 A/AAAA 记录指向本机"
    fi
    return 1
  fi

  # 优先与本机网卡地址比对
  while IFS= read -r ip; do
    [[ -n "$ip" ]] || continue
    if grep -Fxq "$ip" <<<"$local_ips"; then
      info "域名 ${domain} 解析到本机地址 ${ip}"
      return 0
    fi
  done <<<"$resolved"

  # 云主机 NAT 场景：比对出站公网 IP
  while IFS= read -r ip; do
    [[ -n "$ip" ]] || continue
    if [[ "$ip" == *:* ]]; then probe_v6=1; else probe_v4=1; fi
  done <<<"$resolved"
  if [[ "$probe_v6" -eq 1 ]]; then
    pub="$(outbound_public_ip ipv6)"
    if [[ -n "$pub" ]] && grep -Fxq "$pub" <<<"$resolved"; then
      info "域名 ${domain} 解析到本机公网 IPv6 ${pub}"
      return 0
    fi
  fi
  if [[ "$probe_v4" -eq 1 ]]; then
    pub="$(outbound_public_ip ipv4)"
    if [[ -n "$pub" ]] && grep -Fxq "$pub" <<<"$resolved"; then
      info "域名 ${domain} 解析到本机公网 IPv4 ${pub}"
      return 0
    fi
  fi

  err "域名 ${domain} 未指向本机："
  err "  域名解析 IP : $(printf '%s\n' "$resolved" | tr '\n' ' ')"
  if [[ -n "$local_ips" ]]; then
    err "  本机接口 IP : $(printf '%s\n' "$local_ips" | tr '\n' ' ')"
  fi
  err "  请修改 DNS 的 A/AAAA 记录指向本机公网 IP 后重试"
  return 1
}

valid_ws_path() {
  [[ "$1" =~ ^/[A-Za-z0-9._~/-]*$ ]] && [[ "$1" != "/" ]] && [[ "$1" != *..* ]]
}

random_ws_path() {
  local r=""
  if command -v openssl >/dev/null 2>&1; then
    r="$(openssl rand -hex 4 2>/dev/null || true)"
  elif [[ -r /dev/urandom ]] && command -v od >/dev/null 2>&1; then
    r="$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' || true)"
  fi
  [[ -n "$r" ]] || r="$(date +%s | tail -c 9)"
  echo "/ws-${r}"
}

# 将 WebSocket 路径转成可放入分享链接的形式
encode_path() {
  local p="$1" out="" c i
  local LC_ALL=C
  for ((i = 0; i < ${#p}; i++)); do
    c="${p:i:1}"
    case "$c" in
      [A-Za-z0-9._~-]) out+="$c" ;;
      *) out+="$(printf '%%%02X' "'$c")" ;;
    esac
  done
  echo "$out"
}

# 将字符串转换为 HTML 转义（用于伪装页面标题）
html_escape() {
  local s="$1"
  s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"
  s="${s//\"/&quot;}"; s="${s//\'/&#39;}"
  echo "$s"
}

# ---------- 端口检查 ----------
port_listening() {
  command -v ss >/dev/null 2>&1 || return 1
  ss -ltn 2>/dev/null | awk 'NR>1 {print $4}' | grep -Eq "[:.]${1}$"
}

pick_internal_port() {
  local p="$1" i
  # 重新配置时沿用原内部端口（该端口由本服务占用，重启后继续使用）
  if has_info && [[ "$(get_info INTERNAL_PORT)" == "$p" ]]; then
    echo "$p"; return 0
  fi
  if ! port_listening "$p"; then echo "$p"; return 0; fi
  for ((i = 0; i < 30; i++)); do
    p=$(( (RANDOM % 20000) + 20000 ))
    if ! port_listening "$p"; then echo "$p"; return 0; fi
  done
  return 1
}

check_web_ports() {
  command -v ss >/dev/null 2>&1 || return 0
  local port line
  for port in 80 443; do
    if [[ "$port" == "443" ]] && systemctl is-active --quiet xray 2>/dev/null; then
      if port_listening 443; then
        die "443 端口正被 xray.service（VLESS-REALITY？）占用，请先停止该服务后再安装"
      fi
    fi
    line="$(ss -ltnp 2>/dev/null | grep -E "[:.]${port}[[:space:]]" || true)"
    [[ -z "$line" ]] && continue
    if grep -vqE '"(nginx|xray)"' <<< "$line"; then
      err "端口 ${port} 已被其他进程占用："
      echo "$line" >&2
      die "请先停止占用 ${port} 端口的程序（或更换方案）后重试"
    fi
  done
}

# ---------- 依赖安装 ----------
install_deps() {
  info "检查并安装基础依赖（curl / openssl / unzip / nginx）..."
  : > "$LOG_FILE"
  {
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y -qq curl ca-certificates openssl unzip nginx
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y -q curl ca-certificates openssl unzip nginx
    elif command -v yum >/dev/null 2>&1; then
      yum install -y -q curl ca-certificates openssl unzip nginx
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache curl ca-certificates openssl unzip nginx
    else
      echo "未识别的包管理器，跳过自动安装依赖"
    fi
  } >>"$LOG_FILE" 2>&1 || true

  command -v curl >/dev/null 2>&1 || die "未找到 curl，请手动安装后重试"
  command -v openssl >/dev/null 2>&1 || die "未找到 openssl，请手动安装后重试"
  if ! command -v nginx >/dev/null 2>&1 && [[ ! -x /usr/sbin/nginx ]]; then
    tail -n 20 "$LOG_FILE" 2>/dev/null || true
    die "Nginx 安装失败，请手动安装 nginx 后重试"
  fi
  NGINX_BIN="$(command -v nginx 2>/dev/null || echo /usr/sbin/nginx)"
  ok "基础依赖就绪: $("$NGINX_BIN" -v 2>&1 | head -n1)"
}

# ---------- Xray-core ----------
arch_asset() {
  case "$(uname -m)" in
    x86_64|amd64)       echo "Xray-linux-64.zip" ;;
    aarch64|arm64)      echo "Xray-linux-arm64-v8a.zip" ;;
    armv7l|armv7)       echo "Xray-linux-arm32-v7a.zip" ;;
    i386|i686)          echo "Xray-linux-32.zip" ;;
    riscv64)            echo "Xray-linux-riscv64.zip" ;;
    *) return 1 ;;
  esac
}

download_xray_zip() {
  local asset="$1" dest="$2"
  local base="https://github.com/XTLS/Xray-core/releases/latest/download/${asset}"
  local sources=()
  [[ -n "$XRAY_MIRROR" ]] && sources+=("${XRAY_MIRROR%/}/${base}")
  sources+=(
    "$base"
    "https://ghfast.top/${base}"
    "https://gh-proxy.com/${base}"
    "https://ghproxy.net/${base}"
  )
  local url
  for url in "${sources[@]}"; do
    info "尝试下载: ${url}"
    rm -f "$dest"
    if curl -fL --connect-timeout 15 --max-time 300 --retry 1 -o "$dest" "$url" >>"$LOG_FILE" 2>&1; then
      if unzip -tq "$dest" >/dev/null 2>&1; then
        ok "下载成功: ${url}"
        return 0
      fi
      warn "压缩包校验失败（可能返回了错误页面），换下一个源"
    else
      warn "该源下载失败，换下一个源"
    fi
  done
  rm -f "$dest"
  return 1
}

install_xray() {
  if xray_exists; then
    ok "检测到 Xray 已安装: $("$(xray_bin)" version 2>/dev/null | head -n1)"
    return 0
  fi
  command -v unzip >/dev/null 2>&1 || die "缺少 unzip，请先手动安装后重试"

  local asset
  asset="$(arch_asset)" || die "不支持的 CPU 架构: $(uname -m)"
  info "下载 Xray-core (${asset})..."

  local tmp zip
  tmp="$(mktemp -d)"
  zip="${tmp}/xray.zip"
  if ! download_xray_zip "$asset" "$zip"; then
    err "Xray-core 下载失败，所有下载源均不可用。"
    echo "--- 下载日志（最后 20 行）---"
    tail -n 20 "$LOG_FILE" 2>/dev/null || true
    echo "---------------------------"
    echo "可指定镜像重试：XRAY_MIRROR=\"https://ghfast.top/\" bash $0 install"
    rm -rf "$tmp"
    return 1
  fi

  if ! unzip -oq "$zip" -d "${tmp}/pkg" >/dev/null 2>&1 || [[ ! -f "${tmp}/pkg/xray" ]]; then
    err "解压失败，压缩包内容异常（缺少 xray 二进制）"
    rm -rf "$tmp"
    return 1
  fi

  install -m 755 "${tmp}/pkg/xray" "$XRAY_BIN"
  rm -rf "$tmp"
  xray_exists || die "未找到 xray 可执行文件"
  ok "Xray 安装完成: $("$(xray_bin)" version 2>/dev/null | head -n1)"
}

ensure_xray_unit() {
  mkdir -p /etc/systemd/system "$XRAY_LOG_DIR"
  local bin; bin="$(xray_bin)"
  cat > "$XRAY_UNIT" <<EOF
[Unit]
Description=Xray Service (VLESS + TLS + WebSocket)
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=${bin} run -config ${CONFIG_FILE}
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$XRAY_UNIT"
  systemctl daemon-reload
  systemctl reset-failed "$SERVICE" >/dev/null 2>&1 || true
}

# ---------- 防火墙 ----------
open_port() {
  local p="$1"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${p}/tcp" >/dev/null 2>&1 || true
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
}

close_port() {
  local p="$1"
  [[ -n "$p" ]] || return 0
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow "${p}/tcp" >/dev/null 2>&1 || true
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --remove-port="${p}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
}

# ---------- 证书工具 ----------
cert_days_left() {
  local end ts
  end="$(openssl x509 -in "$1" -noout -enddate 2>/dev/null | cut -d= -f2-)" || return 1
  ts="$(date -d "$end" +%s 2>/dev/null)" || return 1
  echo $(( (ts - $(date +%s)) / 86400 ))
}

cert_key_match() {
  local cert="$1" key="$2" cpub kpub
  cpub="$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null)" || return 1
  kpub="$(openssl pkey -in "$key" -pubout 2>/dev/null)" || return 1
  [[ -n "$cpub" && "$cpub" == "$kpub" ]]
}

# 校验证书：文件存在、在有效期内（剩余不少于 min_days 天）、覆盖域名、与私钥匹配
cert_is_valid_for() {
  local cert="$1" key="$2" domain="$3" min_days="${4:-0}"
  [[ -s "$cert" && -s "$key" ]] || return 1
  openssl x509 -in "$cert" -noout -checkend $((min_days * 86400)) >/dev/null 2>&1 || return 1
  openssl x509 -in "$cert" -noout -checkhost "$domain" 2>/dev/null | grep -q "does match" || return 1
  cert_key_match "$cert" "$key" || return 1
}

# 查找本机已有的有效证书，输出：证书路径|私钥路径|来源(local/acme/letsencrypt)
find_existing_cert() {
  local domain="$1"
  local -a candidates=(
    "${FULLCHAIN}|${PRIVKEY}|local"
    "${ACME_HOME}/${domain}_ecc/fullchain.cer|${ACME_HOME}/${domain}_ecc/${domain}.key|acme"
    "${ACME_HOME}/${domain}/fullchain.cer|${ACME_HOME}/${domain}/${domain}.key|acme"
    "/etc/letsencrypt/live/${domain}/fullchain.pem|/etc/letsencrypt/live/${domain}/privkey.pem|letsencrypt"
    "/etc/nginx/ssl/${domain}/fullchain.pem|/etc/nginx/ssl/${domain}/privkey.pem|other"
    "/etc/nginx/ssl/${domain}.crt|/etc/nginx/ssl/${domain}.key|other"
  )
  local item c k t
  for item in "${candidates[@]}"; do
    IFS='|' read -r c k t <<< "$item"
    if cert_is_valid_for "$c" "$k" "$domain" "$CERT_MIN_DAYS"; then
      echo "${c}|${k}|${t}"
      return 0
    fi
  done
  return 1
}

copy_cert_pair() {
  local src_cert="$1" src_key="$2"
  mkdir -p "$CERT_DIR"
  chmod 700 "$CERT_DIR"
  if [[ "$(readlink -f "$src_cert")" != "$(readlink -f "$FULLCHAIN")" ]]; then
    cp -f "$src_cert" "${FULLCHAIN}.tmp" && mv -f "${FULLCHAIN}.tmp" "$FULLCHAIN"
  fi
  if [[ "$(readlink -f "$src_key")" != "$(readlink -f "$PRIVKEY")" ]]; then
    cp -f "$src_key" "${PRIVKEY}.tmp" && mv -f "${PRIVKEY}.tmp" "$PRIVKEY"
  fi
  chmod 644 "$FULLCHAIN"
  chmod 600 "$PRIVKEY"
}

acme_cmd() {
  "$ACME_SH" --home "$ACME_HOME" "$@"
}

ensure_acme() {
  local email="${1:-admin@localhost}"
  if [[ -x "$ACME_SH" ]]; then
    ok "检测到 acme.sh: $(acme_cmd --version 2>/dev/null | head -n1 || echo "$ACME_SH")"
    acme_cmd --install-cronjob >>"$LOG_FILE" 2>&1 || true
    return 0
  fi
  mkdir -p "$ACME_HOME"
  info "安装 acme.sh..."
  if curl -fsSL --connect-timeout 15 --max-time 60 https://get.acme.sh 2>/dev/null | sh -s "email=${email}" >>"$LOG_FILE" 2>&1; then
    if [[ -x "$ACME_SH" ]]; then
      ok "acme.sh 安装完成"
      return 0
    fi
  fi
  warn "官方安装器执行失败，尝试直接下载 acme.sh..."
  local url
  for url in \
    "https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh" \
    "https://ghfast.top/https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh" \
    "https://gh-proxy.com/https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh"; do
    rm -f "$ACME_SH"
    if curl -fsSL --connect-timeout 15 --max-time 60 -o "$ACME_SH" "$url" 2>>"$LOG_FILE" \
      && [[ -s "$ACME_SH" ]] && head -n1 "$ACME_SH" | grep -q '^#!'; then
      chmod +x "$ACME_SH"
      acme_cmd --install-cronjob >>"$LOG_FILE" 2>&1 || true
      ok "acme.sh 下载完成: ${url}"
      return 0
    fi
  done
  rm -f "$ACME_SH"
  die "acme.sh 安装失败，请检查网络后重试（日志：${LOG_FILE}）"
}

deploy_acme_cert() {
  local domain="$1" keyflag="$2"
  local -a kf=()
  if [[ -n "$keyflag" ]]; then kf=("$keyflag"); fi
  mkdir -p "$CERT_DIR"
  chmod 700 "$CERT_DIR"
  if ! acme_cmd --install-cert -d "$domain" ${kf[@]+"${kf[@]}"} \
    --fullchain-file "$FULLCHAIN" --key-file "$PRIVKEY" \
    --reloadcmd "systemctl reload nginx >/dev/null 2>&1 || true" >>"$LOG_FILE" 2>&1; then
    err "证书安装失败，日志如下："
    tail -n 30 "$LOG_FILE" 2>/dev/null || true
    return 1
  fi
  chmod 644 "$FULLCHAIN" 2>/dev/null || true
  chmod 600 "$PRIVKEY" 2>/dev/null || true
  return 0
}

# 核心：优先复用有效证书，仅在不存在/即将过期时才向 CA 申请
obtain_cert() {
  local domain="$1" email="$2"

  # 1) 本地已部署的证书仍然有效（剩余 >= CERT_MIN_DAYS 天）→ 直接复用
  if cert_is_valid_for "$FULLCHAIN" "$PRIVKEY" "$domain" "$CERT_MIN_DAYS"; then
    ok "已存在有效证书（剩余 $(cert_days_left "$FULLCHAIN") 天），跳过申请，避免重复申请触发限流"
    return 0
  fi

  # 2) 查找 acme.sh / Let's Encrypt 等其它位置已有的有效证书 → 直接复用
  info "查找本机已存在的有效证书..."
  local found="" src_cert src_key src_type
  found="$(find_existing_cert "$domain" || true)"
  if [[ -n "$found" ]]; then
    IFS='|' read -r src_cert src_key src_type <<< "$found"
    case "$src_type" in
      local)
        ok "复用本地证书（剩余 $(cert_days_left "$FULLCHAIN") 天），无需重新申请"
        return 0
        ;;
      acme)
        local keyflag="--ecc"
        [[ "$src_cert" == *"_ecc/"* ]] || keyflag=""
        info "发现 acme.sh 已有有效证书，直接部署复用（不重新申请）..."
        deploy_acme_cert "$domain" "$keyflag" || die "已有证书部署失败"
        ok "已复用 acme.sh 证书（剩余 $(cert_days_left "$FULLCHAIN") 天）"
        return 0
        ;;
      *)
        copy_cert_pair "$src_cert" "$src_key"
        ok "发现已有有效证书（${src_type}），已复制复用（剩余 $(cert_days_left "$FULLCHAIN") 天），无需重新申请"
        return 0
        ;;
    esac
  fi

  # 3) 没有可用证书，才真正申请；已有 acme.sh 目录但证书过期/临期时走续期
  warn "未找到可复用的有效证书，需要向 CA 申请新证书"
  ensure_acme "$email"

  local keyflag="--ecc"
  if [[ -f "${ACME_HOME}/${domain}_ecc/${domain}.cer" ]]; then
    local renew_out
    info "检测到 acme.sh 历史证书（已过期或临期），尝试续期而非重新签发..."
    if renew_out="$(acme_cmd --renew -d "$domain" --ecc --server "$ACME_SERVER" 2>&1)"; then
      :
    else
      echo "$renew_out" >>"$LOG_FILE" 2>/dev/null || true
      err "证书续期失败，为避免触发 CA 限流不会自动重试。"
      echo "$renew_out" | tail -n 15 >&2
      die "请检查域名解析/80 端口后执行：${ACME_SH} --home ${ACME_HOME} --renew -d ${domain} --ecc --server ${ACME_SERVER} --force"
    fi
  elif [[ -f "${ACME_HOME}/${domain}/${domain}.cer" ]]; then
    keyflag=""
    local renew_out
    info "检测到 acme.sh 历史证书（RSA，已过期或临期），尝试续期而非重新签发..."
    if renew_out="$(acme_cmd --renew -d "$domain" --server "$ACME_SERVER" 2>&1)"; then
      :
    else
      echo "$renew_out" >>"$LOG_FILE" 2>/dev/null || true
      err "证书续期失败，为避免触发 CA 限流不会自动重试。"
      echo "$renew_out" | tail -n 15 >&2
      die "请检查域名解析/80 端口后手动续期"
    fi
  else
    keyflag="--ecc"
    # 清理上次申请失败留下的无证书残留目录，避免干扰重新签发
    if [[ -d "${ACME_HOME}/${domain}_ecc" && ! -f "${ACME_HOME}/${domain}_ecc/${domain}.cer" ]]; then
      warn "发现上次申请失败残留的 acme.sh 目录（无证书文件），清理后重新申请..."
      rm -rf "${ACME_HOME}/${domain}_ecc" 2>/dev/null || true
    fi
    if [[ -d "${ACME_HOME}/${domain}" && ! -f "${ACME_HOME}/${domain}/${domain}.cer" ]]; then
      warn "发现上次申请失败残留的 acme.sh 目录（无证书文件），清理后重新申请..."
      rm -rf "${ACME_HOME}/${domain}" 2>/dev/null || true
    fi
    info "向 ${ACME_SERVER} 申请证书（域名：${domain}，邮箱：${email}）..."
    acme_cmd --register-account -m "$email" --server "$ACME_SERVER" >>"$LOG_FILE" 2>&1 || true
    local issue_out attempt listen80
    local -a issue_args=(--issue --server "$ACME_SERVER" -d "$domain" --webroot "$WEBROOT" --keylength ec-384 -m "$email")
    for attempt in 1 2; do
      if issue_out="$(acme_cmd "${issue_args[@]}" 2>&1)"; then
        break
      fi
      echo "$issue_out" >>"$LOG_FILE" 2>/dev/null || true
      if [[ "$attempt" -eq 1 && "${ACME_RETRY_ON_TIMEOUT:-1}" != "0" && "$issue_out" == *"Timeout during connect"* ]]; then
        warn "HTTP-01 校验连接超时（可能是瞬时网络波动或防火墙拦截），5 秒后自动重试一次..."
        sleep 5
        continue
      fi
      err "证书申请失败（日志：${LOG_FILE}）："
      echo "$issue_out" | tail -n 20 >&2
      echo >&2
      if command -v ss >/dev/null 2>&1; then
        listen80="$(ss -ltnp 2>/dev/null | grep -E '[:.]80[[:space:]]' || true)"
        if [[ -n "$listen80" ]]; then
          echo "当前 80 端口监听：" >&2
          printf '%s\n' "$listen80" >&2
        else
          echo "警告：本机未发现 80 端口监听" >&2
        fi
      fi
      echo "当前域名解析：$(resolved_domain_ips "$domain" | tr '\n' ' ')" >&2
      echo >&2
      echo "排查建议：" >&2
      echo "  1. 确认域名 ${domain} 的 A/AAAA 记录已解析到本机公网 IP" >&2
      echo "  2. 确认云安全组与防火墙已放行 80 端口（纯 IPv6 需单独放行 IPv6 TCP 80/443）" >&2
      echo "  3. 在其它机器测试：curl -6 http://${domain}/ （失败回滚后旧 challenge 链接返回 404 属正常）" >&2
      echo "  4. 检查是否触发了 Let's Encrypt 频率限制（同一域名每周重复签发上限）" >&2
      echo "  5. 若本机网络无法访问 Let's Encrypt，可稍后重试；已有有效证书不会被重复申请" >&2
      die "SSL 证书申请失败，安装中止"
    done
  fi

  if ! deploy_acme_cert "$domain" "$keyflag"; then
    die "证书已签发但部署到 ${CERT_DIR} 失败"
  fi
  if ! cert_is_valid_for "$FULLCHAIN" "$PRIVKEY" "$domain" 1; then
    die "证书部署后校验失败，请检查 ${FULLCHAIN} 与 ${PRIVKEY}"
  fi
  ok "SSL 证书申请并部署成功（到期时间：$(openssl x509 -in "$FULLCHAIN" -noout -enddate 2>/dev/null | cut -d= -f2-)）"
}

# ---------- Nginx ----------
nginx_test() {
  "$NGINX_BIN" -t >>"$LOG_FILE" 2>&1
}

nginx_reload_or_start() {
  systemctl enable nginx >/dev/null 2>&1 || true
  if nginx_active; then
    systemctl reload nginx >>"$LOG_FILE" 2>&1 || return 1
  else
    systemctl start nginx >>"$LOG_FILE" 2>&1 || return 1
  fi
  return 0
}

# 申请证书前使用的 HTTP 引导配置：仅开放 ACME 校验目录，其余 301 跳转 HTTPS
write_bootstrap_nginx_conf() {
  local domain="$1" listen80=""
  if [[ "${IP_MODE:-auto}" == "ipv6" ]]; then
    listen80="    listen [::]:80;"
  else
    listen80="    listen 80;"
    if ipv6_enabled; then
      listen80+=$'\n    listen [::]:80;'
    fi
  fi
  mkdir -p "$WEBROOT/.well-known/acme-challenge"
  chmod 755 "$WEBROOT" "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge"
  cat > "$NGINX_CONF" <<EOF
# 由 ${APP_NAME} 脚本管理，请勿手动修改
server {
${listen80}
    server_name ${domain};

    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT};
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
  if ! nginx_test; then
    err "Nginx 配置校验失败："
    "$NGINX_BIN" -t 2>&1 | tail -n 15 >&2 || true
    return 1
  fi
  nginx_reload_or_start || { err "Nginx 启动/重载失败，请查看日志：${LOG_FILE}"; return 1; }
}

# 申请证书前自检：确认 Nginx 引导配置能通过本机回环提供 HTTP-01 校验文件
verify_http01_bootstrap() {
  local domain="$1" endpoint probe name expect body=""
  probe="$(date +%s)-$$-${RANDOM}"
  name="__vless_probe_${probe}"
  expect="ok-${probe}"
  mkdir -p "${WEBROOT}/.well-known/acme-challenge"
  printf '%s' "$expect" > "${WEBROOT}/.well-known/acme-challenge/${name}"
  chmod 644 "${WEBROOT}/.well-known/acme-challenge/${name}" 2>/dev/null || true
  endpoint="$(current_loopback_endpoint)"
  if ! command -v curl >/dev/null 2>&1; then
    rm -f "${WEBROOT}/.well-known/acme-challenge/${name}" 2>/dev/null || true
    warn "未找到 curl，跳过 HTTP-01 本地预检"
    return 0
  fi
  body="$(curl -fsS --noproxy '*' --max-time 5 --resolve "${domain}:80:${endpoint}" \
    "http://${domain}/.well-known/acme-challenge/${name}" 2>/dev/null || true)"
  rm -f "${WEBROOT}/.well-known/acme-challenge/${name}" 2>/dev/null || true
  if [[ "$body" == "$expect" ]]; then
    ok "HTTP-01 本地预检通过：Nginx 可通过 ${endpoint}:80 提供校验文件"
    return 0
  fi
  err "HTTP-01 本地预检失败：无法通过 Nginx（${endpoint}:80）获取校验文件"
  if command -v ss >/dev/null 2>&1; then
    err "当前 80 端口监听情况："
    ss -ltnp 2>/dev/null | grep -E '[:.]80[[:space:]]' >&2 || err "  （未发现 80 端口监听）"
  fi
  err "请检查 ${NGINX_CONF}、Nginx 错误日志以及 ${WEBROOT} 目录权限"
  return 1
}

# 正式配置：443 终止 TLS，普通请求返回伪装站点，指定 WS 路径反代到本机 Xray
write_full_nginx_conf() {
  local domain="$1" ws_path="$2" internal_port="$3" listen80="" listen443="" upstream_host
  if [[ "${IP_MODE:-auto}" == "ipv6" ]]; then
    listen80="    listen [::]:80;"
    listen443="    listen [::]:443 ssl http2;"
  else
    listen80="    listen 80;"
    listen443="    listen 443 ssl http2;"
    if ipv6_enabled; then
      listen80+=$'\n    listen [::]:80;'
      listen443+=$'\n    listen [::]:443 ssl http2;'
    fi
  fi
  upstream_host="$(current_loopback_endpoint)"
  cat > "$NGINX_CONF" <<EOF
# 由 ${APP_NAME} 脚本管理，请勿手动修改
server {
${listen80}
    server_name ${domain};

    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT};
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
${listen443}
    server_name ${domain};

    ssl_certificate     ${FULLCHAIN};
    ssl_certificate_key ${PRIVKEY};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options "nosniff" always;

    root ${SITE_ROOT};
    index index.html;

    # WebSocket 反向代理（VLESS + WS）
    location = ${ws_path} {
        proxy_pass http://${upstream_host}:${internal_port};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
}

# 默认伪装页面（纯静态、无外部资源依赖）
write_camo_page() {
  mkdir -p "$SITE_ROOT"
  cat > "${SITE_ROOT}/index.html" <<'EOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Nimbus Studio — Notes, Ideas &amp; Craft</title>
  <meta name="description" content="Nimbus Studio is a small independent publication about software craft, writing, and calm productivity.">
  <style>
    :root {
      --bg: #f7f6f2;
      --ink: #1c1b18;
      --muted: #6b675e;
      --line: #e3dfd5;
      --card: #ffffff;
      --accent: #2f5d50;
      --accent-soft: #e6efeb;
      --radius: 16px;
    }
    * { box-sizing: border-box; }
    html { scroll-behavior: smooth; }
    body {
      margin: 0;
      font-family: ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, "PingFang SC", "Microsoft YaHei", sans-serif;
      background: var(--bg);
      color: var(--ink);
      line-height: 1.65;
      -webkit-font-smoothing: antialiased;
    }
    .wrap { width: min(1080px, 92%); margin: 0 auto; }
    header {
      position: sticky; top: 0; z-index: 10;
      background: rgba(247, 246, 242, 0.88);
      backdrop-filter: blur(10px);
      border-bottom: 1px solid var(--line);
    }
    .nav { display: flex; align-items: center; justify-content: space-between; height: 68px; }
    .brand { display: flex; align-items: center; gap: 10px; font-weight: 700; letter-spacing: -0.02em; font-size: 1.1rem; text-decoration: none; color: var(--ink); }
    .brand-mark {
      width: 30px; height: 30px; border-radius: 9px;
      background: var(--accent); color: #fff;
      display: grid; place-items: center;
      font-size: 0.95rem; font-weight: 800;
    }
    nav a { color: var(--muted); text-decoration: none; margin-left: 26px; font-size: 0.95rem; }
    nav a:hover { color: var(--ink); }
    .hero { padding: 84px 0 56px; display: grid; grid-template-columns: 1.25fr 0.75fr; gap: 48px; align-items: center; }
    .eyebrow {
      display: inline-flex; align-items: center; gap: 8px;
      font-size: 0.78rem; font-weight: 600; letter-spacing: 0.08em; text-transform: uppercase;
      color: var(--accent); background: var(--accent-soft);
      padding: 6px 12px; border-radius: 999px; margin-bottom: 22px;
    }
    h1 { font-size: clamp(2.2rem, 4.6vw, 3.5rem); line-height: 1.12; letter-spacing: -0.035em; margin: 0 0 20px; }
    .lead { font-size: 1.12rem; color: var(--muted); max-width: 54ch; margin: 0 0 30px; }
    .actions { display: flex; flex-wrap: wrap; gap: 12px; }
    .btn {
      display: inline-block; padding: 12px 22px; border-radius: 10px;
      font-weight: 600; font-size: 0.95rem; text-decoration: none;
      border: 1px solid transparent; transition: transform 0.15s ease, background 0.15s ease;
    }
    .btn:hover { transform: translateY(-1px); }
    .btn-primary { background: var(--accent); color: #fff; }
    .btn-ghost { border-color: var(--line); color: var(--ink); background: var(--card); }
    .hero-card {
      background: var(--card); border: 1px solid var(--line); border-radius: var(--radius);
      padding: 28px; box-shadow: 0 18px 50px -30px rgba(28, 27, 24, 0.35);
    }
    .hero-card h3 { margin: 0 0 14px; font-size: 1rem; }
    .hero-card ul { list-style: none; padding: 0; margin: 0; }
    .hero-card li { display: flex; gap: 10px; padding: 9px 0; border-top: 1px solid var(--line); color: var(--muted); font-size: 0.93rem; }
    .hero-card li:first-child { border-top: 0; }
    .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--accent); flex: none; margin-top: 8px; }
    section { padding: 40px 0; }
    .section-head { display: flex; align-items: baseline; justify-content: space-between; gap: 20px; margin-bottom: 24px; }
    h2 { font-size: 1.65rem; letter-spacing: -0.025em; margin: 0; }
    .section-head span { color: var(--muted); font-size: 0.92rem; }
    .grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 20px; }
    .card {
      background: var(--card); border: 1px solid var(--line); border-radius: var(--radius);
      padding: 26px; transition: box-shadow 0.2s ease, transform 0.2s ease;
    }
    .card:hover { transform: translateY(-2px); box-shadow: 0 16px 40px -28px rgba(28, 27, 24, 0.4); }
    .card .tag { font-size: 0.78rem; font-weight: 600; color: var(--accent); letter-spacing: 0.04em; text-transform: uppercase; }
    .card h3 { margin: 12px 0 8px; font-size: 1.12rem; letter-spacing: -0.01em; }
    .card p { margin: 0; color: var(--muted); font-size: 0.94rem; }
    .quote {
      margin-top: 8px; background: var(--accent); color: #f4f7f5;
      border-radius: var(--radius); padding: 38px 40px;
      display: flex; justify-content: space-between; gap: 32px; align-items: center;
    }
    .quote p { margin: 0; font-size: 1.25rem; line-height: 1.5; letter-spacing: -0.015em; max-width: 48ch; }
    .quote small { display: block; margin-top: 14px; opacity: 0.75; font-size: 0.88rem; }
    .quote a { flex: none; color: var(--accent); background: #fff; }
    footer { border-top: 1px solid var(--line); padding: 30px 0 44px; color: var(--muted); font-size: 0.88rem; }
    .foot { display: flex; justify-content: space-between; flex-wrap: wrap; gap: 12px; }
    footer a { color: var(--muted); text-decoration: none; margin-left: 18px; }
    footer a:hover { color: var(--ink); }
    @media (max-width: 860px) {
      .hero { grid-template-columns: 1fr; padding: 56px 0 32px; gap: 28px; }
      .grid { grid-template-columns: 1fr; }
      .quote { flex-direction: column; align-items: flex-start; padding: 28px; }
      nav a { margin-left: 16px; }
    }
    @media (max-width: 560px) {
      nav { display: none; }
      h1 { font-size: 2.1rem; }
    }
  </style>
</head>
<body>
  <header>
    <div class="wrap nav">
      <a class="brand" href="/"><span class="brand-mark">N</span>Nimbus Studio</a>
      <nav>
        <a href="#notes">Notes</a>
        <a href="#topics">Topics</a>
        <a href="#about">About</a>
      </nav>
    </div>
  </header>

  <main class="wrap">
    <section class="hero">
      <div>
        <div class="eyebrow">Independent publication</div>
        <h1>Thoughtful notes on software, writing, and quiet work.</h1>
        <p class="lead">Nimbus Studio is a small digital garden where we collect practical ideas, field notes, and essays for people who like to build things carefully.</p>
        <div class="actions">
          <a class="btn btn-primary" href="#notes">Read the latest</a>
          <a class="btn btn-ghost" href="#about">About the studio</a>
        </div>
      </div>
      <aside class="hero-card">
        <h3>Currently exploring</h3>
        <ul>
          <li><span class="dot"></span><span>Designing calm, dependable tools</span></li>
          <li><span class="dot"></span><span>Notes on distributed systems</span></li>
          <li><span class="dot"></span><span>Writing as a way to think</span></li>
          <li><span class="dot"></span><span>Slow productivity and deep focus</span></li>
        </ul>
      </aside>
    </section>

    <section id="notes">
      <div class="section-head">
        <h2>Latest notes</h2>
        <span>Updated weekly</span>
      </div>
      <div class="grid">
        <article class="card" id="topics">
          <span class="tag">Engineering</span>
          <h3>Small systems that stay readable</h3>
          <p>Why boring architecture, clear boundaries, and short feedback loops beat clever abstractions over time.</p>
        </article>
        <article class="card">
          <span class="tag">Field notes</span>
          <h3>A quiet checklist for shipping</h3>
          <p>Five small habits we use before every release: write it down, test the edges, and keep rollbacks simple.</p>
        </article>
        <article class="card">
          <span class="tag">Writing</span>
          <h3>The weekly review, revisited</h3>
          <p>A lightweight ritual for sorting ideas, archiving what no longer matters, and choosing the next small step.</p>
        </article>
      </div>
    </section>

    <section id="about">
      <div class="quote">
        <p>“Make it work, make it clear, make it pleasant — in that order.”
          <small>— The Nimbus Studio notebook</small>
        </p>
        <a class="btn" href="/">Back to home</a>
      </div>
    </section>
  </main>

  <footer>
    <div class="wrap foot">
      <span>© Nimbus Studio. Built with care.</span>
      <span>
        <a href="#notes">Notes</a>
        <a href="#topics">Topics</a>
        <a href="#about">About</a>
      </span>
    </div>
  </footer>
</body>
</html>
EOF
  chmod 644 "${SITE_ROOT}/index.html"
}

# ---------- 安装 / 重新配置 ----------
NGINX_BACKUP=""

restore_nginx_conf() {
  if [[ -n "$NGINX_BACKUP" && -f "$NGINX_BACKUP" ]]; then
    cp -f "$NGINX_BACKUP" "$NGINX_CONF" 2>/dev/null || true
  else
    rm -f "$NGINX_CONF" 2>/dev/null || true
  fi
  if "$NGINX_BIN" -t >/dev/null 2>&1; then
    nginx_reload_or_start || true
  fi
}

write_xray_config() {
  local uuid="$1" ws_path="$2" internal_port="$3" domain="$4"
  local listen_host; listen_host="$(current_loopback_host)"
  mkdir -p "$BASE_DIR" "$XRAY_LOG_DIR"
  cat > "$CONFIG_FILE" <<EOF
{
  "log": {
    "loglevel": "warning",
    "access": "none",
    "error": "${XRAY_LOG_DIR}/error.log"
  },
  "inbounds": [
    {
      "listen": "${listen_host}",
      "port": ${internal_port},
      "protocol": "vless",
      "settings": {
        "clients": [
          { "id": "${uuid}", "email": "user@${domain}" }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "path": "${ws_path}",
          "host": "${domain}"
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [ "http", "tls", "quic" ]
      }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ]
}
EOF
  chmod 600 "$CONFIG_FILE"
}

do_install() {
  local domain="${1:-}" email="${2:-}" ws_path="${3:-}" internal_port="${4:-10000}"
  local ip_mode="${5:-${IP_MODE:-auto}}" name="${6:-}"
  [[ -n "$name" ]] || name="VLESS-TLS-WS"

  domain="${domain,,}"
  domain="${domain#http://}"; domain="${domain#https://}"; domain="${domain%%/*}"
  valid_domain "$domain" || die "域名格式无效: ${domain:-<空>}（示例：vpn.example.com）"
  [[ -n "$ws_path" ]] || ws_path="$(random_ws_path)"
  valid_ws_path "$ws_path" || die "WebSocket 路径无效: ${ws_path}（需以 / 开头，仅含字母、数字、. _ ~ / -）"
  [[ "$internal_port" =~ ^[0-9]+$ ]] && (( internal_port >= 1024 && internal_port <= 65535 )) \
    || die "内部端口无效: ${internal_port}（需为 1024-65535）"
  [[ "$internal_port" != "80" && "$internal_port" != "443" ]] || die "内部端口不能为 80 或 443"
  email="${email:-admin@${domain}}"
  [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "邮箱格式无效: ${email}"

  case "$ip_mode" in
    auto) ;;
    ipv6|6|pure-ipv6) ip_mode="ipv6" ;;
    *) die "网络模式无效: ${ip_mode}（支持 auto / ipv6）" ;;
  esac
  if [[ "$ip_mode" == "ipv6" ]]; then
    ipv6_enabled || die "纯 IPv6 模式需要系统启用 IPv6（/proc/net/if_inet6 不存在或 IPv6 已禁用）"
    ipv6_loopback_available || die "未检测到 IPv6 回环地址 ::1，无法使用纯 IPv6 模式"
  fi
  IP_MODE="$ip_mode"

  # 安装前严格检查域名是否解析到本机 IP
  local dns_family="any"
  if [[ "$ip_mode" == "ipv6" ]]; then dns_family="ipv6"; fi
  if ! domain_points_to_local "$domain" "$dns_family"; then
    die "域名 ${domain} 解析未指向本机 IP，已中止安装"
  fi

  info "开始安装 ${APP_NAME} v${VERSION}"
  info "域名: ${domain} | WS 路径: ${ws_path} | 内部端口: ${internal_port} | 邮箱: ${email}"
  info "网络监听模式: $(ip_mode_label)"

  install_deps
  install_xray

  check_web_ports

  # 防火墙必须在申请证书前放行：Let's Encrypt 的 HTTP-01 校验需要访问 80 端口
  open_port 80
  open_port 443
  if command -v iptables >/dev/null 2>&1 && iptables -L INPUT -n 2>/dev/null | grep -q "DROP"; then
    warn "检测到 iptables DROP 策略，请确保已放行 80/443 端口，否则证书申请可能失败"
  fi
  if command -v ip6tables >/dev/null 2>&1 && ip6tables -L INPUT -n 2>/dev/null | grep -q "DROP"; then
    warn "检测到 ip6tables DROP 策略，请确保已放行 IPv6 的 80/443 端口，否则纯 IPv6 证书申请会失败"
  fi
  if [[ "$IP_MODE" == "ipv6" ]] && command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    if ufw status verbose 2>/dev/null | grep -Eiq '^IPv6:[[:space:]]*no'; then
      warn "检测到 UFW 未启用 IPv6 支持（IPv6: no），纯 IPv6 模式下可能无法放行 [::]:80/443，请检查 /etc/default/ufw"
    fi
  fi

  local picked
  picked="$(pick_internal_port "$internal_port" || true)"
  [[ -n "$picked" ]] || die "无法找到空闲的内部端口"
  if [[ "$picked" != "$internal_port" ]]; then
    warn "内部端口 ${internal_port} 已被占用，改用空闲端口 ${picked}"
    internal_port="$picked"
  fi

  mkdir -p "$BASE_DIR/backups"
  local ts; ts="$(date +%Y%m%d%H%M%S)"

  # 备份旧配置（备份放在 conf.d 之外，避免被 Nginx 加载）
  if [[ -f "$CONFIG_FILE" ]]; then
    cp -f "$CONFIG_FILE" "${BASE_DIR}/backups/xray.json.${ts}"
    warn "原 Xray 配置已备份到 ${BASE_DIR}/backups/xray.json.${ts}"
  fi
  NGINX_BACKUP=""
  if [[ -f "$NGINX_CONF" ]]; then
    NGINX_BACKUP="${BASE_DIR}/backups/nginx.${ts}.conf.bak"
    cp -f "$NGINX_CONF" "$NGINX_BACKUP"
  fi

  # 复用已有 UUID（重新配置只改路径/端口时，旧客户端只需更新对应参数）
  local uuid; uuid="$(get_info UUID 2>/dev/null || true)"
  if [[ -z "$uuid" ]]; then
    uuid="$("$(xray_bin)" uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid)"
  fi

  write_xray_config "$uuid" "$ws_path" "$internal_port" "$domain"
  if ! "$(xray_bin)" run -test -config "$CONFIG_FILE" >>"$LOG_FILE" 2>&1; then
    err "Xray 配置校验失败："
    "$(xray_bin)" run -test -config "$CONFIG_FILE" 2>&1 | tail -n 15 >&2 || true
    restore_nginx_conf
    die "请检查 ${CONFIG_FILE}"
  fi
  ok "Xray 配置已写入并通过校验: ${CONFIG_FILE}"

  # 伪装页面
  write_camo_page
  ok "默认伪装页面已生成: ${SITE_ROOT}/index.html"

  # Nginx HTTP 引导 → 本地预检 → 申请/复用证书 → 写入正式 HTTPS 配置
  if ! write_bootstrap_nginx_conf "$domain"; then
    restore_nginx_conf
    die "Nginx 引导配置失败，安装中止"
  fi
  if ! verify_http01_bootstrap "$domain"; then
    restore_nginx_conf
    die "Nginx HTTP-01 引导自检失败，安装中止"
  fi

  if ! ( obtain_cert "$domain" "$email" ); then
    restore_nginx_conf
    die "SSL 证书获取失败，已回滚 Nginx 配置，安装中止"
  fi

  write_full_nginx_conf "$domain" "$ws_path" "$internal_port"
  if ! nginx_test; then
    err "Nginx 正式配置校验失败："
    "$NGINX_BIN" -t 2>&1 | tail -n 15 >&2 || true
    restore_nginx_conf
    die "Nginx 配置异常，安装中止"
  fi
  if ! nginx_reload_or_start; then
    restore_nginx_conf
    die "Nginx 重载失败，请查看日志：${LOG_FILE}"
  fi
  ok "Nginx 已加载 HTTPS 配置并反代 WebSocket 路径 ${ws_path}"

  # 启动 Xray 内部服务
  ensure_xray_unit
  systemctl enable "$SERVICE" >/dev/null 2>&1 || true
  if ! systemctl restart "$SERVICE"; then
    journalctl -u "$SERVICE" -n 20 --no-pager >&2 || true
    restore_nginx_conf
    die "Xray 服务启动失败，已回滚 Nginx 配置"
  fi
  sleep 1
  if ! is_active; then
    journalctl -u "$SERVICE" -n 20 --no-pager >&2 || true
    restore_nginx_conf
    die "Xray 服务未能保持运行，已回滚 Nginx 配置"
  fi
  ok "Xray 服务已启动并设为开机自启（仅监听 $(current_loopback_endpoint):${internal_port}）"

  # 写入安装信息
  cat > "$INFO_FILE" <<EOF
DOMAIN=${domain}
EMAIL=${email}
WS_PATH=${ws_path}
INTERNAL_PORT=${internal_port}
IP_MODE=${IP_MODE}
UUID=${uuid}
NAME=${name}
INSTALLED_AT=$(date '+%Y-%m-%d %H:%M:%S')
EOF
  chmod 600 "$INFO_FILE"

  # 本机自检伪装页面
  local code="" resolve_addr
  resolve_addr="$(current_loopback_endpoint)"
  if command -v curl >/dev/null 2>&1; then
    code="$(curl -sk --max-time 8 --resolve "${domain}:443:${resolve_addr}" -o /dev/null -w '%{http_code}' "https://${domain}/" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      ok "HTTPS 伪装页面自检通过（HTTP ${code}）"
    else
      warn "HTTPS 本机自检返回 HTTP ${code:-无响应}，请检查云安全组与 Nginx 日志"
    fi
  fi

  echo
  print_info
}

# ---------- 信息输出 ----------
build_link() {
  local uuid="$1" domain="$2" ws_path="$3" name="${4:-VLESS-TLS-WS}"
  echo "vless://${uuid}@${domain}:443?encryption=none&security=tls&sni=${domain}&fp=chrome&alpn=http%2F1.1&type=ws&host=${domain}&path=$(encode_path "$ws_path")#$(encode_path "$name")"
}

print_info() {
  if ! has_info; then
    warn "未找到安装信息文件 ${INFO_FILE}，请先执行安装"
    return 1
  fi

  local domain email ws_path internal_port uuid at name link ip_mode ip_label endpoint
  domain="$(get_info DOMAIN)"; email="$(get_info EMAIL)"
  ws_path="$(get_info WS_PATH)"; internal_port="$(get_info INTERNAL_PORT)"
  uuid="$(get_info UUID)"; at="$(get_info INSTALLED_AT)"
  name="$(get_info NAME 2>/dev/null || true)"; [[ -n "$name" ]] || name="VLESS-TLS-WS"
  ip_mode="$(get_info IP_MODE 2>/dev/null || true)"; ip_mode="${ip_mode:-auto}"
  if [[ "$ip_mode" == "ipv6" ]]; then
    ip_label="纯 IPv6（仅监听 IPv6，内部回环 [::1]）"
    endpoint="[::1]"
  else
    ip_label="自动（IPv4 优先，如支持 IPv6 则同时监听）"
    endpoint="127.0.0.1"
  fi

  local xray_text nginx_text cert_text="未找到证书"
  if is_active; then xray_text="${GREEN}运行中${NC}"; else xray_text="${RED}未运行${NC}"; fi
  if nginx_active; then nginx_text="${GREEN}运行中${NC}"; else nginx_text="${RED}未运行${NC}"; fi
  if [[ -s "$FULLCHAIN" ]]; then
    local left; left="$(cert_days_left "$FULLCHAIN" || echo '?')"
    cert_text="$(openssl x509 -in "$FULLCHAIN" -noout -enddate 2>/dev/null | cut -d= -f2-)（剩余 ${left} 天）"
    if cert_is_valid_for "$FULLCHAIN" "$PRIVKEY" "$domain" 0; then
      cert_text="${GREEN}有效${NC} | ${cert_text}"
    else
      cert_text="${RED}无效或与域名不匹配${NC} | ${cert_text}"
    fi
  fi
  link="$(build_link "$uuid" "$domain" "$ws_path" "$name")"

  echo -e "${GREEN}==================== ${APP_NAME} 信息 ====================${NC}"
  echo -e "Xray 状态    : ${xray_text}（服务名 ${SERVICE}）"
  echo -e "Nginx 状态   : ${nginx_text}"
  echo -e "域名         : ${domain}"
  echo -e "节点名称     : ${name}"
  echo -e "安装时间     : ${at}"
  echo -e "证书状态     : ${cert_text}"
  echo -e "网络模式     : ${ip_label}"
  echo -e "WS 路径      : ${ws_path}"
  echo -e "内部端口     : ${endpoint}:${internal_port}"
  echo -e "UUID         : ${uuid}"
  echo -e "Email        : ${email}"
  echo
  echo -e "${GREEN}客户端分享链接 (vless://):${NC}"
  echo "$link"
  echo
  echo -e "${CYAN}手动配置参数：地址=${domain} 端口=443 UUID=${uuid} 加密=none 传输=ws TLS=tls SNI=${domain} Host=${domain} Path=${ws_path} ALPN=http/1.1 指纹=chrome${NC}"
  echo -e "${GREEN}================================================================${NC}"
}

# ---------- 卸载 ----------
has_other_nginx_sites() {
  local f
  for f in /etc/nginx/conf.d/*.conf /etc/nginx/sites-enabled/*; do
    [[ -e "$f" ]] || continue
    [[ "$f" == "$NGINX_CONF" ]] && continue
    # 忽略发行版自带的默认站点（sites-enabled/default -> sites-available/default）
    if [[ "$f" == "/etc/nginx/sites-enabled/default" && -L "$f" ]] \
      && [[ "$(readlink -f "$f" 2>/dev/null || true)" == "/etc/nginx/sites-available/default" ]]; then
      continue
    fi
    return 0
  done
  return 1
}

has_other_xray_service() {
  local f
  for f in /etc/systemd/system/xray*.service /lib/systemd/system/xray*.service /usr/lib/systemd/system/xray*.service; do
    [[ -e "$f" ]] || continue
    [[ "$f" == "$XRAY_UNIT" ]] && continue
    return 0
  done
  return 1
}

do_uninstall() {
  local skip_confirm="${1:-n}"

  if ! has_info && [[ ! -f "$NGINX_CONF" ]] && [[ ! -f "$XRAY_UNIT" ]] && [[ ! -f "$CONFIG_FILE" ]] && [[ ! -d "$WEBROOT" ]]; then
    warn "未检测到 ${APP_NAME} 安装，无需卸载"
    return 0
  fi

  local domain keep_nginx=0 keep_xray=0 other_xray_bin=""
  domain="$(get_info DOMAIN 2>/dev/null || true)"
  if has_other_nginx_sites; then keep_nginx=1; fi
  if has_other_xray_service; then keep_xray=1; other_xray_bin="$(xray_bin || true)"; fi

  echo
  warn "即将卸载 ${APP_NAME}，以下内容将被删除："
  echo "  - systemd 服务 ${SERVICE}（停止并禁用）"
  echo "  - Xray 配置 ${CONFIG_FILE}、安装信息与旧配置备份"
  echo "  - Nginx 站点配置 ${NGINX_CONF}"
  echo "  - 伪装页面与 ACME 校验目录 ${WEBROOT}"
  echo "  - 日志 ${XRAY_LOG_DIR} 与 ${LOG_FILE}"
  if [[ "$keep_nginx" -eq 0 ]]; then
    echo "  - 防火墙放行规则 80/tcp、443/tcp"
  fi
  if [[ "$keep_xray" -eq 1 ]]; then
    echo "  - 保留 ${other_xray_bin}（仍被其他 Xray 服务使用）"
  else
    echo "  - Xray 可执行文件 ${XRAY_BIN}"
  fi
  echo "  - 保留已安装的 Nginx 软件包与 acme.sh 程序（如无其他站点将停止 Nginx）"
  echo -e "  - ${GREEN}保留证书 ${CERT_DIR} 及 acme.sh 中该域名的证书与续期记录（重新安装时直接复用，不会重复申请）${NC}"
  if [[ "$skip_confirm" != "y" ]]; then
    confirm "确认卸载？服务配置将被删除，证书会保留" n || { info "已取消卸载"; return 0; }
  fi

  info "停止并禁用 ${SERVICE}..."
  systemctl stop "$SERVICE" >/dev/null 2>&1 || true
  systemctl disable "$SERVICE" >/dev/null 2>&1 || true
  rm -f "$XRAY_UNIT" 2>/dev/null || true

  info "移除 Nginx 站点配置..."
  rm -f "$NGINX_CONF" 2>/dev/null || true
  if [[ "$keep_nginx" -eq 0 ]]; then
    systemctl stop nginx >/dev/null 2>&1 || true
    systemctl disable nginx >/dev/null 2>&1 || true
    close_port 80
    close_port 443
  elif nginx_active && "$NGINX_BIN" -t >/dev/null 2>&1; then
    systemctl reload nginx >/dev/null 2>&1 || true
    info "检测到其他 Nginx 站点，已重载 Nginx 并保留 80/443 规则"
  fi

  info "清理配置、伪装页面与日志（证书将保留）..."
  rm -f "$CONFIG_FILE" "$INFO_FILE" "$LOG_FILE" 2>/dev/null || true
  rm -rf "${BASE_DIR}/backups" "$WEBROOT" "$XRAY_LOG_DIR" 2>/dev/null || true
  rmdir "$BASE_DIR" 2>/dev/null || true

  # 保留证书：不删除 ${CERT_DIR}，也不清理 acme.sh 中该域名的证书与续期记录，
  # 这样卸载后重新安装会直接复用有效证书，避免再次向 CA 申请触发限流。
  if [[ -d "$CERT_DIR" ]]; then
    info "已保留本机证书: ${CERT_DIR}（重新安装时将自动复用）"
  fi
  if [[ -n "$domain" && -d "${ACME_HOME}/${domain}_ecc" ]]; then
    info "已保留 acme.sh 中域名 ${domain} 的证书与续期记录"
  elif [[ -n "$domain" && -d "${ACME_HOME}/${domain}" ]]; then
    info "已保留 acme.sh 中域名 ${domain} 的证书与续期记录"
  fi

  if [[ "$keep_xray" -eq 0 ]]; then
    rm -f "$XRAY_BIN" /usr/bin/xray 2>/dev/null || true
    rm -rf /usr/local/share/xray 2>/dev/null || true
  fi
  systemctl daemon-reload 2>/dev/null || true

  echo
  if [[ -f "$NGINX_CONF" || -f "$XRAY_UNIT" || -f "$CONFIG_FILE" || -f "$INFO_FILE" ]]; then
    err "卸载未完全成功，请手动检查 ${BASE_DIR} 与 ${NGINX_CONF}"
    return 1
  fi
  ok "${APP_NAME} 已卸载完成（证书已保留，重新安装可直接复用）"
}

# ---------- 服务管理 ----------
menu_service() {
  while true; do
    echo
    echo -e "${BOLD}------ 服务管理 ------${NC}"
    echo -e "Xray (${SERVICE}): $(is_active && echo -e "${GREEN}运行中${NC}" || echo -e "${RED}未运行${NC}") | Nginx: $(nginx_active && echo -e "${GREEN}运行中${NC}" || echo -e "${RED}未运行${NC}")"
    echo "  1) 启动/重启全部服务 (Xray + Nginx)"
    echo "  2) 停止全部服务"
    echo "  3) 仅重启 Xray"
    echo "  4) 仅重载 Nginx"
    echo "  5) 查看 Xray 最近日志"
    echo "  6) 查看 systemd 状态"
    echo "  0) 返回主菜单"
    echo
    local c
    read -rp "请选择: " c || return 0
    case "$c" in
      1)
        systemctl restart "$SERVICE" && ok "Xray 已重启" || err "Xray 启动失败"
        systemctl restart nginx && ok "Nginx 已重启" || err "Nginx 启动失败"
        pause ;;
      2)
        systemctl stop "$SERVICE" && ok "Xray 已停止" || err "Xray 停止失败"
        systemctl stop nginx && ok "Nginx 已停止" || err "Nginx 停止失败"
        pause ;;
      3) systemctl restart "$SERVICE" && ok "Xray 已重启" || err "Xray 重启失败"; pause ;;
      4) "$NGINX_BIN" -t >/dev/null 2>&1 && systemctl reload nginx && ok "Nginx 已重载" || err "Nginx 重载失败"; pause ;;
      5) journalctl -u "$SERVICE" -n 40 --no-pager || true; echo; tail -n 30 "${XRAY_LOG_DIR}/error.log" 2>/dev/null || true; pause ;;
      6) systemctl status "$SERVICE" nginx --no-pager || true; pause ;;
      0) return 0 ;;
      *) warn "无效选择";;
    esac
  done
}

# ---------- 交互式安装 ----------
menu_install() {
  echo
  echo -e "${BOLD}------ 安装 / 重新配置 ${APP_NAME} ------${NC}"
  if has_info; then
    warn "检测到已有配置（域名：$(get_info DOMAIN)，WS 路径：$(get_info WS_PATH)）。"
    info "重新配置会覆盖服务配置，但有效证书和 UUID 会被复用，不会重复申请证书。"
    confirm "是否继续？" n || { info "已取消"; return 0; }
  fi

  local def_domain def_email def_path def_port domain email ws_path internal_port name
  local def_ip_mode ip_mode mode_choice default_mode_choice ip_label endpoint
  def_domain="$(get_info DOMAIN 2>/dev/null || true)"
  def_email="$(get_info EMAIL 2>/dev/null || true)"
  def_path="$(get_info WS_PATH 2>/dev/null || true)"; [[ -n "$def_path" ]] || def_path="$(random_ws_path)"
  def_port="$(get_info INTERNAL_PORT 2>/dev/null || true)"; def_port="${def_port:-10000}"
  def_ip_mode="$(get_info IP_MODE 2>/dev/null || true)"
  if [[ "$def_ip_mode" != "ipv6" && "$def_ip_mode" != "auto" ]]; then def_ip_mode="auto"; fi
  def_name="$(get_info NAME 2>/dev/null || true)"; def_name="${def_name:-VLESS-TLS-WS}"

  # 域名
  while true; do
    if [[ -n "$def_domain" ]]; then
      read -rp "服务器域名（需已解析到本机）[回车默认 ${def_domain}]: " domain || return 0
      domain="${domain:-$def_domain}"
    else
      read -rp "服务器域名（需已解析到本机，如 vpn.example.com）: " domain || return 0
    fi
    domain="${domain,,}"
    domain="${domain#http://}"; domain="${domain#https://}"; domain="${domain%%/*}"
    if ! valid_domain "$domain"; then
      err "域名格式无效: ${domain:-<空>}，请重新输入"
      continue
    fi
    if domain_points_to_local "$domain" any; then break; fi
    warn "域名 ${domain} 解析未指向本机，请先修改 DNS 解析或重新输入域名"
  done

  # 邮箱
  def_email="${def_email:-admin@${domain}}"
  while true; do
    read -rp "证书申请邮箱（用于 Let's Encrypt 通知）[回车默认 ${def_email}]: " email || return 0
    email="${email:-$def_email}"
    if [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then break; fi
    err "邮箱格式无效，请重新输入"
  done

  # WebSocket 路径
  while true; do
    read -rp "WebSocket 路径（以 / 开头，建议随机）[回车默认 ${def_path}]: " ws_path || return 0
    ws_path="${ws_path:-$def_path}"
    if valid_ws_path "$ws_path"; then break; fi
    err "路径无效：需以 / 开头，仅可包含字母、数字、. _ ~ / -，且不能包含 .."
  done

  # 节点名称
  read -rp "节点名称（客户端显示名称）[回车默认 ${def_name}]: " name || return 0
  name="${name:-$def_name}"

  # 内部端口
  while true; do
    read -rp "Xray 内部监听端口（仅监听本机回环）[回车默认 ${def_port}]: " internal_port || return 0
    internal_port="${internal_port:-$def_port}"
    if [[ "$internal_port" =~ ^[0-9]+$ ]] && (( internal_port >= 1024 && internal_port <= 65535 )); then break; fi
    err "端口无效：需为 1024-65535 的数字"
  done

  # 网络监听模式
  default_mode_choice="1"
  if [[ "$def_ip_mode" == "ipv6" ]]; then default_mode_choice="2"; fi
  echo
  echo "网络监听模式："
  echo "  1) 自动（默认）：监听 IPv4，如系统支持 IPv6 则同时监听 IPv6"
  echo "  2) 纯 IPv6：仅监听 IPv6，Xray 内部回环使用 ::1（适用于无 IPv4 的主机）"
  while true; do
    read -rp "请选择网络模式 [1/2，回车默认 ${default_mode_choice}]: " mode_choice || return 0
    mode_choice="${mode_choice:-$default_mode_choice}"
    case "$mode_choice" in
      1|auto|ipv4) ip_mode="auto"; break ;;
      2|ipv6|6)
        if ! ipv6_enabled; then
          err "系统未启用 IPv6，无法选择纯 IPv6 模式"
          continue
        fi
        if ! ipv6_loopback_available; then
          err "未检测到 IPv6 回环地址 ::1，无法选择纯 IPv6 模式"
          continue
        fi
        if ! domain_points_to_local "$domain" ipv6; then
          err "纯 IPv6 模式需要域名 AAAA 记录指向本机 IPv6 地址；请先修改 DNS，或选择 1) 自动模式"
          continue
        fi
        ip_mode="ipv6"
        break
        ;;
      *) err "无效选择，请输入 1 或 2" ;;
    esac
  done

  if [[ "$ip_mode" == "ipv6" ]]; then
    ip_label="纯 IPv6（仅监听 IPv6，内部回环 [::1]）"
    endpoint="[::1]"
  else
    ip_label="自动（IPv4 优先，如支持 IPv6 则同时监听）"
    endpoint="127.0.0.1"
  fi

  echo
  echo "即将使用以下参数安装："
  echo "  域名         : ${domain}"
  echo "  证书邮箱     : ${email}"
  echo "  WS 路径      : ${ws_path}"
  echo "  节点名称     : ${name}"
  echo "  网络模式     : ${ip_label}"
  echo "  内部端口     : ${endpoint}:${internal_port}"
  echo "  对外端口     : 80 (ACME) / 443 (HTTPS + WSS)"
  echo "  伪装页面     : 默认静态站点（Nimbus Studio）"
  echo "  证书策略     : 已存在有效证书（剩余 >= ${CERT_MIN_DAYS} 天）时直接复用，不重复申请"
  confirm "确认安装？" y || { info "已取消"; return 0; }

  if ! ( do_install "$domain" "$email" "$ws_path" "$internal_port" "$ip_mode" "$name" ); then
    err "安装失败，请根据上方提示排查（安装日志：${LOG_FILE}）"
  fi
}

# ---------- 主菜单 ----------
main_menu() {
  while true; do
    echo
    echo -e "${BOLD}================ ${APP_NAME} 管理菜单 (v${VERSION}) ================${NC}"
    if has_info; then
      local xstate; xstate="$(is_active && echo -e "${GREEN}运行中${NC}" || echo -e "${RED}未运行${NC}")"
      echo -e "服务状态: Xray ${xstate} | Nginx $(nginx_active && echo -e "${GREEN}运行中${NC}" || echo -e "${RED}未运行${NC}") | 域名: $(get_info DOMAIN) | WS 路径: $(get_info WS_PATH)"
    elif [[ -f "$NGINX_CONF" || -f "$XRAY_UNIT" ]]; then
      echo -e "服务状态: ${YELLOW}检测到残留配置${NC}"
    else
      echo -e "服务状态: ${YELLOW}未安装${NC}"
    fi
    echo "  1) 安装 / 重新配置 (VLESS + TLS + WebSocket)"
    echo "  2) 查看状态与客户端链接"
    echo "  3) 服务管理 (启动/停止/重启/日志)"
    echo "  4) 证书状态与域名检查"
    echo "  5) 卸载"
    echo "  0) 退出"
    echo
    local c
    read -rp "请选择 [0-5]: " c || { echo; exit 0; }
    case "$c" in
      1) menu_install; pause ;;
      2) print_info || true; pause ;;
      3) menu_service ;;
      4)
        if has_info; then
          local d; d="$(get_info DOMAIN)"
          echo
          echo "域名            : ${d}"
          echo -n "本地证书        : "
          if cert_is_valid_for "$FULLCHAIN" "$PRIVKEY" "$d" 0; then
            echo -e "${GREEN}有效${NC}，到期时间 $(openssl x509 -in "$FULLCHAIN" -noout -enddate 2>/dev/null | cut -d= -f2-)，剩余 $(cert_days_left "$FULLCHAIN") 天"
          else
            echo -e "${RED}缺失或无效${NC}（重新执行安装会自动申请/续期）"
          fi
          echo -n "acme.sh         : "
          if [[ -x "$ACME_SH" ]]; then
            local renew_cfg="${ACME_HOME}/${d}_ecc/${d}.conf"
            if [[ -f "$renew_cfg" ]]; then
              echo -e "${GREEN}已配置自动续期${NC}（${renew_cfg}）"
            else
              echo "已安装，未找到 ${d} 的续期配置"
            fi
          else
            echo "未安装"
          fi
          echo -n "域名解析        : "
          if command -v getent >/dev/null 2>&1 && getent hosts "$d" >/dev/null 2>&1; then
            getent hosts "$d" | awk '{print $1}' | sort -u | tr '\n' ' '; echo
          else
            echo -e "${RED}未解析${NC}"
          fi
        else
          warn "未安装 ${APP_NAME}"
        fi
        pause ;;
      5)
        do_uninstall n || true
        pause ;;
      0) echo "再见"; exit 0 ;;
      *) warn "无效选择，请输入 0-5";;
    esac
  done
}

# ---------- 入口 ----------
main() {
  local cmd="menu" cli_domain="" cli_email="" cli_path="" cli_port="" cli_ip_mode="" cli_name="" yes="n"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      -d) shift; cli_domain="${1:-}"; [[ -n "$cli_domain" ]] || die "-d 需要参数" ;;
      -e) shift; cli_email="${1:-}"; [[ -n "$cli_email" ]] || die "-e 需要参数" ;;
      -p) shift; cli_path="${1:-}"; [[ -n "$cli_path" ]] || die "-p 需要参数" ;;
      -i) shift; cli_port="${1:-}"; [[ -n "$cli_port" ]] || die "-i 需要参数" ;;
      -n) shift; cli_name="${1:-}"; [[ -n "$cli_name" ]] || die "-n 需要参数" ;;
      -6|--ipv6) cli_ip_mode="ipv6" ;;
      --auto) cli_ip_mode="auto" ;;
      -y) yes="y" ;;
      install|status|uninstall|menu) cmd="$1" ;;
      *) die "未知参数: $1（使用 -h 查看帮助）" ;;
    esac
    shift || true
  done

  require_root
  command -v systemctl >/dev/null 2>&1 || die "未检测到 systemd，本脚本仅支持 systemd 系统"

  case "$cmd" in
    install)
      [[ -n "$cli_domain" ]] || die "非交互安装必须使用 -d 指定域名；直接运行 bash $0 可进入交互菜单"
      [[ -n "$cli_email" ]] || cli_email="$(get_info EMAIL 2>/dev/null || true)"
      [[ -n "$cli_email" ]] || cli_email="admin@${cli_domain,,}"
      [[ -n "$cli_path" ]] || cli_path="$(get_info WS_PATH 2>/dev/null || true)"
      [[ -n "$cli_port" ]] || cli_port="$(get_info INTERNAL_PORT 2>/dev/null || true)"
      [[ -n "$cli_port" ]] || cli_port="10000"
      [[ -n "$cli_ip_mode" ]] || cli_ip_mode="$(get_info IP_MODE 2>/dev/null || true)"
      [[ -n "$cli_ip_mode" ]] || cli_ip_mode="${IP_MODE:-auto}"
      [[ -n "$cli_name" ]] || cli_name="$(get_info NAME 2>/dev/null || true)"
      [[ -n "$cli_name" ]] || cli_name="VLESS-TLS-WS"
      do_install "$cli_domain" "$cli_email" "$cli_path" "$cli_port" "$cli_ip_mode" "$cli_name"
      ;;
    status)
      print_info || exit 1
      ;;
    uninstall)
      do_uninstall "$yes"
      ;;
    menu)
      main_menu
      ;;
  esac
}

main "$@"





