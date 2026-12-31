# Changelog / 更新日志

## Unreleased / 尚未发布

## [v0.2.2](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.2.2)

### Added

- **Right-click context menus with Close pane:** Right-clicking anywhere in the SSH Manager (host cards, list rows, or blank space) now opens a native context menu with quick connection, management, and **Close pane** actions. Right-clicking anywhere in the SFTP file browser—including file/folder rows, empty directories, and disconnected states—now also exposes **Close pane**, cleanly ending active SFTP sessions without leaving a dead pane behind.

### Improved

- **SFTP hidden dotfiles toggle (`.*`):** Restored a compact `.*` button beside the SFTP filter bar across narrow, compact, and wide layouts so hidden files can be toggled in one click, and added a direct **Show dotfiles** button inside the empty state whenever a directory contains only hidden files.

---

### 新增

- **SSH 管理器与 SFTP 面板右键菜单及关闭窗格**：在 SSH 管理器的主机卡片、列表行或空白区域右键即可打开原生上下文菜单，快速执行连接、管理操作或直接**关闭窗格**；在 SFTP 文件浏览器的文件行、空目录或断开状态区域右键同样支持直接**关闭窗格**，自动结束活跃会话且不残留失效窗格。

### 优化

- **SFTP 隐藏文件开关（`.*`）**：在窄屏、中等和宽屏布局的筛选栏旁恢复了紧凑的 `.*` 快捷开关按钮，一键切换隐藏点文件显示；当目录中仅包含隐藏文件时，空状态提示区域新增直接可点击的**显示隐藏文件**按钮。

## [v0.2.1](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.2.1)

### Fixed

- **Tern 1.0.8 async file I/O compatibility:** Properly await asynchronous file writes and removals across Windows connection-sharing installation, in-plugin updates, SSH configuration/helper preparation, and host-key verification prompts while remaining compatible with Tern 1.0.0–1.0.7.
- **SFTP side-by-side placement (`Ctrl+Alt+U`):** Opening SFTP from a focused SSH terminal on desktop now splits cleanly side-by-side (~60% terminal / ~40% SFTP) instead of taking over the pane and parking the SSH terminal.
- **SSH pane Restart error toast:** Restarting a disconnected SSH pane after a plugin reload, update, or Tern restart no longer shows a “No plugin has this action” error notification when reconnecting.

### Improved

- **Windows connection-sharing reuse and reliability:** Reuses an already-verified `tsm-mux` binary across plugin updates whenever its digest is unchanged, retries briefly if Windows Defender holds a transient file lock after download, and reports clearer diagnostic errors when remote installation fails.

---

### 修复

- **兼容 Tern 1.0.8 异步文件写入与删除**：在 Windows 连接复用组件安装、插件内自动更新、SSH 配置与辅助文件生成以及主机密钥确认流程中正确等待异步写入完成，同时保持对 Tern 1.0.0–1.0.7 的向后兼容。
- **修复 `Ctrl+Alt+U` 打开 SFTP 时停放 SSH 终端的问题**：在桌面端从当前 SSH 终端打开 SFTP 现已稳定采用左右分屏（约 60% 终端 / 40% SFTP），不再覆盖原窗格并将 SSH 终端停放为悬浮卡片。
- **修复重启已断开 SSH 窗格时的误报提示**：在重载插件、升级或重启 Tern 后，点击已断开 SSH 窗格的 Restart 重新连接时，不再弹出 “No plugin has this action” 错误提示。

### 优化

- **优化 Windows 连接复用组件的复用与稳定性**：插件升级时若 `tsm-mux` 二进制摘要未变化，自动复用已校验的本地文件而不再重复下载；下载后遇到 Windows Defender 短暂占用文件时自动重试，并在远程安装失败时提供更清晰的错误诊断信息。

## [v0.2.0](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.2.0)

### Highlights

- Redesigned the SSH Manager, sidebar, connection editor, and SFTP file browser to match Tern’s native visual language, featuring squircle host icons, adaptive layouts, and cohesive light and dark themes.
- Upgraded to Tern 1.0.7 capabilities with custom plugin icons, a non-modal floating SSH Monitor, custom split workspaces with live ratio persistence, mobile drawer sidebar support, and block-scoped keyboard commands.

### Added

