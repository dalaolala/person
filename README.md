# 校园日常

课程、停课/调课、记事、学期及作业统一保存到服务端 SQLite，每个用户的数据独立隔离。浏览器只在运行期间持有数据，登录凭证使用 HttpOnly Cookie，不再向浏览器持久化业务数据。

## 注册与管理员后台

登录页点击“没有账号？注册”。账号需为 3～32 位字母、数字、下划线或短横线，大小写不区分；密码需为 12～128 个字符。注册成功后使用新账号登录，每位新用户有独立的空课表及记事、作业、学期设置，注册不能获得管理员权限。

首次创建的账号为管理员。管理员登录后点击“管理后台”，或访问 `/admin.html`，可搜索用户、修改账号、重置密码、停用/启用用户、删除用户及其全部数据。重置密码或停用会立即撤销该用户已有会话；删除不可撤销。管理员账号受保护，不能通过此页面修改或删除。普通用户不能调用管理接口，也不能读取其他用户的业务数据。

升级旧版本后，首次启动自动事务迁移：原个人账号成为管理员，保留原账号、密码和业务数据；旧会话失效，需要重新登录。建议升级前执行一次 `npm run backup`。

## 启动（Node.js 24 或更新版本）

```powershell
npm start
```

访问 http://127.0.0.1:3000 。首次启动会创建个人账号，用户名默认 `admin`，随机密码仅在首次启动的终端显示，请保存。

也可以在首次启动前设置账号密码：

```powershell
$env:ADMIN_USER = 'your-name'
$env:ADMIN_PASSWORD = 'replace-with-a-long-password'
npm start
```

密码为 12～128 个字符，以加盐 scrypt 哈希保存。数据库创建后修改这两个环境变量不会覆盖既有账号。登录有效期为 7 天，退出后会撤销服务端会话。

## 部署

### Docker 一键构建启动（Linux / macOS）

安装 Docker Engine 和 Docker Compose v2 后，在项目目录执行：

```bash
bash install.sh
```

脚本自动构建镜像、后台启动服务并等待健康检查通过。访问 `http://服务器IP:3000`，首次管理员账号和随机密码会显示在日志中。服务器需放行对应端口。脚本不会自动安装或修改系统 Docker。

自定义端口和首次管理员账号（密码 12～128 位）：

```bash
PORT=8080 ADMIN_USER=admin ADMIN_PASSWORD='replace-with-a-long-password' bash install.sh
```

长期配置可在项目目录创建 `.env`（不要提交），写入 `PORT=8080`、`ADMIN_USER=admin` 等变量，每行一项。通过 HTTPS 反向代理部署时设置 `COOKIE_SECURE=true`；仅允许本机访问时设置 `BIND_IP=127.0.0.1`。使用 `.env` 配置端口时，以 `docker compose ps` 显示的实际端口为准。

数据库保存在 Docker 命名卷 `campus-data`，重新构建或 `docker compose down` 后保留；不要执行 `docker compose down -v`，该命令会删除数据卷。容器首次部署使用独立空数据库，不会自动导入项目中已有的 `data` 数据。已有数据库的管理员密码不会被环境变量覆盖。

```bash
docker compose logs -f campus       # 查看日志
docker compose down                 # 停止服务，保留数据
bash install.sh                     # 更新源码后重新构建启动
docker compose exec campus node backup.js # 在容器内生成备份
docker compose cp campus:/app/backups ./docker-backups # 将备份复制到宿主机
```

容器以非 root 用户运行；运行服务无需安装宿主机 Node.js 或 npm 依赖。

- `PORT`：默认 3000。
- `HOST`：默认 `127.0.0.1`；容器或需要监听外部连接时设置 `0.0.0.0`。
- `DATA_DIR`：数据库持久化目录，默认项目下的 `data`。容器部署须挂载持久化卷。
- `COOKIE_SECURE=true`：通过 HTTPS 对外部署时启用；本地 HTTP 不启用。

前端和 API 由同一服务提供。对外部署时使用 HTTPS 反向代理，保留原始 Host，不要直接公开数据库目录。不能再通过双击 HTML 或纯静态托管运行。

