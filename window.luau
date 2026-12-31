-- Starts local OpenSSH shells and native SFTP file panes. Never calls cx.hosts:add,
-- which is what installs and attaches a Tern daemon on the server.

local store = require("./store")
local ssh = require("./ssh")
local mux_prompt = require("./mux_prompt")
local i18n = require("./i18n")
local function L(key) return i18n.t(key) end
local function F(key, vars) return i18n.t(key, vars) end
-- window-entry preloads these modules before any handlers are registered.
local login = require("./login")
local auth = require("./auth")
local diag = require("./diag")

-- Tern resumes paused hooks itself. Report transitions without replaying an
-- action: the interrupted operation may already have opened a pane or sent input.
tern.on("budget", function(ev, cx)
	diag.log("budget", ev.hook, ev.state, ev.ms or "", ev.paused_ms or "")
	if ev.state == "paused" then
		local seconds = math.ceil((ev.paused_ms or 0) / 1000)
		cx:toast("error", L("toast.pausedTitle"), F("toast.pausedBody", { hook = ev.hook, seconds = tostring(seconds) }))
	elseif ev.state == "resumed" then
		cx:toast("info", L("toast.resumedTitle"), F("toast.resumedBody", { hook = ev.hook }))
	end
end)

ssh.lock_data()

local MODES = { shell = true, sftp = true, forward = true }
local HOWS = { tab = true, beside = true, below = true }
local COLORS = {
	red = true,
	orange = true,
	yellow = true,
	green = true,
	teal = true,
	blue = true,
	purple = true,
	pink = true,
}

local function launch_opts(command)
	local opts = { command = command }
	local home = ssh.home()
	if home then
		opts.cwd = home
	end
	return opts
end

-- hosts:terminal / layout:split block on ConPTY creation. Native time does not
-- count toward the 50 ms Lua budget, but the window callback still has a
-- 500 ms wall-time ceiling. Keep spawning separate from other work.

-- Active SSH panes tracked for status chrome, SFTP quick-open, and split
-- override. Avoid rewriting kv.json for status updates; local state is
-- hydrated from the host daemon's active-panes.json and remote state is
-- reconciled from the remote host's sync messages.
local status_panes = {}
local connections = require("./window_connections")
local remote_books = {}
local remote_book_panes = {}
local remote_active = {}
local remote_rpc_hosts: { [any]: boolean } = {}
local remote_recents: { [any]: { string } } = {}
local remote_tunnels: { [any]: { [string]: any } } = {}
local remote_tunnel_supported: { [any]: boolean } = {}
local local_tunnels: { [string]: any } = {}
local local_tunnel_supported = true
local local_tunnel_poll_at = 0
local local_tunnel_polling = false
local remote_auth_polling: { [any]: boolean } = {}
local host_sync_attempts = {}

-- `remote_rpc_hosts[id]` means "this host's plugin answers RPCs", not "the
-- link is up": Tern reconnects remote hosts itself. A failed RPC only drops a
-- host to the legacy book-pane path when the link is connected and the host
-- half still cannot answer (plugin missing, older or failed to load).
local RPC_REPROBE_MS = 10000
local rpc_reprobe_at: { [any]: number } = {}

local function host_link_state(cx, host_id): string?
	if not cx or not cx.hosts then return nil end
	local ok, list = pcall(function() return cx.hosts:list() end)
	if not ok or type(list) ~= "table" then return nil end
	for _, h in list do
		if h.id == host_id then return h.state end
	end
	return nil
end

local function host_link_up(cx, host_id): boolean
	local st = host_link_state(cx, host_id)
	return st == nil or st == "connected"
end

local function mark_rpc_unsupported(host_id)
	if remote_rpc_hosts[host_id] then
		diag.log("rpc", "host half not answering; using book pane path", tostring(host_id))
	end
	remote_rpc_hosts[host_id] = nil
	rpc_reprobe_at[host_id] = tern.now() + RPC_REPROBE_MS
end

-- "ok" | "error" (the host answered with a failure) | "reconnecting" |
-- "unsupported" (the host half cannot take RPCs; the flag is cleared).
local function classify_remote_rpc(cx, host_id, res: any, _rpc_err: any): string
	if type(res) == "table" then
		if res.ok then return "ok" end
		if type(res.error) == "string" and res.error:match("^Unknown SSH RPC") then
			mark_rpc_unsupported(host_id)
			return "unsupported"
		end
		return "error"
	end
	if not host_link_up(cx, host_id) then return "reconnecting" end
	mark_rpc_unsupported(host_id)
	return "unsupported"
end
local pane_host_map = {}
local sftp_panes: { [number]: any } = {}
local focus_seq = 0
local active_panes_path = tern.plugin.data .. "/active-panes.json"
local last_local_hydrate = 0
local local_hydrate_pending = false
local editor = require("./editor")
local quick_connect = require("./quick_connect")
local notifications = require("./notifications")
local sidebar = require("./sidebar")
local monitor_panel = require("./monitor_panel")
local dialogs = require("./dialogs")
local function refresh_panels(cx)
	sidebar.update(cx)
	monitor_panel.update(cx)
end
local cached_local_book: any = nil
local refresh_local_book
local ensure_remote_host_synced
local open_remote_launch
local export_config

local function host_of_pane(cx, pane_id)
	if not cx or not pane_id then return nil end
	local ok, list = pcall(function() return cx.hosts:list() end)
	local by_id = {}
	if ok and type(list) == "table" then
		for _, h in list do
			by_id[h.id] = h
			if type(h.panes) == "table" then
				for _, p in h.panes do
					pane_host_map[p] = h.id
					if p == pane_id then return h end
				end
			end
		end
		local info = cx.session:pane(pane_id)
		if info and info.tab then
			local ok_t, tabs = pcall(function() return cx.session:tabs() end)
			if ok_t and type(tabs) == "table" then
				local session_id = nil
				for _, t in tabs do
					if t.id == info.tab then session_id = t.session; break end
				end
				if session_id then
					for _, h in list do
						for _, sid in h.sessions or {} do
							if sid == session_id then
								pane_host_map[pane_id] = h.id
								return h
							end
						end
					end
				end
			end
		end
		local cached = pane_host_map[pane_id]
		if cached and by_id[cached] then
			return by_id[cached]
		end
		if info and info.parked then
			return nil
		end
	end
	local current = cx.hosts:current()
	if current and current.id then
		pane_host_map[pane_id] = current.id
	end
	return current
end

local function pane_on_host(cx, pane_id, target_host_id)
	if not cx or not pane_id or not target_host_id then return false end
	local h = host_of_pane(cx, pane_id)
	return h ~= nil and h.id == target_host_id
end

local function host_for_name(cx, host_name)
	if not cx then return nil end
	if type(host_name) == "string" and host_name ~= "" then
		local ok, list = pcall(function() return cx.hosts:list() end)
		if ok and type(list) == "table" then
			local wanted = host_name:lower()
			for _, h in list do
				if (wanted == "local" and h.kind == "local") or (type(h.name) == "string" and h.name:lower() == wanted) then
					return h
				end
			end
		end
	end
	return cx.hosts:current()
end

local window_panes = require("./window_panes")
local function send_pane(cx, pane, action)
	window_panes.send(cx, host_of_pane(cx, pane), pane, action)
end

local function send_window_ready(cx, pane_id)
	if not cx or not pane_id then return end
	local info = cx.session:pane(pane_id)
	if not info then return end
	if info.block == "ssh-manager.files" then
		local h = host_of_pane(cx, pane_id)
		if not h then return end
		local wk = cx:window_key() or ""
		window_panes.send(cx, h, pane_id, "window-peer=" .. wk)
		return
	end
	if info.block ~= "ssh-manager.book" then return end
	local h = host_of_pane(cx, pane_id)
	if not h then return end
	local kind = if h.kind == "local" then "local" else "remote"
	if h.id and h.kind ~= "local" then remote_book_panes[h.id] = pane_id end
	local wk = cx:window_key() or ""
	window_panes.send(cx, h, pane_id, "window-ready=" .. kind .. ":" .. wk)
end

local function profile_label(profile, target)
	local name = if type(profile.name) == "string" then profile.name else ""
	if name ~= "" and name ~= profile.host then
		return name
	end
	return target
end

local function set_status_pane(pane, id, mode, remote, name, host, target, launch_cwd, default_path, inferred, user)
	if type(pane) ~= "number" or type(id) ~= "string" or id == "" then
		return false
	end
	local key = tostring(pane)
	local norm_mode = if mode == "forward" then "forward" else "shell"
	local prev = status_panes[key]
	local same_prev = type(prev) == "table" and prev.id == id and prev.mode == norm_mode
	local resolved_launch = if type(launch_cwd) == "string" and launch_cwd ~= ""
		then launch_cwd
		elseif same_prev and type(prev.launchCwd) == "string" then prev.launchCwd
		else ""
	local resolved_user = if type(user) == "string" and user ~= ""
		then user
		elseif same_prev and type(prev.user) == "string" then prev.user
		else ""
	status_panes[key] = {
		id = id,
		mode = norm_mode,
		remote = remote,
		name = name or "",
		host = host or "",
		target = target or "",
		user = resolved_user,
		launchCwd = resolved_launch,
		defaultPath = default_path or "",
		inferred = inferred == true,
		remoteCwd = if same_prev then prev.remoteCwd else nil,
		sawOsc7 = if same_prev then prev.sawOsc7 == true else false,
		lastOsc7At = if same_prev then prev.lastOsc7At else nil,
		lastRawTitle = if same_prev then prev.lastRawTitle else nil,
		focusSeq = if same_prev then (tonumber(prev.focusSeq) or 0) else 0,
	}
	return true
end

local function note_pane(cx, pane, id, mode, remote, name, host, target, launch_cwd, default_path, user)
	if not set_status_pane(pane, id, mode, remote, name, host, target, launch_cwd, default_path, false, user) then
		return
	end
	connections.update(cx, nil, true)
	if tern.chrome and tern.chrome.refresh then
		pcall(tern.chrome.refresh)
	end
	tern.timer(0, function(fresh) refresh_panels(fresh) end)
end

local function prog_base(prog): string
	if type(prog) ~= "string" or prog == "" then return "" end
	local base = (prog:match("([^/\\]+)$") or prog):lower():gsub("^%-", ""):gsub("%.exe$", "")
	return base
end

local function is_inferred_ssh_program(p): boolean
	local base = prog_base(p and p.program)
	if base == "ssh" then
		return true
	end
	if base == "cmd" and p.at_prompt ~= true then
		return true
	end
	return false
end

local function collect_host_panes(cx, target_host_id)
	local out = {}
	local tab_names: { [number]: string } = {}
	if not cx or not cx.session or target_host_id == nil then
		return out, tab_names
	end
	local ok_h, hosts = pcall(function() return cx.hosts:list() end)
	local ok_t, tabs = pcall(function() return cx.session:tabs() end)
	local ok_p, panes = pcall(function() return cx.session:panes() end)
	if not ok_p or type(panes) ~= "table" then
		return out, tab_names
	end
	local target_panes: { [number]: boolean } = {}
	local target_sessions: { [number]: boolean } = {}
	local target_host_found = false
	if ok_h and type(hosts) == "table" then
		for _, h in hosts do
			if type(h.panes) == "table" then
				for _, pid in h.panes do
					pane_host_map[pid] = h.id
					if h.id == target_host_id then target_panes[pid] = true end
				end
			end
			if h.id == target_host_id then
				target_host_found = true
				for _, sid in h.sessions or {} do
					target_sessions[sid] = true
				end
			end
		end
	end
	local tab_sessions: { [number]: number } = {}
	if ok_t and type(tabs) == "table" then
		for _, t in tabs do
			if type(t.id) == "number" then
				tab_names[t.id] = if type(t.name) == "string" then t.name else ""
				if type(t.session) == "number" then
					tab_sessions[t.id] = t.session
				end
			end
		end
	end
	if not target_host_found then
		return out, tab_names
	end
	for _, p in panes do
		if type(p) == "table" and type(p.pane) == "number" and p.exited == nil and not p.error then
			if p.kind == nil or p.kind == "terminal" or p.kind == "agent" then
				local on_host = target_panes[p.pane] == true
				if not on_host and type(p.tab) == "number" then
					local sid = tab_sessions[p.tab]
					if sid and target_sessions[sid] then
						on_host = true
						pane_host_map[p.pane] = target_host_id
					end
				end
				if not on_host and pane_host_map[p.pane] == target_host_id then
					on_host = true
				end
				if on_host then
					table.insert(out, p)
				end
			end
		end
	end
	return out, tab_names
end

local function make_synced_remote_ctx(host_id, book_pane, profile, target, ephemeral, inferred)
	return {
		hostId = host_id,
		bookPane = book_pane,
		profile = profile,
		target = target,
		ephemeral = ephemeral == true,
		command = "",
		cwd = "",
		sftpConfig = "",
		alias = ssh.alias(profile),
		askpass = "",
		hasAskpass = false,
		synced = true,
		inferred = inferred == true,
	}
end

local function infer_host_panes(host_id, is_local, profiles, book_pane, host_panes, tab_names): boolean
	if type(profiles) ~= "table" or #profiles == 0 or #host_panes == 0 then
		return false
	end
	local by_label: { [string]: any } = {}
	local by_lower: { [string]: any } = {}
	for _, p in profiles do
		if type(p) == "table" and type(p.id) == "string" and p.id ~= "" then
			local target = store.target(p)
			local label = profile_label(p, target)
			if type(label) == "string" and label ~= "" then
				if by_label[label] == nil then
					by_label[label] = { profile = p, target = target }
				else
					by_label[label] = false
				end
				local lower = label:lower()
				if by_lower[lower] == nil then
					by_lower[lower] = { profile = p, target = target }
				else
					by_lower[lower] = false
				end
			end
		end
	end
	local changed = false
	for _, p in host_panes do
		local key = tostring(p.pane)
		if status_panes[key] == nil and is_inferred_ssh_program(p) and type(p.tab) == "number" then
			local tname = tab_names[p.tab] or ""
			if tname ~= "" then
				local hit = by_label[tname]
				if hit == nil then
					hit = by_lower[tname:lower()]
				end
				if type(hit) == "table" and hit.profile then
					local prof = hit.profile
					local target = hit.target
					local dp = if type(prof.defaultPath) == "string" then prof.defaultPath else ""
					local remote_ctx = if is_local
						then nil
						else make_synced_remote_ctx(host_id, book_pane, prof, target, false, true)
					local lc = if is_local then (ssh.home() or "") else ""
					set_status_pane(p.pane, prof.id, "shell", remote_ctx, prof.name, prof.host, target, lc, dp, true, prof.user)
					local created = status_panes[key]
					if created and p.focused == true and (created.focusSeq or 0) == 0 then
						focus_seq += 1
						created.focusSeq = focus_seq
					end
					changed = true
				end
			end
		end
	end
	return changed
end

local function reconcile_remote_panes(cx, host_id, book_pane, host_book_pane_str, active_list)
	if not cx or host_id == nil then return end
	local host_panes, tab_names = collect_host_panes(cx, host_id)
	local profiles = remote_books[host_id]
	local prof_by_id: { [string]: any } = {}
	if type(profiles) == "table" then
		for _, p in profiles do
			if type(p) == "table" and type(p.id) == "string" and p.id ~= "" then
				prof_by_id[p.id] = p
			end
		end
	end
	local effective_book = book_pane or remote_book_panes[host_id]
	local changed = false

	if type(active_list) == "table" then
		local host_book_num = tonumber(host_book_pane_str)
		local can_offset = type(effective_book) == "number"
			and host_book_num ~= nil
			and math.abs(effective_book) < 4503599627370496
			and math.abs(host_book_num) < 4503599627370496
		local host_offset = if can_offset then (effective_book - host_book_num) else nil

		local claimed: { [number]: boolean } = {}
		local matched: { [number]: { pane: any, entry: any } } = {}
		local used_entries: { [number]: boolean } = {}

		local function bind(idx, pane_obj, entry)
			used_entries[idx] = true
			claimed[pane_obj.pane] = true
			table.insert(matched, { pane = pane_obj, entry = entry })
		end

		-- Pass 1A: exact pane ID or exact 53-bit-safe host offset.
		for idx, entry in active_list do
			if type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" and not used_entries[idx] then
				local entry_pane_str = tostring(entry.pane or "")
				local entry_pane_num = tonumber(entry.pane)
				for _, p in host_panes do
					if not claimed[p.pane] then
						if (entry_pane_str ~= "" and tostring(p.pane) == entry_pane_str)
							or (host_offset ~= nil and entry_pane_num ~= nil and p.pane == entry_pane_num + host_offset) then
							bind(idx, p, entry)
							break
						end
					end
				end
			end
		end

		-- Pass 1B: keep panes already known in this window for the same profile.
		for idx, entry in active_list do
			if type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" and not used_entries[idx] then
				local entry_mode = if entry.mode == "forward" then "forward" else "shell"
				for _, p in host_panes do
					if not claimed[p.pane] then
						local existing = status_panes[tostring(p.pane)]
						if type(existing) == "table" and existing.id == entry.id and existing.mode == entry_mode then
							bind(idx, p, entry)
							break
						end
					end
				end
			end
		end

		-- Pass 1C: attribute score match (program + title + tab name + cwd) for
		-- remote hosts whose 64-bit PaneId differs or exceeds 53-bit precision.
		for idx, entry in active_list do
			if type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" and not used_entries[idx] then
				local prof = prof_by_id[entry.id] or {
					id = entry.id,
					name = tostring(entry.name or ""),
					host = tostring(entry.host or ""),
					user = tostring(entry.user or ""),
					port = tonumber(entry.port) or 22,
					defaultPath = tostring(entry.defaultPath or ""),
				}
				local target = if type(entry.target) == "string" and entry.target ~= "" then entry.target else store.target(prof)
				local expected_label = profile_label(prof, target)
				local entry_prog = prog_base(entry.program)
				local entry_title = if type(entry.title) == "string" then entry.title else ""
				local entry_cwd = if type(entry.cwd) == "string" then entry.cwd else ""
				local best_p = nil
				local best_score = 0
				local eligible_count = 0
				for _, p in host_panes do
					if not claimed[p.pane] then
						local p_prog = prog_base(p.program)
						local prog_conflict = (entry_prog ~= "" and p_prog ~= "" and entry_prog ~= p_prog)
							or ((p_prog == "pwsh" or p_prog == "powershell") and entry_prog ~= "pwsh" and entry_prog ~= "powershell")
						if not prog_conflict then
							eligible_count += 1
							local score = 0
							if entry_title ~= "" and type(p.title) == "string" and p.title == entry_title then
								score += 100
							end
							local tname = if type(p.tab) == "number" then (tab_names[p.tab] or "") else ""
							if expected_label ~= "" and tname ~= "" then
								if tname == expected_label then
									score += 40
								elseif tname:lower() == expected_label:lower() then
									score += 25
								end
							end
							if entry_cwd ~= "" and type(p.cwd) == "string" and p.cwd == entry_cwd then
								score += 20
							end
							if entry_prog ~= "" and p_prog == entry_prog then
								score += 15
							end
							if p.at_prompt == false then
								score += 5
							end
							if score > best_score then
								best_score = score
								best_p = p
							end
						end
					end
				end
				if best_p and (best_score >= 25 or (eligible_count == 1 and best_score >= 15)) then
					bind(idx, best_p, entry)
				end
			end
		end

		for _, pair in matched do
			local p = pair.pane
			local entry = pair.entry
			local key = tostring(p.pane)
			local existing = status_panes[key]
			local prof = prof_by_id[entry.id] or {
				id = entry.id,
				name = tostring(entry.name or ""),
				host = tostring(entry.host or ""),
				user = tostring(entry.user or ""),
				port = tonumber(entry.port) or 22,
				defaultPath = tostring(entry.defaultPath or ""),
			}
			local target = if type(entry.target) == "string" and entry.target ~= "" then entry.target else store.target(prof)
			local mode = if entry.mode == "forward" then "forward" else "shell"
			local dp = if type(entry.defaultPath) == "string" and entry.defaultPath ~= ""
				then entry.defaultPath
				elseif type(prof.defaultPath) == "string" then prof.defaultPath
				else ""
			if type(existing) == "table" and existing.id == entry.id and existing.mode == mode
				and type(existing.remote) == "table" and not existing.remote.synced then
				if effective_book then existing.remote.bookPane = effective_book end
			else
				local remote_ctx = make_synced_remote_ctx(host_id, effective_book, prof, target, entry.ephemeral == true, false)
				set_status_pane(p.pane, entry.id, mode, remote_ctx, prof.name, prof.host, target, "", dp, false, prof.user)
				local created = status_panes[key]
				if created and p.focused == true and (created.focusSeq or 0) == 0 then
					focus_seq += 1
					created.focusSeq = focus_seq
				end
				changed = true
			end
		end

		-- Prune stale authoritative synced entries that are no longer active on the host.
		local stale_keys = {}
		for key, existing in status_panes do
			if type(existing) == "table" and type(existing.remote) == "table"
				and existing.remote.hostId == host_id and existing.remote.synced and not existing.remote.inferred then
				local pnum = tonumber(key)
				if not pnum or not claimed[pnum] then
					table.insert(stale_keys, key)
				end
			end
		end
		for _, key in stale_keys do
			status_panes[key] = nil
			changed = true
		end
	end

	-- Rescue pre-upgrade / unpersisted SSH panes using tab name + SSH launcher program.
	if infer_host_panes(host_id, false, profiles, effective_book, host_panes, tab_names) then
		changed = true
	end

	if changed and tern.chrome and tern.chrome.refresh then
		connections.update(cx, nil, true)
		pcall(tern.chrome.refresh)
	end
	if changed then refresh_panels(cx) end
