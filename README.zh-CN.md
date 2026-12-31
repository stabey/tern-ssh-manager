# SSH Manager for Tern

[English](README.md) · 简体中文

在 [Tern](https://stencil.so/tern) 里管理 SSH 连接、浏览 SFTP 文件、运行后台端口转发。连接普通 SSH 服务器时，**不用在目标服务器上安装 Tern**。插件默认使用发起连接一侧的 OpenSSH，Windows 也可选装连接复用组件。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/manager-zh-dark.png">
  <img src="docs/images/manager-zh.png" alt="Tern 中的 SSH 管理器、分组列表与连接详情">
</picture>

- **快速查找与整理服务器**：从 `~/.ssh/config` 预览并导入主机，使用分组、与标签颜色联动的圆角图标（支持自动识别或自定义）、网格/列表视图、顶部统一搜索与快速连接以及 `全部 / 最近 / 活跃 / 隧道` 筛选快速定位连接。
- **自定义分屏工作区**：分屏登录同一台服务器，或直接保存当前标签页的 SSH 多窗格分屏布局与比例，重开时精准还原并在拖动调整后自动记住比例。
- **自适应 SFTP 文件浏览**：窄分屏下精简为两行工具栏与滑出式面板，宽屏下自动展开为含「位置」侧栏、无边框文件列表与带可视化 3×3 权限矩阵检查器的三栏工作区；支持跟随终端目录、预览与编辑远程文件及双向批量传输。
- **可视化内网访问与悬浮监控**：支持多级跳板路由可视化展示、本地/远程/SOCKS 端口转发和自动重连后台隧道，并可通过非模态悬浮 SSH 监视器随时查看活跃会话、隧道与 SFTP 窗格。
- **原生 Tern 深度融合**：内置自定义 SVG 插件图标、支持在「设置 → 键盘」中检索与自定义的窗格作用域命令、桌面端垂直侧边栏以及 Tern 1.0.7+ 移动端抽屉侧边栏支持。

## 安装

支持 macOS、Linux 和 Windows，需 **Tern 1.0.0 或更高版本**。请确认 `tern` 和 OpenSSH 的 `ssh`、`ssh-keygen` 在 `PATH` 中。Windows 可在系统的「可选功能」中安装「OpenSSH 客户端」；自动填入已保存的密码需要 OpenSSH 8.4 或更高版本。

如果 `PATH` 中有 Git，可直接安装默认分支的最新代码：

```sh
tern plugin install github.com/stabey/tern-ssh-manager
tern plugin list
```

已有源码时，在包含 `plugin.toml` 的目录执行 `tern plugin install .`。

要固定版本或离线安装，请从 [Releases](https://github.com/stabey/tern-ssh-manager/releases) 选一个 ZIP。先对照 `SHA256SUMS` 核对 SHA-256 摘要，再解压到一个空目录。

| 发布包 | 适用场景 |
| --- | --- |
| `tern-ssh-manager.zip` | 各平台通用，不含 EXE。 |
| `tern-ssh-manager-windows-amd64.zip` | Windows x64，内含可选的连接复用组件。 |
| `tern-ssh-manager-windows-arm64.zip` | Windows ARM64，内含可选的连接复用组件。 |

假设解压后 `plugin.toml` 位于 `./tern-ssh-manager/`，执行 `tern plugin install ./tern-ssh-manager`。传入的是**目录，不是 ZIP 文件**。也可以在 Tern「偏好设置 → 插件 → 安装…」中选择该目录。[Tern 插件拥有当前账户的访问权限](https://docs.stencil.so/tern/concepts/security.html)，请只安装可信来源的代码。

## 第一次连接

1. 在 `tern plugin list` 中找到状态为 `ready` 的 `ssh-manager`。回到 Tern，按 `Ctrl+Shift+P` 打开命令面板，运行 **SSH 管理器**。
2. 点 **+** 新建并保存连接，或运行 **导入 SSH 配置**，预览后勾选主机。只想临时连接时，运行 **SSH 快速连接**，输入 `user@host:2222`。
3. 打开连接。首次连接时，先向管理员核对主机指纹，再选择信任。在 SSH 终端按 `Ctrl+Alt+U` 可打开对应的 SFTP 文件窗格。

界面语言跟随 Tern，支持简体中文和英文。使用垂直标签栏时，按 `Ctrl+Shift+E` 切换侧边栏（在 Tern 1.0.7+ 移动端，侧边栏面板也会自动显示在手机抽屉中）；使用横向标签栏时，可通过 **SSH：打开管理器标签页** 使用独立配置本，或运行 **SSH：显示或隐藏悬浮监视器** 打开常驻悬浮状态面板。SSH 管理器与 SFTP 窗格的专属命令均可在「设置 → 键盘」中搜索并自定义快捷键。

## 兼容性与可选组件

- **SFTP**：在发起连接的一侧准备 Python 3.8+ 和 OpenSSH 8.4+。Windows 和 Linux 的图形对话框使用 Tcl/Tk，macOS 使用系统对话框。无桌面环境可在运行插件的 Tern Host 上设置 `SSH_MANAGER_HEADLESS=1`，重启宿主后手动输入传输路径。目标服务器只需开启 SFTP 子系统，不需要 Python。
- **远程 Tern Host**：同一个插件包包含窗口端和宿主端。平时从本机发起 SSH，只装桌面端即可。要从已有的远程 Tern Host 发起 SSH，建议在那台 Host 上也安装插件和依赖。只在 Host 安装时，接入它的客户端（包括 iOS）可打开 **SSH** 配置本窗格，但没有本地插件提供的桌面侧栏。手机和网页端的文件对话框及本地桌面操作有限制。
- **连接复用**：macOS 和 Linux 使用 OpenSSH `ControlMaster`。Windows x64 和 ARM64 可选用独立的 SSH 实现 `tsm-mux` 复用兼容的连接。不需要时选择「继续使用 OpenSSH」。以后可切换到发起连接的 Host，运行 **SSH: Windows 连接复用…**。可安装内含组件的 ZIP、指定 `tsm-mux-windows-amd64.exe` 或 `tsm-mux-windows-arm64.exe` 的绝对路径，或主动选择从 GitHub 下载。插件会按内置的 SHA-256 摘要校验组件。使用 `ProxyCommand`、X11 转发或额外 OpenSSH 选项等配置时仍走 OpenSSH。

## 更新与卸载

桌面端运行 **SSH 管理器：检查更新…** 可查看当前版本、最新稳定版、更新说明和联网开关。官方 GitHub 安装默认每 24 小时自动检查一次；本地 ZIP 副本默认关闭，开发链接版和其他 Git 来源不参与。点 **SSH** 旁的小圆点可查看详情、跳过此版本或推迟 24 小时。不会静默安装。选择「立即更新」并确认后才下载、校验发行包并用 Tern CLI 替换本机副本。请先结束传输、保存草稿，远程 Tern Host 需单独更新。

先等文件传输和登录脚本结束。更新已安装的副本时，使用**新版**解压目录执行 `tern plugin install ./tern-ssh-manager --force`；也可用 `tern plugin install github.com/stabey/tern-ssh-manager --force` 更新到默认分支。Tern 会替换插件包并重载。单独执行 `tern plugin reload ssh-manager` 只重载现有代码，不会下载更新。

使用 `tern plugin link .` 链接源码的开发者，直接更新源码目录即可。要改用安装副本，先执行 `tern plugin unlink ssh-manager`。卸载已安装的副本用 `tern plugin remove ssh-manager`。卸载会保留插件数据目录，**不等于清除凭据**。详见 Tern 官方[分发指南](https://docs.stencil.so/tern/guides/distribution.html)和[命令行参考](https://docs.stencil.so/tern/reference/cli.html)。

## 隐私与安全

连接档案和生成的 SSH 配置保存在发起连接的 Tern Host 的插件数据目录中。私钥字段只记录路径。桌面端通过 `tern.secrets` 保存 SSH 密码和登录脚本中的密码，优先使用系统凭据库，不可用时回退到私有文件。远程 Tern Host 上的密码保存在**该 Host 上**限制访问权限的文件中，不走桌面钥匙串。自动填充 SSH 密码还可能在 `askpass/` 中留下当前账户可读的密码文件。请保护好整个数据目录和备份，共享机器上优先使用密钥认证。

只对可信提示启用自动登录，不要把秘密写进普通脚本行或额外选项。分享导出配置、诊断信息前，请检查地址、用户名、路径和命令。漏洞请按[安全说明](SECURITY.md)私下报告。

## 常见问题

**连接后，服务器会成为 Tern 远程 Host 吗？** 不会。Tern 自带的远程 Host 功能需要在目标机器上运行 `tern daemon`。这里的连接档案只用于打开 SSH 终端、SFTP 会话或隧道。

**为什么有些配置没导入？** 导入器提取具体的 `Host`，跳过通配符和 `Match` 块。如果依赖 `~/.ssh/config` 中的默认值，请查看档案的高级设置。

**插件已经 `ready`，为什么还是连不上？** `ready` 不代表网络和认证已通过。选中连接后按 `p`，检查实际生效的 SSH 配置和连接日志。遇到主机密钥变更时，务必先通过独立渠道核对新指纹，再决定是否替换。

## 更多文档

[安装与升级](docs/installation.md) · [连接配置与操作](docs/configuration.md) · [故障排查](docs/troubleshooting.md) · [开发与构建](docs/development.md)

[更新日志](CHANGELOG.md) · [许可证](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