## Nginx 反向代理与 HTTPS

以下示例适用于 **Nginx 安装在 Docker 宿主机上**，通过 `https://campus.example.com` 访问应用。先将域名解析到服务器 IP，安装 Nginx，并准备该域名的有效 TLS 证书。将示例中的域名、证书路径替换为实际值。公网开放 80、443 端口即可。

在项目目录的 `.env` 中配置（保留已有的其他配置）：

```dotenv
BIND_IP=127.0.0.1
PORT=3000
COOKIE_SECURE=true
```

执行 `bash install.sh` 应用配置。这样应用端口仅绑定宿主机回环地址；浏览器统一使用 HTTPS 域名访问，`Secure` 登录 Cookie 不会通过普通 HTTP 发送。

将以下配置保存为 `/etc/nginx/conf.d/campus.conf`。证书文件必须已经存在，否则 Nginx 配置检查无法通过：

```nginx
server {
    listen 80;
    server_name campus.example.com;
    return 301 https://campus.example.com$request_uri;
}

server {
    listen 443 ssl;
    server_name campus.example.com;

    ssl_certificate /etc/letsencrypt/live/campus.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/campus.example.com/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    client_max_body_size 5m;

    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_connect_timeout 10s;
        proxy_read_timeout 60s;
    }
}
```

前端与 `/api/` 使用同一个代理入口；不要单独设置静态站点目录，也不要缓存 API 响应。应用会校验请求 Origin 与 Host 是否一致，必须保留 `Host`，否则登录、注册或保存可能返回 403。示例使用域名根路径部署，不支持直接照搬为 `/campus/` 子路径。

检查并重载配置（适用于 systemd 系统）：

```bash
sudo nginx -t
sudo systemctl reload nginx
curl -I https://campus.example.com/
```

在浏览器访问 `https://campus.example.com`，检查登录、刷新后登录状态以及课程保存。证书需要配置自动续期；续期后应重载 Nginx。

如果 Nginx 也运行在容器中，`127.0.0.1` 指向 Nginx 容器自身。应将两个服务加入同一 Docker 网络，并使用 `proxy_pass http://campus:3000;`；此时可以删除应用的 `ports` 映射，由 Nginx 对外发布 80、443。应用仍需设置 `COOKIE_SECURE=true`，保留上述代理请求头。

常见问题：502 时检查 `docker compose ps`、`docker compose logs campus` 以及上游端口；登录后立即失效时确认使用 HTTPS 且 Cookie 未被浏览器拦截；403 时检查代理是否保留原始 Host。

## 数据与导入

打开页面先从服务器加载；保存成功才更新界面。失败保留表单并提示错误；两个页面修改同一版本时，后提交者收到冲突提示，须保留填写内容并刷新后重试。

登录后可选择“导入原浏览器数据”，仅空服务器账号允许导入。必须在旧数据所在的同一浏览器、同一源地址下操作；不同端口/域名的浏览器存储无法直接读取。导入成功后可选择清除旧数据，不会自动删除。

## 备份与恢复

```powershell
npm run backup
```

通过 SQLite 在线备份生成一致性快照到 `backups`；`BACKUP_DIR` 可指定其他目录。建议使用 Windows 任务计划程序或 cron 每天执行，并复制备份到独立磁盘或远程存储。备份含账号及会话信息，应限制访问。

恢复时先停止服务，将所选快照复制为 `DATA_DIR/campus.sqlite`；移开原数据库及同名 `-wal`、`-shm` 文件后再恢复，避免混用旧日志。保留原文件以便回滚，然后重新启动。

## 检查

```powershell
npm test
npm run test:ui
```

接口测试使用独立临时数据库，验证登录、权限、保存、版本冲突、重启持久化和备份。

界面测试需先执行 `npm install`。Windows 自动使用已安装的 Edge 或 Chrome，也可通过 `BROWSER_PATH` 指定浏览器程序；其他环境可先运行 `npx playwright install chromium`。界面测试使用独立临时数据库，覆盖登录、课程、记事、学期、作业、停课、刷新恢复及保存失败时保留填写内容。
