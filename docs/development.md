# 开发、验证与分发

## 开发工作流（公开仓库主线）

日常开发直接在公开仓库 `stabey/tern-ssh-manager` 中进行：

- 在特性分支或 PR 中开发并验证变更，审查通过后合并到 `main`。
- [Tern 官方分发说明](https://docs.stencil.so/tern/guides/distribution.html)指出 `tern plugin install github.com/stabey/tern-ssh-manager` 直接读取默认分支，而非最新 Release，因此必须始终保持 `main` 可安装、可运行且无未审核的临时文件。
- 个人或本地私有辅助脚本（如私人发布包装脚本、临时测试数据）不提交到公开仓库。
- `mux/manifest.py` 中的 `RUNTIME` 与 `SOURCE` 维护受控文件白名单；新增或删除运行时文件、文档、图标或测试场景时同步更新白名单，以便 CI 在发版标签上校验工作区与发布快照完全一致。

## 本地开发

在装有 Tern 的开发机上从仓库根目录运行：

```sh
tern plugin types .
tern plugin link "$PWD"
tern plugin list
```

`tern.d.luau` 是本机 SDK 的编辑器提示，不参与运行和分发。链接安装会加载工作区代码，请用测试配置，不要连接生产服务器。已安装同 ID 的副本时，不要用 `--force` 覆盖链接；参考[安装指南](installation.md)。

`plugin.toml` 声明 Host、Window、自定义图标与 UI 入口。修改可见文字时同时维护 `locales/en.json` 和 `locales/zh.json`，键名保持排序且占位符名称一致。用 Tern 切换语言，确认未保存的草稿保留，并检查未支持语言下的英文回退。修改 SFTP 助手时验证 `python3 -I sftp.py --help`，不要依赖用户的 Python 搜索路径。

在安装了 Tern 1.0.7+ 的机器上，可以直接运行插件自动化回归与截图测试：

```sh
tern plugin test .
```

## 更新日志与发布说明规范（Release Notes Standard）

`CHANGELOG.md` 同时作为项目历史记录、GitHub Releases 发布说明和插件内「SSH 管理器更新」对话框的更新摘要来源，撰写时遵循以下规范：

1. **语义化版本（SemVer）**：使用 `vMAJOR.MINOR.PATCH`。存在破坏性变更时递增主版本，向后兼容的新功能与界面大改递增次版本，问题修复与细节调整递增补丁版本。
2. **双语分区结构**：每个版本上半部分为完整英文说明，中间用单独一行 `---` 分隔，下半部分为结构一一对应的完整中文说明。按实际变更选用标准三级分组：
   - 英文：`### Highlights`、`### Added`、`### Improved`、`### Fixed`、`### Compatibility`
   - 中文：`### 亮点`、`### 新增`、`### 优化`、`### 修复`、`### 兼容性`
3. **正文仅使用 `### ` 及以下标题**：CI 发布工作流按 `\n## ` 从 `CHANGELOG.md` 截取当前版本正文，版本说明内部禁止出现 `## ` 二级标题。
4. **禁止单行中英混拼**：不要在同一条项目符号中用 `/` 拼接中英文，保持中英文各自独立成段，兼顾 GitHub Releases 与插件内更新弹窗的阅读体验。
5. **面向用户撰写**：用清晰、简练的用户语言描述可见功能、体验改进与问题修复；不要在发布说明中列出内部文件名、函数名或 commit SHA。涉及最低 Tern 版本或平台支持差异时，在 `### Compatibility` / `### 兼容性` 中明确说明。
6. **维护方式**：发版前先将变更汇总在 `## Unreleased / 尚未发布` 下方；发版时在其下方切出 `## [vX.Y.Z](https://github.com/stabey/tern-ssh-manager/releases/tag/vX.Y.Z)`。

## 生成仅含公开文件的快照

导出和打包使用 Python 3.11+。扫描需要 `gitleaks`（CI 使用 8.30.1），编译需要 `luau-compile`（CI 使用 0.751）、Bash 与 Go 1.27.5。构建工具版本要求不同于[用户运行要求](installation.md)。

```sh
work=$(mktemp -d)
python3 mux/export.py "$work/source"
```

导出读取**当前工作区**，包括尚未提交的白名单文件。目标必须不存在。`mux/manifest.py` 的 `RUNTIME` 列出插件运行文件，`SOURCE` 在此基础上加入文档、构建、测试及工作流。新增模块需更新清单；不要改为递归复制仓库。导出不传递 Git 历史、开发机类型定义、缓存、凭据目录、构建产物或其他未列文件。缺文件、符号链接、翻译键或占位符不匹配、扫描器缺失或发现泄露时均停止，不交付新目录。

Gitleaks 检查导出的文件，不检查原仓库历史，也不能替代人工隐私审查。逐项检查图片、诊断示例、路径、主机信息和第三方授权。

## 验证和打包

在快照中执行，避免开发目录中的额外文件掩盖依赖缺失：

```sh
cd "$work/source"
luau-compile --null ./*.luau ui/*.luau
python3 -m compileall -q .
python3 -I sftp.py --help
(cd mux && go mod verify && go test -mod=readonly ./...)
bash mux/build.sh
(cd dist && shasum -a 256 -c SHA256SUMS)
```

Linux 可使用 `sha256sum -c SHA256SUMS`。`dist/`、`__pycache__/` 是构建输出，不要把测试过的目录直接整树上传。需要交付源码时重新执行导出，选择新的空路径。

- `tern-ssh-manager.zip` 是通用包，不含 EXE。两个 `tern-ssh-manager-windows-<架构>.zip` 分别包含对应的 `bin/tsm-mux.exe`。解压后用 `tern plugin install <目录>` 安装。
- `tsm-mux-windows-{amd64,arm64}.exe` 是按需下载的独立文件。所有 ZIP 内均有 `LICENSE`、`THIRD_PARTY_NOTICES.md`；独立分发 EXE 时也应附上这些文件。
- SHA256 校验不是 Authenticode 签名。不要在固定哈希生成后再修改或签名 EXE；变更会令插件拒绝加载。

## 版本和发布流程

1. 更新 `plugin.toml` 的 `version`、将 `CHANGELOG.md` 中 `## Unreleased / 尚未发布` 下的双语发布说明切分为 `## [vX.Y.Z](https://github.com/stabey/tern-ssh-manager/releases/tag/vX.Y.Z)`，并检查受影响的许可声明与 `mux/manifest.py`。
2. 版本、Go 工具链、依赖或 EXE 源码变动时，在仓库根目录运行 `bash mux/build.sh --update-pins`，审阅 `mux_release.luau` 的版本和两个摘要。不要为消除未知构建差异盲目刷新摘要。
3. 执行完整本地验证（快照导出、编译、Go/Python 检查、隐私检查及 `tern plugin test .`）。Windows 实机需验证两种架构上的首次同意、拒绝、离线安装、摘要不匹配、OpenSSH 回退及 SSH/SFTP 复用。远程 Host 要单独验证平台判断、凭据位置及跨机器认证。测试只使用临时账号，避免把日志和秘密放入仓库或发布目录。
4. 合并到 `main` 后，推送与 `plugin.toml` 版本一致的标签 `vX.Y.Z`（例如 `git tag v0.2.0 && git push origin main v0.2.0`）。
5. `main` 推送、PR、手动运行和 `v*` 标签触发 CI 检查。手动运行只生成 Actions Artifact。只有 `stabey/tern-ssh-manager` 在可见性为 **public** 时推送与清单一致的 `v主.次.补丁` 标签、受控文件清单与 `git ls-files` 一致且 Linux 和 Windows 检查通过，才会自动创建 GitHub Release。发布任务不检出源码，独享写入权限；不要给构建任务添加发布令牌。保护默认分支及版本标签，仅允许维护者发布。
6. 发布后从干净环境核对版本资产、安装通用包，确认 Windows Host 经用户同意后可在线下载，并在校验失败时拒绝使用。

没有官方插件注册表；仓库可添加 `tern-plugin` 主题，按 [Awesome Tern 贡献指南](https://github.com/theblazehen/awesome-tern/blob/main/CONTRIBUTING.md) 提交社区目录 `list.yml` 变更。社区收录不代表官方审核。
