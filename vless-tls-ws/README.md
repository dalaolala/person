# VLESS + TLS + WebSocket 一键安装脚本

适用于 Linux（systemd）的 **VLESS + TLS + WebSocket** 一键安装、管理与卸载脚本。使用 **Nginx** 在 443 端口终止 TLS 并提供默认伪装网站，将指定 WebSocket 路径反向代理到仅监听本机的 **Xray-core**，证书由 **acme.sh** 自动申请与续期。支持普通 IPv4/IPv6 双栈以及**纯 IPv6 主机**。

## 特性

- 一键安装：自动安装依赖（Nginx / curl / openssl / unzip）并下载 Xray-core（GitHub 直连 + 多个加速源自动回退）
- 交互式输入：域名、证书邮箱、WebSocket 路径、Xray 内部端口、**网络监听模式（自动 / 纯 IPv6）**，直接回车使用默认值
- 纯 IPv6 模式：
  - Nginx 仅生成 `listen [::]:80` 与 `listen [::]:443 ssl http2`，不再监听 IPv4
  - Xray 仅监听 IPv6 回环 `::1`，Nginx 通过 `http://[::1]:内部端口` 反向代理
  - 适用于没有 IPv4 地址或禁用了 IPv4 监听的主机
- 自动申请 SSL 证书：使用 acme.sh 的 HTTP-01（webroot）方式向 Let's Encrypt 申请，配置自动续期
- **防止重复申请触发限流**：
  - 若本地已部署证书覆盖该域名、与私钥匹配且剩余有效期不少于 `CERT_MIN_DAYS` 天（默认 7 天），直接复用并完全跳过 acme.sh
  - 若本地无有效证书，会先检查 `~/.acme.sh`、`/etc/letsencrypt/live`、`/etc/nginx/ssl` 等位置已有有效证书并复用
  - 只有证书不存在、已过期或即将过期时才会向 CA 申请/续期；申请失败不会自动重试
- 默认伪装页面：内置纯静态、响应式的「Nimbus Studio」站点，无外部资源依赖
- 完整的管理菜单：安装/重新配置、查看状态与分享链接、服务管理（启停/重启/日志）、证书检查、卸载
- 自动放行 ufw / firewalld 的 80、443 端口（如已启用）
- 卸载时清理服务、配置、伪装页面、日志与防火墙规则，**保留已有证书和 acme.sh 续期记录**，避免重新安装时重复申请证书；同时避免误删其他站点/其他 Xray 服务共用的内容

## 架构

```
客户端 --TLS(443, SNI=域名)--> Nginx
                                 ├── 普通 HTTPS 请求 -> 伪装静态页面 (/var/www/vless-tls-ws/site)
                                 └── 指定 WS 路径    -> 反向代理 http://127.0.0.1:内部端口（纯 IPv6 为 http://[::1]:内部端口） -> Xray (VLESS)
acme.sh --HTTP-01(80)--> Nginx /.well-known/acme-challenge/ -> 申请/续期证书
```

- 对外仅开放 80（ACME 校验 + 跳转 HTTPS）与 443（TLS）
- Xray 仅监听本机回环（`127.0.0.1` 或纯 IPv6 模式下的 `::1`）的内部端口，不直接对外暴露

## 一键运行

> 需要 root 权限、systemd，且域名已解析到本机公网 IP（云安全组需放行 80/443）。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dalaolala/person/main/vless-tls-ws/install-vless-tls-ws.sh)
```

如果 `raw.githubusercontent.com` 返回旧缓存，可在链接后加时间戳：

```bash
bash <(curl -fsSL "https://raw.githubusercontent.com/dalaolala/person/main/vless-tls-ws/install-vless-tls-ws.sh?t=$(date +%s)")
```

也可以下载后运行：

```bash
curl -fsSL -o install-vless-tls-ws.sh \
  https://raw.githubusercontent.com/dalaolala/person/main/vless-tls-ws/install-vless-tls-ws.sh
chmod +x install-vless-tls-ws.sh
sudo bash install-vless-tls-ws.sh
```

执行后进入交互式菜单：

```
================ VLESS-TLS-WS 管理菜单 (v1.1.3) ================
服务状态: 未安装
  1) 安装 / 重新配置 (VLESS + TLS + WebSocket)
  2) 查看状态与客户端链接
  3) 服务管理 (启动/停止/重启/日志)
  4) 证书状态与域名检查
  5) 卸载
  0) 退出
