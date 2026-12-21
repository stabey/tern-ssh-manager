# 安装与升级

[首页](../README.md) · [连接配置与操作](configuration.md) · [故障排查](troubleshooting.md) · [开发与打包](development.md)

本文对应 [v0.1.0](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.1.0)。安装默认分支需要 Git；安装指定版本或离线使用时，请下载对应的 ZIP。

## 先选在哪台机器安装

下文的 **Host** 指运行 Tern 守护进程、实际发起 SSH 的电脑，**目标服务器**指 SSH 登录的机器。两者通常不是同一台机器。

| 用法 | 安装位置 | SSH、密钥、文件选择器和路径在哪里 |
| --- | --- | --- |
| 桌面直接连接服务器 | 本机 | 本机。目标只需 SSH 服务；浏览文件还需启用 SFTP 子系统 |
| 已有远程 Tern Host，想从那里再连其他机器 | 本机和远程 Host 都安装，推荐使用相同版本 | 切换到远程 Host 后，使用该 Host 的程序、档案、凭据和文件系统 |
| 客户端不安装插件 | 仅远程 Tern Host | 远程 Host，使用独立配置本，部分桌面操作不可用 |

仅需通过堡垒机访问内网时，可在本机档案里设置 **Jump**，不必在堡垒机安装 Tern。插件不会在目标服务器安装软件，也不会把 SSH 会话登记为 Tern Host；Tern 自带的「添加远程 host」需要在那台机器运行 `tern daemon`。普通 SSH 登录不会把 Tern 的编辑器、代理和本地 Files 面板迁到目标服务器。

## 环境要求

