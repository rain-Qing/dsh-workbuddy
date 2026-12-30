# 积分代理与服务管理

本目录包含 `workbuddy-credit-proxy`：一个位于 DSH 与 WorkBuddy 网关之间的本机 HTTP 代理，以及管理网关/代理的 Windows 窗口脚本。

```text
DSH → 127.0.0.1:7864（proxy.mjs）→ 127.0.0.1:7863（wb2api 网关）→ WorkBuddy
```

## 文件

- `proxy.mjs`：纯 Node ESM、无第三方依赖，负责转发 `/v1/*` 并在 `/v1/chat/completions` 的响应 usage 中提取积分、token、模型，记录到 `data/credits.json`。
- `WorkBuddyManager.ps1`：WinForms 管理窗口，也可通过 `-Status/-Start/-Stop` 作为命令行工具。
- `install-shortcut.ps1`：在当前用户桌面创建 `WorkBuddy 服务管理.lnk`。
- `data/`、`*.log`、`config.json`：运行时生成，已在 `.gitignore` 中排除。

## 查找网关

`proxy.mjs` 按以下顺序查找网关的 `config.json`：

1. 环境变量 `WB_GATEWAY_CONFIG`
2. `proxy/config.json`
3. 仓库同级目录：`../../workbuddy-gateway/config.json`
4. 仓库内：`../workbuddy-gateway/config.json`

`WorkBuddyManager.ps1` 按以下顺序确定网关目录：

1. 参数 `-GatewayDir <路径>`
2. 环境变量 `WB_GATEWAY_DIR`
3. 仓库同级目录 `../workbuddy-gateway`（相对于仓库根目录的上一级）

网关需要已经安装好的 `wb2api.exe` 与 `config.json`；本仓库不包含网关本体。

## 手动启停

桌面快捷方式运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-shortcut.ps1
```

命令行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\WorkBuddyManager.ps1 -Status
powershell -NoProfile -ExecutionPolicy Bypass -File .\WorkBuddyManager.ps1 -Start
powershell -NoProfile -ExecutionPolicy Bypass -File .\WorkBuddyManager.ps1 -Stop
```

`-Start` 先检查 WorkBuddy 桌面客户端是否在运行，再启动网关并等待健康检查，最后启动代理；`-Stop` 先停代理再停网关。管理窗口启动后不设置开机自启，状态只在窗口打开、恢复、点击“刷新状态”或执行启停后更新。关闭管理窗口不会停止服务。

## 代理接口

仅监听 `127.0.0.1:7864`，CORS 开放以便 DSH 客户端页面读取：

- `GET /health`
- `GET /credits/status`：剩余积分、总积分、即将过期、账户明细、今日消耗
- `GET /credits/requests?since=<ms>&until=<ms>`：按请求结束时间过滤
- `POST /credits/reset`：清空请求记录

代理从网关配置读取 `api_key` 并注入上游请求，不在自身接口中返回密钥，也不记录 prompt 正文。`data/credits.json` 最多保留 5000 条记录，写入前经过 500ms 防抖。

## 安全注意

- 不要把网关目录的 `config.json`、`auths/`、`wb2api.exe`、登录态文件或代理的 `data/` 复制进本仓库。
- `/credits/status` 返回的账号昵称、UID、模型名仅用于本机界面显示，不要暴露到公网。
- 必须先退出 WorkBuddy 桌面客户端再让管理窗口启动网关，避免两个客户端争用/刷新同一登录态。
- DSH profile 中的 WorkBuddy provider 的 `baseURL` 应设为 `http://127.0.0.1:7864/v1`。
