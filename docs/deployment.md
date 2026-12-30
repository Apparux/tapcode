# 部署 Tap-Code

执行内核（`Tap Code Core`，Releases 标签 `core-*`）与客户端（`Tap Code`，Releases 标签 `app-*`，含四个原生客户端及网页客户端）完全解耦发布与更新。按设备用途选择安装项：

- **macOS（Apple 芯片）与 Windows（x64）个人电脑**：下载并安装桌面客户端 `Tap Code`（`.dmg` 或 `-setup.exe`）即可。如需在本机运行 CLI，可在客户端登录页「本机执行内核」一键下载安装，无需手动下载 `tap-code-kernel-*` 压缩包；仅连接远程服务器时本机无需安装执行内核。桌面客户端自带网页客户端资源（`web-bundle`），在客户端打开并直连本机回环执行内核期间通过 WebSocket 租约动态挂载至同一端口，关闭桌面客户端后网页端立即停止提供，后台执行内核与 CLI 会话继续运行。
- **Linux 服务器与开发机**：以运行 CLI 的普通用户执行 `install.sh`，脚本自动将纯执行内核安装至 `releases/`，并同时将独立网页客户端（`Tap-Code-<ver>-web.tar.gz`）安装至 `web-client/`，同一监听端口提供网页、API 与 WebSocket；网页客户端与执行内核在「设置 → 版本与更新」中各自独立切换频道、配置开发环境与更新。
- **iPhone / iPad 与 Android 手机**：仅作为客户端连接已运行的执行内核，手机不安装或运行执行内核。已有 HTTPS 地址时可直接使用手机浏览器（iOS 添加到主屏幕后支持 Web Push），也可安装 Android `.apk` 或通过 SideStore／AltStore 订阅源安装 iOS `.ipa`。
- **所有原生客户端（Windows、macOS、Android、iOS）**：客户端更新直接向 GitHub Releases 查询与下载，不依赖任何已连接的执行内核；在未登录的登录页、离线重连卡、版本不兼容阻断页以及「设置 → 版本与更新」中均可独立检查、切换频道并维护客户端本地开发环境。

> 执行内核发布包采用纯执行内核格式（`tap-code-kernel-*`），不再附带网页客户端、默认插件或默认主题；新版部署工具与更新器同时兼容纯执行内核包与历史过渡版本（`tap-code-core-*`）。

面向用户的完整安装流程与命令参考见公开发布仓库的说明（<https://github.com/tapaixx/Tap-Code>）；本文补充权限、代理、停机、卸载、迁移与故障排查的细节。

