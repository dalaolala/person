# VLESS + REALITY 一键安装脚本

适用于 Linux（systemd）的 Xray-core **VLESS + REALITY**（TCP + XTLS-Vision）一键安装、管理与卸载脚本，无需手动配置，安装完成后直接输出可导入客户端的 `vless://` 分享链接。

## 特性

- 一键安装：自动安装依赖并下载安装 Xray-core（支持多下载源自动回退），生成 UUID / x25519 密钥 / ShortId，写入并校验配置
- IPv4 / IPv6 双栈支持：自动检测对外连接地址（纯 IPv6 主机或 IPv4 走 WARP 时自动使用本机全局 IPv6），生成符合规范的 IPv6 分享链接
- 交互式菜单：安装/重新配置、查看配置与链接、服务管理、卸载
- 自动注册 systemd 服务并设置开机自启
- 自动放行 ufw / firewalld 端口
- 完整卸载：停止禁用服务、清理二进制与配置、移除防火墙规则
- 纯 bash + curl/openssl，无其他额外依赖

## 一键下载与安装

> 需要 root 权限，且系统使用 systemd。

### 方式一：curl 一键运行（推荐）

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dalaolala/person/main/vless-reality/install-vless-reality.sh)
```

### 方式二：下载后运行

```bash
curl -fsSL -o install-vless-reality.sh \
  https://raw.githubusercontent.com/dalaolala/person/main/vless-reality/install-vless-reality.sh
chmod +x install-vless-reality.sh
sudo bash install-vless-reality.sh
```

### 方式三：wget

```bash
wget -qO install-vless-reality.sh \
  https://raw.githubusercontent.com/dalaolala/person/main/vless-reality/install-vless-reality.sh
sudo bash install-vless-reality.sh
```

> 提示：`raw.githubusercontent.com` 有 CDN 缓存，若执行后拿到的仍是旧版脚本（菜单标题不带版本号），可在链接后加时间戳绕过缓存：
>
> ```bash
> bash <(curl -fsSL "https://raw.githubusercontent.com/dalaolala/person/main/vless-reality/install-vless-reality.sh?t=$(date +%s)")
> ```

执行后进入交互式菜单：

```
================ VLESS-REALITY 管理菜单 ================
  1) 安装 / 重新配置 (VLESS + REALITY)
  2) 查看配置与客户端链接
  3) 服务管理 (启动/停止/重启/日志)
  4) 卸载
  0) 退出
```

选择 `1`，按提示输入端口，然后从三个 REALITY 伪装域名（SNI）候选中选择或手动输入（直接回车使用默认）：

```
请选择 REALITY 伪装域名 (SNI)：
  1) www.apple.com
  2) www.yahoo.com
  3) www.samsung.com
  4) 手动输入其他域名
```

确认参数后即可开始安装。

## 非交互用法

```bash
# 使用默认参数安装（端口 443，SNI www.apple.com）
sudo bash install-vless-reality.sh install

# 自定义端口与 SNI（可用候选：www.apple.com / www.yahoo.com / www.samsung.com）
sudo bash install-vless-reality.sh install -p 8443 -s www.apple.com

# 手动指定对外连接地址（IPv4 / IPv6 / 域名均可，IPv6 无需写方括号）
sudo bash install-vless-reality.sh install -p 34444 -a 2a0f:1cc5:401:64::a

# 查看运行状态与客户端分享链接
sudo bash install-vless-reality.sh status

# 卸载（交互确认）
sudo bash install-vless-reality.sh uninstall

# 卸载（跳过确认）
sudo bash install-vless-reality.sh uninstall -y

