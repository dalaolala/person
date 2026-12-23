#!/usr/bin/env bash
# ============================================================
# VLESS + REALITY 一键安装/管理脚本 (Xray-core)
# 支持：交互式菜单安装 / 重新配置 / 查看信息 / 服务管理 / 卸载
# 用法：
#   bash install-vless-reality.sh                 # 交互式菜单
#   bash install-vless-reality.sh install [-p 端口] [-s SNI]
#   bash install-vless-reality.sh status
#   bash install-vless-reality.sh uninstall
# ============================================================
set -euo pipefail

APP_NAME="VLESS-REALITY"
VERSION="1.5.0"
PORT="443"
SNI="www.apple.com"
# REALITY 伪装域名(SNI)候选：均为支持 TLS 1.3 / H2 / X25519 的稳定站点（非微软）
SNI_OPTIONS=("www.apple.com" "www.yahoo.com" "www.samsung.com")
CONFIG_DIR="/usr/local/etc/xray"
CONFIG_FILE="${CONFIG_DIR}/config.json"
INFO_FILE="${CONFIG_DIR}/vless-reality.info"
SERVICE="xray"
XRAY_BIN="/usr/local/bin/xray"
XRAY_UNIT="/etc/systemd/system/xray.service"
XRAY_SHARE_DIR="/usr/local/share/xray"
LOG_FILE="/var/log/vless-reality-install.log"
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
  bash $0 install [-p 端口] [-s 伪装域名] [-a 对外地址] [-n 名称]
  bash $0 status                   查看运行状态与客户端链接
  bash $0 uninstall                卸载（非交互，需加 -y 确认）
  bash $0 -h                       显示帮助

参数:
  -p  监听端口，默认 443（推荐 443）
  -s  REALITY 伪装目标域名(SNI)，默认 www.apple.com（交互安装可选 www.apple.com / www.yahoo.com / www.samsung.com 或自定义）
  -a  对外连接地址(IPv4/IPv6/域名)，默认自动检测（优先本机公网地址，纯 IPv6 主机使用 IPv6）
  -n  客户端链接中显示的节点名称，默认 VLESS-Reality
  -y  卸载时跳过确认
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

# ---------- 状态检测 ----------
has_info()   { [[ -f "$INFO_FILE" ]]; }
get_info()   { grep -E "^${1}=" "$INFO_FILE" 2>/dev/null | head -n1 | cut -d'=' -f2- || true; }
is_active()  { systemctl is-active --quiet "$SERVICE" 2>/dev/null; }
is_enabled() { systemctl is-enabled --quiet "$SERVICE" 2>/dev/null; }
xray_exists() { [[ -x "$XRAY_BIN" ]] || command -v xray >/dev/null 2>&1; }
xray_bin() {
  if [[ -x "$XRAY_BIN" ]]; then echo "$XRAY_BIN"; else command -v xray || true; fi
}

# 判断接口是否为虚拟/隧道接口（warp、tunnel、docker 等，其地址不能作为客户端直连地址）
bad_iface() {
  case "$1" in
    lo|lo:*|warp*|wg*|tun*|tap*|utun*|docker*|br-*|veth*|virbr*|tailscale*|zt*|cni*|flannel*|kube*)
      return 0 ;;
  esac
  return 1
}

is_private_ipv4() {
  local ip="$1" a b c d
  IFS=. read -r a b c d <<< "$ip" || return 1
  [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ && "$c" =~ ^[0-9]+$ && "$d" =~ ^[0-9]+$ ]] || return 1
  (( a == 0 || a == 10 || a == 127 )) && return 0
  (( a == 169 && b == 254 )) && return 0
  (( a == 172 && b >= 16 && b <= 31 )) && return 0
  (( a == 192 && b == 168 )) && return 0
  (( a == 100 && b >= 64 && b <= 127 )) && return 0
  (( a >= 224 )) && return 0
  return 1
}