```

选择 `1` 后按提示依次输入（直接回车使用默认值）：

| 提示 | 说明 | 默认值 |
| --- | --- | --- |
| 服务器域名 | 需已解析到本机，如 `vpn.example.com`；输入后会校验 A/AAAA 记录是否指向本机 IP | 无（再次配置时为原域名） |
| 证书申请邮箱 | 用于 Let's Encrypt 通知 | `admin@域名` |
| WebSocket 路径 | 以 `/` 开头，仅允许字母、数字、`. _ ~ / -` | 随机 `/ws-xxxxxxxx` |
| Xray 内部端口 | 仅监听本机回环，范围 1024-65535 | `10000`（被占用时自动换空闲端口） |
| 网络监听模式 | `1` 自动（IPv4，如支持 IPv6 则同时监听）；`2` 纯 IPv6（Nginx 只监听 IPv6，Xray 内部回环使用 `::1`） | 根据当前配置；首次为 `1` |

确认后脚本会自动完成：安装依赖 → 写入 Nginx HTTP 引导配置 → 复用或申请证书 → 写入正式 HTTPS 配置与伪装页面 → 启动 Xray → 放行防火墙 → 输出分享链接。

## 非交互用法

```bash
# 指定域名安装（其余参数使用默认值）
sudo bash install-vless-tls-ws.sh install -d vpn.example.com

# 完整指定参数
sudo bash install-vless-tls-ws.sh install \
  -d vpn.example.com -e you@example.com -p /ws-mysecret -i 10000

# 纯 IPv6 主机安装
sudo bash install-vless-tls-ws.sh install -d vpn.example.com -6

# 从纯 IPv6 模式切换回自动模式（重新生成对应 Nginx/Xray 配置）
sudo bash install-vless-tls-ws.sh install -d vpn.example.com --auto

# 查看运行状态、证书与客户端分享链接
sudo bash install-vless-tls-ws.sh status

# 卸载（交互确认）
sudo bash install-vless-tls-ws.sh uninstall

# 卸载（跳过确认）
sudo bash install-vless-tls-ws.sh uninstall -y

# 查看帮助
bash install-vless-tls-ws.sh -h
```

可选环境变量：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `CERT_MIN_DAYS` | `7` | 已有证书剩余有效期不少于该天数时直接复用，不重新申请 |
| `ACME_SERVER` | `letsencrypt` | acme.sh 的 CA 参数，例如 `letsencrypt`、`zerossl` |
| `XRAY_MIRROR` | 空 | Xray 下载镜像前缀，例如 `https://ghfast.top/` |
| `IP_MODE` | `auto` | 网络监听模式：`auto` 自动，`ipv6` 纯 IPv6；命令行可用 `-6` / `--auto` 覆盖 |

## 纯 IPv6 模式说明

适用于只有 IPv6 网络（或无 IPv4 公网地址）的服务器：

- 交互式安装时在“网络监听模式”选择 `2) 纯 IPv6`，或命令行使用 `-6` / `--ipv6`
- 脚本会生成：
  - Nginx：仅 `listen [::]:80;` 与 `listen [::]:443 ssl http2;`
  - Nginx 反向代理：`proxy_pass http://[::1]:内部端口;`
  - Xray 入站：`"listen": "::1"`
- 要求：
  - 域名存在 **AAAA 记录**并指向本机 IPv6 地址（脚本在输入域名及选择纯 IPv6 模式时都会校验）；不支持直接使用 IPv6 字面量作为访问地址
  - 系统已启用 IPv6 且存在 `::1` 回环地址（脚本会自动检查）
  - 云安全组 / 防火墙需放行 IPv6 的 TCP 80、443；安装依赖、下载 Xray、访问 CA 的外网链路也需具备 IPv6 连通性
- 安装信息文件会记录 `IP_MODE=ipv6`，后续重新配置默认沿用该模式；交互式选择 `1` 或执行 `--auto` 可切回自动模式

## 证书复用与防限流说明

1. 申请前先校验 `/etc/vless-tls-ws/certs/fullchain.pem` 与 `key.pem`：证书未过期/剩余不少于 `CERT_MIN_DAYS` 天、SAN 覆盖当前域名、证书与私钥匹配，满足则直接跳过申请。
2. 本地证书不可用时，继续查找 acme.sh 目录与常见证书目录中已有的有效证书，找到则直接部署复用。
3. 只有以上都找不到时才会调用 acme.sh：
   - 若 acme.sh 中存在该域名的历史目录（证书过期或临期），执行 `--renew` 续期而不是 `--issue` 重新签发
   - 否则才使用 `--issue` 新申请
4. 证书申请失败时脚本会中止并回滚 Nginx 配置，不会循环重试。
5. 续期由 acme.sh 的 cron 任务自动完成，并通过 `--install-cert` 的 reloadcmd 重载 Nginx。

## 安装完成后

脚本会输出服务状态、域名、证书有效期、UUID、WS 路径以及完整的 `vless://` 分享链接，例如：

```
vless://<UUID>@vpn.example.com:443?encryption=none&security=tls&sni=vpn.example.com&fp=chrome&alpn=http%2F1.1&type=ws&host=vpn.example.com&path=%2Fws-1a2b3c4d#VLESS-TLS-WS
```

可直接导入 v2rayN / v2rayNG / NekoBox / Shadowrocket / Sing-box 等客户端，或手动填写：