# 查看帮助
bash install-vless-reality.sh -h
```

## 安装完成后

脚本会输出服务器地址、端口、UUID、SNI、PublicKey、ShortId 以及完整分享链接，例如：

```
vless://<UUID>@<IP>:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.apple.com&fp=chrome&pbk=<PUBLIC_KEY>&sid=<SHORT_ID>&spx=%2F&type=tcp&headerType=none#VLESS-Reality
```

将该链接导入 v2rayN / NekoBox / v2rayNG / Sing-box 等支持 REALITY 的客户端即可使用，客户端参数需与输出保持一致：

| 参数 | 值 |
| --- | --- |
| 协议 | VLESS |
| 传输 | TCP |
| 加密 | none |
| 流控 Flow | xtls-rprx-vision |
| 安全 | reality |
| SNI | 安装时选择的伪装域名（默认 `www.apple.com`，交互可选 `www.apple.com` / `www.yahoo.com` / `www.samsung.com` 或自定义） |
| 指纹 fp | chrome |
| PublicKey (pbk) | 脚本输出值 |
| ShortId (sid) | 脚本输出值 |

## 常用命令

```bash
systemctl status xray      # 查看服务状态
systemctl restart xray     # 重启服务
journalctl -u xray -f      # 实时查看日志
```

配置文件：`/usr/local/etc/xray/config.json`
安装信息：`/usr/local/etc/xray/vless-reality.info`

## 下载失败 / 网络受限排查

脚本下载 Xray-core 时会自动依次尝试 GitHub 直连与多个加速镜像，并把详细下载过程记录到 `/var/log/vless-reality-install.log`。

如果全部源都失败，可指定自己的镜像前缀（会把镜像拼在 GitHub 下载链接之前）：

```bash
XRAY_MIRROR="https://ghfast.top/" bash install-vless-reality.sh install
```

也可以手动下载对应架构的压缩包（如 `Xray-linux-64.zip`），上传到服务器后放到 `/usr/local/bin/xray`：

```bash
mkdir -p /tmp/xray-pkg
unzip -o Xray-linux-64.zip -d /tmp/xray-pkg
install -m 755 /tmp/xray-pkg/xray /usr/local/bin/xray
# 然后再执行脚本的「安装 / 重新配置」，脚本会检测到已安装的 xray 并继续
```

下载日志查看：`tail -n 50 /var/log/vless-reality-install.log`

## 常见问题

### 启动失败：open /usr/local/etc/xray/config.json: permission denied

旧版/官方安装方式创建的 systemd 服务以 `nobody` 用户运行，而配置文件权限为 `600`（仅 root 可读），导致服务无法读取配置。
重新执行最新版脚本的「安装 / 重新配置」即可自动修复：脚本会清理其它位置的旧 xray unit，并重新写入以 `root` 运行的服务文件后重启。

### 服务器只有 IPv6 / 默认出口走了 WARP，链接里的地址不对

- 脚本会优先使用本机网卡上的公网 IPv4，其次使用本机全局 IPv6（自动忽略 `lo`、`warp`、`docker`、`tun` 等虚拟接口的地址）；仅当本机只有内网 IPv4（NAT 云主机）时才通过外部接口查询公网 IPv4。
- xray 默认监听 `::`（双栈，同时接受 IPv4 与 IPv6 连接），`bindv6only=1` 的系统会自动同时监听 `0.0.0.0` 与 `::`。
- 安装时会显示检测到的地址并允许直接回车确认或手动输入；也可用 `-a` 参数指定：`install -p 34444 -a 2a0f:1cc5:401:64::a`。
- 分享链接中的 IPv6 地址会自动加方括号，例如 `vless://uuid@[2a0f:1cc5:401:64::a]:34444?...`，可直接导入客户端。
- 若需修改已安装配置的地址，重新执行「安装 / 重新配置」或在提示处填写地址即可。

### 执行后输出和文档不一致 / 仍是旧版行为

说明拿到的是 CDN 缓存的旧脚本，请使用上面的带 `?t=$(date +%s)` 的命令重新下载执行。菜单标题会显示脚本版本号（如 `v1.3.0`）。

## 注意事项

- 云服务器需在安全组 / 控制台防火墙中放行对应 TCP 端口。
- 443 端口如被 Nginx/Caddy 等占用，请先停止占用进程或改用其他端口（如 8443）。
- 若系统没有 `unzip`，脚本会尝试自动安装；如仍缺失请手动安装后重试。
- 重新安装会生成新的 UUID 与密钥并覆盖原配置，旧客户端链接将失效（原配置会自动备份为 `config.json.bak.*`）。
- 卸载会删除 Xray 二进制、配置与备份文件，操作不可恢复。

## 文件说明

| 文件 | 说明 |
| --- | --- |
| `install-vless-reality.sh` | 安装 / 管理 / 卸载脚本 |
| `README.md` | 使用说明 |