> 2026-12-09 起移除独立服务管理器（Manager，`127.0.0.1:3199/manage/`）及其安装方式。旧部署的迁移见[从旧的服务管理器迁移](#从旧的服务管理器迁移)。

## 先想清楚权限

持有访问凭据（token 或设备凭据）的人，能以执行内核所在的操作系统用户的身份执行任何命令——打开终端、让 CLI 读写这个用户碰得到的文件、访问它连得到的网络。以 root 运行就等于把整台机器交出去。

- 用普通用户运行。最简单是你自己的登录用户：CLI 直接用你已经登录好的 `~/.claude`、`~/.codex`，但它也碰得到你所有的文件。想跟自己的文件隔开，就新建一个专用用户（`sudo useradd --create-home --shell /bin/bash tapcode`），以那个用户登录 CLI、放项目，再以它安装。
- 系统级部署须由 root 执行并明确加 `--system`；普通用户加 `--system` 会被拒绝。安装完成时提示「此执行内核以 root 运行。持有访问凭据的设备可以操作本机的 root 终端。」
- 执行内核默认监听 `127.0.0.1:3001`，也可按需监听局域网或 Tailscale 内网地址。跨网或公网环境建议通过 HTTPS 反向代理（Caddy、Nginx、Traefik）、Tailscale／WireGuard 或 SSH 隧道连入；可信家庭／办公局域网或 Tailscale 组网可在 Mac／Windows 客户端「设置 → 访问与连接 → 局域网访问」开启对外监听（或在安装时通过 `--listen` 指定内网 IP、在 `server.env` 中配置 `TAP_CODE_LISTEN`）。切勿在带公网网卡的主机上把明文端口直接暴露到公网：命令行安装参数 `--listen` 默认拒绝直接传入 `0.0.0.0`，执行内核监听 `0.0.0.0` 启动时与 `tap-code doctor` 也会记录提醒。云主机的内网网卡也可能映射到公网，不要仅靠地址前缀判断安全。
- 来源只放自己的：经反向代理时用 `--origin` 写你的 https 网址（可以给出多个），不要为了方便放开所有来源；反向代理要保留 `Host`、`Origin` 与 WebSocket 升级。
- 推送通知要 https 网址，执行内核要能连到 Apple、Google、Mozilla 的推送服务。
- 凭据要能收回：「设置 → 设备与登录」能看每台设备、单独退出、撤销 token；新设备可以扫码登录（二维码里没有长期凭据）。丢了设备就在这里撤销——任何一把凭据都能再建新的 token，所以要把可疑的都撤掉。

## 安装

需要 Linux x64、systemd、curl、tar、sha256sum 与 python3（安装与卸载脚本用它检查参数、安装包与路径；macOS 见「在 macOS 上运行」）；Claude Code、Codex 要先以运行 Tap-Code 的那个用户装好并登录。从发布包安装不需要 git、Node.js 与 Rust：

```bash
curl -fsSLO https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh
less install.sh                              # 查看脚本
bash install.sh --preview                    # 普通用户：systemd 用户服务
sudo bash install.sh --preview --system      # 系统服务：root 且须明确加 --system
```

公开仓库目前只有预览版（`core-pre-*`／`app-pre-*` 独立标签），`/releases/latest` 尚未指向正式版：正式版发布前安装命令须加 `--preview`，发布后可省略。未加时安装脚本显示「尚未发布正式版。如需安装预览版，请加 --preview。」并返回 1，不自动改装预览版。`install.sh` 只在给出 `--preview`（或 `--version pre-*`）时向 `tap-code install` 传 `--channel preview`；未加时不传频道，新安装沿用安装包自身的频道，已安装的预览版实例重新运行也不会被提示切换到正式版。

安装脚本先解析并验证全部参数，按频道解析目标版本（正式版读取 `releases/latest` 跳转取得 `core-aa.bb`；预览版经 GitHub Releases 列表挑选带有本平台附件的最新一版；`--version VER` 直接下载指定版本且不查询 API），下载 `tap-code-kernel-<ver>-linux-x64.tar.gz`（指定历史过渡版本时回退 `tap-code-core-<ver>-linux-x64.tar.gz`）与 `.sha256`；Linux 新安装另行下载同一频道、与该执行内核兼容的网页客户端包 `Tap-Code-<ver>-web.tar.gz` 与 `.sha256`，在私有临时目录分别核对校验码与包内容，全部成功后才改动本机。随后执行包内的 `tap-code --name NAME install --web-bundle …`，以健康检查确认启动。参数有误时返回 2，不下载也不改动本机；下载、校验或安装失败返回 1。

- **首次访问凭据**：首次安装且没有任何凭据时，执行内核（`tap-code-server bootstrap-credential`）建立一把标签为「初始访问凭据」的 token，只向控制终端显示一次「首次访问凭据：…」与「请保存在密码管理器中。登录后可在“设置 → 设备与登录”配对其他设备并撤销此凭据。」，不写入日志、命令输出或文件；root 运行时前面另有一行 root 提醒。重跑安装、已有凭据、凭据曾发出后已撤销，都不再新建或重印。没有控制终端时不建立凭据，显示「没有控制终端，未创建首次访问凭据。请在服务器终端执行：NAME token create --label '恢复登录'」；在 Tap-Code 自己的终端里安装（带 `TAP_CODE_SESSION`）时，终端回放会保存输出，同样不建立凭据，显示「此终端会保存回放，未创建首次访问凭据。请改用 SSH 终端，或在其中执行：NAME token create --label '恢复登录'」。凭据遗失时同样执行该命令，不必重装。
- **安装摘要**：首次凭据先显示，安装摘要随后显示：「实例：NAME（当前用户|系统级）」「状态：运行中」（`--no-start` 时为「已安装，未启动」并加「请执行：NAME start」）「部署命令：…」「本机工作区：http://127.0.0.1:3001」与「远程连接请使用 SSH 隧道或 HTTPS 反向代理。请勿通过不受信任的网络发送访问凭据。」。普通用户未启用 linger 时之后另有「如需在退出登录后继续运行：loginctl enable-linger USER」，命令目录不在 `PATH` 时提示「请将 … 加入 PATH。」。
- **地址**：只设 `TAP_CODE_LISTEN`，默认 `127.0.0.1:3001`；同一地址提供 `/`、`/api/v1` 与 WebSocket。命令行参数 `--listen` 接受明确的 `IP:PORT`（如本机回环、局域网 `192.168.x.x:3001`、Tailscale `100.x.x.x:3001`，IPv6 加方括号）或 `docker:NETWORK[:PORT]`，监听单一非回环 IP 时自动同时监听本机 `127.0.0.1` 同端口；安装参数不直接接受主机名（如 `localhost:3001`）、`0.0.0.0` 或 `[::]`，`install.sh` 与 `tap-code install` 会显示「监听地址须为明确的 IP:PORT 或 docker:NETWORK[:PORT]，不能监听所有接口。」并返回 2（可信内网确需监听 `0.0.0.0` 时可在安装后编辑 `server.env` 中的 `TAP_CODE_LISTEN` 并重启）；找不到 Docker 网络的网关时显示「找不到 Docker 网络 NET 的网关。」并返回 1；摘要的网址不猜测公共域名。
- **远程访问**：SSH 隧道 `ssh -N -L 13001:127.0.0.1:3001 user@server` 后打开 `http://127.0.0.1:13001`；或 HTTPS 反向代理（见「反向代理」）、`tailscale serve`。
- **多实例**：`--name NAME` 安装另一份，各有自己的服务、程序、数据与设置，命令也以这个名称命名。名称须小写字母开头、只含小写字母、数字与 `-`；不能新装以 `-manager`、`-retained`、`-frontend` 结尾的实例（这些后缀留给旧服务管理器、数据定位记录与旧入口），显示「实例名称格式有误：不能以 -manager、-retained、-frontend 结尾。」并返回 2（`install.sh` 一律拒绝，`tap-code install` 只拒绝新装）。已安装的这类执行内核实例仍可用 `status`、`update`、`uninstall` 等命令操作；名称对应的单元不是本工具为同名执行内核写出的（例如属于旧服务管理器）时，所有命令（包括 `install`）与 `uninstall.sh` 都显示「名称 NAME 不是已安装的执行内核实例（可能属于旧服务管理器或其他用途），未更改本机。」并返回 2，不改动任何文件。
- **只装不启动**：`--no-start`，摘要状态为「已安装，未启动」，并提示「请执行：NAME start」。

公开安装脚本的全部选项、兼容旧参数与退出码见公开说明的「命令参考」。

## 部署命令

以下为发布包内 **`tap-code` 部署命令**的说明。手动部署时下载纯执行内核包 `tap-code-kernel-<ver>-linux-x64.tar.gz`（历史过渡版本为 `tap-code-core-<ver>-linux-x64.tar.gz`），解压后执行 `tap-code/tap-code install`：

- 纯执行内核包不含网页客户端：Linux 手动安装须另行下载同一频道、与该执行内核兼容的 `Tap-Code-<ver>-web.tar.gz`，解压后加 `--web-bundle <解压出的 tap-code-web 目录>`。新安装先按要安装的执行内核检查网页客户端包，不兼容时不改动本机。
- 历史过渡版本自带网页客户端，安装时自动放入 `web-client/`。
- 未装网页客户端时，打开网页显示「网页客户端尚未安装」；安装摘要会提示「网页客户端：尚未安装…」与补装方法：执行 `tap-code update`（执行内核已是最新时也会补装），无法访问 GitHub 时将网页客户端包传到本机并解压，再执行 `tap-code apply --web <解压出的 tap-code-web 目录>`。重新运行 `install.sh` 同样会补装，已安装的实例保留版本与设置。
- 在 Mac 上以命令全新安装执行内核且从未打开桌面客户端时，默认插件与主题须打开一次桌面客户端后才会出现。

`install` 新装时装成服务并启动，通过健康检查才算完成。已有执行内核时再执行 `install` 显示「执行内核已安装；保留现有版本、设置和运行状态。」与安装摘要，并处理旧服务管理器与旧入口的迁移，不改版本、监听地址、来源、频道与运行状态；更新请用 `tap-code update`。此时给出的设置不会生效，并提示改法：

- `--listen`、`--origin`：「未应用 --listen 或 --origin：此实例已安装。」与「请编辑 ENV_FILE 中的 TAP_CODE_LISTEN 或 TAP_CODE_ORIGINS，然后执行：NAME restart」「TAP_CODE_LISTEN 只接受 IP:PORT；使用 Docker 网络时请填写该网络的网关 IP。」（`docker:NETWORK` 只在新安装时由 `--listen` 换算；`tap-code doctor` 与监听所有接口的警告使用同一提示）。
- 与现有频道不同的 `--channel`：「未应用 --channel：此实例已安装。请执行：NAME channel X」。`install.sh` 只在给出 `--preview` 时传频道，因此只有正式版实例加 `--preview` 重跑时出现。
- 新安装中途中断（留有未完成的标记）时，再次执行会继续启动并补发首次凭据。

`tap-code --help` 显示中文用法并返回 0；不带命令或参数有误时返回 2。`--name NAME` 写在命令之前。选项：

- `--listen IP:端口`：执行内核监听的地址，默认 `127.0.0.1:3001`，不接受主机名与 `0.0.0.0`、`[::]`。反向代理跑在 Docker 里时用 `--listen docker:网络名[:端口]`，脚本换成那个 Docker 网络的网关（例如 `proxy_net` 的 `172.18.0.1:3001`），容器可以连接，外部无法连接，不必监听 `0.0.0.0`。监听这类对外的单一地址时，执行内核同时监听本机 `127.0.0.1` 的同一端口，本机工具仍可连接：开发服务器（Vite 把 `/api` 转到 `127.0.0.1:3001`）、SSH 隧道、`tailscale serve`。
- `--origin https://tap.example.com`：写进 `TAP_CODE_ORIGINS`；可以重复给出，重复的值只写一次。只接受 `http://` 或 `https://` 加主机与可选端口。
- `--channel stable|preview`：之后从哪个频道更新，默认与所安装版本的频道相同；其他值返回 2。
- `--no-start`：只装不启动。

从源码安装（要改 Tap-Code 自己，或这台机器的平台没有发布包）：需要 git、Node.js 22+ 与 npm、Rust stable（cargo）。`git clone` 之后执行 `scripts/tap-code.sh install`，先在本机构建再装（每一步有内存上限，见「更新」）；`--no-build` 用已经建好的结果。

普通用户安装时：`loginctl enable-linger "$USER"` 让退出登录后服务继续运行（执行一次即可，可能要输入密码）；`tap-code` 命令装在 `~/.local/bin`，不在 `PATH` 里时脚本会提醒。

| 内容                           | root（系统服务）                                  | 普通用户（systemd 用户服务）                            |
| ------------------------------ | ------------------------------------------------- | ------------------------------------------------------- |
| 程序（执行内核版本）           | `/usr/local/lib/tap-code/releases/<版本>/`        | `~/.local/share/tap-code/releases/<版本>/`              |
| 正在用的执行内核版本           | `/usr/local/lib/tap-code/current` → 其中一份      | `~/.local/share/tap-code/current` → 其中一份            |
| 下载好、尚未切换的执行内核     | `/usr/local/lib/tap-code/pending/<版本>/`         | `~/.local/share/tap-code/pending/<版本>/`               |
| 独立网页客户端（Linux）        | `/usr/local/lib/tap-code/web-client/`             | `~/.local/share/tap-code/web-client/`                   |
| 数据（SQLite、凭据摘要、回放） | `/var/lib/tap-code`（0700）                       | `~/.local/share/tap-code/data`（0700）                  |
| 自己做的插件与主题             | `/var/lib/tap-code/plugins/<id>/`、`themes/<id>/` | `~/.local/share/tap-code/data/plugins/<id>/`、`themes/` |
| 设置（监听地址、来源、PATH）   | `/etc/tap-code/server.env`（0600）                | `~/.config/tap-code/server.env`（0600）                 |
| 服务                           | `/etc/systemd/system/tap-code.service`            | `~/.config/systemd/user/tap-code.service`               |
| 命令                           | `/usr/local/bin/tap-code` → 正在用的版本带的脚本  | `~/.local/bin/tap-code` → 正在用的版本带的脚本          |

每个执行内核部署版本只包含纯执行内核（`tap-code-server`）、部署脚本（`tap-code`）与 `release.json`（版本号、频道、接口兼容等级及各 CLI 对话解析版本）。Linux 的网页客户端、默认插件、默认主题与标注脚本独立安装在 `<部署目录>/web-client/releases/<版本>/`（由 `web-client/current` 指向当前启用版本，`web-client/installed.json` 记录版本与上一版；过渡格式的执行内核包附带的网页客户端也放入该目录）；macOS 与 Windows 的网页客户端随桌面客户端分发（Mac 位于 `Tap Code.app/Contents/Resources/web-bundle`，Windows 位于 `%LOCALAPPDATA%\Programs\Tap-Code\data\web-bundle`），在桌面客户端运行期间经本机回环租约挂载。自己做的插件与主题放在数据目录的 `plugins/<id>/`、`themes/<id>/`，换版本或未挂载网页端时均保留可用。服务的工作目录是数据目录，不依赖源码仓库。

CLI 是照 `server.env` 里的 `PATH` 找的（安装时记下当时的 `PATH`）；之后装了新的 CLI，改这一行再 `tap-code restart`。服务只设 `UMask=0077`，新建的数据、回放、上传只有自己读得到。可选的加固会改变 CLI 能做的事，默认不加：`NoNewPrivileges=yes`（CLI 跑的命令不能再用 sudo、setuid 提权）、`ProtectSystem=full`（`/usr`、`/boot`、`/etc` 只读）——要加的话用 `systemctl [--user] edit tap-code` 写进 drop-in，脚本重写服务文件时不会动到。

## 在 Windows 上运行

Windows x64 直接以当前用户安装原生执行内核，无需管理员权限，也不修改系统级 `PATH` 或防火墙规则：

```powershell
$env:TAP_CODE_CHANNEL = 'preview'
irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 | iex
```

正式版发布后可省略 `$env:TAP_CODE_CHANNEL`。也可先下载 `install.ps1` 后传入 `-Preview`、`-Name`、`-Listen`、`-Origin`、`-NoStart`、`-NoPath` 等参数运行；全部选项与退出码见公开仓库说明（<https://github.com/tapaixx/Tap-Code>）。

| 内容 | 路径（当前用户，默认实例 `tap-code`） |
| --- | --- |
| 程序（发布版本） | `%LOCALAPPDATA%\tap-code\releases\<版本>\` |
| 正在使用的版本 | `%LOCALAPPDATA%\tap-code\current`（目录联结）与 `current.txt` |
| 数据（SQLite、凭据、回放、日志） | `%LOCALAPPDATA%\tap-code\data\` |
| 自己做的插件与主题 | `%LOCALAPPDATA%\tap-code\data\plugins\custom\<id>\`、`themes\custom\<id>\` |
| 配置文件（默认仅写 `TAP_CODE_LISTEN`） | `%APPDATA%\tap-code\server.env` |
| 管理命令（加入当前用户 `PATH`） | `%LOCALAPPDATA%\tap-code\bin\tap-code.cmd` |
| 登录自动启动 | 任务计划程序 `Tap-Code-tap-code`（当前用户、有限权限） |

- **自建插件与主题**：执行内核一律从数据目录的 `plugins\`、`themes\` 读取，自建的放在其中的 `custom\<id>\`（与设置中提示的位置一致）；第一次启动时，以前直接放在 `plugins\<id>\`、`themes\<id>\` 的自动移入 `custom\`。默认插件与主题由桌面客户端挂载的网页客户端提供。回退到此调整之前的版本时，自建的插件与主题需从 `custom\` 移回上一层才会显示。
- **首次访问凭据**：首次安装成功时，由 `tap-code-server.exe bootstrap-credential` 直接写入控制终端（`CONOUT$`）一次性显示，不写入日志或文件。
- **更新、回退与重启**：可在「设置 → 执行内核」中检查更新、下载并应用，也可回到上一版或重启服务，命令行支持 `tap-code update`、`tap-code rollback`、`tap-code restart` 与 `tap-code channel`。仅更新网页端时不重启执行内核；执行内核有改动时以脱离方式重启，受保管程序与正在运行的 CLI 保持运行，新版本健康检查未通过时自动切回上一版本并保留失败版本供排查。旧版本的 `tap-code-server.exe` 如仍被保管程序占用，延迟至后续清理。
- **停止与卸载**：`tap-code stop` 仅核对记录的 PID 与本实例目录内的 `tap-code-server.exe` 路径后停止后端进程，不按进程名称强杀，也不中止保管程序与 CLI。卸载可在桌面客户端面板操作，或在 PowerShell 运行 `tap-code uninstall`／`irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.ps1 | iex`（下载脚本后可执行 `.\uninstall.ps1 -DryRun` 演练或加 `-Purge` 清除 `data\`，默认保留 `data\`；非交互卸载须同时指定 `-Name`、`-Yes` 与 `-ConfirmName`）。
- **桌面客户端**：客户端版本页面附带 Windows 安装包 `Tap-Code-<ver>-windows-x64-setup.exe`（附 `.sha256` 与 `.sig`），仅为当前用户安装，无需管理员权限，之后可在客户端内更新；另附便携版 `Tap-Code-<ver>-windows-x64-unsigned.zip`。安装、更新与卸载步骤见「Flutter 原生客户端」。

## 在 macOS 上运行

日常管理请下载不含执行内核的「Tap Code」客户端（见下一节）。本节中的 `tap-code-kernel-<ver>-macos-arm64.tar.gz`（历史过渡版本为 `tap-code-core-<ver>-macos-arm64.tar.gz`）是**独立的执行内核部署载荷**，用于明确选择部署执行内核、更新现有服务及兼容旧版托管应用，不是 Mac 管理客户端安装包。

新部署由当前用户的 LaunchAgent 管理，无需 sudo。推荐在 Flutter 客户端的「本机执行内核」安装、启动、停止或更新。命令行可解压 `tap-code-kernel-<ver>-macos-arm64.tar.gz`，运行 `tap-code/tap-code install`。程序、凭据、数据和 `server.env` 沿用旧路径；换版本时仍使用原来的更新与自动回滚机制。

如果本机执行内核仍由旧版托管应用（旧 Tap-Code.app）管理（`~/.config/<名称>/service-app` 记有该应用的位置），可通过以下两种方式迁移到 LaunchAgent：

- 更新时自动迁移：在「设置 → 关于与更新」、Flutter 客户端的「更新内核」或终端执行 `<名称> update`，更新到包含此功能的版本时，部署工具先完成迁移，再切换版本。迁移失败时不切换版本，执行内核仍由旧版托管应用管理，提示中写明原因。
- 手动迁移：默认的 `tap-code` 部署在 Flutter 客户端的「本机执行内核」中选择「迁移至 LaunchAgent」并确认；其他名称的部署在终端执行 `<名称> migrate-launch-agent`（例如 `tap-test migrate-launch-agent`）。

迁移不删除记录和设置，版本、`server.env` 与访问凭据保持不变，「回到上一版」照常可用；执行内核会短暂重启，受保管的 CLI 会话由新内核接回（只更换网页客户端的更新，迁移时也会重启一次）。「设置 → 执行内核」、会话栏底部与 Flutter 客户端的「更新内核」在确认前写明会先迁移并移除旧版托管应用；「设置 → 执行内核」同时提示移除「登录时打开」，「更新内核」完成后显示部署工具给出的迁移结果与该提示。迁移前已停止的服务，迁移后仍为停止状态。服务名称改为 `com.tap-code.<名称>`，与旧版托管应用注册的 `com.tap-code.app.<名称>` 不冲突。仅安装新版客户端不会自动迁移服务。

迁移完成后，部署工具自动移除该部署的旧版托管应用：

1. 旧版托管应用正在运行时，先退出它。
2. 撤销旧版托管应用的访问凭据（名称为「Tap-Code 应用」），该凭据下登记的设备一并失效。Flutter 客户端使用名称为「Mac · Tap Code」的凭据，不受影响。
3. 将旧版托管应用移至废纸篓（不直接删除）。废纸篓中的 App 无法打开。
4. 删除旧版托管应用的设置与页面数据：偏好设置（`defaults delete <标识符>`）、`~/Library/WebKit/<标识符>` 与 `~/Library/Caches/<标识符>`。

部署工具只处理属于该部署的旧版托管应用：标识符为 `com.tap-code.app`（默认的 `tap-code` 部署）或 `com.tap-code.app.<名称>`，位置为迁移前 `service-app` 记录的位置。「Tap Code」（`com.tap-code.client`）与其他部署的 App 不受影响。旧版托管应用的「登录时打开」只能由旧版托管应用自身取消：如曾开启，请在「系统设置 → 通用 → 登录项与扩展」中移除 Tap-Code，迁移结果的最后一行也会提示。某一步未能完成（例如无法移至废纸篓）时只显示提示，迁移照常完成：未能移走的旧版托管应用内附带的部署脚本已更新，再次打开时提示「此部署已迁移到系统服务…」，不会接管执行内核。处理后执行 `<名称> retire-app` 重试。

`<名称> retire-app [App 的位置]` 也用于较早迁移、旧版托管应用仍保留的部署（较早的部署工具迁移时不移除旧版托管应用）。不指定位置时，依次查找迁移时记录的位置、`~/Applications/Tap-Code.app`、`~/Applications/Tap-Code (<名称>).app` 与 `/Applications` 中的同名 App；旧版托管应用位于其他位置（例如自行构建的 `macos/build/Tap-Code.app`）时须指定位置。该命令只接受属于该部署的 App；部署仍由旧版托管应用管理时拒绝执行，并提示先迁移。使用较早的部署工具迁移后，执行 `retire-app` 之前不要打开旧版托管应用：部分版本再次打开（包括登录时自动打开）会把执行内核重新交回旧版托管应用。所有旧版托管应用都移除后，可删除 `~/Library/Logs/Tap-Code`。

- 远程与局域网连接：执行内核默认监听 `127.0.0.1:3001`；推荐经 Tailscale（`tailscale serve --bg http://127.0.0.1:3001`）、SSH 隧道、HTTPS 反向代理或 iPhone 客户端的「附近连接」访问，无需开启 macOS 的「远程登录」。如在可信家庭或办公局域网及 Tailscale 组网内需直接访问，可在 Mac 客户端「设置 → 访问与连接 → 局域网访问」（或「本机执行内核」面板）开启「允许局域网访问」。
- Mac 睡眠时执行内核与 CLI 一起暂停，其他设备无法连接。需要随时可用时，在「系统设置」中防止自动睡眠，或运行 `caffeinate -s`（接通电源时有效）。
- macOS 不允许读取其他程序的环境变量：会话结束后脱离进程树的程序（例如 CLI 启动的后台服务）无法认出来自哪个会话，「本机」页不会把它们列为已删除会话留下的程序。仍在会话进程树中的程序照常归到会话。

## Flutter 原生客户端

`app/` 是唯一客户端，共用网页、iOS、Android、macOS 与 Windows 界面。Mac 版名为「Tap Code」（`Tap Code.app`，标识符 `com.tap-code.client`），窗口标题为「Tap Code」；Android 版应用标识为 `com.tapcode.client`。React 网页端与旧 Swift 托管应用已移除；旧部署须按上一节迁移至 LaunchAgent，安装包继续保留必要的迁移工具。

Mac 客户端可以独立管理当前用户的默认 `tap-code` 服务：在登录页、连接失败页或「设置 → 执行内核 → 本机执行内核」打开面板，可安装正式版或预览版、启动、停止、重启、按当前频道检查并应用更新，以及卸载。首次安装使用当前用户的 LaunchAgent，默认只监听 `127.0.0.1:3001`。安装后可从登录页的同一面板直接连接。

Windows 客户端同样可以管理当前用户的默认 `tap-code` 实例（入口与 Mac 相同，「设置 → 执行内核」中显示为「此电脑」）：安装运行客户端随附的 `install.ps1`，与在终端安装相同，从 GitHub Releases 下载并核对 `.sha256`，以当前用户运行、无需管理员权限，并注册登录计划任务 `Tap-Code-tap-code`；客户端安装时不显示首次访问凭据，而是另行创建标签为「Windows · Tap Code」的登录凭据，从登录页安装完成后直接连接。启动、停止、重启、更新与卸载（保留数据）运行已安装版本的 `tap-code.ps1`，与终端中的 `tap-code` 命令管理同一实例。

Mac 与 Windows 桌面客户端在「设置 → 访问与连接 → 局域网访问」（以及「本机执行内核」面板）提供「允许局域网访问」开关（默认关闭；管理远程执行内核时不提供开关，Linux 网页版与远程直连页面展示当前监听状态、检测到的局域网／Tailscale 网卡地址以及 `TAP_CODE_LISTEN` 与 `tailscale serve` 配置命令）：

- 开启时可选择监听所有网卡（`0.0.0.0:<端口>`）、本机某张网卡的私有 IPv4 地址（如 `192.168.x.x`、`10.x.x.x`，显示对应接口名如 `en0`）并指定端口，或选择「自定义」填写 `IPv4:端口`（仅支持 IPv4 地址，包括 `0.0.0.0`）。
- 应用前须确认明文传输风险：局域网内以 HTTP 明文传输，登录凭据、终端内容与文件可能被同一网络中的其他设备截获；浏览器会将该地址视为不安全来源，剪贴板、系统通知等功能可能无法使用；此设置在更换网络后仍然有效，「所有网卡」会对本机连接的所有网络开放（包括公共 Wi-Fi 与 VPN），离开可信网络前请关闭；指定具体网卡地址时，更换网络或本机 IP 变动后执行内核将无法启动，届时可在面板点击「改为仅本机」或重新选择地址；仅建议在可信的家庭或办公网络中使用；对外监听或更新执行内核后，macOS 防火墙可能询问是否允许传入网络连接，请选择允许。需要从外网或更安全地访问时，建议保持关闭并使用 Tailscale Serve（`tailscale serve --bg http://127.0.0.1:<端口>`）或 iPhone 客户端的「附近连接」。
- 确认后由原生助手预检目标地址与本机回环地址 `127.0.0.1:<端口>` 未被其他程序占用，经部署锁原子更新 `~/.config/tap-code/server.env` 中的 `TAP_CODE_LISTEN`（保留文件其余设置）并重启本机执行内核；端口被占用或启动失败时仅还原原监听地址并显示原因。更改端口后客户端会核对 `backendId` 并同步更新已保存的本机连接端口，如未自动恢复请重新连接本机执行内核。后续执行 `tap-code update` 或在客户端内更新执行内核不会将该地址重置回 `127.0.0.1`。
- Windows 客户端修改 `%APPDATA%\tap-code\server.env`，与 `tap-code.ps1` 使用同一把部署锁；对外监听后由 Windows 防火墙询问是否允许 `tap-code-server` 访问网络。
- 开启且执行内核运行中时，面板顶部常驻提醒「局域网访问已开启（明文传输）」，并显示可在手机浏览器打开的局域网网址（可复制）与二维码（执行内核停止时不显示常驻提醒与访问网址）；若当前指定的监听地址在本机当前网络中不可用（原生助手检测无法绑定）或手动配置的格式无效且执行内核未运行，面板隐藏「启动内核」，并在顶部显示提醒与「改为仅本机」恢复按钮；在可用网络中的 Tailscale、VPN 或 IPv6 单播地址停止后保留「启动内核」；关闭开关即恢复为 `127.0.0.1:<当前端口>`。

iPhone 与 Android 不提供本机维护；Linux 的执行内核由它自己提供的网页在「设置 → 执行内核」管理，停机后通过 SSH 处理。

停止会断开服务连接，但保留部署与受保管程序管理的会话；卸载会结束该部署的运行中会话并移除服务与发布版本，保留会话记录、访问凭据与项目文件；部署设置将移除。操作通过本机的部署工具完成，执行内核无需在线；更新时服务可能启动或重启，Flutter 客户端本身不随服务更新。

原生客户端可在「设置 → 执行内核」更新或重启直接连接的服务器；网页只管理提供该网页的执行内核。「重启服务」不切换版本；确认后由服务所在主机的部署工具执行。这个入口需要服务器在线且已通过部署脚本安装。网页另可停止、卸载提供该网页的 Linux 执行内核（保留数据）；安装与停机后的启动需要服务主机上的入口：Mac 或 Windows 客户端的「本机执行内核」，或 SSH 上的部署命令。参见[各平台的操作范围](server-management.md)。

客户端版本线（标签 `app-pre-<ver>` 或 `app-<ver>`）在 GitHub Releases 附上带版本号的文件与各自的 `.sha256` 校验文件：

- `Tap-Code-<ver>-macos-unsigned.dmg`：Mac 版（UDZO 压缩磁盘映像，内含「Tap Code.app」与「应用程序」替身），支持 Apple 芯片、macOS 12 或更新（已在 macOS 27 上验证）。使用临时签名，未经 Apple 公证。
- `Tap-Code-<ver>-ios-unsigned.ipa`：iPhone 版，未签名，需要用自己的证书重新签名后安装。
- `Tap-Code-<ver>-android-arm64.apk`：Android 版，仅支持 arm64-v8a、Android 9 或更新系统，不上架应用商店；已使用固定发布密钥签名，可直接安装。
- `Tap-Code-<ver>-windows-x64-setup.exe`：Windows 版安装包，仅支持 64 位 x64、Windows 10/11。仅为当前用户安装到 `%LOCALAPPDATA%\Programs\Tap-Code`，无需管理员权限，在「开始」菜单与桌面（默认勾选）创建快捷方式，可在系统的应用列表中卸载。未经代码签名；另附 `.sig` 签名文件，供客户端内更新校验。
- `Tap-Code-<ver>-windows-x64-unsigned.zip`：Windows 便携版，解压后直接运行，不能在客户端内自动更新。
- `Tap-Code-<ver>-web.tar.gz`：网页客户端更新包（供执行内核单独更新网页，无需用户手动下载）。

客户端任一平台的内容指纹变化时发布一版预览版，五个平台全部构建。只改默认插件、主题或预览标注脚本时内部构建号不变，原生客户端不提示新版。正式版五项产物齐全后才转正。附件标签写有内部构建号「<文件名> (build N)」（`N` 为 `git rev-list --count --first-parent HEAD -- app`，持续递增用于新版本提示比较），对外版本号为 `pre-aa.bb.cc`／`aa.bb`，`--build-name` 为对应三段数字（`aa.bb.cc`／`aa.bb.0`）。公开下载与平台安装包对照位于 <https://github.com/tapaixx/Tap-Code> 及 <https://github.com/tapaixx/Tap-Code/releases>。

客户端直连检查更新：iOS、Android、macOS 与 Windows 客户端直接向 GitHub Releases API 查询客户端版本线（`app-*`）各平台最新可用附件与构建号，不经由所连接的执行内核中转。客户端的更新频道与「客户端开发环境」（私有仓库名称保存在本地偏好设置，访问令牌加密保存在系统凭据库）独立保存在本机客户端；即使尚未登录任何执行内核、执行内核离线或版本不兼容，仍可从登录页、离线重连提示卡、版本不兼容提示页或「设置 → 版本与更新」直接检查、切换频道并下载或自动更新客户端。Linux 网页客户端由本机执行内核的独立网页更新器（`/api/v1/system/web-update*`）按 `minCoreLevel` 接口兼容等级检查并热切换更新。

Mac 版第一次打开：

1. 双击打开 `Tap-Code-<ver>-macos-unsigned.dmg`，把「Tap Code」拖进「应用程序」文件夹。
2. 从浏览器下载的 App 第一次打开时会被系统拦截，提示无法验证。点击「完成」，打开「系统设置 → 隐私与安全性」，在「安全性」中点击「仍要打开」，输入登录密码后确认打开；之后可以直接打开。用 `gh` 或 `curl` 下载的文件没有隔离标记，不会被拦截；也可以在终端执行 `xattr -dr com.apple.quarantine "/Applications/Tap Code.app"` 移除隔离标记后再打开（名称含空格，路径须加引号）。
3. 在登录页填写服务器的网址与访问凭据，或用配对码登录；也可以打开「本机执行内核」安装和连接。为管理当前用户的后台服务，Mac 直接发布版不使用 App 沙盒，也不请求管理员权限。设置与文件形式的登录凭据保存在 `~/Library/Application Support/com.tap-code.client`。从旧版升级时会尝试迁移同一标识符的沙盒数据；如果系统询问是否允许读取旧数据，允许后才能迁移。

更新 Mac 版：

- 原生客户端不随执行内核更新；「设置 → 执行内核」中的服务器更新作用于所选服务器，「本机执行内核」始终管理当前 Mac 的服务。
- 有新版本时，在登录页或「设置 → 版本与更新」点击「更新」，客户端在后台下载对应版本的 `.dmg` 安装包、核对文件大小、`.sha256` 校验码与发布签名后自动替换 `/Applications/Tap Code.app` 并重新启动，记住的服务器与设置均保留，不影响运行中的本机执行内核会话。
- 手动更新时，也可前往发布页面下载新的 `.dmg` 映像，退出 App 后把「Tap Code」拖入「应用程序」替换旧版；从浏览器手动下载的新版本第一次打开时，仍需按上面第 2 步操作。
- 早期的 Mac 版名为 `Tap-Code.app`（与旧托管应用同名）或 `Tap-Code 客户端.app`。升级为 `Tap Code.app` 后，如「应用程序」中仍留有旧名 `.app`，退出旧版后可删除旧文件（删除前可在终端确认标识符，例如 `defaults read /Applications/Tap-Code.app/Contents/Info CFBundleIdentifier`：输出 `com.tap-code.client` 的是旧客户端；以 `com.tap-code.app` 开头的是旧托管应用，迁移到 LaunchAgent 后由部署工具移除）。标识符未变，记住的服务器与设置保留；程序坞中固定的旧图标需移除后重新添加。
- 版本在菜单「Tap Code → 关于 Tap Code」或「设置 → Tap Code」中查看：对外版本号为 `pre-aa.bb.cc`／`aa.bb`，括号中的构建号随 `app/` 的改动递增。

更新 iPhone 版：提供三种方式：

- **开发版应用内签名更新（仅限开发版客户端）**：当前安装的是开发版（`app-dev-*`）时，「设置 → 版本与更新」顶部提供「应用内签名更新」。点击「设置签名服务」填写自建签名服务的 HTTPS 地址与客户端访问令牌（地址与所选项目保存在本地设置，访问令牌加密保存在系统凭据库且仅发送至该 HTTPS 主机，可随时清除）。保存前会依次验证服务健康状态与访问令牌；若服务中只有一个标识符为 `com.tap-code.ios` 的项目将自动选定，否则列出项目供选择并记住。配置完成后可直接在应用内检查开发版更新、请求签名（或直接使用已自动签好的版本）并点击「安装」拉起系统覆盖安装；开始安装时系统会自动关闭当前应用，服务端维持固定钥匙串分组，已保存的服务器与设置均保留。
- **订阅来源（推荐正式版与预览版，SideStore／AltStore）**：在 SideStore 或 AltStore 中添加公开仓库的订阅源后，有新版本时可直接在签名工具内点击更新，由工具自动下载并重新签名。正式版来源为 `https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source.json`（尚未发布正式版前暂不生成），预览版来源为 `https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source-preview.json`。
  - **重要说明（包名与数据保留）**：SideStore 与 AltStore 重新签名时会将原始标识符 `com.tap-code.ios` 改写为 `com.tap-code.ios.<你的 Team ID>`。如果此前已通过同一 Apple ID 的 SideStore 或 AltStore 安装，通过订阅源更新会直接覆盖原应用，已保存的服务器与设置均保留；如果此前是通过 Xcode、其他签名工具或不同 Apple ID 安装，新安装的应用会与旧应用在主屏幕并存，两者数据沙盒隔离，已保存的服务器与设置不会自动迁移，需要在新应用中重新登录或扫码配对，确认无误后再卸载旧应用（卸载应用不影响服务器上的执行内核）。
- **手动下载安装包**：有新版本时，在「设置 → 版本与更新」点击「下载」获取新的 `Tap-Code-<ver>-ios-unsigned.ipa`（也可在电脑上从发布页面下载），使用原有签名方式与证书重新签名后覆盖安装，已保存的服务器与设置保留。

Android 版第一次安装：

1. 从发布页面打开最新的「客户端」版本，下载 `Tap-Code-<ver>-android-arm64.apk`（仅支持 64 位 ARM 架构、Android 9 或更新系统，不上架应用商店）。
2. 在手机上打开安装包；首次通过浏览器安装时，须按系统提示允许该浏览器安装未知应用。
3. 在登录页填写手机可访问的服务器网址与访问凭据，或使用配对码登录。Android 版目前不提供应用不在前台时的系统通知；如需在后台接收提醒，可在浏览器中开启网页推送或配置 Webhook。

更新 Android 版：

- 原生客户端不随执行内核更新。有新版本时，在「设置 → 版本与更新」点击「更新」：客户端在应用内下载新的 `Tap-Code-<ver>-android-arm64.apk`，依次核对文件大小、`.sha256` 校验码、应用标识、内部构建号与发布签名证书；任一项不符即删除临时文件并说明原因（也可点击「前往发布页面」由浏览器手动下载）。
- 首次在应用内更新时，若尚未允许「Tap Code」安装未知应用，按画面说明点击「前往系统设置」开启权限；开启后系统会重启应用，返回或重新打开后即可直接继续安装，无需重新下载。随后由系统弹出安装确认界面，确认后直接覆盖安装；每次发布使用同一把固定发布密钥签名，已保存的服务器与设置均保留。
- 不可直接安装比当前版本更旧的安装包；如需降级，须先卸载现有应用，卸载会清除本地保存的服务器与设置，不影响服务器上的执行内核。

Windows 版第一次安装：

1. 从发布页面打开最新的「客户端」版本，下载 `Tap-Code-<ver>-windows-x64-setup.exe`。
2. 运行安装包。安装包未经代码签名，如遇 Windows SmartScreen 提示，请选择「更多信息 → 仍要运行」。安装包仅为当前用户安装，不请求管理员权限，默认位置为 `%LOCALAPPDATA%\Programs\Tap-Code`，并在「开始」菜单与桌面（默认勾选）创建「Tap Code」快捷方式。
3. 在登录页填写服务器的网址与访问凭据，或使用配对码登录。

更新 Windows 版：

- 原生客户端不随执行内核更新。有新版本时，在「设置 → 版本与更新」点击「更新」：客户端在后台下载安装包，核对大小、校验码与发布签名，校验通过后显示「重新启动以完成更新」。点击后客户端退出，安装包在后台安装新版本并重新打开客户端；记住的服务器与设置保留。
- 安装失败或新版本未能正常启动时，自动恢复原版本并重新打开，「设置 → 版本与更新」显示失败原因。
- 以下情况不能自动更新，「设置 → 版本与更新」写明原因，并提供下载安装包后手动运行：便携版（由压缩包解压运行）、安装在需要管理员权限的位置、网络位置或系统文件夹、安装文件夹中有其他文件、同一份客户端另有窗口或其他用户正在运行、磁盘空间不足。
- 客户端运行时手动运行安装包，安装包提示先关闭客户端，不覆盖正在运行的文件。
- 从便携版改用安装包：下载并运行安装包，安装完成后可删除原来解压的文件夹。安装版与便携版读取同一份已保存的服务器与设置。

卸载 Windows 版：在「设置 → 应用 → 安装的应用」（Windows 10 为「应用和功能」）中卸载 Tap Code。卸载删除程序文件、快捷方式、更新缓存与更新记录，保留已保存的服务器与设置。

## 连接其他服务器

「设置 → 服务器」可从一台 Tap-Code 连接另一台（例如在 Flutter Mac 客户端中查看 Linux 服务器上的会话），由本机执行内核代为连接：页面的请求与终端、事件连接经本机执行内核转发到那台，那台发给本机的凭据用数据目录的 `credential.key` 加密保存在本机。

没有设备在屏幕上查看中转服务器的会话时，五分钟后自动断开：停止通知订阅、事件与终端转发，不再向那台读取会话清单。各设备的打开状态由本机执行内核统一判断，后台读取本机的服务器清单不会延长期限。配置与凭据保留，点击「连接」恢复；远端会话不结束。App 的直接连接属于此设备，不受这项中转闲置规则影响。

在设置中选择中转服务器后，「执行内核」只显示该服务器的当前版本。中转断开时，设置保留当前选择并显示断开原因。要执行维护，请在浏览器打开该服务器的地址，或在客户端切换到该服务器的直接连接。

- 网址填写那台的页面地址（浏览器地址栏里的网址），本机执行内核须能访问它：同一台机器的另一份部署、Tailscale（`tailscale serve` 的 HTTPS 网址，或内网的 `http://100.x.x.x:端口`），或 HTTPS 反向代理。HTTPS 照内置的根证书验证，不支持自签名证书。
- 配对码在那台的「设置 → 设备与登录 → 扫码登录新设备」取得，5 分钟内有效；有效期在那台允许时选择。那台的「已登录的设备」里显示为「<本机主机名> 上的 Tap-Code」，在那里退出或在本机移除这台服务器都会撤销它。
- 连接有效期间，本机执行内核订阅那台的通知串流（`/api/v1/push/stream`）：那台的会话等你回应、一轮完成时，经本机送到已订阅推送的设备与 Mac 应用（标题前写是哪一台），本机有页面在眼前时不送。
- 开发预览（`p<端口>.` 的子域名）暂不经本机转发。
- 共享文件夹（「设置 → 共享文件夹」）默认开启：已配对的两台执行内核之间，一台可以把本机的文件夹共享给另一台；另一台取得副本、在副本里开会话，CLI 用 git 拉取与推送，推送经检查后写回原来的文件夹。另一台须以设备凭据连接：用配对码添加的服务器直接可用；粘贴访问凭据添加时，执行内核会自动与对方完成配对，对方版本过旧而无法配对时，需改用配对码添加；需要 git 2.26 以上，Windows 仅支持本机 NTFS 目录。没有共享也没有副本时，执行内核不开本机端点、不写文件、没有后台定时任务，只在服务器清单变化时向已配对的服务器登记一次。要关闭，在 `server.env` 写 `TAP_CODE_POOL=0`（`false`、`off`、`no` 也可以）后重启执行内核：相关接口一律返回 404，页面不显示入口。设置步骤与日常用法见[共享文件夹使用说明](shared-folders.md)。

## 反向代理

执行内核自己提供客户端（`--static-dir`，`/assets/` 缓存一年、页面每次确认），反向代理只要把整个站点转给执行内核的监听地址，并保留 `Host`、`Origin` 与 WebSocket 升级。浏览器只连当前页面的 `/api/v1/…` 与同源 WS/WSS，不需要另外的 API 路由。

在手机上预览开发服务器（会话里跑的 Vite 之类）用另一个主机名称：把第一段加上 `-<端口>`，例如 `tap.example.com` 的 5173 是 `tap-5173.example.com`。要用这个功能，就让这种主机名称也整个转给执行内核（泛域名的 DNS 与证书）；不用的话可以不管。

Traefik 跑在 Docker 里（路由标签挂在独立辅助容器上），执行内核以 `tap-code install --listen docker:proxy_net` 安装：

```yaml
services:
  proxy-to-host:
    image: alpine:latest
    container_name: tap-code-proxy-to-host
    command: ['tail', '-f', '/dev/null']
    restart: unless-stopped
    read_only: true
    labels:
      traefik.enable: 'true'
      traefik.docker.network: proxy_net
      traefik.http.routers.tap-code.rule: 'Host(`tap.example.com`) || HostRegexp(`^tap-[0-9]{4,5}[.]example[.]com$`)'
      traefik.http.routers.tap-code.entrypoints: websecure
      traefik.http.routers.tap-code.tls: 'true'
      traefik.http.services.tap-code.loadbalancer.server.url: http://172.18.0.1:3001
    networks:
      - proxy_net

networks:
  proxy_net:
    external: true
```

Caddy（同一台机器）：

```text
tap.example.com, tap-5173.example.com {
    reverse_proxy 127.0.0.1:3001
}
```

### Flutter 网页版

主要地址（`TAP_CODE_LISTEN`，默认 `127.0.0.1:3001`）直接提供 Flutter 网页版。页面来自发布包的 `app-web/`，API、WebSocket、开发预览与会话数据共用同一个执行内核。反向代理与原网址无需修改。

- 旧的 `TAP_CODE_APP_LISTEN`（例如 3002）如仍保留，也提供同一份 Flutter 页面，原 Flutter 网址继续可用。新部署不会开第二个地址，也不接受另指定；迁移时安装脚本列出旧网址，确认后才移除该设置，`--app-listen off` 也可以取消。
- `TAP_CODE_MAIN_SITE` 与 `--main-site` 仅保留旧参数兼容；值为 `react` 也不会恢复旧网页。旧服务单元中的 `--static-dir .../current/web` 会寻找同层的 `app-web/`，无需重写服务单元。直接运行可显式指定 `--app-dir app/build/web`。
- Flutter 与随附 Dart 的版本记录在 `app/sdk-version.env`，网页、iOS、Android 与 macOS 构建均先核对版本。支持 WasmGC 的浏览器使用 Skwasm，其他浏览器使用 JavaScript／CanvasKit；渲染器随发布包提供。
- 浏览器文字排版预览默认关闭，支持所需 API 的浏览器可使用 `?browserTextLayout=1`。详细要求见[字体与文字预览](../app/tool/fonts/README.md)。
- 中文与表情符号的后备字体由执行内核代理下载并缓存，浏览器只连接当前站点。Flutter 网页版使用固定字型资源，原生客户端保留字型选择。
- 浏览器凭据、草稿与推送的旧数据接手逻辑保留。更新后会清除旧 React 页面缓存，不清除会话记录与未发送草稿。
- 原先两个地址属于不同来源，登录与保存的偏好各自保留；不要求把旧 Flutter 地址迁回主要地址。

开发预览仍按当前主机名称派生，例如 `tap.example.com` 的 5173 对应 `tap-5173.example.com`。如使用第二个主机名称，也须为它配置相应开发预览的 DNS、证书与反向代理。两个地址均提供相同的预览代理能力。

旧 Swift 托管应用不再提供或构建。已有托管部署先运行 `migrate-launch-agent`，再使用 Flutter 客户端；`retire-app` 的识别与移除逻辑继续保留，避免误删 Flutter App 或其他部署。

## 更新

发布版本放在 GitHub Releases（<https://github.com/tapaixx/Tap-Code/releases>），分为**执行内核**（`core`）与**客户端**（`app`）两条独立版本线；执行机器只下载，不编译：

- **正式版**：标签为 `core-aa.bb` 或 `app-aa.bb`（例如 `core-0.1`、`app-0.1`），`Latest` 指向执行内核正式版。
- **预览版**：标签为 `core-pre-aa.bb.cc`／`app-pre-aa.bb.cc`（每版一个独立 tag 与 Release）。

网页客户端归属于客户端版本线（`Tap-Code-<ver>-web.tar.gz`，附兼容等级与 `minCore` 要求）：在 Linux 上安装至独立的 `web-client/` 目录，通过「设置 → 版本与更新」中的「网页客户端更新」单独检查、下载并在内存中热切换（零重启）；在 macOS 与 Windows 上随桌面客户端内置分发，随桌面客户端更新并在客户端开启期间按需挂载至本机执行内核端口。执行内核包采用纯执行内核格式（`tap-code-kernel-*`），不再附带网页客户端；`core-pre-0.0.2` 及之后的部署可直接一次升级到纯执行内核包，首个公开预览版 `core-pre-0.0.1` 会先升级到保留的过渡版本（`tap-code-core-*`），再更新一次即到最新版本。在本机构建的（`tap-code update --local-build`）记为 `<当前版本>-local.N`，不与发布的版本重号；Linux 上先换执行内核，再换上同一次构建的网页客户端（需要在服务外面重启时也一并带上）。更新执行内核时正在运行的 CLI 由各自的保管程序持有，保持运行，新的执行内核启动后接回。

### 版本与更新中心

设置页将客户端与执行内核收拢在同一处「设置 → 本设备 → 版本与更新」，分为「客户端」（网页版为「网页客户端」）与「执行内核」两个标签页。标签上写各自的版本号，有新版本时带小点；点击会话栏上的版本号直接打开此页：

- **客户端／网页客户端**：原生客户端直接向 GitHub Releases 检查与下载本平台安装包（Windows 与 macOS 安装版支持应用内自动更新），维护本机独立的更新频道与客户端开发环境；Linux 网页版在此独立维护网页客户端的更新频道、开发环境、下载与零重启热切换；新的执行内核首次启动时，网页客户端沿用执行内核当时的更新频道与开发环境（存在数据目录的 `web-update-channel` 与 `web-update-dev.json`），之后两边各自独立；连接至桌面客户端按需托管的浏览器页面则提示网页端随该桌面客户端同步更新。
- **执行内核**：维护当前直连服务器的 `Tap Code Core` 版本、独立的内核更新频道与内核开发环境、下载并重启应用、回到上一版与服务操作。

- 写着正在用的版本（频道）、客户端与执行内核的版本、部署时间，以及更新频道（正式版或预览版，改了就检查一次；频道存在数据目录的 `update-channel`，命令行的 `tap-code channel` 改的是同一个）。
- 「检查更新」看频道上的最新一版（预览版频道也看正式版，刚发布的正式版可能更新）：版本号、发布日期、大小、更新说明，以及当前版本与最新版本的对照表：按「执行内核」「网页客户端」「旧版托管应用」分别列出组件版本，「Agent 对话解析」组每个 CLI 一列，未改动的部分在最新版本一栏写「-」。执行内核每小时也自动检查一次（开机两分钟后第一次），只检查、不下载；有新版本时会话栏底部（手机是抽屉底部）多一行「新版本 0.2.1」与「下载」，收起的会话栏多一颗更新键，手机的菜单键上一个小点，都不盖住别的东西。
- 「下载更新」：显示进度；下载后核对校验码、确认新版本的执行内核能在本机运行，解开放在程序目录的 `pending/<版本>/`。
- 下载好后按「重新启动以应用」（执行内核有改动；按一次先写明会不会中断会话，再按一次才重启）或「刷新页面以应用」（只换客户端）。换版本由那一份带的部署脚本完成（`tap-code apply`），在服务外面执行（systemd-run 的临时单元），输出写到数据目录的 `update.log`；新版起不来（30 秒内没通过健康检查）就自动换回原来的版本。会话栏底部那一行下载好后也能直接「重新启动」或「刷新」。
- 「全部更新」（执行内核提供 `updateAll` 能力时）：确认一次后，执行内核自行检查、下载并核对执行内核与网页客户端，先更新执行内核，再更新网页客户端；关闭页面、断线或服务重启后仍会继续，进度保存在数据目录的 `update-all.json`。仅限直接连接时启动，开始应用之前可以取消；执行期间不能手动更新、重启服务或切换频道。新的执行内核未能启动时恢复原版本，需要新执行内核的网页客户端不会更新。中断超过 30 分钟且尚未开始应用时不再继续；执行内核已更新、网页客户端尚未更新时，24 小时内启动服务会补做。

命令行：

```bash
tap-code update                    # 下载频道上的最新一版并换过去（比正在用的新才下载）
tap-code update --channel preview  # 改成预览版频道再更新（tap-code channel 查看或修改频道）
tap-code update --local-build      # 不经 GitHub：在仓库里构建最新的提交再换过去（从源码安装时）
```

- 模型价格同步（「设置 → 执行机器」或「用量统计 → 模型价格」）默认优先从 `models.dev` 获取公开标价，可切换为 `LiteLLM`，并在首选来源不可用时自动尝试另一来源；执行内核默认每 24 小时在后台自动更新一次（可在界面中关闭，恢复内置价格时亦会自动关闭）。若执行机器无法访问公开来源，可在 `server.env` 中设置 `TAP_CODE_PRICES_URL=https://…` 固定为自定义镜像地址。
- **在 Tap-Code 的终端里也能更新**：要重启服务时，脚本自动改在服务外面执行（`systemd-run` 的临时单元 `tap-code-job-…`）；这个终端跟着印进度，做完就停、照部署的结果结束（会话由保管程序拿着，重启时不断）。在别处看进度用 `journalctl -fu tap-code-job-…`（普通用户加 `--user`）。
- 本机构建的每一步（`npm ci`、`npm run build`、`cargo build`）在有内存上限的临时 scope 中执行，默认 2500M，不使用 swap；超过上限时只结束构建，正在使用的版本照常运行，可用 `TAP_CODE_BUILD_MEMORY` 调整。服务单元带 `MemoryLow=1G`：内存紧张时优先回收其他程序的内存，执行内核与会话的 CLI 留在内存中。
- 同一时间只跑一个部署（锁文件 `/run/lock/tap-code-deploy.lock`，普通用户在 `$XDG_RUNTIME_DIR`），后来的等前一个做完（最多 20 分钟）。两个部署同时跑会互相弄坏 `node_modules` 与构建。
- 开着的页面在升级期间可能还要读旧版的程序片段：新版本带上最近 3 个版本各自建出来的客户端文件（每个版本在 `web-assets.list` 记下自己的），更早的不带，发布版本不会越带越大；开了很久的页面读不到更早的片段时自己重新载入成新版（一分钟内最多一次）。保留最近 5 个发布版本；只换客户端的版本跟前一份共用同一个执行内核文件，不多占空间。
- **页面诊断**：手机上没有开发者工具。对话的输入卡在未触碰页面的情况下忽然失去焦点（例如 iPhone 长按空格移光标时键盘收起）时，页面把前后的事件（名称、时间、尺寸与元素标签，不含输入的内容）送到执行内核，写进服务日志（`journalctl -u tap-code | grep 'page diagnostics'`）与设置的「日志」（写上是哪台设备），每台设备一分钟最多一则。

客户端构建时写出 `version.json`（提交、构建编号与网页客户端版本号），执行内核每 15 秒看一次它变了没有，经事件连线告诉开着的页面；页面没在输入、没有未保存的修改时重新载入，否则在会话栏底部提示「已部署新版本」。在哪一页按的更新，那一页从按下到做完一直显示「正在更新」，做完强制重新载入一次。

### 组件版本与更新范围

「设置 → 版本与更新」只显示当前加载应用的版本和获取更新的方式。原生客户端使用自己的版本号及构建号；网页客户端显示本次加载的版本。执行内核的版本不能替代此版本。

「设置 → 执行内核」维护所选服务器上的执行内核。过渡格式的更新包附带的网页客户端在 Linux 上与已安装的比较，较新时才换上；在版本对照中单独列出。2026-12-09 之前 Linux 另有独立管理页显示「服务管理器」的版本，现已移除。

## 回到上一版

```bash
tap-code rollback
```

把 `current` 换回前一份完整的发布版本；执行内核相同（只换过客户端）时不重启，不同时才重启服务。再执行一次就再往前一版；`tap-code update` 回到最新（会重新下载）。设置里的「回到上一版」做的是同一件事，确认时写明会不会重启。Linux 的网页客户端单独管理，与要回到的执行内核兼容时保持不变；不兼容时一并换回 `web-client/` 中与之兼容的最新一份，网页不会停在该执行内核无法提供的版本。清理旧版网页客户端时，会为仍可回退到的执行内核各保留一份兼容的版本。

```bash
tap-code rollback --web
```

只把 Linux 的网页客户端换回上一版（`web-client/installed.json` 记录的更新前版本；记录不属于当前版本时取 `web-client/releases/` 中其余最近修改的一份），不重启执行内核，开着的页面自动切换；再执行一次即换回。用于网页客户端更新后网页打不开、需要经 SSH 救援的情况。目标版本与当前执行内核不兼容时不切换。

## 日常

```bash
tap-code status          # 版本、监听地址、健康检查、服务状态
tap-code doctor          # 检查部署：监听地址是否对外、CLI 与构建工具是否可用……
tap-code logs            # 服务的日志（一直跟着看）；在页面里看用设置的「日志」
tap-code stop            # 停止本机执行内核，保留程序、部署数据和受托管的会话
tap-code start           # 从服务主机的终端启动；服务停止期间不能从其网页启动
tap-code restart         # 重启服务（正在运行的 CLI 继续运行，执行内核起来就接回去）
tap-code token list      # 也有 token create --label 名称、token revoke <ID>
tap-code uninstall       # 先列计划，确认后移除服务与程序，保留数据；--purge 连数据一起删
```

日志：执行内核、页面与 Mac 应用的事件与错误在设置的「日志」里查看（来源、等级、关键字筛选，可复制）。执行内核的同时写进数据目录的 `logs/tap-code.log`（一行一个 JSON，超过 5 MB 换一个文件，保留一份 `tap-code.log.1`），也照旧输出到服务日志（Linux 的 journald、macOS 的 `logs/server.log`）；macOS 的 Tap-Code.app 写在 `~/Library/Logs/Tap-Code/app.log`。

同一台机器可以用 `--name` 再装一份，例如测试新版本：`sudo tap-code --name tap-code-staging install --listen 127.0.0.1:3911`。每一份有自己的服务、程序、数据与设置（路径里的 `tap-code` 换成这个名称），互不影响；命令也以这个名称命名，例如 `tap-code-staging status`。

## 停机与故障恢复

网页无法启动已停止的执行内核，也不在执行内核之外另开维护网站。故障恢复交给 systemd、版本回退与 SSH（系统级实例的命令都须加 `sudo`，普通账号执行时显示「NAME 已安装为系统服务，请使用 sudo 执行此命令。」）：

1. `tap-code status`：版本、监听地址、健康检查与服务状态。
2. `tap-code logs`（或 `journalctl --user -u tap-code`，系统级 `sudo journalctl -u tap-code`）：查看停止或启动失败的原因。
3. `tap-code doctor`：检查监听地址、CLI 路径与部署设置。
4. `tap-code start`：启动服务，并设为开机自动启动。
5. `tap-code rollback`：新版本有问题时回到上一个完整版本（需要有上一版）。

- 一般崩溃由 systemd 的 `Restart` 策略与启动限速处理；从网页或 `tap-code stop` 明确停止后不会立即被拉起，开机是否启动依原有的 enable 设置。
- 更新失败：在执行内核之外完成健康检查，有完整的旧版本才回到上一版再检查；没有旧版本或回退也失败时显示通过 SSH 处理，不无限循环。
- 健康检查只认本实例：`/healthz` 回应自身的 `pid`，部署脚本与服务的主程序（systemd 的 `MainPID`、launchd 的 `pid`）比对，同一地址由其他程序回应时不算通过；旧版执行内核不回 `pid` 时，改为要求同一主程序连续两次运行中且有回应。新装、`start`、`apply`、`rollback` 与自动回退共用这一规则。端口被占用时显示「监听地址 ADDR 已被其他程序占用，NAME 未能启动。…」并返回 1：新装尚未成功启动时建议重新运行安装并用 `--listen` 指定其他地址（重跑时会应用新的 `--listen`、`--origin`，不发首次凭据直到启动成功），已安装的实例建议编辑 `server.env` 的 `TAP_CODE_LISTEN` 后 `NAME restart`。
- 「设置 → 执行内核」的停止与卸载由执行内核在自己的 cgroup 之外建立短期 systemd 工作（`NAME-maint-<操作编号前 16 位>.service`）执行。页面先显示「已提交停止请求，请通过 SSH 确认结果」（卸载为「已提交卸载请求，…」），不以网页断线判断成功。结果写入保留的 `service-operations` 与 journal。页面列出三条可复制的命令，系统级以 `sudo` 开头：
  - 「查看操作结果」：`cat -- '<APP>/service-operations/<操作编号>/state'`（`completed` 表示已完成，`failed` 或 `cancelled` 表示未完成）；
  - 「查看执行日志」：`journalctl [--user] -u NAME-maint-<操作编号前 16 位>.service`；
  - 「查看处理状态（仅在处理期间有效）」：`systemctl [--user] status NAME-maint-<操作编号前 16 位>.service`。
- 停止后页面另列重新启动的命令（`startCommand`）：`systemctl --user start NAME.service`，系统级为 `sudo systemctl start NAME.service`。卸载后 `tap-code` 命令已移除，`tap-code status` 无法使用，只能用上面的命令确认，再重新运行安装脚本。
- 停止时 `KillMode=process` 让受保管的 CLI 保留，未受保管的会话随执行内核结束，所有浏览器与 App 暂时断线；下次 `tap-code start` 接回受保管的会话。

## 卸载

`uninstall.sh`（公开发布仓库）与 `tap-code uninstall` 使用同一套流程：辨认实例 → 列出计划 → 确认 → 在部署锁内重新核对 → 执行。

```bash
curl -fsSLO https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh
less uninstall.sh                                              # 查看脚本
bash uninstall.sh --dry-run                                    # 只列计划
bash uninstall.sh                                              # 保留数据
sudo bash uninstall.sh --system --dry-run                      # 系统级
tap-code uninstall --dry-run
tap-code --name demo uninstall --yes --confirm-name demo       # 无终端的自动化
```

- **即将停止**：停止本实例，断开所有客户端，结束受保管与未受保管的 CLI 及附属终端；计划从数据库读出运行中的会话数，写「将结束的会话：N 个；所有设备将断开连接。」；服务已停止或无法读取时写「将结束的会话：无法确认会话数量；将结束此实例的会话并断开所有设备。」，没有执行内核服务时写「将结束的会话：没有待停止的执行内核服务。」。只按本实例数据目录的 `holders/` 结束保管程序，不按裸 PID 清理。
- **即将移除**：本实例的服务单元与启用链接、受管理的发布版本、`current`／`pending`、确定指向本实例的命令链接、部署设置（`server.env`、频道、服务注册信息），以及同一实例的旧服务管理器单元、版本、设置、维护凭据与运行记录。
- **保留**：执行内核实际的数据目录（SQLite、会话与回放、访问与设备凭据、`credential.key`、自建插件与主题）。计划另列「将保留：APP/service-operations（用于通过 SSH 查看停止或卸载的结果）。」（`--purge` 时改列入移除）；维护工作与执行内核先写再改名的暂存（操作目录中的 `state.new`、`.failed-<UUID>`）按精确名称接受，一般卸载时列在「即将移除」并在服务停止后、删除其他文件前核对与清除。其他未知文件会阻止卸载。计划最后另列「将保留：项目源代码、其他实例及客户端。」；系统级另列「将保留：/usr/local/lib/NAME（保留外部维护工作及操作记录）。」，因此系统级卸载后该目录不会整个删除。项目源代码、CLI 自己的设置与外部账号不在删除范围。卸载前先原子保存一份最小的私有定位收据（0600，不含秘密），重装或之后 `--purge` 时重新核对。
- **`--purge`**：另外删除本实例专用的执行内核数据目录及其中的密钥，不可恢复；确认时输入 `删除数据 NAME`。网页不提供 purge。
  - 执行内核与保管程序都确认退出后，卸载引擎以 python3 的 sqlite3 执行 `PRAGMA wal_checkpoint(TRUNCATE)`，把 WAL 写回主数据库，再核对项目重叠与删除（旧版执行内核正常停止时不写回 WAL；2026-12-09 起执行内核收到 SIGTERM 时自行写回）。仍有其他连接、无法写回时显示「数据库仍有待保存的记录，未能写回主数据库（原因）；未删除数据。」并返回 1。
  - 一次带 purge 的卸载失败并恢复服务时，删除本次才建立的数据定位记录；成功后另外删除已空的实例目录（`$APP`）与部署锁文件（沿用外部工作的锁时不删）。
- **确认**：交互同意一律从 `/dev/tty` 读取（管道传脚本不代表同意），提示「请输入「NAME」以确认：」，不符时「确认不符，未更改本机。」并返回 2。无控制终端时只显示「没有控制终端，未更改本机。自动化须同时指定 --name、--yes 和 --confirm-name。」（不再接「确认不符」），零变更；自动化须同时有 `--name NAME`、`--yes` 与相同的 `--confirm-name NAME`，删数据另须 `--purge`。
- **安全边界**：数据目录缺证据、被替换、与项目交叠、跨挂载点、符号链接指向外部或 scope 不符时，列出阻挡原因并拒绝递归删除；单元仍在运行或有未能确认退出的保管程序时，保留数据与恢复收据并返回 1，可重试；中途失败时恢复原服务的启用与运行状态（「卸载未完成；已恢复原服务的启用和运行状态。」），无法恢复时提示通过 SSH 检查。不整棵删除 `$APP`（普通用户部署的数据就在其中）。
- **退出码**（与 `install.sh`、`tap-code` 一致）：0 成功、显示用法、只列计划或无事可做（「未发现此实例，无需卸载。」）；2 参数有误（含实例名称格式）、名称不是已安装的执行内核实例、确认不符、没有控制终端或 `--system` 与权限不符；1 执行或安全检查失败。
- **借用部署锁**：执行内核的外部维护工作以 `TAP_CODE_DEPLOY_LOCK_FD=9 LOCKED=1 tap-code --name NAME uninstall --yes --confirm-name NAME` 卸载，沿用已持有的部署锁；已设置这两个变量但没有文件描述符 9 时显示「未收到继承的部署锁（文件描述符 9），未更改本机。」并返回 1。
- **`tap-code uninstall`**：root 执行时自动作为系统级；`--name` 必须写在 `uninstall` 之前（写在之后时「请将 --name 放在 uninstall 前。」）；使用 `--yes` 必须明确给出 `--name`（否则「非交互卸载需要明确指定 --name。」），两者都返回 2。`tap-code uninstall --help` 显示「用法：tap-code uninstall [--purge] [--dry-run] [--yes --confirm-name NAME] [--help]」与「默认保留数据。非交互操作须在 uninstall 前明确指定实例名，并提供一致的确认名称。」。
- **数据定位记录**：普通用户 `~/.local/state/NAME-retained/data.json`，系统级 `/var/lib/NAME-retained/data.json`。
- **macOS**：只处理当前登录用户已辨认的 LaunchAgent 执行内核，不接受 sudo（「Mac 本机部署须由登录用户卸载。」）或 `--system`（「Mac 本机部署不支持 --system。」），都返回 2；卸载（包括客户端「本机执行内核」面板）需要 python3（随 Xcode Command Line Tools 安装），未安装时面板显示缺少 python3 的原因，请先执行 `xcode-select --install` 再重新卸载；不删除 Flutter App、钥匙串与其他 App。仍由旧版托管应用管理时，先执行 `migrate-launch-agent`。
- 重新安装（同一用户、同一实例名称）接回原有数据，原访问凭据可继续登录，不会显示新的首次凭据。部署设置已随卸载移除：原先使用 `--listen`、`--origin` 或 `--preview` 的，重新安装时须再次给出。

## 从旧的服务管理器迁移

2026-12-09 起移除 Linux 独立服务管理器（Manager）：`NAME-manager.service`、`127.0.0.1:3199/manage/`、`/api/frontend/*` 与 Manager 的维护凭据。替代方式是执行内核自己提供的网页（「设置 → 执行内核」）与 SSH 上的 `tap-code` 命令。

用原来安装时的同一个系统用户，重新下载并运行新版 `install.sh`（非默认实例加 `--name`，系统级加 `--system`，原先使用预览版或正式版尚未发布时加 `--preview`）：

- **只有 Manager**：先下载并校验执行内核发布包，安装并确认健康、首次登录可用，再移除 Manager；失败保留旧服务。执行内核未运行（新安装时加 `--no-start`、中断后续作或重跑时服务未运行）时都显示「执行内核未运行，暂时保留旧服务管理器。请执行 NAME start，确认可访问后再次运行安装脚本。」。
- **Manager 已安装执行内核，或曾用 `--adopt-existing` 接管**：执行内核的版本、启停状态、PID、保管程序、数据库、凭据与代理保持不变，不执行会发布或重启的安装，也不为了清理 Manager 启动已停止的执行内核。Manager 的来源、3199 与 `workspaceUrl` 设置不搬成执行内核设置。
- **移除范围**（只移除已辨认的 Manager 文件）：

| 范围 | 移除 | 保留 |
|---|---|---|
| 普通用户 | `~/.config/systemd/user/NAME-manager.service`；`~/.local/lib/NAME-manager`；`~/.local/state/NAME-manager` 中的 `manager.json`、`token`、`task.json`、`listening.json` | `~/.local/share/NAME`（含数据）、`~/.config/NAME`、`NAME.service`、命令链接 |
| 系统级 | `/etc/systemd/system/NAME-manager.service`、`/usr/local/lib/NAME-manager`、`/var/lib/NAME-manager` 中的同一组文件 | `/usr/local/lib/NAME`、`/etc/NAME`、`/var/lib/NAME` 或自定义数据目录、`NAME.service`、`/usr/local/bin/NAME` |

- Manager 有排队或执行中的维护工作时退出重试；未知文件只列路径，不打印内容。3199 已被其他服务占用时只报告，不结束程序。不同实例与 scope 不交叉清理。
- 旧部署设有不同的 `TAP_CODE_APP_LISTEN` 时，列出旧网址，确认后才移除该设置并安排执行内核重启；请先改反向代理与书签。
- 更早的 `NAME-frontend`（Python 或 Nginx 网页宿主）不属于 Manager，不会被删除；把反向代理改为直接指向执行内核并验证后再自行停用。
- 已下载的旧版公开 `install.sh` 仍寻找旧的 `tap-code-frontend-linux-x64.tar.gz`，新版本不再提供，请重新下载安装脚本。旧 Manager 的自我更新遇到缺包时保留现有版本，不卸载执行内核。

## 搬到新机器与备份

数据目录有 SQLite、凭据摘要、执行内核标识与回放；设置文件有监听地址与来源。停止执行内核后备份这两样，可以得到一致的副本：

```bash
sudo systemctl stop tap-code
sudo tar -C / -czf tap-code-backup.tgz var/lib/tap-code etc/tap-code
sudo systemctl start tap-code
```

CLI 自己的登录、设置与对话记录（`~/.claude`、`~/.codex`）按原有方式另外备份——对话视图读的是它们。数据目录里也有自己做的插件与主题（`plugins/`、`themes/`）。搬到新机器：装好并登录 CLI，照「安装」加上 `--no-start` 装好，把备份解回原位置，再 `tap-code restart`。旧机器上的 token 与设备凭据照样能用。

## 从旧的部署方式换过来

`deploy-host.sh`（Nginx 静态容器加 `172.18.0.1:3101`）与 `install-user.sh` 已经移除，换成上面这一套：

- 之前从仓库部署（`tap-code update` 拉取仓库，再下载 GitHub Actions 为那个提交建好的构建）：先照旧更新一次，换到带这套更新方式的版本；之后在「执行内核」（旧版为「关于与更新」）下载预览版、按「重新启动以应用」，或执行 `tap-code update`。这一次会把服务改到数据目录里运行、`tap-code` 命令改连到正在用的版本，并把仓库 `plugins/custom`、`themes/custom` 里的内容复制到数据目录的 `plugins/`、`themes/`（原有内容不变）。之后更新不再需要仓库。

- 之前以单一可执行文件部署（`/usr/local/lib/tap-code/tap-code-server`，客户端在 `/usr/local/share/tap-code`）：执行一次 `sudo tap-code install`（或 `tap-code update`）就换成发布版本，通过健康检查后清掉旧文件。`server.env` 里的客户端、插件与主题路径会标成注释（改由服务单元指定），监听地址、来源与 `PATH` 照旧。
- 反向代理原本把 `/api` 与页面分给执行内核与 Nginx 的，改成整个站点都转给执行内核，Nginx 容器可以停掉。
- 普通用户之前用 `install-user.sh` 装的：执行一次 `scripts/tap-code.sh install`，数据目录（`~/.local/share/tap-code/data`）与设置照旧使用，旧的 `~/.local/share/tap-code/app` 可以删掉。

## 开发与本机运行

需要 Flutter 与随附 Dart（版本见 `app/sdk-version.env`）、Node.js 22+、Rust stable 和本机 C/C++ 工具；完整的跨平台构建说明见 [从源码构建](building.md)。

```bash
npm ci
npm run build
bash app/build-web.sh
cargo build --manifest-path server/Cargo.toml
cargo run --manifest-path server/Cargo.toml -- token create --label '个人访问'
cargo run --manifest-path server/Cargo.toml -- serve --app-dir app/build/web --bridge-dir bridge/dist
```

打开 `http://127.0.0.1:3001`。原生开发在 `app/` 执行 `flutter run -d macos`，网页开发执行 `flutter run -d chrome --web-hostname 127.0.0.1 --web-port 5173`，在登录页指定执行内核地址。Flutter 调试服务与执行内核分别运行；根目录 `npm run build` 仅构建共用标注脚本与插件资源。

执行内核的静态目录只指向 Flutter 构建产物，不指向源码、访问凭据或数据目录。Tap-Code 自身的开发预览与标注仍使用原接口和一次性配对，`bridge/` 的标注脚本独立构建，不依赖 React。

`--origin` 或 `TAP_CODE_ORIGINS` 可显式增加可信来源（完整协议、主机、端口，不带路径），REST/CORS/WS 使用同一规则。不要为了部署方便允许所有来源或监听所有网卡。

## 原生 CLI 与数据

执行内核启动时若以 root 运行或听所有网卡会在日志里提醒，「设置 → 执行机器」也写出执行身份。CLI 必须已经安装、完成原生登录。Tap-Code 不修改 HOME、CODEX_HOME、供应商配置、hook、提示词、MCP 或模型请求；平台自己的 `TAP_CODE_` 环境变量不传给子进程，正常 PTY 使用 `TERM=xterm-256color`。你在「设置 → Agent」里自己加的环境变量与启动参数（值用 `credential.key` 加密存在数据目录）只交给 Tap-Code 开的 CLI，改了以后运行中的会话要重新连接才生效。CLI 子进程的 PATH 会补上可执行文件所在目录与常见安装位置，让 nvm 安装的 Codex 等脚本找到对应的 node。

持有 token 可以操作该 OS 用户的项目和终端，并能浏览目录名称（添加项目时使用）；不提供团队权限或多人文件隔离。同一会话同一时刻只有一个页面能写入，输入权跟着正在操作的设备走。

新设备也可以扫码登录：在已登录的设备上打开「设置 → 设备与登录 → 扫码登录新设备」生成二维码（5 分钟内有效、只能用一次，二维码里只有配对码，没有任何长期凭据），手机扫码后两边核对 4 位数字，一样才在电脑上允许，执行内核为那台设备签发它自己的凭据。主屏幕 App 在登录页选「用配对码登录」输入二维码旁边的 8 位配对码。配对只在执行内核内存里，服务重启就失效；配对码猜错太多次会暂停认领。

执行内核重启（部署、更新、崩溃后由 systemd 重新拉起）时 CLI 不跟着结束：每个会话的终端与 CLI 由一个保管程序（`tap-code-server hold <会话>`，服务单元是 `KillMode=process`，重启只结束执行内核本身）拿着，执行内核不在的那几秒的输出先留在它那里（最后 4 MiB），新的执行内核起来后从数据目录的 `holders/` 找到它们接回去，补上没收到的输出，CLI 在这中间结束了也照实记下结束码。保管程序不在了（例如整台机器重开）的会话才标为中断，页面上可一键恢复。重启那几秒里网页上的审批卡收不到，CLI 会改在终端里自己问。设 `TAP_CODE_HOLD=0` 可以回到旧的做法（CLI 由执行内核自己开，重启就结束）。`tap-code uninstall` 会一起结束保管程序。单会话回放最多约 8 MiB，累积历史占用仍需监测。推送由执行内核直接连到浏览器的推送服务（Apple `*.push.apple.com`、Google `fcm.googleapis.com`、Mozilla `updates.push.services.mozilla.com` 等），需要能对外发 HTTPS；VAPID 密钥第一次启动时生成并存进 SQLite，联系方式默认用打开 Tap-Code 的 https 网址，也可以用 `TAP_CODE_PUSH_SUBJECT` 指定 `mailto:` 邮箱。

当前在 Linux x64、macOS（Apple 芯片）与 Windows x64 上支持执行内核与原生 PTY，并提供网页、macOS、Windows、iOS 与 Android 客户端。对话视图只读各 CLI 写在执行机器上的官方会话记录（如 Claude Code 的 `$CLAUDE_CONFIG_DIR`／`~/.claude`、Codex 的 `~/.codex/sessions`、Antigravity 的 `transcript_full.jsonl`），仅在能准确对上会话时显示结构化对话，否则只展示原始终端，不伪造聊天或审批状态。

## Antigravity CLI

Flutter 客户端支持执行机器上的官方 `agy` CLI。CLI 由执行内核使用的系统用户安装和登录，不随客户端打包；安装、首次信任、配置及当前能力见 [Antigravity 使用说明](antigravity.md)。本次接入核对版本为 1.5.17，不改变现有服务管理、更新与程序保管机制。

Tap-Code 启动会话、终端以及后台检查版本、读取模型清单与执行手动更新时，默认带上环境变量 `AGY_CLI_DISABLE_AUTO_UPDATE=true`，因此由 Tap-Code 启动的 Antigravity 不会自动更新；请在「设置 → Agent → Antigravity」手动更新。该设置在启动时生效，部署前已经启动的 Antigravity 会话与终端在旧环境中启动，重新连接或重新启动之后才不再自动更新。如需恢复自动更新，可在 Agent 配置或执行内核的 `/etc/tap-code/server.env`（或对应的部署设置）中将 `AGY_CLI_DISABLE_AUTO_UPDATE` 设为其他值（如 `false`；设为空字符串视为已设置，不会停用自动更新）：Agent 配置中的值只用于以该配置启动的会话，后台的版本检查、模型清单与手动更新不读取配置，未在执行内核的部署设置中修改时一律不自动更新。在 Tap-Code 之外的终端直接运行 `agy` 时，如需同样停用自动更新，可在 shell 环境设置 `AGY_CLI_DISABLE_AUTO_UPDATE=true`。

启用 Antigravity 多账号独立配置目录后，如需回退到旧版执行内核，请先在「设置 → Agent → Antigravity → 登录账号」切换回默认账号（`~/.gemini`），以免旧版无法识别独立配置目录。
