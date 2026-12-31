-- Host daemon entrypoint: PTY spawn hook, pane tracking, remote host-key
-- watcher, host widget, book block UI, and SFTP block registration.
local store = require("./store")
local ssh = require("./ssh")
local mux_manager = require("./mux_manager")
local ssh_tools = require("./ssh_tools")
local diag = require("./diag")
local tunnels = require("./tunnels")
local sftp_session = require("./sftp_session")
local i18n = require("./i18n")

ssh.lock_data()
diag.flush_host()
diag.log("host", "loaded", tern.runtime.os)

local launched: { [string]: any } = {}
local launched_modes: { [string]: string } = {}
local restorable_panes: { [string]: any } = {}
local pending_daemon_restore: { [string]: any } = {}
local host_busy: { [string]: boolean } = {}
local injected_panes: { [string]: boolean } = {}
local pane_peers: { [number]: any } = {}
local active_cx: any = nil

local windows = tern.runtime.os == "windows"
local data = tern.plugin.data:gsub("/", "\\")
local launcher = (tern.plugin.dir .. "/ssh-launch.cmd"):gsub("/", "\\")
-- cmd.exe receives localized messages as data, not as command text.
local launcher_messages = {
	SSH_MANAGER_MSG_OLD = "ui.launch.oldClient",
	SSH_MANAGER_MSG_HELPER = "ui.launch.noHelper",
	SSH_MANAGER_MSG_ACL = "ui.launch.permissions",
	SSH_MANAGER_MSG_CONNECTING = "ui.launch.forwardConnecting",
	SSH_MANAGER_MSG_ACTIVE = "ui.launch.forwardActive",
}
local askpass_dir = tern.plugin.data .. "/askpass"
local active_panes_path = tern.plugin.data .. "/active-panes.json"
local save_active_timer: any = nil
local sync_peers_timer: any = nil
local prune_restorable_timer: any = nil

local ready_seq = 0
local remote_pending = {}
local remote_timer = nil
local watch_remote_token: any
local hostkey_state: any = {
	sent = {},
	modal = nil,
	status_active = false,
	status_pane = nil,
	status_cx = nil,
	status_changed = nil,
}

local function peer_for(cx)
	if cx and cx.pane and pane_peers[cx.pane] then
		return pane_peers[cx.pane]
	end
	return nil
end

local function live_peer_cx(preferred_cx)
	local live_panes = {}
	for _, p in tern.pane.list() do live_panes[p.pane] = true end
	if preferred_cx and preferred_cx.pane and live_panes[preferred_cx.pane] then
		return preferred_cx, peer_for(preferred_cx)
	end
	if active_cx and active_cx.pane and live_panes[active_cx.pane] then
		return active_cx, peer_for(active_cx)
	end
	for pane_id, peer in pane_peers do
		if live_panes[pane_id] and peer.cx then
			return peer.cx, peer
		else
			pane_peers[pane_id] = nil
		end
	end
	return nil, nil
end

local function refresh_book_view()
	local live_panes = {}
	for _, p in tern.pane.list() do live_panes[p.pane] = true end
	local rendered = {}
	if active_cx and active_cx.pane and live_panes[active_cx.pane] then
		rendered[active_cx.pane] = true
		pcall(function() active_cx:render() end)
	end
	for pane_id, peer in pane_peers do
		if live_panes[pane_id] then
			if peer.cx and not rendered[pane_id] then
				rendered[pane_id] = true
				pcall(function() peer.cx:render() end)
			end
		else
			pane_peers[pane_id] = nil
		end
	end
end

-- Host widgets refresh together. Transfer ticks must not rescan SSH profiles.
local active_widget_dirty = true
local active_widget_view
local function refresh_chrome_and_book()
	active_widget_dirty = true
	refresh_book_view()
	if tern.chrome and tern.chrome.refresh then
		pcall(tern.chrome.refresh)
	end
end

-- Restoring a window queues many spawn filters on the same VM. Keep pane
-- enumeration and book rendering out of the gap between individual spawns.
local spawn_refresh_pending = false
local function schedule_spawn_refresh()
	if spawn_refresh_pending then return end
	spawn_refresh_pending = true
	tern.timer(100, function()
		spawn_refresh_pending = false
		refresh_chrome_and_book()
	end)
end

local function open_in_window(cx, url, window_key)
	if not cx then return end
	local wk = window_key
	if (type(wk) ~= "string" or wk == "") and cx.pane and pane_peers[cx.pane] then
		wk = pane_peers[cx.pane].windowKey
	end
	local ok, err
	if type(wk) == "string" and wk ~= "" then
		ok, err = pcall(function() cx:open(url, { window = wk }) end)
	else
		ok, err = pcall(function() cx:open(url) end)
	end
	if not ok then
		diag.log("host", "open_in_window failed:", tostring(err))
	end
end

local function utf8_clip(text: string, max_bytes: number): string
	if #text <= max_bytes then
		return text
	end
	local cut = max_bytes
	while cut > 0 and math.floor(string.byte(text, cut) / 64) == 2 do
		cut -= 1
	end
	if cut > 0 and string.byte(text, cut) >= 128 then
		local first = string.byte(text, cut)
		local expected = if first >= 240 then 4 elseif first >= 224 then 3 elseif first >= 192 then 2 else 1
		if cut + expected - 1 > max_bytes then
			cut -= 1
		end
	end
	return text:sub(1, cut)
end

local function save_active_panes_now()
	if save_active_timer then
		pcall(function() save_active_timer:cancel() end)
		save_active_timer = nil
	end
	local entries: { [string]: any } = {}
	for key, rec in restorable_panes do
		if type(key) == "string" and key ~= "" and key ~= "?" and type(rec) == "table" and type(rec.id) == "string" and rec.id ~= "" then
			entries[key] = {
				id = rec.id,
				mode = if rec.mode == "forward" then "forward" else "shell",
				injected = if rec.injected then true else nil,
				remote = if rec.remote then true else nil,
				window = if type(rec.window) == "string" and rec.window ~= "" then rec.window else nil,
			}
		end
	end
	pcall(function()
		if not tern.fs.exists(tern.plugin.data) then
			tern.fs.mkdir(tern.plugin.data)
		end
		tern.fs.write(active_panes_path, tern.json.encode({ panes = entries }))
	end)
end

local function schedule_save_active_panes()
	if save_active_timer then return end
	save_active_timer = tern.timer(50, function()
		save_active_timer = nil
		save_active_panes_now()
	end)
end

local function build_active_panes(book_opt: any)
	local out = {}
	local ok, panes = pcall(tern.pane.list)
	if not ok or type(panes) ~= "table" then return out end
	local book = book_opt
	local loaded_book = book ~= nil
	for _, p in panes do
		local key = tostring(p.pane)
		local pid = launched[key]
		if type(pid) == "string" and pid ~= "" then
			if not loaded_book then
				loaded_book = true
				local ok_b, b = pcall(store.load)
				if ok_b and type(b) == "table" then book = b end
			end
			local prof, _, is_eph = store.resolve(pid, book)
			local item: { [string]: any } = {
				pane = key,
				id = pid,
				mode = if launched_modes[key] == "forward" then "forward" else "shell",
				title = if type(p.title) == "string" then utf8_clip(p.title, 160) else "",
				program = if type(p.program) == "string" then utf8_clip(p.program, 80) else "",
				cwd = if type(p.cwd) == "string" then utf8_clip(p.cwd, 160) else "",
			}
			if prof then
				item.name = prof.name or ""
				item.host = prof.host or ""
				item.user = prof.user or ""
				item.port = prof.port or 22
				item.target = store.target(prof)
				item.defaultPath = prof.defaultPath or ""
				if is_eph then item.ephemeral = true end
			end
			table.insert(out, item)
			if #out >= 64 then break end
		end
	end
	return out
