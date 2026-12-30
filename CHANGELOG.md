# Changelog / 更新日志

## Unreleased / 尚未发布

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
