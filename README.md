# dsh-workbuddy

在 DeepSeek Harness（DSH）里使用本地 WorkBuddy 网关时，显示**剩余积分**与**每轮消耗积分**，并附带一个轻量的 Windows 服务管理窗口和局域网代理。

仓库包含三个部分：

- **DSH 客户端插件**（仓库根目录，包名 `dsh-workbuddy-credits`）：会话顶部积分徽章、每轮回答尾部积分消耗。
- **积分代理**（`proxy/proxy.mjs`）：位于 DSH 与 WorkBuddy 网关之间，记录每次聊天请求的积分用量，并提供积分查询接口。
- **服务管理窗口**（`proxy/WorkBuddyManager.ps1`）：手动启动/停止本地网关和积分代理，可最小化到系统托盘。

> WorkBuddy 网关本体（[workbuddy2api-panel](https://github.com/yreidev/workbuddy2api-panel)，`wb2api.exe`）不包含在本仓库中。本仓库的代理与管理窗口会调用你本地已安装的网关。

## 架构

```text
DSH 模型请求（workbuddy/*）
  → http://127.0.0.1:7864  workbuddy-credit-proxy（proxy/proxy.mjs，记录积分）
  → http://127.0.0.1:7863  wb2api.exe（workbuddy-gateway，注入 WorkBuddy 登录态）
  → WorkBuddy 云端

DSH 积分插件
  → GET http://127.0.0.1:7864/credits/status
  → GET http://127.0.0.1:7864/credits/requests?since=<turn.start.time>&until=<turn.end.time>
```

## 功能

- 会话页顶部：`剩余 <n> 积分`，每 10 秒刷新一次；悬停可看分账户余额和今日消耗
- 每轮回答尾部：`本轮 <n> 积分`，按该轮起止时间汇总代理记录；悬停可看调用次数、模型与 token 用量
- 代理离线时：顶部显示 `WorkBuddy 积分离线`，点击可立即重试；代理恢复后自动恢复显示
- 管理窗口：显示网关与代理状态、PID、剩余积分、今日消耗；**启动全部 / 停止全部 / 刷新状态**；最小化到系统托盘；手动刷新，不做后台轮询；不设置开机自启
- 管理窗口关闭后服务继续运行；Windows 输入法在管理窗口内禁用，避免弹出输入法候选框
- 代理只记录模型名、token 用量、积分与时间等元数据，不记录 prompt/回答正文

## 环境要求

- Windows 10/11
- Node.js 22 或更新版本（代理与构建需要）
- DSH Desktop `0.4.0-rc.1` 或更新版本（已验证 `0.4.0-rc.1`）
- 本地已安装并配置好的 `workbuddy2api-panel` 网关（`wb2api.exe` + `config.json`）
- 已登录 WorkBuddy 桌面客户端，并把账号导入网关（见网关自身文档）
- Windows PowerShell 5.1（管理窗口与快捷方式安装脚本）

## 目录结构

```text
dsh-workbuddy/
├─ index.js                 # DSH 插件宿主入口（Cordis 插件）
├─ src/client.jsx           # 客户端 UI 源码
├─ lib/client.js            # 已构建的浏览器产物，DSH 直接加载
├─ build.mjs                # esbuild 打包脚本
├─ cordis.patch.yml         # 插件挂载补丁
├─ tests/test.mjs           # 离线打包/注册校验 + 可选实时代理校验
├─ proxy/
│  ├─ proxy.mjs             # 积分代理（127.0.0.1:7864）
│  ├─ WorkBuddyManager.ps1  # 服务管理窗口 / CLI
│  ├─ install-shortcut.ps1  # 创建桌面快捷方式
│  └─ README.md             # 代理与管理窗口详细说明
├─ README.md
├─ LICENSE                  # MIT
└─ .gitignore
```

## 安装 DSH 插件

DSH 的 `dsh plugin` 命令需要带上 profile；Desktop 使用 `desktop` profile。

```powershell
# 把下面的路径换成你的 DSH 安装目录
$cli = "<DSH_INSTALL>\resources\runtime\cli\bin\dsh.cmd"

# 方式 A：从 GitHub 通过 SSH 安装（推荐，已在本机验证）
& $cli plugin --profile desktop add "git+ssh://git@github.com/rain-Qing/dsh-workbuddy.git"

# 方式 B：克隆后以本地链接方式安装（开发/修改源码时使用）
git clone git@github.com:rain-Qing/dsh-workbuddy.git
& $cli plugin --profile desktop add "link:<你的仓库路径>/dsh-workbuddy"
```

如果 DSH 没有立刻显示新界面，执行一次 `remove` 再 `add`，或刷新 DSH 窗口 / 重启 DSH：

```powershell
& $cli plugin --profile desktop remove dsh-workbuddy-credits
& $cli plugin --profile desktop add "link:<你的仓库路径>/dsh-workbuddy"
```

插件会挂载到 `conversation.session.header.utilities`（顶部）和 `conversation.chat.turnTail`（每轮尾部）。如果顶部没有显示积分，确认代理（7864）和网关（7863）都在运行，且 DSH 的模型请求指向 `http://127.0.0.1:7864/v1`。

## 配置本地网关和代理

1. 安装并启动 `workbuddy2api-panel` 网关（默认 `127.0.0.1:7863`），准备好它的 `config.json`、`api_key` 和账号登录态。
2. 让本仓库能够找到网关：默认查找**与本仓库同级的** `workbuddy-gateway` 目录，例如：

   ```text
   D:\plugins\dsh-workbuddy\
   D:\plugins\workbuddy-gateway\        # 网关目录
   ```

   也可以显式指定：

   ```powershell
   # 代理读取网关配置（proxy.mjs 启动时生效）
   $env:WB_GATEWAY_CONFIG = "D:\path\to\workbuddy-gateway\config.json"

   # 管理窗口启动网关时使用
   $env:WB_GATEWAY_DIR = "D:\path\to\workbuddy-gateway"
   ```

3. 在 DSH profile 的 `cordis.patch.yml` 中，把 WorkBuddy provider 的 `baseURL` 指向代理：

   ```yaml
   - insert:
       - id: llm-pi-ai-workbuddy
         name: '@deepseek-ai/dsh-llm-pi-ai/provider'
         config:
           provider: workbuddy
           displayName: WorkBuddy
           apiKeyEnv: WORKBUDDY_GATEWAY_API_KEY
           api: openai-completions
           baseURL: http://127.0.0.1:7864/v1
           models:
             - id: 'cn:deepseek-v4.1-flash'
               name: DeepSeek V4.1 Flash
               contextWindow: 1000000
               maxTokens: 65536
               input: [ text, image ]
   ```

4. 将网关的 `api_key` 写入 DSH 的凭据文件（`~/.dsh/.credentials.yaml` 的 `WORKBUDDY_GATEWAY_API_KEY`），不要把 `config.json` 提交到 Git。

代理只监听 `127.0.0.1:7864`，会从网关配置读取 `api_key` 并自动加 `Authorization: Bearer ...` 头，DSH 侧不需要直接接触 WorkBuddy token。

## 桌面快捷方式与服务管理

在仓库根目录运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\proxy\install-shortcut.ps1
# 如果网关不在仓库同级目录，可追加：
# -GatewayDir "D:\path\to\workbuddy-gateway"
```

脚本会在当前用户桌面创建 `WorkBuddy 服务管理.lnk`。双击打开窗口：

- 显示网关（7863）与积分代理（7864）的状态、PID、剩余积分、今日消耗
- **启动全部**：先启动网关并等待健康检查，再启动代理
- **停止全部**：先停止代理，再停止网关
- **刷新状态**：手动刷新（没有后台定时刷新）
- 最小化按钮：收起到系统托盘，服务不停；双击或右键托盘图标可恢复窗口、刷新状态或退出管理窗口（退出管理窗口也不会停止服务）
- 不设置开机自启

命令行方式：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\proxy\WorkBuddyManager.ps1 -Status
powershell -NoProfile -ExecutionPolicy Bypass -File .\proxy\WorkBuddyManager.ps1 -Start
powershell -NoProfile -ExecutionPolicy Bypass -File .\proxy\WorkBuddyManager.ps1 -Stop
```

> 启动网关前请先**完全退出 WorkBuddy 桌面客户端**，避免两个客户端同时刷新同一份登录态。若检测到桌面客户端正在运行，管理窗口会拒绝启动并给出提示。

## 接口

代理仅监听本机回环地址，无需鉴权：

- `GET /health` → `{ ok, upstream }`
- `GET /credits/status` → 汇总剩余积分、总积分、即将过期积分、分账户明细、今日消耗
- `GET /credits/requests?since=<ms>&until=<ms>` → 指定时间区间内的请求记录与汇总
- `POST /credits/reset` → 清空代理内存/磁盘中的请求记录

`proxy/data/credits.json` 由代理自动生成，最多保留 5000 条请求记录；`.gitignore` 已排除该目录。状态接口包含本地账号昵称/UID 与模型用量，仅用于本机界面显示。

## 开发与测试

```powershell
npm install --no-audit --no-fund
npm run build        # 修改 src/client.jsx 后重新生成 lib/client.js
npm test             # 离线校验打包产物、槽位注册；代理在线时追加实时接口检查
node --check proxy/proxy.mjs
```

`npm test` 在代理不可达时会跳过实时检查，不会导致失败。修改 `proxy/WorkBuddyManager.ps1` 后，请用 Windows PowerShell 5.1 做语法检查；脚本中的中文依赖 UTF-8 BOM。

## 排查

| 现象 | 检查 |
| --- | --- |
| 顶部显示 `WorkBuddy 积分离线` | 代理 7864 是否运行；`Invoke-WebRequest http://127.0.0.1:7864/health` |
| 顶部有余额，但每轮不显示积分 | 该轮是否经过了 7864 代理；查看 `/credits/requests?since=0` 是否有记录 |
| 网关启动失败 | 是否还有 WorkBuddy 桌面客户端在运行；`wb2api.exe` 与 `config.json` 是否在网关目录 |
| 积分没有更新 | 管理窗口点“刷新状态”；DSH 顶部徽章每 10 秒自动轮询 |
| 模型请求失败 | 检查 DSH provider 的 `baseURL` 是否仍为 `http://127.0.0.1:7864/v1`；查看 `proxy/proxy.err.log` |

## 许可证与致谢

- 本仓库代码采用 [MIT License](LICENSE)。
- 网关 [workbuddy2api-panel](https://github.com/yreidev/workbuddy2api-panel) 为独立项目，遵循其自身许可证。
- 早期 ACP 委派插件位于独立仓库 [dsh-workbuddy-acp](https://github.com/rain-Qing/dsh-workbuddy-acp)（LGPL-3.0），与本仓库的主模型网关积分方案相互独立。