end

local function sync_active_to_peers_now()
	sync_peers_timer = nil
	local live_panes = {}
	local ok, panes = pcall(tern.pane.list)
	if not ok or type(panes) ~= "table" then return end
	for _, p in panes do live_panes[p.pane] = true end
	local remote_peers = {}
	for pane_id, peer in pane_peers do
		if not live_panes[pane_id] then
			pane_peers[pane_id] = nil
		elseif peer.ready and not peer.isLocal and peer.cx then
			table.insert(remote_peers, { pane = pane_id, peer = peer })
		end
	end
	if #remote_peers == 0 then return end
	local active = build_active_panes(nil)
	for _, entry in remote_peers do
		local payload = ssh.encode_url_payload({
			active = tern.json.array(active),
			bookPane = tostring(entry.pane),
		})
		open_in_window(entry.peer.cx, ssh.url("sync", payload, "tab"), entry.peer.windowKey)
	end
end

local function schedule_sync_peers(delay_ms: number?)
	if sync_peers_timer then
		pcall(function() sync_peers_timer:cancel() end)
		sync_peers_timer = nil
	end
	sync_peers_timer = tern.timer(delay_ms or 150, sync_active_to_peers_now)
end

local WINDOWS_SHELLS = { cmd = true, pwsh = true, powershell = true }
local POSIX_SHELLS = { sh = true, bash = true, zsh = true, dash = true, ksh = true }
local UNIX_WRAP_SHELLS = { fish = true, csh = true, tcsh = true }

local function shell_base(prog)
	if type(prog) ~= "string" or prog == "" then return nil end
	local base = (prog:match("([^/\\]+)$") or prog):lower():gsub("^%-", ""):gsub("%.exe$", "")
	if windows then
		return if WINDOWS_SHELLS[base] then base else nil
	end
	return if POSIX_SHELLS[base] or UNIX_WRAP_SHELLS[base] then base else nil
end

local function local_home_dir(): string
	if windows then
		local home = tern.getenv("USERPROFILE") or tern.getenv("HOME")
		if type(home) == "string" and home ~= "" then
			return home
		end
		return "C:\\"
	end
	local home = tern.getenv("HOME")
	if type(home) == "string" and home ~= "" then
		return home
	end
	return "/"
end

local function ps_quote(text: string): string
	return "'" .. tostring(text):gsub("'", "''") .. "'"
end

local function drop_unused_ephemeral(id)
	if type(id) ~= "string" or not store.peek_ephemeral(id) then return end
	for _, other in launched do
		if other == id then return end
	end
	for _, rec in restorable_panes do
		if type(rec) == "table" and rec.id == id then return end
	end
	if tunnels.get(id) then return end
	store.drop_ephemeral(id)
end

local function record_pane_launch(pane_id: any, profile_id: string, mode: string?, is_injected: boolean?, is_remote: boolean?, window_key: string?)
	local key = tostring(pane_id)
	if key == "" or key == "?" or key == "nil" then return end
	local norm_mode = if mode == "forward" then "forward" else "shell"
	launched[key] = profile_id
	launched_modes[key] = norm_mode
	if is_injected then
		injected_panes[key] = true
	else
		injected_panes[key] = nil
	end
	pending_daemon_restore[key] = nil
	local prev = restorable_panes[key]
	local resolved_remote = if is_remote ~= nil then is_remote == true else (type(prev) == "table" and prev.remote == true)
	local resolved_window = if type(window_key) == "string" and window_key ~= ""
		then window_key
		elseif type(prev) == "table" and type(prev.window) == "string" then prev.window
		else ""
	restorable_panes[key] = {
		id = profile_id,
		mode = norm_mode,
		injected = if is_injected then true else nil,
		remote = if resolved_remote then true else nil,
		window = if resolved_window ~= "" then resolved_window else nil,
	}
	schedule_save_active_panes()
	schedule_sync_peers(250)
end

local function mark_launched(pane_id: any, profile_id: string, mode: string?, is_injected: boolean?, is_remote: boolean?, window_key: string?)
	record_pane_launch(pane_id, profile_id, mode, is_injected, is_remote, window_key)
end

local function prune_closed_restorable_panes()
	local ok, panes = pcall(tern.pane.list)
	if not ok or type(panes) ~= "table" or #panes == 0 then
		return
	end
	local live = {}
	for _, p in panes do
		live[tostring(p.pane)] = true
	end
	local removed_ids = {}
	local pruned = false
	for key, rec in restorable_panes do
		if not live[key] then
			restorable_panes[key] = nil
			pending_daemon_restore[key] = nil
			if type(rec) == "table" and type(rec.id) == "string" and rec.id ~= "" then
				table.insert(removed_ids, rec.id)
			end
			pruned = true
		end
	end
	if pruned then
		for _, rid in removed_ids do
			drop_unused_ephemeral(rid)
		end
		schedule_save_active_panes()
	end
end

local function schedule_prune_restorable(delay_ms: number?)
	if prune_restorable_timer then
		pcall(function() prune_restorable_timer:cancel() end)
		prune_restorable_timer = nil
	end
	prune_restorable_timer = tern.timer(delay_ms or 1000, function()
		prune_restorable_timer = nil
		prune_closed_restorable_panes()
	end)
end

local function load_persisted_panes_sync()
	local ok_read, raw = pcall(tern.fs.read, active_panes_path, 131072)
	if not ok_read or type(raw) ~= "string" or raw == "" then return end
	local ok_dec, parsed = pcall(tern.json.decode, raw)
	if not ok_dec or type(parsed) ~= "table" or type(parsed.panes) ~= "table" then return end
	local ok_list, panes = pcall(tern.pane.list)
	local by_key: { [string]: any } = {}
	if ok_list and type(panes) == "table" then
		for _, p in panes do
			by_key[tostring(p.pane)] = p
		end
	end
	local alive_count = 0
	local pending_count = 0
	for key, entry in parsed.panes do
		if type(key) == "string" and key ~= "" and key ~= "?" and type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" then
			local rec = {
				id = entry.id,
				mode = if entry.mode == "forward" then "forward" else "shell",
				injected = if entry.injected == true then true else nil,
				remote = if entry.remote == true then true else nil,
				window = if type(entry.window) == "string" and entry.window ~= "" then entry.window else nil,
			}
			restorable_panes[key] = rec
			local p = by_key[key]
			if p and p.exited == nil then
				local base = (tostring(p.program or ""):match("([^/\\]+)$") or ""):lower():gsub("^%-", ""):gsub("%.exe$", "")
				if base == "tsm-mux" or base == "ssh"
					or (windows and base == "cmd" and rec.injected ~= true)
					or (not windows and (base == "python3" or base == "python" or base:match("^python3%.")) and rec.injected ~= true) then
					launched[key] = rec.id
					launched_modes[key] = rec.mode
					if rec.injected then injected_panes[key] = true end
					alive_count += 1
				elseif rec.injected ~= true then
					pending_daemon_restore[key] = rec
					pending_count += 1
				end
			elseif not p and rec.injected ~= true then
				pending_daemon_restore[key] = rec
				pending_count += 1
			end
		end
	end
	if windows and pending_count > 0 then
		-- Tern may restore only the EXE name. Populate the verified path
		-- before the first spawn filter's 50 ms deadline, never from spec.program.
		mux_manager.path()
	end
	if alive_count > 0 or pending_count > 0 then
		diag.log("host", "loaded persisted panes: alive", alive_count, "pending restore", pending_count)
	end
	if alive_count > 0 then
		tern.timer(0, function()
			refresh_chrome_and_book()
			schedule_sync_peers(100)
		end)
	end