end

local function hydrate_local_panes(cx)
	local_hydrate_pending = false
	if not cx or not cx.hosts then return end
	local ok_h, hosts = pcall(function() return cx.hosts:list() end)
	local local_host = nil
	if ok_h and type(hosts) == "table" then
		for _, h in hosts do
			if h.kind == "local" then local_host = h; break end
		end
	end
	if not local_host then return end
	local local_host_id = local_host.id
	local file_slot = {}
	tern.timer(0, function(fresh1)
		if not fresh1 then return end
		local parsed_panes = nil
		if file_slot.ok and type(file_slot.raw) == "string" and file_slot.raw ~= "" then
			local ok_dec, decoded = pcall(tern.json.decode, file_slot.raw)
			if ok_dec and type(decoded) == "table" and type(decoded.panes) == "table" then
				parsed_panes = decoded.panes
			end
		end
		local kv_slot = {}
		tern.timer(0, function(fresh2)
			if not fresh2 then return end
			local host_panes, tab_names = collect_host_panes(fresh2, local_host_id)
			local book = if type(kv_slot.book) == "table" then kv_slot.book else nil
			local profiles = if book and type(book.profiles) == "table" then book.profiles else {}
			local ephs = if type(kv_slot.ephemeral) == "table" then kv_slot.ephemeral else {}
			local by_id: { [string]: any } = {}
			for _, p in profiles do
				if type(p) == "table" and type(p.id) == "string" and p.id ~= "" then
					by_id[p.id] = p
				end
			end
			for id, p in ephs do
				if type(id) == "string" and type(p) == "table" and by_id[id] == nil then
					by_id[id] = p
				end
			end
			local changed = false
			if parsed_panes then
				for _, p in host_panes do
					local key = tostring(p.pane)
					local rec = parsed_panes[key]
					if type(rec) == "table" and type(rec.id) == "string" and rec.id ~= "" then
						local existing = status_panes[key]
						if not existing or existing.inferred then
							local prof = by_id[rec.id]
							local name = if prof and type(prof.name) == "string" then prof.name else ""
							local host = if prof and type(prof.host) == "string" then prof.host else ""
							local target = if prof then store.target(prof) else ""
							local dp = if prof and type(prof.defaultPath) == "string" then prof.defaultPath else ""
							local lc = ssh.home() or ""
							local uname = if prof and type(prof.user) == "string" then prof.user else ""
							set_status_pane(p.pane, rec.id, rec.mode, nil, name, host, target, lc, dp, false, uname)
							local created = status_panes[key]
							if created and p.focused == true and (created.focusSeq or 0) == 0 then
								focus_seq += 1
								created.focusSeq = focus_seq
							end
							changed = true
						end
					end
				end
			end
			if infer_host_panes(local_host_id, true, profiles, nil, host_panes, tab_names) then
				changed = true
			end
			if changed and tern.chrome and tern.chrome.refresh then
				connections.update(fresh2, nil, true)
				pcall(tern.chrome.refresh)
			end
			if changed then refresh_panels(fresh2) end
		end)
		kv_slot.book = tern.kv.get("book")
		kv_slot.ephemeral = tern.kv.get("ephemeral")
	end)
	file_slot.ok, file_slot.raw = pcall(tern.fs.read, active_panes_path, 131072)
end

local function maybe_hydrate_local_panes(min_interval_ms: number?)
	local now = tern.now()
	local gap = min_interval_ms or 2000
	if local_hydrate_pending or (last_local_hydrate > 0 and now - last_local_hydrate < gap) then
		return
	end
	last_local_hydrate = now
	local_hydrate_pending = true
	tern.timer(0, hydrate_local_panes)
end

local function parse_remote_dir_from_title(title: any, expected_user: string?): string?
	if type(title) ~= "string" then return nil end
	local t = (title:gsub("^%s+", ""):gsub("%s+$", ""))
	if t == "" or #t > 512 or t:find("[%z\r\n%c]") or t:find("://", 1, true) or t:match("^%a:[/\\]") then
		return nil
	end
	local t_user, raw_path = t:match("([%w_%.%-]+)@%b[]:%s*(.+)$")
	if not raw_path then
		t_user, raw_path = t:match("([%w_%.%-]+)@[^:%s]+:%s*(.+)$")
	end
	if raw_path then
		raw_path = raw_path:gsub("%s+[%$#%%]$", "")
	else
		t_user, raw_path = t:match("^%[([%w_%.%-]+)@[^%s%]]+%s+([^%]]+)%]%s*[%$#%%]?$")
		if not raw_path and not t:find("%s") and (t == "~" or t:sub(1, 2) == "~/" or t:sub(1, 1) == "/") then
			raw_path = t
		end
	end
	if type(raw_path) ~= "string" then return nil end
	local path = (raw_path:gsub("^%s+", ""):gsub("%s+$", ""))
	if path ~= "~" and path:sub(1, 2) ~= "~/" and path:sub(1, 1) ~= "/" then
		return nil
	end
	if path ~= "/" and path ~= "~" then
		path = path:gsub("/+$", "")
		if path == "" then path = "/" end
	end
	if (path == "~" or path:sub(1, 2) == "~/")
		and type(t_user) == "string" and t_user ~= ""
		and type(expected_user) == "string" and expected_user ~= ""
		and t_user ~= expected_user then
		path = "~" .. t_user .. path:sub(2)
	end
	return path
end

local function extract_pane_remote_dir(pinfo: any, entry: any): string?
	local lcwd = if type(entry) == "table" and type(entry.launchCwd) == "string" and entry.launchCwd ~= ""
		then entry.launchCwd
		elseif not (type(entry) == "table" and entry.remote) then (ssh.home() or "")
		else ""
	if pinfo and type(pinfo.cwd) == "string" and pinfo.cwd:sub(1, 1) == "/" and not pinfo.cwd:find("[%z\r\n%c]")
		and (pinfo.cwd ~= lcwd or (type(entry) == "table" and entry.sawOsc7 == true)) then
		return pinfo.cwd
	end
	if type(entry) == "table" and type(entry.remoteCwd) == "string" and entry.remoteCwd ~= "" then
		return entry.remoteCwd
	end
	if pinfo and type(pinfo.title) == "string" then
		return parse_remote_dir_from_title(pinfo.title, if type(entry) == "table" then entry.user else "")
	end
	return nil
end

local function matching_shell(cx, p, profile_id, host_id, is_local)
	if not p or p.exited ~= nil or p.error or (p.kind ~= "terminal" and p.kind ~= "agent") then return nil end
	local entry = status_panes[tostring(p.pane)]
	if not entry or entry.id ~= profile_id or entry.mode ~= "shell" then return nil end
	if entry.remote and (is_local or entry.remote.hostId ~= host_id) then return nil end
	if host_id and not pane_on_host(cx, p.pane, host_id) then return nil end
	return entry
end

local function collect_matching_shell_panes(cx, profile_id, source_host_id, is_local_source, preferred_tab, covered_pane)
	local same_tab, other_tabs = {}, {}
	if not cx or not cx.session or type(profile_id) ~= "string" or profile_id == "" then
		return same_tab, other_tabs, nil, nil
	end
	local ok_panes, panes = pcall(function() return cx.session:panes() end)
	if not ok_panes or type(panes) ~= "table" then
		return same_tab, other_tabs, nil, nil
	end
	for _, p in panes do
		-- A native over block temporarily parks its own terminal outside the tab.
		if p.parked and p.pane ~= covered_pane then continue end
		local entry = matching_shell(cx, p, profile_id, source_host_id, is_local_source)
		if not entry then continue end
		local item = { pane = p.pane, pinfo = p, entry = entry, seq = tonumber(entry.focusSeq) or 0 }
		if (preferred_tab and p.tab == preferred_tab) or p.parked then
			table.insert(same_tab, item)
		else
			table.insert(other_tabs, item)
		end
	end
	local function rank_sort(list)
		table.sort(list, function(a, b)
			if a.seq ~= b.seq then return a.seq > b.seq end
			local af, bf = a.pinfo.focused == true, b.pinfo.focused == true
			if af ~= bf then return af end
			return a.pane < b.pane
		end)
	end
	rank_sort(same_tab)
	rank_sort(other_tabs)
	local best_same = same_tab[1]
	local best_any = best_same or other_tabs[1]
	return same_tab, other_tabs, best_same, best_any
end

local function sftp_launch(cx, profile, how, host_id, is_local, focused_ssh_pane, anchor)
	local focused = cx.session:focused()
	local requested = if anchor then anchor.pane else focused_ssh_pane or focused
	local p = requested and cx.session:pane(requested)
	local entry = p and not p.parked and matching_shell(cx, p, profile.id, host_id, is_local)
	local opts = nil
	if how == "beside" then
		-- Only an explicit anchor or the focused SSH terminal can be covered.
		-- Resolve its cwd first: opening over it parks it until the block closes.
		if entry and host_id and p.tab and not p.floating and (anchor or requested == focused) then
			how, opts = "over", { target = requested }
		else
			opts = { ratio = 0.38 }
		end
	end
	if not entry then
		local tab = focused and cx.session:tab_of(focused)
		local _, _, _, best = collect_matching_shell_panes(cx, profile.id, host_id, is_local, tab)
		if not best then return how, opts, profile.defaultPath or "", nil end
		p, entry = best.pinfo, best.entry
	end
	if p.focused then
		focus_seq += 1
		entry.focusSeq = focus_seq
	end
	return how, opts, extract_pane_remote_dir(p, entry) or profile.defaultPath or "", p.pane
end

local function pair_share(node, shell, files, width)
	if node.pane then return nil end
	if node.split == "right" and node[1].pane == shell and node[2].pane == files then
		return node.ratio, width
	end
	local horizontal = node.split == "right"
	local ratio, parent = pair_share(node[1], shell, files, if horizontal then width * node.ratio else width)
	if ratio then return ratio, parent end
	return pair_share(node[2], shell, files, if horizontal then width * (1 - node.ratio) else width)
end

-- PaneUI blocks can stay at a nominal 80x24. Only terminal resize uses
-- real cells. Before the next frame the terminal still has its original
-- width. Tern converts cells using the leaf's fraction of the entire tab,
-- but applies the change to the local split ratio, including in nested grids.
local function place_files(cx, args, placement, opts)
	local files = cx:new_block("ssh-manager.files", args, placement, opts)
	if not files or placement ~= "over" then return files, nil end
	local shell = opts.target
	local source = cx.session:pane(shell)
	if not source or not source.parked then return files, nil end
	if not cx.layout:move(shell, files, "left", { focus = false }) then return files, shell end
	local tab = cx.session:tab_of(files)
	local before, width = pair_share(cx.session:layout(tab).root, shell, files, 1)
	if before and cx.layout:resize(shell, "right", 1) then
		local after = pair_share(cx.session:layout(tab).root, shell, files, 1)
		if after and after > before and math.round(width * before / (after - before)) >= 132 then
			return files, nil
		end
	end
	-- Re-park before drawing; native over restores this exact leaf on close.
	if cx.layout:park(shell) then return files, shell end
	return files, nil
end

local function finish_open(cx, profile, mode, ephemeral, pane, launch_err, authentication, remote, launch_cwd)
	diag.log("open", "profile", profile.id, "mode", mode, "pane", pane, launch_err or "")
	if launch_err then
		if cx then
			cx:toast("error", L("toast.openFail"), launch_err)
		end
		return
	end
	local id = profile.id
	-- Schedule independent work before doing IO; one slow write must not
	-- prevent the login runner or the recent list from being scheduled.
	tern.timer(0, function(fresh)
		if fresh then login.start(fresh, pane, profile, mode, authentication, remote ~= nil) end
	end)
	if not remote then
		tern.timer(0, function(fresh)
			if not ephemeral then
				store.remember(id)
				cached_local_book = store.load()
				if fresh then refresh_panels(fresh) end
			end
		end)
	end
	local target = if remote and type(remote.target) == "string" and remote.target ~= ""
		then remote.target
		else store.target(profile)
	local default_path = if type((profile :: any).defaultPath) == "string" then (profile :: any).defaultPath else ""
	note_pane(cx, pane, id, mode, remote, profile.name, profile.host, target, launch_cwd, default_path, profile.user)
	local created = status_panes[tostring(pane)]
	if created then
		focus_seq += 1
		created.focusSeq = focus_seq
	end
end

local function bind_terminal(cx, spec, pane)
	if not spec.is_local and spec.host_id then
		pane_host_map[pane] = spec.host_id
	end
	auth.bind(spec.authentication, pane)
	finish_open(cx, spec.profile, spec.mode, spec.ephemeral, pane, nil, spec.authentication, spec.remote_ctx,
		spec.launch_cwd or spec.opts.cwd or "")
end

local function launch_terminal(spec)
	local host_id = spec.host_id
	local is_local = spec.is_local == true
	local opts = spec.opts
	local how = spec.how
	local profile = spec.profile
	local authentication = spec.authentication
	local stage_open = if is_local then "open terminal" else "open remote terminal"
	local stage_retry = if is_local then "open terminal (retry)" else "open remote terminal (retry)"

	local slot = {}
	local function opened(fresh, launched)
		diag.leave(launched.stage)
		if not fresh then auth.cancel(authentication); return end
		local pane = launched.pane
		if launched.split and not pane and not spec.anchor then
			local retry = {}
			tern.timer(0, function(again)
				if not again then auth.cancel(authentication); return end
				tern.timer(0, function(named)
					retry.named = true
					opened(named, retry)
				end)
				retry.stage = diag.enter(stage_retry)
				retry.pane = again.hosts:terminal(host_id, opts)
				if retry.pane then authentication.pane = retry.pane end
			end)
			return
		end
		if not pane then
			diag.log("launch", "no pane from", if launched.split then "split" else "hosts:terminal")
			auth.cancel(authentication)
			fresh:toast("error", L("toast.openFail"), L(if is_local then "ui.window.localTerminal" else "ui.window.remoteTerminal"))
			return
		end
		bind_terminal(fresh, spec, pane)
		if not launched.named then return end
		local tab = fresh.session:tab_of(pane)
		if not tab then return end
		if COLORS[profile.color] then fresh.layout:color_tab(tab, profile.color) end
		fresh.layout:name_tab(tab, spec.tab_title)
	end

	tern.timer(0, function(opening)
		if not opening then auth.cancel(authentication); return end
		local anchor = spec.anchor
		if anchor and not connections.can_open(opening, anchor, profile.id, host_id) then
			auth.cancel(authentication)
			return
		end
		tern.timer(0, function(fresh)
			opened(fresh, slot)
		end)
		local focused = if anchor then anchor.pane else opening.session:focused()
		local can_split = anchor ~= nil
		if not anchor and how ~= "tab" then
			if is_local then
				local host = opening.hosts:current()
				if host and host.kind == "local" then
					can_split = focused ~= nil
				else
					opening:toast("info", L("toast.remoteTitle"), L("toast.remoteBody"))
				end
			else
				can_split = focused ~= nil and pane_on_host(opening, focused, host_id)
			end
		end
		slot.stage = diag.enter(stage_open)
		if can_split and focused then
			slot.split = true
			slot.pane = opening.layout:split(focused, if how == "below" then "down" else "right", opts)
			if slot.pane then authentication.pane = slot.pane end
			return
		end
		slot.named = true
		slot.pane = opening.hosts:terminal(host_id, opts)
		if slot.pane then authentication.pane = slot.pane end
	end)
end

local function open_files(cx, profile, config, askpass, how, ephemeral, local_upload, focused_ssh_pane, anchor)
	if anchor and not connections.can_open(cx, anchor, profile.id, "local") then return end
	-- Supports opening SFTP on whichever host (local or remote) owns the connection.
	-- new_block can be slow. Bookkeeping is scheduled first so creating the
	-- pane is all this callback does.
	local opened = false
	tern.timer(0, function(fresh)
		if not fresh then return end
		if not opened then
			fresh:toast("error", L("ui.window.sftpUnavailable"))
			return
		end
		if ephemeral then
			for _, context in status_panes do
				if type(context) == "table" and not context.remote and context.id == profile.id then return end
			end
			store.drop_ephemeral(profile.id)
		else
			store.remember(profile.id)
			cached_local_book = store.load()
			refresh_panels(fresh)
		end
	end)
	-- The sixth argument carries the optional initial remote directory; the seventh carries an optional queued local file path.
	diag.log("open", "sftp block for", profile.id, "config", config)
	local current_host = cx.hosts:current()
	local local_host_id = if current_host and current_host.kind == "local" then current_host.id else nil
	local placement, block_opts, initial_dir, chosen_ssh_pane = sftp_launch(cx, profile, how, local_host_id, true, focused_ssh_pane, anchor)
	local args = { profile.id, profile.name, config, ssh.alias(profile), askpass or "", initial_dir, local_upload or "", tostring(chosen_ssh_pane or "") }
	local sftp_pane, covered = place_files(cx, args, placement, block_opts)
	opened = sftp_pane ~= nil
	if sftp_pane then
		sftp_panes[sftp_pane] = {
			id = profile.id,
			hostId = local_host_id,
			isLocal = true,
			coveredPane = covered,
			followMode = "auto",
			pinnedPane = nil,
			lastSourcePane = chosen_ssh_pane,
		}
	end
end

