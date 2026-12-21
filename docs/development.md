# 开发、验证与分发

## 本地开发

在装有 Tern 的开发机上从仓库根目录运行：

```sh
tern plugin types .
tern plugin link "$PWD"
tern plugin list
```

`tern.d.luau` 是本机 SDK 的编辑器提示，不参与运行和分发。链接安装会加载工作区代码，请用测试配置，不要连接生产服务器。已安装同 ID 的副本时，不要用 `--force` 覆盖链接；参考[安装指南](installation.md)。

`plugin.toml` 声明 Host、Window 和 UI 入口。修改可见文字时同时维护 `locales/en.json` 和 `locales/zh.json`，占位符名称保持一致。用 Tern 切换语言，确认未保存的草稿保留，并检查未支持语言下的英文回退。修改 SFTP 助手时验证 `python3 -I sftp.py --help`，不要依赖用户的 Python 搜索路径。

## 生成仅含公开文件的快照

导出和打包使用 Python 3.11+。扫描需要 `gitleaks`（CI 使用 8.30.1），编译需要 `luau-compile`（CI 使用 0.751）、Bash 与 Go 1.27.5。构建工具版本要求不同于[用户运行要求](installation.md)。

```sh
work=$(mktemp -d)
python3 mux/export.py "$work/source"
```

导出读取**当前工作区**，包括尚未提交的白名单文件。目标必须不存在。`mux/manifest.py` 的 `RUNTIME` 列出插件运行文件，`SOURCE` 在此基础上加入文档、构建、测试及工作流。新增模块需更新清单；不要改为递归复制仓库。导出不传递 Git 历史、开发机类型定义、缓存、凭据目录、构建产物或其他未列文件。缺文件、符号链接、翻译键或占位符不匹配、扫描器缺失或发现泄露时均停止，不交付新目录。

Gitleaks 检查导出的文件，不检查原仓库历史，也不能替代人工隐私审查。逐项检查图片、诊断示例、路径、主机信息和第三方授权。首次建立独立仓库时只导入审核后的快照，切勿镜像开发仓库。后续更新应在公开仓库原有历史上审查新增、修改及删除的文件。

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

## 版本和发布门禁

1. 更新 `plugin.toml` 的 `version`、[更新记录](../CHANGELOG.md)和受影响的许可声明。版本、Go 工具链、依赖或 EXE 源码变动时，在开发目录运行 `bash mux/build.sh --update-pins`，审阅 `mux_release.luau` 的版本和两个摘要。不要为消除未知构建差异盲目刷新摘要。
2. 重新导出和构建。Windows 实机需验证两种架构上的首次同意、拒绝、离线安装、摘要不匹配、OpenSSH 回退及 SSH/SFTP 复用。远程 Host 要单独验证平台判断、凭据位置及跨机器认证。测试只使用临时账号，避免把日志和秘密放入发布目录。
3. `main` 推送、PR、手动运行和 `v*` 标签触发检查。手动运行只生成 Actions Artifact。只有 `stabey/tern-ssh-manager` 在可见性为 **public** 时推送与清单一致的 `v主.次.补丁` 标签、受控文件清单一致且 Linux 和 Windows 检查通过，才会创建 GitHub Release。发布任务不检出源码，独享写入权限；不要给构建任务添加发布令牌。保护默认分支及版本标签，仅允许维护者发布。
4. 发布后从干净环境核对版本资产、安装通用包，确认 Windows Host 经用户同意后可在线下载，并在校验失败时拒绝使用。首次公开前无法通过公开 URL 验证此链路。

[Tern 官方分发说明](https://docs.stencil.so/tern/guides/distribution.html)指出 Git 安装读取默认分支，而非最新 Release。保持默认分支可安装。没有官方插件注册表；公开后可添加 `tern-plugin` 主题，按 [Awesome Tern 贡献指南](https://github.com/theblazehen/awesome-tern/blob/main/CONTRIBUTING.md) 提交社区目录 `list.yml` 变更。社区收录不代表官方审核。