# 本机网卡上的公网 IPv4（忽略内网/保留地址与隧道接口）
local_public_ipv4() {
  command -v ip >/dev/null 2>&1 || return 1
  local out _num iface _fam cidr ip
  out="$(ip -4 -o addr show scope global 2>/dev/null || true)"
  [[ -n "$out" ]] || return 1
  while read -r _num iface _fam cidr _rest; do
    ip="${cidr%%/*}"
    bad_iface "$iface" && continue
    is_private_ipv4 "$ip" && continue
    echo "$ip"
    return 0
  done <<< "$out"
  return 1
}

# 本机网卡上的全局 IPv6（忽略链路本地/ULA 与隧道接口，优先非临时地址）
local_global_ipv6() {
  command -v ip >/dev/null 2>&1 || return 1
  local out _num iface _fam cidr rest ip stable="" fallback=""
  out="$(ip -6 -o addr show scope global 2>/dev/null || true)"
  [[ -n "$out" ]] || return 1
  while read -r _num iface _fam cidr _scope rest; do
    ip="${cidr%%/*}"
    bad_iface "$iface" && continue
    case "$ip" in fe80*|fc*|fd*|::1) continue ;; esac
    if [[ "${cidr} ${rest}" == *temporary* ]]; then
      [[ -z "$fallback" ]] && fallback="$ip"
    else
      [[ -z "$stable" ]] && stable="$ip"
    fi
  done <<< "$out"
  if [[ -n "$stable" ]]; then echo "$stable"; return 0; fi
  if [[ -n "$fallback" ]]; then echo "$fallback"; return 0; fi
  return 1
}

ipv6_available() {
  [[ -f /proc/net/if_inet6 ]] || return 1
  local d
  d="$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)"
  [[ "$d" != "1" ]]
}

# 检测对外可连接的服务器地址：
# 1) 本机网卡公网 IPv4；2) 本机网卡全局 IPv6（纯 IPv6 / IPv4 走 WARP 等场景）；
# 3) 本机为内网 IPv4（NAT 云主机）时回退外部查询 IPv4，再查 IPv6
detect_server_ip() {
  local ip url
  ip="$(local_public_ipv4 || true)"
  if [[ -n "$ip" ]]; then echo "$ip"; return 0; fi

  ip="$(local_global_ipv6 || true)"
  if [[ -n "$ip" ]]; then echo "$ip"; return 0; fi

  command -v curl >/dev/null 2>&1 || { echo ""; return 0; }
  for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://ip.sb/ip"; do
    ip="$(curl -4 -s --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" =~ ^[0-9.]+$ ]] && ! is_private_ipv4 "$ip"; then echo "$ip"; return 0; fi
  done
  for url in "https://api6.ipify.org" "https://ifconfig.co/ip" "https://ip.sb/ip"; do
    ip="$(curl -6 -s --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then echo "$ip"; return 0; fi
  done
  echo ""
}

# ---------- 依赖 & Xray 安装 ----------
install_deps() {
  info "检查并安装基础依赖..."
  {
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y -qq curl ca-certificates openssl unzip
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y -q curl ca-certificates openssl unzip
    elif command -v yum >/dev/null 2>&1; then
      yum install -y -q curl ca-certificates openssl unzip
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache curl ca-certificates openssl unzip
    fi
  } >>"$LOG_FILE" 2>&1 || true
  command -v curl >/dev/null 2>&1 || die "未找到 curl，请手动安装后重试"
  command -v openssl >/dev/null 2>&1 || die "未找到 openssl，请手动安装后重试"
}

