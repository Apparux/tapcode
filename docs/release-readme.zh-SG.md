<div align="center">

<img src="assets/logo.svg" width="76" height="76" alt="Tap Code Logo">

# Tap Code

**一处运行，全端接力 · 自托管的原生 AI CLI 与多机工程执行工作台**

<p>
  <a href="https://github.com/tapaixx/Tap-Code/releases"><img src="https://img.shields.io/github/v/release/tapaixx/Tap-Code?include_prereleases&style=flat-square&logo=github&label=Release&color=1f6feb" alt="Latest Release"></a>
  <a href="https://github.com/tapaixx/Tap-Code/releases"><img src="https://img.shields.io/github/downloads/tapaixx/Tap-Code/total?style=flat-square&logo=github&label=Downloads&color=238636" alt="Total Downloads"></a>
  <a href="https://github.com/tapaixx/Tap-Code/stargazers"><img src="https://img.shields.io/github/stars/tapaixx/Tap-Code?style=flat-square&logo=github&label=Stars&color=e3b341" alt="GitHub Stars"></a>
  <img src="https://img.shields.io/badge/Tap_Code_Core-Rust_%C2%B7_Axum_%C2%B7_SQLite-dea584?style=flat-square&logo=rust&logoColor=white" alt="Tap Code Core">
  <img src="https://img.shields.io/badge/Tap_Code-Flutter_Multi--Platform-02569B?style=flat-square&logo=flutter&logoColor=white" alt="Tap Code Client">
</p>

<p>
  <a href="#macosapple-芯片"><img src="https://img.shields.io/badge/macOS-Apple_Silicon-0e1218?style=flat-square&logo=apple&logoColor=white" alt="macOS Apple Silicon"></a>
  <a href="#windows64-位-x64"><img src="https://img.shields.io/badge/Windows-x64-0078D4?style=flat-square&logo=windows&logoColor=white" alt="Windows x64"></a>
  <a href="#linux服务器vps-或开发机"><img src="https://img.shields.io/badge/Linux-x64-FCC624?style=flat-square&logo=linux&logoColor=black" alt="Linux x64"></a>
  <a href="#iphone-与-ipad"><img src="https://img.shields.io/badge/iOS-Web_App_%C2%B7_IPA-151a22?style=flat-square&logo=apple&logoColor=white" alt="iOS"></a>
  <a href="#android"><img src="https://img.shields.io/badge/Android-ARM64-3DDC84?style=flat-square&logo=android&logoColor=black" alt="Android ARM64"></a>
  <a href="#下载与各系统安装"><img src="https://img.shields.io/badge/Web-Self--Hosted-388bfd?style=flat-square&logo=googlechrome&logoColor=white" alt="Self-Hosted Web"></a>
  <img src="https://img.shields.io/badge/Native_AI_CLI-Claude_Code_%C2%B7_Codex_%C2%B7_Antigravity-79c0ff?style=flat-square&labelColor=0e1218" alt="Native AI CLIs">
</p>

<p>
  <a href="#项目简介">项目简介</a> ·
  <a href="#下载与各系统安装">下载与各系统安装</a> ·
  <a href="#核心特性">核心特性</a> ·
  <a href="#界面预览">界面预览</a> ·
  <a href="#同类方案对比">同类方案对比</a> ·
  <a href="#系统架构">系统架构</a> ·
  <a href="#使用指南">使用指南</a> ·
  <a href="#更新故障恢复与卸载">更新与卸载</a> ·
  <a href="#命令参考">命令参考</a> ·
  <a href="#源代码结构">源代码结构</a> ·
  <a href="https://github.com/tapaixx/Tap-Code/releases">Releases 下载</a>
</p>

</div>

<img src="assets/promo-hero-banner.png" alt="Tap Code 原生 AI 工程工作台总览：桌面三栏工作台、移动端内联权限审批与双排实体终端键帽" width="100%">

---

## 项目简介

**Tap Code** 将机器上已安装并登录的 **Claude Code**、**Codex** 与 **Antigravity CLI（`agy`）** 接入同一套自托管工作台。代码、CLI 进程与会话记录保留在执行机器本地；开发者可在电脑发起任务、在手机审批权限或补充指令、再回到终端审阅差异，也可将本机项目授权给远端算力机器构建测试，校验无冲突后自动写回本机。

- **跨设备无缝接力**：结构化工程对话与全彩原生终端随时切换；独立的 `hold` 守护进程持有终端 PTY，浏览器关闭、网络切换或兼容内核升级期间 CLI 持续运行。
- **本地项目，远端算力**：主工作区留在个人电脑，按项目单向授权给远端 Linux／Mac／Windows 机器克隆副本执行高负载任务；任务完成与代码写回状态明确分离。
- **多 Agent 并行协作与流程管控**：支持多工作树（Worktree）并行竞优、跨 CLI 只读交叉代码审查，以及由统筹会话调度多成员推进需求流程图与方案／退回关卡。

> [!NOTE]
> **零侵入原生直连原则**：Tap Code 不提供模型订阅，直接调用执行机器上原有的官方 CLI，**不修改二进制文件、不拦截模型 API 请求、不注入隐藏系统提示词**。既有订阅额度、`CLAUDE.md`／`AGENTS.md`、MCP 服务、Skills、Hooks 与本地编译工具链均原样生效。

---

## 下载与各系统安装

### 先分清：下载客户端还是安装执行内核？

Tap Code 由两个独立组件配合工作，**按机器承担的角色区分**：

- **客户端（`Tap Code`，Releases 标签以 `app-` 开头）**：安装在**你手头用来看界面、发消息、批权限的电脑或手机**上（提供 Windows、macOS、Android、iOS 原生客户端与网页客户端）。
- **执行内核（`Tap Code Core`，Releases 标签以 `core-` 开头）**：安装在**存放项目代码、并且已登录 Claude Code / Codex / Antigravity 的电脑或服务器**上（支持 Linux x64、macOS Apple 芯片、Windows x64）。