| 参数 | 值 |
| --- | --- |
| 协议 | VLESS |
| 地址 / 端口 | 域名 / 443 |
| UUID | 脚本输出值 |
| 加密 | none |
| 传输 | WebSocket (ws) |
| TLS | 开启，SNI = 域名，ALPN = `http/1.1`，指纹 = chrome |
| Host | 域名 |
| Path | 安装时设置的 WS 路径（默认随机） |

> 说明：分享链接中的 `alpn=http/1.1` 可避免客户端与 Nginx 协商 HTTP/2 后无法进行 WebSocket Upgrade。

## 常用命令与文件

```bash
systemctl status xray-vless-ws nginx     # 查看服务状态
systemctl restart xray-vless-ws          # 重启 Xray
systemctl reload nginx                   # 重载 Nginx
journalctl -u xray-vless-ws -f           # 实时查看 Xray 日志
tail -f /var/log/vless-tls-ws/error.log  # Xray 错误日志
```

| 路径 | 说明 |
| --- | --- |
| `/etc/vless-tls-ws/xray.json` | Xray 配置（权限 600） |
| `/etc/vless-tls-ws/vless-tls-ws.info` | 安装信息（域名、路径、网络模式、UUID 等） |
| `/etc/vless-tls-ws/certs/` | 部署的证书与私钥 |
| `/etc/vless-tls-ws/backups/` | 重新配置时的旧配置备份 |
| `/etc/nginx/conf.d/vless-tls-ws.conf` | Nginx 站点配置 |
| `/var/www/vless-tls-ws/site/index.html` | 默认伪装页面 |
| `/var/www/vless-tls-ws/` | ACME HTTP-01 校验根目录 |
| `/var/log/vless-tls-ws/error.log` | Xray 错误日志 |
| `/var/log/vless-tls-ws-install.log` | 安装/下载日志 |
| `~/.acme.sh/` | acme.sh 程序与证书续期配置 |
| `/etc/systemd/system/xray-vless-ws.service` | Xray systemd 服务 |

## 卸载说明

菜单选择 `5` 或执行 `uninstall` 会：

- 停止并禁用 `xray-vless-ws` 服务，删除其 unit 文件
- 删除 Xray 配置、安装信息与旧配置备份、伪装页面与 ACME 校验目录、日志
- 删除 Nginx 站点配置；若没有其他自定义站点，则停止并禁用 Nginx，同时移除 80/443 防火墙规则
- 删除 Xray 可执行文件（若仍被其他 `xray*.service` 使用则保留）
- 保留已安装的 Nginx 软件包与 acme.sh 程序
- **保留 `/etc/vless-tls-ws/certs/` 中已部署的证书，以及 acme.sh 中该域名的证书与自动续期记录**：重新安装同一域名时会直接复用有效证书，不会再次向 CA 申请
- 如确实需要彻底删除证书，可卸载后手动执行：

```bash
rm -rf /etc/vless-tls-ws/certs
rm -rf ~/.acme.sh/<你的域名> ~/.acme.sh/<你的域名>_ecc
~/.acme.sh/acme.sh --remove -d <你的域名> --ecc || true
```

## 注意事项与排查

- **域名解析**：安装前请确认域名的 A/AAAA 记录已指向本机公网 IP；交互式输入域名后会立即校验解析结果是否包含本机网卡 IP（NAT 云主机自动通过出站公网 IP 兜底比对），未指向本机时会要求重新输入；非交互安装也会在开始前严格校验并中止。纯 IPv6 模式必须配置指向本机 IPv6 地址的 AAAA 记录。
- **纯 IPv6 无法选择模式**：脚本会检查 `/proc/net/if_inet6` 和 `::1` 回环地址；若提示未启用 IPv6，请检查系统内核参数与网卡 IPv6 配置。
- **80/443 被占用**：若 80/443 被其他非 Nginx 程序占用，脚本会中止；若已被其他 Xray（如 `xray.service`）监听 443，也会中止，避免冲突。
- **已有 Nginx 站点**：脚本通过 `server_name` 与 SNI 区分站点，不影响其他域名的 Nginx 配置。
- **与 VLESS-REALITY 共存**：两个方案都会使用 Xray 二进制，但服务名与配置相互独立；443 端口同一时间只能由一个服务监听，安装前需停止另一个方案中占用 443 的服务。
- **证书申请失败**：查看 `/var/log/vless-tls-ws-install.log`，并确认 Let's Encrypt 是否可达、是否触发频率限制。脚本不会自动重复申请。
- **Xray 下载失败**：使用 `XRAY_MIRROR="https://ghfast.top/" bash install-vless-tls-ws.sh install -d 域名` 重试。
- **重新配置**：会复用已有的有效证书与 UUID；若修改了 WS 路径或内部端口，需同步更新客户端配置。

## 文件说明

| 文件 | 说明 |
| --- | --- |
| `install-vless-tls-ws.sh` | 安装 / 管理 / 卸载脚本 |
| `README.md` | 使用说明 |