end

load_persisted_panes_sync()

local function resolve_askpass_for_profile(profile_id: string, explicit: string?): string
	if windows then
		local expected = data .. "\\askpass\\ask-" .. profile_id .. ".rules"
		if explicit ~= nil then
			return if explicit ~= "" then expected else ""
		end
		return if tern.fs.exists(askpass_dir .. "/ask-" .. profile_id .. ".rules") then expected else ""
	end
	if explicit ~= nil then
		return explicit
	end
	local path = askpass_dir .. "/ask-" .. profile_id .. ".sh"
	return if tern.fs.exists(path) then path else ""
end

local function configure_spawn_for_profile(spec: SpawnSpec, pane: string, profile_id: string, mode: string, opts: { [string]: any }?): ((SpawnSpec | SpawnResult)?, boolean?, string?, boolean?, string?)
	local profile, book = store.resolve(profile_id)
	if not profile then
		return nil
	end
	local norm_mode = if mode == "forward" then "forward" else "shell"
	if not opts or opts.skip_prepare ~= true then
		local cfg_path, _argv, prep_err = ssh.prepare(profile, book, norm_mode)
		if prep_err or not cfg_path then
			return nil
		end
	end
	local alias = "h" .. profile.id
	local resolved_askpass = resolve_askpass_for_profile(profile.id, if opts then opts.askpass else nil)
	spec.cwd = local_home_dir()

	local prev = restorable_panes[pane]
	local window_key = if opts and type(opts.window) == "string" then opts.window
		elseif spec.env and type(spec.env.TSM_MUX_WINDOW) == "string" then spec.env.TSM_MUX_WINDOW
		elseif spec.env and type(spec.env.SSH_MANAGER_WINDOW) == "string" then spec.env.SSH_MANAGER_WINDOW
		elseif spec.env and type(spec.env.TERN_WINDOW_KEY) == "string" then spec.env.TERN_WINDOW_KEY
		elseif type(prev) == "table" and type(prev.window) == "string" then prev.window
		else ""
	if window_key:find('[%z\r\n"]') then window_key = "" end

	local is_remote = if opts and opts.remote ~= nil then opts.remote == true
		else ((spec.env and (spec.env.TSM_MUX_REMOTE_READY == "1" or spec.env.SSH_MANAGER_REMOTE_READY == "1"))
			or (type(prev) == "table" and prev.remote == true) or false)

	local ready = if opts and type(opts.ready) == "string" then opts.ready else ""
	local executable = (spec.env and spec.env.TERN_EXE) or tern.getenv("TERN_EXE")
	if type(executable) ~= "string" or executable == "" or executable:find('[%z\r\n"]') then
		executable = nil
	end

	if windows then
		local mux_exe, mux_spec_win
		if not opts or opts.mux ~= false then
			mux_exe, mux_spec_win = ssh.win_mux_launch(profile, book, norm_mode)
		end
		spec.env = spec.env or {}
		if mux_exe and mux_spec_win then
			spec.program = mux_exe
			spec.args = { "connect", "--spec", mux_spec_win }
			spec.env.TSM_MUX_SPEC = mux_spec_win
			spec.env.TSM_MUX_ASKPASS = resolved_askpass
			spec.env.TSM_MUX_ASKPASS_DIR = data .. "\\askpass"
			spec.env.TSM_MUX_READY = ready
			spec.env.TSM_MUX_WINDOW = window_key
			spec.env.TSM_MUX_REMOTE_READY = if is_remote then "1" else nil
			spec.env.SSH_MANAGER_ALIAS = alias
			spec.env.TERM = "xterm-256color"
			if executable then spec.env.TERN_EXE = executable end
			return spec, is_remote, window_key, resolved_askpass ~= "", "mux"
		end

		local config_win = data .. "\\configs\\" .. alias .. "-" .. norm_mode .. ".conf"
		spec.program = (tern.getenv("SystemRoot") or "C:\\Windows") .. "\\System32\\cmd.exe"
		spec.args = { "/d", "/c", launcher, alias, norm_mode }
		spec.env.TSM_MUX_SPEC = nil
		spec.env.TSM_MUX_ASKPASS = nil
		spec.env.TSM_MUX_ASKPASS_DIR = nil
		spec.env.TSM_MUX_READY = nil
		spec.env.TSM_MUX_WINDOW = nil
		spec.env.TSM_MUX_REMOTE_READY = nil
		for name, key in launcher_messages do spec.env[name] = i18n.t(key) end
		spec.env.SSH_MANAGER_CONFIG = config_win
		spec.env.SSH_MANAGER_ALIAS = alias
		spec.env.SSH_MANAGER_FORWARD = if norm_mode == "forward" then "-N" else ""
		spec.env.SSH_MANAGER_ASKPASS = resolved_askpass
		spec.env.SSH_MANAGER_ASKPASS_DIR = data .. "\\askpass"
		spec.env.SSH_MANAGER_READY = ready
		spec.env.SSH_MANAGER_WINDOW = window_key
		spec.env.SSH_MANAGER_REMOTE_READY = if is_remote then "1" else nil
		if executable then spec.env.TERN_EXE = executable end
		return spec, is_remote, window_key, resolved_askpass ~= "", "fixed"
	end

	local unix_cmd = ssh.restore_unix_command(profile, book, norm_mode, resolved_askpass, false, {
		remote = is_remote,
		window = window_key,
	})
	if not unix_cmd then
		return nil
	end
	spec.program = "/bin/sh"
	spec.args = { "-c", unix_cmd }
	spec.env = spec.env or {}
	if executable then spec.env.TERN_EXE = executable end
	if is_remote then
		spec.env.SSH_MANAGER_REMOTE_READY = "1"
	elseif window_key ~= "" then
		spec.env.SSH_MANAGER_WINDOW = window_key
	end
	return spec, is_remote, window_key, resolved_askpass ~= "", "unix"
end