local function open_prepared(cx, profile, mode, argv, how, ephemeral, entries, config, local_upload, opts)
	local anchor = if type(opts) == "table" then opts.anchor else nil
	local focused_ssh_pane = if type(opts) == "table" then opts.focused_pane else nil
	local after_ready = if type(opts) == "table" then opts.after_ready elseif type(opts) == "function" then opts else nil
	local collect = if type(opts) == "table" then opts.collect else nil
	local function go(cx2, askpass)
		if mode == "sftp" then
			tern.timer(0, function(fresh)
				if fresh then open_files(fresh, profile, config, askpass, how, ephemeral, local_upload, focused_ssh_pane, anchor) end
			end)
			return
		end
		-- Script generation, terminal creation and bookkeeping each have their
		-- own hook budget; none runs in the credential await callback.
		tern.timer(0, function(preparing)
			if not preparing then return end
			local title = profile_label(profile, store.target(profile))
			local use_win_mux = tern.runtime.os == "windows" and mode == "shell" and ssh.is_win_mux_config(config, profile)
			local track_hostkey = (type(askpass) == "string" and askpass ~= "") or use_win_mux or (tern.runtime.os ~= "windows" and mode == "shell")
			local authentication = auth.begin(track_hostkey)
			if mode == "forward" or after_ready then
				authentication.on_ready = function(ready_cx)
					if mode == "forward" then
						ready_cx:toast("success", L("toast.forwardReady"), F("toast.forwardBody", { target = store.target(profile) }))
					end
					if after_ready then
						after_ready(ready_cx, authentication.pane)
					end
				end
			end
			ssh.command_line(argv, title, askpass, function(command, err, ready)
				if not ready then auth.cancel(authentication); return end
				if err or not command then
					diag.log("launch", "launcher failed:", err or "no command")
					auth.cancel(authentication)
					ready:toast("error", L("toast.prepare"), err or L("ui.window.launcher"))
					if collect then collect(ready, nil) end
					return
				end
				diag.log("launch", "command:", command, "token", authentication.token)
				local spec = {
					host_id = "local",
					is_local = true,
					anchor = anchor,
					opts = launch_opts(command),
					how = how,
					profile = profile,
					mode = mode,
					ephemeral = ephemeral,
					authentication = authentication,
					tab_title = title,
				}
				if collect then collect(ready, spec) else launch_terminal(spec) end
			end, authentication.token, preparing:window_key())
		end)
	end
	if not entries or #entries == 0 then
		go(cx, nil)
		return
	end
	local skip_helper = tern.runtime.os == "windows" and (mode == "shell" or mode == "sftp") and ssh.is_win_mux_config(config, profile)
	ssh.write_askpass(profile.id, entries, function(path, ask_err, fresh)
		if not fresh then return end
		diag.log("askpass", path or "-", ask_err or "")
		if ask_err or not path then
			fresh:toast("error", L("toast.password"), ask_err or L("ui.window.askpass"))
			go(fresh, nil)
			return
		end
		-- Unix scripts are created private; on Windows both the terminal
		-- launcher and the SFTP backend restrict the credential files.
		go(fresh, path)
	end, skip_helper)
end

local fill_secret
local function fill_secrets(cx, wanted, index, entries, done)
	if index > #wanted then
		done(cx, entries)
		return
	end
	local item = wanted[index]
	local slot = {}
	tern.timer(0, function(fresh)
		diag.leave(slot.stage)
		if fresh then fill_secret(fresh, wanted, index, entries, done, slot.pending) end
	end)
	slot.stage = diag.enter("read pending password " .. tostring(item.id))
	slot.pending = ssh.read_pending(item.id)
end

function fill_secret(cx, wanted, index, entries, done, pending)
	local item = wanted[index]
	local name = ssh.secret_name(item.id)
	local function accept(use_cx, secret, err)
		if not use_cx then return end
		if err then
			use_cx:toast("error", L("toast.readPassword"), err)
		end
		local next_entries = entries
		if type(secret) == "string" and secret ~= "" then
			next_entries = {}
			for _, entry in entries do
				table.insert(next_entries, entry)
			end
			table.insert(next_entries, {
				id = item.id,
				user = item.user,
				host = item.host,
				secret = secret,
				solo = item.solo,
			})
		end
		fill_secrets(use_cx, wanted, index + 1, next_entries, done)
	end
	local function from_keychain(cx2)
		if not name then
			accept(cx2, nil, L("ui.window.badProfile"))
			return
		end
		diag.log("secret", "keychain get", item.id)
		local stage = diag.enter("keychain get " .. tostring(item.id))
		tern.secrets.get(name):next(function(secret, err, cx3)
			diag.leave(stage)
			diag.log("secret", "keychain answered", item.id, if type(secret) == "string" and secret ~= "" then "found" else "none", err or "")
			accept(cx3, secret, err)
		end)
	end
	if pending and pending ~= "" then
		if not name then
			accept(cx, nil, L("ui.window.badProfile"))
			return
		end
		diag.log("secret", "storing pending password", item.id)
		pcall(function()
			tern.secrets.set(name, pending):next(function(_saved, err)
				diag.log("secret", "stored", item.id, err or "ok")
				if not err then
					ssh.discard_pending(item.id)
				end
			end)
		end)
		accept(cx, pending, nil)
		return
	end
	from_keychain(cx)
end