arch_asset() {
  local m
  m="$(uname -m)"
  case "$m" in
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

ensure_xray_unit() {
  # 清理其它位置/残留的 xray unit 与 drop-in（官方脚本的 unit 为 User=nobody，无法读取 600 权限的配置）
  systemctl disable "$SERVICE" >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/multi-user.target.wants/xray.service 2>/dev/null || true
  local u
  for u in /etc/systemd/system/xray.service /etc/systemd/system/xray.service.d \
           /lib/systemd/system/xray.service /lib/systemd/system/xray.service.d \
           /usr/lib/systemd/system/xray.service /usr/lib/systemd/system/xray.service.d \
           /usr/local/lib/systemd/system/xray.service; do
    if [[ -e "$u" ]]; then rm -rf "$u" 2>/dev/null || true; fi
  done

  mkdir -p /etc/systemd/system
  cat > "$XRAY_UNIT" <<EOF
[Unit]
Description=Xray Service (VLESS + REALITY)
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=${XRAY_BIN} run -config ${CONFIG_FILE}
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

install_xray() {
  if xray_exists; then
    ok "检测到 Xray 已安装: $("$(xray_bin)" version 2>/dev/null | head -n1)"
    return 0
  fi
  command -v unzip >/dev/null 2>&1 || die "缺少 unzip，请先手动安装（apt install unzip / dnf install unzip）后重试"

  local asset
  asset="$(arch_asset)" || die "不支持的 CPU 架构: $(uname -m)"
  info "下载 Xray-core (${asset})..."
  : > "$LOG_FILE"

  local tmp zip
  tmp="$(mktemp -d)"
  zip="${tmp}/xray.zip"
  if ! download_xray_zip "$asset" "$zip"; then
    err "Xray-core 下载失败，所有下载源均不可用。"
    echo "--- 下载日志（最后 20 行）---"
    tail -n 20 "$LOG_FILE" 2>/dev/null || true
    echo "---------------------------"
    echo "排查建议："
    echo "  1. 检查能否访问 https://github.com 与 https://objects.githubusercontent.com"
    echo "  2. 指定自定义镜像：XRAY_MIRROR=\"https://你的镜像域名/\" bash $0 install"
    echo "  3. 手动下载 ${asset} 到服务器后重试，或解压后放置二进制："
    echo "     unzip -o ${asset} -d /tmp/xray-pkg && install -m 755 /tmp/xray-pkg/xray ${XRAY_BIN}"
    rm -rf "$tmp"
    return 1
  fi

  if ! unzip -oq "$zip" -d "${tmp}/pkg" >/dev/null 2>&1 || [[ ! -f "${tmp}/pkg/xray" ]]; then
    err "解压失败，压缩包内容异常（缺少 xray 二进制）"
    rm -rf "$tmp"
    return 1
  fi

  install -m 755 "${tmp}/pkg/xray" "$XRAY_BIN"
  mkdir -p "$XRAY_SHARE_DIR"
  local f
  for f in geoip.dat geosite.dat; do
    if [[ -f "${tmp}/pkg/${f}" ]]; then
      install -m 644 "${tmp}/pkg/${f}" "${XRAY_SHARE_DIR}/${f}"
    fi
  done
  rm -rf "$tmp"

  xray_exists || die "未找到 xray 可执行文件"
  ok "Xray 安装完成: $("$(xray_bin)" version 2>/dev/null | head -n1)"
}

# ---------- 防火墙 ----------
open_port() {
  local p="$1"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${p}/tcp" >/dev/null 2>&1 || true
    info "已放行 ufw ${p}/tcp"
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    info "已放行 firewalld ${p}/tcp"
  fi
}

close_port() {
  local p="$1"
  [[ -n "$p" ]] || return 0
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow "${p}/tcp" >/dev/null 2>&1 || true
    info "已移除 ufw 规则 ${p}/tcp"
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --remove-port="${p}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    info "已移除 firewalld 规则 ${p}/tcp"
  fi
}

# ---------- 安装/重装 ----------
# 生成 inbound JSON：IPv6 可用时默认监听 "::"（Go 下为双栈，同时接受 IPv4/IPv6）；
# 若系统 net.ipv6.bindv6only=1，则同时监听 0.0.0.0 与 ::
build_inbounds_json() {
  local p="$1" uuid="$2" s="$3" priv="$4" sid="$5"
  local -a addrs=()
  if ipv6_available; then
    if [[ "$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)" == "1" ]]; then
      addrs=("0.0.0.0" "::")
    else
      addrs=("::")
    fi
  else
    addrs=("0.0.0.0")
  fi
  local first=1 idx=0 a
  for a in "${addrs[@]}"; do
    idx=$((idx + 1))
    if [[ "$first" -eq 1 ]]; then first=0; else printf ',\n'; fi
    cat <<EOF
    {
      "listen": "${a}",
      "port": ${p},
      "protocol": "vless",
      "settings": {
        "clients": [
          { "id": "${uuid}", "flow": "xtls-rprx-vision", "email": "user${idx}@reality" }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${s}:443",
          "xver": 0,
          "serverNames": [ "${s}" ],
          "privateKey": "${priv}",
          "shortIds": [ "${sid}" ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [ "http", "tls", "quic" ]
      }
    }
EOF
  done
}

do_install() {
  local p="$1" s="$2" addr="${3:-}" name="${4:-}"
  [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || die "端口无效: $p"
  [[ -n "$s" ]] || die "SNI 不能为空"
  [[ -n "$name" ]] || name="VLESS-Reality"

  install_deps
  install_xray

  local bin; bin="$(xray_bin)"

  # 端口占用检查（xray 自身占用视为正常）
  if command -v ss >/dev/null 2>&1; then
    if ss -ltnp 2>/dev/null | grep -E "[:.]${p}\b" | grep -vq '"xray"'; then
      warn "端口 ${p} 已被其他进程占用："
      ss -ltnp 2>/dev/null | grep -E "[:.]${p}\b" || true
      die "请更换端口或先停止占用进程"
    fi
  fi

  local uuid sid kp priv pub
  uuid="$("$bin" uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid)"
  sid="$(openssl rand -hex 4)"
  kp="$("$bin" x25519)"
  priv="$(printf '%s\n' "$kp" | awk -F': *' 'tolower($1) ~ /^private/ {print $2; exit}' | tr -d '\r ')"
  pub="$(printf '%s\n' "$kp" | awk -F': *' 'tolower($1) ~ /^(public|password)/ {print $2; exit}' | tr -d '\r ')"
  [[ -n "$priv" && -n "$pub" ]] || die "x25519 密钥解析失败，请手动执行 xray x25519 检查输出格式"
  info "UUID / 密钥 / ShortId 生成完成"

  mkdir -p "$CONFIG_DIR"
  if [[ -f "$CONFIG_FILE" ]]; then
    local bak="${CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
    cp "$CONFIG_FILE" "$bak"
    warn "原配置已备份到 $bak"
  fi

  local inbounds_json
  inbounds_json="$(build_inbounds_json "$p" "$uuid" "$s" "$priv" "$sid")"

  cat > "$CONFIG_FILE" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
${inbounds_json}
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ]
}
EOF
  chmod 600 "$CONFIG_FILE"

  if ! "$bin" run -test -config "$CONFIG_FILE" >/dev/null 2>&1; then
    "$bin" run -test -config "$CONFIG_FILE" || true
    die "配置校验失败，请检查 ${CONFIG_FILE}"
  fi
  ok "配置文件已写入并通过校验: ${CONFIG_FILE}"

  ensure_xray_unit
  systemctl enable "$SERVICE" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE"
  sleep 1
  if ! is_active; then
    err "生效的 unit 文件: $(systemctl show -p FragmentPath --value "$SERVICE" 2>/dev/null || true)"
    err "unit 运行用户: $(systemctl show -p User --value "$SERVICE" 2>/dev/null || true)"
    journalctl -u "$SERVICE" -n 20 --no-pager || true
    die "Xray 启动失败"
  fi
  ok "Xray 服务已启动并设为开机自启"

  open_port "$p"
  if command -v iptables >/dev/null 2>&1 && iptables -L INPUT -n 2>/dev/null | grep -q "DROP"; then
    warn "检测到 iptables DROP 策略，如无法连接请手动放行 ${p}/tcp"
  fi

  local ip="${addr:-}"
  if [[ -z "$ip" ]]; then
    info "检测服务器地址..."
    ip="$(detect_server_ip)"
  fi
  if [[ -z "$ip" ]]; then
    warn "未能自动检测服务器地址，请稍后编辑 ${INFO_FILE} 中的 IP=（或重新配置时指定地址）"
    ip="YOUR_SERVER_IP"
  fi
  if [[ "$ip" == *:* ]]; then
    ok "服务器地址: ${ip} (IPv6)"
  else
    ok "服务器地址: ${ip}"
  fi
  cat > "$INFO_FILE" <<EOF
PORT=${p}
SNI=${s}
UUID=${uuid}
PUB_KEY=${pub}
SID=${sid}
IP=${ip}
NAME=${name}
INSTALLED_AT=$(date '+%Y-%m-%d %H:%M:%S')
EOF
  chmod 600 "$INFO_FILE"

  echo
  print_info
}

encode_link_name() {
  local s="$1" out="" c i
  local LC_ALL=C
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [A-Za-z0-9._~-]) out+="$c" ;;
      *) out+="$(printf '%%%02X' "'$c")" ;;
    esac
  done
  echo "$out"
}

build_link() {
  local uuid="$1" ip="$2" p="$3" s="$4" pub="$5" sid="$6" name="${7:-VLESS-Reality}" host="$2"
  # IPv6 地址在链接中必须用方括号包裹
  if [[ "$ip" == *:* && "$ip" != \[* ]]; then host="[${ip}]"; fi
  echo "vless://${uuid}@${host}:${p}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${s}&fp=chrome&pbk=${pub}&sid=${sid}&spx=%2F&type=tcp&headerType=none#$(encode_link_name "$name")"
}

print_info() {
  if ! has_info; then
    warn "未找到安装信息文件 ${INFO_FILE}，请先执行安装"
    return 1
  fi

  local p s uuid pub sid ip at name status_text link
  p="$(get_info PORT)"; s="$(get_info SNI)"; uuid="$(get_info UUID)"
  pub="$(get_info PUB_KEY)"; sid="$(get_info SID)"; ip="$(get_info IP)"
  at="$(get_info INSTALLED_AT)"; name="$(get_info NAME 2>/dev/null || true)"
  [[ -n "$name" ]] || name="VLESS-Reality"

  if is_active; then status_text="${GREEN}运行中${NC}"; else status_text="${RED}未运行${NC}"; fi
  link="$(build_link "$uuid" "$ip" "$p" "$s" "$pub" "$sid" "$name")"

  echo -e "${GREEN}==================== ${APP_NAME} 信息 ====================${NC}"
  echo -e "服务状态   : ${status_text}"
  echo -e "安装时间   : ${at}"
  echo -e "节点名称   : ${name}"
  if [[ "$ip" == *:* ]]; then
    echo -e "服务器地址 : ${ip} (IPv6)"
  else
    echo -e "服务器地址 : ${ip}"
  fi
  echo -e "端口       : ${p}"
  echo -e "UUID       : ${uuid}"
  echo -e "SNI        : ${s}"
  echo -e "PublicKey  : ${pub}"
  echo -e "ShortId    : ${sid}"
  echo -e "Flow       : xtls-rprx-vision"
  echo -e "指纹(fp)   : chrome"
  echo
  echo -e "${GREEN}客户端分享链接 (vless://):${NC}"
  echo "$link"
  echo -e "${GREEN}==========================================================${NC}"
}

# ---------- 卸载 ----------
do_uninstall() {
  local skip_confirm="${1:-n}"

  if ! has_info && ! xray_exists && ! systemctl list-unit-files 2>/dev/null | grep -q "^${SERVICE}\.service"; then
    warn "未检测到 ${APP_NAME} / Xray 安装，无需卸载"
    return 0
  fi

  echo
  warn "即将卸载 ${APP_NAME}（Xray-core），以下内容将被删除："
  echo "  - systemd 服务 ${SERVICE}（停止并禁用）"
  echo "  - $(xray_bin || echo "$XRAY_BIN") 可执行文件"
  echo "  - 配置目录 ${CONFIG_DIR}（含 config.json 及备份）"
  echo "  - 安装信息文件 ${INFO_FILE}"
  echo "  - 已放行的防火墙端口规则"
  if [[ "$skip_confirm" != "y" ]]; then
    confirm "确认卸载？此操作不可恢复" n || { info "已取消卸载"; return 0; }
  fi

  local old_port
  old_port="$(get_info PORT 2>/dev/null || true)"

  info "停止并禁用服务..."
  systemctl stop "$SERVICE" >/dev/null 2>&1 || true
  systemctl disable "$SERVICE" >/dev/null 2>&1 || true

  info "清理 Xray-core 与配置文件..."
  rm -f "$XRAY_BIN" /usr/bin/xray "$XRAY_UNIT" 2>/dev/null || true
  rm -f /lib/systemd/system/xray.service /usr/lib/systemd/system/xray.service /usr/local/lib/systemd/system/xray.service 2>/dev/null || true
  rm -rf /etc/systemd/system/xray.service.d /lib/systemd/system/xray.service.d /usr/lib/systemd/system/xray.service.d 2>/dev/null || true
  rm -rf "$CONFIG_DIR" "$XRAY_SHARE_DIR" /var/log/xray /etc/xray 2>/dev/null || true
  rm -f "$LOG_FILE" 2>/dev/null || true
  systemctl daemon-reload 2>/dev/null || true
  close_port "$old_port"

  echo
  if [[ -e "$XRAY_BIN" || -f "$CONFIG_FILE" || -f "$XRAY_UNIT" ]]; then
    err "卸载未完全成功，请手动检查 ${XRAY_BIN} 与 ${CONFIG_DIR}"
    return 1
  fi
  ok "${APP_NAME} 已卸载完成"
}

# ---------- 服务管理 ----------
menu_service() {
  while true; do
    echo
    echo -e "${BOLD}------ 服务管理 ------${NC}"
    if is_active; then echo -e "当前状态: ${GREEN}运行中${NC}"; else echo -e "当前状态: ${RED}未运行${NC}"; fi
    echo "  1) 启动服务"
    echo "  2) 停止服务"
    echo "  3) 重启服务"
    echo "  4) 查看最近日志"
    echo "  5) 查看 systemd 状态"
    echo "  0) 返回主菜单"
    echo
    local c
    read -rp "请选择: " c || return 0
    case "$c" in
      1) systemctl start "$SERVICE" && ok "已启动" || err "启动失败"; pause ;;
      2) systemctl stop "$SERVICE" && ok "已停止" || err "停止失败"; pause ;;
      3) systemctl restart "$SERVICE" && ok "已重启" || err "重启失败"; pause ;;
      4) journalctl -u "$SERVICE" -n 40 --no-pager || true; pause ;;
      5) systemctl status "$SERVICE" --no-pager || true; pause ;;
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
    warn "检测到已有配置（端口 $(get_info PORT)，SNI $(get_info SNI)），重新安装将生成新密钥并覆盖配置。"
    confirm "是否继续？" n || { info "已取消"; return 0; }
  fi

  local def_port cur_sni def_ip def_name p s addr name
  local i def_choice=1 custom_def
  def_port="$(get_info PORT 2>/dev/null || true)"; def_port="${def_port:-443}"
  cur_sni="$(get_info SNI 2>/dev/null || true)"
  def_name="$(get_info NAME 2>/dev/null || true)"; def_name="${def_name:-VLESS-Reality}"

  read -rp "监听端口 [回车默认 ${def_port}]: " p || return 0
  p="${p:-$def_port}"
  [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || { err "端口无效，需为 1-65535 的数字"; return 1; }

  # 伪装域名(SNI)选择：三个候选站点 + 自定义
  echo
  echo "请选择 REALITY 伪装域名 (SNI)："
  for i in "${!SNI_OPTIONS[@]}"; do
    echo "  $((i + 1))) ${SNI_OPTIONS[$((i))]}"
  done
  echo "  4) 手动输入其他域名"
  if [[ -n "$cur_sni" ]]; then
    custom_def="$cur_sni"
    def_choice=4
    for i in "${!SNI_OPTIONS[@]}"; do
      if [[ "$cur_sni" == "${SNI_OPTIONS[$((i))]}" ]]; then def_choice=$((i + 1)); fi
    done
    # 旧配置若是微软域名则不再作为默认，改为候选站点的第一个
    if [[ "$cur_sni" == *microsoft.com ]]; then
      def_choice=1
      custom_def="${SNI_OPTIONS[0]}"
    fi
  else
    custom_def="${SNI_OPTIONS[0]}"
  fi
  local choice
  read -rp "请选择 [1-4，回车默认 ${def_choice}]: " choice || return 0
  choice="${choice:-$def_choice}"
  case "$choice" in
    1|2|3)
      s="${SNI_OPTIONS[$((choice - 1))]}"
      ;;
    4)
      read -rp "请输入伪装域名(SNI) [回车默认 ${custom_def}]: " s || return 0
      s="${s:-$custom_def}"
      ;;
    *)
      err "无效选项: ${choice}，请输入 1-4"
      return 1
      ;;
  esac
  [[ -n "$s" ]] || { err "SNI 不能为空"; return 1; }

  info "检测本机对外地址..."
  def_ip="$(detect_server_ip || true)"
  if [[ -z "$def_ip" ]]; then
    def_ip="$(get_info IP 2>/dev/null || true)"
    def_ip="${def_ip:-YOUR_SERVER_IP}"
  fi
  if [[ "$def_ip" == *:* ]]; then
    info "检测到 IPv6 地址: ${def_ip}"
  fi
  read -rp "对外连接地址(IP/域名，IPv6 直接填，无需方括号) [回车默认 ${def_ip}]: " addr || return 0
  addr="${addr:-$def_ip}"
  addr="${addr#[}"; addr="${addr%]}"

  read -rp "节点名称（客户端显示名称）[回车默认 ${def_name}]: " name || return 0
  name="${name:-$def_name}"

  echo
  echo "即将使用以下参数安装："
  echo "  端口       : ${p}"
  echo "  SNI        : ${s}"
  echo "  服务器地址 : ${addr}"
  echo "  节点名称   : ${name}"
  confirm "确认安装？" y || { info "已取消"; return 0; }

  do_install "$p" "$s" "$addr" "$name"
}