local function is_mux_respawn(spec: SpawnSpec, pane: string): boolean
	if not windows or type(spec.program) ~= "string" then return false end
	local program = spec.program:gsub("/", "\\"):lower()
	if program:match("[^\\]+$") ~= "tsm-mux.exe" then return false end
	-- A persisted launch can reference a previous version or a removed EXE.
	-- Its environment identifies the pane, never the executable to run.
	-- A versioned helper path can change across updates. The saved pane
	-- identifies the profile even when both args and alias were discarded.
	if pending_daemon_restore[pane] then return true end
	if spec.env and spec.env.SSH_MANAGER_ALIAS then return true end
	if type(spec.args) == "table" and spec.args[1] == "connect" and spec.args[2] == "--spec"
		and type(spec.args[3]) == "string" then
		local dir = spec.args[3]:gsub("/", "\\"):lower():match("^(.*)\\mux%-h%w+%.json$")
		if dir == data:lower() .. "\\configs" then return true end
	end
	local exe = mux_manager.path()
	return exe ~= nil and program == exe:lower()
end

-- The window sends inert base64 through the shell command field. Decode it
-- here and launch the selected transport directly, without PowerShell.
tern.on("spawn", function(spec: SpawnSpec): (SpawnSpec | SpawnResult)?
	local pane = spec.env and spec.env.TERN_PANE or "?"
	if is_mux_respawn(spec, pane) then
		local respawn_alias = spec.env and spec.env.SSH_MANAGER_ALIAS
		local respawn_id = if type(respawn_alias) == "string" and respawn_alias:match("^h%w+$") then respawn_alias:sub(2) else nil
		if not respawn_id and type(spec.args) == "table" then
			for _, a in spec.args do
				if type(a) == "string" then
					local mid = a:match("mux%-h(%w+)%.json$")
					if mid then respawn_id = mid; break end
				end
			end
		end
		if not respawn_id then
			local prev = restorable_panes[pane]
			if type(prev) == "table" and type(prev.id) == "string" then
				respawn_id = prev.id
			elseif type(launched[pane]) == "string" then
				respawn_id = launched[pane]
			end
		end
		if respawn_id then
			local updated, is_remote, win_key, _, kind = configure_spawn_for_profile(spec, pane, respawn_id, "shell", nil)
			if updated then
				diag.log("spawn", "RESPAWN pane", pane, kind .. " launcher", "id=" .. respawn_id)
				record_pane_launch(pane, respawn_id, "shell", false, is_remote, win_key)
				if is_remote then
					tern.timer(0, function()
						local target_cx = live_peer_cx(nil)
						if target_cx and watch_remote_token then
							watch_remote_token(target_cx, nil, true, win_key)
						end
					end)
				end
				schedule_spawn_refresh()
				return updated
			end
		end
		error(i18n.t("ui.extra.restartMux"))
	end

	local args = spec.args
	local last = if type(args) == "table" and #args > 0 then args[#args] else nil

	if windows and type(last) == "string" then
		local payload = last:match("^cmd%.exe /d /c ssh%-manager%-launch ([%w+/=]+)$")
		if payload then
			local ok, request = pcall(function() return tern.json.decode(tern.base64.decode(payload)) end)
			if not ok or type(request) ~= "table" then error(i18n.t("ui.extra.invalidRequest")) end
			local alias = request.alias
			if type(alias) ~= "string" or not alias:match("^h%w+$")
				or type(request.forward) ~= "boolean" then error(i18n.t("ui.extra.invalidTarget")) end
			local mode = if request.forward then "forward" else "shell"
			local config = data .. "\\configs\\" .. alias .. "-" .. mode .. ".conf"
			if type(request.config) ~= "string" or request.config:gsub("/", "\\"):lower() ~= config:lower() then
				error(i18n.t("ui.extra.invalidConfig"))
			end
			local askpass = request.askpass
			local expected = data .. "\\askpass\\ask-" .. alias:sub(2) .. ".rules"
			if type(askpass) ~= "string" or (askpass ~= "" and askpass:gsub("/", "\\"):lower() ~= expected:lower()) then
				error(i18n.t("ui.extra.invalidCredentials"))
			end
			local ready = request.ready
			if type(ready) ~= "string" or (ready ~= "" and not ready:match("^SSH_MANAGER_READY_[%w_]+$")) then
				error(i18n.t("ui.extra.invalidToken"))
			end
			local window_key = request.window
			if type(window_key) ~= "string" or window_key:find('[%z\r\n"]') then
				error(i18n.t("ui.extra.invalidWindow"))
			end
			local pid = alias:sub(2)
			local updated, is_remote, win_key, _, kind = configure_spawn_for_profile(spec, pane, pid, mode, {
				askpass = askpass,
				ready = ready,
				window = window_key,
				remote = request.remote == true,
				mux = request.mux == true,
				skip_prepare = true,
			})
			if updated then
				diag.log("spawn", if launched[pane] then "RESPAWN pane" else "pane", pane,
					if kind == "mux" then "mux launcher" else "fixed launcher", "alias=" .. alias, "mode=" .. mode)
				record_pane_launch(pane, pid, mode, false, is_remote, win_key)
				schedule_spawn_refresh()
				return updated
			end
			return nil
		end

		local arg3 = if type(args) == "table" and type(args[3]) == "string" then args[3] else ""
		local is_fixed_respawn = (arg3 ~= "" and arg3:gsub("/", "\\"):lower() == launcher:lower())
			or last:gsub("/", "\\"):lower() == launcher:lower()
		if is_fixed_respawn then
			local respawn_id: string? = nil
			local respawn_mode: string? = nil
			if type(args) == "table" and type(args[4]) == "string" then
				local aid = args[4]:match("^h(%w+)$")
				if aid then respawn_id = aid end
			end
			if type(args) == "table" and (args[5] == "forward" or args[5] == "shell") then
				respawn_mode = args[5]
			end
			if not respawn_id then
				local ra = spec.env and spec.env.SSH_MANAGER_ALIAS
				if type(ra) == "string" then
					local aid = ra:match("^h(%w+)$")
					if aid then respawn_id = aid end
				end
			end
			if not respawn_mode then
				if spec.env and spec.env.SSH_MANAGER_FORWARD == "-N" then
					respawn_mode = "forward"
				elseif type(restorable_panes[pane]) == "table" then
					respawn_mode = restorable_panes[pane].mode
				else
					respawn_mode = launched_modes[pane] or "shell"
				end
			end
			if not respawn_id then
				local prev = restorable_panes[pane]
				if type(prev) == "table" and type(prev.id) == "string" then
					respawn_id = prev.id
				elseif type(launched[pane]) == "string" then
					respawn_id = launched[pane]
				end
			end
			if respawn_id then
				local updated, is_remote, win_key, has_askpass, kind = configure_spawn_for_profile(spec, pane, respawn_id, respawn_mode or "shell", nil)
				if updated then
					diag.log("spawn", "RESPAWN pane", pane, kind .. " launcher", "id=" .. respawn_id)
					record_pane_launch(pane, respawn_id, respawn_mode or "shell", false, is_remote, win_key)
					if is_remote and (kind == "mux" or has_askpass) then
						tern.timer(0, function()
							local target_cx = live_peer_cx(nil)
							if target_cx and watch_remote_token then
								watch_remote_token(target_cx, nil, true, win_key)
							end
						end)
					end
					schedule_spawn_refresh()
					return updated
				end
			end
			spec.cwd = local_home_dir()
			diag.log("spawn", "RESPAWN pane", pane, "fixed launcher (fallback)")
			return spec
		end
	end

	if not windows and type(last) == "string" and last:find(tern.plugin.data, 1, true) then
		local alias, conf_mode = last:match("/configs/(h%w+)%-([%a]+)%.conf")
		diag.log("spawn", if launched[pane] then "RESPAWN pane" else "pane",
			pane, "program=" .. tostring(spec.program), "alias=" .. tostring(alias or "?"))
		if alias then
			record_pane_launch(pane, alias:sub(2), if conf_mode == "forward" then "forward" else "shell", false)
		else
			launched[pane] = true
			launched_modes[pane] = if conf_mode == "forward" then "forward" else "shell"
		end
		schedule_spawn_refresh()
		local modified = false
		local base = shell_base(spec.program)
		local has_cmd_flag = type(args) == "table" and #args >= 2 and type(args[#args - 1]) == "string"
			and (args[#args - 1]:match("^%-[%a]*c$") ~= nil or args[#args - 1]:lower() == "-command")
		if not POSIX_SHELLS[base] and (UNIX_WRAP_SHELLS[base] or has_cmd_flag) then
			-- Generated Unix launch lines use POSIX sh syntax; non-POSIX login shells
			-- (fish, csh/tcsh, nu, etc.) reject it with exit code 127.
			spec.program = "/bin/sh"
			spec.args = { "-c", last }
			modified = true
		end
		if type(spec.cwd) ~= "string" or spec.cwd == "" or not tern.fs.exists(spec.cwd) then
			spec.cwd = local_home_dir()
			modified = true
		end
		if modified then
			return spec
		end
		return nil
	end

	if pane ~= "?" and shell_base(spec.program) ~= nil then
		local rec = pending_daemon_restore[pane]
			or (if type(restorable_panes[pane]) == "table" and not restorable_panes[pane].injected and launched[pane] == nil
				then restorable_panes[pane]
				else nil)
		if type(rec) == "table" and type(rec.id) == "string" and rec.id ~= "" then
			pending_daemon_restore[pane] = nil
			local rec_mode = if rec.mode == "forward" then "forward" else "shell"
			local updated, is_remote, win_key, has_askpass, kind = configure_spawn_for_profile(spec, pane, rec.id, rec_mode, {
				remote = rec.remote,
				window = rec.window,
			})
			if updated then
				diag.log("spawn", "RESTORE pane", pane, "id=" .. rec.id, "kind=" .. tostring(kind))
				record_pane_launch(pane, rec.id, rec_mode, false, is_remote, win_key)
				if is_remote and (has_askpass or kind == "mux" or (kind == "unix" and rec_mode == "shell")) then
					tern.timer(0, function()
						local target_cx = live_peer_cx(nil)
						if target_cx and watch_remote_token then
							watch_remote_token(target_cx, nil, true, win_key)
						end
					end)
				end
				schedule_spawn_refresh()
				return updated
			end
			restorable_panes[pane] = nil
			schedule_save_active_panes()
		end
	end

	return nil
end)

tern.on("command_started", function(ev: CommandStartedEvent)
	if type(ev) == "table" and ev.pane then
		host_busy[tostring(ev.pane)] = true
	end
end)

tern.on("command_finished", function(ev: CommandFinishedEvent)
	if type(ev) ~= "table" or not ev.pane then return end
	local key = tostring(ev.pane)
	host_busy[key] = nil
	if injected_panes[key] then
		injected_panes[key] = nil
		local id = launched[key]
		launched[key] = nil
		launched_modes[key] = nil
		if type(restorable_panes[key]) == "table" and restorable_panes[key].injected == true then
			restorable_panes[key] = nil
			schedule_save_active_panes()
		end
		drop_unused_ephemeral(id)
		refresh_chrome_and_book()
		schedule_sync_peers(50)
	end
end)

tern.on("pane_exited", function(ev: PaneExitedEvent)
	if type(ev) ~= "table" or not ev.pane then return end
	ssh_tools.cancel(ev.pane)
	local key = tostring(ev.pane)
	host_busy[key] = nil
	injected_panes[key] = nil
	pane_peers[ev.pane] = nil
	local id = launched[key]
	if id then
		launched[key] = nil
		launched_modes[key] = nil
		diag.log("exit", "pane", ev.pane, "status", ev.status)
		refresh_chrome_and_book()
		schedule_sync_peers(50)
	end
	if restorable_panes[key] ~= nil then
		schedule_prune_restorable(1000)
	end
end)

local function show_hostkey_status(cx, changed)
	local msg = if changed then i18n.t("ui.extra.keyChanged") else i18n.t("ui.extra.verifyKey")
	pcall(function() cx:status("blocked", { kind = "auth", msg = msg }) end)
end

tern.on("locale", function()
	if hostkey_state.status_active and hostkey_state.status_cx then
		show_hostkey_status(hostkey_state.status_cx, hostkey_state.status_changed)
	end
end)

local function unrouted_rpc(entry)
	return entry.rpc == true and (type(entry.windowKey) ~= "string" or entry.windowKey == "")
end

local function sweep_remote_auth()
	remote_timer = nil
	local now = tern.now()
	local any_active = false
	local any_hostkey = false
	for token, entry in remote_pending do
		if now >= entry.deadline then
			remote_pending[token] = nil
		else
			any_active = true
			-- An RPC launch without a window key is left to its window's poll_remote_auth;
			-- delivering it through another peer could reach the wrong window.
			if entry.hostkey and not unrouted_rpc(entry) then any_hostkey = true end
		end
	end
	local ok, names = pcall(tern.fs.list, askpass_dir)
	local present = {}
	if ok and type(names) == "table" then
		for _, name in names do present[name] = true end
	end
	for nonce in hostkey_state.sent do
		if not present["hostkey-" .. nonce .. ".req"] or present["hostkey-" .. nonce .. ".ans"] then
			hostkey_state.sent[nonce] = nil
		end
	end
	if hostkey_state.modal and (not present["hostkey-" .. hostkey_state.modal.nonce .. ".req"] or present["hostkey-" .. hostkey_state.modal.nonce .. ".ans"]) then
		local modal_cx = hostkey_state.status_cx or hostkey_state.modal.cx
		hostkey_state.modal = nil
		hostkey_state.status_active = false
		hostkey_state.status_pane = nil
		hostkey_state.status_cx = nil
		hostkey_state.status_changed = nil
		local target_cx = live_peer_cx(modal_cx)
		if target_cx and target_cx.status then
			pcall(function() target_cx:status(nil) end)
		end
		if modal_cx and modal_cx ~= target_cx and modal_cx.status then
			pcall(function() modal_cx:status(nil) end)
		end
		if target_cx then pcall(function() target_cx:render() end) end
	end
	if not any_active then return end
	remote_timer = tern.timer(200, sweep_remote_auth)
	if not ok or type(names) ~= "table" then return end
	for token, entry in remote_pending do
		if not entry.notified and not unrouted_rpc(entry) and present["ready-" .. token] then
			local target_cx, peer = live_peer_cx(entry.cx)
			if peer and peer.ready and target_cx then
				entry.notified = true
				pcall(tern.fs.remove, askpass_dir .. "/ready-" .. token)
				open_in_window(target_cx, ssh.url("ready", token, "tab"), entry.windowKey or peer.windowKey)
				remote_pending[token] = nil
			end
		end
	end
	if any_hostkey then
		local pending_cx, pending_wk = nil, nil
		for _, entry in remote_pending do
			if entry.hostkey and not unrouted_rpc(entry) then
				if not pending_cx and entry.cx then pending_cx = entry.cx end
				if not pending_wk and type(entry.windowKey) == "string" and entry.windowKey ~= "" then
					pending_wk = entry.windowKey
				end
			end
		end
		local target_cx, peer = live_peer_cx(pending_cx)
		if target_cx then
			for _, name in names do
				local nonce = name:match("^hostkey%-(%x+)%.req$")
				if nonce and not present["hostkey-" .. nonce .. ".ans"] and not hostkey_state.sent[nonce] then
					local rok, text = pcall(tern.fs.read, askpass_dir .. "/" .. name, 8192)
					if rok and type(text) == "string" and text ~= "" then
						hostkey_state.sent[nonce] = true
						if peer and peer.ready then
							open_in_window(target_cx, ssh.url("hostkey", ssh.encode_url_payload({ nonce = nonce, text = text }), "tab"), pending_wk or peer.windowKey)
						else
							local nl = text:find("\n", 1, true)
							local body = if nl and text:sub(1, nl - 1) == nonce then text:sub(nl + 1) else text
							if body:sub(1, 17) == "CHANGED_HOST_KEY\n" then
								local fields: { [string]: string } = {}
								local display_lines = {}
								local in_msg = false
								for line in (body:sub(18) .. "\n"):gmatch("([^\n]*)\n") do
									if not in_msg then
										local k, v = line:match("^([a-z_]+)=(.*)$")
										if k then
											fields[k] = v
										else
											in_msg = true
											if line ~= "" then table.insert(display_lines, line) end
										end
									elseif line ~= "" then
										table.insert(display_lines, line)
									end
								end
								hostkey_state.modal = {
									nonce = nonce,
									text = if #display_lines > 0 then table.concat(display_lines, "\n") else body,
									cx = target_cx,
									changed = true,
									host = fields.host or "",
									knownHosts = fields.known_hosts or "",
									offendingLines = fields.offending_lines or "",
									oldType = fields.old_type or "",
									oldFp = fields.old_fingerprint or "",
									newType = fields.new_type or "",
									newFp = fields.new_fingerprint or "",
								}
								if target_cx.status then
									show_hostkey_status(target_cx, true)
									hostkey_state.status_active = true
									hostkey_state.status_pane = target_cx.pane
									hostkey_state.status_cx = target_cx
									hostkey_state.status_changed = true
								end
							else
								hostkey_state.modal = { nonce = nonce, text = body, cx = target_cx }
								if target_cx.status then
									show_hostkey_status(target_cx, false)
									hostkey_state.status_active = true
									hostkey_state.status_pane = target_cx.pane
									hostkey_state.status_cx = target_cx
									hostkey_state.status_changed = false
								end
							end
							pcall(function() target_cx:render() end)
						end
						break
					end
				end
			end
		end
	end
end

watch_remote_token = function(cx, token, has_askpass, window_key)
	if not token and not has_askpass then return end
	ready_seq += 1
	local key = token or ("ask_" .. tostring(ready_seq) .. "_" .. tostring(tern.now()))
	local peer = peer_for(cx)
	local wk = if type(window_key) == "string" and window_key ~= "" then window_key elseif peer then peer.windowKey else nil
	remote_pending[key] = {
		cx = cx,
		windowKey = wk,
		hostkey = has_askpass == true,
		notified = token == nil or token == "",
		deadline = tern.now() + (if token then 300000 else 120000),
	}
	if not remote_timer then
		remote_timer = tern.timer(100, sweep_remote_auth)
	end
end

local function next_ready_token(): string
	ready_seq += 1
	return "SSH_MANAGER_READY_" .. tostring({}):gsub("[^%w]", "") .. "_" .. tostring(ready_seq)
end

local function find_idle_shell_pane(exclude_pane)
	for _, p in tern.pane.list() do
		local key = tostring(p.pane)
		local base_shell = shell_base(p.program)
		if p.pane ~= exclude_pane and not host_busy[key] and not launched[key] and base_shell then
			return p.pane, base_shell
		end
	end
	return nil, nil
end

local function wrap_for_shell(command, base_shell)
	if windows or POSIX_SHELLS[base_shell] then
		return command
	end
	if base_shell == "fish" then
		return "sh -c '" .. command:gsub("\\", "\\\\"):gsub("'", "\\'") .. "'"
	end
	if base_shell == "csh" or base_shell == "tcsh" then
		return "sh -c '" .. command:gsub("'", "'\\''"):gsub("!", "\\!") .. "'"
	end
	return command
end

local function light_profile_labels(): { [string]: string }
	local labels: { [string]: string } = {}
	local function ingest(items: any)
		if type(items) ~= "table" then return end
		for _, p in items do
			if type(p) == "table" and type(p.id) == "string" and p.id ~= "" then
				local host_str = tostring(p.host or "")
				if host_str:find(":", 1, true) and host_str:sub(1, 1) ~= "[" then
					host_str = "[" .. host_str .. "]"
				end
				local user_str = if type(p.user) == "string" and p.user ~= "" then (p.user .. "@") else ""
				local port_num = tonumber(p.port) or 22
				local target_str = user_str .. host_str .. (if port_num ~= 22 then (":" .. tostring(port_num)) else "")
				local pname = if type(p.name) == "string" and p.name ~= "" then p.name else target_str
				labels[p.id] = if pname ~= "" and target_str ~= "" and pname ~= target_str
					then (pname .. " · " .. target_str)
					elseif pname ~= "" then pname
					else i18n.t("ui.extra.session")
			end
		end
	end
	local ok_kv, raw_book = pcall(tern.kv.get, "book")
	if ok_kv and type(raw_book) == "table" then
		ingest(raw_book.profiles)
	end
	local ok_eph, raw_eph = pcall(tern.kv.get, "ephemeral")
	if ok_eph and type(raw_eph) == "table" then
		ingest(raw_eph)
	end
	return labels
end

if tern.chrome and tern.chrome.widget then
	local active_widget_icon = "ssh-manager"
	local spec: WidgetSpec = {
		name = i18n.t("ui.extra.connections"),
		description = i18n.t("ui.extra.activeSessions"),
		icon = active_widget_icon,
		styles = { "text" },
		render = function(_pane: StatusPaneInfo?): WidgetView?
			if not active_widget_dirty then return active_widget_view end
			active_widget_dirty = false
			active_widget_view = nil
			if not next(launched) then return nil end
			local labels
			local card = {}
			local session_count = 0
			for _, pane in tern.pane.list() do
				local pid = launched[tostring(pane.pane)]
				if pane.exited ~= nil or not pid then continue end
				session_count += 1
				if #card >= 32 then continue end
				local has_id = type(pid) == "string" and pid ~= ""
				if has_id and not labels then labels = light_profile_labels() end
				local disp = (labels and has_id and labels[pid]) or i18n.t("ui.extra.session")
				table.insert(card, {
					id = "s:" .. tostring(pane.pane),
					label = "SSH",
					text = utf8_clip(disp, 200),
					tone = "accent",
					actions = if has_id then { { id = "copy", label = i18n.t("ui.extra.copyCmd") } } else nil,
				})
			end
			if session_count == 0 then return nil end
			active_widget_view = {
				text = i18n.t("ui.extra.sessionCount", { n = session_count }),
				icon = active_widget_icon,
				tone = "accent",
				title = i18n.t("ui.extra.connections"),
				card = card,
			}
			return active_widget_view
		end,
	}
	local function register_widget()
		active_widget_dirty = true
		spec.name = i18n.t("ui.extra.connections")
		spec.description = i18n.t("ui.extra.activeSessions")
		active_widget_icon = "ssh-manager"
		spec.icon = active_widget_icon
		if not pcall(tern.chrome.widget, "active", spec) then
			active_widget_icon = "terminal"
			spec.icon = active_widget_icon
			pcall(tern.chrome.widget, "active", spec)
		end
	end
	register_widget()
	tern.on("locale", register_widget)
end

pcall(tern.on, "widget_action", function(ev: WidgetActionEvent, cx: EffectCx)
	if type(ev) ~= "table" or ev.widget ~= "active" or type(ev.row) ~= "string" then
		return
	end
	if ev.act == "copy" then
		local pane_key = ev.row:match("^s:(.+)$")
		local pid = pane_key and launched[pane_key]
		if type(pid) == "string" and pid ~= "" and cx and cx.copy then
			local profile, book = store.resolve(pid)
			if profile then
				local _cfg, argv, err = ssh.prepare(profile, book, "shell")
				if not err and argv then
					local cmd = ssh.command_line(argv, nil, nil, nil)
					if type(cmd) == "string" and cmd ~= "" then
						pcall(function() cx:copy(cmd) end)
						if cx.toast then
							pcall(function() cx:toast("success", i18n.t("toast.cmdCopied")) end)
						end
					end
				end
			end
		end
	end
end)

require("./book_ui").register({
	launched = launched,
	injected_panes = injected_panes,
	pane_peers = pane_peers,
	hostkey_state = hostkey_state,
	tunnels = tunnels,
	askpass_dir = askpass_dir,
	peer_for = peer_for,
	open_in_window = open_in_window,
	watch_remote_token = watch_remote_token,
	next_ready_token = next_ready_token,
	find_idle_shell_pane = find_idle_shell_pane,
	wrap_for_shell = wrap_for_shell,
	refresh_chrome_and_book = refresh_chrome_and_book,
	build_active_panes = build_active_panes,
	mark_launched = mark_launched,
	schedule_sync_peers = schedule_sync_peers,
	set_active_cx = function(cx, clearing_pane)
		if cx then
			active_cx = cx
		elseif active_cx and (not clearing_pane or active_cx.pane == clearing_pane) then
			active_cx = nil
		end
	end,
})

local retry_tunnel = require("./host_rpc").register({
	launched = launched,
	launched_modes = launched_modes,
	tunnels = tunnels,
	askpass_dir = askpass_dir,
	refresh_chrome_and_book = refresh_chrome_and_book,
	build_active_panes = build_active_panes,
	watch_remote_token = watch_remote_token,
	next_ready_token = next_ready_token,
	hostkey_state = hostkey_state,
	remote_pending = remote_pending,
})

require("./tunnel_widget").register(refresh_chrome_and_book, retry_tunnel)

local function restore_already_spawned_shells()
	if not next(pending_daemon_restore) then return end
	local ok_list, panes = pcall(tern.pane.list)
	if not ok_list or type(panes) ~= "table" or #panes == 0 then return end
	local restored = 0
	for _, p in panes do
		local key = tostring(p.pane)
		local rec = pending_daemon_restore[key]
		if rec and p.exited == nil and launched[key] == nil then
			local base_shell = shell_base(p.program)
			local safe_shell = if windows
				then (base_shell == "powershell" or base_shell == "pwsh")
				else (base_shell ~= nil and (POSIX_SHELLS[base_shell] or UNIX_WRAP_SHELLS[base_shell]))
			if safe_shell then
				pending_daemon_restore[key] = nil
				local profile, book = store.resolve(rec.id)
				if not profile then
					restorable_panes[key] = nil
					schedule_save_active_panes()
				else
					local rec_mode = if rec.mode == "forward" then "forward" else "shell"
					local cfg_path, _argv, prep_err = ssh.prepare(profile, book, rec_mode)
					if cfg_path and not prep_err then
						local alias = "h" .. profile.id
						local resolved_askpass = resolve_askpass_for_profile(profile.id, nil)
						local executable = tern.getenv("TERN_EXE")
						if type(executable) ~= "string" or executable == "" or executable:find('[%z\r\n"]') then
							executable = nil
						end
						local cmd: string? = nil
						local used_mux = false
						if windows then
							local mux_exe, mux_spec_win = ssh.win_mux_launch(profile, book, rec_mode)
							if mux_exe and mux_spec_win then
								used_mux = true
								local parts = {
									"clear",
									"$env:TERM='xterm-256color'",
									"$env:TSM_MUX_SPEC=" .. ps_quote(mux_spec_win),
									"$env:TSM_MUX_ASKPASS_DIR=" .. ps_quote(data .. "\\askpass"),
									"$env:TSM_MUX_ASKPASS=" .. ps_quote(resolved_askpass),
									"$env:SSH_MANAGER_ALIAS=" .. ps_quote(alias),
								}
								if executable then
									table.insert(parts, "$env:TERN_EXE=" .. ps_quote(executable))
								end
								if type(rec.window) == "string" and rec.window ~= "" then
									table.insert(parts, "$env:TSM_MUX_WINDOW=" .. ps_quote(rec.window))
								end
								if rec.remote then
									table.insert(parts, "$env:TSM_MUX_REMOTE_READY='1'")
								end
								table.insert(parts, "& " .. ps_quote(mux_exe) .. " connect --spec " .. ps_quote(mux_spec_win))
								table.insert(parts, "exit $LASTEXITCODE")
								cmd = table.concat(parts, "; ")
							else
								local config_win = data .. "\\configs\\" .. alias .. "-" .. rec_mode .. ".conf"
								local parts = {
									"clear",
									"$env:SSH_MANAGER_CONFIG=" .. ps_quote(config_win),
									"$env:SSH_MANAGER_ALIAS=" .. ps_quote(alias),
									"$env:SSH_MANAGER_FORWARD=" .. ps_quote(if rec_mode == "forward" then "-N" else ""),
									"$env:SSH_MANAGER_ASKPASS_DIR=" .. ps_quote(data .. "\\askpass"),
									"$env:SSH_MANAGER_ASKPASS=" .. ps_quote(resolved_askpass),
								}
								for name, key in launcher_messages do
									table.insert(parts, "$env:" .. name .. "=" .. ps_quote(i18n.t(key)))
								end
								if executable then
									table.insert(parts, "$env:TERN_EXE=" .. ps_quote(executable))
								end
								if type(rec.window) == "string" and rec.window ~= "" then
									table.insert(parts, "$env:SSH_MANAGER_WINDOW=" .. ps_quote(rec.window))
								end
								if rec.remote then
									table.insert(parts, "$env:SSH_MANAGER_REMOTE_READY='1'")
								end
								table.insert(parts, "& cmd.exe /d /c " .. ps_quote(launcher) .. " " .. ps_quote(alias) .. " " .. ps_quote(rec_mode))
								table.insert(parts, "exit $LASTEXITCODE")
								cmd = table.concat(parts, "; ")
							end
						else
							local unix_cmd = ssh.restore_unix_command(profile, book, rec_mode, resolved_askpass, false, {
								remote = rec.remote == true,
								window = rec.window,
							})
							if unix_cmd then
								cmd = wrap_for_shell(unix_cmd, base_shell)
							end
						end
						if cmd and cmd ~= "" then
							launched[key] = profile.id
							launched_modes[key] = rec_mode
							injected_panes[key] = true
							pcall(tern.pane.write, p.pane, (if windows then "" else "\x15") .. cmd .. "\r")
							if rec.remote and (resolved_askpass ~= "" or used_mux or (not windows and rec_mode == "shell")) then
								local win_key = rec.window
								tern.timer(0, function()
									local target_cx = live_peer_cx(nil)
									if target_cx and watch_remote_token then
										watch_remote_token(target_cx, nil, true, win_key)
									end
								end)
							end
							restored += 1
							diag.log("host", "shell-restore pane", key, "id=" .. profile.id, "shell=" .. tostring(base_shell))
						end
					end
				end
			end
		end
	end
	if restored > 0 then
		refresh_chrome_and_book()
		schedule_sync_peers(100)
	end
end

tern.timer(350, restore_already_spawned_shells)

local function run_startup_gc()
	prune_closed_restorable_panes()
	local active_ids: { [string]: boolean } = {}
	for _, pid in launched do
		if type(pid) == "string" and pid ~= "" then
			active_ids[pid] = true
		end
	end
	for _, rec in restorable_panes do
		if type(rec) == "table" and type(rec.id) == "string" and rec.id ~= "" then
			active_ids[rec.id] = true
		end
	end
	for _, entry in tunnels.list() do
		if type(entry.id) == "string" and entry.id ~= "" then
			active_ids[entry.id] = true
		end
	end
	local removed = 0
	local ok_prune, pruned = pcall(store.prune_ephemerals, active_ids, 86400)
	if ok_prune and type(pruned) == "number" then
		removed += pruned
	end
	local valid_ids: { [string]: boolean } = {}
	for id in active_ids do
		valid_ids[id] = true
	end
	local ok_book, book = pcall(store.load)
	if ok_book and type(book) == "table" then
		for _, profile in store.profiles(book) do
			if type(profile.id) == "string" and profile.id ~= "" then
				valid_ids[profile.id] = true
			end
		end
	end
	local ok_eph, ephs = pcall(tern.kv.get, "ephemeral")
	if ok_eph and type(ephs) == "table" then
		for id in ephs do
			if type(id) == "string" and id ~= "" then
				valid_ids[id] = true
			end
		end
	end

	local configs_dir = tern.plugin.data .. "/configs"
	local ok_cfg, cfg_names = pcall(tern.fs.list, configs_dir)
	if ok_cfg and type(cfg_names) == "table" then
		for _, name in cfg_names do
			if type(name) == "string" then
				local cid = name:match("^h(%w+)%-%a+%.conf$") or name:match("^mux%-h(%w+)%.json$")
				if cid and not valid_ids[cid] then
					if pcall(tern.fs.remove, configs_dir .. "/" .. name) then
						removed += 1
					end
				end
			end
		end
	end

	local active_nonce = if hostkey_state.modal then hostkey_state.modal.nonce else nil
	if not windows and tern.fs.exists(askpass_dir) and not tern.fs.exists(askpass_dir .. "/.pw-split-v1") then
		pcall(tern.process.run, { "sh", "-c", 'umask 077 && rm -f -- "$1"/ask-*.sh && : > "$1/.pw-split-v1"', "sh", askpass_dir }, function() end)
	end
	local ok_ask, ask_names = pcall(tern.fs.list, askpass_dir)
	if ok_ask and type(ask_names) == "table" then
		for _, name in ask_names do
			if type(name) == "string" then
				local drop = false
				local hk_nonce = name:match("^hostkey%-(%x+)%.req$") or name:match("^hostkey%-(%x+)%.ans$")
				local ready_tok = name:match("^ready%-(.+)$")
				local ask_id = name:match("^ask%-(%w+)%.sh$")
					or name:match("^ask%-(%w+)%.rules$")
					or name:match("^ask%-(%w+)%.cmd$")
					or name:match("^pw%-(%w+)$")
				if hk_nonce then
					if not hostkey_state.sent[hk_nonce] and hk_nonce ~= active_nonce then
						drop = true
					end
				elseif ready_tok then
					if not remote_pending[ready_tok] then
						drop = true
					end
				elseif name:match("^expect%-(.+)%.json$") then
					if not next(remote_pending) then
						drop = true
					end
				elseif ask_id then
					if not valid_ids[ask_id] then
						drop = true
					end
				end
				if drop and pcall(tern.fs.remove, askpass_dir .. "/" .. name) then
					removed += 1
				end
			end
		end
	end

	local active_mailboxes = sftp_session.active_mailbox_folders()
	local ok_root, root_names = pcall(tern.fs.list, tern.plugin.data)
	if ok_root and type(root_names) == "table" then
		for _, name in root_names do
			if type(name) == "string" and name:match("^sftp%-session%-") and not active_mailboxes[name] then
				if pcall(tern.fs.remove, tern.plugin.data .. "/" .. name) then
					removed += 1
				end
			end
		end
	end

	local previews_dir = tern.plugin.data .. "/previews"
	local ok_prev, prev_names = pcall(tern.fs.list, previews_dir)
	if ok_prev and type(prev_names) == "table" then
		for _, name in prev_names do
			if type(name) == "string" and name:match("^%.tern%-preview%-") then
				if pcall(tern.fs.remove, previews_dir .. "/" .. name) then
					removed += 1
				end
			end
		end
	end

	if removed > 0 then
		diag.log("gc", "removed", removed, "orphan item(s)")
	end
end

tern.timer(2500, run_startup_gc)
tern.timer(800, function() sftp_session.with_python(function() end) end)

tern.on("unload", function()
	if save_active_timer then
		save_active_panes_now()
	end
	sftp_session.stop_all()
	sftp_session.stop_all_edits()
	ssh_tools.stop_all()
	local previews_dir = tern.plugin.data .. "/previews"
	if tern.fs and tern.fs.exists and tern.fs.exists(previews_dir) then
		pcall(tern.fs.remove, previews_dir)
	end
end)

require("./sftp")
