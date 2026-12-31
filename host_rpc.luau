-- Host-side RPC handler for window sidebar, modal details/diagnostics,
-- background tunnels, and dual-installed remote Tern hosts via `cx.hosts:send`.
local store = require("./store")
local ssh = require("./ssh")
local mux = require("./mux_manager")
local ssh_tools = require("./ssh_tools")
local editor = require("./editor")
local diag = require("./diag")
local i18n = require("./i18n")
local T = i18n.t

local M = {}

function M.register(host_ctx: any)
	local windows = tern.runtime.os == "windows"
	local tunnels = host_ctx.tunnels
	local askpass_dir = host_ctx.askpass_dir
	local refresh_chrome_and_book = host_ctx.refresh_chrome_and_book
	local build_active_panes = host_ctx.build_active_panes
	local watch_remote_token = host_ctx.watch_remote_token
	local next_ready_token = host_ctx.next_ready_token
	local hostkey_state = host_ctx.hostkey_state
	local remote_pending = host_ctx.remote_pending

	local troubleshoot_sessions: { [string]: any } = {}
	local HOSTKEY_RESEND_MS = 15000
	local TROUBLESHOOT_TTL_MS = 30000

	local function prune_troubleshoot_sessions(now: number)
		for k, s in troubleshoot_sessions do
			if type(s) == "table" and not s.running and type(s.finishedAt) == "number" and (now - s.finishedAt) > TROUBLESHOOT_TTL_MS then
				troubleshoot_sessions[k] = nil
			end
		end
	end

	local function norm_key_path(raw: string): string
		local expanded = raw
		if expanded == "~" then
			expanded = ssh.home() or expanded
		elseif expanded:sub(1, 2) == "~/" or expanded:sub(1, 2) == "~\\" then
			local home = ssh.home()
			if home and home ~= "" then
				expanded = home .. expanded:sub(2)
			end
		end
		local norm = (expanded:gsub("\\", "/"):gsub("/+$", ""))
		if windows then
			norm = norm:lower()
		end
		return norm
	end

	local function has_dotdot_segment(norm: string): boolean
		return norm == ".."
			or norm:sub(1, 3) == "../"
			or norm:sub(-3) == "/.."
			or norm:find("/../", 1, true) ~= nil
	end

	local function is_allowed_fix_key_path(raw_path: string): boolean
		if raw_path == "" or raw_path:find("[%z\r\n]") then
			return false
		end
		local norm = norm_key_path(raw_path)
		if norm == "" or has_dotdot_segment(norm) then
			return false
		end
		local home = ssh.home()
		if type(home) == "string" and home ~= "" then
			local ssh_prefix = norm_key_path(home) .. "/.ssh/"
			if norm:sub(1, #ssh_prefix) == ssh_prefix then
				local rel = norm:sub(#ssh_prefix + 1)
				if rel ~= "" and rel ~= "." and rel ~= ".." and not rel:find("/", 1, true) then
					return true
				end
			end
		end
		for _, p in store.profiles(store.load()) do
			if type(p.identity) == "string" and p.identity ~= "" and norm_key_path(p.identity) == norm then
				return true
			end
		end
		local cfg_hosts = ssh.read_user_config()
		if type(cfg_hosts) == "table" then
			for _, p in cfg_hosts do
				if type(p.identity) == "string" and p.identity ~= "" and norm_key_path(p.identity) == norm then
					return true
				end
			end
		end
		return false
	end

	local function has_forwards(profile: any): boolean
		return #(profile.localForwards or {}) > 0
			or #(profile.remoteForwards or {}) > 0
			or #(profile.dynamicForwards or {}) > 0
	end

	local function tunnel_snapshot(id: string): any
		local tun = tunnels.get(id)
		if not tun then return nil end
		return {
			status = tun.status,
			serial = tun.serial,
			outages = tun.outages,
			error = tun.error or "",
		}
	end

	local function all_tunnels_map(): { [string]: any }
		local map: { [string]: any } = {}
		local book = store.load()
		for _, p in store.profiles(book) do
			local snap = tunnel_snapshot(p.id)
			if snap then map[p.id] = snap end
		end
		for _, entry in tunnels.list() do
			if type(entry.id) == "string" and entry.id ~= "" and not map[entry.id] then
				map[entry.id] = tunnel_snapshot(entry.id)
			end
		end
		return map
	end

	local function validate_askpass_path(askpass: any): (string?, string?)
		if type(askpass) ~= "string" or askpass == "" then
			return nil, nil
		end
		local expected_prefix = (askpass_dir:gsub("\\", "/"):gsub("/+$", "")) .. "/"
		local norm_ask = askpass:gsub("\\", "/")
		if windows then
			expected_prefix = expected_prefix:lower()
			norm_ask = norm_ask:lower()
		end
		if norm_ask:sub(1, #expected_prefix) ~= expected_prefix or norm_ask:find("..", 1, true) or norm_ask:find("[%z\r\n]") then
			return nil, T("ui.form.askpassPath")
		end
		return askpass, nil
	end

	local function resolve_host_askpass(profile: any, book: any, supplied: any, on_ready: (string?, string?) -> (), skip_helper: boolean?)
		local valid_supplied, supply_err = validate_askpass_path(supplied)
		if supply_err then
			on_ready(nil, supply_err)
			return
		end
		if valid_supplied then
			on_ready(valid_supplied, nil)
			return
		end
		local wanted = ssh.password_chain(profile, book)
		if #wanted == 0 then
			on_ready(nil, nil)
			return
		end
		local entries = {}
		for _, item in wanted do
			local secret = ssh.read_pending(item.id)
			if type(secret) == "string" and secret ~= "" then
				table.insert(entries, {
					id = item.id,
					user = item.user,
					host = item.host,
					secret = secret,
					solo = item.solo,
				})
			end
		end
		if #entries > 0 then
			ssh.write_askpass(profile.id, entries, function(path, ask_err)
				if ask_err or not path then
					on_ready(nil, ask_err or T("ui.form.askpassWrite"))
				else
					on_ready(path, nil)
				end
			end, skip_helper)
			return
		end
		local existing_ask = askpass_dir .. "/ask-" .. profile.id .. (if windows then ".rules" else ".sh")
		if tern.fs.exists(existing_ask) then
			on_ready(existing_ask, nil)
		else
			on_ready(nil, nil)
		end
	end

	-- Widget retries run on the owning host, just like a remote sidebar
	-- request. Never send an askpass path or credentials in a widget row.
	local function start_tunnel(id, supplied, expected, confirm, done)
		local book = store.load()
		local profile = store.resolve(id, book)
		if not profile then
			done(false, T("ui.form.profileGone"))
			return
		end
		local prob = ssh.problems(profile, book)
		if prob or not has_forwards(profile) then
			done(false, prob or i18n.t("ui.forwardNeed"))
			return
		end
		if confirm and profile.confirmConnect and not confirm(profile) then return end
		resolve_host_askpass(profile, book, supplied, function(askpass, ask_err)
			if ask_err then
				done(false, ask_err)
				return
			end
			-- A stop or a second start while askpass was being prepared wins.
			if tunnels.get(id) ~= expected then return done(false, T("ui.form.tunnelChanged")) end
			local fresh_book = store.load()
			local fresh_profile = store.resolve(id, fresh_book)
			if not fresh_profile or not has_forwards(fresh_profile)
				or (confirm and (fresh_profile.confirmConnect ~= profile.confirmConnect
					or store.target(fresh_profile) ~= store.target(profile))) then
				done(false, T("ui.form.profileChanged"))
				return
			end
			local ok, start_err = tunnels.start(fresh_profile, fresh_book, askpass, refresh_chrome_and_book)
			if ok then pcall(store.remember, id) end
			refresh_chrome_and_book()
			done(ok, start_err)
		end)
	end

	local function serialize_profile_summary(p: any, tun_map: { [string]: any }): any
		local tun = tun_map[p.id]
		local fwd_count = #(p.localForwards or {}) + #(p.remoteForwards or {}) + #(p.dynamicForwards or {})
		return {
			id = p.id,
			name = tostring(p.name or ""),
			group = tostring(p.group or ""),
			user = tostring(p.user or ""),
			host = tostring(p.host or ""),
			port = tonumber(p.port) or 22,
			target = store.target(p),
			color = tostring(p.color or ""),
			icon = tostring(p.icon or ""),
			resolvedIcon = store.resolve_icon(p),
			defaultPath = tostring(p.defaultPath or ""),
			osc7Hook = p.osc7Hook == true,
			confirmConnect = p.confirmConnect == true,
			proxyJump = tostring(p.proxyJump or ""),
			proxyCommand = tostring(p.proxyCommand or ""),
			forwardCount = fwd_count,
			searchText = editor.profile_search_text(p),
			tunnelStatus = if tun then tun.status else "",
			tunnelError = if tun then (tun.error or "") else "",
		}
	end

	local function serialize_keys(): { any }
		local keys = ssh_tools.list_public_keys()
		local out = {}
		for _, item in keys do
			table.insert(out, {
				name = item.name,
				key_path = item.key_path,
				pub_path = item.pub_path,
			})
		end
		return tern.json.array(out)
	end

	local function slot_for(session_id: any): string
		return "modal:" .. tostring(session_id or "0")
	end

	local function rpc_peer_tag(ev: HostMessage): string
		local parts = {}
		if type(ev.client) == "number" then
			table.insert(parts, "client=" .. tostring(ev.client))
		end
		if type(ev.window) == "string" and ev.window ~= "" then
			table.insert(parts, "window=" .. ev.window)
		end
		return if #parts > 0 then table.concat(parts, " ") else "local"
	end

	tern.on("message", function(ev: HostMessage, _cx: EffectCx)
		local data = if type(ev) == "table" then ev.data else nil
		if type(data) ~= "table" or type(data.rpc) ~= "string" then
			return nil
		end
		local rpc = data.rpc

		if rpc == "mux_status" then
			return { ok = true, mux = mux.status() }
		elseif rpc == "mux_install" or rpc == "mux_skip" then
			local status = mux.status()
			if not status.available or data.version ~= status.version or data.arch ~= status.arch then
				return { ok = false, error = "unsupported" }
			end
			if rpc == "mux_skip" then
				local ok = pcall(mux.skip)
				return { ok = ok, error = if ok then nil else "write" }
			end
			if type(data.source) ~= "string" then return { ok = false, error = "invalid_path" } end
			diag.log("rpc", "mux_install", tostring(data.version or ""), rpc_peer_tag(ev))
			mux.install(data.source, function(ok, reason)
				if not ok then
					diag.log("rpc", "mux_install failed", tostring(reason or ""), rpc_peer_tag(ev))
				end
				ev:reply({ ok = ok, error = reason })
			end)
			return nil
		elseif rpc == "state" then
			local book = store.load()
			local tun_map = all_tunnels_map()
			local profiles = {}
			for _, p in store.profiles(book) do
				table.insert(profiles, serialize_profile_summary(p, tun_map))
			end
			local recent = {}
			for _, rid in book.recent or {} do
				if type(rid) == "string" and rid ~= "" then
					table.insert(recent, rid)
				end
			end
			local active = if type(build_active_panes) == "function" then build_active_panes(book) else {}
			return {
				ok = true,
				isWindows = windows,
				tunnelSupported = tunnels.supported(),
				profiles = tern.json.array(profiles),
				recent = tern.json.array(recent),
				active = tern.json.array(active),
				tunnels = tun_map,
			}

		elseif rpc == "tunnels" then
			return {
				ok = true,
				tunnelSupported = tunnels.supported(),
				tunnels = all_tunnels_map(),
			}

		elseif rpc == "list_keys" then
			return {
				ok = true,
				isWindows = windows,
				keys = serialize_keys(),
			}

		elseif rpc == "editor_meta" then
			local book = store.load()
			local has_id = type(data.id) == "string" and data.id ~= ""
			local profile = if has_id then store.find(book, data.id) else nil
			if has_id and not profile then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			return {
				ok = true,
				isWindows = windows,
				keys = serialize_keys(),
				profile = profile,
			}

		elseif rpc == "inspect_get" then
			local book = store.load()
			local profile = if type(data.id) == "string" then store.find(book, data.id) else nil
			if not profile then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			local forwards = editor.format_forwards(profile)
			local hops = ssh.jump_chain_labels(profile, book)
			local allow_cm = (not windows and profile.multiplex == true) or ssh.can_use_win_mux(profile, book, "shell")
			return {
				ok = true,
				isWindows = windows,
				tunnelSupported = tunnels.supported(),
				profile = profile,
				target = store.target(profile),
				forwards = tern.json.array(forwards),
				hasForwards = #forwards > 0,
				jumpChain = tern.json.array(hops),
				tunnel = tunnel_snapshot(profile.id),
				allowCm = allow_cm,
				keys = serialize_keys(),
			}

		elseif rpc == "import_preview" then
			local found, stats, err = ssh.read_user_config()
			if err then
				return { ok = false, error = err }
			end
			if #found == 0 then
				return { ok = false, error = T("ui.form.noHosts") }
			end
			local existing: { [string]: boolean } = {}
			for _, profile in store.profiles(store.load()) do
				existing[profile.name] = true
			end
			local preview = {}
			for _, profile in found do
				table.insert(preview, {
					name = profile.name,
					target = store.target(profile),
					existing = existing[profile.name] == true,
				})
			end
			return {
				ok = true,
				found = tern.json.array(found),
				preview = tern.json.array(preview),
				stats = stats,
			}

		elseif rpc == "import_apply" then
			if type(data.profiles) ~= "table" or #data.profiles == 0 then
				return { ok = false, error = T("ui.form.selectHost") }
			end
			local added, updated = store.merge_imported(data.profiles)
			refresh_chrome_and_book()
			return { ok = true, added = added, updated = updated }

		elseif rpc == "export_config" then
			local text, count = ssh.export_config(store.load())
			return { ok = true, text = text or "", count = count or 0 }

		elseif rpc == "remote_save" then
			local err, saved_id, err_field, _staged, forget = editor.save_host_book(data.mode, data.id, data.draft)
			if err then
				return { ok = false, error = err, errorField = err_field }
			end
			for key in forget or {} do
				ssh.discard_pending(key)
				ssh.clear_askpass(key)
			end
			refresh_chrome_and_book()
			return { ok = true, id = saved_id }

		elseif rpc == "remote_quick" then
			local err, id = editor.quick_in_store(data.target, data.save == true)
			if err then
				return { ok = false, error = err }
			end
			if data.save == true then
				refresh_chrome_and_book()
			end
			return { ok = true, id = id }

		elseif rpc == "remote_duplicate" then
			if type(data.id) ~= "string" or data.id == "" then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			local new_id = store.duplicate(data.id)
			if not new_id then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			refresh_chrome_and_book()
			return { ok = true, id = new_id }

		elseif rpc == "remote_delete" then
			if type(data.id) ~= "string" or data.id == "" then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			local profile = store.find(store.load(), data.id)
			tunnels.stop(data.id)
			store.delete(data.id)
			ssh.discard_pending(data.id)
			ssh.clear_askpass(data.id)
			if profile then
				for _, step in profile.loginSteps or {} do
					local sid = ssh.login_secret_id(data.id, step.id)
					if sid then
						ssh.discard_pending(sid)
						ssh.clear_askpass(sid)
					end
				end
			end
			refresh_chrome_and_book()
			return { ok = true }

		elseif rpc == "remote_reorder" then
			if type(data.movedId) ~= "string" or data.movedId == "" then
				return { ok = false, error = T("ui.form.invalidReorder") }
			end
			local ok = store.reorder_profile(data.movedId, data.group or "", tonumber(data.targetIndex))
			if ok then
				refresh_chrome_and_book()
			end
			return { ok = ok }

		elseif rpc == "remote_copy_cmd" then
			local profile, book = store.resolve(data.id)
			if not profile then
				return { ok = false, error = T("ui.form.profileGone") }
			end
			local _cfg, argv, err = ssh.prepare(profile, book, "shell")
			if err then
				return { ok = false, error = err }
			end
			return { ok = true, command = ssh.command_line(argv, profile.name) }

		elseif rpc == "remote_prepare_launch" then
			local mode = if data.mode == "sftp" or data.mode == "forward" then data.mode else "shell"
			local how = if data.how == "beside" or data.how == "below" then data.how else "tab"
			diag.log("rpc", "prepare_launch", mode, tostring(data.id or ""), rpc_peer_tag(ev))
			local profile, book, ephemeral = store.resolve(data.id)
			if not profile then
				return { ok = false, error = T("ui.form.profileGone") }
			end
			if mode == "forward" and not has_forwards(profile) then
				return { ok = false, error = i18n.t("ui.forwardNeed") }
			end
			-- Older windows expect a launch, never an offer. Ask before generating
			-- configs or reading secrets; a second request resumes after the choice.
			if data.offerMux == true and ssh.win_mux_eligible(profile, book, mode) then
				local status = mux.status()
				if status.available and not status.installed and not status.skipped then
					return { ok = true, mux = status }
				end
			end
			local files = if windows then {} else nil
			local config, argv, err = ssh.prepare(profile, book, mode, files)
			if err then
				return { ok = false, error = err }
			end
			local sftp_config = ""
			if mode == "shell" then
				local sc = select(1, ssh.prepare(profile, book, "sftp", files))
				if type(sc) == "string" then sftp_config = sc end
			end
			local function after_files()
				resolve_host_askpass(profile, book, nil, function(askpass, _ask_err)
					local has_askpass = type(askpass) == "string" and askpass ~= ""
					if not ephemeral then
						pcall(store.remember, profile.id)
					end
					if mode == "sftp" then
						ev:reply({
							ok = true,
							launch = {
								mode = "sftp",
								how = how,
								id = profile.id,
								name = profile.name,
								host = profile.host,
								user = profile.user,
								port = profile.port,
								target = store.target(profile),
								color = profile.color,
								icon = tostring(profile.icon or ""),
								resolvedIcon = store.resolve_icon(profile),
								ephemeral = ephemeral == true,
								config = config,
								alias = ssh.alias(profile),
								askpass = askpass or "",
								initialPath = profile.defaultPath or "",
								upload = if type(data.upload) == "string" then data.upload else "",
							},
						})
						return
					end
					local title = if profile.name ~= "" and profile.name ~= profile.host then profile.name else store.target(profile)
					local ready_token = next_ready_token()
					local steps = {}
					if mode == "shell" and type(profile.loginSteps) == "table" and #profile.loginSteps > 0 and ssh.login_problems(profile) == nil then
						for _, step in profile.loginSteps do
							local secret_val = if step.secret then ssh.read_pending(ssh.login_secret_id(profile.id, step.id)) else nil
							table.insert(steps, {
								id = step.id,
								expect = step.expect,
								send = if step.secret then "" else step.send,
								secret = step.secret == true,
								secretValue = secret_val,
							})
						end
					end
					ssh.command_line(argv, title, askpass, function(command, cmd_err)
						if cmd_err or not command then
							ev:reply({ ok = false, error = cmd_err or T("ui.form.launcherWrite") })
							return
						end
						local use_win_mux = windows and mode == "shell" and ssh.is_win_mux_config(config, profile)
						local need_hostkey = has_askpass or use_win_mux or (not windows and mode == "shell")
						if watch_remote_token then
							watch_remote_token(nil, ready_token, need_hostkey, ev.window or data.window)
							-- Owned by the requesting window's poll_remote_auth.
							local entry = remote_pending and remote_pending[ready_token]
							if type(entry) == "table" then
								local req_wk = ev.window or data.window
								entry.rpc = true
								entry.windowKey = if type(req_wk) == "string" then req_wk else ""
							end
						end
						ev:reply({
							ok = true,
							launch = {
								mode = mode,
								how = how,
								id = profile.id,
								name = profile.name,
								host = profile.host,
								user = profile.user,
								port = profile.port,
								target = store.target(profile),
								color = profile.color,
								icon = tostring(profile.icon or ""),
								resolvedIcon = store.resolve_icon(profile),
								ephemeral = ephemeral == true,
								command = command,
								cwd = ssh.home() or "",
								token = ready_token,
								hasAskpass = need_hostkey,
								sftpConfig = sftp_config,
								defaultPath = profile.defaultPath or "",
								osc7Hook = profile.osc7Hook == true,
								alias = ssh.alias(profile),
								askpass = askpass or "",
								loginTimeout = profile.loginTimeout,
								loginSteps = tern.json.array(steps),
							},
						})
					end, ready_token, ev.window or data.window, { remote = true })
				end, windows and mode ~= "forward" and ssh.is_win_mux_config(config, profile))
			end
			if files and #files > 0 then
				ssh.write_windows_files(files, function(write_err)
					if write_err then
						ev:reply({ ok = false, error = write_err })
						return
					end
					after_files()
				end)
			else
				after_files()
			end
			return nil

		elseif rpc == "poll_remote_auth" then
			local ready_tokens = {}
			local hostkeys = {}
			local requester = ev.window or data.window
			if type(requester) ~= "string" then requester = "" end
			local now = tern.now()
			-- Only hand out what this window launched over RPC. Ready files of other
			-- windows, book panes or the host's own launches belong to their owners.
			local function owned(entry: any): boolean
				if type(entry) ~= "table" or entry.rpc ~= true then return false end
				local wk = if type(entry.windowKey) == "string" then entry.windowKey else ""
				return wk == requester
			end
			-- A host key prompt goes to a window waiting on one of its own launches.
			-- With no launch waiting at all (e.g. SFTP), any polling window may answer.
			local hostkey_owner, hostkey_waiters = false, false
			for _, entry in remote_pending or {} do
				if type(entry) == "table" and entry.hostkey and (entry.deadline or 0) > now then
					hostkey_waiters = true
					if owned(entry) then hostkey_owner = true end
				end
			end
			local may_take_hostkey = hostkey_owner or not hostkey_waiters
			local ok_list, names = pcall(tern.fs.list, askpass_dir)
			if ok_list and type(names) == "table" then
				local present: { [string]: boolean } = {}
				for _, name in names do present[name] = true end
				for _, name in names do
					local tok = name:match("^ready%-(.+)$")
					if tok and remote_pending and owned(remote_pending[tok]) then
						pcall(tern.fs.remove, askpass_dir .. "/" .. name)
						remote_pending[tok] = nil
						table.insert(ready_tokens, tok)
					end
				end
				for _, name in (if may_take_hostkey then names else {}) do
					local nonce = name:match("^hostkey%-(%x+)%.req$")
					local sent = if nonce and hostkey_state then hostkey_state.sent[nonce] else nil
					-- A prompt handed out over RPC may be lost with the window's callback;
					-- resend it after a while. The window drops duplicates it is showing.
					local resend = sent == nil or (type(sent) == "number" and now - sent > HOSTKEY_RESEND_MS)
					if nonce and not present["hostkey-" .. nonce .. ".ans"] and resend then
						local rok, text = pcall(tern.fs.read, askpass_dir .. "/" .. name, 8192)
						if rok and type(text) == "string" and text ~= "" then
							if hostkey_state then hostkey_state.sent[nonce] = now end
							table.insert(hostkeys, { nonce = nonce, text = text })
							break
						end
					end
				end
			end
			return {
				ok = true,
				ready = tern.json.array(ready_tokens),
				hostkeys = tern.json.array(hostkeys),
			}

		elseif rpc == "answer_hostkey" then
			local nonce = if type(data.nonce) == "string" then data.nonce:match("^(%x+)$") else nil
			local ans = data.answer
			if not nonce then return { ok = false } end
			if hostkey_state then
				hostkey_state.sent[nonce] = nil
				if hostkey_state.modal and hostkey_state.modal.nonce == nonce then
					hostkey_state.modal = nil
				end
			end
			if ans == "yes" or ans == "no" or (type(ans) == "string" and ans:match("^replace SHA256:[A-Za-z0-9%+/=]+$") ~= nil) then
				pcall(tern.fs.write, askpass_dir .. "/hostkey-" .. nonce .. ".ans", nonce .. " " .. ans)
				return { ok = true }
			end
			return { ok = false }

		elseif rpc == "tunnel_toggle" then
			if not tunnels.supported() then
				return { ok = false, error = i18n.t("ui.bgTunnelUnsupported") }
			end
			local id = data.id
			if type(id) ~= "string" or id == "" then
				return { ok = false, error = i18n.t("ui.pick") }
			end
			diag.log("rpc", "tunnel_toggle", id, rpc_peer_tag(ev))
			local existing = tunnels.get(id)
			if existing and (existing.status == "active" or existing.status == "starting" or existing.status == "reconnecting") then
				tunnels.stop(id)
				refresh_chrome_and_book()
				return { ok = true, running = false, notice = i18n.t("ui.bgTunnelStopped"), tunnel = nil }
			end
			if data.stopOnly == true then
				return { ok = true, running = false, tunnel = tunnel_snapshot(id) }
			end
			start_tunnel(id, data.askpass, existing, nil, function(ok, start_err)
				ev:reply({
					ok = ok,
					running = ok,
					error = if not ok then start_err or T("ui.form.startTunnelFailed") else nil,
					notice = if ok then i18n.t("ui.bgTunnelStarting") else nil,
					tunnel = tunnel_snapshot(id),
				})
			end)
			return nil

		elseif rpc == "gen_ed25519" then
			ssh_tools.generate_ed25519(function(res)
				ev:reply({
					ok = res ~= nil and res.ok == true,
					result = res,
					keys = serialize_keys(),
				})
			end)
			return nil

		elseif rpc == "probe" then
			local book = store.load()
			local profile = if type(data.id) == "string" then store.find(book, data.id) else nil
			if not profile then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			ssh_tools.inspect_and_probe(slot_for(data.session), profile, book, function(res)
				ev:reply({ ok = true, probe = res })
			end)
			return nil

		elseif rpc == "troubleshoot_start" then
			prune_troubleshoot_sessions(tern.now())
			local book = store.load()
			local profile = if type(data.id) == "string" then store.find(book, data.id) else nil
			if not profile then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			local slot = slot_for(data.session)
			ssh_tools.cancel(slot)
			local state = {
				running = true,
				lines = tern.json.array(),
				diagnoses = tern.json.array(),
				notice = T("ui.form.streaming"),
			}
			troubleshoot_sessions[slot] = state
			ssh_tools.troubleshoot(slot, profile, book, function(_line, tail)
				if troubleshoot_sessions[slot] ~= state then return end
				state.lines = tern.json.array(tail or {})
			end, function(res)
				if troubleshoot_sessions[slot] ~= state then return end
				state.running = false
				state.finishedAt = tern.now()
				state.lines = tern.json.array((res and res.lines) or state.lines or {})
				state.diagnoses = tern.json.array((res and res.diagnoses) or {})
				state.notice = if res and res.ok
					then T("ui.form.troubleshootSuccess")
					elseif res and res.error then res.error
					else T("ui.form.troubleshootExit", { status = res and res.status or -1 })
				tern.timer(TROUBLESHOOT_TTL_MS, function()
					if troubleshoot_sessions[slot] == state then
						troubleshoot_sessions[slot] = nil
					end
				end)
			end)
			return { ok = true, started = true }

		elseif rpc == "troubleshoot_poll" then
			prune_troubleshoot_sessions(tern.now())
			local slot = slot_for(data.session)
			local state = troubleshoot_sessions[slot]
			if not state then
				return { ok = true, running = false, lines = tern.json.array(), diagnoses = tern.json.array(), notice = "" }
			end
			if not state.running and not state.cleanupScheduled then
				state.cleanupScheduled = true
				tern.timer(2000, function()
					if troubleshoot_sessions[slot] == state then
						troubleshoot_sessions[slot] = nil
					end
				end)
			end
			return {
				ok = true,
				running = state.running == true,
				lines = tern.json.array(state.lines or {}),
				diagnoses = tern.json.array(state.diagnoses or {}),
				notice = state.notice or "",
			}

		elseif rpc == "tools_stop" then
			local slot = slot_for(data.session)
			local stopped = ssh_tools.cancel(slot)
			local state = troubleshoot_sessions[slot]
			if state then
				state.running = false
				state.notice = if stopped then T("ui.form.stopped") else state.notice
			end
			troubleshoot_sessions[slot] = nil
			return { ok = true, stopped = stopped }

		elseif rpc == "fix_key" then
			local key_path = if type(data.keyPath) == "string" then data.keyPath else ""
			if key_path == "" then
				return { ok = false, error = T("ui.form.missingPath") }
			end
			if not is_allowed_fix_key_path(key_path) then
				return { ok = false, error = T("ui.form.disallowedPath") }
			end
			ssh_tools.fix_key_mode(key_path, function(res)
				ev:reply({ ok = res ~= nil and res.ok == true, result = res })
			end)
			return nil

		elseif rpc == "reset_hostkey" then
			local book = store.load()
			local profile = if type(data.id) == "string" then store.find(book, data.id) else nil
			if not profile then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			ssh_tools.reset_hostkey(profile, function(res)
				ev:reply({ ok = res ~= nil and res.ok == true, result = res })
			end)
			return nil

		elseif rpc == "cm_check" or rpc == "cm_exit" then
			local book = store.load()
			local profile = if type(data.id) == "string" then store.find(book, data.id) else nil
			if not profile then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			local fn = if rpc == "cm_check" then ssh_tools.control_status else ssh_tools.control_exit
			fn(profile, book, function(res)
				ev:reply({ ok = true, control = res })
			end)
			return nil

		elseif rpc == "deploy_key" then
			local book = store.load()
			local profile = if type(data.id) == "string" then store.find(book, data.id) else nil
			if not profile then
				return { ok = false, error = i18n.t("ui.gone") }
			end
			-- Security: match pubPath only against discovered ~/.ssh/*.pub keys.
			local chosen = nil
			for _, item in ssh_tools.list_public_keys() do
				if item.pub_path == data.pubPath or item.name == data.keyName then
					chosen = item
					break
				end
			end
			if not chosen then
				return { ok = false, error = T("ui.form.publicKeyMissing") }
			end
			resolve_host_askpass(profile, book, data.askpass, function(askpass, ask_err)
				if ask_err then
					ev:reply({ ok = false, error = ask_err })
					return
				end
				ssh_tools.deploy_public_key(slot_for(data.session), profile, book, chosen.pub_path, askpass, function(res)
					ev:reply({ ok = true, deploy = res })
				end)
			end)
			return nil
		end

		diag.log("rpc", "unknown", rpc, rpc_peer_tag(ev))
		return { ok = false, error = "Unknown SSH RPC: " .. rpc }
	end)

	return function(entry, confirm, done)
		if tunnels.get(entry.id) ~= entry or entry.status ~= "error" then return end
		start_tunnel(entry.id, nil, entry, confirm, done)
	end
end

return M