# ---------- 主菜单 ----------
main_menu() {
  while true; do
    echo
    echo -e "${BOLD}================ ${APP_NAME} 管理菜单 (v${VERSION}) ================${NC}"
    if has_info; then
      echo -e "服务状态: $(is_active && echo -e "${GREEN}运行中${NC}" || echo -e "${RED}未运行${NC}") | 端口: $(get_info PORT) | SNI: $(get_info SNI)"
    elif xray_exists; then
      echo -e "服务状态: Xray 已安装但无 ${APP_NAME} 配置"
    else
      echo -e "服务状态: ${YELLOW}未安装${NC}"
    fi
    echo "  1) 安装 / 重新配置 (VLESS + REALITY)"
    echo "  2) 查看配置与客户端链接"
    echo "  3) 服务管理 (启动/停止/重启/日志)"
    echo "  4) 卸载"
    echo "  0) 退出"
    echo
    local c
    read -rp "请选择 [0-4]: " c || { echo; exit 0; }
    case "$c" in
      1) menu_install; pause ;;
      2) print_info || true; pause ;;
      3) menu_service ;;
      4)
        if do_uninstall n; then pause; else pause; fi
        ;;
      0) echo "再见"; exit 0 ;;
      *) warn "无效选择，请输入 0-4";;
    esac
  done
}

# ---------- 入口 ----------
main() {
  local cmd="menu" cli_port="" cli_sni="" cli_addr="" cli_name="" yes="n"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      -p) shift; cli_port="${1:-}"; [[ -n "$cli_port" ]] || die "-p 需要参数" ;;
      -s) shift; cli_sni="${1:-}"; [[ -n "$cli_sni" ]] || die "-s 需要参数" ;;
      -a) shift; cli_addr="${1:-}"; [[ -n "$cli_addr" ]] || die "-a 需要参数" ;;
      -n) shift; cli_name="${1:-}"; [[ -n "$cli_name" ]] || die "-n 需要参数" ;;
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
      [[ -n "$cli_port" ]] && PORT="$cli_port"
      [[ -n "$cli_sni" ]] && SNI="$cli_sni"
      cli_addr="${cli_addr#[}"; cli_addr="${cli_addr%]}"
      [[ -n "$cli_name" ]] || cli_name="$(get_info NAME 2>/dev/null || true)"
      [[ -n "$cli_name" ]] || cli_name="VLESS-Reality"
      do_install "$PORT" "$SNI" "$cli_addr" "$cli_name"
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
