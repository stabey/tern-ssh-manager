# Security / 安全说明

## Reporting a vulnerability / 报告漏洞

Do not post vulnerability details in public issues or pull requests. If GitHub shows **Security → Report a vulnerability** for this repository, use it. Otherwise, ask the maintainers for a private contact channel without disclosing the issue. In private, include the affected version or commit, environment, impact and minimal steps using dummy data.

请勿在公开 Issue 或 PR 中披露漏洞细节。若本仓库的 **Security** 页面有 **Report a vulnerability** 按钮，请通过它私下报告。若无此入口，请先向维护者询问私下联系方式，不要透露漏洞内容。私下报告时请提供受影响的版本或提交、运行环境、影响及使用虚构数据的最小复现步骤。

## Credentials and trust / 凭据与信任边界

- SSH passwords and login steps marked as secret use Tern’s secrets API on the desktop. **Plaintext can also exist on disk** in the plugin data directory (`secrets-pending/` for staging and `askpass/pw-*` for SSH authentication). Protect the account running SSH, including on a remote Tern Host. Do not share or sync this directory.
- Desktop SSH config exports omit saved passwords, but commands, environment values and paths may be sensitive. Keep secrets out of ordinary **Send** fields. A matching **Expect** prompt does not prove who will receive the input. Verify new or changed host fingerprints through a trusted channel.

- 桌面端通过 Tern 的凭据接口保存 SSH 密码和登录脚本中标为密码的内容。**磁盘上也可能有明文**：插件数据目录中的 `secrets-pending/` 用于暂存，`askpass/pw-*` 用于 SSH 认证。请保护运行 SSH 的账户（包括远程 Tern Host 上的账户），不要分享或同步该目录。
- 桌面端导出的 SSH 配置不含已保存的密码，但命令、环境变量值和路径仍可能涉及隐私。普通 **Send** 字段不要填写秘密。**Expect** 匹配提示符并不能验证接收方身份。遇到新的或变更的主机指纹，请通过可信渠道核对。