- **Custom and automatic profile icons:** Choose from 8 built-in host icons or use Auto mode to distinguish servers, jump hosts, and port-forwarding profiles across the manager, sidebar, editor, and floating monitor.
- **Floating SSH Monitor:** Toggle a persistent, non-modal top-right HUD showing active SSH sessions, background tunnels (with quick Retry and Stop controls), and open SFTP panes without stealing terminal focus or dismissing on Escape.
- **Custom split workspaces:** Save the current tab’s SSH split layout and exact pane ratios as a workspace, restore ratios when reopening, and persist manual divider resizes automatically.
- **SFTP File Inspector and visual 3×3 permissions matrix:** Inspect selected remote files with quick actions, copyable paths, and clickable Owner/Group/Other `R/W/X` permission toggles synced live with octal mode input.
- **SFTP Places sidebar:** Jump quickly between Home, Root, pinned Bookmarks, and recently visited remote directories.
- **Phone drawer sidebar:** On Tern 1.0.7+, the SSH sidebar panel automatically appears inside the mobile drawer with touch-friendly spacing and controls.
- **Block-scoped commands and keyboard descriptions:** Added dedicated commands for the SSH Manager and SFTP panes, custom SVG icons in the command palette and widgets, and localized descriptions searchable in **Settings → Keyboard**.

### Improved

- **SSH Manager and Sidebar V2:** Replaced left vertical color bars with squircle icon tiles synced to Tern tab colors, added a Grid/List view switcher, unified search and quick connect in the top bar, added `All / Recent / Live / Tunnels` filter pills, and introduced a slide-over Inspector displaying jump-host route chains and port forwards.
- **Narrow-first adaptive SFTP browser:** Automatically adapts between a compact 2-row narrow split layout (with slide-over Places and Inspector drawers), a medium layout, and a full 3-column wide workspace as panes resize; replaced row dividers and permanent checkboxes with borderless rounded rows, hover quick actions, a floating batch bar, and a compact transfer progress capsule.
- **Compact Connection Editor:** Streamlined the Add/Edit modal into a 2-column layout with an icon and tab-color picker, live squircle preview, modern toggle switches, and configured-section indicators.

### Fixed

- **Editor Escape protection:** Pressing Escape with unsaved edits now preserves the draft and asks for confirmation before discarding changes.
- **Updates modal dismissal:** Closing the Updates dialog with Escape now resets its open state reliably and lets an active update finish cleanly in the background.

### Compatibility

- Requires **Tern 1.0.0 or later**. Features introduced in newer Tern versions—such as custom plugin icons, block-scoped commands, floating monitor panels, split-ratio restoration, and phone drawer sidebar mounting—activate automatically on Tern 1.0.2–1.0.7+ and degrade gracefully on earlier Tern 1.0.x builds.

---

### 亮点

- 全面焕新 SSH 管理器、侧边栏、连接编辑器与 SFTP 文件浏览器的视觉体验，采用与 Tern 原生界面一致的圆角图标卡片、自适应布局以及深浅色主题体系。
- 全面接入 Tern 1.0.7 新能力，支持自定义插件图标、非模态悬浮 SSH 监视器、可保存自定义分屏比例的工作区、移动端抽屉侧边栏以及窗格作用域快捷键命令。

### 新增

- **自定义与自动识别的连接图标**：支持从 8 款内置主机图标中自由选择，或保持「自动」模式，按连接属性自动区分普通服务器、跳板机与端口转发配置，并在管理器、侧边栏、编辑器与悬浮监视器中统一显示。
- **悬浮 SSH 监视器**：在窗口右上角开关常驻的非模态监视面板，集中查看活跃 SSH 会话、后台隧道（支持一键重试与停止）以及已打开的 SFTP 窗格，不抢占终端输入，也不会被 Esc 误关。
- **自定义分屏工作区**：支持直接保存当前标签页的 SSH 分屏结构与窗格比例，重新打开时精准还原比例，并在拖动分隔条调整大小后自动持久化保存。
- **SFTP 文件检查器与可视化 3×3 权限矩阵**：查看所选远程文件的详细信息、一键复制路径与常用操作，并通过可点击的所有者/用户组/其他 `R/W/X` 开关与八进制权限输入框实时联动修改权限。
- **SFTP 位置侧栏**：快速跳转主目录、根目录、收藏书签与近期访问的远程目录。
- **移动端抽屉侧边栏**：在 Tern 1.0.7 及以上版本中，SSH 侧边栏面板会自动融入手机抽屉，并提供适合触控的布局与交互体验。
- **窗格作用域命令与快捷键说明**：为 SSH 管理器与 SFTP 窗格新增专属命令，在命令面板与状态组件中展示自定义 SVG 图标，并为全部命令补充中英文说明，可在「设置 → 键盘」中检索与自定义快捷键。