- 使用 **Tern 1.0.0 或更新版本**。客户端、窗口和实际运行的守护进程都要更新。刚升级时先保存工作，再重启 Tern 及旧守护进程。
- 在发起连接的 Host 安装 **OpenSSH 客户端**，建议 8.4 或更新；在新终端运行 `ssh -V` 检查。macOS 和多数 Linux 已提供。Windows 在「设置 → 应用 → 可选功能」安装「OpenSSH 客户端」，通常位于 `C:\Windows\System32\OpenSSH\`。用 `Get-Command ssh,sftp,ssh-keygen` 确认命令可用，不必安装 OpenSSH 服务器。
- 图形 **SFTP** 需要 Host 上的 **Python 3.8+**。使用 OpenSSH 时建议 8.4+，强制调用密码助手需要 `SSH_ASKPASS_REQUIRE` 支持。旧版 Windows OpenSSH 的交互式终端仍可手输密码；保存了密码的 SFTP 走 OpenSSH 时需升级，仅密钥连接仍可尝试。Windows 可选复用组件不是 OpenSSH 工具集的替代品。
- Windows、Linux 的图形对话框使用 Tcl/Tk。Windows 安装 Python 时勾选 Tcl/Tk；Debian/Ubuntu 可安装 `python3-tk`。macOS 使用系统 `osascript` 和 Tern 选择框，无需 Homebrew `python-tk`。Windows 的 OpenSSH 凭据助手和 SFTP 认证桥接程序按需用本机 .NET Framework `csc.exe` 编译，发布包不内置这两种 .NET 二进制文件。

### SFTP 解释器与无桌面环境

Host 启动后会预先探测解释器，打开文件窗格时若没有可用的缓存结果则再探测。优先尝试环境变量 `SSH_MANAGER_PYTHON` 指定的解释器路径，再按系统尝试：

| Host | 探测顺序 |
| --- | --- |
| Windows | `py -3`、`python`、`python3`，跳过 Microsoft Store 占位别名 |
| macOS | `/opt/homebrew/bin/python3`、`/usr/local/bin/python3`、`python3`、`/usr/bin/python3`、`python` |
| Linux | `python3`、`python` |

优先选择版本合格且具备图形依赖的解释器，缺少 Tk 的解释器可作为后备。探测结果会缓存，安装依赖后重载插件。Linux 没有 `DISPLAY` 和 `WAYLAND_DISPLAY` 时自动使用窗格内路径输入框；也可设置 `SSH_MANAGER_HEADLESS=1` 强制使用。环境变量要让**运行插件的 Tern Host 进程**继承，修改后重启该 Host；在登录后的目标服务器上 `export` 无效。输入的是 Host 上的路径，不能据此访问手机或浏览器所在设备的文件。无桌面环境建议先配置好密钥认证，路径输入框不能代替所有密码或密钥口令对话框。

## 安装插件

只安装一个插件，ID 是 `ssh-manager`。在上表选定的每台 Host 上分别安装。

```sh
tern plugin install github.com/stabey/tern-ssh-manager
tern plugin list
```

### 使用发布包或离线副本

| 压缩包 | 适用情况 |
| --- | --- |
| `tern-ssh-manager.zip` | 通用包，不含 `.exe`，也可在 Windows 使用 |
| `tern-ssh-manager-windows-amd64.zip` | Windows x64 Host，含对应复用组件 |
| `tern-ssh-manager-windows-arm64.zip` | Windows ARM64 Host，含对应复用组件 |

选择一个包，用发布时提供的 `SHA256SUMS` 核对文件名和摘要。macOS 可用 `shasum -a 256 tern-ssh-manager.zip`，Linux 可用 `sha256sum tern-ssh-manager.zip`，PowerShell 可用 `Get-FileHash .\tern-ssh-manager-windows-amd64.zip -Algorithm SHA256`。按实际文件名替换。插件包随附 `LICENSE` 和 `THIRD_PARTY_NOTICES.md`。

将 ZIP **解压到独立目录**，把解压后的插件根目录传给 `install`，不要传 ZIP、单个 EXE 或同时装通用包和架构包。内网机器可直接拷入解压好的目录。例如：

```sh
unzip tern-ssh-manager.zip -d tern-ssh-manager
tern plugin install ./tern-ssh-manager
tern plugin list
```

Windows PowerShell 示例（ARM64 请换包名）：

```powershell
Expand-Archive .\tern-ssh-manager-windows-amd64.zip -DestinationPath .\tern-ssh-manager
tern plugin install .\tern-ssh-manager
tern plugin list
```

### 从源码目录链接

若希望 Tern 直接使用现有源码目录，不用再安装副本。保留该目录，按本机路径任选一条：

```sh
tern plugin link /path/to/tern-ssh-manager
```

```powershell
tern plugin link C:\src\tern-ssh-manager
```

构建 Windows 组件、生成离线包和更新校验值见[开发与打包](development.md)。日常连接不需要 Go 工具链。

## 第一次使用

1. 运行 `tern plugin list`，确认 `ssh-manager` 为 `ready`。这仅表示加载成功，还没有验证 SSH 或 SFTP。
2. 打开 Tern，在需要的 Host 上按 `Ctrl+Shift+P` 搜索 `SSH`，运行 **SSH Manager**。垂直标签栏下会显示侧边栏；横向标签栏、移动端或只有远端插件时使用独立配置本。桌面端也可执行 **SSH: Open manager tab**。
3. 点击「+」新建连接，填写名称、主机、用户和端口，选私钥或按需保存密码，再点「保存并连接」。首次连接先从可信渠道核对服务器指纹。只想试连可用 **SSH quick connect** 输入 `user@host:22`。
4. 成功登录后，如需浏览文件，在 SSH 终端按 `Ctrl+Alt+U`，或在管理器选中连接按 `s`。更多入口和键位见[连接配置与操作](configuration.md)。

界面跟随 Tern 语言：中文显示简体中文，其他语言显示英文。文档主要使用英文命令名。档案名称、路径、登录脚本、服务器返回内容及外部命令原始输出不翻译。远程 Host 生成的消息使用该 Host 的语言。

### 远程 Tern Host 的使用差异

- **双端安装**：桌面侧边栏和弹窗通过 Host RPC 同步当前远端的档案、最近连接和后台隧道。可直接连接、分屏、打开 SFTP、编辑和排序、导入导出、诊断、部署公钥及管理隧道。远端插件过旧时会回退到配置本窗格同步。切回本机后使用本机档案。
- **只装远端**：客户端搜索 `SSH` 打开远端配置本（`ssh-manager.book`）。有可用的空闲 Shell 窗格时，在该窗格发起 SSH，退出后回到原 Shell；Unix 远端可由随附的 `ssh_expect.py` 执行登录脚本。没有可用窗格时复制不含凭据的命令，需手动执行。也可打开远端 SFTP 窗格。iOS、手机 Web 等没有完整桌面窗口插件能力，不能假定有本地侧边栏、原生文件选择器或自动新建 SSH 标签的能力。
- **凭据互不通用**：本机桌面通过 `tern.secrets` 保存密码；远程 Host 不使用客户端钥匙串，SSH 密码和登录脚本秘密保存在远端插件数据目录的权限受限文件中（Unix 目录 `0700`、文件 `0600`；Windows 用 `icacls` 限制为当前账户）。编辑器会提示存储位置。若不能接受秘密落在远端磁盘，请用密钥认证，不在该 Host 保存密码。

## Windows 可选连接复用组件

按**发起 SSH 的 Host** 选架构，不看客户端或目标服务器。Windows x64 / ARM64 上，首次手动打开符合条件的 SSH Shell 或 SFTP 时，如果没有可用组件，插件才会询问。选择「继续使用 OpenSSH」会跳过当前组件版本。关闭复用、仅转发、不兼容的跳板配置或非 Windows Host 不需要下载。

若要重试或离线安装，先切到对应 Host，运行 **SSH: Windows connection sharing…**（**SSH: Windows 连接复用…**）：

- **已有 Windows 架构包**：其中的 `bin/tsm-mux.exe` 校验通过即可使用，不用再装单独的 EXE。
- **单独离线安装**：输入该 Host 上 `tsm-mux-windows-amd64.exe` 或 `tsm-mux-windows-arm64.exe` 的绝对路径。不要输入客户端路径或 ZIP 文件。
- **在线安装**：只有明确选择下载后，Host 才会请求 GitHub `stabey/tern-ssh-manager` 对应版本的 Release。版本尚未发布、Host 无法访问 GitHub 或校验失败时，可继续使用 OpenSSH 或改用离线文件。

插件使用源码中固定的 SHA-256 校验组件，包内版本也要匹配。另行安装的程序位于 Host 插件数据目录 `bin/v<版本>/<架构>-<摘要>/tsm-mux.exe`，更新不会就地覆盖正在运行的数据目录程序。复用条件及回退行为见[连接配置](configuration.md#连接复用)。

## 更新与旧版迁移

- 桌面端在命令面板运行 **SSH 管理器：检查更新…**（`SSH Manager: Updates…`）。使用官方 GitHub 地址安装时，每 24 小时最多自动请求一次 GitHub 最新稳定版 API，失败后也不会频繁重试。不同窗口共享本机的检查记录。此请求不携带 SSH 档案、密码或本地路径。关闭「每天自动检查更新」后不再发出更新检查请求，已发出的请求可能仍在传输。Windows 可选复用组件的手动下载是另一项操作。
- 有更新时侧栏 SSH 标题旁显示圆点。「稍后提醒」对该版本静音 24 小时；「跳过此版本」隐藏该版本的提醒，不影响之后的新版本。命令面板仍可打开详情。没有侧栏时使用同一命令。
- 确认「立即更新」后，插件下载所显示版本的官方 ZIP，并与 GitHub 发布资产的 SHA-256 比对。校验不能替代对发布者的信任。macOS/Linux 使用 `unzip`，Windows 使用 `tar.exe`。安装前再次检查插件 ID 和版本，再通过本机 `tern plugin install <解压目录> --force` 安装。已包含 Windows 复用组件的副本使用对应架构的 ZIP。更新后的副本来自本地解压目录，不保留 Git 来源标记，检查开关保留。
- 请先完成传输、保存草稿，更新会触发重载。无法验证或安装时，可复制发布链接手动安装。本机更新不会更改远程 Tern Host 的插件。开发链接、非官方 Git 安装或 iOS 请手动维护。没有更新命令的旧版需先按下方步骤手动升级一次。

- 链接安装：更新原目录内容。副本安装：解压新版到干净目录，按安装步骤更新插件副本。保留插件 ID 和数据目录，不要把旧包内容混进新包。更新后运行 `tern plugin reload ssh-manager`，再从管理器新开连接。重载会中止尚未完成的自动输入，并清理插件托管的后台任务，先等传输结束，记下需要重开的隧道。
- 从双插件版本迁移：旧 `ui/` 若是链接，运行 `tern plugin unlink ssh-manager-ui`；若是独立副本，只移除该副本。**保留 `ssh-manager` 及其数据目录**，继续使用原档案和凭据。自定义快捷键从 `plugin.ssh-manager-ui.sidebar` 改绑至 `plugin.ssh-manager.sidebar`；旧默认绑定只迁移一次，之后保留自定义或重置结果。
- 原 **SSH connections** 中的后台转发已拆到 **SSH tunnels**，需在 **Edit widgets…** 单独添加。远程传输和隧道卡片由对应 Host 提供，也要更新远端插件。
- 升级后仍看不到命令、提示缺少 `TERN_EXE` 或连接空白时，先看[故障排查](troubleshooting.md)。
