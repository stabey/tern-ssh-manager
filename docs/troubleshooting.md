# 故障排查

[首页](../README.md) · [安装与升级](installation.md) · [连接配置与操作](configuration.md)

本文对应 v0.1.0 发布前版本。**先确认出错的是哪台 Tern Host**：在本机档案上排查本机，在远程 Host 档案上排查该 Host。SSH 目标服务器不需要安装 Tern 或插件的 Python、.NET 助手。

| 现象 | 先检查 |
| --- | --- |
| 搜不到 SSH、没有侧边栏、点击无反应 | [入口和窗口](#入口和窗口) |
| 超时、拒绝连接、认证失败 | [连接预检与实时排障](#连接预检与实时排障) |
| 已保存密码却仍要输入 | [密码与私钥](#密码与私钥) · [Windows 启动路径](#windows-启动路径) |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | [主机密钥变更](#主机密钥变更) |
| Windows 空白窗格、无法复用、重启后行为不同 | [Windows 启动路径](#windows-启动路径) · [复用和隧道](#复用和隧道) |
| SSH 已登录但自动命令没发出 | [登录脚本与就绪通知](#登录脚本与就绪通知) |
| 文件选择器不出现、重复认证、传输超时 | [SFTP 文件窗格](#sftp-文件窗格) |
| 需要反馈问题 | [收集诊断](#收集诊断) · [凭据与诊断文件](#凭据与诊断文件) |

## 入口和窗口

1. 在对应 Host 运行 `tern plugin list`。应只有需要的 `ssh-manager`，状态为 `ready`。刚升级时先保存工作，确认窗口端和旧守护进程都已重启到 Tern 1.0.0 或更新版本。修改插件文件后运行 `tern plugin reload ssh-manager`，再从管理器新开一次连接。`ready` 只表示加载成功，不代表认证或启动钩子已验证。
2. `Ctrl+Shift+P` 搜索 `SSH`。横向标签栏不显示垂直侧边栏，使用 **SSH: Open manager tab**。垂直标签栏可用 `Ctrl+Shift+E` 或 **SSH: Toggle sidebar**；若旧绑定仍指向 `plugin.ssh-manager-ui.sidebar`，改为 `plugin.ssh-manager.sidebar`。仅装远端插件时从远端配置本操作；没有空闲 Shell 时可能只复制命令。切换 Host 后列表为空，先确认档案保存在哪一端。
3. 新档案搜索不到：先保存，等一个约 1 秒的命令刷新周期；正在认证时可稍后再查。临时连接和草稿不会注册为服务器命令。重名时按分组和地址区分。侧边栏 `i` 是详情，配置本 `i` 是导入。
4. 删除或连接确认框关闭后，应能继续点击「新建连接」等底层按钮。如果弹框内容消失但界面仍被遮住，按 `Esc` 并记录当时的窗格宽度、关闭方式和版本。空图层仍可能保留遮罩；关闭时需同时重置图层角色并隐藏图层。输入框粘贴异常可尝试 Tern 原生粘贴动作、鼠标选区或 `Shift+方向键`，不要据控制端模拟按键推断物理键盘映射。
5. 配置本通过 `ssh-manager://` 内部链接交给窗口处理，窗口先认领请求，再读取档案、生成配置或访问凭据库。连接操作限配置本来源，文件窗格只处理自身的目录联动等请求。**终端输出中的同名 OSC 8 链接会被忽略**，不会代为连接或删除密码。若系统反而询问用哪个应用打开协议，检查窗口插件是否加载、版本是否匹配，不必注册系统协议。

### 钩子暂停或窗口暂时卡住

看到暂停提示时，先等恢复提示，不要反复点击连接。待处理的计时器、进程或下载回调可能在恢复后继续；提示本身不重放连接或登录脚本。等候期间可执行 **SSH: Copy diagnostics**。`timers: last heartbeat` 超过 5 秒表示心跳延迟，可能是窗口阻塞或暂时退避，不能仅凭这一项判断回调永久禁用。`unfinished stage` 指尚未完成的阶段；`late` 包括排队等待，不等于纯 Lua 执行时间。

为减少阻塞，窗口分阶段预加载 `store`、`ssh`、`i18n`、`login`、`auth` 后注册处理器，只加载需要的语言资源。命令项同步仅读取构造标签需要的字段，关闭非 SSH 窗格不重写 SSH 窗格记录。连接后的登录脚本启动、最近连接和窗格记录分开处理。原生调用即使不占 Lua 执行时间也可能阻塞窗口。

旧日志参考：Tern 0.9.9 的窗口 Lua 预算为 50 ms，Host 2 s，chrome 格式化及 `available` 4 ms，总耗时限制为相应预算的十倍。超限时从 5 秒起退避，短时间重复超限逐次翻倍，最多 5 分钟；更早版本可能需 `tern plugin reload` 才能恢复。这些是**历史版本的诊断背景**，不是当前版本的安装要求或对新版预算的保证。

## 连接预检与实时排障

选中档案按 `p`（**Inspect / Diagnose…**）。以下工具使用发起连接那台 Host 上的 OpenSSH，即使正常 Windows 会话用的是复用组件。

1. **看生效配置**：`ssh -G` 展开目标别名和生成的配置。核对 HostName、User、Port、IdentityFile、ProxyJump / ProxyCommand。内部别名如 `h12` 不等于原 OpenSSH 文件里的 `Host` 名。导入跳过 `Host *` 和 `Match`；需要默认项时见[导入导出与高级选项](configuration.md#导入导出与高级选项)。
2. **看连接探测**：预检会另发起 `BatchMode=yes`、`ConnectTimeout=5` 的连接并执行 `exit`，整体上限约 12 秒。显示的耗时包含连接和认证过程，并非单纯的 ICMP 往返时间。超时先查发起端的 DNS、网络、端口、防火墙和每一跳是否可达；`Connection refused` 则检查目标端口和服务监听。
3. **看详细过程**：实时 `ssh -vvv` 使用 `BatchMode=yes`、`ConnectTimeout=8`，整体上限约 20 秒，保留最多 120 行脱敏尾部输出。探测和详细排障都会避免执行档案的 `RemoteCommand`。需要交互密码、私钥口令或首次指纹确认时，非交互探测可能失败；这不等于正常登录必然失败。用实际交互式连接完成核验。
4. **针对结果操作**：诊断面板可修复私钥权限、重置已核验的主机记录、检查或关闭 ControlMaster、部署公钥。先确认操作对象，尤其不要把清空主机指纹当作通用网络修复方法。`y` 可复制不带已存密码的 SSH 命令，在同一 Host 手动排查；它依赖生成的配置，不会完整复现窗口通知、脚本或 Windows 复用路径。

如果远端菜单反复显示 `tput: unknown terminal`，在新开的连接中检查 `echo "$TERM"`。插件启动的 SSH 使用 `xterm-256color`，避免把 `xterm-kitty` 等专用名称直接传给缺少相应 terminfo 的服务器。Unix 在执行 SSH 前设置，Windows OpenSSH 路径由 `ssh-launch.cmd` 设置。不会改全局环境或服务器文件，旧窗格要重新连接。若远端初始化脚本又改写了 `TERM`，还要检查远端设置。

## 密码与私钥

- **仍询问密码**：先辨别是 SSH 登录密码、私钥口令、跳板密码还是 `su` / `sudo` 提示。四者不可互换。复制档案不会复制密码；本地和远程 Host 凭据分离。保存表单时留空保留已有凭据；要删除，点「清除密码」后保存。
- **单跳能填，多跳不能**：检查每个跳板档案的用户、地址和密码。OpenSSH 助手按提示开头的 `user@host` 区分各跳，无法确认归属时不在多跳间试填。使用配置补充时也可能存在额外跳板。逐个登录各跳核对，必要时改用密钥。
- **`UNPROTECTED PRIVATE KEY FILE` 或权限过宽**：先确认 Identity file 指向私钥而不是 `.pub`。诊断面板的修复操作在 Unix 执行 `chmod 600`，在 Windows 用 `icacls` 移除继承并授予当前账户权限。先核实文件归属，别对共享目录批量修改权限。
- **部署公钥失败**：该操作需要先能认证到正确账户，并能写入目标的 `~/.ssh/authorized_keys`。远端命令依赖兼容的 Shell 和权限工具；只开放 SFTP 的账户可能无法运行它。部署后另开新窗格验证，不要提前断开原会话。
- **Windows 显示旧版 OpenSSH、找不到 helper 或 ACL 错误**：见下文 Windows 启动路径。不要通过放宽密码目录权限绕过错误。

## 主机密钥变更

**先停止连接。** 通过独立可信渠道向管理员核对主机名、端口、是否重装或更换密钥，以及新 SHA256 指纹。不能确认就拒绝；关闭对话框也不要当作已信任。`accept-new` 不会接受已变更的密钥。

- Windows `tsm-mux.exe`、使用 `ssh_hostkey_guard.py` 的 Unix 交互终端以及支持该保护的 SFTP 路径可显示新旧指纹。当前握手先中断，默认拒绝。仅在明确确认且新指纹精确匹配后，才原子更新 `~/.ssh/known_hosts` 中的对应记录并重连。Unix 缺少可用 Python 时可能直接使用 OpenSSH，不出现插件的变更确认框。
- 原生 OpenSSH 直接拒绝时，**只有在确认变更合法后**才用诊断面板的 `ssh-keygen -R` 操作移除对应旧记录。注意非默认端口对应 `[host]:port`，并辨别变更发生在跳板还是目标。重新连接时再核对新指纹。不要删除整个 `known_hosts`，也不要关闭主机密钥检查。
- 并发认证会依次显示询问。每次请求用独立的 `askpass/hostkey-<随机数>.req` 和 `.ans`；替换授权必须绑定准确的新指纹（内部使用 `replace <SHA256>`）。不要手工创建或编辑问答文件。`SSH_MANAGER_HOSTKEY_WAKE` 可唤醒窗口；窗口共享检查定时器，认证或被唤醒时约 200 ms 一次，否则约 1000 ms。没有认证、唤醒信号或 SFTP 窗格时跳过目录扫描。已出现一个弹框时先处理它，再看下一条。

## Windows 启动路径

先用 **SSH: Copy diagnostics** 区分 `mux launcher` 和 `fixed launcher`。窗口向 Host 提交 `cmd.exe /d /c ssh-manager-launch <编码载荷>`，不把保存的密码放进启动参数。Host 的 `spawn` 钩子校验配置路径、档案别名、askpass 规则路径和就绪令牌，再选择实际程序。编码不是加密，不要公开原始载荷。

### `mux launcher`：可选复用组件

标准 Shell 由 Host 启动 `tsm-mux.exe connect --spec configs\mux-h<id>.json`，SFTP 由 `sftp.py` 启动 `tsm-mux.exe sftp --spec …`。配置文件不含保存的密码，`TSM_MUX_*` 传递配置、就绪和窗口信息。后台主进程使用受当前用户 SID ACL 保护的命名管道 `\\.\pipe\tsm-mux-<user>-<hash>` 保持 SSH2 链路，`persistSeconds` 默认为 600。组件直接读取 `askpass\ask-<id>.rules` 与 `pw-<id>`，不依赖本机 OpenSSH 8.4 或 .NET `csc.exe` 实现它自己的密码和指纹交互。

未见下载提示时，检查实际 Host 是否为 Windows x64 或 ARM64、是否已安装或跳过该组件版本、目标是否开启复用、所有跳板是否符合[复用条件](configuration.md#连接复用)。**SSH: Windows connection sharing…** 可重试或改用 Host 上的离线文件。v0.1.0 发布前在线下载可能不可用；网络、版本或 SHA-256 校验失败时使用 OpenSSH，不要替换固定摘要来绕过校验。

### `fixed launcher`：OpenSSH 回退

这条日志表示 Host 已接管启动参数，**不表示启动失败**。固定启动器是 `cmd.exe /d /c <插件目录>\ssh-launch.cmd`，`/d` 禁用 cmd AutoRun；新开标准窗格不先经用户默认 PowerShell 执行 `-c`，也不为每次连接生成 `askpass\run-*.cmd`、`configs\run-command-*.cmd` 或 `ask-*.cmd`。普通终端的默认 Shell 不变。若升级前已有卡住的 PowerShell 进程，重载不会替换它，需从管理器另开连接。

1. **确认实际 `ssh.exe`**：在 Host 新开的 PowerShell 执行 `Get-Command ssh -All` 和 `ssh -V`。部分 Windows 10 自带 OpenSSH 8.1，不支持 `SSH_ASKPASS_REQUIRE=force`；终端改为手输，保存密码的 OpenSSH SFTP 需要升级。更新可选功能或安装较新的 Win32-OpenSSH，确保 Tern 的进程环境也能找到新版本。
2. **确认 ACL**：启动器在连接进程里执行 `icacls`，账户为 `%USERDOMAIN%\%USERNAME%`，域为空时只用 `%USERNAME%`。首次锁定目录后记录 `.acl-ok`，后续按需检查本次规则和密码文件，不重复扫描全目录。ACL 失败会显示错误并停止。请确认 Host 账户、数据目录所有权和文件系统权限支持，不要自行伪造标记文件。
3. **确认密码助手**：OpenSSH 8.4+ 版本检查成功缓存为 `.openssh84-ok`。本机 .NET Framework 编译器按源码摘要生成 `askpass\helper-<hash>.exe`，通过 `helper.path` 定位，也会查找 `helper-*.exe` 并兼容旧 `helper-4.exe`。找不到时检查 `csc.exe`、目录写权限和安全软件的拦截记录。助手可用时设置 `SSH_ASKPASS`、`SSH_ASKPASS_REQUIRE=force`，`DISPLAY` 未定义时补 `1`。
4. **看退出码与恢复**：启动器在批处理括号块外调用 `ssh`，避免路径中的 `(x86)` 等破坏解析，用 `exit /b %errorlevel%` 保留真实退出码。规则、密码和配置内容未变时尽量不重写；即使固定文件名，覆盖写仍可能触发安全扫描。`Restart` 时 Host 通过 `SSH_MANAGER_ALIAS` 和启动路径识别窗格，重置工作目录和环境后重新启动。守护进程重启或升级恢复时可依据 `active-panes.json` 接管或重连；重新登录不保证恢复远端进程或尚未完成的脚本。

## 复用和隧道

- **重新连接仍使用旧设置**：在 **Inspect / Diagnose…** 检查 ControlMaster。先确认其他分屏、文件窗格和转发不再依赖它，再关闭主连接并重试。主连接默认保留 10 分钟，这与 SFTP 后端的空闲退出不是同一个计时器。
- **休眠后卡住**：macOS / Linux 查看 `~/.ssh/tsm-%C` 对应控制套接字。SFTP 可检测并清理失效控制连接，回退 `-o ControlMaster=no -o ControlPath=none` 直连。Windows 复用器可在重连或 `Restart` 时清理失效的主进程并重建，不必手工删除命名管道或替换正在运行的 EXE。
- **只转发的窗格没有 Shell**：这是 `ssh -N` 的预期行为。就绪后提示保持窗格打开，按 `Ctrl+C` 停止。若 `ExitOnForwardFailure=yes` 导致连接退出，先查监听端口是否已被普通连接、残留主连接或后台隧道占用，以及服务器是否允许该类转发。后台隧道断线会退避重连，在 **SSH tunnels** 查看原因或停止，不要再启动第二份。
- **小组件没有任务**：确认已单独添加 **SSH tunnels** / **SFTP transfers**，底栏可见，运行任务的 Host 也已更新插件。没有活动项目时组件自动隐藏。

## 登录脚本与就绪通知

先区分「没有认证就绪通知」和「没有匹配到提示」。查看诊断中的认证阶段与最后一步。首个空 Expect 要等连接就绪；有明确 Expect 时检查当前终端最后一个非空行，匹配区分大小写，不使用正则。连续两行等待相同提示时需有新输出。后续空 Expect 不等待上一条命令完成。超时是全流程共用，默认 30 秒，最多 300 秒。发送成功不代表远端命令成功。示例见[登录脚本](configuration.md#登录脚本)。

### 本机窗口

需要跟踪就绪时，OpenSSH 通过 `PermitLocalCommand=yes` 和 `LocalCommand` 在认证成功、连接建立后触发本次连接独立的隐藏回调。窗口捕获 `cx:window_key()`，使用 Tern 提供的 `TERN_EXE` 绝对路径执行 `tern ctl plugins run`，用 `TERN_WINDOW_KEY` 指回原窗口并清除继承的 `TERN_PANE`，不依赖当前焦点、终端标题或 Shell 提示符。`ctl` 不接受 `--window` 参数。缺少 `TERN_EXE` 时更新并重启窗口和守护进程，仅在 Shell 的 PATH 中添加另一个 `tern` 无法修复。

本机桌面就绪状态保存在内存，不创建或轮询 `.ready` 文件。通知早于窗格绑定也会保留；取消、退出、超时之后到达的通知不会重新激活连接。缺少通知时不会盲发空 Expect 命令。隐藏回调不出现在命令面板；插件重载会释放回调并清除进行中的认证状态，未完成的输入请手动完成或重新连接。

### Windows 与远程 Host

Windows OpenSSH 启动器收到 `SSH_MANAGER_READY` 后用 `:ready` 自回调，避免在 `LocalCommand` 中使用 cmd 不识别的 `\"` 嵌套引号。排查自定义启动环境时可对照以下**启动器内部片段，不要在终端直接执行**：

```bat
set SSH_MANAGER_CALLBACK="%~f0" ready
ssh -o PermitLocalCommand=yes -o "LocalCommand=cmd.exe /d /c call %%%%SSH_MANAGER_CALLBACK%%%%" %SSH_MANAGER_FORWARD% -F "%SSH_MANAGER_CONFIG%" "%SSH_MANAGER_ALIAS%"
```

第一行赋值不加外层引号或尾随空格。OpenSSH 用 `ready` 作为首参数再次调用脚本，入口 `if "%~1"=="ready" goto ready` 分流。本机清空 `TERN_PANE`，设置 `TERN_WINDOW_KEY=%SSH_MANAGER_WINDOW%`，调用 `"%TERN_EXE%" ctl plugins run "plugin.ssh-manager.%SSH_MANAGER_READY%"`。`SSH_MANAGER_FORWARD=-N` 时 `:ready_after_ctl` 输出转发已激活提示并返回 0，外层 SSH 保持运行。

远程 Tern Host 无法直接调用客户端窗口的 `ctl`，改由 Host 识别 `askpass/ready-<token>`。Windows OpenSSH 使用 `SSH_MANAGER_REMOTE_READY` 和 `SSH_MANAGER_ASKPASS_DIR`，复用器使用 `TSM_MUX_REMOTE_READY=1`。只装远端插件且在 Unix 空闲 Shell 中运行时，登录步骤可由 `ssh_expect.py` 接管；确认该 Host 有可用 Python，必要时指定 `SSH_MANAGER_PYTHON`。没有可用解释器时可能只启动普通 SSH。

## SFTP 文件窗格

### 无法打开、弹窗缺失或路径不对

- 在对应 Host 检查 Python 3.8+、OpenSSH 版本及 `SSH_MANAGER_PYTHON`。从诊断里看实际选择的解释器，不要仅凭当前 Shell 的 `python` 判断。Windows 的 Microsoft Store 占位别名不是解释器。安装 Tk 或切换解释器后重载插件；修改 Host 进程环境后重启 Host。详见[解释器探测顺序](installation.md#sftp-解释器与无桌面环境)。
- Windows / Linux 的密码或密钥口令对话框需要 Tk，macOS 使用 `osascript`。无桌面 Linux 或 `SSH_MANAGER_HEADLESS=1` 使用窗格内路径输入框。输入的是 **Host 上的本地路径**，不是客户端路径；没有 GUI 时优先配置无需弹窗的密钥认证。检查目标是否已启用 SFTP 子系统、账户是否允许访问 `defaultPath`。
- SSH 能登录但文件窗格认证失败：检查是否实际走 Windows OpenSSH 回退、跳板能否非交互认证、密钥口令是否需要图形输入。OpenSSH 路径使用 `sftp_askpass.py` / `sftp-askpass.cs`，Windows 首次使用会按源码内容编译并复用认证桥接程序，ACL 和子进程清理由 `sftp_windows.py` 处理。指纹变更见[主机密钥变更](#主机密钥变更)。
- 目录不跟随：先检查是否暂停、是否锁定了别的窗格 `#N`，再确认服务器会发送 OSC 7 或更新标题。若两者都没有，可按需开启会话临时 OSC 7 钩子并重连。只装远端插件时不一定有桌面窗口联动能力。

### 反复连接、超时、编辑与传输

- `sftp.luau` 在 Host 通过 `sftp_session.luau` 异步托管每个窗格自己的常驻 `sftp.py --stdio` 会话，目录、预览、编辑和传输共用该连接。不支持 `process.spawn` 时可回退到私有邮箱 `--session` 或单次执行，部分操作可能重新认证。常驻后端空闲 **300 秒（5 分钟）** 后退出；下一次操作可能重连。关闭窗格或卸载插件会终止相应子进程和编辑监听。
- 传输的默认超时是**连续 10 分钟没有进展**，不是整个文件只能传 10 分钟。文件选择对话框等待不计入。正常读写采用最多 64 个 32 KiB 请求的流水线，约每 120 ms 汇报字节数、百分比和速率到进度条及 `BlockCx:status`。取消整队用文件窗格 `Esc`，只取消一项用底栏任务卡片 **Cancel**。
- 覆盖前核实目标。无头环境先确认，再带 `--overwrite` 重新执行。递归传输跳过符号链接和 NTFS 联接点；Windows 对 FAT/SMB 零 inode 目录、大小写重名及安全软件短时占用 `os.replace` 有兼容处理。仍失败时检查本地文件是否被占用、大小写冲突、两端剩余空间和目录写权限。远端不支持 `posix-rename@openssh.com` 时不能假定覆盖是原子的。
- 用 `e` 编辑时，本地编辑器通过 `tern open --split right --wait` 打开临时副本，监听器约每 1.2 秒检查保存变化。回传遇到 `mtime` / `size` 冲突时，先保留自己的改动并核对远端最新版，避免直接覆盖。不要在回传完成前关闭文件窗格或重载插件。
- 目录看似缺项时，检查隐藏文件开关、过滤条件和超过 2000 项的截断提示；每页 100 项并不意味着全选只选当前页。

## 收集诊断

在出现问题的窗口运行 **SSH: Copy diagnostics**，最好在重载插件前复制。命令不依赖心跳定时器。报告可用于定位：

- **窗口**：档案 ID、生成配置、启动命令、askpass 准备状态、打开的窗格、认证完成或失败原因、指纹确认、脚本停在哪一步。
- **Host**：启动和退出码；`RESPAWN` 表示同一窗格再次启动，Windows 的 `mux launcher` 与 `fixed launcher` 可区分实际启动路径。
- **SFTP**：Python 探测及选用结果、失败时 `sftp.py` 的错误尾部。
- **时间线**：心跳距今多久、钩子暂停与恢复、仍在等待的步骤。尽量同时记下发生问题的时间、Tern 与插件版本、Host 操作系统和架构、是否双端安装、Shell / SFTP / 仅转发模式及最短复现步骤。

**分享前逐行检查**。诊断不主动记录保存的密码，但命令行、外部错误、路径、主机名、IP、用户名、代理参数和自定义选项仍可能含敏感信息。`ssh -vvv` 的自动脱敏不能保证覆盖所有形式。只附相关片段，替换敏感值，同一主机保持一致的代称。不要上传整个数据目录、凭据文件、原始私钥、未检查的导出配置或完整终端录屏。

## 凭据与诊断文件

诊断头部 `data=` 指向相应插件数据目录。各 Host 独立，文件含义如下：

| 文件或目录 | 用途与注意事项 |
| --- | --- |
| `kv.json` | 档案等插件数据，不是包含全部凭据的备份 |
| `configs/` | 按档案和模式生成的 OpenSSH 配置、Windows `mux-h<id>.json`。应在编辑器里修改档案，不靠手改生成文件持久化 |
| `active-panes.json` | 用于守护进程恢复时对应窗格和档案，不是终端内容快照 |
| `askpass/` | 登录密码文件、规则、认证助手、指纹问答和远程就绪通知。可能包含明文秘密，禁止分享 |
| `bin/v<版本>/<架构>-<摘要>/` | 另行安装且已校验的 Windows 复用器 |
| `sftp-session-*`、`previews/` | 后备会话通信和预览缓存，可能含远端数据 |
| `diag-host.log`、`diag-host.prev.log` | Host 当前诊断和上一次启动的日志备份 |

窗口日志保存在内存，每侧保留最近 300 行。Host 另在启动时尝试将上次日志备份到 `diag-host.prev.log`，约每秒将有变化的缓冲区写到 `diag-host.log`；写入失败保留待写状态，下周期重试。

macOS / Linux 的插件数据目录限制为 `0700`。SSH 密码在连接时按档案分拆为权限 `0600` 的 `askpass/pw-<id>`；配套 `0700` 的 `ask-<id>.sh` 不嵌入明文密码，使用 `umask 077` 和原子写入，内容未变时跳过重复生成。Windows 使用 `ask-<id>.rules` 和 `pw-<id>`，由当前账户 ACL 保护。修改或遗忘密码只清理对应档案的凭据文件。远程 Host 保存的 SSH 和脚本秘密另用受限文件，不能将本机钥匙串的安全边界套用到远端。

插件启动后会清理超过 24 小时且不再使用的临时连接，同时按有效档案、活动会话和待处理请求清理孤立配置、askpass 残留、`hostkey-*`、`ready-*`、`expect-*`、闲置 `sftp-session-*` 目录及预览临时文件。**24 小时并不是所有文件的统一过期时间**。编译生成的 `helper-*` 和 `sftp-askpass-*` 可保留复用。不要通过清空数据目录解决单个连接问题。