### 优化

- **SSH 管理器与侧边栏 V2**：移除左侧竖条颜色标识，改用与 Tern 标签颜色联动的圆角图标徽章；新增网格/列表视图切换、顶部统一搜索与快速连接栏、`全部 / 最近 / 活跃 / 隧道` 筛选标签，以及可滑出查看跳板路由链与端口转发的右侧详情面板。
- **窄屏优先的三档自适应 SFTP 浏览器**：随窗格宽度自动在窄分屏两行精简模式（支持滑出式位置/详情抽屉）、中等模式与宽屏三栏工作区之间切换；取消列表横线与常驻勾选列，改用无边框圆角行、悬停快捷操作、悬浮批量操作栏与紧凑传输进度条。
- **更紧凑的连接编辑器**：采用两栏布局重构新建/编辑对话框，新增图标与标签颜色选择器、实时徽章预览、现代拨动开关及已配置分区的状态指示点。

### 修复

- **编辑器 Esc 防误丢保护**：存在未保存修改时按 Esc 不再直接丢失草稿，而是保留内容并弹出放弃确认提示。
- **更新对话框关闭状态修复**：按 Esc 关闭更新对话框后能够正确重置打开状态，且正在进行的更新会继续在后台平稳完成。

### 兼容性

- 需要 **Tern 1.0.0 或更高版本**。自定义图标、窗格作用域命令、悬浮监视面板、分屏比例还原及手机抽屉侧边栏等新能力会在 Tern 1.0.2–1.0.7+ 自动启用，并在早期 Tern 1.0.x 版本上优雅降级。

## [v0.1.5](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.1.5)

- Improve Windows SSH pane recovery after a Tern daemon restart, including multiple windows and changed helper paths. / 改善 Windows 上 Tern 守护进程重启后的 SSH 窗格恢复，支持多窗口和复用组件路径变更。

## [v0.1.4](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.1.4)

- Windows `tsm-mux` keeps the pane and offers Restart when an interactive shell exits successfully after at least 30 seconds without input. Remote commands and SFTP are unaffected. / Windows `tsm-mux` 交互式 Shell 在至少 30 秒无输入后正常退出时保留窗格，可用 Restart 重连。远程命令和 SFTP 不受影响。

## [v0.1.3](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.1.3)

- Fix SFTP session cancellation and shutdown hangs, support jump hosts when local config paths contain spaces (such as macOS `Application Support`) or reference unimported `~/.ssh/config` aliases, and wrap Unix SSH launch commands safely for non-POSIX shells like `fish`. / 修复 SFTP 会话取消与退出卡死，支持本地配置路径含空格（如 macOS `Application Support`）及引用未导入 `~/.ssh/config` 跳板机别名时的连接，并兼容 `fish` 等非 POSIX Shell 的 SSH 启动引号转义。

## [v0.1.2](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.1.2)

- Check for stable releases in SSH Manager, snooze or skip reminders, and install a verified package after confirmation. / SSH 管理器支持稳定版更新提醒、稍后提醒、跳过版本及确认后校验安装。

## [v0.1.1](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.1.1)

- The SSH Manager block now follows Tern’s theme for panels, selections, controls and dialogs. / SSH 管理器窗格的面板、选中状态、控件和对话框现在跟随 Tern 主题。

## [v0.1.0](https://github.com/stabey/tern-ssh-manager/releases/tag/v0.1.0) — First public release / 首个公开版本

### Added / 新功能

- Manage SSH profiles in English or Chinese, import and export OpenSSH configuration, and connect through jump hosts. / 使用中英文界面管理 SSH 连接，导入、导出 OpenSSH 配置，通过跳板机连接。
- Run Expect/Send login scripts, set up local, remote or dynamic port forwarding, and manage background tunnels. / 执行 Expect/Send 登录脚本，配置本地、远程或动态端口转发，管理后台隧道。
- Browse, preview, edit and transfer remote files in a graphical SFTP pane. / 在图形化 SFTP 窗格中浏览、预览、编辑和传输远程文件。
- Reuse SSH connections via OpenSSH ControlMaster on macOS and Linux or the optional `tsm-mux` helper on Windows. / 在 macOS 和 Linux 上通过 OpenSSH ControlMaster、在 Windows 上通过可选的 `tsm-mux` 辅助程序复用 SSH 连接。
