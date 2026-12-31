# SSH Manager for Tern

English · [简体中文](README.zh-CN.md)

Manage SSH connections, open SFTP files and keep port forwards running in [Tern](https://stencil.so/tern). Connect to an ordinary SSH server **without installing Tern on it**. The plugin uses OpenSSH on the machine you connect from, with optional connection sharing on Windows.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/manager-en-dark.png">
  <img src="docs/images/manager-en.png" alt="SSH Manager in Tern with grouped profiles and connection details">
</picture>

- **Find and organize servers:** import selected hosts from `~/.ssh/config`, organize profiles with groups, tab-synced squircle icons (auto-derived or custom), Grid/List views, unified search/quick connect, and filter pills (`All`, `Recent`, `Live`, `Tunnels`).
- **Open custom workspaces:** split a session into another login on the same server, or save and reopen multi-pane SSH split layouts with exact pane ratios preserved across resizes.
- **Work with remote files:** browse in a narrow-first adaptive SFTP pane (collapsing to a clean 2-row split or expanding to a 3-column workspace with Places, borderless file rows, and a File Inspector featuring a visual 3×3 `chmod` matrix), follow the terminal’s directory, preview or edit files, and transfer folders in either direction.
- **Monitor and reach private networks:** chain jump hosts with a visual route preview, configure local, remote or SOCKS forwards, run reconnecting background tunnels, and track live sessions, tunnels and transfers in a non-modal floating SSH Monitor.
- **Native Tern integration:** custom SVG plugin icons, block-scoped commands with searchable **Settings → Keyboard** descriptions, vertical sidebar on desktop, and automatic phone drawer sidebar support on Tern 1.0.7+.

## Install

Use **Tern 1.0.0 or later** on macOS, Linux or Windows. Have `tern` and OpenSSH (`ssh`, `ssh-keygen`) on `PATH`. On Windows, install the **OpenSSH Client** optional feature. Use OpenSSH 8.4+ for saved-password autofill on Windows.

With Git on `PATH`, install the latest version from the default branch:

```sh
tern plugin install github.com/stabey/tern-ssh-manager
tern plugin list
```

Already have the source? Run `tern plugin install .` in the directory containing `plugin.toml`.

For a specific release or an offline install, choose one ZIP from [Releases](https://github.com/stabey/tern-ssh-manager/releases). Compare its SHA-256 digest with `SHA256SUMS` before extracting it into a fresh directory.

| Package | When to use it |
| --- | --- |
| `tern-ssh-manager.zip` | All platforms; no bundled executable. |
| `tern-ssh-manager-windows-amd64.zip` | Windows x64 with the optional sharing helper included. |
| `tern-ssh-manager-windows-arm64.zip` | Windows ARM64 with the optional sharing helper included. |

Run `tern plugin install ./tern-ssh-manager` if you extracted to `./tern-ssh-manager` and it contains `plugin.toml`. Pass the directory, **not the ZIP**. Alternatively, choose the directory in **Preferences → Plugins → Install…**. Only install code you trust: [Tern plugins run with your account’s access](https://docs.stencil.so/tern/concepts/security.html).

## First connection

1. Look for `ssh-manager` with status `ready` in `tern plugin list`. In Tern press `Ctrl+Shift+P` and run **SSH Manager**.
2. Click **+** to save a profile, or run **Import SSH config** to preview hosts before importing. For a one-off session, run **SSH quick connect** and enter `user@host:2222`.
3. Open the connection. Verify the host fingerprint with the server administrator before trusting it. Focus the SSH terminal and press `Ctrl+Alt+U` to open its SFTP pane.

The UI follows Tern’s language setting (Simplified Chinese or English). With vertical tabs, `Ctrl+Shift+E` toggles the sidebar (on Tern 1.0.7+ mobile clients, the sidebar panel also appears automatically inside the phone drawer). With horizontal tabs, use **SSH: Open manager tab** for the standalone manager, or run **SSH: Toggle floating monitor** for the non-modal session and tunnel HUD. Block-scoped commands for the SSH Manager and SFTP panes can be customized in **Settings → Keyboard**.

## Compatibility and optional components

- **SFTP:** use Python 3.8+ and OpenSSH 8.4+ on the machine running the connection. Windows and Linux use Tcl/Tk for graphical dialogs; macOS uses native dialogs. For headless transfers, set `SSH_MANAGER_HEADLESS=1` on the Tern host and restart it to enter paths manually. The destination needs the SFTP subsystem, not Python.
- **Remote Tern hosts:** this package has both window and host entries. For local SSH, install it only on your desktop. To start SSH from an existing remote Tern host, also install it on that host and put the dependencies there. A host-only install exposes the **SSH** manager pane to attached clients, including iOS, without the desktop sidebar. File dialogs and local desktop actions are limited on mobile and web clients.
- **Connection sharing:** macOS and Linux use OpenSSH `ControlMaster`. Windows x64 and ARM64 can use `tsm-mux`, a separate SSH implementation for compatible sessions. Choose **Continue with OpenSSH** to skip it. To opt in later, run **SSH: Windows connection sharing…** on the relevant host. Use a bundled ZIP, provide the absolute path to `tsm-mux-windows-amd64.exe` or `tsm-mux-windows-arm64.exe`, or explicitly request a GitHub release download. The plugin checks the helper against a pinned SHA-256 digest. `ProxyCommand`, X11 forwarding and extra OpenSSH options use OpenSSH instead.

## Updates and removal

On desktop, **SSH Manager: Updates…** shows the installed and latest stable versions, release notes and the daily check switch. Official GitHub installs check GitHub once every 24 hours by default. Local ZIP copies start with checks off; linked checkouts and other Git origins are excluded. Click the dot beside **SSH** to review a release, skip it, or snooze for 24 hours. Checking never installs code. **Update Now** asks for confirmation, verifies the release ZIP and uses the Tern CLI to replace the local copy. Finish transfers and save drafts before reloading. Remote Tern Hosts must be updated separately.

Finish transfers and login scripts first. To update an installed copy, reinstall from the **new** extracted directory with `tern plugin install ./tern-ssh-manager --force`, or run `tern plugin install github.com/stabey/tern-ssh-manager --force` for the default branch. Tern replaces the package and reloads it; `tern plugin reload ssh-manager` alone does not download updates.

For a development link (`tern plugin link .`), update the checkout in place. Use `tern plugin unlink ssh-manager` before switching to an installed copy. To remove an installed copy, run `tern plugin remove ssh-manager`. Removal keeps the plugin data directory; it is **not** a credential wipe. See [Tern’s distribution guide](https://docs.stencil.so/tern/guides/distribution.html) and [CLI reference](https://docs.stencil.so/tern/reference/cli.html).

## Privacy and security

Profiles and generated SSH configuration live in the plugin data directory on the Tern host. A private key setting stores a path. Desktop passwords and secret login steps use `tern.secrets` (system credential store, with a private file fallback). On a remote Tern host, secrets are stored in permission-restricted files **on that host**, not in your desktop keychain. SSH password autofill can also leave readable password files for your account in `askpass/`. Protect the data directory and its backups; prefer keys on shared machines.

Only automate login prompts you trust. Never put secrets in ordinary script lines or extra options. Review exported configuration and diagnostics for addresses, usernames, paths and commands before sharing. See [Security and private reporting](SECURITY.md).

## FAQ

**Does this make the server a Tern remote host?** No. Tern’s built-in remote host feature runs `tern daemon` on the destination. An SSH profile opens a terminal or SFTP session instead.

**Why is a host missing after import?** Import selects concrete `Host` entries, not wildcard or `Match` blocks. Check the profile’s advanced settings if you rely on defaults from `~/.ssh/config`.

**Why does a connection fail even though the plugin is ready?** `ready` is not a network or authentication test. Select the profile and press `p` to inspect the effective SSH configuration and connection trace. If a host key has changed, verify the new fingerprint independently before replacing it.

## Further reading

Detailed guides in Simplified Chinese: [Installation](docs/installation.md) · [Configuration](docs/configuration.md) · [Troubleshooting](docs/troubleshooting.md) · [Development](docs/development.md)

[Changelog](CHANGELOG.md) · [License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