local function connect(cx, mode, id, how, local_upload, opts)
	if mode == "seal" then
		ssh.clear_askpass(id)
		local pending = ssh.read_pending(id)
		local name = ssh.secret_name(id)
		if pending and name then
			tern.secrets.set(name, pending):next(function(_saved, err, cx2)
				if err then
					if cx2 then
						cx2:toast("error", L("toast.storePassword"), err)
					end
				else
					ssh.discard_pending(id)
				end
			end)
			pending = nil
		end
		return nil
	end
	if mode == "forget" then
		if login then login.forget(id) end
		ssh.discard_pending(id)
		ssh.clear_askpass(id)
		local name = ssh.secret_name(id)
		if name then
			tern.secrets.set(name, nil):next(function(_saved, err, cx2)
				if err and cx2 then
					cx2:toast("error", L("toast.removePassword"), err)
				end
			end)
		end
		return nil
	end
	if not MODES[mode] or not HOWS[how] then
		return L("ui.window.unknownAction")
	end
	-- Book load, generated config and keychain reads each get their own callback.
	-- Native IO is excluded from Lua time, but still has a wall-time ceiling.
	-- Keep this work outside route.link so its claim is returned promptly.
	diag.log("connect", mode, id, how)
	local stored = {}
	local collect = if type(opts) == "table" then opts.collect else nil
	tern.timer(0, function(resolving)
		if not resolving then return end
		diag.leave(stored.stage)
		local profile, book, ephemeral = store.resolve(id, stored.book)
		if not profile then
			diag.log("connect", "profile not found", id)
			resolving:toast("error", L("toast.openFail"), L("ui.window.profileGone"))
			if collect then collect(resolving, nil) end
			return
		end
		if mode == "forward" and #(profile.localForwards or {}) == 0 and #(profile.remoteForwards or {}) == 0 and #(profile.dynamicForwards or {}) == 0 then
			resolving:toast("info", L("ui.forwardOnly"), L("ui.forwardNeed"))
			return
		end
		local prepared = {}
		mux_prompt.local_launch(resolving, profile, book, mode, function(writing)
			if not writing then return end
			tern.timer(0, function(ready)
				if not ready then return end
				diag.leave(prepared.stage)
				if prepared.err then
					diag.log("connect", "prepare failed:", prepared.err)
					ready:toast("error", L("toast.openFail"), prepared.err)
					if collect then collect(ready, nil) end
					return
				end
				local config, argv = prepared.config, prepared.argv
				local wanted = ssh.password_chain(profile, book)
				diag.log("connect", store.target(profile) .. ":" .. tostring(profile.port), "config", config, "saved passwords wanted", #wanted)
				local function proceed(cx2)
					if #wanted == 0 then
						open_prepared(cx2, profile, mode, argv, how, ephemeral, nil, config, local_upload, opts)
						return
					end
					fill_secrets(cx2, wanted, 1, {}, function(cx3, entries)
						if not cx3 then return end
						if not entries or #entries == 0 then
							cx3:toast("warning", L("toast.askTitle"), L("toast.askBody"))
						end
						open_prepared(cx3, profile, mode, argv, how, ephemeral, entries, config, local_upload, opts)
					end)
				end
				if not prepared.files then
					proceed(ready)
					return
				end
				ssh.write_windows_files(prepared.files, function(write_err, written)
					if not written then return end
					if write_err then
						diag.log("connect", "config write failed:", write_err)
						written:toast("error", L("toast.openFail"), write_err)
						if collect then collect(written, nil) end
						return
					end
					proceed(written)
				end)
			end)
			prepared.files = if tern.runtime.os == "windows" then {} else nil
			prepared.stage = diag.enter("ssh.prepare")
			prepared.config, prepared.argv, prepared.err = ssh.prepare(profile, book, mode, prepared.files)
		end)
	end)
	stored.stage = diag.enter("kv.get book")
	stored.book = tern.kv.get("book")
	return nil
end

local function find_book_pane_on_host(cx, host_id)
	for _, pane in cx.session:panes() do
		if pane.block == "ssh-manager.book" and pane_on_host(cx, pane.pane, host_id) then
			return pane
		end
	end
	return nil
end

local function is_sidebar_available(cx): boolean
	local os_name = tern.runtime and tern.runtime.os
	if os_name == "ios" or os_name == "android" then
		return cx ~= nil
	end
	if not cx or not cx.settings then
		return false
	end
	local ok, tabs = pcall(function() return cx.settings:get("tabs") end)
	if not ok then return false end
	return tostring(tabs or ""):lower() == "vertical"
end

local function open_book_pane(cx, arg)
	if not cx or not cx.hosts or not cx.session then return end
	local current_host = cx.hosts:current()
	if not current_host then return end
	local existing = find_book_pane_on_host(cx, current_host.id)
	if not arg and existing then
		if existing.parked then
			cx.layout:unpark(existing.pane)
		else
			cx.layout:focus(existing.pane)
		end
		send_window_ready(cx, existing.pane)
		return
	end
	local edit_id = if type(arg) == "string" then arg:match("^edit:(.+)$") else nil
	local inspect_id = if type(arg) == "string" then (arg:match("^inspect:(.+)$") or arg:match("^diagnose:(.+)$")) else nil
	if (arg == "quick" or arg == "import" or arg == "export" or arg == "new" or edit_id or inspect_id) and existing then
		if existing.parked then
			cx.layout:unpark(existing.pane)
		else
			cx.layout:focus(existing.pane)
		end
		send_window_ready(cx, existing.pane)
		if edit_id then
			send_pane(cx, existing.pane, "edit-id=" .. edit_id)
		elseif not inspect_id then
			send_pane(cx, existing.pane, arg)
		end
		return
	end
	local pass_arg = if inspect_id then nil else arg
	local args = if pass_arg then { pass_arg } else nil
	local pane = cx:new_block("ssh-manager.book", args, "tab")
	if not pane then
		cx:toast("error", L("toast.book"), L("toast.bookBody"))
		return
	end
	pane_host_map[pane] = current_host.id
	send_window_ready(cx, pane)
	tern.timer(100, function(fresh)
		if fresh then send_window_ready(fresh, pane) end
	end)
end

local function toggle_book_pane(cx)
	if not cx or not cx.hosts or not cx.session then return end
	local current_host = cx.hosts:current()
	if not current_host then return end
	local existing = find_book_pane_on_host(cx, current_host.id)
	if existing and not existing.parked and cx.session:focused() == existing.pane then
		pcall(function() cx.layout:park(existing.pane) end)
		return
	end
	open_book_pane(cx, nil)
end

local function live_count_for_profile(cx, target_host, profile_id): number
	if not cx or not cx.session or type(profile_id) ~= "string" or profile_id == "" then return 0 end
	local is_remote = target_host ~= nil and target_host.kind ~= "local"
	local host_id = if is_remote then target_host.id else nil
	local live_set: { [number]: boolean } = {}
	local ok_p, panes = pcall(function() return cx.session:panes() end)
	if ok_p and type(panes) == "table" then
		for _, p in panes do
			if type(p) == "table" and type(p.pane) == "number" and p.exited == nil and not p.error then
				live_set[p.pane] = true
			end
		end
	end
	local count = 0
	for key, entry in status_panes do
		local pnum = tonumber(key)
		if pnum and live_set[pnum] and type(entry) == "table" and entry.id == profile_id then
			local matches_host = if is_remote
				then (entry.remote ~= nil and entry.remote.hostId == host_id)
				else (entry.remote == nil)
			if matches_host then
				count += 1
			end
		end
	end
	return count
end

local function tunnels_equal(a, b): boolean
	if type(a) ~= "table" or type(b) ~= "table" then return a == b end
	for k, v in a do
		local ov = b[k]
		if type(v) ~= type(ov) then return false end
		if type(v) == "table" then
			if v.status ~= ov.status or (v.error or "") ~= (ov.error or "") then return false end
		elseif v ~= ov then
			return false
		end
	end
	for k in b do
		if a[k] == nil then return false end
	end
	return true
end

local function poll_local_tunnels(cx, force: boolean?)
	if not cx or not cx.hosts or local_tunnel_polling then return end
	local now = tern.now()
	if not force then
		if not sidebar.is_mounted() and not monitor_panel.is_mounted() and next(local_tunnels) == nil and not notifications.tunnels_enabled() then return end
		local gap = if next(local_tunnels) ~= nil then 1000 else 2500
		if now - local_tunnel_poll_at < gap then return end
	end
	local_tunnel_poll_at = now
	local_tunnel_polling = true
	local ok_send, pending_call = pcall(function()
		return cx.hosts:send("local", { rpc = "tunnels" }, { timeout_ms = 5000 })
	end)
	if not ok_send or not pending_call then
		local_tunnel_polling = false
		return
	end
	pending_call:next(function(res, _err, fresh)
		local_tunnel_polling = false
		if not fresh or type(res) ~= "table" or not res.ok then return end
		local next_supported = res.tunnelSupported ~= false
		local next_map = if type(res.tunnels) == "table" then res.tunnels else {}
		local changed = (next_supported ~= local_tunnel_supported) or not tunnels_equal(local_tunnels, next_map)
		local_tunnel_supported = next_supported
		notifications.tunnels(fresh, local_tunnels, next_map, "local", find_book_pane_on_host)
		local_tunnels = next_map
		if changed then
			refresh_panels(fresh)
		end
	end)
end

local function prepare_local_askpass(cx, profile_id, on_done)
	if not cx then return end
	local profile, book = store.resolve(profile_id, store.load())
	if not profile then
		on_done(cx, nil)
		return
	end
	local wanted = ssh.password_chain(profile, book)
	if #wanted == 0 then
		on_done(cx, nil)
		return
	end
	fill_secrets(cx, wanted, 1, {}, function(ready_cx, entries)
		if not ready_cx then return end
		if not entries or #entries == 0 then
			on_done(ready_cx, nil)
			return
		end
		ssh.write_askpass(profile.id, entries, function(ask_path, ask_err, done_cx)
			if not done_cx then return end
			if ask_err then
				done_cx:toast("error", L("toast.password"), ask_err)
				on_done(done_cx, nil)
				return
			end
			on_done(done_cx, ask_path)
		end)
	end)
end

local function trigger_remote_connect(cx, host_id, profile_id, mode, how, local_upload, focused_ssh_pane, anchor)
	if remote_rpc_hosts[host_id] or anchor then
		local h_obj = { id = host_id, kind = "remote" }
		mux_prompt.remote_launch(cx, host_id, {
			id = profile_id,
			mode = mode,
			how = how,
			upload = local_upload or "",
			window = cx:window_key() or "",
		}, function(res, rpc_err, fresh)
			if not fresh then return end
			if type(res) ~= "table" or not res.ok or type(res.launch) ~= "table" then
				local kind = classify_remote_rpc(fresh, host_id, res, rpc_err)
				if kind == "unsupported" and anchor then
					-- A legacy book launch cannot carry a window pane target.
					fresh:toast("error", L("toast.openFail"), L("ui.window.updateRemote"))
				elseif kind == "unsupported" then
					-- Connected but the host half cannot take RPCs: use the book pane path.
					trigger_remote_connect(fresh, host_id, profile_id, mode, how, local_upload, focused_ssh_pane)
				elseif kind == "reconnecting" then
					fresh:toast("info", L("toast.openFail"), L("ui.window.reconnecting"))
				else
					fresh:toast("error", L("toast.openFail"), (type(res) == "table" and res.error) or rpc_err or L("ui.window.remoteTerminal"))
				end
				return
			end
			if anchor and (res.launch.id ~= profile_id or res.launch.mode ~= mode) then
				fresh:toast("error", L("toast.openFail"), L("ui.window.remoteMismatch"))
				return
			end
			open_remote_launch(fresh, nil, res.launch, how, focused_ssh_pane, host_id, anchor)
			ensure_remote_host_synced(fresh, h_obj, true)
		end)
		return
	end
	local existing = find_book_pane_on_host(cx, host_id)
	if existing then
		send_window_ready(cx, existing.pane)
		if mode == "sftp" then
			local val = if local_upload and local_upload ~= "" then (profile_id .. "\t" .. local_upload) else profile_id
			send_pane(cx, existing.pane, "sftp-id=" .. val)
		else
			-- Older remote books only parse `id:how` (shell); keep that form for shell.
			local value = if mode == "shell" then profile_id .. ":" .. how else profile_id .. ":" .. mode .. ":" .. how
			send_pane(cx, existing.pane, "connect-id=" .. value)
		end
		return
	end
	local origin_focus = cx.session:focused()
	local wk = cx:window_key() or ""
	-- Keep args[1] in the `connect:id:mode:how` form older remote books parse;
	-- the window key rides in args[3], which older books ignore.
	local cmd_arg = "connect:" .. profile_id .. ":" .. mode .. ":" .. how
	local upload_arg = if local_upload and local_upload ~= "" then local_upload else ""
	local args = if wk ~= "" then { cmd_arg, upload_arg, "window=" .. wk }
		elseif upload_arg ~= "" then { cmd_arg, upload_arg }
		else { cmd_arg }
	local pane = cx:new_block("ssh-manager.book", args, "tab", { focus = false })
	if pane then
		pane_host_map[pane] = host_id
		if how ~= "tab" and origin_focus and pane_on_host(cx, origin_focus, host_id) then
			pcall(function() cx.layout:focus(origin_focus) end)
		end
		send_window_ready(cx, pane)
	else
		cx:toast("error", L("toast.book"), L("toast.bookBody"))
	end
end

local function launch_on_target_host(cx, target_host, mode, id, how, local_upload, opts)
	if not cx then return end
	if not target_host or target_host.kind == "local" then
		local err = connect(cx, mode, id, how, local_upload, opts)
		if err then cx:toast("error", L("toast.openFail"), err) end
		return
	end
	local focused_ssh = if type(opts) == "table" then opts.focused_pane else nil
	local anchor = if type(opts) == "table" then opts.anchor else nil
	trigger_remote_connect(cx, target_host.id, id, mode, how, local_upload, focused_ssh, anchor)
end

local function refresh_host_book(cx, target_host)
	if not cx then return end
	if not target_host or target_host.kind == "local" then
		refresh_local_book(cx)
	else
		ensure_remote_host_synced(cx, target_host, true)
	end
end

local function toggle_bg_tunnel(cx, target_host, id, on_done)
	if not cx then return end
	local is_remote = target_host ~= nil and target_host.kind ~= "local"
	local host_id = if is_remote then target_host.id else "local"
	local existing_map = if is_remote then remote_tunnels[host_id] else local_tunnels
	local existing = type(existing_map) == "table" and existing_map[id]
	local stopping = type(existing) == "table" and (existing.status == "active" or existing.status == "starting" or existing.status == "reconnecting")
	local function send_toggle(use_cx, askpass)
		use_cx.hosts:send(host_id, {
			rpc = "tunnel_toggle",
			id = id,
			askpass = askpass or "",
		}, { timeout_ms = 30000 }):next(function(res, rpc_err, fresh)
			if not fresh then return end
			local ok_res = type(res) == "table" and res.ok == true
			-- Without an answer the tunnel state is unknown: keep the cached one
			-- and let the sync below refresh it.
			if type(res) == "table" then
				if is_remote then
					remote_tunnels[host_id] = remote_tunnels[host_id] or {}
					remote_tunnels[host_id][id] = res.tunnel
				else
					local_tunnels[id] = res.tunnel
				end
			end
			if ok_res then
				local msg = if type(res.notice) == "string" and res.notice ~= "" then res.notice
					elseif res.running then L("ui.bgTunnelStarting")
					else L("ui.bgTunnelStopped")
				fresh:toast("info", L("ui.bgTunnel"), msg)
			else
				local err_msg = (type(res) == "table" and res.error) or rpc_err or L("ui.window.toggleFailed")
				if is_remote and classify_remote_rpc(fresh, host_id, res, rpc_err) == "reconnecting" then
					fresh:toast("info", L("ui.bgTunnel"), L("ui.window.reconnecting"))
				else
					fresh:toast("error", L("ui.bgTunnel"), err_msg)
				end
			end
			refresh_panels(fresh)
			if is_remote then
				ensure_remote_host_synced(fresh, target_host, true)
			else
				poll_local_tunnels(fresh, true)
			end
			if on_done then on_done(fresh, res) end
		end)
	end
	if not is_remote and not stopping then
		prepare_local_askpass(cx, id, function(done_cx, askpass)
			if done_cx then send_toggle(done_cx, askpass) end
		end)
	else
		send_toggle(cx, nil)
	end
end

local function copy_cmd_for_host(cx, target_host, id, anchor)
	if not cx then return end
	local is_remote = target_host ~= nil and target_host.kind ~= "local"
	if is_remote then
		if remote_rpc_hosts[target_host.id] then
			cx.hosts:send(target_host.id, { rpc = "remote_copy_cmd", id = id }):next(function(res, rpc_err, fresh)
				if not fresh then return end
				if anchor and not connections.resolve(fresh, anchor) then return end
				if type(res) == "table" and res.ok and type(res.command) == "string" and res.command ~= "" then
					fresh:copy(res.command)
					fresh:toast("success", L("ui.copyCmd"), L("ui.copied"))
				else
					local kind = classify_remote_rpc(fresh, target_host.id, res, rpc_err)
					if kind == "unsupported" then
						copy_cmd_for_host(fresh, target_host, id, anchor)
					elseif kind == "reconnecting" then
						fresh:toast("info", L("ui.copyCmd"), L("ui.window.reconnecting"))
					else
						fresh:toast("error", L("toast.openFail"), (type(res) == "table" and res.error) or rpc_err or L("ui.window.profileGone"))
					end
				end
			end)
			return
		end
		local rlist = remote_books[target_host.id]
		if type(rlist) == "table" then
			for _, rp in rlist do
				if rp.id == id then
					local tgt = store.target(rp)
					local cmd = if tonumber(rp.port) and tonumber(rp.port) ~= 22
						then ("ssh -p " .. tostring(rp.port) .. " " .. (if type(rp.user) == "string" and rp.user ~= "" then rp.user .. "@" else "") .. tostring(rp.host or ""))
						else ("ssh " .. tgt)
					cx:copy(cmd)
					cx:toast("success", L("ui.copyCmd"), L("ui.copied"))
					return
				end
			end
		end
		cx:toast("error", L("toast.openFail"), L("ui.window.profileGone"))
		return
	end
	local profile, book = store.resolve(id)
	if not profile then
		cx:toast("error", L("toast.openFail"), L("ui.window.profileGone"))
		return
	end
	local _cfg, argv, err = ssh.prepare(profile, book, "shell")
	if err then
		cx:toast("error", L("toast.openFail"), err)
		return
	end
	cx:copy(ssh.command_line(argv, profile.name))
	cx:toast("success", L("ui.copyCmd"), L("ui.copied"))
end

local function duplicate_for_host(cx, target_host, id)
	if not cx then return end
	if not target_host or target_host.kind == "local" then
		if store.duplicate(id) then refresh_local_book(cx) end
		return
	end
	if remote_rpc_hosts[target_host.id] then
		cx.hosts:send(target_host.id, { rpc = "remote_duplicate", id = id }):next(function(res, rpc_err, fresh)
			if not fresh then return end
			if type(res) == "table" and res.ok then
				ensure_remote_host_synced(fresh, target_host, true)
			elseif classify_remote_rpc(fresh, target_host.id, res, rpc_err) == "reconnecting" then
				fresh:toast("info", "SSH", L("ui.window.reconnecting"))
			else
				fresh:toast("error", "SSH", (type(res) == "table" and res.error) or rpc_err or i18n.t("ui.gone"))
			end
		end)
	end
end

local function delete_for_host(cx, target_host, id)
	if not cx then return end
	if not target_host or target_host.kind == "local" then
		local profile = store.find(store.load(), id)
		local_tunnels[id] = nil
		if cx.hosts then
			pcall(function()
				cx.hosts:send("local", { rpc = "tunnel_toggle", id = id, stopOnly = true })
			end)
		end
		store.delete(id)
		connect(cx, "forget", id, "tab")
		if profile then
			for _, step in profile.loginSteps or {} do
				connect(cx, "forget", ssh.login_secret_id(id, step.id), "tab")
			end
		end
		refresh_local_book(cx)
		cx:toast("info", L("ui.deleted"))
		return
	end
	if remote_rpc_hosts[target_host.id] then
		cx.hosts:send(target_host.id, { rpc = "remote_delete", id = id }):next(function(res, rpc_err, fresh)
			if not fresh then return end
			if type(res) == "table" and res.ok then
				ensure_remote_host_synced(fresh, target_host, true)
				fresh:toast("info", L("ui.deleted"))
			elseif classify_remote_rpc(fresh, target_host.id, res, rpc_err) == "reconnecting" then
				fresh:toast("info", "SSH", L("ui.window.reconnecting"))
			else
				fresh:toast("error", "SSH", (type(res) == "table" and res.error) or rpc_err or i18n.t("ui.gone"))
			end
		end)
	end
end

local function dialog_opts(cx, target_host, extra)
	local opts: { [string]: any } = {
		host = target_host,
		connect = connect,
		launch = launch_on_target_host,
		refresh = refresh_host_book,
		prepareAskpass = prepare_local_askpass,
		copyCmd = copy_cmd_for_host,
		duplicate = duplicate_for_host,
		delete = delete_for_host,
		toggleTunnel = toggle_bg_tunnel,
	}
	if type(extra) == "table" then
		for k, v in extra do opts[k] = v end
	end
	return opts
end

local function open_manager(cx, arg)
	if not cx or not cx.hosts then return end
	local current_host = cx.hosts:current()
	if not arg then
		if is_sidebar_available(cx) then
			sidebar.show(cx)
			if current_host and current_host.kind ~= "local" then
				ensure_remote_host_synced(cx, current_host, true)
			end
		else
			open_book_pane(cx, nil)
		end
		return
	end
	if arg == "export" then
		export_config(cx)
		return
	end
	local is_local = not current_host or current_host.kind == "local"
	local can_modal = is_local or (current_host ~= nil and remote_rpc_hosts[current_host.id] == true)
	if can_modal then
		local edit_id = arg:match("^edit:(.+)$")
		local inspect_id = arg:match("^inspect:(.+)$")
		local diagnose_id = arg:match("^diagnose:(.+)$")
		if edit_id then
			dialogs.open(cx, "edit", edit_id, dialog_opts(cx, current_host))
		elseif inspect_id then
			dialogs.open(cx, "inspect", inspect_id, dialog_opts(cx, current_host, {
				initialTab = 1,
				liveCount = live_count_for_profile(cx, current_host, inspect_id),
			}))
		elseif diagnose_id then
			dialogs.open(cx, "inspect", diagnose_id, dialog_opts(cx, current_host, {
				initialTab = 2,
				liveCount = live_count_for_profile(cx, current_host, diagnose_id),
			}))
		elseif arg == "new" or arg == "quick" or arg == "import" then
			dialogs.open(cx, arg, nil, dialog_opts(cx, current_host))
		else
			open_book_pane(cx, arg)
		end
		return
	end
	open_book_pane(cx, arg)
end

local function prompt_quick(cx)
	quick_connect(cx, launch_on_target_host, open_manager, remote_rpc_hosts, classify_remote_rpc)
end

tern.on("notification_action", function(ev, cx)
	if not ev.pane and notifications.is_tunnel(ev.id) then open_manager(cx, nil) end
end)

local function profile_named(name)
	local book = store.load()
	local profile, err = store.lookup(book, name)
	if err then
		return nil, err
	end
	if profile then
		return profile, nil
	end
	profile = store.find(book, name)
	if profile then
		return profile, nil
	end
	return nil, F("ui.window.noProfile", { name = tostring(name) })
end

-- Registration metadata is copied by Tern, unlike labels computed by render callbacks.
local function localized(register)
	register()
	tern.on("locale", register)
end

i18n.command("cmd.open", {
	id = "open",
	icon = "ssh-manager",
	descriptionKey = "cmd.desc.open",
	run = function(cx)
		open_manager(cx, nil)
	end,
})

i18n.command("ui.window.openBook", {
	id = "book",
	icon = "ssh-manager",
	descriptionKey = "cmd.desc.book",
	run = function(cx)
		open_book_pane(cx, nil)
	end,
})

-- Both plugin halves and other windows can change the book. Keep command labels
-- current without doing disk IO in each palette row's 4 ms availability hook.
local server_commands = {}
local server_command_meta = {}
local visible_servers = {}
local function server_command_description(target_addr: string, group: string): string
	if group ~= "" then
		return F("cmd.desc.serverGrouped", { target = target_addr, group = group })
	end
	return F("cmd.desc.server", { target = target_addr })
end

local function sync_server_commands(book, h)
	-- Only palette fields are needed. store.load normalizes every login step,
	-- forwarding rule and option, and may write migrations back to disk.
	local visible = {}
	local server_group = L("cmd.servers")
	local is_remote = h ~= nil and h.kind ~= "local"
	local host_id = if is_remote then h.id else nil
	local scope = if is_remote then tostring(host_id) .. ":" else "local:"
	local cmd_prefix = if is_remote then "connect-r" .. tostring(host_id):gsub("[^%w_-]", "_") .. "-" else "connect-"
	if type(book) == "table" and type(book.profiles) == "table" then
		for _, profile in book.profiles do
			if type(profile) == "table" and type(profile.id) == "string" and profile.id ~= "" then
				local id = profile.id
				local scoped = scope .. id
				local group = if type(profile.group) == "string" then profile.group else ""
				local name = if type(profile.name) == "string" then profile.name else ""
				local target = {
					user = if type(profile.user) == "string" then profile.user else "",
					host = if type(profile.host) == "string" then profile.host else "",
					port = tonumber(profile.port) or 22,
				}
				local target_addr = store.target(target)
				if target.port == 22 then target_addr ..= ":22" end
				local title = "SSH · "
				if group ~= "" then title ..= group .. " · " end
				if name ~= "" then title ..= name .. " · " end
				title ..= target_addr
				local description = server_command_description(target_addr, group)
				visible[scoped] = title
				server_command_meta[scoped] = { target = target_addr, group = group }
				local registered = server_commands[scoped]
				if not registered or registered.title ~= title or registered.description ~= description then
					local def = {
						id = cmd_prefix .. id,
						title = title,
						description = description,
						icon = "ssh-manager",
						group = server_group,
						available = function() return visible_servers[scoped] ~= nil end,
						run = function(cx)
							if is_remote then
								local cur = cx.hosts:current()
								if cur.id == host_id and remote_books[host_id] ~= nil then
									for _, rp in remote_books[host_id] do
										if rp.id == id then
											trigger_remote_connect(cx, host_id, id, "shell", "tab")
											return
										end
									end
								end
								cx:toast("error", L("toast.openFail"), L("ui.window.profileGone"))
								return
							end
							local err = connect(cx, "shell", id, "tab")
							if err then cx:toast("error", L("toast.openFail"), err) end
						end,
					}
					tern.command(def)
					server_commands[scoped] = def
				elseif registered.group ~= server_group then
					registered.group = server_group
					tern.command(registered)
				end
			end
		end
	end
	-- Tern has no command removal API; unavailable rows are excluded from the
	-- palette, and connect resolves the saved id again if a stale action runs.
	visible_servers = visible
end

ensure_remote_host_synced = function(cx, h, force_refresh: boolean?, min_gap_ms: number?)
	if not cx or not h or h.kind == "local" or h.id == nil then return end
	if remote_rpc_hosts[h.id] and not host_link_up(cx, h.id) then
		-- Tern is reconnecting the host; sync again once it is back.
		return
	end
	local now = tern.now()
	if not force_refresh and remote_books[h.id] ~= nil then
		if not remote_rpc_hosts[h.id] then
			-- A host dropped to the book pane path is re-probed now and then, so
			-- an upgraded or reloaded host half switches back to RPCs.
			local at = rpc_reprobe_at[h.id]
			if not at or now < at then return end
			rpc_reprobe_at[h.id] = now + RPC_REPROBE_MS
		end
		if not sidebar.is_mounted() and not monitor_panel.is_mounted() and next(remote_tunnels[h.id] or {}) == nil and not notifications.tunnels_enabled() then return end
		if host_sync_attempts[h.id] and now - host_sync_attempts[h.id] < 3000 then return end
	else
		local gap = min_gap_ms or (if force_refresh then 300 else 2000)
		if host_sync_attempts[h.id] and now - host_sync_attempts[h.id] < gap then
			return
		end
	end
	host_sync_attempts[h.id] = now
	local target_host_id = h.id
	local target_host_obj = h
	cx.hosts:send(target_host_id, { rpc = "state" }, { timeout_ms = 6000 }):next(function(res, _err, fresh)
		if not fresh then return end
		if type(res) == "table" and res.ok and type(res.profiles) == "table" then
			remote_rpc_hosts[target_host_id] = true
			rpc_reprobe_at[target_host_id] = nil
			remote_books[target_host_id] = res.profiles
			remote_recents[target_host_id] = if type(res.recent) == "table" then res.recent else {}
			local next_tunnels = if type(res.tunnels) == "table" then res.tunnels else {}
			notifications.tunnels(fresh, remote_tunnels[target_host_id], next_tunnels, target_host_id, find_book_pane_on_host)
			remote_tunnels[target_host_id] = next_tunnels
			remote_tunnel_supported[target_host_id] = res.tunnelSupported ~= false
			local prev_active = remote_active[target_host_id]
			local prev_host_book = if type(prev_active) == "table" then prev_active.hostBookPane else nil
			if type(res.active) == "table" then
				remote_active[target_host_id] = {
					active = res.active,
					bookPane = remote_book_panes[target_host_id],
					hostBookPane = prev_host_book,
				}
			end
			reconcile_remote_panes(
				fresh,
				target_host_id,
				remote_book_panes[target_host_id],
				prev_host_book,
				if type(res.active) == "table" then res.active else nil
			)
			local cur = fresh.hosts:current()
			if cur and cur.id == target_host_id then
				sync_server_commands({ profiles = res.profiles }, target_host_obj)
			end
			refresh_panels(fresh)
			return
		end
		if remote_rpc_hosts[target_host_id] then
			-- Keeps the flag while Tern reconnects; clears it when the host is up
			-- but its plugin half does not answer.
			classify_remote_rpc(fresh, target_host_id, res, _err)
		end
		local book = find_book_pane_on_host(fresh, target_host_id)
		if book then
			send_window_ready(fresh, book.pane)
		end
	end)
end

local server_refresh_timer = nil
local function refresh_server_commands(cx)
	server_refresh_timer = tern.timer(1000, refresh_server_commands)
	local h = cx and cx.hosts and cx.hosts:current()
	connections.update(cx, h)
	if cx and (next(remote_tunnels) or (h and h.kind ~= "local" and next(local_tunnels))) and notifications.tunnels_enabled() then
		if h and h.kind ~= "local" and next(local_tunnels) then poll_local_tunnels(cx, false) end
		for host_id, tracked in remote_tunnels do
			if next(tracked) and (not h or h.id ~= host_id) and remote_rpc_hosts[host_id] then
				ensure_remote_host_synced(cx, { kind = "remote", id = host_id }, false)
			end
		end
	end
	if h and h.kind ~= "local" then
		if remote_books[h.id] == nil then
			ensure_remote_host_synced(cx, h, false)
			sync_server_commands({ profiles = {} }, h)
			refresh_panels(cx)
			return
		end
		ensure_remote_host_synced(cx, h, false)
		sync_server_commands({ profiles = remote_books[h.id] }, h)
		refresh_panels(cx)
		return
	end
	poll_local_tunnels(cx, false)
	local slot = {}
	tern.timer(0, function(fresh)
		diag.leave(slot.stage)
		sync_server_commands(slot.book, h)
		cached_local_book = slot.book
		if fresh then refresh_panels(fresh) end
	end)
	slot.stage = diag.enter("palette kv.get book")
	slot.book = tern.kv.get("book")
end
server_refresh_timer = tern.timer(0, refresh_server_commands)

local function announce_all_books(cx)
	if not cx then return end
	for _, p in cx.session:panes() do
		if p.block == "ssh-manager.book" or p.block == "ssh-manager.files" then
			send_window_ready(cx, p.pane)
		end
	end
end

tern.on("pane_created", function(ev, cx)
	if type(ev) == "table" and ev.pane and cx then
		local cur = cx.hosts:current()
		if cur and cur.id and not pane_host_map[ev.pane] then
			pane_host_map[ev.pane] = cur.id
		end
		send_window_ready(cx, ev.pane)
		monitor_panel.update(cx)
		tern.timer(80, function(fresh)
			if fresh then
				send_window_ready(fresh, ev.pane)
				monitor_panel.update(fresh)
			end
		end)
	end
end)

local function notify_sftp_for_shell_dir(cx, ssh_pane, entry, dir, from_focus_switch)
	if not cx or not cx.session or type(entry) ~= "table" or entry.mode ~= "shell" then return end
	local is_local_shell = entry.remote == nil
	local shell_host = if is_local_shell then host_of_pane(cx, ssh_pane) else nil
	local shell_host_id = if entry.remote then entry.remote.hostId else (shell_host and shell_host.id or nil)
	local ok_panes, panes = pcall(function() return cx.session:panes() end)
	if not ok_panes or type(panes) ~= "table" then return end
	local shell_tab = cx.session:tab_of(ssh_pane)
	local payload_cache = nil
	for _, p in panes do
		if type(p) ~= "table" or p.block ~= "ssh-manager.files" or p.parked or p.exited ~= nil or p.error then continue end
		local same_host = if is_local_shell
			then (not shell_host_id or pane_on_host(cx, p.pane, shell_host_id))
			else (shell_host_id ~= nil and pane_on_host(cx, p.pane, shell_host_id))
		if not same_host then continue end
		local meta = sftp_panes[p.pane]
		if meta then
			if meta.id ~= entry.id or meta.followMode == "off" then continue end
			if meta.followMode == "pin" then
				if meta.pinnedPane ~= ssh_pane then continue end
			else
				local same_tab, _, best_same, best_any = collect_matching_shell_panes(cx, entry.id, shell_host_id, is_local_shell, p.tab, meta.coveredPane)
				if #same_tab > 0 then
					if p.tab ~= shell_tab and meta.coveredPane ~= ssh_pane then continue end
					if best_same and best_same.pane ~= ssh_pane then continue end
				elseif best_any and best_any.pane ~= ssh_pane then
					continue
				end
				if from_focus_switch and meta.lastSourcePane == ssh_pane then
					continue
				end
			end
			meta.lastSourcePane = ssh_pane
		else
			local same_tab, _, best_same, best_any = collect_matching_shell_panes(cx, entry.id, shell_host_id, is_local_shell, p.tab)
			if #same_tab > 0 then
				if p.tab ~= shell_tab then continue end
				if best_same and best_same.pane ~= ssh_pane then continue end
			elseif best_any and best_any.pane ~= ssh_pane then
				continue
			end
		end
		if not payload_cache then
			payload_cache = "follow-dir=" .. ssh.encode_url_payload({
				id = entry.id,
				dir = dir or "",
				pane = ssh_pane,
				fromFocus = from_focus_switch == true,
			})
		end
		send_pane(cx, p.pane, payload_cache)
	end
end

tern.on("cwd", function(ev, cx)
	if type(ev) ~= "table" or ev.pane == nil or type(ev.path) ~= "string" then return end
	local entry = status_panes[tostring(ev.pane)]
	if type(entry) ~= "table" or entry.mode ~= "shell" then return end
	local p = ev.path
	if p:sub(1, 1) ~= "/" or p:find("[%z\r\n%c]") then return end
	local lcwd = if type(entry.launchCwd) == "string" and entry.launchCwd ~= ""
		then entry.launchCwd
		elseif not entry.remote then (ssh.home() or "")
		else ""
	if p == lcwd and entry.sawOsc7 ~= true then
		return
	end
	entry.sawOsc7 = true
	entry.lastOsc7At = tern.now()
	if entry.remoteCwd == p then return end
	entry.remoteCwd = p
	if cx then
		notify_sftp_for_shell_dir(cx, ev.pane, entry, p, false)
	end
end)

tern.on("title", function(ev, cx)
	if type(ev) ~= "table" or ev.pane == nil or type(ev.title) ~= "string" then return end
	local entry = status_panes[tostring(ev.pane)]
	if type(entry) ~= "table" or entry.mode ~= "shell" then return end
	if entry.lastRawTitle == ev.title then return end
	entry.lastRawTitle = ev.title
	if entry.sawOsc7 and type(entry.lastOsc7At) == "number" and (tern.now() - entry.lastOsc7At) < 250 then
		return
	end
	local parsed = parse_remote_dir_from_title(ev.title, entry.user)
	if not parsed or entry.remoteCwd == parsed then return end
	entry.remoteCwd = parsed
	if cx then
		notify_sftp_for_shell_dir(cx, ev.pane, entry, parsed, false)
	end
end)

tern.on("focus", function(ev, cx)
	if type(ev) == "table" and ev.pane and cx then
		connections.update(cx)
		send_window_ready(cx, ev.pane)
		local entry = status_panes[tostring(ev.pane)]
		if type(entry) == "table" and entry.mode == "shell" then
			focus_seq += 1
			entry.focusSeq = focus_seq
			if entry.remoteCwd == nil then
				local pinfo = cx.session:pane(ev.pane)
				local initial = extract_pane_remote_dir(pinfo, entry)
				if initial and initial ~= "" then
					entry.remoteCwd = initial
				end
			end
			notify_sftp_for_shell_dir(cx, ev.pane, entry, entry.remoteCwd or "", true)
		end
		local h = host_of_pane(cx, ev.pane)
		if h and h.kind ~= "local" then
			if remote_books[h.id] == nil then
				ensure_remote_host_synced(cx, h, false)
			elseif status_panes[tostring(ev.pane)] == nil then
				local cached = remote_active[h.id]
				reconcile_remote_panes(
					cx,
					h.id,
					(cached and cached.bookPane) or remote_book_panes[h.id],
					cached and cached.hostBookPane or nil,
					cached and cached.active or nil
				)
				if status_panes[tostring(ev.pane)] == nil then
					ensure_remote_host_synced(cx, h, true, 5000)
				end
			end
		elseif h and h.kind == "local" and status_panes[tostring(ev.pane)] == nil then
			maybe_hydrate_local_panes(2000)
		end
		refresh_panels(cx)
	end
end)

tern.timer(0, announce_all_books)
tern.timer(80, announce_all_books)
tern.timer(450, announce_all_books)
tern.timer(60, function() maybe_hydrate_local_panes(0) end)
tern.timer(600, function() maybe_hydrate_local_panes(0) end)

-- The preset binds Ctrl+Shift+E to Show/hide files. Plugin `keys` lose
-- that contest; a user keybind replaces the preset. `window_start` does
-- not run again on reload, so the timer covers the window already open.
-- The previous default was persisted as a user override. Migrate it once
-- so users can still explicitly choose the open-only command afterwards.
local function is_old_ssh_binding(bound): boolean
	if type(bound) == "string" then
		return bound == "plugin.ssh-manager.open" or bound == "plugin.ssh-manager-ui.sidebar"
	end
	if type(bound) == "table" and #bound == 1 and type(bound[1]) == "string" then
		return bound[1] == "plugin.ssh-manager.open" or bound[1] == "plugin.ssh-manager-ui.sidebar"
	end
	return false
end

local function claim_shortcut(cx)
	if not cx or not cx.settings then
		return
	end
	if tern.kv.get("sidebar_shortcut_migrated") then
		return
	end
	local ok, binds = pcall(function() return cx.settings:keybinds() end)
	if not ok or type(binds) ~= "table" then return end
	local chord = "ctrl+shift+e"
	local bound = binds[chord]
	if bound == nil or is_old_ssh_binding(bound) then
		local ok_bind = pcall(function() cx.settings:bind(chord, "plugin.ssh-manager.sidebar") end)
		if not ok_bind then return end
	end
	tern.kv.set("sidebar_shortcut_migrated", true)
end

tern.timer(1, claim_shortcut)

-- Saved-password connections cannot ask yes/no in the terminal: OpenSSH
-- delivers the host-key question to the askpass helper. The helper writes
-- askpass/hostkey-<nonce>.req; this picker is Tern's own overlay on the
-- focused pane. Each question has its own pair of files, so two connections
-- authenticating at once are asked one after the other. Restart replays a
-- launcher without the plugin, so the watch never depends on a launch:
-- it polls fast while one authenticates and slowly otherwise.
local hostkey_asking = false
local hostkey_nonce = ""
local hostkey_dir = tern.plugin.data .. "/askpass"
-- A picker closed without a choice (a click into the new pane, a focus change)
-- is asked once more; only a second dismissal answers no.
local hostkey_dismissed = {}
local remote_hostkey_queue = {}
local drain_remote_hostkey

local function release_hostkey_watch()
	hostkey_asking = false
	if drain_remote_hostkey then
		tern.timer(0, drain_remote_hostkey)
	end
end

local function parse_changed_hostkey(prompt: string)
	if type(prompt) ~= "string" or prompt:sub(1, 17) ~= "CHANGED_HOST_KEY\n" then
		return nil
	end
	local fields: { [string]: string } = {}
	for line in (prompt:sub(18) .. "\n"):gmatch("([^\n]*)\n") do
		local k, v = line:match("^([a-z_]+)=(.*)$")
		if k then
			fields[k] = v
		else
			break
		end
	end
	local new_fp = fields.new_fingerprint or ""
	if not new_fp:match("^SHA256:[A-Za-z0-9%+/=]+$") then
		return nil
	end
	return {
		host = fields.host or "",
		knownHosts = fields.known_hosts or "",
		offendingLines = fields.offending_lines or "",
		oldType = fields.old_type or "",
		oldFp = fields.old_fingerprint or "",
		newType = fields.new_type or "",
		newFp = new_fp,
	}
end

local function ask_hostkey(cx, text, ans, nonce, on_answer)
	local nl = type(text) == "string" and text:find("\n", 1, true)
	local prompt = nl and text:sub(nl + 1)
	if not nl or text:sub(1, nl - 1) ~= nonce then
		if on_answer then on_answer("no") end
		return
	end
	local changed = parse_changed_hostkey(prompt)
	if not changed and not (prompt:find("continue connecting", 1, true) or prompt:find("fingerprint", 1, true)) then
		if on_answer then on_answer("no") end
		return
	end
	hostkey_asking = true
	hostkey_nonce = nonce
	diag.log("hostkey", if changed then "asking-changed" else "asking", nonce)
	local pick_opts
	local expected_accept = "yes"
	if changed then
		expected_accept = "replace " .. changed.newFp
		local old_display = if changed.oldType ~= "" and changed.oldFp ~= ""
			then (changed.oldType .. " " .. changed.oldFp)
			elseif changed.oldFp ~= "" then changed.oldFp
			else ""
		local new_display = if changed.newType ~= ""
			then (changed.newType .. " " .. changed.newFp)
			else changed.newFp
		local loc = if changed.offendingLines ~= ""
			then F("ui.window.knownLine", { line = changed.offendingLines })
			else "known_hosts"
		pick_opts = {
			placeholder = if changed.host ~= "" then F("pick.changedPlaceholder", { host = changed.host }) else L("pick.changedPlaceholderBare"),
			icon = "terminal",
			action = L("pick.action"),
			items = {
				{
					group = F("pick.changedGroup", { loc = loc }),
					label = L("pick.changedNo"),
					detail = if old_display ~= "" then F("pick.changedOld", { fp = old_display }) else L("pick.changedWarn"),
					answer = "no",
					current = true,
				},
				{
					label = L("pick.changedYes"),
					detail = F("pick.changedNew", { fp = new_display }),
					icon = "refresh",
					answer = expected_accept,
				},
			},
		}
	else
		local raw = prompt:match("host '([^']+)'")
		local host = raw and (raw:match("^([^ ]+)") or raw)
		local key_type, fp = prompt:match("([%w%-]+) key fingerprint is ([^\n]+)")
		local fingerprint = if key_type and fp then (key_type .. " " .. fp) else (prompt:match("fingerprint is ([^\n]+)") or L("pick.unknownFp"))
		pick_opts = {
			placeholder = if host then F("pick.placeholder", { host = host }) else L("pick.placeholderBare"),
			icon = "terminal",
			action = L("pick.action"),
			items = {
				{ label = L("pick.no"), detail = fingerprint, answer = "no", current = true },
				{ label = L("pick.yes"), detail = L("pick.yesDetail"), answer = "yes" },
			},
		}
	end
	local picked = pcall(function()
		cx:pick(pick_opts):next(function(item, err, _fresh)
			if hostkey_nonce ~= nonce then release_hostkey_watch(); return end
			if type(item) ~= "table" then
				local times = (hostkey_dismissed[nonce] or 0) + 1
				hostkey_dismissed[nonce] = times
				diag.log("hostkey", "dismissed", nonce, "times", times, if err then "error " .. tostring(err) else "")
				if times < 2 then
					-- Leave the request unanswered; the watch asks again.
					tern.timer(0, release_hostkey_watch)
					if on_answer then on_answer("retry") end
					return
				end
			end
			hostkey_dismissed[nonce] = nil
			local answer = if type(item) == "table" and item.answer == expected_accept then expected_accept else "no"
			diag.log("hostkey", "answered", nonce, answer)
			-- The write is the slow call; release the watch in its own callback.
			tern.timer(0, release_hostkey_watch)
			if on_answer then
				on_answer(answer)
			elseif ans then
				pcall(tern.fs.write, ans, nonce .. " " .. answer)
			end
		end)
	end)
	if not picked then
		diag.log("hostkey", "picker failed; answering no", nonce)
		tern.timer(0, release_hostkey_watch)
		if on_answer then
			on_answer("no")
		elseif ans then
			pcall(tern.fs.write, ans, nonce .. " no")
		end
	end
end

local function deliver_remote_hostkey_answer(cx, origin_pane, host_id, nonce, answer, use_rpc)
	if (use_rpc or (not origin_pane and host_id and remote_rpc_hosts[host_id])) and host_id and cx and cx.hosts then
		local function send_answer(send_cx, attempt)
			send_cx.hosts:send(host_id, { rpc = "answer_hostkey", nonce = nonce, answer = answer }, { timeout_ms = 5000 }):next(function(res, err, fresh)
				if type(res) == "table" and res.ok then return end
				diag.log("hostkey", "answer_hostkey failed", nonce, attempt, err or "")
				if attempt < 3 and res == nil then
					-- Transport failure: retry. The host keeps the prompt until answered.
					tern.timer(500 * attempt, function(next_cx)
						if next_cx and next_cx.hosts then send_answer(next_cx, attempt + 1) end
					end)
				elseif fresh then
					fresh:toast("error", L("ui.window.hostKey"), err or L("ui.window.answerFailed"))
				end
			end)
		end
		send_answer(cx, 1)
		return
	end
	local target_pane = nil
	if origin_pane and cx.session:pane(origin_pane) then
		target_pane = origin_pane
	elseif host_id then
		local book = find_book_pane_on_host(cx, host_id)
		if book then
			target_pane = book.pane
		else
			for _, p in cx.session:panes() do
				if p.block == "ssh-manager.files" and pane_on_host(cx, p.pane, host_id) then
					target_pane = p.pane
					break
				end
			end
		end
	end
	if not target_pane and host_id and cx.hosts:current().id == host_id then
		local created = cx:new_block("ssh-manager.book", nil, "tab", { focus = false })
		if created then
			pane_host_map[created] = host_id
			send_window_ready(cx, created)
			target_pane = created
		end
	end
	if target_pane then
		send_pane(cx, target_pane, "hostkey-ans=" .. nonce .. ":" .. answer)
	end
end

drain_remote_hostkey = function(cx)
	if not cx or hostkey_asking or #remote_hostkey_queue == 0 then return end
	local item = table.remove(remote_hostkey_queue, 1)
	ask_hostkey(cx, item.text, nil, item.nonce, function(answer)
		if answer == "retry" then
			table.insert(remote_hostkey_queue, 1, item)
			tern.timer(150, drain_remote_hostkey)
			return
		end
		tern.timer(0, function(fresh)
			if fresh then
				deliver_remote_hostkey_answer(fresh, item.originPane, item.hostId, item.nonce, answer, item.useRpc)
			end
		end)
	end)
end

local function has_sftp_pane(cx)
	if not cx or not cx.session then return false end
	local ok, panes = pcall(function() return cx.session:panes() end)
	if not ok or type(panes) ~= "table" then return false end
	for _, p in panes do
		if p.block == "ssh-manager.files" then
			return true
		end
	end
	return false
end

local function poll_remote_rpc_auth(cx)
	if not cx or not cx.hosts then return end
	for host_id, is_rpc in remote_rpc_hosts do
		if is_rpc and not remote_auth_polling[host_id] and host_link_up(cx, host_id) and not find_book_pane_on_host(cx, host_id) then
			remote_auth_polling[host_id] = true
			cx.hosts:send(host_id, { rpc = "poll_remote_auth", window = cx:window_key() or "" }, { timeout_ms = 5000 }):next(function(res, _err, fresh)
				remote_auth_polling[host_id] = nil
				if not fresh or type(res) ~= "table" or not res.ok then return end
				if type(res.ready) == "table" then
					for _, tok in res.ready do
						if type(tok) == "string" and tok ~= "" then
							auth.ready(tok, fresh)
						end
					end
				end
				if type(res.hostkeys) == "table" then
					local queued = false
					for _, req in res.hostkeys do
						if type(req) == "table" and type(req.nonce) == "string" and type(req.text) == "string" then
							local exists = (hostkey_asking and hostkey_nonce == req.nonce)
							if not exists then
								for _, item in remote_hostkey_queue do
									if item.nonce == req.nonce then exists = true; break end
								end
							end
							if not exists then
								table.insert(remote_hostkey_queue, {
									nonce = req.nonce,
									text = req.text,
									originPane = nil,
									hostId = host_id,
									useRpc = true,
								})
								queued = true
							end
						end
					end
					if queued then
						tern.timer(0, drain_remote_hostkey)
					end
				end
			end)
		end
	end
end

-- Each disk call gets a callback of its own.
local hostkey_timer = nil
local hostkey_wake_until = 0
local function watch_hostkeys(cx)
	diag.beat = tern.now()
	local authenticating = auth.authenticating()
	local woke = tern.now() < hostkey_wake_until
	hostkey_timer = tern.timer(if authenticating or woke then 200 else 1000, watch_hostkeys)
	-- No authenticating SSH launch, wake signal, or SFTP pane means no helper can be waiting for an answer.
	if hostkey_asking or (not authenticating and not woke and not has_sftp_pane(cx)) then return end
	poll_remote_rpc_auth(cx)
	local listing = {}
	tern.timer(0, function(cx)
		if not cx or hostkey_asking or not listing.ok or type(listing.names) ~= "table" then return end
		local present = {}
		for _, name in listing.names do present[name] = true end
		local nonce = nil
		for _, name in listing.names do
			local id = name:match("^hostkey%-(%x+)%.req$")
			if id and not present["hostkey-" .. id .. ".ans"] then nonce = id; break end
		end
		if not nonce then
			if not auth.authenticating() then
				hostkey_wake_until = 0
			end
			return
		end
		local slot = {}
		tern.timer(0, function(asking)
			if not asking or hostkey_asking or not slot.ok then return end
			ask_hostkey(asking, slot.text, hostkey_dir .. "/hostkey-" .. nonce .. ".ans", nonce)
		end)
		slot.ok, slot.text = pcall(tern.fs.read, hostkey_dir .. "/hostkey-" .. nonce .. ".req", 8192)
	end)
	listing.ok, listing.names = pcall(tern.fs.list, hostkey_dir)
end
hostkey_timer = tern.timer(0, watch_hostkeys)

i18n.command("ui.window.verifyKey", {
	id = "SSH_MANAGER_HOSTKEY_WAKE",
	icon = "ssh-manager",
	descriptionKey = "cmd.desc.verifyKey",
	available = function() return false end,
	run = function(_cx)
		hostkey_wake_until = tern.now() + 60000
		if hostkey_timer then hostkey_timer:cancel() end
		hostkey_timer = tern.timer(0, watch_hostkeys)
	end,
})

tern.on("window_start", function(cx)
	claim_shortcut(cx)
	if server_refresh_timer then server_refresh_timer:cancel() end
	server_refresh_timer = tern.timer(0, refresh_server_commands)
	if hostkey_timer then hostkey_timer:cancel() end
	hostkey_timer = tern.timer(0, watch_hostkeys)
	announce_all_books(cx)
	maybe_hydrate_local_panes(0)
	tern.timer(600, function() maybe_hydrate_local_panes(0) end)
	tern.timer(0, function(fresh) refresh_panels(fresh) end)
end)

-- Commands are not timers: diagnostics remain available while the timer hook
-- is temporarily paused. The host's log is one small file.
i18n.command("cmd.diag", {
	id = "diagnostics",
	icon = "ssh-manager",
	descriptionKey = "cmd.desc.diag",
	run = function(cx)
		local ok, host = pcall(tern.fs.read, diag.host_log_path(), 65536)
		local body = if ok and type(host) == "string" then host else "(no host log yet)"
		local ok_prev, prev_host = pcall(tern.fs.read, diag.prev_host_log_path(), 32768)
		if ok_prev and type(prev_host) == "string" and prev_host ~= "" then
			body ..= "\n\n== host (prev)\n" .. prev_host
		end
		cx:copy(diag.report(body))
		cx:toast("info", L("toast.diag"), L("toast.diagBody"))
	end,
})

i18n.command("ui.window.new", {
	id = "new",
	icon = "plus",
	descriptionKey = "cmd.desc.new",
	run = function(cx)
		open_manager(cx, "new")
	end,
})

i18n.command("cmd.quick", {
	id = "quick",
	icon = "ssh-manager",
	descriptionKey = "cmd.desc.quick",
	run = prompt_quick,
})

i18n.command("ui.window.quickSave", {
	id = "quick-form",
	icon = "ssh-manager",
	descriptionKey = "cmd.desc.quickSave",
	run = function(cx)
		open_manager(cx, "quick")
	end,
})

i18n.command("cmd.import", {
	id = "import",
	icon = "file",
	descriptionKey = "cmd.desc.import",
	run = function(cx)
		open_manager(cx, "import")
	end,
})

export_config = function(cx)
	local h = cx and cx.hosts and cx.hosts:current()
	if h and h.kind ~= "local" then
		if remote_rpc_hosts[h.id] then
			cx.hosts:send(h.id, { rpc = "export_config" }):next(function(res, rpc_err, fresh)
				if not fresh then return end
				if type(res) ~= "table" or not res.ok then
					fresh:toast("error", L("ui.export"), (type(res) == "table" and res.error) or rpc_err or L("ui.window.exportFailed"))
					return
				end
				if not res.text or res.text == "" or (tonumber(res.count) or 0) == 0 then
					fresh:toast("info", L("ui.export"), L("ui.exportEmpty"))
					return
				end
				fresh:copy(res.text)
				fresh:toast("success", L("ui.export"), F("ui.exported", { n = res.count }))
			end)
			return
		end
		open_book_pane(cx, "export")
		return
	end
	local text, count = ssh.export_config(store.load())
	if not text or count == 0 then
		cx:toast("info", L("ui.export"), L("ui.exportEmpty"))
		return
	end
	cx:copy(text)
	cx:toast("success", L("ui.export"), F("ui.exported", { n = count }))
end

i18n.command("cmd.export", {
	id = "export",
	icon = "copy",
	descriptionKey = "cmd.desc.export",
	run = export_config,
})

-- Carry the whole selection through authentication to the exact block being
-- opened. Polling for the next files pane can race another server's launch.
local function pick_server_sftp(cx, upload, target_host)
	local has_uploads = upload ~= nil

	local h = target_host or cx.hosts:current()
	local is_remote = h.kind ~= "local"
	local profiles = nil
	if is_remote then
		profiles = remote_books[h.id]
		if not profiles then
			if cx.hosts:current().id == h.id then
				open_manager(cx, nil)
			end
			cx:toast("info", L("ui.window.remoteOpened"), L("ui.window.remoteSftp"))
			return
		end
	else
		profiles = store.profiles(store.load())
	end
	if not profiles or #profiles == 0 then
		cx:toast("info", L("ui.window.noServers"), L("ui.window.createFirst"))
		return
	end
	local items = {}
	for _, p in profiles do
		table.insert(items, {
			label = if p.name and p.name ~= "" then p.name else store.target(p),
			detail = store.target(p) .. ":" .. tostring(p.port or 22),
			group = if p.group and p.group ~= "" then p.group else nil,
			icon = "folder",
			id = p.id,
		})
	end
	cx:pick({
		placeholder = if has_uploads then L("ui.window.uploadServer") else L("ui.window.sftpServer"),
		icon = "folder",
		action = if has_uploads then L("sftp.upload") else L("ui.window.openSftp"),
		items = items,
	}):next(function(item, _err, fresh)
		if not fresh or type(item) ~= "table" or type(item.id) ~= "string" then return end
		if is_remote then
			trigger_remote_connect(fresh, h.id, item.id, "sftp", "beside", upload)
			return
		end
		local err = connect(fresh, "sftp", item.id, "beside", upload)
		if err then
			fresh:toast("error", L("toast.openFail"), err)
		end
	end)
end

i18n.command("cmd.sftpPick", {
	id = "sftp-pick",
	icon = "sftp-files",
	descriptionKey = "cmd.desc.sftpPick",
	run = function(cx)
		pick_server_sftp(cx, nil)
	end,
})

local function focused_block_pane(cx, kind: string): number?
	if not cx or not cx.session then return nil end
	local pane = cx.session:focused()
	if not pane then return nil end
	local info = cx.session:pane(pane)
	if info and info.block == kind and info.exited == nil and not info.error then
		return pane
	end
	return nil
end

-- Block-scoped commands (Tern 1.0.2+): shown in the palette and customizable in
-- Settings › Keyboard for each block without conflicting with built-in pane keys.
-- `available` preserves the same scoping on older Tern releases that ignore `block`.
i18n.command("cmd.book.new", {
	id = "book-new",
	icon = "plus",
	block = "ssh-manager.book",
	descriptionKey = "cmd.desc.bookNew",
	available = function(cx) return focused_block_pane(cx, "ssh-manager.book") ~= nil end,
	run = function(cx)
		local pane = focused_block_pane(cx, "ssh-manager.book")
		if pane then send_pane(cx, pane, "new") end
	end,
})

i18n.command("cmd.book.quick", {
	id = "book-quick",
	icon = "ssh-manager",
	block = "ssh-manager.book",
	descriptionKey = "cmd.desc.bookQuick",
	available = function(cx) return focused_block_pane(cx, "ssh-manager.book") ~= nil end,
	run = function(cx)
		local pane = focused_block_pane(cx, "ssh-manager.book")
		if pane then send_pane(cx, pane, "quick") end
	end,
})

i18n.command("cmd.book.refresh", {
	id = "book-refresh",
	icon = "ssh-manager",
	block = "ssh-manager.book",
	descriptionKey = "cmd.desc.bookRefresh",
	available = function(cx) return focused_block_pane(cx, "ssh-manager.book") ~= nil end,
	run = function(cx)
		local pane = focused_block_pane(cx, "ssh-manager.book")
		if not pane then return end
		local h = host_of_pane(cx, pane)
		if not h or h.kind == "local" then
			refresh_local_book(cx)
		else
			send_pane(cx, pane, "refresh-book")
			ensure_remote_host_synced(cx, h, true)
		end
	end,
})

i18n.command("cmd.files.refresh", {
	id = "files-refresh",
	icon = "sftp-files",
	block = "ssh-manager.files",
	descriptionKey = "cmd.desc.filesRefresh",
	available = function(cx) return focused_block_pane(cx, "ssh-manager.files") ~= nil end,
	run = function(cx)
		local pane = focused_block_pane(cx, "ssh-manager.files")
		if pane then send_pane(cx, pane, "refresh") end
	end,
})

i18n.command("cmd.files.mkdir", {
	id = "files-mkdir",
	icon = "sftp-files",
	block = "ssh-manager.files",
	descriptionKey = "cmd.desc.filesMkdir",
	available = function(cx) return focused_block_pane(cx, "ssh-manager.files") ~= nil end,
	run = function(cx)
		local pane = focused_block_pane(cx, "ssh-manager.files")
		if pane then send_pane(cx, pane, "mkdir") end
	end,
})

i18n.command("cmd.files.upload", {
	id = "files-upload",
	icon = "sftp-files",
	block = "ssh-manager.files",
	descriptionKey = "cmd.desc.filesUpload",
	available = function(cx) return focused_block_pane(cx, "ssh-manager.files") ~= nil end,
	run = function(cx)
		local pane = focused_block_pane(cx, "ssh-manager.files")
		if pane then send_pane(cx, pane, "upload") end
	end,
})

i18n.command("cmd.files.filter", {
	id = "files-filter",
	icon = "sftp-files",
	block = "ssh-manager.files",
	descriptionKey = "cmd.desc.filesFilter",
	available = function(cx) return focused_block_pane(cx, "ssh-manager.files") ~= nil end,
	run = function(cx)
		local pane = focused_block_pane(cx, "ssh-manager.files")
		if pane then send_pane(cx, pane, "toggle-filter") end
	end,
})

local function focused_profile(cx)
	local pane = cx.session:focused()
	if not pane then
		return nil, nil, nil
	end
	local info = cx.session:pane(pane)
	-- OpenSSH may be wrapped by cmd.exe or a local shell; ownership is the
	-- recorded connection context, not the wrapper executable's display name.
	if not info or (info.kind ~= "terminal" and info.kind ~= "agent") or info.exited ~= nil or info.error then
		return nil, nil, nil
	end
	local context = status_panes[tostring(pane)]
	if type(context) ~= "table" or type(context.id) ~= "string" or context.id == "" or not MODES[context.mode] then
		return nil, nil, nil
	end
	return context.id, context, pane
end

open_remote_launch = function(cx, source_pane, launch, how_override, focused_ssh_pane, explicit_host_id, anchor, collect)
	if type(launch) ~= "table" then return end
	local host = if source_pane then host_of_pane(cx, source_pane) else nil
	local host_id = explicit_host_id or (if host and host.id then host.id else cx.hosts:current().id)
	local how = if how_override and HOWS[how_override] then how_override else (if HOWS[launch.how] then launch.how else "tab")
	local mode = launch.mode
	if not MODES[mode] then return end
	local default_path = if type(launch.initialPath) == "string" and launch.initialPath ~= ""
		then launch.initialPath
		elseif type(launch.defaultPath) == "string" then launch.defaultPath
		else ""
	local profile = {
		id = tostring(launch.id or ""),
		name = tostring(launch.name or ""),
		host = tostring(launch.host or launch.target or ""),
		user = tostring(launch.user or ""),
		port = tonumber(launch.port) or 22,
		color = tostring(launch.color or ""),
		defaultPath = default_path,
		osc7Hook = launch.osc7Hook == true,
		loginTimeout = tonumber(launch.loginTimeout) or 30,
		loginSteps = if type(launch.loginSteps) == "table" then launch.loginSteps else {},
	}
	if mode == "sftp" then
		if anchor and not connections.can_open(cx, anchor, profile.id, host_id) then return end
		local alias = if type(launch.alias) == "string" and launch.alias ~= "" then launch.alias else ssh.alias(profile)
		local placement, block_opts, initial_dir, chosen_ssh_pane = sftp_launch(cx, profile, how, host_id, false, focused_ssh_pane, anchor)
		local args = {
			profile.id,
			profile.name,
			tostring(launch.config or ""),
			alias,
			tostring(launch.askpass or ""),
			initial_dir,
			tostring(launch.upload or ""),
			tostring(chosen_ssh_pane or ""),
		}
		local sftp_pane, covered = place_files(cx, args, placement, block_opts)
		if sftp_pane then
			sftp_panes[sftp_pane] = {
				id = profile.id,
				hostId = host_id,
				isLocal = false,
				coveredPane = covered,
				followMode = "auto",
				pinnedPane = nil,
				lastSourcePane = chosen_ssh_pane,
			}
		else
			cx:toast("error", L("ui.window.sftpUnavailable"))
		end
		return
	end
	local command = tostring(launch.command or "")
	if command == "" then
		cx:toast("error", L("toast.openFail"), L("ui.window.noCommand"))
		if collect then collect(cx, nil) end
		return
	end
	local opts = { command = command }
	if type(launch.cwd) == "string" and launch.cwd ~= "" then
		opts.cwd = launch.cwd
	end
	local token = if type(launch.token) == "string" and launch.token ~= "" then launch.token else nil
	local authentication = auth.begin(launch.hasAskpass == true, token)
	local target = tostring(launch.target or store.target(profile))
	local remote_ctx = {
		hostId = host_id,
		bookPane = source_pane,
		profile = profile,
		target = target,
		ephemeral = launch.ephemeral == true,
		command = command,
		cwd = opts.cwd,
		sftpConfig = tostring(launch.sftpConfig or ""),
		alias = if type(launch.alias) == "string" and launch.alias ~= "" then launch.alias else ssh.alias(profile),
		askpass = tostring(launch.askpass or ""),
		hasAskpass = launch.hasAskpass == true,
	}
	local spec = {
		host_id = host_id,
		is_local = false,
		anchor = anchor,
		opts = opts,
		how = how,
		profile = profile,
		mode = mode,
		ephemeral = launch.ephemeral == true,
		authentication = authentication,
		remote_ctx = remote_ctx,
		tab_title = profile_label(profile, target),
	}
	if collect then collect(cx, spec) else launch_terminal(spec) end
end

require("./workspaces").register({
	prepare_local = function(cx, id, collect)
		connect(cx, "shell", id, "tab", nil, { collect = collect })
	end,
	prepare_remote = function(cx, host, launch, collect)
		open_remote_launch(cx, nil, launch, "tab", nil, host.id, nil, collect)
	end,
	finish = bind_terminal,
	sync = ensure_remote_host_synced,
	profile_for_pane = function(cx, host, pane)
		if not host or type(pane) ~= "number" then return nil end
		local entry = status_panes[tostring(pane)]
		if type(entry) ~= "table" or entry.mode ~= "shell" or type(entry.id) ~= "string" or entry.id == "" then
			return nil
		end
		if host.kind == "local" then
			if entry.remote then return nil end
		else
			if not entry.remote or entry.remote.hostId ~= host.id or entry.remote.ephemeral then
				return nil
			end
		end
		if host.id and not pane_on_host(cx, pane, host.id) then return nil end
		return entry.id
	end,
})

if tern.files and tern.files.button then
	local button = {
		id = "upload-sftp",
		icon = "push",
		run = function(files, cx)
			local selected_paths = {}
			if type(files.selection) == "table" then
				for _, p in files.selection do
					if type(p) == "string" and p ~= "" then
						table.insert(selected_paths, p)
					end
				end
			end
			if #selected_paths == 0 then
				cx:toast("info", L("ui.window.selectFile"))
				return
			end
			local target_host = host_for_name(cx, files.host)
			-- Never send the selection to an arbitrary background server.
			local focused = cx.session:focused()
			local current_tab = focused and cx.session:tab_of(focused)
			local sftp_pane = nil
			for _, p in cx.session:panes() do
				if p.block ~= "ssh-manager.files" or p.parked or not current_tab or p.tab ~= current_tab then continue end
				if target_host and not pane_on_host(cx, p.pane, target_host.id) then continue end
				if p.pane == focused then sftp_pane = focused; break end
				if sftp_pane == nil then sftp_pane = p.pane else sftp_pane = false end
			end
			if sftp_pane == false then
				cx:toast("info", L("ui.window.focusSftp"))
				return
			end
			local upload = if #selected_paths == 1 then selected_paths[1] else tern.json.encode(selected_paths)
			if sftp_pane then
				send_pane(cx, sftp_pane, "upload-local=" .. upload)
				return
			end
			local ssh_id, ctx_entry, ssh_pane = focused_profile(cx)
			if ssh_id then
				local entry_remote = ctx_entry and ctx_entry.remote
				local same_host = if entry_remote
					then (target_host ~= nil and entry_remote.hostId == target_host.id)
					else (target_host == nil or target_host.kind == "local")
				if same_host then
					if entry_remote then
						if entry_remote.sftpConfig ~= "" and (remote_rpc_hosts[entry_remote.hostId] or (entry_remote.bookPane and cx.session:pane(entry_remote.bookPane))) then
							open_remote_launch(cx, entry_remote.bookPane, {
								mode = "sftp",
								how = "beside",
								id = ssh_id,
								name = entry_remote.profile.name,
								config = entry_remote.sftpConfig,
								alias = entry_remote.alias,
								askpass = entry_remote.askpass,
								initialPath = if entry_remote.profile then entry_remote.profile.defaultPath else "",
								upload = upload,
							}, "beside", ssh_pane, entry_remote.hostId)
						else
							trigger_remote_connect(cx, entry_remote.hostId, ssh_id, "sftp", "beside", upload, ssh_pane)
						end
						return
					end
					local err = connect(cx, "sftp", ssh_id, "beside", upload, { focused_pane = ssh_pane })
					if err then
						cx:toast("error", L("toast.openFail"), err)
					end
					return
				end
			end
			pick_server_sftp(cx, upload, target_host)
		end,
	}
	localized(function()
		button.title = L("ui.window.uploadSelected")
		tern.files.button(button)
	end)
end

local function is_preview_path(path, is_local)
	if type(path) ~= "string" or path == "" or path:find("[%z%c]") then
		return false
	end
	if path:find("^[%a][%w+.-]+:") or (path:find("^[%a]:") and not path:find("^[%a]:[/\\]")) then
		return false
	end
	for seg in path:gmatch("[^/\\]+") do
		if seg == ".." then return false end
	end
	local norm = path:gsub("\\", "/")
	if is_local then
		local preview_dir = (tern.plugin.data .. "/previews"):gsub("\\", "/"):gsub("/+$", "")
		if tern.runtime.os == "windows" then
			norm = norm:lower()
			preview_dir = preview_dir:lower()
		end
		local prefix = preview_dir .. "/"
		return norm:sub(1, #prefix) == prefix
	end
	return norm:find("/previews/", 1, true) ~= nil
end

if tern.route and tern.route.open then
	tern.route.open(function(req, _cx)
		if req.origin ~= "link" then return nil end
		local is_local = req.host == "" or req.host == "local"
		if is_preview_path(req.path, is_local) then
			return { path = req.path, how = "glimpse" }
		end
		return nil
	end)
end

local function find_live_shell_pane(cx, profile_id, source_host_id, is_local_source, source_tab, preferred_pane, covered_pane)
	if profile_id == "" then return nil end
	local same_tab, other_tabs, best_same, best_any = collect_matching_shell_panes(cx, profile_id, source_host_id, is_local_source, source_tab, covered_pane)
	if type(preferred_pane) == "number" then
		for _, it in same_tab do
			if it.pane == preferred_pane then return it.pane end
		end
		for _, it in other_tabs do
			if it.pane == preferred_pane then return it.pane end
		end
	end
	local pick = best_same or best_any
	return if pick then pick.pane else nil
end

local function handle_cdterm(route_cx, link, source, id)
	local payload = ssh.decode_url_payload(id)
	if type(payload) ~= "table" or type(payload.path) ~= "string" or payload.path == "" or payload.path:find("[%z\r\n]") then
		return { handled = true }
	end
	local profile_id = if type(payload.id) == "string" then payload.id else ""
	local preferred_pane = tonumber(payload.pane)
	local cd_cmd = "cd -- '" .. payload.path:gsub("'", "'\\''") .. "'\r"
	local source_tab = if source and source.tab then source.tab else route_cx.session:tab_of(link.pane)
	local source_host = host_of_pane(route_cx, link.pane)
	local source_host_id = source_host and source_host.id or nil
	local is_local_source = not source_host or source_host.kind == "local"
	tern.timer(0, function(cx)
		if not cx then return end
		local meta = sftp_panes[link.pane]
		local covered = meta and meta.coveredPane
		local target_pane = find_live_shell_pane(cx, profile_id, source_host_id, is_local_source, source_tab, preferred_pane, covered)
		if target_pane then
			cx:run(target_pane, cd_cmd)
			if target_pane ~= covered then cx.layout:focus(target_pane) end
			return
		end
		if profile_id == "" then return end
		if not is_local_source and source_host_id then
			cx:copy(cd_cmd:sub(1, -2))
			cx:toast("info", L("ui.window.opening"), L("ui.window.cdCopied"))
			trigger_remote_connect(cx, source_host_id, profile_id, "shell", "beside")
			return
		end
		local err = connect(cx, "shell", profile_id, "beside", nil, {
			after_ready = function(ready_cx, new_pane)
				if ready_cx and new_pane then
					pcall(function()
						ready_cx:run(new_pane, cd_cmd)
					end)
				end
			end,
		})
		if err then
			cx:toast("error", L("toast.openFail"), err)
		end
	end)
	return { handled = true }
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

local function shell_pane_dir_summary(pinfo, entry)
	local dir = extract_pane_remote_dir(pinfo, entry)
	if dir and dir ~= "" then return dir end
	if pinfo and type(pinfo.title) == "string" and pinfo.title ~= "" then
		return utf8_clip(pinfo.title, 48)
	end
	return L("ui.window.activeSession")
end

local function handle_follow(route_cx, link, source, id)
	local payload = ssh.decode_url_payload(id)
	if type(payload) ~= "table" or type(payload.id) ~= "string" or payload.id == "" then
		return { handled = true }
	end
	local profile_id = payload.id
	local cur_mode = if payload.mode == "off" or payload.mode == "pin" then payload.mode else "auto"
	local cur_pin = tonumber(payload.pinned)
	local force_pick = payload.pick == true
	local sftp_pane = link.pane
	local source_tab = if source and source.tab then source.tab else route_cx.session:tab_of(sftp_pane)
	local source_host = host_of_pane(route_cx, sftp_pane)
	local source_host_id = source_host and source_host.id or nil
	local is_local_source = not source_host or source_host.kind == "local"

	tern.timer(0, function(cx)
		if not cx or not cx.session then return end
		local meta = sftp_panes[sftp_pane]
		local same_tab, other_tabs, best_same, best_any = collect_matching_shell_panes(cx, profile_id, source_host_id, is_local_source, source_tab, meta and meta.coveredPane)
		local total = #same_tab + #other_tabs
		if not meta then
			meta = {
				id = profile_id,
				hostId = source_host_id,
				isLocal = is_local_source,
				followMode = cur_mode,
				pinnedPane = cur_pin,
			}
			sftp_panes[sftp_pane] = meta
		end

		local function apply_choice(use_cx, new_mode: string, new_pin: number?, cur_same, cur_other, cur_best_same, cur_best_any)
			if not use_cx then return end
			meta.followMode = new_mode
			meta.pinnedPane = if new_mode == "pin" then new_pin else nil
			local sync_dir = ""
			local sync_pane: number? = nil
			local target_item = nil
			if new_mode == "pin" and new_pin then
				for _, it in cur_same do if it.pane == new_pin then target_item = it; break end end
				if not target_item then
					for _, it in cur_other do if it.pane == new_pin then target_item = it; break end end
				end
			elseif new_mode == "auto" then
				target_item = cur_best_same or cur_best_any
			end
			if target_item then
				sync_pane = target_item.pane
				sync_dir = extract_pane_remote_dir(target_item.pinfo, target_item.entry) or ""
			end
			if sync_pane then
				meta.lastSourcePane = sync_pane
			end
			local act = "follow-set=" .. ssh.encode_url_payload({
				id = profile_id,
				mode = new_mode,
				pinned = if new_mode == "pin" then new_pin else nil,
				pane = sync_pane,
				dir = sync_dir,
			})
			send_pane(use_cx, sftp_pane, act)
		end

		if total <= 1 and cur_mode ~= "pin" and not force_pick then
			local next_mode = if cur_mode == "off" then "auto" else "off"
			apply_choice(cx, next_mode, nil, same_tab, other_tabs, best_same, best_any)
			return
		end

		local items = {}
		local active_target = best_same or best_any
		local active_desc = if active_target
			then F("ui.window.pane", { n = active_target.pane, summary = shell_pane_dir_summary(active_target.pinfo, active_target.entry) })
			else L("ui.window.followHint")
		table.insert(items, {
			label = (if cur_mode == "auto" then "✓ " else "") .. L("ui.window.autoFollow"),
			detail = active_desc,
			icon = "terminal",
			kind = "auto",
		})
		for _, it in same_tab do
			local pinned = (cur_mode == "pin" and cur_pin == it.pane)
			table.insert(items, {
				label = (if pinned then "✓ " else "") .. F("ui.window.pin", { n = it.pane }),
				detail = shell_pane_dir_summary(it.pinfo, it.entry),
				group = L("ui.window.thisTab"),
				icon = "link",
				kind = "pin",
				pane = it.pane,
			})
		end
		for _, it in other_tabs do
			local pinned = (cur_mode == "pin" and cur_pin == it.pane)
			table.insert(items, {
				label = (if pinned then "✓ " else "") .. F("ui.window.pin", { n = it.pane }),
				detail = shell_pane_dir_summary(it.pinfo, it.entry),
				group = L("ui.window.otherTabs"),
				icon = "link",
				kind = "pin",
				pane = it.pane,
			})
		end
		table.insert(items, {
			label = (if cur_mode == "off" then "✓ " else "") .. L("ui.window.followOff"),
			detail = L("ui.window.followOffHint"),
			icon = "folder",
			kind = "off",
		})
		cx:pick({
			placeholder = L("ui.window.chooseFollow"),
			icon = "link",
			action = L("ui.window.apply"),
			items = items,
		}):next(function(choice, _err, fresh)
			if not fresh or type(choice) ~= "table" or type(choice.kind) ~= "string" then return end
			local st, ot, bs, ba = collect_matching_shell_panes(fresh, profile_id, source_host_id, is_local_source, source_tab, meta.coveredPane)
			if choice.kind == "pin" and type(choice.pane) == "number" then
				apply_choice(fresh, "pin", choice.pane, st, ot, bs, ba)
			elseif choice.kind == "off" then
				apply_choice(fresh, "off", nil, st, ot, bs, ba)
			else
				apply_choice(fresh, "auto", nil, st, ot, bs, ba)
			end
		end)
	end)
	return { handled = true }
end

tern.route.link(function(link, route_cx)
	local mode, id, how = ssh.parse_url(link.url)
	if not mode then
		return nil
	end
	local source = route_cx.session:pane(link.pane)
	local block = source and source.block
	if mode == "identify" and (block == "ssh-manager.files" or block == "ssh-manager.book") then
		local pane = link.pane
		tern.timer(0, function(cx) if cx then window_panes.identify(cx, pane, id) end end)
		return { handled = true }
	end
	if block == "ssh-manager.files" then
		if mode == "cdterm" then
			return handle_cdterm(route_cx, link, source, id)
		elseif mode == "follow" then
			return handle_follow(route_cx, link, source, id)
		elseif mode == "transfer" then
			notifications.transfer(link.pane, id)
			tern.timer(0, function(fresh) if fresh then monitor_panel.update(fresh) end end)
		end
		return { handled = true }
	end
	if block ~= "ssh-manager.book" then
		return { handled = true }
	end
	local source_host = host_of_pane(route_cx, link.pane)
	local is_local_source = not source_host or source_host.kind == "local"
	if mode == "launch" then
		local launch = ssh.decode_url_payload(id)
		local effective_how = if launch and launch.mode == "shell" and how == "tab" and link.mods and link.mods.shift then "beside" else how
		tern.timer(0, function(cx)
			if not cx or not launch then return end
			open_remote_launch(cx, link.pane, launch, effective_how)
		end)
		return { handled = true }
	elseif mode == "ready" then
		tern.timer(0, function(cx)
			if cx then auth.ready(id, cx) end
		end)
		return { handled = true }
	elseif mode == "hostkey" then
		local req = ssh.decode_url_payload(id)
		local origin_pane = link.pane
		if type(req) == "table" and type(req.nonce) == "string" and type(req.text) == "string" then
			local exists = false
			if hostkey_asking and hostkey_nonce == req.nonce then
				exists = true
			else
				for _, item in remote_hostkey_queue do
					if item.nonce == req.nonce then exists = true; break end
				end
			end
			if not exists then
				table.insert(remote_hostkey_queue, {
					nonce = req.nonce,
					text = req.text,
					originPane = origin_pane,
					hostId = source_host and source_host.id or nil,
				})
				tern.timer(0, drain_remote_hostkey)
			end
		end
		return { handled = true }
	elseif mode == "sync" then
		local data = ssh.decode_url_payload(id)
		if source_host and source_host.id and type(data) == "table" then
			local has_profiles = type(data.profiles) == "table"
			local has_active = type(data.active) == "table"
			if has_profiles then
				remote_books[source_host.id] = data.profiles
			end
			if type(data.recent) == "table" then
				remote_recents[source_host.id] = data.recent
			end
			if has_profiles or has_active then
				remote_book_panes[source_host.id] = link.pane
				local host_book_str = if type(data.bookPane) == "string" then data.bookPane else nil
				if has_active then
					remote_active[source_host.id] = {
						active = data.active,
						bookPane = link.pane,
						hostBookPane = host_book_str,
					}
				end
				local sync_host = source_host
				local sync_book = link.pane
				tern.timer(0, function(cx)
					if not cx then return end
					if has_profiles and cx.hosts:current().id == sync_host.id then
						sync_server_commands({ profiles = data.profiles }, sync_host)
					end
					local cached = remote_active[sync_host.id]
					reconcile_remote_panes(
						cx,
						sync_host.id,
						sync_book,
						host_book_str or (cached and cached.hostBookPane or nil),
						if has_active then data.active else (cached and cached.active or nil)
					)
					if has_profiles then refresh_panels(cx) end
				end)
			end
		end
		return { handled = true }
	elseif mode == "bgforward" then
		if is_local_source then
			local target_pane = link.pane
			tern.timer(0, function(cx)
				if not cx then return end
				local profile, book = store.resolve(id, store.load())
				if not profile then
					cx:toast("error", L("toast.openFail"), L("ui.window.profileGone"))
					return
				end
				local wanted = ssh.password_chain(profile, book)
				if #wanted == 0 then
					send_pane(cx, target_pane, "bg-tunnel-start=" .. id .. "\t")
					return
				end
				fill_secrets(cx, wanted, 1, {}, function(ready_cx, entries)
					if not ready_cx then return end
					if entries and #entries > 0 then
						ssh.write_askpass(profile.id, entries, function(ask_path, ask_err, done_cx)
							if not done_cx then return end
							if ask_err then
								done_cx:toast("error", L("toast.password"), ask_err)
								return
							end
							send_pane(done_cx, target_pane, "bg-tunnel-start=" .. id .. "\t" .. (ask_path or ""))
						end)
					else
						send_pane(ready_cx, target_pane, "bg-tunnel-start=" .. id .. "\t")
					end
				end)
			end)
		end
		return { handled = true }
	end
	local effective_how = if mode == "shell" and how == "tab" and link.mods and link.mods.shift then "beside" else how
	tern.timer(0, function(cx)
		if not cx then return end
		if not is_local_source and (mode == "seal" or mode == "forget") then
			return
		end
		local err = connect(cx, mode, id, effective_how)
		if err then
			cx:toast("error", L("toast.openFail"), err)
		end
	end)
	return { handled = true }
end)

local function open_session_sftp(cx, id, ctx_entry, ssh_pane, anchor)
	if not id then
		cx:toast("info", L("toast.focusSshFirst"))
		return
	end
	if ctx_entry and ctx_entry.remote then
		local r = ctx_entry.remote
		if r.sftpConfig ~= "" and (remote_rpc_hosts[r.hostId] or (r.bookPane and cx.session:pane(r.bookPane))) then
			open_remote_launch(cx, r.bookPane, {
				mode = "sftp",
				how = "beside",
				id = id,
				name = r.profile.name,
				config = r.sftpConfig,
				alias = r.alias,
				askpass = r.askpass,
				initialPath = if r.profile then r.profile.defaultPath else "",
			}, "beside", ssh_pane, r.hostId, anchor)
		else
			trigger_remote_connect(cx, r.hostId, id, "sftp", "beside", nil, ssh_pane, anchor)
		end
		return
	end
	local err = connect(cx, "sftp", id, "beside", nil, { focused_pane = ssh_pane, anchor = anchor })
	if err then
		cx:toast("error", L("toast.openFail"), err)
	end
end

local function open_focused_sftp(cx)
	open_session_sftp(cx, focused_profile(cx))
end

connections.register(status_panes, utf8_clip, function(cx, host, entry, anchor, act)
	if act == "sftp" then
		open_session_sftp(cx, entry.id, entry, anchor.pane, anchor)
	else
		launch_on_target_host(cx, host, "shell", entry.id, "beside", nil, { anchor = anchor })
	end
end, copy_cmd_for_host)

i18n.command("ui.window.sessionSftp", {
	id = "files",
	icon = "sftp-files",
	descriptionKey = "cmd.desc.sessionSftp",
	keys = { "ctrl+alt+u" },
	available = function(cx) return focused_profile(cx) ~= nil end,
	run = function(cx)
		open_focused_sftp(cx)
	end,
})

tern.chrome.status(function(pane)
	if pane and pane.pane ~= nil and status_panes[tostring(pane.pane)] then
		return {
			{ text = "SSH", icon = "terminal", tone = "accent", command = "plugin.ssh-manager.open" },
			{ text = L("ui.window.sftpFiles"), icon = "folder", command = "plugin.ssh-manager.files" },
		}
	end
	return nil
end)

if tern.chrome and tern.chrome.widget then
	local widget_icon = "ssh-manager"
	local widget = {
		icon = widget_icon,
		styles = { "text" },
		render = function(pane)
			if not pane or pane.pane == nil then
				return nil
			end
			local context = status_panes[tostring(pane.pane)]
			if not context then
				return nil
			end
			local label = if type(context) == "table"
				then (if type(context.name) == "string" and context.name ~= "" and context.name ~= context.host
					then context.name
					elseif type(context.target) == "string" and context.target ~= "" then context.target
					elseif type(context.name) == "string" and context.name ~= "" then context.name
					else "SSH")
				elseif type(context) == "string" and context ~= "" then context
				else "SSH"
			local target_text = if type(context) == "table" and type(context.target) == "string" and context.target ~= ""
				then (if label ~= context.target then (label .. " · " .. context.target) else label)
				else label
			return {
				text = label,
				icon = widget_icon,
				tone = "accent",
				title = L("ui.window.widgetHint"),
				command = "plugin.ssh-manager.files",
				card = {
					{
						id = "focused",
						label = L("ui.window.session"),
						text = utf8_clip(target_text, 200),
						tone = "accent",
						actions = {
							{ id = "sftp", label = "SFTP" },
							{ id = "split", label = L("ui.window.split") },
							{ id = "manager", label = L("ui.window.manager") },
						},
					},
				},
			}
		end,
	}
	localized(function()
		widget.name = L("ui.window.widgetName")
		widget.description = L("ui.window.widgetDescription")
		widget.icon = widget_icon
		if not pcall(tern.chrome.widget, "session", widget) and widget_icon ~= "terminal" then
			widget_icon = "terminal"
			widget.icon = widget_icon
			pcall(tern.chrome.widget, "session", widget)
		end
	end)
end

local function split_same(how)
	return function(cx)
		local id, ctx_entry = focused_profile(cx)
		if not id then
			return false
		end
		if ctx_entry and ctx_entry.remote then
			local r = ctx_entry.remote
			trigger_remote_connect(cx, r.hostId, id, "shell", how)
			return true
		end
		local err = connect(cx, "shell", id, how)
		if err then
			cx:toast("error", L("toast.split"), err)
		end
		return true
	end
end

pcall(tern.on, "widget_action", function(ev, cx)
	if type(ev) ~= "table" or ev.widget ~= "session" then
		return false
	end
	if ev.act == "sftp" then
		open_focused_sftp(cx)
		return true
	elseif ev.act == "split" then
		split_same("beside")(cx)
		return true
	elseif ev.act == "manager" then
		open_manager(cx, nil)
		return true
	end
	return false
end)
-- A plugin cannot register an ssh session as a Tern host. While one of this
-- plugin's ssh panes is focused, the built-in split opens another local ssh
-- of the same profile instead of a local shell.
tern.override("split_right", split_same("beside"))
tern.override("split_down", split_same("below"))

tern.on("pane_closed", function(ev, cx)
	if type(ev) ~= "table" then return end
	pane_host_map[ev.pane] = nil
	window_panes.closed(ev.pane)
	local was_sftp = sftp_panes[ev.pane] ~= nil
	sftp_panes[ev.pane] = nil
	for sp_pane, meta in sftp_panes do
		if type(meta) == "table" and meta.pinnedPane == ev.pane then
			meta.pinnedPane = nil
			if meta.followMode == "pin" then
				meta.followMode = "auto"
				if cx and cx.session then
					local act = "follow-set=" .. ssh.encode_url_payload({
						id = meta.id,
						mode = "auto",
						closedPin = ev.pane,
					})
					send_pane(cx, sp_pane, act)
				end
			end
		end
	end
	for hid, bp in remote_book_panes do
		if bp == ev.pane then remote_book_panes[hid] = nil end
	end
	login.cancel(ev.pane)
	auth.close(ev.pane)
	local context = status_panes[tostring(ev.pane)]
	if context == nil then
		if was_sftp or monitor_panel.is_mounted() then monitor_panel.update(cx) end
		return
	end
	diag.log("close", "pane", ev.pane)
	status_panes[tostring(ev.pane)] = nil
	connections.update(cx, nil, true)
	if tern.chrome and tern.chrome.refresh then
		pcall(tern.chrome.refresh)
	end
	if type(context) ~= "table" or context.remote or not store.peek_ephemeral(context.id) then
		refresh_panels(cx)
		return
	end
	refresh_panels(cx)
	for _, other in status_panes do
		if type(other) == "table" and not other.remote and other.id == context.id then return end
	end
	tern.timer(0, function() store.drop_ephemeral(context.id) end)
end)

if tern.carly then
	local function export(name, doc, spec, run)
		localized(function()
			spec.doc = L(doc)
			tern.carly.export(name, spec, run)
		end)
	end
	export("profiles", "ui.window.profilesDoc", {
		sig = "profiles() -> { {id, name, target, group, defaultPath?} }",
	}, function(_cx, _call)
		local out = {}
		for _, profile in store.profiles(store.load()) do
			local item: { [string]: any } = {
				id = profile.id,
				name = profile.name,
				group = profile.group,
				target = store.target(profile),
			}
			local default_path = (profile :: any).defaultPath
			if type(default_path) == "string" and default_path ~= "" then
				item.defaultPath = default_path
			end
			table.insert(out, item)
		end
		return tern.json.array(out)
	end)

	export("connect", "ui.window.connectDoc", {
		sig = "connect(name: string, how: string?) -> {id, name, target}",
	}, function(name, how, cx, _call)
		if type(name) ~= "string" or name == "" then
			error(L("ui.window.needProfile"))
		end
		-- Called as connect(name) or connect(name, how). The context follows the user arguments.
		local placement = "tab"
		local window = how
		if type(how) == "string" then
			placement = how
			window = cx
		end
		local profile, missing = profile_named(name)
		if not profile then
			error(missing)
		end
		local err = connect(window, "shell", profile.id, placement)
		if err then
			error(err)
		end
		return { id = profile.id, name = profile.name, target = store.target(profile) }
	end)

	export("sftp", "ui.window.sftpDoc", {
		sig = "sftp(name: string, how: string?) -> {id, name, target}",
	}, function(name, how, cx, _call)
		if type(name) ~= "string" or name == "" then
			error(L("ui.window.needProfile"))
		end
		local placement = "beside"
		local window = how
		if type(how) == "string" then
			placement = how
			window = cx
		end
		local profile, missing = profile_named(name)
		if not profile then
			error(missing)
		end
		local err = connect(window, "sftp", profile.id, placement)
		if err then
			error(err)
		end
		return { id = profile.id, name = profile.name, target = store.target(profile) }
	end)

	if tern.carly.context then
		tern.carly.context(function(cx)
			local id, ctx_entry = focused_profile(cx)
			if not id then return nil end
			if ctx_entry and ctx_entry.remote then
				local r = ctx_entry.remote
				local name = if r.profile and r.profile.name ~= "" then r.profile.name .. " · " .. r.target else r.target
				local dp = if r.profile and type(r.profile.defaultPath) == "string" and r.profile.defaultPath ~= ""
					then r.profile.defaultPath
					elseif type(ctx_entry.defaultPath) == "string" then ctx_entry.defaultPath
					else ""
				local extra = if dp ~= "" then " defaultPath=" .. dp else ""
				return F("ui.window.remoteContext", { session = tostring(name) .. extra })
			end
			local registered = server_commands["local:" .. id]
			local label = if registered then registered.title else F("ui.window.profileId", { id = id })
			local dp = if type(ctx_entry) == "table" and type(ctx_entry.defaultPath) == "string" then ctx_entry.defaultPath else ""
			local extra = if dp ~= "" then " defaultPath=" .. dp else ""
			return F("ui.window.localContext", { session = label .. extra })
		end)
	end
end

local function notify_local_book_refresh(cx)
	if not cx or not cx.session then return end
	local ok, panes = pcall(function() return cx.session:panes() end)
	if not ok or type(panes) ~= "table" then return end
	for _, p in panes do
		if p.block == "ssh-manager.book" then
			local h = host_of_pane(cx, p.pane)
			if not h or h.kind == "local" then
				send_pane(cx, p.pane, "refresh-book")
			end
		end
	end
end

local updates = require("./updates")

local function build_sidebar_model(cx)
	local h = cx and cx.hosts and cx.hosts:current()
	local is_remote = h ~= nil and h.kind ~= "local"
	local host_id = if is_remote then h.id else nil

	local counts: { [string]: number } = {}
	local active_total = 0
	local live_set: { [number]: boolean } = {}
	if cx and cx.session then
		local ok_p, panes = pcall(function() return cx.session:panes() end)
		if ok_p and type(panes) == "table" then
			for _, p in panes do
				if type(p) == "table" and type(p.pane) == "number" and p.exited == nil and not p.error then
					live_set[p.pane] = true
				end
			end
		end
	end
	for key, entry in status_panes do
		local pnum = tonumber(key)
		if pnum and live_set[pnum] and type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" then
			local matches_host = if is_remote
				then (entry.remote ~= nil and entry.remote.hostId == host_id)
				else (entry.remote == nil)
			if matches_host then
				counts[entry.id] = (counts[entry.id] or 0) + 1
				active_total += 1
			end
		end
	end

	local focused_profile_id = ""
	if cx and cx.session then
		local fp = cx.session:focused()
		if fp and live_set[fp] then
			local fentry = status_panes[tostring(fp)]
			if type(fentry) == "table" and type(fentry.id) == "string" then
				local matches_host = if is_remote
					then (fentry.remote ~= nil and fentry.remote.hostId == host_id)
					else (fentry.remote == nil)
				if matches_host then
					focused_profile_id = fentry.id
				end
			end
		end
	end

	local out_profiles = {}
	local recent_ids = {}
	local remote_needs_open = false
	local tunnel_count = 0
	local tunnel_supported = true
	if is_remote then
		tunnel_supported = remote_tunnel_supported[h.id] ~= false
		local rlist = remote_books[h.id]
		local rtuns = remote_tunnels[h.id]
		if rlist == nil then
			remote_needs_open = true
		elseif type(rlist) == "table" then
			for _, p in rlist do
				if type(p) == "table" and type(p.id) == "string" and p.id ~= "" then
					local tun = if type(rtuns) == "table" then rtuns[p.id] else nil
					local tstat = if type(tun) == "table" then tostring(tun.status or "") else tostring(p.tunnelStatus or "")
					local terr = if type(tun) == "table" then tostring(tun.error or "") else tostring(p.tunnelError or "")
					if tstat == "active" or tstat == "starting" or tstat == "reconnecting" then
						tunnel_count += 1
					end
					table.insert(out_profiles, {
						id = p.id,
						name = tostring(p.name or ""),
						group = tostring(p.group or ""),
						target = if type(p.target) == "string" and p.target ~= "" then p.target else store.target(p),
						color = tostring(p.color or ""),
						icon = if type(p.resolvedIcon) == "string" and p.resolvedIcon ~= "" then p.resolvedIcon else store.resolve_icon(p),
						confirmConnect = p.confirmConnect == true,
						forwardCount = tonumber(p.forwardCount) or 0,
						liveCount = counts[p.id] or 0,
						tunnelStatus = tstat,
						tunnelError = terr,
						searchText = if type(p.searchText) == "string" and p.searchText ~= "" then p.searchText else editor.profile_search_text(p),
					})
				end
			end
		end
		local rrec = remote_recents[h.id]
		if type(rrec) == "table" then
			for _, rid in rrec do
				if type(rid) == "string" and rid ~= "" then
					table.insert(recent_ids, rid)
				end
			end
		end
	else
		tunnel_supported = local_tunnel_supported
		local book = cached_local_book
		if type(book) ~= "table" then
			local ok_b, loaded = pcall(store.load)
			if ok_b and type(loaded) == "table" then
				book = loaded
				cached_local_book = loaded
			end
		end
		if type(book) == "table" then
			for _, p in store.profiles(book) do
				local fwd_count = #(p.localForwards or {}) + #(p.remoteForwards or {}) + #(p.dynamicForwards or {})
				local tun = local_tunnels[p.id]
				local tstat = if type(tun) == "table" then tostring(tun.status or "") else ""
				local terr = if type(tun) == "table" then tostring(tun.error or "") else ""
				if tstat == "active" or tstat == "starting" or tstat == "reconnecting" then
					tunnel_count += 1
				end
				table.insert(out_profiles, {
					id = p.id,
					name = tostring(p.name or ""),
					group = tostring(p.group or ""),
					target = store.target(p),
					color = tostring(p.color or ""),
					icon = store.resolve_icon(p),
					confirmConnect = p.confirmConnect == true,
					forwardCount = fwd_count,
					liveCount = counts[p.id] or 0,
					tunnelStatus = tstat,
					tunnelError = terr,
					searchText = editor.profile_search_text(p),
				})
			end
			if type(book.recent) == "table" then
				for _, rid in book.recent do
					if type(rid) == "string" and rid ~= "" then
						table.insert(recent_ids, rid)
					end
				end
			end
		end
	end

	return {
		locale = tern.i18n.locale(),
		profiles = tern.json.array(out_profiles),
		updateVersion = updates.badge(),
		recentIds = tern.json.array(recent_ids),
		focusedProfileId = focused_profile_id,
		activeCount = active_total,
		tunnelCount = tunnel_count,
		tunnelSupported = tunnel_supported,
		isRemote = is_remote,
		remoteRpc = is_remote and remote_rpc_hosts[h.id] == true,
		remoteHostName = if is_remote and type(h.name) == "string" then h.name else "",
		remoteNeedsOpen = remote_needs_open,
		isMobile = tern.runtime ~= nil and (tern.runtime.os == "ios" or tern.runtime.os == "android"),
	}
end

refresh_local_book = function(cx)
	local book = store.load()
	cached_local_book = book
	sync_server_commands(book, cx.hosts:current())
	notify_local_book_refresh(cx)
	refresh_panels(cx)
end

local function format_tunnel_forwards(tun: any, prof: any): string
	local parts = {}
	if type(tun) == "table" and type(tun.forwards) == "table" and #tun.forwards > 0 then
		for i, fwd in tun.forwards do
			if i > 3 then
				table.insert(parts, "…")
				break
			end
			if type(fwd) == "table" then
				local kind = tostring(fwd.kind or "")
				local addr = tostring(fwd.address or "")
				local tgt = tostring(fwd.target or "")
				if kind == "local" then
					table.insert(parts, "L " .. (if tgt ~= "" then (addr .. "→" .. tgt) else addr))
				elseif kind == "remote" then
					table.insert(parts, "R " .. (if tgt ~= "" then (addr .. "→" .. tgt) else addr))
				elseif kind == "dynamic" then
					table.insert(parts, "D " .. addr)
				elseif addr ~= "" then
					table.insert(parts, addr)
				end
			elseif type(fwd) == "string" and fwd ~= "" then
				table.insert(parts, fwd)
			end
		end
	elseif type(prof) == "table" then
		local count = tonumber(prof.forwardCount)
			or (#(prof.localForwards or {}) + #(prof.remoteForwards or {}) + #(prof.dynamicForwards or {}))
		if count > 0 then
			return F("ui.forwardCount", { n = count })
		end
	end
	return table.concat(parts, ", ")
end

local function build_monitor_snapshot(cx)
	local h = cx and cx.hosts and cx.hosts:current()
	local is_remote = h ~= nil and h.kind ~= "local"
	local host_id = if is_remote then h.id else nil
	local host_name = if is_remote and type(h.name) == "string" then h.name else ""

	local profile_by_id: { [string]: any } = {}
	if is_remote then
		local rlist = remote_books[h.id]
		if type(rlist) == "table" then
			for _, p in rlist do
				if type(p) == "table" and type(p.id) == "string" and p.id ~= "" then
					profile_by_id[p.id] = p
				end
			end
		end
	else
		local book = cached_local_book
		if type(book) ~= "table" then
			local ok_b, loaded = pcall(store.load)
			if ok_b and type(loaded) == "table" then
				book = loaded
				cached_local_book = loaded
			end
		end
		if type(book) == "table" then
			for _, p in store.profiles(book) do
				profile_by_id[p.id] = p
			end
		end
	end

	local focused_pane = if cx and cx.session then cx.session:focused() else nil
	local live_panes: { [number]: any } = {}
	local transfers_out = {}
	if cx and cx.session then
		local ok_p, panes = pcall(function() return cx.session:panes() end)
		if ok_p and type(panes) == "table" then
			for _, p in panes do
				if type(p) == "table" and type(p.pane) == "number" and p.exited == nil and not p.error then
					live_panes[p.pane] = p
					if p.block == "ssh-manager.files" then
						local matches_host = if is_remote
							then pane_on_host(cx, p.pane, host_id)
							else (not h or pane_on_host(cx, p.pane, h.id))
						if matches_host then
							local meta = sftp_panes[p.pane]
							local prof = if meta and type(meta.id) == "string" then profile_by_id[meta.id] else nil
							local detail = if prof
								then (if type(prof.target) == "string" and prof.target ~= "" then prof.target else store.target(prof))
								else ""
							table.insert(transfers_out, {
								id = tostring(p.pane),
								name = if type(p.title) == "string" and p.title ~= "" then p.title else "SFTP",
								detail = detail,
								pane = p.pane,
							})
						end
					end
				end
			end
		end
	end
	table.sort(transfers_out, function(a, b) return (a.pane or 0) < (b.pane or 0) end)

	local grouped: { [string]: any } = {}
	local conn_order: { string } = {}
	for key, entry in status_panes do
		local pnum = tonumber(key)
		local pinfo = if pnum then live_panes[pnum] else nil
		if pnum and pinfo and type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" then
			local matches_host = if is_remote
				then (entry.remote ~= nil and entry.remote.hostId == host_id)
				else (entry.remote == nil)
			if matches_host then
				local grp = grouped[entry.id]
				local is_focused = (focused_pane == pnum)
				local is_parked = (pinfo.parked == true)
				local seq = tonumber(entry.focusSeq) or 0
				if not grp then
					local prof = profile_by_id[entry.id]
					local disp_name = if prof and type(prof.name) == "string" and prof.name ~= ""
						then prof.name
						elseif type(entry.name) == "string" and entry.name ~= "" then entry.name
						else tostring(entry.target or entry.host or entry.id)
					local tgt = if prof and type(prof.target) == "string" and prof.target ~= ""
						then prof.target
						elseif prof then store.target(prof)
						else tostring(entry.target or entry.host or "")
					local resolved_icon = if prof
						then (if type(prof.resolvedIcon) == "string" and prof.resolvedIcon ~= "" then prof.resolvedIcon else store.resolve_icon(prof))
						else "server"
					grp = {
						id = entry.id,
						name = disp_name,
						target = tgt,
						color = if prof and type(prof.color) == "string" then prof.color else "",
						icon = resolved_icon,
						paneCount = 1,
						primaryPane = pnum,
						focused = is_focused,
						parked = is_parked,
						_bestSeq = seq,
						_bestParked = is_parked,
					}
					grouped[entry.id] = grp
					table.insert(conn_order, entry.id)
				else
					grp.paneCount += 1
					if is_focused then
						grp.focused = true
						grp.primaryPane = pnum
						grp._bestSeq = seq
						grp._bestParked = is_parked
					elseif not grp.focused then
						if (grp._bestParked and not is_parked)
							or (grp._bestParked == is_parked and (seq > grp._bestSeq or (seq == grp._bestSeq and pnum < grp.primaryPane))) then
							grp.primaryPane = pnum
							grp._bestSeq = seq
							grp._bestParked = is_parked
						end
					end
					if not is_parked then
						grp.parked = false
					end
				end
			end
		end
	end

	local connections_out = {}
	for _, id in conn_order do
		local g = grouped[id]
		g._bestSeq = nil
		g._bestParked = nil
		table.insert(connections_out, g)
	end
	table.sort(connections_out, function(a, b)
		if a.focused ~= b.focused then return a.focused end
		if a.parked ~= b.parked then return not a.parked end
		if a.name ~= b.name then return a.name < b.name end
		return a.id < b.id
	end)

	local tunnels_map = if is_remote then remote_tunnels[host_id] else local_tunnels
	local tunnels_out = {}
	if type(tunnels_map) == "table" then
		for id, tun in tunnels_map do
			if type(id) == "string" and type(tun) == "table" then
				local st = tostring(tun.status or "")
				if st == "active" or st == "starting" or st == "reconnecting" or st == "error" then
					local prof = profile_by_id[id]
					local disp_name = if prof and type(prof.name) == "string" and prof.name ~= ""
						then prof.name
						elseif type(tun.name) == "string" and tun.name ~= "" then tun.name
						else tostring(tun.target or id)
					local tgt = if prof and type(prof.target) == "string" and prof.target ~= ""
						then prof.target
						elseif prof then store.target(prof)
						else tostring(tun.target or "")
					table.insert(tunnels_out, {
						id = id,
						name = disp_name,
						target = tgt,
						status = st,
						forwards = format_tunnel_forwards(tun, prof),
						error = if type(tun.error) == "string" then tun.error else "",
					})
				end
			end
		end
	end
	local status_rank = { error = 1, reconnecting = 2, starting = 3, active = 4 }
	table.sort(tunnels_out, function(a, b)
		local ra, rb = status_rank[a.status] or 9, status_rank[b.status] or 9
		if ra ~= rb then return ra < rb end
		if a.name ~= b.name then return a.name < b.name end
		return a.id < b.id
	end)

	return {
		hostName = host_name,
		isRemote = is_remote,
		connections = connections_out,
		tunnels = tunnels_out,
		transfers = transfers_out,
	}
end

local function handle_sidebar_event(ev, cx)
	if type(ev) ~= "table" or not cx then return end
	if ev.key == "updates" and ev.ev == "click" then return updates.open(cx) end
	local act = tostring(ev.ev or "")
	local key = tostring(ev.key or "")
	local val = tostring(ev.value or "")
	local h = cx.hosts and cx.hosts:current()
	local is_remote = h ~= nil and h.kind ~= "local"
	local can_mutate = not is_remote or (h ~= nil and remote_rpc_hosts[h.id] == true)

	if act == "export" then
		export_config(cx)
		return
	elseif act == "open-manager" then
		open_book_pane(cx, nil)
		return
	elseif act == "new" then
		open_manager(cx, "new")
		return
	elseif act == "quick" then
		prompt_quick(cx)
		return
	elseif act == "quick-form" then
		open_manager(cx, "quick")
		return
	elseif act == "import" then
		open_manager(cx, "import")
		return
	elseif act == "edit" and key ~= "" then
		open_manager(cx, "edit:" .. key)
		return
	elseif act == "inspect" and key ~= "" then
		local prefix = if val == "2" then "diagnose:" else "inspect:"
		open_manager(cx, prefix .. key)
		return
	elseif act == "bg-tunnel" and key ~= "" and can_mutate then
		toggle_bg_tunnel(cx, h, key)
		return
	elseif act == "connect" and key ~= "" then
		local mode, how = val:match("^([^\t]+)\t([^\t]+)$")
		if not MODES[mode] then mode = "shell" end
		if not HOWS[how] then how = "tab" end
		launch_on_target_host(cx, h, mode, key, how)
		return
	elseif act == "sftp" and key ~= "" then
		launch_on_target_host(cx, h, "sftp", key, "beside")
		return
	elseif act == "copy-cmd" and key ~= "" then
		copy_cmd_for_host(cx, h, key)
		return
	elseif act == "duplicate" and key ~= "" and can_mutate then
		duplicate_for_host(cx, h, key)
		return
	elseif act == "delete" and key ~= "" and can_mutate then
		delete_for_host(cx, h, key)
		return
	elseif act == "reorder" and can_mutate then
		local moved_id, grp_name, idx_str = val:match("^([^\t]+)\t([^\t]*)\t(.*)$")
		if moved_id and moved_id ~= "" then
			local target_idx = tonumber(idx_str)
			if is_remote then
				cx.hosts:send(h.id, {
					rpc = "remote_reorder",
					movedId = moved_id,
					group = grp_name or "",
					targetIndex = target_idx,
				}):next(function(res, rpc_err, fresh)
					if not fresh then return end
					if type(res) == "table" and res.ok then
						ensure_remote_host_synced(fresh, h, true)
					elseif classify_remote_rpc(fresh, h.id, res, rpc_err) == "reconnecting" then
						fresh:toast("info", "SSH", L("ui.window.reconnecting"))
					else
						fresh:toast("error", "SSH", (type(res) == "table" and res.error) or rpc_err or L("ui.window.reorderFailed"))
						ensure_remote_host_synced(fresh, h, true)
					end
				end)
			elseif store.reorder_profile(moved_id, grp_name or "", target_idx) then
				refresh_local_book(cx)
			end
		end
		return
	end
end

sidebar.register(build_sidebar_model, handle_sidebar_event, is_sidebar_available, toggle_book_pane)
monitor_panel.register({
	buildSnapshot = build_monitor_snapshot,
	tunnelAction = function(cx, profile_id, _action)
		toggle_bg_tunnel(cx, cx.hosts:current(), profile_id)
	end,
	openManager = function(cx)
		open_book_pane(cx, nil)
	end,
	onShow = function(cx)
		local h = cx.hosts and cx.hosts:current()
		if h and h.kind ~= "local" then
			ensure_remote_host_synced(cx, h, true)
		else
			poll_local_tunnels(cx, true)
		end
	end,
})
updates.register(sidebar.update)

tern.on("locale", function(_, cx)
	local group = L("cmd.servers")
	for scoped in visible_servers do
		local def = server_commands[scoped]
		if def then
			def.group = group
			local meta = server_command_meta[scoped]
			if meta then
				def.description = server_command_description(meta.target, meta.group)
			end
			tern.command(def)
		end
	end
	refresh_panels(cx)
	tern.chrome.refresh()
end)

return {}