> [!IMPORTANT]
> **绝大多数用户无需手动下载 `tap-code-kernel-*` 内核压缩包：**
> 1. **Mac 与 Windows 个人电脑**：只需下载桌面客户端（`.dmg` 或 `-setup.exe`）。若要在该电脑本机运行 CLI，打开客户端点击「本机执行内核」即可在应用内自动下载并安装内核；若仅连接远程 Linux 服务器，本机无需安装执行内核。
> 2. **Linux 服务器 / VPS**：只需在终端运行一行 `install.sh` 命令，脚本自动同时下载并部署「执行内核 + 网页客户端」。
> 3. **iPhone / iPad / Android 手机**：手机端只能运行客户端（或直接通过手机浏览器访问），**手机不能安装或运行执行内核**。
> 4. **Releases 页面选包提示**：[GitHub Releases](https://github.com/tapaixx/Tap-Code/releases) 按发布时间混排 `Tap Code (app-*)` 与 `Tap Code Core (core-*)`。手动下载桌面或手机安装包时，请认准标题与标签以 **`app-`** 开头的最新版本（当前阶段发布预览版，标签为 `app-pre-*`）。

#### 30 秒安装选型表

| 你的使用场景 | 代码所在机器装什么 | 你手头操作的设备装什么 | 对应章节 |
| :--- | :--- | :--- | :--- |
| **只在自己的 Mac 上用（可配手机远程看）** | 打开 Mac 客户端一键安装「本机执行内核」 | 下载 **Mac 客户端（`.dmg`）** | [macOS 步骤](#macosapple-芯片) |
| **只在自己的 Windows 电脑上用（可配手机远程看）** | 打开 Windows 客户端一键安装「本机执行内核」 | 下载 **Windows 客户端（`-setup.exe`）** | [Windows 步骤](#windows64-位-x64) |
| **代码在 Linux 服务器 / VPS，用电脑或手机连** | 在 Linux 运行 **`install.sh` 一键脚本** | 电脑／手机直接开**浏览器**，或装桌面／手机客户端连接 | [Linux 步骤](#linux服务器vps-或开发机) |
| **主项目在 Mac / Windows，算力在远程 Linux** | 本机客户端装「本机执行内核」＋远程 Linux 跑 `install.sh` | 本机用 **Mac / Windows 客户端**（添加一次远程服务器） | [本地项目，远程执行](#5-多服务器连接与本地项目远程执行) |
| **代码在已部署好的服务器，用 iPhone / iPad 接力** | （连接已运行的电脑或服务器） | **Safari 添加到主屏幕**（免签名含推送）或 **SideStore / AltStore 装 IPA** | [iPhone 与 iPad 步骤](#iphone-与-ipad) |
| **代码在已部署好的服务器，用 Android 手机接力** | （连接已运行的电脑或服务器） | 下载 **Android 客户端（`.apk`）** 或直接用手机浏览器 | [Android 步骤](#android) |

> **预览版频道说明：** 当前公开仓库处于预览版阶段（`app-pre-*`／`core-pre-*`），下方命令行脚本均带有 `--preview`（Windows 为 `-Preview`）；正式版发布后可省略。未加 `--preview` 而正式版尚未发布时，安装脚本提示「尚未发布正式版。如需安装预览版，请加 --preview。」并返回退出码 `1`，本机不做任何更改。

### 版本线与安装包对照

公开仓库分为**客户端**（`Tap Code`，标签 `app-pre-<版本>`／`app-<版本>`）与**执行内核**（`Tap Code Core`，标签 `core-pre-<版本>`／`core-<版本>`）两条独立版本线，所有附件均附带同名 `.sha256` 校验文件：

#### 1. 客户端安装包（`Tap Code`，标签 `app-pre-<版本>`／`app-<版本>`）—— 桌面与手机用户下载此处

| 适用设备 | 发布包文件名 | 安装说明 |
| :--- | :--- | :--- |
| **Windows 桌面版**（Windows 10/11 x64） | `Tap-Code-<版本>-windows-x64-setup.exe` | **推荐**。当前用户安装，无需管理员权限，支持应用内自动更新与一键安装本机执行内核；首次运行若遇 SmartScreen 提示，选择「更多信息 → 仍要运行」。另附便携版 `Tap-Code-<版本>-windows-x64-unsigned.zip`（解压即用，不支持应用内自动更新） |
| **macOS 桌面版**（Apple 芯片，macOS 12+） | `Tap-Code-<版本>-macos-unsigned.dmg` | 打开后将「Tap Code」拖入「应用程序」，支持应用内自动更新与一键安装本机执行内核；未经 Apple 公证，首次打开按下方 macOS 步骤放行 |
| **Android 客户端**（64 位 ARM，Android 9+） | `Tap-Code-<版本>-android-arm64.apk` | 已使用固定发布密钥签名，直接在手机上打开安装，支持应用内覆盖更新 |
| **iPhone / iPad 客户端**（iOS / iPadOS） | `Tap-Code-<版本>-ios-unsigned.ipa` | 未签名 IPA，可在 SideStore／AltStore 中添加预览版订阅源 `ios-source-preview.json` 自动签名更新，或用自有证书签名安装；亦可免安装直接使用 Safari 主屏幕网页 App |
| **独立网页客户端资源** | `Tap-Code-<版本>-web.tar.gz` | **无需手动下载**。Linux 运行 `install.sh` 时自动随同部署并在设置内独立热更新；Mac 与 Windows 桌面客户端已内置此网页资源 |

#### 2. 执行内核部署包（`Tap Code Core`，标签 `core-pre-<版本>`／`core-<版本>`）—— 由脚本或桌面客户端自动获取

执行内核包采用纯内核格式（`tap-code-kernel-*`，不含网页端、默认插件与默认主题），通常由 `install.sh`、`install.ps1` 或桌面客户端自动下载校验，仅在离线分发或手动部署时直接下载：

| 执行机器 | 发布包文件名 | 推荐部署方式 |
| :--- | :--- | :--- |
| **Linux x64** | `tap-code-kernel-<版本>-linux-x64.tar.gz` | 运行下方 `install.sh` 一键脚本（自动同时下载兼容的 `Tap-Code-<版本>-web.tar.gz` 网页端；root 系统级部署显式加 `--system`） |
| **macOS（Apple 芯片）** | `tap-code-kernel-<版本>-macos-arm64.tar.gz` | 直接在 Mac 客户端「本机执行内核」面板一键安装，无需手动下载压缩包 |
| **Windows x64** | `tap-code-kernel-<版本>-windows-x64.zip` | 直接在 Windows 客户端「本机执行内核」面板一键安装；无桌面环境的远程主机使用下方 `install.ps1` |

---

### macOS（Apple 芯片）

- **系统要求**：Apple 芯片（M1 及更新机型）、macOS 12 或更新版本（暂不支持 Intel 芯片 Mac）。如需在本机运行会话，请先以当前系统用户安装并登录 Claude Code、Codex 或 Antigravity CLI。

**第 1 步：安装桌面客户端**

1. 前往 [Releases 页面](https://github.com/tapaixx/Tap-Code/releases) 找到最新 `app-pre-*`（或 `app-*`）版本，下载 `Tap-Code-<版本>-macos-unsigned.dmg`。
2. 双击打开 DMG，将 **Tap Code** 拖入「应用程序」文件夹。
3. **首次打开放行**（安装包采用临时签名、未经 Apple 公证）：在终端执行以下命令移除下载隔离标记后直接打开（推荐）：
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Tap Code.app"
   ```
   或先双击打开一次点击「完成」，再前往「系统设置 → 隐私与安全性」底部点击「仍要打开」。

**第 2 步：按用途选择连接方式（二选一）**

- **方式 A — 运行本机 Mac 上的 CLI**：在登录页点击 **本机执行内核**，选择「预览版」频道点击安装。客户端自动配置当前用户的 LaunchAgent 后台服务（初始默认监听 `127.0.0.1:3001`，可在设置中随时开启局域网或 Tailscale 访问，无需 `sudo`、无需手动复制凭据）并自动登录连接。
- **方式 B — 仅连接远程 Linux 服务器或其他电脑**：**无需在本机安装执行内核**，直接在登录页输入远程服务器地址与访问凭据，或使用已登录设备生成的 8 位配对码登录。

**Mac 使用注意事项**

- **局域网、Tailscale 与跨网访问本机（不必局限于 `127.0.0.1`）**：打开 **「设置 → 访问与连接 → 局域网访问」** 开启 **允许局域网访问**，即可选择监听**所有网卡 `0.0.0.0:3001`**、**指定局域网／Tailscale 网卡 IP**（如 `192.168.x.x`、`100.x.x.x`）或自定义 `IPv4:端口`（监听指定非回环 IP 时，执行内核自动同时监听本机 `127.0.0.1` 同端口），页面直接生成局域网／Tailscale 访问地址与一次性扫码配对二维码（局域网采用 HTTP 明文传输，仅建议在可信家庭／办公网开启）；跨公网或需启用浏览器 Web Push 推送时，推荐使用 `tailscale serve --bg http://127.0.0.1:3001` 或 HTTPS 反向代理。
- **休眠暂停**：Mac 合盖或进入系统睡眠时，本机执行内核与运行中的 CLI 会一并暂停，手机等外部设备暂时无法连入；需远程随时访问时，请在系统设置中关闭自动睡眠或接通电源运行 `caffeinate -s`。
- **内置网页端生命周期**：Mac 桌面客户端开启并连接本机内核期间，会在同一端口按需挂载网页端；关闭桌面客户端后网页端立即停止提供，但后台 LaunchAgent 执行内核与 CLI 会话继续运行。
- **卸载**：本机执行内核可在客户端「本机执行内核」面板一键卸载，或在终端执行 `tap-code uninstall`／公开仓库 `uninstall.sh`（默认保留会话数据与凭据）；客户端应用直接拖入废纸篓（详见[卸载与卸载脚本](#3-卸载与卸载脚本默认保留会话记录与凭据)）。

---

### Windows（64 位 x64）

- **系统要求**：Windows 10（1803 及更新）或 Windows 11，64 位（x64）。全程使用当前普通用户权限，无需管理员权限，无需预装 Git、Node.js 或 Rust。

**方式一：安装桌面客户端（推荐个人电脑与开发工作站）**

1. 前往 [Releases 页面](https://github.com/tapaixx/Tap-Code/releases) 找到最新 `app-pre-*`（或 `app-*`）版本，下载 **`Tap-Code-<版本>-windows-x64-setup.exe`** 并运行。
   - 安装包尚未进行 Authenticode 代码签名，若弹出 Windows SmartScreen 提示，点击 **更多信息 → 仍要运行**。
   - 程序安装至 `%LOCALAPPDATA%\Programs\Tap-Code` 并自动创建桌面与「开始」菜单快捷方式，后续支持应用内一键自动更新。（同版本另附便携版 `Tap-Code-<版本>-windows-x64-unsigned.zip`，解压即用，但不支持应用内自动更新。）
2. 启动 **Tap Code** 后按用途二选一：
   - **运行本机 Windows 上的 CLI**：在登录页点击 **本机执行内核**（或在「设置 → 本设备 → 版本与更新 → 执行内核」），选择预览版频道一键下载安装。客户端自动完成 SHA-256 校验、注册当前用户登录自启计划任务 `Tap-Code-tap-code`（初始默认监听 `127.0.0.1:3001`）并自动配对连接，无需打开 PowerShell。
   - **仅连接远程服务器**：无需安装本机执行内核，直接填写服务器地址与访问凭据或输入 8 位配对码登录。
3. **开启局域网与 Tailscale 访问（不必局限于 `127.0.0.1`）**：安装本机内核后，打开 **「设置 → 访问与连接 → 局域网访问」** 开启 **允许局域网访问**（按 Windows 防火墙提示允许访问网络），可选择监听**所有网卡 `0.0.0.0:3001`**、指定局域网／Tailscale 网卡 IP 或自定义 `IPv4:端口`，页面直接提供局域网／Tailscale 地址与一次性扫码配对二维码。

**方式二：PowerShell 命令行独立安装执行内核（适用于无界面的远程 Windows 主机）**

在运行 AI CLI 的当前普通用户 PowerShell 中执行（默认监听 `127.0.0.1:3001`；首次安装时可直接通过环境变量或参数指定局域网／Tailscale 监听地址与反向代理来源，监听单一非回环 IP 时会自动同时绑定本机 `127.0.0.1` 同端口）：

```powershell
$env:TAP_CODE_CHANNEL = 'preview'
# $env:TAP_CODE_LISTEN = '192.168.1.10:3001'          # 可选：首次安装直接指定局域网 IP 或 Tailscale 100.x.x.x:3001
# $env:TAP_CODE_ORIGIN = 'https://tap.example.com'    # 可选：首次安装直接指定反向代理或 Tailscale Serve 来源（多个以逗号分隔）
irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 | iex
```

（也可先下载审查脚本：`irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 -OutFile install.ps1`，查看后执行 `.\install.ps1 -Preview -Listen 192.168.1.10:3001 -Origin https://tap.example.com`；上述参数仅在首次新装时生效，已安装实例请编辑 `%APPDATA%\tap-code\server.env` 中的 `TAP_CODE_LISTEN`／`TAP_CODE_ORIGINS`，在可信内网亦可设为 `0.0.0.0:3001`，保存后执行 `tap-code restart`。）安装完成后控制台会**一次性显示初始访问凭据**（请立即保存），并将 `%LOCALAPPDATA%\tap-code\bin` 加入当前用户 `PATH`。注意：纯执行内核包不含网页端资源，远程连接该主机请使用桌面／手机原生客户端，或在本机打开一次 Windows 桌面客户端挂载网页端。卸载桌面客户端请在系统「设置 → 应用」操作，卸载执行内核可在客户端面板或通过 `uninstall.ps1`／`tap-code uninstall` 执行（详见[卸载与卸载脚本](#3-卸载与卸载脚本默认保留会话记录与凭据)）。

---

### Linux（服务器、VPS 或开发机）

- **前置要求**：Linux x86_64（amd64）+ `systemd`，已安装 `curl`、`tar`、`sha256sum`、`systemctl` 与 `python3`（无需 Git、Node.js 或 Rust）。
- **用户权限原则**：持有访问凭据即可操作执行内核所属系统用户的终端与文件。**请以日常已安装并登录 Claude Code / Codex / Antigravity 的普通用户登录执行**——切勿随手使用 `root` 安装，否则不仅交出整机 root 权限，还会导致内核找不到普通用户家目录下的 CLI 与登录态。（确需隔离文件可新建专用普通用户并实际登录该用户后安装；确需系统级 root 服务须显式加 `--system`。）

**第 1 步：一键安装执行内核与网页客户端（首次安装可直接指定 `--listen` 与 `--origin`）**

按你的连接规划任选一条安装命令（`--listen` 与 `--origin` 仅在首次新装时写入，对已安装实例重跑不会覆盖原配置）：

```bash
# 方式 A：默认安装（仅监听本机 127.0.0.1:3001，适合后续搭配 SSH 隧道、Tailscale Serve 或本机反代）
curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh | bash -s -- --preview

# 方式 B：安装时直接指定局域网 IP、Tailscale 100.x.x.x 或自定义端口（自动同时绑定本机 127.0.0.1 同端口；Docker 反代填 docker:网络名）
# curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh | bash -s -- --preview --listen 192.168.1.10:3001

# 方式 C：安装时直接写入反向代理或 Tailscale Serve 的 HTTPS 来源（--origin 可重复传入多个，也可与 --listen 同时使用）
# curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh | bash -s -- --preview --origin https://tap.example.com

loginctl enable-linger "$USER"   # 允许退出 SSH 后继续保持用户服务运行
```

如需先下载审阅脚本内容再安装：

```bash
curl -fsSLO https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh
less install.sh
bash install.sh --preview        # 可在此处附加 --listen 192.168.1.10:3001 --origin https://tap.example.com
```

> 注：命令行安装参数 `--listen` 须填写明确的网卡 `IP:端口`（IPv6 加方括号）或 `docker:网络名[:端口]`，为防云服务器误暴露公网不直接接受 `0.0.0.0`；已安装后如需修改监听地址或在可信内网开启 `0.0.0.0`，见下方第 3 步编辑 `server.env`。

**第 2 步：立即保存首次访问凭据**

首次安装通过健康检查后，控制终端会**仅打印一次** `首次访问凭据：…`（不写入日志或磁盘文件）。请立即存入密码管理器；日后若遗失凭据，在服务器 SSH 终端执行 `tap-code token create --label '恢复登录'` 即可生成新凭据，无需重装。

**第 3 步：从电脑或手机连接（或已安装后修改监听地址与来源）**

执行内核在同一监听端口同时提供网页、REST 接口与 WebSocket。若在第 1 步未指定 `--listen`／`--origin`，或日后网络环境变更，按以下场景连接或调整配置：

1. **家庭／办公局域网或 Tailscale 内网直连**
   - 若第 1 步已通过 `--listen 192.168.1.10:3001`（或 Tailscale `100.x.x.x:3001`）安装，同一内网或组网设备可直接访问该地址，并在网页端打开 **「设置 → 访问与连接 → 局域网访问」** 生成一次性配对二维码供手机扫码登录。
   - 若已按默认 `127.0.0.1:3001` 安装完成，编辑 `~/.config/tap-code/server.env`（系统级为 `/etc/tap-code/server.env`），修改 `TAP_CODE_LISTEN=192.168.1.10:3001`（在**无公网直通网卡的可信内网主机**上亦可设为 `TAP_CODE_LISTEN=0.0.0.0:3001`），保存后执行 `tap-code restart` 即可生效。（注意：带公网 IP 的云服务器请勿对公网开放明文 `0.0.0.0:3001`；非 HTTPS 的局域网 HTTP 地址不支持浏览器 Web Push 系统通知。）

2. **跨网与手机长期访问 — Tailscale Serve（推荐，自动配置 HTTPS 证书且支持 Web Push）**
   保持内核监听 `127.0.0.1:3001`，在 Linux 服务器启用 `tailscale serve --bg 3001` 获取专属 `https://<机器名>.<tailnet>.ts.net` 地址。若第 1 步安装时未附带 `--origin https://你的机器名.tailnet.ts.net`，编辑 `~/.config/tap-code/server.env`（系统级为 `/etc/tap-code/server.env`）写入 `TAP_CODE_ORIGINS=https://你的机器名.tailnet.ts.net`（多个地址以英文逗号分隔），再执行 `tap-code restart`。之后组网内的电脑与手机均可直接打开该 HTTPS 网址或填入客户端登录。

3. **公网云服务器自有域名 — Caddy / Nginx HTTPS 反向代理**
   保持内核监听 `127.0.0.1:3001`（反向代理在 Docker 容器内时，第 1 步传 `--listen docker:网络名` 或将 Docker 网关 IP 写入 `server.env` 的 `TAP_CODE_LISTEN`），将自有域名 HTTPS 流量反向代理至该地址（保留 `Host`、`Origin` 与 WebSocket `Upgrade` 头）。若第 1 步未附带 `--origin https://tap.example.com`，将其写入 `server.env` 的 `TAP_CODE_ORIGINS` 后执行 `tap-code restart`。

4. **电脑临时访问 — SSH 本地端口转发（零服务器配置）**
   在你的个人电脑终端运行并保持连接：
   ```bash
   ssh -N -L 13001:127.0.0.1:3001 user@你的服务器IP
   ```
   随后在个人电脑浏览器打开 `http://127.0.0.1:13001`（或在 Mac／Windows 客户端填写该地址），粘贴访问凭据登录。

- **卸载**：如需移除 Linux 上的执行内核与网页客户端，在 SSH 终端运行 `tap-code uninstall` 或公开仓库 `uninstall.sh` 脚本（默认保留会话记录与凭据，详见[卸载与卸载脚本](#3-卸载与卸载脚本默认保留会话记录与凭据)）。

<details>
<summary>展开查看：Caddy / Nginx / Docker 反向代理配置示例、系统级部署与脚本校验细节</summary>

**Caddy 配置示例：**

```text
tap.example.com {
    reverse_proxy 127.0.0.1:3001
}
```

**Nginx 配置示例：**

```nginx
server {
    listen 443 ssl;
    server_name tap.example.com;
    # ssl_certificate 与 ssl_certificate_key 按自有证书配置
    location / {
        proxy_pass http://127.0.0.1:3001;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header Origin $http_origin;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 1d;
    }
}
```

**反向代理运行在 Docker 容器内：**
新安装时指定 `--listen docker:网络名`（如 `bash install.sh --preview --listen docker:proxy_net --origin https://tap.example.com`），脚本自动解析并绑定该 Docker 网络网关 IP（容器可连入、公网不可直连，同时保留 `127.0.0.1:3001` 本机回环）；已安装实例请将网关 IP 写入 `server.env` 的 `TAP_CODE_LISTEN` 后执行 `tap-code restart`。

**多实例与系统级（`--system`）部署：**
- 同一机器可用 `--name` 部署独立实例（例如 `bash install.sh --preview --name tap-test --listen 127.0.0.1:3011`），服务、目录与命令均以实例名隔离（如 `tap-test status`）。
- root 部署系统服务须显式传入 `--system`（`sudo bash install.sh --preview --system`），服务写入 `/etc/systemd/system/tap-code.service`，配置位于 `/etc/tap-code/server.env`，数据位于 `/var/lib/tap-code/`，后续管理命令均须加 `sudo`。

**安装脚本安全校验与重复执行行为：**
- 脚本在修改本机前先核验参数、平台依赖、执行内核包 `tap-code-kernel-<版本>-linux-x64.tar.gz` 与兼容网页客户端包 `Tap-Code-<版本>-web.tar.gz` 的 `.sha256` 校验码及归档结构；任一步失败均返回退出码 `1`（参数错误返回 `2`）且不改动本机。
- 实例启动后须核对 `/healthz` 返回的本实例进程标识通过健康检查才显示首次凭据；端口被占用时提示改用 `--listen` 指定其他端口重跑。
- 对已安装实例重跑 `install.sh` 不会覆盖现有版本、监听地址、来源或频道（仅补装缺失的网页客户端或清理早期旧服务管理器），修改监听地址或来源请编辑 `server.env` 后执行 `tap-code restart`，切换频道请执行 `tap-code channel preview|stable`。

</details>

---

### iPhone 与 iPad

iPhone 与 iPad 仅作为客户端连接已运行的 Linux、Mac 或 Windows 执行内核（手机无法访问服务器自身的 `127.0.0.1`，请先按上方说明为服务器开启局域网／Tailscale 监听、配置 Tailscale Serve HTTPS 或反向代理；登录时优先在已登录电脑打开「设置 → 访问与连接 → 局域网访问」或「设备与访问令牌 → 扫码授权新设备」使用一次性 8 位配对码）。提供以下两种使用方式：

**方式一：Safari 主屏幕网页 App（免签名、支持 iOS 原生 Web Push 推送，推荐首次使用）**

1. 用 iPhone / iPad 上的 **Safari** 打开执行内核的 HTTPS 地址（注：局域网 HTTP 地址可在浏览器访问，但 iOS Web Push 系统推送要求 HTTPS 来源，如 Tailscale Serve 或反向代理域名）。
2. 点击浏览器分享按钮，选择 **添加到主屏幕**（若系统显示「作为网页 App 打开」请保持开启）。
3. **从主屏幕图标打开 Tap Code** 并登录，在设置中开启「系统通知」并允许系统权限，即可在锁屏与后台接收「等你确认」与「本轮完成」加密推送（普通 Safari 标签页不支持 iOS Web Push）。

**方式二：安装原生 iOS 客户端（完整手势与高帧率原生渲染）**

1. **通过 SideStore / AltStore 订阅源安装（推荐）**：在签名工具中添加预览版订阅源地址，之后有新版本可直接在签名工具内点击更新并自动重签：
   ```text
   https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source-preview.json
   ```
   （正式版发布后另提供 `https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source.json`。）
2. **手动下载 IPA 自签**：从 [Releases 页面](https://github.com/tapaixx/Tap-Code/releases) 最新 `app-pre-*`（或 `app-*`）版本下载 `Tap-Code-<版本>-ios-unsigned.ipa`，使用自有 Apple 证书重签安装。
3. **覆盖更新与通知说明**：SideStore / AltStore 重签时会将包名改写为 `com.tap-code.ios.<Team ID>`——使用**同一签名工具与同一 Apple ID** 覆盖更新可完整保留已保存的服务器与设置（切勿先卸载旧 App；更换签名工具或 Apple ID 会生成独立的新图标且本地数据隔离）。受个人免费签名证书无 APNs 权限限制，原生自签版退至后台时的锁屏提醒建议在「设置 → 通知渠道」配置 **Bark**（点击通知可直接深链唤起对应会话）。

---

### Android

Android 手机仅作为客户端连接已运行的执行内核（若有可访问的 HTTPS 地址，也可直接在手机浏览器登录并开启 Web Push）：

1. 前往 [Releases 页面](https://github.com/tapaixx/Tap-Code/releases) 找到最新 `app-pre-*`（或 `app-*`）版本，下载 **`Tap-Code-<版本>-android-arm64.apk`**（支持 64 位 `arm64-v8a`、Android 9 及以上，不上架应用商店）。
2. 在手机上打开 APK 安装（首次通过浏览器安装时按系统提示允许安装未知应用）。
3. 打开 **Tap Code**，填写手机可访问的服务器地址与访问凭据，或扫码／输入已登录设备的 8 位配对码登录。
4. **更新与后台提醒说明**：所有发布版本均使用同一固定密钥签名（客户端内置证书指纹校验），后续直接在应用内「设置 → 版本与更新」点击「更新」或下载新版 APK **直接覆盖安装**即可保留本地服务器列表（先卸载旧版会清空手机本地保存的设置，不影响服务器会话）。Android 原生客户端退至后台时暂不提供常驻系统推送，后台离线提醒推荐配合浏览器 Web Push 或在「设置 → 通知渠道」配置企业微信、钉钉、飞书群机器人及通用 Webhook。

---

## 核心特性

<img src="assets/promo-bento-features.png" alt="Tap Code 底层架构与工程能力总览：零侵入原生接入、独立进程守护、持久化队列与回合内注入、移动终端工程、单向远程算力池、多工作树并行竞优" width="100%">

### 1. 原生 AI CLI 零侵入接入与多配置治理

- **官方会话流只读解析**：原生支持 **Claude Code**、**Codex**、**Antigravity CLI（`agy`）** 与系统标准 Shell。执行内核直接只读监听各 CLI 写入磁盘的官方会话记录与进程状态，不靠猜测终端字符画面还原对话，确保工具轨迹与文件改动精确可靠。
- **既有开发环境无缝继承**：无需重新配置密钥或迁移工作流，直接复用机器上已登录的 CLI 凭据、自定义系统规则、MCP 服务矩阵及项目级 Hooks。
- **多组配置方案（Profile）切换**：在同一客户端内可视化维护各 CLI 的多套模型供应商、审批策略、思考强度与运行参数，新建会话时按需一键选用。

### 2. 结构化对话、互动式卡片与全彩原生终端

- **结构化工程对话视图**：将冗长的终端输出提炼为清晰的工程卡片——支持行内附图缩略图、思考过程折叠、工具调用自动分组、语法高亮文件 Diff、测试交付卡片以及单轮耗时与费用估算。
- **互动式卡片（OpenUI）与数据表格图表**：内置并默认启用「互动式卡片」插件（遵循 [OpenUI Lang 1.0 规范](docs/ui-cards.md)），**Claude Code**、**Codex** 与 **Antigravity** 在方案对比、构建与测试摘要、阶段指标与步骤清单场景主动输出内嵌交互卡片（支持分段标签页、折线与柱状图、折叠面板，点击选项按钮将内容填入输入框且不自动发送）；对话与文件预览中 5 行以上的表格支持点击表头排序、一键切换为柱状图或折线图、复制为 Markdown／CSV 及整页检视。
- **全功能原生终端与移动实体键帽**：顶栏一键切换「对话／终端」视图（按设备与会话独立记忆偏好）。电脑端保留全宽原生 TUI；移动端自动按屏幕宽度重排阅读版，并在底部提供双排实体终端键帽（涵盖 <kbd>Esc</kbd>、<kbd>Shift+Tab</kbd>、<kbd>^C</kbd>、<kbd>/</kbd>、黏滞 <kbd>Ctrl</kbd>／<kbd>Alt</kbd> 及方向导航键）。

### 3. 独立 `hold` 会话守护、私密环境变量与在线审批

- **进程级会话隔离托管**：启用保管程序时，独立的 `tap-code-server hold` 进程持有会话的原生 PTY 与有界回放缓冲。浏览器关闭、手机锁屏、网络切换及兼容的 `Tap Code Core` 更新不会主动结束受保管的 CLI；重新连接后继续接收输出。主机重启、进程异常结束或不兼容的守护协议升级不在此保证范围内。
- **持久化指令队列与回合内注入**：CLI 执行期间发送的指令由内核持久化排队，当前回合空闲后按序自动投递；点击 **`⚡ 插入当前回合`** 可在下一次工具调用间隙即时注入补充上下文，无需强制中断重来。
- **内联权限审批与独占焦点保护**：命令执行、文件修改、目录信任与 `AskUserQuestion` 多选追问自动转为中文交互卡片，支持一键 **允许**、**拒绝** 或 **拒绝并说明**；多设备同屏观看同一会话时，终端输入权仅归属当前主动接管的单一设备，防止多端误触。
- **私密写入 `.env`（密钥零入对话）**：输入框「+」菜单提供 **私密写入 `.env`** 卡片，将 API 密钥直接安全写入项目根目录的 `.env`／`.env.*`（新建文件权限 `0600`，仅更新指定键并保留原有注释与格式，未忽略文件须先勾选加入 `.gitignore`）；输入内容默认遮蔽并阻止读屏与复制，**全程不进入对话记录、终端回放、日志与模型上下文**。

### 4. 本地项目，远程执行（单向出站内核池）

- **由本机发起的远端连接**：跨机通道由本机执行内核主动向授权的远端服务器发起。不需要为远端算力节点反向连接本机而额外开放入站端口，也无需切换主工作内核；远端执行内核本身须能通过已配置的网络路径访问。
- **项目级细粒度授权与隔离副本**：添加远程服务器不会自动授予本地目录访问权，支持按项目单独授权或随时撤销。首次派发任务时自动在远端克隆独立 Git 副本，后续会话自动复用。
- **状态明确分离与冲突保护写回**：界面严格区分「远程任务完成」与「代码同步写回」状态。远端推送经版本校验无冲突后自动安全写回本机原目录；若本机存在未同步的本地修改则自动拦截保护，由开发者在本机安全决策。

### 5. 多工作树并行、PR／CI 交付闭环与团队需求流程图

- **多 Worktree 并行、依赖共享与受信任初始化**：在 Git 项目新建会话时点击 **`＋ 方案`**（或 **`从 Issue 开始`** 直接由 GitHub Issue 拉起隔离分支），最多可并行开辟 3 个 `.tap-code/worktrees/` 分支竞优实现；通过项目 `tap-code.json` 支持自动软链重依赖目录（`link`，Windows 自动采用免管理员目录联结）、复制未追踪环境文件（`copy`）以及须经本机首次确认才执行的初始化命令（`setup`）。
- **改动直跳编辑、新建文件与 PR／CI 修复闭环**：右侧「改动」栏支持一键打开编辑器定位至变更行号（保存即刻刷新 Diff），「文件」栏支持直接新建文本文件；内置完整的 GitHub PR 生命周期（基于提交智能预填标题说明与选择目标基线、未推提交一键推送更新、草稿转正、编辑与安全合并），CI 检查失败时可一键提取失败日志并点击 **交给它修** 填入输入框。
- **多代理团队与需求流程图关卡**：团队工作台整合为 **「对话／需求／统计」** 三页，「需求」页在桌面与手机端均以可视化双栏流程图呈现各需求的起点、阶段、并行分支、退回次数与下一步；支持开启 **方案确认** 与 **连续退回上限** 关卡并在图上就地审批意见或改派成员，成员完成回报时自动核对工作树干净状态。
- **后台分支派工、顺便问与跨 CLI 交叉审查**：使用 <kbd>Ctrl/⌘</kbd>+<kbd>Shift</kbd>+<kbd>Enter</kbd>（派给新会话）可将支线任务派发至后台独立工作树；选中任意回复点击 **顺便问** 分叉出只读沙盒会话答疑；开发完成后一键唤醒另一款 CLI 执行只读交叉代码审查并一键 **交给它修**。
- **文件预览与画面圈选标注**：支持在工作台直接预览 HTML、PDF、图片与 Markdown 文件；HTML 产出文件与 Tap Code 自身画面均支持**点选 DOM 元素、框选区域、手绘标注**，自动附带截图、页面未捕获异常、`console.error` 与失败网络请求一并生成修改指令。

### 6. 全渠道离线通知、额度洞察与双版本线独立更新

- **多渠道离线消息触达**：当所有已登录设备均退至后台时，支持通过端到端加密 **Web Push**、**macOS 系统通知**、**Bark**（支持点击通知直接深链唤起对应会话）以及**企业微信、钉钉（含加签）、飞书（含签名校验）群机器人**或通用 JSON Webhook 推送「等你确认」与「本轮完成」提醒。
- **额度环、资源监控与费用统计**：底部状态栏实时呈现上下文窗口占用率、5 小时／每周额度环、本机 CPU／内存及会话衍生子进程（支持一键清理残留进程）；按今日、7 天、30 天统计各模型与项目的 Token 消耗与估算花费。
- **双版本线解耦热更新**：客户端（`app-*`）、托管网页端与执行内核（`core-*`）独立发布与升级。原生客户端未连接内核即可直连 GitHub Releases 检查自更新；Linux 网页端支持内存零重启热切换；执行内核升级若 30 秒健康检查未通过则自动回退至上一可用版本。

---

## 界面预览

> [!TIP]
> 以下实景界面截图与架构流程图均采用 `<picture>` 标签封装，**自动跟随当前 GitHub 浅色／深色外观实时切换**。

### 1. 电脑端三栏工程工作台

- **左栏（跨机连接与项目导航）**：统一聚合本机与多台远程服务器项目，按文件夹归组并默认折叠已结束会话；需要人工审批的会话自动置顶于「待处理」分区并以琥珀色圆点醒目提示。
- **中栏（结构化对话与回合控制）**：集中展示用户指令、思考耗时、工具执行步骤摘要、Markdown 技术说明及测试通过交付卡；底部输入栏支持模型、思考强度、审批模式与附件粘贴。
- **右栏（实时 Git Diff 审阅与辅助面板）**：按「上一轮」「未提交」「对比分支」「整段对话」实时检视文件改动，支持点击任意代码行撰写行内审阅评论并汇总修复。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/desktop-workspace-dark.png">
  <img alt="Tap Code 桌面三栏工程工作台：跨机项目侧栏、结构化对话与工具轨迹、右侧实时 Git Diff 审阅栏" src="assets/desktop-workspace-light.png" width="100%">
</picture>

### 2. 手机跨端接力：会话抽屉、内联审批与实体键帽终端

- **跨服务器会话抽屉（左）**：单手滑动切换本机与中转服务器会话，支持左滑置顶常用会话，并在底部实时检视宿主机 CPU 与内存负载。
- **内联中文权限审批（中）**：CLI 请求执行高敏脚本或修改文件时，对话流底部直接呈现结构化审批卡片，无需切回桌面即可放行、拒绝或附带补充要求。
- **自适应终端与双排键帽（右）**：针对窄屏终端自动优化排版，配合双排高频物理终端键帽与黏滞修饰键，在手机上亦能从容执行交互式命令与测试诊断。

| 跨服务器会话抽屉与待处理聚合 | 结构化对话与内联审批卡片 | 自适应终端与双排实体键帽 |
| :---: | :---: | :---: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="assets/mobile-drawer-dark.png"><img alt="手机会话抽屉：展示本机与中转服务器分组、待处理提示与资源占用" src="assets/mobile-drawer-light.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="assets/mobile-chat-dark.png"><img alt="手机结构化对话与中文权限审批卡片" src="assets/mobile-chat-light.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="assets/mobile-terminal-dark.png"><img alt="手机自适应宽度终端与双排实体终端键帽" src="assets/mobile-terminal-light.png" width="260"></picture> |

### 3. 本地项目，远程执行（单向内核池同步与写回）

- **本地上下文与远端算力解耦**：左侧会话栏仍停留在本地 `api-gateway` 项目视图下，会话实际在已授权的 `云端编译机` 独立副本上执行高负载编译与基准测试。
- **同步状态显式提醒**：顶部琥珀色提示条与底部状态栏明确提示「远程任务已完成，改动尚未写回本机」，避免误将远端完成等同于本地文件已更新。
- **一键校验与安全写回**：点击 **推送并写回本机** 后，经版本基线核对无冲突即自动写回本地原目录，开发者可立即在本机运行与验收。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/desktop-pool-dark.png">
  <img alt="本地项目远程执行：在本地项目下运行远程会话，完成后提示一键推送并写回本机" src="assets/desktop-pool-light.png" width="100%">
</picture>

### 4. 多代理团队协作与需求流程图

- **「对话／需求／统计」三页工作台**：由统筹会话拆分需求批次并调度多个 **Claude Code**、**Codex** 与 **Antigravity** 成员协同实现、审查与集成验证；「统计」页集中呈现质量、耗时与资源用量，侧栏统一显示全团队去重后的待处理总数。
- **可视化需求流程图与图上关卡决策**：「需求」页直观展示每个需求的阶段演进、并行分支与退回链路（右上角可切换「按需求／按时间／动态」），遇到方案确认或连续退回达上限时直接在流程图节点上填写意见、确认放行或换人接手。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/desktop-team-dark.png">
  <img alt="多代理团队协作与需求流程图：对话／需求／统计三页布局、并行分支与退回流程图及节点详情" src="assets/desktop-team-light.png" width="100%">
</picture>

### 5. 互动式卡片（OpenUI）与私密写入 `.env`

- **Agent 主动输出互动式卡片（左）**：对比架构方案、汇总构建测试或展示趋势指标时，回复直接渲染为等高卡片、图表与分段标签页；点击卡片按钮仅将所选方案填入输入框待确认，绝不自动发送。
- **私密写入 `.env` 隐私保护卡（右）**：通过输入框「+」展开私密环境写入卡，密钥默认遮蔽、自动核验 `.gitignore` 忽略状态并以 `0600` 权限直写项目 `.env` 文件，保存后仅在草稿追加回执，密钥全程不进入对话记录与模型上下文。

| 互动式卡片（OpenUI 方案对比与指标图表） | 私密写入 `.env`（密钥不进入对话与 AI 上下文） |
| :---: | :---: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="assets/desktop-uicards-dark.png"><img alt="互动式卡片：在对话流中渲染三方案等高对比卡片并将选择填入输入框" src="assets/desktop-uicards-light.png" width="430"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="assets/desktop-secretenv-dark.png"><img alt="私密写入 .env 卡片：默认遮蔽密钥、校验 .gitignore 并直接写入项目环境文件" src="assets/desktop-secretenv-light.png" width="430"></picture> |

---

## 同类方案对比

Tap Code 与 [T3 Code](https://github.com/pingdotgg/t3code)、[Orca](https://github.com/stablyai/orca) 都通过界面管理现有编程 Agent。三者的主要区别在于对执行环境、会话生命周期与跨机工作流的设计，而非单纯的功能数量。

| 维度 | Tap Code | T3 Code | Orca |
| :--- | :--- | :--- | :--- |
| 产品定位 | 自托管的跨设备 CLI 工作台、多机算力与工程协作 | 多 Agent 控制平面，统一线程、工具与远程环境 | 面向并行 Agent 的桌面开发环境，集成工作树、编辑器及工单 |
| 架构与会话接续 | Rust 执行内核、Flutter 客户端；独立 `hold` 托管 PTY，兼容内核更新时保留已受保管的 CLI | 环境端服务与多端客户端；支持在更新、崩溃或重启后恢复符合条件的线程 | 桌面端及 `orca serve`；独立终端守护进程持有 PTY，支持会话恢复与重新连接 |
| 跨机开发 | 本地主工作区不迁移；远端授权副本完成任务后，经冲突校验写回来源目录 | 支持局域网、Tailscale、SSH 与 T3 Connect；空闲线程可携带对话及代码迁移至其他机器 | 支持 SSH 工作树、远端 Orca Server 与按工作区配置的云环境 |
| 多 Agent 协作 | 多工作树方案对比（含依赖软链与受信任初始化）、Issue 到 PR／CI 修复闭环、跨 CLI 审查与团队需求流程图关卡 | 原生子代理、跨提供商及跨机器委派、可持久化工作流（Labs） | 并行工作树、GitHub／Linear 工单、Bot、可调度的 Orca CLI |
| 移动端 | 结构化审批与对话、原生终端及双排虚拟键帽、单设备输入权；iOS／Android 与 Web | iOS／Android 与 Web，支持线程审批、队列及设备通知 | iOS／Android 移动伴侣，支持对话、终端输入、文件与源代码管理 |
| 预览与标注 | HTML、PDF、图片与 Markdown 文件预览；HTML 文件与界面画面支持 DOM 点选、区域及手绘标注，附带相关错误与失败请求 | 内置预览浏览器，支持元素选择、区域标注和 Agent 操作页面 | 内置浏览器、Design Mode、编辑器及多窗格工作区 |
| 连接与通知 | 可使用自有地址、HTTPS 代理或 Tailscale，不要求项目提供的云中继；Web Push、Bark 及可选群机器人／Webhook | 支持直连或 T3 Connect；后台移动推送依赖 T3 Connect | 可经自有远程环境直连或使用 Orca Relay；移动伴侣支持通知 |
| 开源许可 | Apache-2.0 | MIT | MIT |

资料来源：[T3 Code 用户指南](https://github.com/pingdotgg/t3code/blob/main/docs/user/README.md)、[线程恢复](https://github.com/pingdotgg/t3code/blob/main/docs/user/updating.md#continue-threads-after-restarts)、[移动通知](https://github.com/pingdotgg/t3code/blob/main/docs/user/mobile-notifications.md)、[远程接入](https://github.com/pingdotgg/t3code/blob/main/docs/user/remote-access.md)、[预览浏览器](https://github.com/pingdotgg/t3code/blob/main/docs/user/browser.md)；[Orca 文档](https://orca.dev/docs/)、[会话恢复](https://orca.dev/docs/model/session-restore)、[移动伴侣](https://orca.dev/docs/mobile)、[运行方式](https://orca.dev/docs/ways-to-run)。

**选型参考**：若核心诉求是在自有设备与服务器之间分配工程任务、保留本机工作区与原始 CLI 环境，并在手机与电脑之间无缝接续，Tap Code 面向此类场景构建；若更看重内置桌面编辑器工作区或广泛的云端模型接入，Orca 与 T3 Code 同样值得评估。上述对比仅针对公开架构与功能范围，不代表性能测试结论；公开发布包均由对应标签构建并附 SHA-256 完整性校验文件（见 [构建说明](docs/building.md) 与 [贡献指南](CONTRIBUTING.md)）。

---

## 系统架构

<img src="assets/promo-workflow-render.png" alt="Tap Code 单向出站拓扑架构：移动终端、主力桌面与云端算力节点的工程闭环" width="100%">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/arch-flowchart-dark.png">
  <img alt="Tap Code 系统组件拓扑与数据流向图：全平台客户端、单端口执行内核、hold 独立会话守护与单向出站远端算力内核池" src="assets/arch-flowchart-light.png" width="100%">
</picture>

- **客户端接入层（Layer 01）**：Flutter 统一构建的桌面、移动与网页客户端通过同源 HTTP 与 WebSocket 连接执行内核；跨网访问经 Tailscale 或 HTTPS 反向代理安全接入。
- **本地核心服务层（Layer 02）**：`Tap Code Core` 在单一端口承载全部接口与实时流，负责设备配对鉴权、输入焦点唯一归属仲裁、官方 CLI 磁盘会话流只读解析（Harness）、持久化消息队列及多渠道离线通知分发。
- **独立会话守护层（Layer 03）**：独立的 `tap-code-server hold` 进程持有受保管会话的原生 PTY；在兼容内核更新或重启期间 CLI 继续运行，内核重新连接后接续输出。
- **远端算力内核池（Layer 04 · 可选）**：由本机核心层主动向远端内核建立单向出站反向同步通道，按项目授权初始化隔离 Git 副本执行远端构建与测试，通过版本冲突保护校验后自动写回本机工作区。

---

## 使用指南

| 高频工程操作 | 触发方式与快捷入口 |
| :--- | :--- |
| **全局检索项目与会话** | 电脑端按 <kbd>Ctrl / ⌘</kbd> + <kbd>K</kbd>，或点击左侧会话栏顶部搜索框 |
| **换行与发送消息** | 对话输入框内按 <kbd>Enter</kbd> 发送（忙碌时自动加入队列），<kbd>Shift</kbd> + <kbd>Enter</kbd> 换行 |
| **后台独立分支派工** | 输入草稿后按 <kbd>Ctrl / ⌘</kbd> + <kbd>Shift</kbd> + <kbd>Enter</kbd>，或点击输入框 `＋ → 派给新会话` |
| **支线只读沙盒提问** | 在对话流中划词选中任意回复或输出片段，点击浮出的 **顺便问**（不污染主会话上下文） |
| **回合内即时补充上下文** | CLI 执行期间点击待发队列项或输入框旁的 **`⚡ 插入当前回合`** |
| **私密写入项目 `.env` 密钥** | 点击输入框左下角 `＋ → 私密写入 .env`（直写环境文件，不进对话记录与模型上下文） |
| **表格排序、转图表与导出** | 对话或预览中 5 行以上表格：点击表头排序，工具栏切换柱状／折线图或复制 CSV（手机轻点整页查看） |
| **切换对话／原生终端** | 点击会话顶栏右侧的 **对话／终端** 切换按钮（按设备与会话独立记忆） |
| **检视 Diff、直跳编辑与评论** | 展开右侧 **改动** 面板：点击行号写审阅评论，点击文件栏铅笔图标直达变更行号编辑 |
| **从 Issue 建会话与 PR／CI 闭环** | 新会话页点 **从 Issue 开始**；右侧 **改动／Git** 面板一键建 PR、推送更新或提取失败 CI 日志 **交给它修** |

### 1. 项目管理、新建会话与历史接续

- **添加项目、从 Issue 启动与 Worktree 环境准备**：点击左侧会话栏 **新会话** 选择项目文件夹与目标 CLI；Git 项目可点击 **从 Issue 开始** 直接拉取 GitHub Issue 建立隔离 Worktree，并在 **环境准备**（或项目动作面板）配置 `tap-code.json` 的重依赖软链（`link`）、环境文件复制（`copy`）与本机确认后执行的初始化命令（`setup`）。
- **未启动即带附件**：在「新会话」输入框中可直接粘贴剪贴板截图、拖放文件或点击「+」上传并圈选标注图片，发送首条消息时自动创建会话并注入文件引用。
- **接续 CLI 原有历史**：点击「历史对话」或项目下的「接着之前的对话」，可直接通过 `--resume` 接续该机器上尚未在 Tap Code 打开的原生历史会话。

### 2. 对话与终端、互动式卡片与私密写入 `.env`

- **双视图与忙碌队列**：手机默认显示对话，电脑默认显示终端（按设备与会话各自记忆）。CLI 执行期间发送按钮变为 **加入队列**，空闲后依次送达；点击 **⚡ 插入当前回合** 可在下一次工具调用间隙立即注入指令。
- **在线审批与单设备输入权**：命令执行、文件修改与多选追问自动弹出结构化卡片（支持允许、拒绝、拒绝并说明，复杂原生菜单可点 **在终端中处理**）。多设备同时观看时输入权仅归属一台设备，点击 **切换到这台** 即可安全接管。
- **互动式卡片、数据表格与私密写入 `.env`**：默认启用「互动式卡片」（可在「设置 → Agent 与对话 → 插件 → 互动式卡片」按 CLI 独立开关主动输出，详见 [互动式卡片说明](docs/ui-cards.md)），同时支持 5 行以上表格的表头排序、柱状／折线图切换与 Markdown／CSV 复制；配置项目密钥时点击输入框 **`＋ → 私密写入 .env`**，即可在不经过对话与 AI 上下文的前提下将密钥以仅当前用户可读权限直写 `.env`／`.env.*`（直连会话可用）。

### 3. 代码审阅、轻量快编、多方案并行与多代理团队

- **改动审阅、一键快编与多方案竞优**：右侧 **改动** 栏支持按「上一轮／未提交／对比分支／这段对话」查看 Diff、添加行内评论，或点击 **编辑文件** 直接打开内置代码编辑器跳至变更行号微调保存（右侧 **文件** 栏亦支持直接新建文本文件）；新建会话点击 **＋ 方案** 可在最多 3 个隔离 Worktree 中指派不同 CLI／模型并行实现并择优合并。
- **后台派工、顺便问与交叉审查**：`＋ → 派给新会话` 将支线任务派往独立 Worktree；选中文字点 **顺便问** 分叉出只读沙盒会话答疑；完成后点击 **交叉审查** 可唤醒另一款 CLI 只读逐行审阅并一键 **交给它修**。
- **团队「对话／需求／统计」与需求流程图**：在团队会话顶栏切换 **需求** 查看可视化阶段流程图、并行分支与退回记录（可按需开启方案确认与连续退回上限关卡并在图上直接处理），在 **统计** 查看团队质量、耗时与资源消耗。

### 4. 文件预览标注、项目动作与 Git／PR 闭环

- **文件预览与视觉标注**：右侧「文件」栏与手机预览面板支持 HTML、PDF、图片与 Markdown 预览；HTML 产出文件与会话菜单「标注这个画面…」均支持点选 DOM 元素、框选区域与手绘，自动附带截图、未捕获异常、`console.error` 与失败请求整理进输入框。
- **项目动作、Git 菜单与 PR／CI 闭环**：状态栏 **▶ 动作** 可维护 `tap-code.json` 快捷命令与 Worktree 环境准备；右侧 **改动／Git** 面板与状态栏分支菜单提供智能预填与选基线建立 PR、未推送提交一键更新、草稿转正／安全合并，以及读取失败的 GitHub Actions 日志并一键 **交给它修** 填入输入框；右下角 **本机** 可实时检视 CPU、内存、监听端口及清理残留子进程。

### 5. 多服务器连接与「本地项目，远程执行」

- **添加远程服务器**：在「设置 → 访问与连接 → 服务器与连接」通过扫码、8 位配对码或探测在线 Tailscale 节点连接其他运行 `Tap Code Core` 的机器（闲置 5 分钟自动休眠省流，点击即刻重连，远端通知统一转发）。
- **本地项目，远程执行**：在本地项目的「新会话」页点击 **执行位置：本机** 并选择已添加的远程服务器完成首次项目授权。发送任务后本机内核主动建立反向通道在远端克隆副本执行；完成后点击 **推送并写回本机**（或远端 `git push`），校验无冲突即自动写回本地目录，若本地存在未同步修改则自动拦截保护（详见 [共享文件夹说明](docs/shared-folders.md)）。

### 6. 设备安全、离线通知与独立版本更新

- **设备配对与随时撤销**：新设备优先在已登录设备「设置 → 访问与连接 → 设备与访问令牌 → 扫码授权新设备」（或「局域网访问」页面）使用 5 分钟有效的一次性 8 位配对码并核对 4 位校验码登录；遗失或停用设备可随时单独撤销（建议配对日常设备后撤销首次安装凭据）。
- **离线通知与独立更新**：支持开启 Web Push 系统通知，或在「设置 → Agent 与对话 → 通知渠道」配置 Bark 与企业微信／钉钉／飞书群机器人；在「设置 → 本设备 → 版本与更新」可分别管理 **客户端（或网页客户端）** 与 **执行内核** 的频道切换和在线升级。

---

## 更新、故障恢复与卸载

### 1. 日常在线更新（优先使用，不中断受保管会话）

- **Mac / Windows / Android 原生客户端**：在登录页或「设置 → 本设备 → 版本与更新 → 客户端」点击 **更新**，客户端直连 GitHub Releases 核对 SHA-256 与发布签名后自动替换重启（Android 弹出系统覆盖安装确认）；**iPhone 客户端**在 SideStore／AltStore 订阅源中直接点击更新。
- **Linux 网页客户端**：在「设置 → 本设备 → 版本与更新 → 网页客户端」点击下载并应用，内存零重启热切换。
- **执行内核（`Tap Code Core`）**：在客户端「设置 → 本设备 → 版本与更新 → 执行内核」（或终端执行 `tap-code update`）在线更新。升级期间由 `hold` 保管的 CLI 会话继续运行；若新内核 30 秒健康检查未通过，自动回退至上一可用版本。

### 2. 服务状态诊断与停机恢复

网页端无法唤醒已停止的执行内核。服务异常时，在执行机器终端（系统级 `--system` 实例请在命令前加 `sudo`）依次排查：

```bash
tap-code status           # 查看当前版本、监听地址、健康检查与服务运行状态
tap-code logs             # 跟随查看执行内核运行日志（Ctrl+C 退出）
tap-code doctor           # 检查监听地址安全性、CLI 可用性与部署配置
tap-code start            # 启动服务并接回受保管的会话
tap-code rollback         # 新版执行内核异常时，回退至上一个完整版本
tap-code rollback --web   # Linux 专用：仅将网页客户端回退至上一版（零重启）
```

### 3. 卸载与卸载脚本（默认保留会话记录与凭据）

公开仓库提供独立的跨平台卸载脚本 **`uninstall.sh`**（Linux／macOS）与 **`uninstall.ps1`**（Windows），与已安装实例自带的 `tap-code uninstall` 共用同一套安全卸载流程。卸载执行内核会停止该实例、结束该实例所有运行中会话，并移除服务单元／计划任务、程序目录与 `server.env` 部署配置，但**默认保留数据目录**（SQLite 会话库、历史回放、访问与设备凭据、自定义插件与主题；同一用户以同名重新安装时自动接回原数据与凭据）；显式指定 `--purge`（Windows 为 `-Purge`）时才不可恢复地彻底删除数据目录。项目源码与各 AI CLI 自身配置始终不受影响。**请勿在 Tap Code 自己的会话终端内执行卸载**，须使用 SSH 或系统独立终端：

- **Linux 与 macOS 执行内核卸载脚本（`uninstall.sh`）**（交互确认直接从控制终端 `/dev/tty` 读取，支持一行命令或下载后运行；Linux 系统级 `--system` 实例请换为 `sudo bash -s -- --system`）：
  ```bash
  # 1. 演练模式：仅列出将停止的会话数、移除路径与保留目录，不做任何更改
  curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | bash -s -- --dry-run

  # 2. 卸载执行内核（默认保留数据目录；终端提示输入实例名 tap-code 确认）
  curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | bash
  # 若 tap-code 已在 PATH 中，也可直接运行：tap-code uninstall

  # 3. 彻底卸载并不可恢复地删除数据目录（终端提示输入「删除数据 tap-code」确认）
  curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | bash -s -- --purge
  ```
  - 如需先下载审阅脚本：`curl -fsSLO https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh && less uninstall.sh && bash uninstall.sh`；无控制终端的自动化环境须同时传入 `--name tap-code --yes --confirm-name tap-code`。Mac 用户也可直接在桌面客户端「本机执行内核」面板点击卸载（勿加 `sudo`，系统需已安装 `xcode-select --install` 提供的 `python3`）。

- **Windows 执行内核卸载脚本（`uninstall.ps1`）**（可在 Windows 桌面客户端面板一键卸载，或在当前用户 PowerShell 执行）：
  ```powershell
  # 方式 A：交互式一键卸载（默认保留 %LOCALAPPDATA%\tap-code\data\；已加入 PATH 时也可直接运行 tap-code uninstall）
  irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.ps1 | iex

  # 方式 B：下载脚本以使用演练（-DryRun）、彻底清除数据（-Purge）或非交互参数
  irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.ps1 -OutFile uninstall.ps1
  .\uninstall.ps1 -DryRun      # 仅查看将移除与保留的路径、计划任务与 PATH 条目，零更改
  .\uninstall.ps1              # 卸载执行内核（保留会话数据与凭据）
  .\uninstall.ps1 -Purge       # 卸载执行内核并不可恢复地删除数据目录
  ```
  - 非交互自动化卸载须同时传入 `-Name tap-code -Yes -ConfirmName tap-code`。

- **各平台客户端应用本身的卸载**（与执行内核独立，卸载客户端不影响后台或远端正在运行的执行内核与会话）：
  - **Windows 桌面客户端**：在 Windows 系统「设置 → 应用 → 安装的应用」中卸载 **Tap Code**（默认保留已保存的服务器列表）；便携版直接删除解压目录。
  - **macOS 桌面客户端**：退出应用后将 `/Applications/Tap Code.app` 拖入废纸篓（如需一并清理客户端本地偏好，删除 `~/Library/Application Support/com.tap-code.client`）。
  - **iPhone / iPad / Android 客户端**：直接删除手机上的应用（或移除主屏幕网页图标）。

<details>
<summary>展开查看：更新失败时的保留数据重装步骤、网页停机核对命令与旧版本迁移</summary>

#### 保留数据重新安装（仅在常规更新失败时使用）

> 重新安装执行内核会结束当前运行中的会话并清除 `server.env` 中的监听地址与反向代理来源，历史记录与登录凭据均保留。请在独立终端（切勿在 Tap Code 会话内）先查看原配置再重装：

- **Linux（普通用户；root 系统级请将路径换为 `/etc/tap-code/server.env` 并在卸载与安装命令中均加上 `--system`）**：
  ```bash
  grep -E '^(TAP_CODE_LISTEN|TAP_CODE_ORIGINS)=' "${XDG_CONFIG_HOME:-$HOME/.config}/tap-code/server.env" 2>/dev/null || true
  curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | bash && \
    curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh | bash -s -- --preview
  # 如原先配置过自定义监听地址或反向代理来源，请附在末尾：--listen 127.0.0.1:3001 --origin https://tap.example.com
  ```
- **Windows 执行内核（普通用户 PowerShell）**：
  ```powershell
  Select-String -Path "$env:APPDATA\tap-code\server.env" -Pattern '^(TAP_CODE_LISTEN|TAP_CODE_ORIGINS)=' -ErrorAction SilentlyContinue
  powershell -NoProfile -Command "irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.ps1 | iex"
  if ($LASTEXITCODE -eq 0) {
    $env:TAP_CODE_CHANNEL = 'preview'
    # $env:TAP_CODE_LISTEN = '127.0.0.1:3001'
    # $env:TAP_CODE_ORIGIN = 'https://tap.example.com'
    irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 | iex
  }
  ```
- **Windows / Android / iPhone 客户端重装**：无需先卸载旧应用（卸载手机应用会清除手机本地保存的服务器列表）。Windows 直接重新运行最新 `-setup.exe` 覆盖安装；Android 直接打开最新 `.apk` 覆盖安装；iPhone 使用与原先相同的签名工具及同一 Apple ID 重新签名覆盖安装。
- **Mac 客户端终端重装**（应用无法启动时的命令行覆盖替换，保留全部已存服务器与设置）：
  ```bash
  (
    set -euo pipefail
    APP="/Applications/Tap Code.app"
    NEW="/Applications/Tap Code.new.app"
    WORK=$(mktemp -d)
    trap 'hdiutil detach "$WORK/mnt" -quiet 2>/dev/null || true; rm -rf "$WORK" "$NEW"' EXIT
    URL=$(curl -fsSL "https://api.github.com/repos/tapaixx/Tap-Code/releases?per_page=100" |
      grep -o 'https://[^"]*/app-[^"]*-macos-unsigned\.dmg"' | tr -d '"' |
      sed -E 's#.*/app-(pre-)?([0-9.]+)/.*#\2 &#' | sort -V | tail -n 1 | cut -d ' ' -f 2)
    cd "$WORK"
    curl -fL --progress-bar -O "$URL"
    curl -fsSL "$URL.sha256" | shasum -a 256 -c -
    mkdir mnt
    hdiutil attach "$(basename "$URL")" -nobrowse -readonly -mountpoint "$WORK/mnt" -quiet
    rm -rf "$NEW"
    ditto "mnt/Tap Code.app" "$NEW"
    if pgrep -x Tap-Code-Client >/dev/null; then
      osascript -e 'tell application id "com.tap-code.client" to quit' || true
      for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -x Tap-Code-Client >/dev/null || break; sleep 1; done
    fi
    if pgrep -x Tap-Code-Client >/dev/null; then
      echo "Tap Code 仍在运行，请先退出后重新执行。" >&2
      exit 1
    fi
    rm -rf "$APP"
    mv "$NEW" "$APP"
    open "$APP"
  )
  ```

#### 在 Linux 网页端提交停止或卸载后的 SSH 核对

网页端「设置 → 执行内核」提交停止或卸载后，连接断开并不代表后台任务已结束，请按页面给出的命令经 SSH 核对：
- 查看结果状态：`cat -- '<部署目录>/service-operations/<操作编号>/state'`（`completed` 为完成，`failed`／`cancelled` 为未完成）；
- 查看维护单元日志：`journalctl --user -u tap-code-maint-<操作编号前 16 位>.service`（系统级换为 `sudo journalctl -u …`）；
- 重新启动已停止的服务：`tap-code start` 或 `systemctl --user start tap-code.service`（系统级加 `sudo`）。

#### 早期部署方式迁移说明

- **早期 Linux 独立服务管理器（`127.0.0.1:3199/manage/`）**：已移除。以原系统用户重新下载并执行新版 `install.sh`（按原部署附带 `--preview`、`--name` 或 `--system`），脚本会在保留现有执行内核版本、会话、数据与凭据的前提下自动清理旧服务管理器；若旧部署曾配置第二个网页端口 `TAP_CODE_APP_LISTEN`，迁移反向代理与书签后执行 `tap-code install --app-listen off` 关闭旧入口。
- **早期 macOS 托管应用（旧 `com.tap-code.app`）**：在 Mac 客户端「本机执行内核」点击「迁移至 LaunchAgent」（或终端执行 `tap-code migrate-launch-agent`），自动保留配置与数据迁移至 LaunchAgent 并将旧托管应用移至废纸篓（详见 [部署说明](docs/deployment.md)）。

</details>

---

## 命令参考

以下收录全部安装、卸载与实例管理脚本的完整参数、退出码与目录结构（默认实例名为 `tap-code`；非默认实例在命令前加 `--name NAME` 或直接调用以实例名命名的命令；Linux 系统级 `--system` 实例的所有管理命令均须加 `sudo`）：

<details>
<summary><strong>1. install.sh 与 uninstall.sh（Linux / macOS 安装与卸载脚本参数）</strong></summary>

### install.sh

```text
用法：install.sh [--name NAME] [--preview | --dev] [--version VER] [--system] [--listen ADDR]
                  [--origin URL]… [--no-start] [--help]
```

| 选项 | 默认值 | 可否重复 | 权限 | 说明 |
|---|---|---|---|---|
| `--name NAME` | `tap-code` | 否（「--name 只能指定一次。」） | — | 实例名称：小写字母开头，只含小写字母、数字与 `-`，最长 64 个字符（否则「实例名称格式有误。」）；不能以 `-manager`、`-retained`、`-frontend` 结尾（「实例名称格式有误：不能以 -manager、-retained、-frontend 结尾。」）；服务、命令与目录均以它命名 |
| `--preview` | 正式版 | 可以（无影响） | — | 安装预览版；之后的更新也从预览版频道获取。正式版发布前必须给出；不能与 `--dev` 同时指定 |
| `--dev` | 正式版 | 可以（无影响） | — | 安装私有仓库开发版并开启实例开发环境；须通过 `TAP_CODE_REPO` 指定私有仓库，并通过 `TAP_CODE_GITHUB_TOKEN` 或已登录的 `gh` 提供访问权限；不能与 `--preview` 同时指定 |
| `--version VER` | 最新版本 | 否（「--version 只能指定一次。」） | — | 安装指定版本的执行内核（例如 `0.1`、`pre-0.1.3` 或 `dev-0.1.3`），不查询发布列表；格式不符时显示「版本号格式有误。请使用例如 0.1、pre-0.1.3 或 dev-0.1.3。」并返回 2。指定 `pre-*` 自动设为预览版频道，指定 `dev-*` 自动设为开发版频道 |
| `--system` | 普通用户的 systemd 用户服务 | 可以（无影响） | 需要 root | 安装为 Linux 系统服务。root 未给出时提示「系统级安装需要明确指定 --system。建议以日常使用 CLI 的普通用户安装。」，普通用户给出时提示「--system 需要 root 权限。」 |
| `--listen ADDR` | `127.0.0.1:3001` | 否（「只能指定一个监听地址；旧版 --listen 曾指向服务管理器。」） | — | 监听地址：`IP:PORT`（如 `127.0.0.1:3001`、局域网 `192.168.x.x:3001`、Tailscale `100.x.x.x:3001`，IPv6 加方括号如 `[::1]:3001`）或 `docker:NETWORK[:PORT]`（该 Docker 网络网关地址，端口默认 3001）；监听单一非回环 IP 时执行内核自动同时绑定本机 `127.0.0.1` 同端口。安装脚本参数不直接接受主机名、`0.0.0.0`、`[::]`（可信内网需监听 `0.0.0.0` 请在安装后编辑 `server.env` 的 `TAP_CODE_LISTEN`） |
| `--origin URL` | 无 | 可以，重复值只写一次 | — | 允许的网页来源：`http://` 或 `https://` 加主机与可选端口，不能含路径或通配符。经反向代理或 Tailscale 访问时填写 |
| `--no-start` | 安装后启动 | 可以（无影响） | — | 只安装，不启动 |
| `--help`、`-h` | — | — | — | 显示用法，不做任何更改 |

- 仅在新安装时写入 `--listen`、`--origin` 与频道；已安装实例再次运行保持原有版本、设置与运行状态。
- 环境变量 `TAP_CODE_REPO` 指定下载仓库（默认 `tapaixx/Tap-Code`）；安装私有仓库时可通过 `TAP_CODE_GITHUB_TOKEN` 提供读取权限（公开仓库正式版与预览版不发送该令牌）；匿名 API 配额耗尽时可登录 `gh` 或用 `--version` 指定版本。
- 兼容旧版参数：`--adopt-existing`、`--with-core`、`--no-app`（接受但无作用）；`--core-listen ADDR`（视为 `--listen ADDR`）；`--app-listen off`（仅接受 `off`，终端确认实例名后移除旧部署第二入口）；`--workspace-url`、`--allow-all-origins`（报错返回 `2`，提示改用 `--origin`）。

```bash
bash install.sh --preview
bash install.sh --version pre-0.1.3
bash install.sh --preview --name tap-test --listen 127.0.0.1:3011
bash install.sh --preview --origin https://tap.example.com --origin https://tap.example.ts.net
bash install.sh --preview --listen docker:proxy_net
sudo bash install.sh --preview --system
```

### uninstall.sh

```text
用法：uninstall.sh [--name NAME] [--system] [--purge] [--dry-run] [--yes --confirm-name NAME] [--help]
```

| 选项 | 默认值 | 可否重复 | 权限 | 说明 |
|---|---|---|---|---|
| `--name NAME` | `tap-code` | 否 | — | 要卸载的实例 |
| `--system` | 当前用户的实例 | 可以（无影响） | 需要 root；仅 Linux | 卸载系统级实例。root 必须给出，普通用户与 Mac 不能给出 |
| `--dry-run` | 执行卸载 | 可以（无影响） | — | 只列计划，不停止服务、不做任何更改 |
| `--purge` | 保留数据 | 可以（无影响） | — | 同时删除本实例的执行内核数据目录、数据定位记录与 `service-operations`，不可恢复 |
| `--yes` | 交互确认 | 可以（无影响） | — | 非交互同意；必须同时给出 `--name` 与完全一致的 `--confirm-name` |
| `--confirm-name NAME` | — | 以最后一个为准 | — | 非交互确认的实例名称，必须与 `--name` 完全一致 |
| `--help` | — | — | — | 显示用法，不读取部署（不接受 `-h`） |

- 交互确认始终从控制终端（`/dev/tty`）读取：一般卸载输入实例名，`--purge` 输入 `删除数据 NAME`；无控制终端且未完整提供 `--name NAME --yes --confirm-name NAME` 时返回 `2` 且零更改。

```bash
bash uninstall.sh --dry-run
bash uninstall.sh --name tap-test
bash uninstall.sh --name tap-test --yes --confirm-name tap-test
sudo bash uninstall.sh --system --purge
```

</details>

<details>
<summary><strong>2. tap-code（Linux / macOS 实例管理命令与子命令参数）</strong></summary>

```text
tap-code [--name NAME] <命令> [选项]
```

普通用户命令位于 `~/.local/bin/tap-code`，系统级位于 `/usr/local/bin/tap-code`（`--name NAME` 须写在子命令之前）。

#### 安装：install

```text
tap-code install [--listen IP:PORT|docker:NETWORK[:PORT]] [--origin URL]…
                 [--channel stable|preview|dev] [--web-bundle DIR]
                 [--no-start] [--no-build] [--app-listen off]
```

一般用户请直接使用 `install.sh`；手动解压发布包或在源码仓库本地构建安装时使用此子命令：

| 选项 | 默认值 | 可否重复 | 说明 |
|---|---|---|---|
| `--listen ADDR` | `127.0.0.1:3001` | 否 | `IP:PORT` 或 `docker:NETWORK[:PORT]`；只在新安装时写入 |
| `--origin URL` | 无 | 可以，重复值只写一次 | 允许的 HTTP/HTTPS 来源；只在新安装时写入 |
| `--channel stable\|preview\|dev` | 与所装版本相同 | 可以，以最后一个为准 | 更新频道；已安装时请改用 `tap-code channel` |
| `--web-bundle DIR` | 无 | 否 | Linux 专用：将解开的网页客户端包安装至 `web-client/`（`install.sh` 自动传入，先校验兼容等级） |
| `--no-start` | 安装后启动 | 可以（无影响） | 只安装，不启动 |
| `--no-build` | 构建 | 可以（无影响） | 仅源代码安装：使用已构建的产物 |

#### 更新、服务诊断、凭据与卸载子命令

| 命令 | 说明 |
|---|---|
| `tap-code update [--channel stable\|preview]` | 下载频道最新版本并切换；执行内核未改动时仅替换网页不重启 |
| `tap-code update --local-build` | 仅源代码安装：在本机构建最新提交并切换（Linux 同步切换网页客户端） |
| `tap-code apply DIR [--web WEBDIR]` | 切换到已下载的版本目录（或 `tap-code apply --web WEBDIR` 仅热切换网页端） |
| `tap-code channel [stable\|preview]` | 查看或更改更新频道 |
| `tap-code rollback` | 回退至上一个完整版本（Linux 若现有网页端不兼容会一并换回兼容版本） |
| `tap-code rollback --web` | Linux 专用：仅将网页客户端换回上一版，不重启执行内核 |
| `tap-code status` | 显示版本、监听地址、数据与配置路径、健康检查及服务状态 |
| `tap-code doctor` | 检查监听地址安全性、CLI 可用性与部署设置 |
| `tap-code logs` | 跟随查看服务日志（对应 `journalctl [--user] -u tap-code`） |
| `tap-code start` / `stop` / `restart` | 启动（并设自启）、停止、重启服务（受保管会话在停止与重启期间均保持运行） |
| `tap-code run` | LaunchAgent 内部启动入口，服务运行期间请勿手动执行 |
| `tap-code token create [--label NAME]` | 创建新访问凭据（JSON 输出，凭据明文仅显示一次） |
| `tap-code token list` / `token revoke ID` | 列出访问凭据（不含明文）或按 ID 撤销凭据 |
| `tap-code [--name NAME] uninstall [选项]` | 与 `uninstall.sh` 共用同一套卸载流程（root 执行自动按系统级处理，`--yes` 须显式在 `uninstall` 前给出 `--name`） |
| `tap-code migrate-launch-agent` / `retire-app [APP]` | macOS 旧版托管应用迁移至 LaunchAgent 及清理专用命令 |

</details>

<details>
<summary><strong>3. install.ps1、uninstall.ps1 与 tap-code（Windows PowerShell 脚本参数）</strong></summary>

### install.ps1

```text
用法：install.ps1 [-Name NAME] [-Preview | -Dev] [-Version VER] [-Listen IP:PORT] [-Origin URL]...
                  [-NoStart] [-NoPath] [-NoCredential] [-Help]
```

| 选项 | 默认值 | 可否重复 | 说明 |
|---|---|---|---|
| `-Name NAME` | `tap-code` | 否 | 实例名称（小写字母开头，仅含小写字母、数字与 `-`，不能以 `-manager`、`-retained`、`-frontend` 结尾） |
| `-Preview` | 正式版 | 否 | 安装 `preview` 频道（正式版发布前须指定；不可与 `-Dev` 同时指定） |
| `-Dev` | 正式版 | 否 | 安装私有仓库 `dev` 开发版并启用实例开发环境（需配合 `TAP_CODE_REPO` 与 `TAP_CODE_GITHUB_TOKEN` 或 `gh` 登录） |
| `-Version VER` | 最新版本 | 否 | 安装指定版本（如 `0.1`、`pre-0.1.3`、`dev-0.1.3`），不查询发布列表 |
| `-Listen IP:PORT` | `127.0.0.1:3001` | 否 | 监听地址（支持本机回环、局域网 IP、Tailscale IP，IPv6 加方括号；监听单一非回环 IP 时自动同时绑定本机 `127.0.0.1` 同端口。安装脚本参数不直接接受主机名、`0.0.0.0`、`[::]`；安装后可在桌面客户端「设置 → 访问与连接 → 局域网访问」或编辑 `server.env` 开启 `0.0.0.0` 监听） |
| `-Origin URL` | 无 | 可以（字符串数组） | 反向代理来源（仅接受 `http://` 或 `https://`，不可含路径或通配符） |
| `-NoStart` | 安装后启动 | 否 | 仅安装与配置，不立即启动执行内核 |
| `-NoPath` | 加入当前用户 PATH | 否 | 不修改当前用户 `HKCU\Environment\Path` |
| `-NoCredential` | 首次安装显示凭据 | 否 | 不创建首次访问凭据（供 Windows 桌面客户端安装本机内核时内部调用） |
| `-Help` | — | — | 显示用法并返回 0 |

通过 `irm ... | iex` 执行时支持环境变量 `TAP_CODE_CHANNEL=preview|dev`、`TAP_CODE_VERSION`、`TAP_CODE_NAME`、`TAP_CODE_LISTEN`、`TAP_CODE_ORIGIN`（逗号分隔）、`TAP_CODE_REPO`、`TAP_CODE_GITHUB_TOKEN`；显式参数优先。

### uninstall.ps1

```text
用法：uninstall.ps1 [-Name NAME] [-Purge] [-DryRun] [-Yes -ConfirmName NAME] [-Help]
```

| 选项 | 默认值 | 说明 |
|---|---|---|
| `-Name NAME` | `tap-code` | 要卸载的实例名称 |
| `-Purge` | 保留数据 | 一并删除 `%LOCALAPPDATA%\<实例>\data\` |
| `-DryRun` | 执行卸载 | 仅列出将移除与保留的路径、计划任务与 PATH 条目，不更改本机 |
| `-Yes` / `-ConfirmName NAME` | 交互确认 | 非交互卸载，须同时显式指定 `-Name NAME -Yes -ConfirmName NAME` |
| `-Help` | — | 显示用法并返回 0 |

### tap-code（Windows 实例命令）

位于 `%LOCALAPPDATA%\<实例>\bin\<实例>.cmd`（转发至 `tap-code.ps1`，支持前置选项 `--name NAME`、`--log PATH`、`--delay SEC`），提供与 Linux 一致的子命令：`status`、`start`、`stop`（核对 PID 与可执行文件路径，不中止保管程序与 CLI）、`restart`、`update [--channel stable|preview]`、`apply DIR [--web WEBDIR]`、`rollback`、`channel [stable|preview]`、`logs [-n 行数] [-f]`、`token create|list|revoke` 与 `uninstall`。

</details>

<details>
<summary><strong>4. 退出码与各平台文件路径对照表</strong></summary>

### 统一退出码（`install.*`、`uninstall.*`、`tap-code`）

| 退出码 | 含义 |
|---|---|
| `0` | 成功；显示用法（`--help`）；演练模式（`--dry-run`）；未发现目标实例无需卸载 |
| `1` | 执行失败或安全检查未通过：缺少依赖工具、平台不支持、正式版尚未发布、下载／校验／健康检查／服务操作失败、应用失败自动回退或卸载中途失败（数据保留，可重试） |
| `2` | 参数或确认有误：未知选项、格式有误、`--system` 权限不符、名称非受管执行内核实例、交互确认不符或缺少非交互确认参数 |

### Linux 与 macOS 路径对照（默认实例 `tap-code`）

| 内容 | Linux／macOS 普通用户 | Linux 系统级（`--system`） |
|---|---|---|
| 执行内核版本目录 | `~/.local/share/tap-code/releases/<版本>/` | `/usr/local/lib/tap-code/releases/<版本>/` |
| 当前与待切换指针 | `~/.local/share/tap-code/current`、`pending/` | `/usr/local/lib/tap-code/current`、`pending/` |
| 独立网页客户端（仅 Linux） | `~/.local/share/tap-code/web-client/` | `/usr/local/lib/tap-code/web-client/` |
| 数据（数据库、凭据、回放、自定义插件／主题） | `~/.local/share/tap-code/data/` | `/var/lib/tap-code/` |
| 部署配置文件 | `~/.config/tap-code/server.env` | `/etc/tap-code/server.env` |
| 服务单元 | Linux：`~/.config/systemd/user/tap-code.service`<br>macOS：`~/Library/LaunchAgents/com.tap-code.tap-code.plist` | `/etc/systemd/system/tap-code.service` |
| 命令入口 | `~/.local/bin/tap-code` | `/usr/local/bin/tap-code` |
| 服务日志 | Linux：`journalctl --user -u tap-code`<br>macOS：`~/.local/share/tap-code/data/logs/server.log` | `sudo journalctl -u tap-code` |
| 卸载后数据定位记录 | `~/.local/state/tap-code-retained/data.json` | `/var/lib/tap-code-retained/data.json` |

（设置 `XDG_DATA_HOME`、`XDG_CONFIG_HOME`、`XDG_STATE_HOME` 时普通用户路径以环境变量为准；macOS 桌面客户端本地设置保存在 `~/Library/Application Support/com.tap-code.client`。）

### Windows 路径对照（当前用户，默认实例 `tap-code`）

| 内容 | 路径 |
|---|---|
| 执行内核版本与当前指针 | `%LOCALAPPDATA%\tap-code\releases\<版本>\`、`current`（目录联结）与 `current.txt`、`pending\` |
| 数据与运行日志 | `%LOCALAPPDATA%\tap-code\data\`（日志位于 `data\logs\tap-code.log`） |
| 命令入口与部署配置 | `%LOCALAPPDATA%\tap-code\bin\tap-code.cmd`、`%APPDATA%\tap-code\server.env` |
| 登录自动启动任务 | 任务计划程序 `Tap-Code-tap-code`（当前用户，有限权限） |
| Windows 桌面客户端安装位置 | `%LOCALAPPDATA%\Programs\Tap-Code` |

</details>

---

## 源代码结构

Tap Code 由 Rust 执行内核与 Flutter 全平台客户端组成，置于同一仓库的不同子目录中（`Cargo.toml` 与 `pubspec.yaml` 不在仓库根目录）：

| 目录 | 内容 | 语言与工具 |
| --- | --- | --- |
| [`server/`](server) | 执行内核：接口、实时流、官方 CLI 会话解析（Harness）、会话守护与存储，工程文件为 `server/Cargo.toml` | Rust |
| [`app/`](app) | 网页、macOS、Windows、iOS 与 Android 统一客户端，工程文件为 `app/pubspec.yaml` | Dart（Flutter） |
| [`bridge/`](bridge) | HTML 预览页面注入的视觉标注脚本 | TypeScript |
| [`plugins/`](plugins) | 默认插件与插件接口类型定义 | TypeScript |
| [`themes/`](themes) | 默认主题包 | JSON、CSS |
| [`scripts/`](scripts) | 跨平台构建、安装、卸载、签名与发布校验脚本 | Shell、PowerShell、Node.js |
| [`docs/`](docs) | [源码构建说明](docs/building.md)、[部署运维详解](docs/deployment.md)、[共享文件夹说明](docs/shared-folders.md)、[互动式卡片说明](docs/ui-cards.md)与扩展文档 | Markdown |

根目录 `package.json` 仅用于构建与测试标注脚本、默认插件和主题；`.source-sync.json` 与 `ios-source-preview.json` 由发布与源码同步流程自动维护。

## 许可与版权

- **项目授权**：Tap Code 自身源码采用 [Apache License 2.0](LICENSE) 授权；随附字体、图标与第三方依赖保留各自原有授权，详见 [第三方许可清单](THIRD_PARTY_LICENSES.md)。
- **第三方标识**：界面与文档中提及的 Claude Code、Codex、Antigravity 名称、标识与像素角色，版权与商标权分别归属 Anthropic、OpenAI 与 Google，仅用于指明对应 CLI，不在本项目 Apache License 2.0 授权范围内；Tap Code 与上述厂商无隶属、合作或背书关系。
- **参与贡献与安全反馈**：贡献流程见 [参与贡献](CONTRIBUTING.md)；安全漏洞请通过 [私密漏洞报告](https://github.com/tapaixx/Tap-Code/security/advisories/new) 提交，请勿在公开 Issue 中披露。
