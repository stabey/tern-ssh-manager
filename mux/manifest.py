"""Files approved for redistribution. Never infer these from the working tree."""
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

RUNTIME = '''
LICENSE THIRD_PARTY_NOTICES.md plugin.toml
icons/ssh-manager.svg icons/sftp-files.svg icons/ssh-tunnel.svg icons/ssh-workspace.svg icons/ssh-sidebar.svg
locales/en.json locales/zh.json
auth.luau book_ui.luau diag.luau dialogs.luau editor.luau fs_compat.luau host.luau host_rpc.luau
i18n.luau login.luau monitor_panel.luau mux_manager.luau mux_prompt.luau mux_release.luau notifications.luau
pane_actions.luau quick_connect.luau sftp.luau sftp_session.luau sftp_transfers.luau
sidebar.luau ssh.luau ssh_tools.luau store.luau text_edit.luau tunnel_widget.luau
tunnels.luau window-entry.luau window.luau window_connections.luau window_panes.luau
workspaces.luau updates.luau update_install.luau
ui/updates.css ui/updates_ui.luau
sftp-askpass.cs sftp.py sftp_askpass.py sftp_i18n.py sftp_windows.py
ssh-launch.cmd ssh_expect.py ssh_hostkey_guard.py
ui/book.css ui/book_ui.luau ui/editor.css ui/editor_ui.luau
ui/files.css ui/files_ui.luau ui/monitor.css ui/monitor_ui.luau ui/sidebar.css ui/sidebar_ui.luau
'''.split()

SOURCE = RUNTIME + '''
.gitattributes .gitignore .luaurc
.github/ISSUE_TEMPLATE/bug_report.md .github/ISSUE_TEMPLATE/feature_request.md
.github/pull_request_template.md .github/workflows/windows-mux.yml
README.md README.zh-CN.md SECURITY.md CHANGELOG.md
docs/installation.md docs/configuration.md docs/troubleshooting.md docs/development.md
docs/images/manager-en.png docs/images/manager-zh.png
docs/images/manager-en-dark.png docs/images/manager-zh-dark.png
mux/build.sh mux/manifest.py mux/export.py mux/package.py
mux/go.mod mux/go.sum mux/mux_test.go mux/daemon.go mux/client.go mux/main.go
mux/proto.go mux/knownhosts.go mux/forward.go mux/auth.go mux/ipc.go mux/spec.go
mux/agent_unix.go mux/agent_windows.go mux/console_unix.go mux/console_windows.go
mux/ipc_unix.go mux/ipc_windows.go mux/proc_unix.go mux/proc_windows.go
tests/01-sidebar-icons-commands.txt tests/02-sidebar-phone-drawer.txt
tests/03-overlay-monitor-panel.txt tests/04-overlay-modals-escape.txt
tests/05-blocks-scoped-commands.txt tests/06-v2-book-sidebar-editor.txt
tests/07-v2-sftp-layouts.txt tests/08-sftp-beside-split.txt
'''.split()


def approved_file(name):
    path = ROOT / name
    if not path.is_relative_to(ROOT) or path.resolve(strict=True) != path or not path.is_file():
        raise ValueError(f'Expected a regular file without symlinks: {name}')
    return path
