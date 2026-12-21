-- SSH book service. Only explicit Save mutates a profile. Credentials are
-- write-only from the pane; neither the model nor persisted drafts contain them.
local store = require("./store")
local ssh = require("./ssh")
local ssh_tools = require("./ssh_tools")
local mux_manager = require("./mux_manager")
local editor = require("./editor")
local i18n = require("./i18n")

local M = {}

local SECTIONS = {
	{ key = "connect", ids = { "name", "group", "host", "port", "color" } },
	{ key = "auth", ids = { "user", "password", "identity", "agent" } },
	{ key = "jump", ids = { "proxyJump", "proxyCommand" } },
	{ key = "forward", ids = { "localForwards", "remoteForwards", "dynamicForwards" } },
	{ key = "login", ids = { "loginSteps", "loginTimeout" } },
	{ key = "advanced", ids = { "remoteCommand", "defaultPath", "osc7Hook", "env", "keepalive", "x11", "multiplex", "useDefaults", "acceptNew", "confirmConnect", "extra" } },
}

local function field_for(id)
	for _, field in store.fields do
		if field.id == id then return field end
	end
	return nil
end

local function L(key) return i18n.t(key) end
local function F(key, vars) return i18n.t(key, vars) end
local function label(id) return L("f." .. id) end
local function hint(id)
	if id == "password" or id == "color" or id == "agent" or id == "x11" then return nil end
	return L("h." .. id)
end
local function color_name(color) return i18n.t(if color == "" then "color.none" else "color." .. color) end

local function section_for(id)
	for index, section in SECTIONS do
		for _, key in section.ids do
			if key == id then return index end
		end
	end
	return 1
end

-- Tern ranges are zero-based UTF-16, Luau strings are UTF-8 bytes.
local function units(text)
	local count = 0
	for _, cp in utf8.codes(text) do count += if cp > 0xFFFF then 2 else 1 end
	return count
end

local function byte_at(text, offset)
	local count = 0
	for at, cp in utf8.codes(text) do
		local width = if cp > 0xFFFF then 2 else 1
		if count + width > offset then return at, count end
		count += width
	end
	return #text + 1, count
end

local function focus_id(state, id)
	state.focus = id
	state.focusRequest = (state.focusRequest or 0) + 1
	state.focusTarget = id
end

local function fresh()
	return { sel = "", row = 1, query = "", quick = "", mode = "list" :: string, section = 1,
		values = {}, dirty = {}, secrets = {}, clear = {}, cursors = {}, resets = {},
		collapsed = {}, focus = "", notice = "", isNew = false, confirmDiscard = false, lastWindow = nil :: string?,
		pendingConnect = nil :: any, pendingMux = nil :: any, tools = nil :: any, discoveredKeys = nil :: any, generatingKey = false }
end

local function copy_steps(steps)
	local result = {}
	for _, step in steps or {} do
		table.insert(result, { id = step.id, expect = step.expect, send = if step.secret then "" else step.send, secret = step.secret == true })
	end
	return result
end

local function step_for(state, id)
	for index, step in state.values.loginSteps or {} do
		if step.id == id then return step, index end
	end
	return nil, nil
end

local function saved_step(profile, id)
	for _, step in if profile then profile.loginSteps or {} else {} do
		if step.id == id then return step end
	end
	return nil
end

local function step_path(id, part)
	return "main.shell.form.fields.loginSteps.steps." .. id .. ".inputs." .. part .. ".input"
end

local function hydrate(state, profile)
	state.values, state.dirty, state.secrets, state.clear = {}, {}, {}, {}
	state.cursors, state.resets = {}, {}
	state.draftId = (state.draftId or 0) + 1
	for _, field in store.fields do
		if field.kind ~= "secret" then
			state.values[field.id] = if field.kind == "steps" then copy_steps(profile[field.id]) elseif field.kind == "bool" or field.kind == "color" then profile[field.id] else store.field_text(profile, field)
		end
	end
	state.stepSeq = state.stepSeq or 0
	for _, step in state.values.loginSteps or {} do
		state.stepSeq = math.max(state.stepSeq, tonumber(step.id:match("^s(%d+)$")) or 0)
	end
end

local function has_forwards(profile)
	return #(profile.localForwards or {}) > 0
		or #(profile.remoteForwards or {}) > 0
		or #(profile.dynamicForwards or {}) > 0
end

local function matches(profile, query)
	if query == "" then return true end
	local hay = table.concat({ profile.name, profile.group, profile.user, profile.host, profile.proxyJump, tostring(profile.port),
		table.concat(profile.localForwards, " "), table.concat(profile.remoteForwards, " "), table.concat(profile.dynamicForwards, " ") }, " "):lower()
	return hay:find(query, 1, true) ~= nil
end

local function input_path(id)
	return "main.shell.form.fields." .. id .. ".input"
end

local function toggle_step_secret(state, id, enabled)
	local step = step_for(state, id)
	if not step or step.secret == enabled then return end
	local key = "step." .. id
	if not enabled then state.clear[key] = true end
	step.secret, step.send = enabled, ""
	state.secrets[key] = ""
	state.resets[key] = (state.resets[key] or 0) + 1
	state.cursors[key], state.cursors["send." .. id] = 0, 0
	state.dirty.loginSteps = true
end

-- A serializable layout, not a host surface. The pane owns native nodes,
-- focus, text selection, undo, drag/drop and keyboard bindings.
local function node(tag, props, children)
	props.tag, props.children = tag, children
	return props
end

local function stack(children)
	return node("col", {}, children)
end

function M.register(host_ctx: any)
	local windows = tern.runtime.os == "windows"
	local launched = host_ctx.launched
	local injected_panes = host_ctx.injected_panes
	local pane_peers = host_ctx.pane_peers
	local hostkey_state = host_ctx.hostkey_state
	local tunnels = host_ctx.tunnels
	local askpass_dir = host_ctx.askpass_dir
	local peer_for = host_ctx.peer_for
	local open_in_window = host_ctx.open_in_window
	local watch_remote_token = host_ctx.watch_remote_token
	local next_ready_token = host_ctx.next_ready_token
	local find_idle_shell_pane = host_ctx.find_idle_shell_pane
	local wrap_for_shell = host_ctx.wrap_for_shell
	local refresh_chrome_and_book = host_ctx.refresh_chrome_and_book
	local build_active_panes = host_ctx.build_active_panes
	local mark_launched = host_ctx.mark_launched
	local set_active_cx = host_ctx.set_active_cx

	local turn_book = nil
	local function clear_turn_book()
		turn_book = nil
	end
	local function load_book()
		if turn_book then return turn_book end
		turn_book = store.load()
		tern.timer(0, clear_turn_book)
		return turn_book
	end
	local function invalidate_book()
		turn_book = nil
	end
	local function current(state, book)
		return store.find(book or load_book(), state.sel)
	end
	local function window_for(state, cx)
		local peer = peer_for(cx)
		local wk = if state and type(state.lastWindow) == "string" and state.lastWindow ~= "" then state.lastWindow else nil
		if not wk and peer and type(peer.windowKey) == "string" and peer.windowKey ~= "" then
			wk = peer.windowKey
		end
		return wk
	end

	local function set_hostkey_status(cx)
		if not cx or not cx.status then return end
		local is_changed = hostkey_state.modal ~= nil and hostkey_state.modal.changed == true
		local msg = if is_changed
			then L("ui.book.changedStatus")
			else L("ui.book.verifyStatus")
		if hostkey_state.status_active and hostkey_state.status_pane == cx.pane and hostkey_state.status_message == msg then return end
		pcall(function()
			cx:status("blocked", { kind = "auth", msg = msg })
		end)
		hostkey_state.status_active = true
		hostkey_state.status_pane = cx.pane
		hostkey_state.status_cx = cx
		hostkey_state.status_changed = is_changed
		hostkey_state.status_message = msg
	end

	local function clear_hostkey_status(cx)
		if cx and cx.status then
			pcall(function() cx:status(nil) end)
		end
		local prev_cx = hostkey_state.status_cx
		if prev_cx and prev_cx ~= cx and prev_cx.status then
			pcall(function() prev_cx:status(nil) end)
		end
		hostkey_state.status_active = false
		hostkey_state.status_pane = nil
		hostkey_state.status_cx = nil
		hostkey_state.status_changed = nil
		hostkey_state.status_message = nil
	end

	local function restore(saved)
		local state = fresh()
		if type(saved) ~= "table" then return state end
		state.sel = if type(saved.sel) == "string" then saved.sel else ""
		state.row = tonumber(saved.row) or 1
		state.query = if type(saved.query) == "string" then saved.query else ""
		state.quick = if type(saved.quick) == "string" then saved.quick else ""
		state.mode = if saved.mode == "edit" or saved.mode == "quick" then saved.mode else "list"
		state.section = math.clamp(tonumber(saved.section) or 1, 1, #SECTIONS)
		state.isNew = saved.isNew == true
		if type(saved.collapsed) == "table" then
			for k, v in saved.collapsed do
				if type(k) == "string" and v == true then state.collapsed[k] = true end
			end
		end
		if state.mode == "edit" then
			local profile = if state.isNew then store.blank() else current(state)
			if not profile then state.mode = "list"; return state end
			hydrate(state, profile)
			for _, field in store.fields do
				local value = if type(saved.values) == "table" then saved.values[field.id] else nil
				if ((field.kind == "text" or field.kind == "lines" or field.kind == "port" or field.kind == "color") and type(value) == "string") or (field.kind == "bool" and type(value) == "boolean") then
					state.values[field.id] = value
					state.dirty[field.id] = type(saved.dirty) == "table" and saved.dirty[field.id] == true
				end
				if field.kind == "steps" and type(value) == "table" then
					local steps, seen = {}, {}
					for _, step in value do
						if type(step) == "table" and type(step.id) == "string" and step.id:match("^[%w]+$") and not seen[step.id] and type(step.expect) == "string" and type(step.send) == "string" and #steps < 32 then
							seen[step.id] = true
							table.insert(steps, { id = step.id, expect = step.expect, send = if step.secret then "" else step.send, secret = step.secret == true })
							state.stepSeq = math.max(state.stepSeq, tonumber(step.id:match("^s(%d+)$")) or 0)
						end
					end
					state.values.loginSteps = steps
					state.dirty.loginSteps = type(saved.dirty) == "table" and saved.dirty.loginSteps == true
				end
			end
			-- Migrate the old single-field draft without importing any secret.
			local old = store.fields[tonumber(saved.field) or 0]
			if type(saved.values) ~= "table" and old and old.kind ~= "secret" and old.kind ~= "steps" and old.kind ~= "bool" and old.kind ~= "color" and type(saved.draft) == "string" then
				state.values[old.id], state.dirty[old.id] = saved.draft, true
				state.section = section_for(old.id)
			end
			state.stepSeq = math.max(state.stepSeq, tonumber(saved.stepSeq) or 0)
			for key, clear in if type(saved.stepClear) == "table" then saved.stepClear else {} do
				if type(key) == "string" and key:match("^step%.[%w]+$") and clear == true then state.clear[key] = true end
			end
			if saved.pwClear == true then state.clear.password = true end
			state.discoveredKeys = ssh_tools.list_public_keys()
			state.notice = L("ui.restored")
		end
		return state
	end

	local function el(tag, class, children, text)
		return node(tag, { class = class, text = text }, children)
	end

	local function badge(text, tone)
		return el("div", "ssh-badge ssh-" .. tone, nil, text)
	end

	local function code(text, language)
		return el("pre", "ssh-code ssh-" .. language, nil, text)
	end

	local function button(text, act, class, key, opts)
		return node("button", { text = text, key = key or (if not act:find("=", 1, true) then act else nil), class = "ssh-button " .. (class or ""),
			disabled = opts and opts.disabled or nil,
			busy = opts and opts.busy or nil,
			icon = opts and opts.icon or nil,
			keys = opts and opts.keys or nil,
			size = opts and opts.size or nil,
			actions = { click = act } })
	end

	local function note(state)
		return if state.notice ~= "" then el("div", "ssh-notice", nil, state.notice) else el("div", "ssh-empty")
	end

	local function sync_profiles_to_window(cx, state)
		local peer = peer_for(cx)
		if not peer or not peer.ready or peer.isLocal or not cx then return end
		local book = load_book()
		local items = {}
		for _, p in store.profiles(book) do
			local fwd_count = #(p.localForwards or {}) + #(p.remoteForwards or {}) + #(p.dynamicForwards or {})
			table.insert(items, {
				id = p.id,
				name = p.name,
				group = p.group,
				user = p.user,
				host = p.host,
				port = p.port,
				color = p.color,
				confirmConnect = p.confirmConnect == true,
				proxyJump = p.proxyJump,
				forwardCount = fwd_count,
				searchText = editor.profile_search_text(p),
				defaultPath = p.defaultPath,
				osc7Hook = p.osc7Hook == true,
			})
		end
		local payload: { [string]: any } = {
			profiles = tern.json.array(items),
			recent = tern.json.array(book.recent or {}),
		}
		if type(build_active_panes) == "function" then
			payload.active = tern.json.array(build_active_panes(book))
		end
		if cx.pane ~= nil then
			payload.bookPane = tostring(cx.pane)
		end
		open_in_window(cx, ssh.url("sync", ssh.encode_url_payload(payload), "tab"), window_for(state, cx))
	end

	local function launch_on_host(state, cx, profile, book, ephemeral, mode, how, local_upload, wk)
		local files = if windows then {} else nil
		local config, argv, err = ssh.prepare(profile, book, mode, files)
		if err then
			state.notice = err
			if cx then cx:render() end
			return
		end
		local sftp_config = ""
		if mode == "shell" then
			local sc = select(1, ssh.prepare(profile, book, "sftp", files))
			if type(sc) == "string" then sftp_config = sc end
		end
		local wanted = ssh.password_chain(profile, book)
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
		local function finish_with_askpass(askpass)
			local peer = peer_for(cx)
			local is_window_ready = peer ~= nil and peer.ready == true
			local has_askpass = type(askpass) == "string" and askpass ~= ""
			if mode == "sftp" then
				watch_remote_token(cx, nil, true, wk)
				if is_window_ready then
					local payload = ssh.encode_url_payload({
						mode = "sftp",
						how = how,
						id = profile.id,
						name = profile.name,
						host = profile.host,
						user = profile.user,
						port = profile.port,
						target = store.target(profile),
						color = profile.color,
						ephemeral = ephemeral == true,
						config = config,
						alias = ssh.alias(profile),
						askpass = askpass or "",
						initialPath = profile.defaultPath or "",
						upload = local_upload or "",
					})
					open_in_window(cx, ssh.url("launch", payload, how), wk)
				else
					pcall(tern.kv.set, "sftp_launch", tern.json.array({
						profile.id,
						profile.name,
						config,
						ssh.alias(profile),
						askpass or "",
						profile.defaultPath or "",
						local_upload or "",
					}))
					state.notice = F("ui.book.sftpReady", { target = if profile.name ~= "" then profile.name else store.target(profile) })
					cx:toast("info", L("ui.book.sftpTitle"), L("ui.book.sftpHint"))
					cx:render()
				end
				return
			end
			local title = if profile.name ~= "" and profile.name ~= profile.host then profile.name else store.target(profile)
			local target_pane, target_shell
			if not is_window_ready then
				target_pane, target_shell = find_idle_shell_pane(cx and cx.pane)
			end
			local use_win_mux = windows and mode == "shell" and ssh.is_win_mux_config(config, profile)
			local need_hostkey_watch = has_askpass or use_win_mux or (not windows and mode == "shell")
			if not is_window_ready and not target_pane then
				if need_hostkey_watch then watch_remote_token(cx, nil, true, wk) end
				ssh.command_line(argv, title, askpass, function(clean_cmd, cmd_err)
					if cmd_err or not clean_cmd then
						state.notice = cmd_err or L("ui.book.launcherMissing")
						if cx then cx:render() end
						return
					end
					cx:copy(clean_cmd)
					cx:toast("info", L("ui.book.commandCopied"), L("ui.book.pasteCommand"))
				end, nil, nil, { direct = true, no_exec = true })
				return
			end
			local ready_token = next_ready_token()
			local steps = {}
			local expect_steps = {}
			if mode == "shell" and type(profile.loginSteps) == "table" and #profile.loginSteps > 0 and ssh.login_problems(profile) == nil then
				for _, step in profile.loginSteps do
					local secret_val = if step.secret then ssh.read_pending(ssh.login_secret_id(profile.id, step.id)) else nil
					if is_window_ready then
						table.insert(steps, {
							id = step.id,
							expect = step.expect,
							send = if step.secret then "" else step.send,
							secret = step.secret == true,
							secretValue = secret_val,
						})
					else
						table.insert(expect_steps, {
							expect = if ssh.prompt_suffix(step.expect):find("%S") then ssh.prompt_suffix(step.expect) else "",
							send = if step.secret then (secret_val or "") else step.send,
							secret = step.secret == true,
						})
					end
				end
			end
			if mode == "shell" and not is_window_ready and profile.osc7Hook == true and store.trim(profile.remoteCommand) == "" then
				table.insert(expect_steps, {
					expect = "",
					send = ssh.osc7_hook_command(),
					secret = false,
				})
			end
			local function emit_command(expect_spec_path)
				local cmd_opts = {
					remote = true,
					expect_spec = expect_spec_path,
					no_exec = not is_window_ready and target_pane ~= nil,
				}
				ssh.command_line(argv, title, askpass, function(command, cmd_err)
					if cmd_err or not command then
						state.notice = cmd_err or L("ui.book.launcherMissing")
						if cx then cx:render() end
						return
					end
					watch_remote_token(cx, if is_window_ready then ready_token else nil, need_hostkey_watch, wk)
					if is_window_ready then
						local payload = ssh.encode_url_payload({
							mode = mode,
							how = how,
							id = profile.id,
							name = profile.name,
							host = profile.host,
							user = profile.user,
							port = profile.port,
							target = store.target(profile),
							color = profile.color,
							ephemeral = ephemeral == true,
							command = command,
							cwd = ssh.home() or "",
							token = ready_token,
							hasAskpass = has_askpass,
							sftpConfig = sftp_config,
							defaultPath = profile.defaultPath or "",
							osc7Hook = profile.osc7Hook == true,
							alias = ssh.alias(profile),
							askpass = askpass or "",
							loginTimeout = profile.loginTimeout,
							loginSteps = tern.json.array(steps),
						})
						open_in_window(cx, ssh.url("launch", payload, how), wk)
					elseif target_pane then
						if type(mark_launched) == "function" then
							mark_launched(target_pane, profile.id, mode, true)
						else
							local key = tostring(target_pane)
							launched[key] = profile.id
							injected_panes[key] = true
						end
						local shell_cmd = wrap_for_shell(command, target_shell)
						pcall(tern.pane.write, target_pane, (if windows then "" else "\x15") .. shell_cmd .. "\r")
						cx:toast("info", L("ui.book.started"), store.target(profile))
						refresh_chrome_and_book()
					end
				end, ready_token, nil, cmd_opts)
			end
			if not is_window_ready and #expect_steps > 0 and not windows then
				local spec_path = askpass_dir .. "/expect-" .. ready_token .. ".json"
				local spec_json = tern.json.encode({
					timeout = tonumber(profile.loginTimeout) or 30,
					ready_file = askpass_dir .. "/ready-" .. ready_token,
					steps = tern.json.array(expect_steps),
				})
				ssh.write_private(spec_path, spec_json, function(spec_err)
					emit_command(if spec_err then nil else spec_path)
				end)
			else
				emit_command(nil)
			end
		end
		local function write_creds()
			if #entries == 0 then
				if #wanted > 0 then
					local existing_ask = askpass_dir .. "/ask-" .. profile.id .. (if windows then ".rules" else ".sh")
					local all_pw = tern.fs.exists(existing_ask) and (windows or tern.fs.exists(askpass_dir .. "/.pw-split-v1"))
					if all_pw then
						for _, item in wanted do
							if not tern.fs.exists(askpass_dir .. "/pw-" .. item.id) then
								all_pw = false
								break
							end
						end
					end
					if all_pw then
						finish_with_askpass(existing_ask)
						return
					end
					if cx then
						cx:toast("info", L("toast.askTitle"), L("toast.askBody"))
					end
				end
				finish_with_askpass(nil)
				return
			end
			local skip_helper = windows and (mode == "shell" or mode == "sftp") and ssh.is_win_mux_config(config, profile)
			ssh.write_askpass(profile.id, entries, function(path, ask_err)
				if ask_err or not path then
					if cx then cx:toast("error", L("toast.password"), ask_err or L("ui.book.askpassMissing")) end
					finish_with_askpass(nil)
					return
				end
				finish_with_askpass(path)
			end, skip_helper)
		end
		if files then
			ssh.write_windows_files(files, function(write_err)
				if write_err then
					if cx then cx:toast("error", L("toast.openFail"), write_err) end
					return
				end
				write_creds()
			end)
		else
			write_creds()
		end
	end

	local function go(state, cx, id, mode, how, local_upload, interactive)
		set_active_cx(cx)
		local peer = peer_for(cx)
		if peer and peer.ready and peer.isLocal and not local_upload then
			open_in_window(cx, ssh.url(mode, id, how), window_for(state, cx))
			return
		end
		local profile, book, ephemeral = store.resolve(id, load_book())
		if not profile then
			state.notice = L("ui.book.gone")
			if cx then cx:render() end
			return
		end
		local wk = window_for(state, cx)
		-- Window requests and startup arguments can run in a hidden book.
		-- Only a connection initiated in the book itself can wait for consent.
		if interactive and windows and cx and cx.pane and ssh.win_mux_eligible(profile, book, mode) then
			local status = mux_manager.status()
			if status.available and not status.installed and not status.skipped then
				state.pendingMux = {
					status = status, target = store.target(profile), previous = state.mode,
					resume = function(nextCx)
						launch_on_host(state, nextCx, profile, book, ephemeral, mode, how, local_upload, wk)
					end,
				}
				state.mode = "confirm-mux"
				focus_id(state, "")
				return
			end
		end
		launch_on_host(state, cx, profile, book, ephemeral, mode, how, local_upload, wk)
	end

	local function answer_mux(state, cx, choice)
		local pending = state.pendingMux
		if not pending or pending.busy or hostkey_state.modal then return end
		local function finish(ok, message)
			if state.pendingMux ~= pending then return end
			state.pendingMux, state.mode = nil, pending.previous
			if not ok then
				cx:toast("error", L("ui.book.muxFailed"), message)
			end
			pending.resume(cx)
			cx:render()
		end
		if choice == "mux-install" then
			pending.busy = true
			mux_manager.install("", finish)
		elseif choice == "mux-skip" then
			if not pcall(mux_manager.skip) then cx:toast("warning", L("mux.title"), L("mux.save")) end
			finish(true, "")
		elseif choice == "mux-cancel" then
			state.pendingMux, state.mode = nil, pending.previous
		end
	end

	local function pane_is_live(cx)
		if not cx or not cx.pane then return false end
		local ok, list = pcall(tern.pane.list)
		if not ok or type(list) ~= "table" then return false end
		for _, p in list do
			if p.pane == cx.pane then return true end
		end
		return false
	end

	local function format_forwards(profile)
		local rules = {}
		for _, r in profile.localForwards do table.insert(rules, "L " .. r) end
		for _, r in profile.remoteForwards do table.insert(rules, "R " .. r) end
		for _, r in profile.dynamicForwards do table.insert(rules, "D " .. r) end
		return rules
	end

	local function begin_edit(state, index)
		local profile = current(state)
		if not profile then state.notice = L("ui.pick"); return end
		hydrate(state, profile)
		state.discoveredKeys = ssh_tools.list_public_keys()
		state.generatingKey = false
		state.confirmDiscard = false
		state.mode, state.isNew, state.notice = "edit", false, ""
		state.section = section_for((store.fields[index or 1] or store.fields[1]).id)
		state.focus = ""
	end

	local function begin_new(state, duplicate)
		local profile = if duplicate then current(state) else store.blank()
		if not profile then return end
		hydrate(state, profile)
		for _, step in state.values.loginSteps or {} do
			if step.secret then step.secret, step.send = false, "" end
		end
		state.discoveredKeys = ssh_tools.list_public_keys()
		state.generatingKey = false
		state.confirmDiscard = false
		state.mode, state.isNew, state.notice = "edit", true, ""
		state.section, state.focus = 1, ""
		state.values.name = if duplicate then profile.name .. L("ui.copySuffix") else L("ui.newProfile")
	end

	local function cancel_edit(state, cx)
		state.values, state.dirty, state.secrets, state.clear, state.resets = {}, {}, {}, {}, {}
		state.discoveredKeys, state.generatingKey, state.confirmDiscard = nil, false, false
		state.mode, state.isNew, state.notice, state.focus = "list", false, "", ""
		focus_id(state, "")
	end

	local function has_unsaved_draft(state): boolean
		if state.mode ~= "edit" then return false end
		for _, changed in state.dirty or {} do
			if changed then return true end
		end
		for _, secret in state.secrets or {} do
			if type(secret) == "string" and secret ~= "" then return true end
		end
		for _, cleared in state.clear or {} do
			if cleared then return true end
		end
		return false
	end

	local function request_cancel_edit(state, cx)
		if has_unsaved_draft(state) and not state.confirmDiscard then
			state.confirmDiscard = true
			focus_id(state, "")
			return
		end
		cancel_edit(state, cx)
	end

	local function execute_open_selected(state, cx, profile, mode, how)
		state.notice = ""
		store.remember(profile.id)
		invalidate_book()
		go(state, cx, profile.id, mode, how, nil, true)
	end

	local function prompt_confirm_connect(state, cx, profile, action_kind, how)
		state.pendingConnect = {
			id = profile.id,
			name = profile.name,
			target = store.target(profile),
			action = action_kind,
			how = how,
			forwards = format_forwards(profile),
		}
		state.mode = "confirm-connect"
		focus_id(state, "")
	end

	local function open_selected(state, cx, mode, how)
		local book = load_book()
		local profile = current(state, book)
		if not profile then state.notice = L("ui.pick"); return end
		local err = ssh.problems(profile, book)
		if err then begin_edit(state, 3); state.notice = err; return end
		if mode == "forward" and not has_forwards(profile) then
			begin_edit(state, 1)
			state.section = section_for("localForwards")
			state.notice = L("ui.forwardNeed")
			return
		end
		if profile.confirmConnect == true and (mode == "shell" or mode == "forward") then
			prompt_confirm_connect(state, cx, profile, mode, how)
			return
		end
		execute_open_selected(state, cx, profile, mode, how)
	end

	local function forget_secret(state, cx, id)
		if not id then return end
		ssh.take_pending(id)
		ssh.clear_askpass(id)
		local peer = peer_for(cx)
		if peer and peer.ready and peer.isLocal and cx then
			open_in_window(cx, ssh.url("forget", id, "tab"), window_for(state, cx))
		end
	end

	local function delete_selected(state, cx)
		local id = state.sel
		local profile = current(state)
		tunnels.stop(id)
		store.delete(id)
		invalidate_book()
		forget_secret(state, cx, id)
		for _, step in if profile then profile.loginSteps or {} else {} do
			forget_secret(state, cx, ssh.login_secret_id(id, step.id))
		end
		state.sel, state.mode, state.notice = "", "list", L("ui.deleted")
		sync_profiles_to_window(cx, state)
		refresh_chrome_and_book()
	end

	local function save_edit(state, cx, connect)
		local book = store.load()
		local previous = if state.isNew then nil else store.find(book, state.sel)
		if not state.isNew and not previous then state.notice = L("ui.gone"); return false end
		local candidate = store.blank()
		if previous then
			for key, value in previous do candidate[key] = value end
		end
		candidate.id = if state.isNew then "draft" else state.sel
		for _, field in store.fields do
			if field.kind ~= "secret" and (state.isNew or state.dirty[field.id]) then
				local value = state.values[field.id]
				if field.kind == "bool" then candidate[field.id] = value == true
				elseif field.kind == "color" then candidate[field.id] = value or ""
				elseif field.kind == "steps" then candidate[field.id] = copy_steps(value)
				else
					local err = store.apply(candidate, field, value or "")
					if err then state.section = section_for(field.id); state.notice = label(field.id) .. L("ui.fieldSep") .. err; return false end
				end
			end
			if field.kind == "secret" then
				local secret = state.secrets[field.id] or ""
				if #secret > 1024 or secret:find("[\r\n]") then state.section = section_for(field.id); state.notice = L("ui.passwordLine"); return false end
				if state.isNew or state.clear[field.id] then candidate[field.id] = false end
				if secret ~= "" then candidate[field.id] = true end
			end
		end
		candidate.loginSteps = copy_steps(candidate.loginSteps)
		for index, step in candidate.loginSteps do
			if not step.secret then continue end
			local key = "step." .. step.id
			local secret = state.secrets[key] or ""
			local old = saved_step(previous, step.id)
			if #secret > 1024 or secret:find("[%c]") then
				state.section, state.notice = 5, F("ui.stepSecret", { n = index })
				return false
			end
			if secret == "" and (not old or not old.secret or state.clear[key]) then
				state.section, state.notice = 5, F("ui.stepNeed", { n = index })
				return false
			end
		end
		-- Validate against a temporary book containing the entire candidate, not
		-- the stale saved profile (jump-cycle validation resolves through this book).
		local validation = { profiles = {}, recent = book.recent, seq = book.seq }
		for _, profile in book.profiles do
			table.insert(validation.profiles, if profile.id == candidate.id then candidate else profile)
		end
		if state.isNew then table.insert(validation.profiles, candidate) end
		local err = ssh.problems(candidate, validation)
		if err then state.notice = err; return false end
		local login_err = ssh.login_problems(candidate)
		if login_err then state.section = 5; state.notice = login_err; return false end
		local id = if state.isNew then store.alloc(book, "") else candidate.id
		candidate.id = id
		local staged = {}
		for _, field in store.fields do
			if field.kind == "secret" and (state.secrets[field.id] or "") ~= "" then
				local credential = id
				local stage_err = ssh.stage_secret(credential, state.secrets[field.id])
				if stage_err then
					for _, key in staged do ssh.discard_pending(key) end
					state.notice = stage_err
					return false
				end
				table.insert(staged, credential)
			end
		end
		for _, step in candidate.loginSteps do
			local secret = state.secrets["step." .. step.id] or ""
			if not step.secret or secret == "" then continue end
			local credential = ssh.login_secret_id(id, step.id)
			local stage_err = ssh.stage_secret(credential, secret)
			if stage_err then
				for _, key in staged do ssh.discard_pending(key) end
				state.notice = stage_err
				return false
			end
			table.insert(staged, credential)
		end
		-- Reload after id allocation. Only dirty fields were applied above, so an
		-- external profile update made while this form was open is preserved.
		book = store.load()
		if state.isNew then table.insert(book.profiles, candidate)
		else
			for index, profile in book.profiles do
				if profile.id == id then book.profiles[index] = candidate; break end
			end
		end
		store.save(book)
		invalidate_book()
		local peer = peer_for(cx)
		local wk = window_for(state, cx)
		local seal_to_window = peer ~= nil and peer.ready and peer.isLocal
		for _, field in store.fields do
			if field.kind == "secret" then
				local credential = id
				if (state.secrets[field.id] or "") ~= "" then
					if seal_to_window then open_in_window(cx, ssh.url("seal", credential, "tab"), wk) end
				elseif state.clear[field.id] then forget_secret(state, cx, credential) end
			end
		end
		for _, step in candidate.loginSteps do
			if step.secret and (state.secrets["step." .. step.id] or "") ~= "" then
				if seal_to_window then
					open_in_window(cx, ssh.url("seal", ssh.login_secret_id(id, step.id), "tab"), wk)
				end
			end
		end
		for _, old in if previous then previous.loginSteps or {} else {} do
			local retained = saved_step(candidate, old.id)
			if not retained or not retained.secret then forget_secret(state, cx, ssh.login_secret_id(id, old.id)) end
		end
		state.sel = id
		cancel_edit(state, cx)
		state.notice = L("ui.saved")
		sync_profiles_to_window(cx, state)
		if connect then open_selected(state, cx, "shell", "tab") end
		return true
	end

	local function layout(state, book)
		local loaded = book or load_book()
		local query = store.trim(state.query):lower()
		local recent = if query == "" then store.recent_profiles(loaded) else {}
		local groups, order, flat = {}, {}, {}
		local all = store.profiles(loaded)
		for _, profile in all do
			if matches(profile, query) then
				local key = profile.group
				if not groups[key] then groups[key] = {}; table.insert(order, key) end
				table.insert(groups[key], profile)
			end
		end
		if not (state.collapsed and state.collapsed["recent"]) then
			for _, profile in recent do table.insert(flat, profile) end
		end
		for _, key in order do
			if not (state.collapsed and state.collapsed["grp:" .. key]) then
				for _, profile in groups[key] do table.insert(flat, profile) end
			end
		end
		return flat, recent, order, groups, #all
	end

	local function sync(state, book)
		local flat, recent, order, groups, total = layout(state, book)
		if #flat == 0 then return flat, recent, order, groups, total end
		if state.row >= 1 and state.row <= #flat and flat[state.row].id == state.sel then
			return flat, recent, order, groups, total
		end
		for index, profile in flat do
			if profile.id == state.sel then
				state.row = index
				return flat, recent, order, groups, total
			end
		end
		state.row = math.clamp(state.row, 1, #flat)
		state.sel = flat[state.row].id
		return flat, recent, order, groups, total
	end

	local function import_config(state, cx)
		local found, stats, err = ssh.read_user_config()
		if err then state.notice = err; cx:toast("error", L("ui.importFail"), err); return end
		local added, updated = store.merge_imported(found)
		invalidate_book()
		state.notice = F("ui.imported", { added = added, updated = updated, wild = stats.wild, match = stats.match, ignored = stats.ignored })
		cx:toast("success", L("ui.importOk"), state.notice)
		sync_profiles_to_window(cx, state)
	end

	local function export_config(state, cx)
		local text, count = ssh.export_config(load_book())
		if not text or count == 0 then
			state.notice = L("ui.exportEmpty")
			return
		end
		cx:copy(text)
		state.notice = F("ui.exported", { n = count })
		cx:toast("success", L("ui.export"), state.notice)
	end

	local function copy_command(state, cx)
		local book = load_book()
		local profile = current(state, book)
		if not profile then return end
		local _path, argv, err = ssh.prepare(profile, book, "shell")
		if err then state.notice = err; return end
		cx:copy(ssh.command_line(argv, profile.name))
		state.notice = L("ui.copied")
		cx:toast("success", L("ui.copyCmd"), state.notice)
	end

	local function quick_connect(state, cx, save)
		local spec, err = ssh.parse_target(state.quick)
		if err then state.notice = err; return end
		local profile
		if save then
			profile = store.create({ name = spec.host, host = spec.host, user = spec.user, port = spec.port, group = L("ui.quickGroup") })
			state.sel = profile.id
		else
			profile = store.blank()
			profile.id = store.alloc(store.load(), "e")
			profile.name, profile.host, profile.user, profile.port, profile.group = spec.host, spec.host, spec.user, spec.port, L("ui.quickGroup")
			store.put_ephemeral(profile)
		end
		state.notice = ""
		if save then
			invalidate_book()
			sync_profiles_to_window(cx, state)
		end
		if save then state.mode, state.quick = "list", "" end
		go(state, cx, profile.id, "shell", "tab", nil, true)
	end

	local function start_tunnel_with_askpass(state, cx, profile, book, askpass, wk)
		local has_ask = type(askpass) == "string" and askpass ~= ""
		if has_ask then
			watch_remote_token(cx, nil, true, wk)
		end
		local ok, start_err = tunnels.start(profile, book, if has_ask then askpass else nil, refresh_chrome_and_book)
		if ok then
			state.notice = L("ui.bgTunnelStarting")
			store.remember(profile.id)
			invalidate_book()
		else
			state.notice = start_err or L("ui.book.tunnelStartFailed")
		end
		refresh_chrome_and_book()
	end

	local function execute_start_bg_tunnel(state, cx, profile, book)
		local wanted = ssh.password_chain(profile, book)
		local peer = peer_for(cx)
		local wk = window_for(state, cx)
		if #wanted == 0 then
			start_tunnel_with_askpass(state, cx, profile, book, nil, wk)
			return
		end
		if peer and peer.ready and peer.isLocal then
			state.notice = L("ui.book.tunnelCredentials")
			open_in_window(cx, ssh.url("bgforward", profile.id, "tab"), wk)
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
			state.notice = L("ui.book.tunnelCredentials")
			ssh.write_askpass(profile.id, entries, function(path, ask_err)
				if ask_err or not path then
					if cx then cx:toast("error", L("toast.password"), ask_err or L("ui.book.askpassMissing")) end
					start_tunnel_with_askpass(state, cx, profile, book, nil, wk)
				else
					local fresh_book = load_book()
					local fresh_profile = store.resolve(profile.id, fresh_book) or profile
					start_tunnel_with_askpass(state, cx, fresh_profile, fresh_book, path, wk)
				end
				if cx and pane_is_live(cx) then pcall(function() cx:render() end) end
			end)
			return
		end
		local existing_ask = askpass_dir .. "/ask-" .. profile.id .. (if windows then ".rules" else ".sh")
		if tern.fs.exists(existing_ask) then
			start_tunnel_with_askpass(state, cx, profile, book, existing_ask, wk)
			return
		end
		if cx then cx:toast("info", L("toast.askTitle"), L("toast.askBody")) end
		start_tunnel_with_askpass(state, cx, profile, book, nil, wk)
	end

	local function toggle_bg_tunnel(state, cx)
		if not tunnels.supported() then
			state.notice = L("ui.bgTunnelUnsupported")
			return
		end
		local book = load_book()
		local profile = current(state, book)
		if not profile then state.notice = L("ui.pick"); return end
		local existing = tunnels.get(profile.id)
		if existing and (existing.status == "active" or existing.status == "starting" or existing.status == "reconnecting") then
			tunnels.stop(profile.id)
			state.notice = L("ui.bgTunnelStopped")
			refresh_chrome_and_book()
			return
		end
		local err = ssh.problems(profile, book)
		if err then begin_edit(state, 3); state.notice = err; return end
		if not has_forwards(profile) then
			begin_edit(state, 1)
			state.section = section_for("localForwards")
			state.notice = L("ui.forwardNeed")
			return
		end
		if profile.confirmConnect == true then
			prompt_confirm_connect(state, cx, profile, "bg-tunnel", "tab")
			return
		end
		execute_start_bg_tunnel(state, cx, profile, book)
	end

	local function confirm_pending_connect(state, cx)
		local pending = state.pendingConnect
		state.pendingConnect = nil
		state.mode = "list"
		if not pending then return end
		local book = load_book()
		local profile = store.find(book, pending.id)
		if not profile then
			state.notice = L("ui.book.gone")
			return
		end
		if pending.action == "bg-tunnel" then
			execute_start_bg_tunnel(state, cx, profile, book)
		else
			execute_open_selected(state, cx, profile, pending.action, pending.how or "tab")
		end
	end

	local function cancel_pending_connect(state)
		state.pendingConnect = nil
		state.mode = "list"
	end

	local function native_input(state, id, text, kind, placeholder, aria, slot)
		local secret = kind == "password"
		return node(if kind == "editor" then "textarea" else "input", {
			key = id, value = if secret then nil else text, secret = if secret then slot else nil,
			reset = if secret then state.resets[slot] or 0 else nil,
			placeholder = placeholder or "", aria = aria or placeholder,
		})
	end

	local function toolbar(state)
		return node("col", { key = "toolbar", role = "ssh.toolbar" }, {
			el("div", "ssh-toolbar-top", {
				el("div", "ssh-brand", { el("span", "ssh-strong", nil, "SSH"), el("span", "ssh-muted", nil, L("ui.brand")) }),
				el("div", "ssh-actions", {
					button(L("ui.new"), "new", "primary", nil, { icon = "plus", keys = { "n" } }),
					button(L("ui.quick"), "quick", nil, nil, { icon = "terminal", keys = { "q" } }),
					button(L("ui.import"), "import", nil, nil, { icon = "folder-open", keys = { "i" } }),
					button(L("ui.export"), "export", nil, nil, { icon = "copy", keys = { "o" } }),
				}),
			}),
			node("col", { key = "search", role = "ssh.search" }, { native_input(state, "query", state.query, "input", L("ui.search"), L("ui.searchAria")) }),
		})
	end

	local function active_counts()
		local counts = {}
		for _, p in tern.pane.list() do
			local id = launched[tostring(p.pane)]
			if type(id) == "string" and id ~= "" then
				counts[id] = (counts[id] or 0) + 1
			end
		end
		local _, bg_counts = tunnels.counts()
		for id, n in bg_counts do
			counts[id] = (counts[id] or 0) + n
		end
		return counts
	end

	local function sidebar(state, flat, recent, order, groups, total)
		local active = active_counts()
		local children = { el("div", "ssh-sidebar-heading", nil, F("ui.connections", { n = total })) }
		local flat_idx = 0
		local group_idx = 0
		local can_drag = state.query == ""
		state.groupByKey = {}
		local function group(title, profiles, fold_key, is_recent, group_name)
			if #profiles == 0 then return end
			local col_key = fold_key
			if not is_recent then
				group_idx += 1
				col_key = "g" .. tostring(group_idx)
				state.groupByKey[col_key] = group_name
			end
			local allow_drag = can_drag and not is_recent
			local folded = state.collapsed and state.collapsed[fold_key] == true
			local chevron = if folded then "▸ " else "▾ "
			local rows = {
				node("button", {
					key = "head-" .. col_key,
					class = "ssh-group-heading",
					text = chevron .. title .. "  " .. #profiles,
					drop = if allow_drag then "drop-group" else nil,
					attrs = { ["aria-expanded"] = if folded then "false" else "true" },
					actions = { click = "fold=" .. fold_key },
				}),
			}
			if not folded then
				local item_rows = {}
				for _, profile in profiles do
					flat_idx += 1
					local live_count = active[profile.id] or 0
					local head_children = {
						el("div", "ssh-profile-name", nil, if profile.name ~= "" then profile.name else L("ui.unnamed")),
					}
					if live_count > 0 then
						table.insert(head_children, el("span", "ssh-profile-live", nil, "●" .. (if live_count > 1 then " " .. tostring(live_count) else "")))
					end
					local row_val = tostring(flat_idx) .. ":" .. profile.id
					table.insert(item_rows, node("button", {
						key = profile.id,
						class = "ssh-profile " .. (if flat_idx == state.row then "selected" else ""),
						draggable = allow_drag,
						attrs = { ["aria-label"] = profile.name .. " " .. store.target(profile), ["data-color"] = profile.color },
						actions = { click = "pick=" .. row_val, dblclick = "go=" .. row_val },
					}, {
						el("div", "ssh-profile-row", head_children),
						el("div", "ssh-profile-target", nil, store.target(profile)),
					}))
				end
				table.insert(rows, node("col", {
					key = "items",
					role = "ssh.group-items",
					drop = if allow_drag then "reorder-profile" else nil,
				}, item_rows))
			end
			table.insert(children, node("col", { key = col_key, role = "ssh.group" }, rows))
		end
		group(L("ui.recent"), recent, "recent", true, nil)
		for _, key in order do group((if key == "" then L("ui.ungrouped") else key), groups[key], "grp:" .. key, false, key) end
		if total == 0 or (state.query ~= "" and #flat == 0 and #recent == 0 and #order == 0) then
			table.insert(children, el("div", "ssh-empty-state", nil, if state.query ~= "" then L("ui.noMatch") else L("ui.none")))
		end
		return node("col", { key = "sidebar", role = "ssh.sidebar" }, children)
	end

	local function fact(label_text, value)
		return el("div", "ssh-fact", { el("div", "ssh-fact-label", nil, label_text), el("div", "ssh-fact-value", nil, if value == "" then "—" else value) })
	end

	local function tunnel_status_label(tun)
		if tun.status == "active" then
			return L("ui.book.tunnelActive")
		elseif tun.status == "starting" then
			return L("ui.book.connecting")
		elseif tun.status == "reconnecting" then
			return L("ui.book.reconnecting")
		end
		local err = if type(tun.error) == "string" and tun.error ~= "" then tun.error else L("ui.book.tunnelFailed")
		return F("ui.book.error", { error = err })
	end

	local function details(state, book)
		local profile = current(state, book)
		if not profile then return node("col", { key = "detail", role = "ssh.detail" }, { el("div", "ssh-empty-state", {
			el("div", "ssh-detail-title", nil, L("ui.heroTitle")), el("div", "ssh-muted", nil, L("ui.heroBody")),
			button(L("ui.new"), "new", "primary", nil, { icon = "plus" }),
		}) }) end
		local rules = format_forwards(profile)
		local forwards_value = if #rules == 0 then L("ui.noForwards")
			elseif #rules <= 2 then table.concat(rules, " · ")
			else F("ui.forwardCount", { n = #rules }) .. " (" .. rules[1] .. ", …)"
		local hops = ssh.jump_chain_labels(profile, book)
		local chain_text = if #hops > 2 then table.concat(hops, " → ") else nil
		local tun = tunnels.get(profile.id)
		local facts = {
			fact(L("ui.host"), profile.host), fact(L("ui.port"), tostring(profile.port)), fact(L("ui.user"), if profile.user == "" then L("ui.localUser") else profile.user),
			fact(L("ui.auth"), if profile.password then L("ui.authPassword") elseif profile.identity ~= "" then L("ui.authKey") else L("ui.authAgent")),
			fact(L("ui.jump"), if chain_text then chain_text elseif profile.proxyJump ~= "" then profile.proxyJump elseif profile.proxyCommand ~= "" then L("ui.proxy") else L("ui.direct")),
			fact(L("ui.forwards"), forwards_value),
			fact(L("ui.scripts"), if #(profile.loginSteps or {}) == 0 then L("ui.scriptsOff") else F("ui.stepCount", { n = #profile.loginSteps })),
			fact(L("ui.multiplex"), if profile.multiplex then L("ui.on") else L("ui.off")),
		}
		if type(profile.defaultPath) == "string" and profile.defaultPath ~= "" then
			table.insert(facts, fact(L("ui.book.defaultPath"), profile.defaultPath))
		end
		if profile.confirmConnect == true then
			table.insert(facts, fact(L("ui.book.confirm"), L("ui.on")))
		end
		if tun then
			table.insert(facts, fact(L("ui.bgTunnel"), tunnel_status_label(tun)))
		end
		local footer_primary = {
			button(L("ui.edit"), "edit", nil, nil, { icon = "pen", keys = { "e" } }),
			button(L("ui.duplicate"), "duplicate", nil, nil, { keys = { "d" } }),
			button(L("ui.copyCmd"), "copy-cmd", nil, nil, { icon = "copy", keys = { "y" } }),
			button(L("ui.forwardOnly"), "forwards", nil, nil, { keys = { "f" } }),
			button(L("ui.book.inspect"), "tools", nil, nil, { icon = "search", keys = { "p" } }),
		}
		if has_forwards(profile) and tunnels.supported() then
			local running = tun ~= nil and tun.status ~= "error"
			table.insert(footer_primary, button(
				if running then L("ui.bgTunnelStop") else L("ui.bgTunnelStart"),
				"bg-tunnel",
				if tun and tun.status ~= "error" then "danger" else nil,
				nil,
				{ icon = "link", keys = { "t" } }
			))
		end
		local detail_children = {
			el("div", "ssh-eyebrow", nil, if profile.group ~= "" then profile.group else L("ui.ungrouped")),
			el("div", "ssh-detail-title", nil, profile.name),
			el("div", "ssh-target", nil, store.target(profile)),
		}
		if chain_text then
			table.insert(detail_children, el("div", "ssh-hint", nil, F("ui.book.chain", { chain = chain_text })))
		end
		table.insert(detail_children, el("div", "ssh-actions ssh-connect-actions", {
			button(L("ui.connect"), "connect", "primary", nil, { icon = "terminal", keys = { "↵" } }),
			button(L("ui.beside"), "beside", nil, nil, { keys = { "b" } }),
			button(L("ui.below"), "below", nil, nil, { keys = { "w" } }),
			button("SFTP", "sftp", nil, nil, { icon = "folder", keys = { "s" } }),
		}))
		table.insert(detail_children, el("div", "ssh-facts", facts))
		table.insert(detail_children, el("div", "ssh-detail-footer", {
			el("div", "ssh-actions", footer_primary),
			el("div", "ssh-actions", {
				button(L("ui.up"), "move-up", nil, nil, { keys = { "[" } }),
				button(L("ui.down"), "move-down", nil, nil, { keys = { "]" } }),
				button(L("ui.delete"), "delete", "danger", nil, { icon = "trash", keys = { "x" } }),
			}),
		}))
		table.insert(detail_children, el("div", "ssh-local-note", nil, L("ui.localNote")))
		return node("col", { key = "detail", role = "ssh.detail" }, detail_children)
	end

	local function list_view(state, book_arg)
		local book = book_arg or load_book()
		local flat, recent, order, groups, total = sync(state, book)
		return stack({ toolbar(state), node("row", { key = "shell", role = "ssh.shell" }, { sidebar(state, flat, recent, order, groups, total), details(state, book) }), note(state) }),
			stack({ el("div", "ssh-status", nil, L("ui.status")) }), nil
	end

	local function login_rows(state, profile)
		local rows = {}
		local step_nodes = {}
		for index, step in state.values.loginSteps or {} do
			local key = "step." .. step.id
			local old = saved_step(profile, step.id)
			local saved = old and old.secret and not state.clear[key] and not state.isNew
			local meta = if not step.secret then (if old and old.secret then L("ui.metaClear") else L("ui.metaText")) elseif (state.secrets[key] or "") ~= "" then L("ui.metaUpdate") elseif saved then L("ui.metaSaved") else L("ui.metaNeed")
			table.insert(step_nodes, node("col", { key = step.id, role = "ssh.login-row" }, {
				node("div", { key = "head", class = "ssh-login-row-head" }, {
					node("div", { class = "ssh-login-number", text = F("ui.step", { n = index }), dragStep = step.id }),
					node("div", { key = "actions", class = "ssh-actions" }, {
						button(L("ui.stepUp"), "step-up=" .. step.id, nil, "up"), button(L("ui.stepDown"), "step-down=" .. step.id, nil, "down"), button(L("ui.stepRemove"), "step-remove=" .. step.id, "danger", "remove"),
					}),
				}),
				node("row", { key = "inputs", role = "ssh.login-columns" }, {
					node("col", { key = "expect", role = "ssh.login-cell" }, {
						el("div", "ssh-label", nil, L("ui.expect")),
						native_input(state, "input", step.expect, "input", if step.secret then L("ui.expectSecret") else L("ui.expectPlain"), F("ui.stepExpect", { n = index }), "expect." .. step.id),
					}),
					node("col", { key = "send", role = "ssh.login-cell" }, {
						el("div", "ssh-label", nil, L("ui.send")),
						native_input(state, "input", step.send, if step.secret then "password" else "input", if step.secret then (if saved then L("ui.sendKeep") else L("ui.sendEnter")) else L("ui.sendExample"), F("ui.stepSend", { n = index }), key),
					}),
				}),
				node("div", { key = "foot", class = "ssh-login-row-foot" }, {
					node("button", { key = "option", class = "ssh-checkbox", toggle = key, checked = step.secret == true, text = L("ui.secretToggle") }),
					el("div", "ssh-hint", nil, meta),
				}),
			}))
		end
		table.insert(rows, node("col", { key = "steps", role = "ssh.login-list", drop = "reorder-step" }, step_nodes))
		table.insert(rows, button(L("ui.stepAdd"), "step-add", "ssh-login-add", "add"))
		table.insert(rows, el("div", "ssh-actions ssh-login-presets", {
			el("div", "ssh-hint", nil, L("ui.presetsLabel")),
			button(L("ui.presetSu"), "step-preset=su", nil, "preset-su", { size = "sm" }),
			button(L("ui.presetSudo"), "step-preset=sudo", nil, "preset-sudo", { size = "sm" }),
			button(L("ui.presetCd"), "step-preset=cd", nil, "preset-cd", { size = "sm" }),
		}))
		table.insert(rows, el("div", "ssh-hint", nil, L("ui.stepHint")))
		return rows
	end

	local function form_fields(state)
		local rows = {}
		local profile = if state.isNew then store.blank() else current(state)
		for _, id in SECTIONS[state.section].ids do
			local field = field_for(id)
			if not field then continue end
			local controls = {}
			if field.kind == "bool" then
				table.insert(controls, node("button", { key = "toggle", class = "ssh-checkbox", toggle = id, checked = state.values[id] == true, text = label(id) }))
			elseif field.kind == "color" then
				local swatches = {}
				for index, color in store.colors do
					table.insert(swatches, node("button", { key = "c" .. index, class = "ssh-swatch " .. (if state.values[id] == color then "chosen" else ""),
						text = color_name(color), attrs = { ["data-color"] = color, ["aria-label"] = F("ui.colorAria", { name = color_name(color) }) }, actions = { click = "color=" .. color } }))
				end
				table.insert(controls, el("div", "ssh-swatches", swatches))
			elseif field.kind == "steps" then
				controls = login_rows(state, profile)
			else
				local text = if field.kind == "secret" then nil else tostring(state.values[id] or "")
				local placeholder = if field.kind == "secret" then L("ui.passwordPh") elseif id == "port" then "22" elseif id == "loginTimeout" then "30" else ""
				table.insert(controls, native_input(state, "input", text, if field.kind == "lines" then "editor" elseif field.kind == "secret" then "password" else "input", placeholder, label(id), id))
				if id == "identity" then
					local keys = state.discoveredKeys
					if type(keys) ~= "table" then
						keys = ssh_tools.list_public_keys()
						state.discoveredKeys = keys
					end
					local has_ed25519 = false
					local key_buttons = {}
					for index, item in keys do
						if item.name == "id_ed25519" then
							has_ed25519 = true
						end
						if index <= 12 then
							local chosen = if windows
								then (tostring(state.values.identity or ""):gsub("/", "\\"):lower()) == (tostring(item.key_path or ""):gsub("/", "\\"):lower())
								else state.values.identity == item.key_path
							table.insert(key_buttons, button(
								item.name,
								"pick-key=" .. tostring(index),
								if chosen then "primary" else nil,
								"pick-key-" .. tostring(index),
								{ size = "sm" }
							))
						end
					end
					if not has_ed25519 then
						table.insert(key_buttons, button(
							L("tools.genEd25519"),
							"gen-ed25519",
							nil,
							"gen-ed25519",
							{ icon = "plus", size = "sm", busy = state.generatingKey == true, disabled = state.generatingKey == true }
						))
					end
					if #key_buttons > 0 then
						table.insert(controls, el("div", "ssh-actions", key_buttons))
					end
				end
				if field.kind == "secret" then
					local saved = profile and profile[id] == true and not state.isNew
					table.insert(controls, el("div", "ssh-secret-meta", {
						el("span", "ssh-muted", nil, if state.clear[id] then L("ui.secretClearPending") elseif (state.secrets[id] or "") ~= "" then L("ui.secretUpdate") elseif saved then L(if state.remoteHost then "ui.secretSavedRemote" else "ui.secretSaved") else L("ui.secretNone")),
						button(if state.clear[id] then L("ui.keepPassword") else L("ui.clearPassword"), "clear=" .. id),
					}))
					table.insert(controls, el("div", "ssh-hint", nil, L(if state.remoteHost then "ui.secretHintRemote" else "ui.secretHint")))
				end
			end
			local content = {}
			if field.kind ~= "bool" then table.insert(content, el("div", "ssh-label", nil, label(id))) end
			for _, control in controls do table.insert(content, control) end
			local field_hint = hint(id)
			if field_hint then table.insert(content, el("div", "ssh-hint", nil, field_hint)) end
			table.insert(rows, node("col", { key = id, role = "ssh.field" }, content))
		end
		return node("col", { key = "fields", role = "ssh.fields" }, rows)
	end

	local function edit_view(state)
		local tabs = {}
		for index, section in SECTIONS do
			table.insert(tabs, button(L("sec." .. section.key), "section=" .. index, if index == state.section then "section-active" else "section"))
		end
		local heading = if state.isNew then L("ui.newProfile") else L("ui.editProfile")
		local layer = nil
		if state.confirmDiscard then
			layer = node("col", { role = "ssh.delete-overlay" }, {
				node("div", { key = "discard-dialog", class = "ssh-delete-dialog", role = "alertdialog", ["aria-modal"] = "true", ["aria-label"] = L("ui.discardTitle") }, {
					el("div", "ssh-detail-title", nil, L("ui.discardTitle")),
					el("div", "ssh-hint", nil, L("ui.discardBody")),
					el("div", "ssh-actions ssh-delete-actions", {
						button(L("ui.keepEditing"), "discard-keep"),
						button(L("ui.discardChanges"), "discard-confirm", "danger"),
					}),
				}),
			})
		end
		return stack({
			el("div", "ssh-form-header", { el("div", "ssh-detail-title", nil, heading), el("div", "ssh-hint", nil, L("ui.draft")) }),
			node("row", { key = "shell", role = "ssh.form-shell" }, {
				node("col", { key = "sections", role = "ssh.sections" }, tabs),
				node("col", { key = "form", role = "ssh.form" }, {
					el("div", "ssh-section-heading", nil, L("sec." .. SECTIONS[state.section].key)), form_fields(state), note(state),
				}),
			}),
		}), stack({ el("div", "ssh-savebar", { el("div", "ssh-hint", nil, L("ui.saveHint")),
			el("div", "ssh-actions", { button(L("ui.cancel"), "cancel"), button(L("ui.save"), "save"), button(L("ui.saveConnect"), "save-connect", "primary") }),
		}) }), layer
	end

	local function quick_view(state)
		return stack({ node("col", { key = "quick", role = "ssh.quick" }, {
			el("div", "ssh-eyebrow", nil, L("ui.book.quickEyebrow")), el("div", "ssh-detail-title", nil, L("ui.quickTitle")),
			el("div", "ssh-hint", nil, L("ui.quickLead")),
			native_input(state, "target", state.quick, "input", L("ui.book.quickPlaceholder"), L("ui.quickAria"), "quick"),
			el("div", "ssh-hint", nil, L("ui.quickHint")), note(state),
		}) }), stack({ el("div", "ssh-actions ssh-savebar", { button(L("ui.back"), "quick-back"), button(L("ui.saveConnect"), "quick-save"), button(L("ui.connectOnce"), "quick-go", "primary") }) }), nil
	end

	local function delete_view(state)
		local book = load_book()
		local main, dock = list_view(state, book)
		local profile = current(state, book)
		local layer = node("col", { role = "ssh.delete-overlay" }, {
			node("div", { key = "dialog", class = "ssh-delete-dialog", role = "alertdialog", ["aria-modal"] = "true", ["aria-label"] = L("ui.deleteTitle") }, {
				el("div", "ssh-detail-title", nil, L("ui.deleteTitle")),
				el("div", "ssh-target", nil, if profile then profile.name .. " · " .. store.target(profile) else L("ui.deleteMissing")),
				el("div", "ssh-hint", nil, L("ui.deleteBody")),
				el("div", "ssh-actions ssh-delete-actions", {
					button(L("ui.cancel"), "cancel-delete"),
					button(L("ui.deleteConfirm"), "confirm-delete", "danger"),
				}),
			}),
		})
		return main, dock, layer
	end

	local function confirm_mux_view(state)
		local pending = state.pendingMux
		local main, dock
		if pending.previous == "quick" then main, dock = quick_view(state)
		else main, dock = list_view(state) end
		local title = L("ui.book.muxTitle")
		local busy = pending.busy
		local layer = node("col", { role = "ssh.delete-overlay" }, {
			node("div", { key = "mux-dialog", class = "ssh-delete-dialog", role = "alertdialog", ["aria-label"] = title }, {
				el("div", "ssh-detail-title", nil, title),
				el("div", "ssh-target", nil, pending.target),
				el("div", "ssh-hint", nil, "Windows · " .. pending.status.version .. " · " .. pending.status.arch),
				el("div", "ssh-hint", nil, L("ui.book.muxHint")),
				el("div", "ssh-hint", nil, L("ui.book.muxSkipHint")),
				el("div", "ssh-actions ssh-delete-actions", {
					button(L("ui.cancel"), "mux-cancel", nil, nil, { disabled = busy }),
					button(L("ui.book.muxSkip"), "mux-skip", nil, nil, { disabled = busy }),
					button(if busy then L("ui.book.muxInstalling") else L("ui.book.muxInstall"),
						"mux-install", "primary", nil, { busy = busy, disabled = busy }),
				}),
			}),
		})
		return main, dock, layer
	end

	local function confirm_connect_view(state)
		local book = load_book()
		local main, dock = list_view(state, book)
		local pending = state.pendingConnect
		local title = if pending and pending.action == "bg-tunnel" then L("ui.confirmTunnelTitle")
			elseif pending and pending.action == "forward" then L("ui.confirmForwardTitle")
			else L("ui.confirmConnectTitle")
		local mode_desc = if not pending then ""
			elseif pending.action == "bg-tunnel" then L("ui.book.modeTunnel")
			elseif pending.action == "forward" then L("ui.book.modeForward")
			elseif pending.how == "beside" then L("ui.book.modeBeside")
			elseif pending.how == "below" then L("ui.book.modeBelow")
			else L("ui.book.modeTab")
		local forwards = if pending and type(pending.forwards) == "table" and #pending.forwards > 0
			then F("ui.book.forwards", { rules = table.concat(pending.forwards, " · ") })
			else L("ui.book.noForwards")
		local target_line = if pending
			then ((if pending.name ~= "" then pending.name .. " · " else "") .. pending.target)
			else L("ui.deleteMissing")
		local confirm_btn = if pending and pending.action == "bg-tunnel" then L("ui.startTunnel") else L("ui.connectBtn")
		local layer = node("col", { role = "ssh.delete-overlay" }, {
			node("div", { key = "confirm-dialog", class = "ssh-delete-dialog", role = "alertdialog", ["aria-modal"] = "true", ["aria-label"] = title }, {
				el("div", "ssh-detail-title", nil, title),
				el("div", "ssh-target", nil, target_line),
				el("div", "ssh-hint", nil, mode_desc),
				el("div", "ssh-hint", nil, forwards),
				el("div", "ssh-hint", nil, L("ui.confirmConnectHint")),
				el("div", "ssh-actions ssh-delete-actions", {
					button(L("ui.cancel"), "cancel-confirm"),
					button(confirm_btn, "confirm-connect", "primary"),
				}),
			}),
		})
		return main, dock, layer
	end

	local function stop_tools(state, cx)
		if state.tools and state.tools.renderTimer then
			pcall(function() state.tools.renderTimer:cancel() end)
			state.tools.renderTimer = nil
		end
		local cancelled = ssh_tools.cancel(cx and cx.pane)
		if state.tools then
			state.tools.running = nil
		end
		return cancelled
	end

	local function open_tools(state, cx)
		local book = load_book()
		local profile = current(state, book)
		if not profile then state.notice = L("ui.pick"); return end
		stop_tools(state, cx)
		if not state.tools or state.tools.profileId ~= profile.id then
			state.tools = {
				profileId = profile.id,
				running = nil,
				probe = nil,
				lines = {},
				diagnoses = {},
				control = nil,
				deploy = nil,
				keys = ssh_tools.list_public_keys(),
				notice = "",
				renderTimer = nil,
			}
		else
			state.tools.keys = ssh_tools.list_public_keys()
			state.tools.running = nil
		end
		state.mode = "tools"
		focus_id(state, "")
	end

	local function tools_view(state)
		local book = load_book()
		local profile = current(state, book)
		if not profile then
			state.mode = "list"
			return list_view(state, book)
		end
		local tools = state.tools or {
			profileId = profile.id,
			running = nil,
			probe = nil,
			lines = {},
			diagnoses = {},
			control = nil,
			deploy = nil,
			keys = ssh_tools.list_public_keys(),
			notice = "",
		}
		state.tools = tools
		local running = tools.running
		local busy = running ~= nil
		local hops = ssh.jump_chain_labels(profile, book)
		local header_children = {
			el("div", "ssh-eyebrow", nil, L("tools.eyebrow")),
			el("div", "ssh-detail-title", nil, if profile.name ~= "" then profile.name else store.target(profile)),
			el("div", "ssh-target", nil, store.target(profile)),
		}
		if #hops > 2 then
			table.insert(header_children, el("div", "ssh-hint", nil, F("ui.book.chain", { chain = table.concat(hops, " → ") })))
		end

		local allow_cm = (not windows and profile.multiplex == true) or ssh.can_use_win_mux(profile, book, "shell")
		local action_buttons = {
			button(L("tools.probe"), "tool-probe", if busy then nil else "primary", "tool-probe", {
				icon = "search",
				disabled = busy,
				busy = running == "probe",
			}),
			button(L("tools.troubleshoot"), "tool-troubleshoot", nil, "tool-troubleshoot", {
				icon = "terminal",
				disabled = busy,
				busy = running == "troubleshoot",
			}),
		}
		if allow_cm then
			table.insert(action_buttons, button(L("tools.cmCheck"), "tool-cm-check", nil, "tool-cm-check", {
				icon = "link",
				disabled = busy,
				busy = running == "cm-check",
			}))
			table.insert(action_buttons, button(L("tools.cmExit"), "tool-cm-exit", nil, "tool-cm-exit", {
				disabled = busy,
				busy = running == "cm-exit",
			}))
		end
		if busy then
			table.insert(action_buttons, button(L("tools.stop"), "tool-stop", "danger", "tool-stop"))
		end

		local panel_children = {
			el("div", "ssh-actions", action_buttons),
		}
		if type(tools.notice) == "string" and tools.notice ~= "" then
			table.insert(panel_children, el("div", "ssh-notice", nil, tools.notice))
		end

		if tools.probe then
			local probe = tools.probe
			local tone = if probe.probe_ok then "success" elseif probe.auth_needed then "warning" else "error"
			table.insert(panel_children, el("div", "ssh-section-heading", nil, L("ui.book.probe")))
			table.insert(panel_children, badge(probe.summary or L("ui.book.probeDone"), tone))
			if probe.resolved then
				local r = probe.resolved
				local id_list = if type(r.identityfile) == "table" and #r.identityfile > 0
					then table.concat(r.identityfile, ", ")
					else L("ui.book.default")
				local kv_items = {
					{ "HostName", if r.hostname ~= "" then r.hostname else "—" },
					{ "User", if r.user ~= "" then r.user else "—" },
					{ "Port", if r.port then tostring(r.port) else "—" },
					{ "IdentityFile", id_list },
					{ "ProxyJump", if r.proxyjump ~= "" then r.proxyjump else L("ui.book.none") },
					{ "ControlPath", if r.controlpath ~= "" then r.controlpath else L("ui.book.none") },
				}
				if probe.identity_set then
					local id_status = if probe.identity_exists then L("ui.book.exists") else L("ui.book.missing")
					table.insert(kv_items, { L("ui.book.configuredKey"), tostring(probe.identity_path or profile.identity) .. " (" .. id_status .. ")" })
				end
				local facts = {}
				for _, pair in kv_items do table.insert(facts, fact(pair[1], pair[2])) end
				table.insert(panel_children, el("div", "ssh-facts", facts))
			end
			if not probe.probe_ok and type(probe.probe_detail) == "string" and probe.probe_detail ~= "" and probe.probe_detail ~= probe.summary then
				table.insert(panel_children, code(probe.probe_detail, "log"))
			end
		end

		if running == "troubleshoot" or #(tools.lines or {}) > 0 or #(tools.diagnoses or {}) > 0 then
			table.insert(panel_children, el("div", "ssh-section-heading", nil, L("tools.troubleshoot")))
			for diag_idx, diag_item in tools.diagnoses or {} do
				local d_tone = if diag_item.kind == "ok" then "success"
					elseif diag_item.kind == "auth_methods" then "info"
					else "warning"
				table.insert(panel_children, badge(diag_item.summary, d_tone))
				if diag_item.kind == "chmod_key" and type(diag_item.key_path) == "string" and diag_item.key_path ~= "" then
					local fix_label = if windows
						then F("ui.book.fixAcl", { path = diag_item.key_path })
						else F("ui.book.fixMode", { path = diag_item.key_path })
					table.insert(panel_children, el("div", "ssh-actions", {
						button(fix_label, "tool-fix-key=" .. tostring(diag_idx), "primary", "fix-key-" .. tostring(diag_idx), {
							disabled = busy,
							busy = running == "fix-key",
						}),
					}))
				elseif diag_item.kind == "reset_hostkey" then
					local hk_target = diag_item.target or ssh.known_host_target(profile)
					table.insert(panel_children, el("div", "ssh-actions", {
						button(F("ui.book.resetHostKey", { target = hk_target }), "tool-reset-hostkey", "danger", "reset-hostkey", {
							icon = "trash",
							disabled = busy,
							busy = running == "reset-hostkey",
						}),
					}))
				end
			end
			local code_text = if #(tools.lines or {}) > 0 then table.concat(tools.lines, "\n") else L("ui.book.streaming")
			table.insert(panel_children, code(code_text, "log"))
		end

		if allow_cm and tools.control then
			local cm = tools.control
			table.insert(panel_children, el("div", "ssh-section-heading", nil, "ControlMaster"))
			table.insert(panel_children, badge(cm.summary or L("ui.book.checked"), if cm.active then "success" elseif cm.ok then "muted" else "warning"))
			if type(cm.detail) == "string" and cm.detail ~= "" and cm.detail ~= cm.summary then
				table.insert(panel_children, el("div", "ssh-hint", nil, cm.detail))
			end
		end

		table.insert(panel_children, el("div", "ssh-section-heading", nil, L("tools.deployHeading")))
		local key_actions = {}
		local has_ed25519 = false
		for idx, item in tools.keys or {} do
			if item.name == "id_ed25519" then
				has_ed25519 = true
			end
			if idx <= 12 then
				table.insert(key_actions, button(F("ui.book.deploy", { name = item.name }), "tool-deploy-key=" .. tostring(idx), nil, "deploy-" .. tostring(idx), {
					size = "sm",
					disabled = busy,
					busy = running == "deploy-key",
				}))
			end
		end
		if not has_ed25519 then
			table.insert(key_actions, button(L("tools.genEd25519"), "tool-gen-ed25519", nil, "tool-gen-ed25519", {
				icon = "plus",
				size = "sm",
				disabled = busy,
				busy = running == "gen-key",
			}))
		end
		table.insert(key_actions, button(L("tools.refreshKeys"), "tool-refresh-keys", nil, "tool-refresh-keys", {
			icon = "refresh",
			size = "sm",
			disabled = busy,
		}))
		table.insert(panel_children, el("div", "ssh-actions", key_actions))
		if tools.deploy then
			local dep = tools.deploy
			if dep.ok then
				table.insert(panel_children, badge(dep.message or L("ui.book.deployed"), "success"))
			else
				table.insert(panel_children, badge(dep.error or L("ui.book.deploymentFailed"), "warning"))
				if type(dep.copy_cmd) == "string" and dep.copy_cmd ~= "" then
					table.insert(panel_children, code(dep.copy_cmd, "sh"))
					table.insert(panel_children, el("div", "ssh-actions", {
						button(L("tools.copyDeploy"), "tool-copy-deploy", nil, "tool-copy-deploy", { icon = "copy", size = "sm" }),
					}))
				end
				if type(dep.detail) == "string" and dep.detail ~= "" then
					table.insert(panel_children, el("div", "ssh-hint", nil, dep.detail))
				end
			end
		end

		return stack({
			el("div", "ssh-form-header", header_children),
			node("col", { key = "tools", role = "ssh.form" }, panel_children),
		}), stack({
			el("div", "ssh-savebar", {
				el("div", "ssh-hint", nil, L("tools.escHint")),
				el("div", "ssh-actions", { button(L("ui.back"), "tools-back") }),
			}),
		}), nil
	end

	local function text_slot(state, id)
		if state.mode == "list" and id == "main.toolbar.search.query" then return "query", nil end
		if state.mode == "quick" and id == "main.quick.target" then return "quick", nil end
		local stepid, part = id:match("^main%.shell%.form%.fields%.loginSteps%.steps%.([%w]+)%.inputs%.(%w+)%.input$")
		local step = stepid and step_for(state, stepid)
		if state.mode == "edit" and step and (part == "expect" or part == "send") then
			local secret = part == "send" and step.secret
			return (if secret then "step." else part .. ".") .. stepid, { kind = if secret then "secret" else "text", step = step, part = part }
		end
		local key = id:match("^main%.shell%.form%.fields%.(%w+)%.input$")
		local field = key and field_for(key)
		if state.mode == "edit" and field and field.kind ~= "bool" and field.kind ~= "color" and field.kind ~= "steps" then return key, field end
		return nil, nil
	end

	local function slot_text(state, key, field): string
		if not field then return tostring(state[key] or "") end
		if field.step then return tostring(if field.kind == "secret" then state.secrets[key] or "" else field.step[field.part] or "") end
		return tostring(if field.kind == "secret" then state.secrets[key] or "" else state.values[key] or "")
	end

	local function set_text(state, key, field, text)
		if not field then state[key] = text
		elseif field.step then
			if field.kind == "secret" then state.secrets[key] = text else field.step[field.part] = text end
			state.dirty.loginSteps = true
		elseif field.kind == "secret" then state.secrets[key], state.clear[key] = text, false
		else state.values[key], state.dirty[key] = text, true end
	end

	local function replace_text(state, key, field, text, cursor)
		if (not field or field.kind ~= "lines") and text:find("[\r\n]") then state.notice = L("ui.oneLine"); return end
		if #text > (if field and field.kind == "secret" then 1024 else 8000) then state.notice = L("ui.tooLong"); return end
		if text ~= slot_text(state, key, field) then set_text(state, key, field, text) end
		state.cursors[key] = cursor or units(text)
	end

	-- Direct service key events (including paste) still work when a client
	-- isn't editing a native field. PaneUI fields handle their own editing.
	local function text_key(state, key)
		local slot, field = text_slot(state, state.focus)
		if not slot then return false end
		local text: string = slot_text(state, slot, field)
		local length = units(text)
		local at, cursor = byte_at(text, state.cursors[slot] or length)
		if key.shift and (not key.text or key.text == "") then return false end
		if key.name == "left" and not (key.ctrl or key.meta or key.alt) then
			local previous = if at > 1 then (utf8.offset(text, -1, at) or 1) else 1
			state.cursors[slot] = units(text:sub(1, previous - 1)); return true
		elseif key.name == "right" and not (key.ctrl or key.meta or key.alt) then
			local next_at = if at <= #text then utf8.offset(text, 2, at) or #text + 1 else #text + 1
			state.cursors[slot] = units(text:sub(1, next_at - 1)); return true
		elseif key.name == "home" or key.name == "end" then
			local first, last = 0, length
			if not (key.ctrl or key.meta) then
				local before = text:sub(1, at - 1)
				local line_start = before:match(".*()\n")
				first = if line_start then units(before:sub(1, line_start)) else 0
				local line_end = text:find("\n", at, true)
				last = if line_end then units(text:sub(1, line_end - 1)) else length
			end
			state.cursors[slot] = if key.name == "home" then first else last; return true
		end
		local from, to, inserted = cursor, cursor, nil
		if key.name == "backspace" then
			if at == 1 then return false end
			local first: number = utf8.offset(text, -1, at) or 1
			if key.ctrl or key.alt then
				while first > 1 and text:sub(first, at - 1):match("^%s+$") do first = utf8.offset(text, -1, first) or 1 end
				while first > 1 do local previous: number = utf8.offset(text, -1, first) or 1; if text:sub(previous, first - 1):match("%s") then break end; first = previous end
			end
			from, inserted = units(text:sub(1, first - 1)), ""
		elseif key.name == "delete" then
			if at > #text then return false end
			local last: number = utf8.offset(text, 2, at) or #text + 1
			if key.ctrl or key.alt then
				while last <= #text and text:sub(at, last - 1):match("^%s+$") do last = utf8.offset(text, 2, last) or #text + 1 end
				while last <= #text and not text:sub(last, last):match("%s") do last = utf8.offset(text, 2, last) or #text + 1 end
			end
			to, inserted = units(text:sub(1, last - 1)), ""
		elseif key.name == "enter" and field and field.kind == "lines" then inserted = "\n"
		elseif key.text and key.text ~= "" and not (key.ctrl or key.meta or key.alt) then inserted = key.text
		elseif key.name == "space" and not (key.ctrl or key.meta or key.alt) then inserted = " " end
		if inserted == nil then return false end
		local first, last = byte_at(text, from), byte_at(text, to)
		replace_text(state, slot, field, text:sub(1, first - 1) .. inserted .. text:sub(last), from + units(inserted))
		return true
	end

	local function tab_field(state, backwards, cx)
		if state.mode == "quick" then focus_id(state, "main.quick.target"); return end
		if state.mode ~= "edit" then
			if state.focus == "main.toolbar.search.query" then
				focus_id(state, "")
			else
				focus_id(state, "main.toolbar.search.query")
			end
			return
		end
		local ids = {}
		for _, id in SECTIONS[state.section].ids do
			local field = field_for(id)
			if field and field.kind == "steps" then
				for _, step in state.values.loginSteps or {} do
					table.insert(ids, step_path(step.id, "expect")); table.insert(ids, step_path(step.id, "send"))
				end
			elseif field and field.kind ~= "bool" and field.kind ~= "color" then table.insert(ids, input_path(id)) end
		end
		if #ids == 0 then return end
		local at = 0
		for index, id in ids do if id == state.focus then at = index end end
		local index = if at == 0 then (if backwards then #ids else 1) else ((at - 1 + (if backwards then -1 else 1)) % #ids) + 1
		focus_id(state, ids[index])
	end

	local function action(state, act, value, cx, mods, item, source_id)
		-- The bundle sends a complete command; window events can supply a
		-- separate value. Only split the first '=' so values remain intact.
		if type(act) == "string" then
			local name, suffix = act:match("^([^=]+)=(.*)$")
			if name then act, value = name, suffix end
		end
		set_active_cx(cx)
		if act == "window-ready" then
			local kind, wk = tostring(value or ""):match("^(%a+):(.*)$")
			local resolved_wk = if wk ~= nil then wk else (state.lastWindow or "")
			if wk ~= nil then
				state.lastWindow = wk
			end
			if cx and cx.pane and kind then
				pane_peers[cx.pane] = {
					ready = true,
					isLocal = (kind == "local"),
					windowKey = resolved_wk,
					cx = cx,
				}
			end
			if kind then state.remoteHost = (kind ~= "local") end
			sync_profiles_to_window(cx, state)
			return
		elseif act == "hostkey-ans" then
			local nonce, ans = tostring(value or ""):match("^(%x+):(.+)$")
			if nonce then
				hostkey_state.sent[nonce] = nil
				if hostkey_state.modal and hostkey_state.modal.nonce == nonce then
					hostkey_state.modal = nil
					clear_hostkey_status(cx)
				end
				if ans == "yes" or ans == "no" or (type(ans) == "string" and ans:match("^replace SHA256:[A-Za-z0-9%+/=]+$") ~= nil) then
					pcall(tern.fs.write, askpass_dir .. "/hostkey-" .. nonce .. ".ans", nonce .. " " .. ans)
				end
			end
			return
		elseif act == "connect-id" and type(value) == "string" then
			local cid, cmode, chow = value:match("^([^:]+):([%a]+):([%a]+)$")
			if cid and cmode and chow then
				go(state, cx, cid, cmode, chow)
			else
				local cid2, chow2 = value:match("^([^:]+):([%a]+)$")
				if cid2 then go(state, cx, cid2, "shell", chow2)
				elseif value ~= "" then go(state, cx, value, "shell", "tab") end
			end
			return
		elseif act == "sftp-id" and type(value) == "string" and value ~= "" then
			local sid, upload_path = value:match("^([^\t]+)\t(.*)$")
			if sid then go(state, cx, sid, "sftp", "beside", upload_path)
			else go(state, cx, value, "sftp", "beside") end
			return
		elseif act == "bg-tunnel-start" and type(value) == "string" then
			local tid, askpass = value:match("^([^\t]+)\t(.*)$")
			if not tid or tid == "" then return end
			if askpass ~= "" then
				local expected_prefix = (askpass_dir:gsub("\\", "/"):gsub("/+$", "")) .. "/"
				local norm_ask = askpass:gsub("\\", "/")
				if windows then
					expected_prefix = expected_prefix:lower()
					norm_ask = norm_ask:lower()
				end
				if norm_ask:sub(1, #expected_prefix) ~= expected_prefix or norm_ask:find("..", 1, true) or norm_ask:find("[%z\r\n]") then
					state.notice = L("ui.book.askpassInvalid")
					return
				end
			end
			if not tunnels.supported() then
				state.notice = L("ui.bgTunnelUnsupported")
				return
			end
			local book = load_book()
			local profile = store.resolve(tid, book)
			if not profile then
				state.notice = L("ui.book.gone")
				return
			end
			local err = ssh.problems(profile, book)
			if err then state.notice = err; return end
			if not has_forwards(profile) then state.notice = L("ui.forwardNeed"); return end
			start_tunnel_with_askpass(state, cx, profile, book, if askpass ~= "" then askpass else nil, window_for(state, cx))
			return
		end
		if state.mode == "delete" then
			if act == "confirm-delete" then delete_selected(state, cx)
			elseif act == "cancel-delete" then state.mode = "list" end
			return
		end
		if state.mode == "confirm-mux" then return end
		if state.mode == "confirm-connect" then
			if act == "confirm-connect" then confirm_pending_connect(state, cx)
			elseif act == "cancel-confirm" then cancel_pending_connect(state) end
			return
		end
		if state.mode == "tools" then
			local tools = state.tools
			if act == "tools-back" then
				stop_tools(state, cx)
				state.mode, state.focus = "list", ""
				focus_id(state, "")
			elseif act == "tool-stop" then
				local stopped = stop_tools(state, cx)
				if tools then
					tools.notice = if stopped then L("ui.book.stopped") else ""
				end
			elseif act == "tool-refresh-keys" and tools then
				tools.keys = ssh_tools.list_public_keys()
				tools.notice = L("ui.book.refreshed")
			elseif act == "tool-copy-deploy" and tools and tools.deploy and type(tools.deploy.copy_cmd) == "string" and tools.deploy.copy_cmd ~= "" then
				cx:copy(tools.deploy.copy_cmd)
				tools.notice = L("ui.book.deployCopied")
				cx:toast("success", L("ui.book.copied"), L("ui.book.deployPaste"))
			elseif tools and not tools.running then
				local book = load_book()
				local profile = current(state, book)
				if not profile then
					stop_tools(state, cx)
					state.mode = "list"
					state.notice = L("ui.book.gone")
					return
				end
				if act == "tool-probe" then
					tools.running = "probe"
					tools.probe = nil
					tools.notice = L("ui.book.probing")
					ssh_tools.inspect_and_probe(cx and cx.pane, profile, book, function(res)
						if state.tools ~= tools then return end
						tools.running = nil
						tools.probe = res
						tools.notice = (res and res.summary) or ""
						if pane_is_live(cx) then pcall(function() cx:render() end) end
					end)
				elseif act == "tool-troubleshoot" then
					tools.running = "troubleshoot"
					tools.lines = {}
					tools.diagnoses = {}
					tools.notice = L("ui.book.diagnosing")
					ssh_tools.troubleshoot(cx and cx.pane, profile, book, function(_line, tail)
						if state.tools ~= tools then return end
						tools.lines = tail
						if not tools.renderTimer and pane_is_live(cx) then
							tools.renderTimer = tern.timer(60, function()
								if state.tools == tools then
									tools.renderTimer = nil
								end
								if state.mode == "tools" and pane_is_live(cx) then
									pcall(function() cx:render() end)
								end
							end)
						end
					end, function(res)
						if tools.renderTimer then
							pcall(function() tools.renderTimer:cancel() end)
							tools.renderTimer = nil
						end
						if state.tools ~= tools then return end
						tools.running = nil
						tools.lines = (res and res.lines) or tools.lines
						tools.diagnoses = (res and res.diagnoses) or {}
						tools.notice = if res and res.ok
							then L("ui.book.diagnosed")
							elseif res and res.error then res.error
							else F("ui.book.diagnosticExit", { status = res and res.status or -1 })
						if pane_is_live(cx) then pcall(function() cx:render() end) end
					end)
				elseif act == "tool-fix-key" then
					local idx = tonumber(value)
					local diag_item = idx and tools.diagnoses and tools.diagnoses[idx]
					local key_path = if diag_item and type(diag_item.key_path) == "string" then diag_item.key_path else ""
					if key_path ~= "" then
						tools.running = "fix-key"
						tools.notice = L("ui.book.updatingPermissions")
						ssh_tools.fix_key_mode(key_path, function(res)
							if state.tools ~= tools then return end
							tools.running = nil
							tools.notice = if res and res.ok then (res.message or L("ui.book.permissionsUpdated")) else ((res and res.error) or L("ui.book.permissionsFailed"))
							if pane_is_live(cx) then pcall(function() cx:render() end) end
						end)
					end
				elseif act == "tool-reset-hostkey" then
					tools.running = "reset-hostkey"
					tools.notice = L("ui.book.removingHostKey")
					ssh_tools.reset_hostkey(profile, function(res)
						if state.tools ~= tools then return end
						tools.running = nil
						tools.notice = if res and res.ok then (res.message or L("ui.book.hostKeyRemoved")) else ((res and res.error) or L("ui.book.hostKeyRemovalFailed"))
						if pane_is_live(cx) then pcall(function() cx:render() end) end
					end)
				elseif act == "tool-cm-check" or act == "tool-cm-exit" then
					tools.running = if act == "tool-cm-check" then "cm-check" else "cm-exit"
					tools.notice = if act == "tool-cm-check" then L("ui.book.checkingSocket") else L("ui.book.closingSocket")
					local fn = if act == "tool-cm-check" then ssh_tools.control_status else ssh_tools.control_exit
					fn(profile, book, function(res)
						if state.tools ~= tools then return end
						tools.running = nil
						tools.control = res
						tools.notice = (res and res.summary) or ""
						if pane_is_live(cx) then pcall(function() cx:render() end) end
					end)
				elseif act == "tool-gen-ed25519" then
					tools.running = "gen-key"
					tools.notice = L("ui.book.generating")
					ssh_tools.generate_ed25519(function(res)
						if state.tools ~= tools then return end
						tools.running = nil
						tools.keys = ssh_tools.list_public_keys()
						tools.notice = if res and res.ok then (res.message or F("ui.book.generated", { path = "id_ed25519" })) else ((res and res.error) or L("ui.book.generateFailed"))
						if pane_is_live(cx) then pcall(function() cx:render() end) end
					end)
				elseif act == "tool-deploy-key" then
					local idx = tonumber(value)
					local item = idx and tools.keys and tools.keys[idx]
					if item then
						tools.running = "deploy-key"
						tools.deploy = nil
						tools.notice = F("ui.book.deploying", { name = item.name })
						local function run_deploy(askpass)
							ssh_tools.deploy_public_key(cx and cx.pane, profile, book, item.pub_path, askpass, function(res)
								if state.tools ~= tools then return end
								tools.running = nil
								tools.deploy = res
								tools.notice = if res and res.ok then (res.message or L("ui.book.deploySuccess")) else ((res and res.error) or L("ui.book.deployFailed"))
								if pane_is_live(cx) then pcall(function() cx:render() end) end
							end)
						end
						local wanted = ssh.password_chain(profile, book)
						local entries = {}
						for _, w in wanted do
							local secret = ssh.read_pending(w.id)
							if type(secret) == "string" and secret ~= "" then
								table.insert(entries, { id = w.id, user = w.user, host = w.host, secret = secret, solo = w.solo })
							end
						end
						if #entries > 0 then
							ssh.write_askpass(profile.id, entries, function(ask_path)
								if state.tools ~= tools then return end
								run_deploy(ask_path)
							end)
						else
							local existing_ask = askpass_dir .. "/ask-" .. profile.id .. (if windows then ".rules" else ".sh")
							run_deploy(if tern.fs.exists(existing_ask) then existing_ask else nil)
						end
					end
				end
			end
			return
		end
		if state.mode == "edit" and state.confirmDiscard then
			if act == "discard-confirm" then cancel_edit(state, cx)
			elseif act == "discard-keep" then state.confirmDiscard = false end
			return
		end
		if act == "section" and state.mode == "edit" then
			state.section = math.clamp(tonumber(value) or 1, 1, #SECTIONS)
			if SECTIONS[state.section].key == "auth" then
				state.discoveredKeys = ssh_tools.list_public_keys()
			end
			focus_id(state, "")
		elseif act == "save" then save_edit(state, cx, false)
		elseif act == "save-connect" then save_edit(state, cx, true)
		elseif act == "cancel" then request_cancel_edit(state, cx)
		elseif act == "pick-key" and state.mode == "edit" then
			local idx = tonumber(value)
			local keys = state.discoveredKeys or ssh_tools.list_public_keys()
			local item = idx and keys[idx]
			if item then
				state.values.identity, state.dirty.identity = item.key_path, true
				state.cursors.identity = units(item.key_path)
				state.notice = ""
			end
		elseif act == "gen-ed25519" and state.mode == "edit" then
			if state.generatingKey then return end
			state.generatingKey = true
			state.notice = L("ui.book.generating")
			ssh_tools.generate_ed25519(function(res)
				state.generatingKey = false
				state.discoveredKeys = ssh_tools.list_public_keys()
				if res and res.ok then
					state.notice = res.message or F("ui.book.generated", { path = tostring(res.key_path) })
				else
					state.notice = (res and res.error) or L("ui.book.generateEdFailed")
				end
				if pane_is_live(cx) then pcall(function() cx:render() end) end
			end)
		elseif act == "step-add" and state.mode == "edit" then
			local steps = state.values.loginSteps
			if #steps >= 32 then state.notice = L("ui.stepLimit"); return end
			state.stepSeq = (state.stepSeq or 0) + 1
			local id = "s" .. state.stepSeq
			table.insert(steps, { id = id, expect = "", send = "", secret = false })
			state.dirty.loginSteps, state.notice = true, ""
			focus_id(state, step_path(id, "expect"))
		elseif act == "step-preset" and state.mode == "edit" then
			local steps = state.values.loginSteps
			local need = if value == "cd" then 1 else 2
			if #steps + need > 32 then state.notice = L("ui.stepLimit"); return end
			local focus_target = ""
			if value == "su" or value == "sudo" then
				state.stepSeq = (state.stepSeq or 0) + 1
				local id1 = "s" .. state.stepSeq
				table.insert(steps, { id = id1, expect = "", send = if value == "su" then "su -" else "sudo -i", secret = false })
				state.stepSeq += 1
				local id2 = "s" .. state.stepSeq
				table.insert(steps, { id = id2, expect = if value == "su" then "Password:" else "[sudo] password", send = "", secret = true })
				focus_target = step_path(id2, "send")
			elseif value == "cd" then
				state.stepSeq = (state.stepSeq or 0) + 1
				local id1 = "s" .. state.stepSeq
				table.insert(steps, { id = id1, expect = "", send = "cd /opt", secret = false })
				focus_target = step_path(id1, "send")
			else
				return
			end
			state.dirty.loginSteps, state.notice = true, ""
			focus_id(state, focus_target)
		elseif act == "reorder-step" and state.mode == "edit" then
			local moved_id = if type(item) == "string" then item:match("([^.]+)$") else nil
			local step, from_idx = step_for(state, moved_id)
			local steps = state.values.loginSteps
			if not step or not from_idx or type(steps) ~= "table" then return end
			local to_idx = math.clamp((tonumber(value) or 0) + 1, 1, #steps)
			if from_idx ~= to_idx then
				table.remove(steps, from_idx)
				table.insert(steps, to_idx, step)
				state.dirty.loginSteps = true
			end
		elseif (act == "step-up" or act == "step-down" or act == "step-remove") and state.mode == "edit" then
			local step, index = step_for(state, value)
			if not step then return end
			local steps = state.values.loginSteps
			if act == "step-remove" then
				table.remove(steps, index)
				local key = "step." .. step.id
				state.secrets[key], state.resets[key] = nil, nil
				state.clear[key] = true
				focus_id(state, "")
			else
				local target = index + (if act == "step-up" then -1 else 1)
				if target < 1 or target > #steps then return end
				steps[index], steps[target] = steps[target], steps[index]
			end
			state.dirty.loginSteps = true
		elseif act == "clear" and state.mode == "edit" and value and field_for(value) and field_for(value).kind == "secret" then
			state.clear[value] = not state.clear[value]
			state.secrets[value], state.cursors[value] = "", 0
			state.resets[value] = (state.resets[value] or 0) + 1
		elseif act == "color" and state.mode == "edit" then state.values.color, state.dirty.color = value or "", true
		elseif state.mode == "edit" then return
		elseif act == "fold" and value then
			state.collapsed = state.collapsed or {}
			state.collapsed[value] = not state.collapsed[value]
		elseif act == "pick" and value then
			local row_str, id = tostring(value):match("^(%d+):(.+)$")
			if row_str and id then
				state.row = tonumber(row_str) or state.row
				state.sel = id
			else
				state.sel = value
			end
			focus_id(state, "")
		elseif act == "go" and value then
			local row_str, id = tostring(value):match("^(%d+):(.+)$")
			if row_str and id then
				state.row = tonumber(row_str) or state.row
				state.sel = id
			else
				state.sel = value
			end
			local how = "tab"
			for _, modifier in mods or {} do if modifier == "shift" then how = "beside" end end
			open_selected(state, cx, "shell", how)
		elseif act == "connect" then open_selected(state, cx, "shell", "tab")
		elseif act == "beside" then open_selected(state, cx, "shell", "beside")
		elseif act == "below" then open_selected(state, cx, "shell", "below")
		elseif act == "sftp" then open_selected(state, cx, "sftp", "beside")
		elseif act == "forwards" then open_selected(state, cx, "forward", "tab")
		elseif act == "tools" then open_tools(state, cx)
		elseif act == "bg-tunnel" then toggle_bg_tunnel(state, cx)
		elseif act == "edit" then begin_edit(state, 1)
		elseif act == "new" then begin_new(state, false)
		elseif act == "duplicate" then begin_new(state, true)
		elseif act == "import" then import_config(state, cx)
		elseif act == "export" then export_config(state, cx)
		elseif act == "copy-cmd" then copy_command(state, cx)
		elseif act == "refresh-book" then
			invalidate_book()
		elseif act == "edit-id" and type(value) == "string" and value ~= "" then
			state.sel = value
			begin_edit(state, 1)
		elseif act == "reorder-profile" then
			local gkey = if type(source_id) == "string" then source_id:match("%.([^.]+)%.items$") else nil
			local group_name = if gkey and state.groupByKey then state.groupByKey[gkey] else nil
			local moved_id = if type(item) == "string" then item:match("([^.]+)$") else nil
			if group_name ~= nil and moved_id and store.reorder_profile(moved_id, group_name, (tonumber(value) or 0) + 1) then
				state.sel = moved_id
				invalidate_book()
				sync_profiles_to_window(cx, state)
				refresh_chrome_and_book()
			end
		elseif act == "drop-profile" then
			local target_id = if type(source_id) == "string" then source_id:match("([^.]+)$") else nil
			local moved_id = if type(item) == "string" then item:match("([^.]+)$") else nil
			local side = if value == "after" then "after" else "before"
			if target_id and moved_id and store.move_profile_relative(moved_id, target_id, side) then
				state.sel = moved_id
				invalidate_book()
				sync_profiles_to_window(cx, state)
				refresh_chrome_and_book()
			end
		elseif act == "drop-group" then
			local gkey = if type(source_id) == "string" then (source_id:match("%.([^.]+)%.items$") or source_id:match("%.([^.]+)%.head%-") or source_id:match("%.([^.]+)$")) else nil
			local group_name = if gkey and state.groupByKey then state.groupByKey[gkey] else nil
			local moved_id = if type(item) == "string" then item:match("([^.]+)$") else nil
			if group_name ~= nil and moved_id and store.reorder_profile(moved_id, group_name, nil) then
				state.sel = moved_id
				invalidate_book()
				sync_profiles_to_window(cx, state)
				refresh_chrome_and_book()
			end
		elseif act == "move-up" then store.move_in_group(state.sel, -1); invalidate_book(); sync_profiles_to_window(cx, state)
		elseif act == "move-down" then store.move_in_group(state.sel, 1); invalidate_book(); sync_profiles_to_window(cx, state)
		elseif act == "delete" and current(state) then
			state.mode, state.focus = "delete", ""
			focus_id(state, "")
		elseif act == "quick" then state.mode, state.quick, state.notice, state.focus = "quick", "", "", ""
		elseif act == "quick-go" then quick_connect(state, cx, false)
		elseif act == "quick-save" then quick_connect(state, cx, true)
		elseif act == "quick-back" then state.mode, state.focus = "list", ""; focus_id(state, "") end
	end

	local pane_actions = require("./pane_actions")
	local book_def
	book_def = {
		init = function(cx, args, saved)
			set_active_cx(cx)
			local state = restore(saved)
			pane_actions.attach(cx, "ssh-manager.book", state, book_def.event)
			if type(saved) ~= "table" and type(args) == "table" then
				if args[1] == "quick" then state.mode = "quick"
				elseif args[1] == "new" then begin_new(state, false)
				elseif args[1] == "import" then import_config(state, cx)
				elseif args[1] == "export" then export_config(state, cx)
				elseif type(args[1]) == "string" then
					local edit_id = args[1]:match("^edit:(.+)$")
					if edit_id and edit_id ~= "" then
						state.sel = edit_id
						begin_edit(state, 1)
					else
						local cid, cmode, chow, cwin = args[1]:match("^connect:([^:]+):([%a]+):([%a]+):?(.*)$")
						if cid and cmode and chow then
							local wk = if type(cwin) == "string" then cwin else ""
							if wk == "" and type(args[3]) == "string" then
								wk = args[3]:match("^window=(.+)$") or ""
							end
							local upload_arg = if type(args[2]) == "string" and args[2] ~= "" then args[2] else nil
							if wk ~= "" then state.lastWindow = wk end
							state.remoteHost = true
							if cx and cx.pane then
								pane_peers[cx.pane] = { ready = true, isLocal = false, windowKey = wk, cx = cx }
							end
							tern.timer(0, function()
								sync_profiles_to_window(cx, state)
								go(state, cx, cid, cmode, chow, upload_arg)
							end)
						end
					end
				end
			end
			return state
		end,
		unmount = function(state, cx)
			state.pendingMux = nil
			set_active_cx(nil, cx and cx.pane)
			pane_actions.detach(cx, state)
			stop_tools(state, cx)
			if cx and cx.pane then
				pane_peers[cx.pane] = nil
				if hostkey_state.status_pane == cx.pane then
					clear_hostkey_status(cx)
				end
			end
		end,
		title = function(_state) return L("ui.title") end,
		model = function(state, cx)
			set_active_cx(cx)
			if cx and cx.pane and pane_peers[cx.pane] then pane_peers[cx.pane].cx = cx end
			local main, dock, layer
			if state.mode == "edit" then main, dock, layer = edit_view(state)
			elseif state.mode == "quick" then main, dock, layer = quick_view(state)
			elseif state.mode == "delete" then main, dock, layer = delete_view(state)
			elseif state.mode == "confirm-connect" then main, dock, layer = confirm_connect_view(state)
			elseif state.mode == "confirm-mux" then main, dock, layer = confirm_mux_view(state)
			elseif state.mode == "tools" then main, dock, layer = tools_view(state)
			else main, dock, layer = list_view(state) end
			invalidate_book()
			if hostkey_state.modal then
				set_hostkey_status(cx)
				if hostkey_state.modal.changed then
					local m = hostkey_state.modal
					local valid_fp = type(m.newFp) == "string" and m.newFp:match("^SHA256:[A-Za-z0-9%+/=]+$") ~= nil
					local target_line = if type(m.host) == "string" and m.host ~= "" then m.host else L("pick.changedPlaceholderBare")
					local loc_line = if type(m.offendingLines) == "string" and m.offendingLines ~= ""
						then F("ui.book.knownHostsLine", { path = if type(m.knownHosts) == "string" and m.knownHosts ~= "" then m.knownHosts else "known_hosts", line = m.offendingLines })
						elseif type(m.knownHosts) == "string" and m.knownHosts ~= "" then F("ui.book.knownHosts", { path = m.knownHosts })
						else F("ui.book.knownHosts", { path = "~/.ssh/known_hosts" })
					local old_desc = if type(m.oldType) == "string" and m.oldType ~= "" and type(m.oldFp) == "string" and m.oldFp ~= ""
						then (m.oldType .. " " .. m.oldFp)
						elseif type(m.oldFp) == "string" then m.oldFp
						else ""
					local new_desc = if type(m.newType) == "string" and m.newType ~= ""
						then (m.newType .. " " .. (m.newFp or ""))
						else (m.newFp or "")
					local actions_row = {
						button(L("pick.changedNo"), "hostkey-ans=" .. m.nonce .. ":no"),
					}
					if valid_fp then
						table.insert(actions_row, button(L("modal.changedYes"), "hostkey-ans=" .. m.nonce .. ":replace " .. m.newFp, "danger"))
					end
					layer = node("col", { role = "ssh.delete-overlay" }, {
						node("div", { key = "hkdialog", class = "ssh-delete-dialog", role = "alertdialog", ["aria-modal"] = "true", ["aria-label"] = L("modal.changedTitle") }, {
							el("div", "ssh-detail-title", nil, L("modal.changedTitle")),
							el("div", "ssh-target", nil, target_line),
							el("div", "ssh-hint", nil, loc_line),
							if old_desc ~= "" then el("div", "ssh-hint", nil, F("pick.changedOld", { fp = old_desc })) else el("div", "ssh-hint", nil, L("pick.changedWarn")),
							el("div", "ssh-hint", nil, F("pick.changedNew", { fp = new_desc })),
							el("div", "ssh-actions ssh-delete-actions", actions_row),
						}),
					})
				else
					layer = node("col", { role = "ssh.delete-overlay" }, {
						node("div", { key = "hkdialog", class = "ssh-delete-dialog", role = "alertdialog", ["aria-modal"] = "true", ["aria-label"] = L("ui.book.verifyKey") }, {
							el("div", "ssh-detail-title", nil, L("ui.book.verifyKey")),
							el("div", "ssh-hint", nil, hostkey_state.modal.text),
							el("div", "ssh-actions ssh-delete-actions", {
								button(L("pick.no"), "hostkey-ans=" .. hostkey_state.modal.nonce .. ":no"),
								button(L("ui.book.trustKey"), "hostkey-ans=" .. hostkey_state.modal.nonce .. ":yes", "primary"),
							}),
						}),
					})
				end
			elseif hostkey_state.status_active then
				clear_hostkey_status(cx)
			end
			return {
				main = main, dock = dock, layer = layer, mode = state.mode,
				narrow = cx.cols < 78, draft = if state.mode == "edit" then state.draftId else nil,
				focusRequest = state.focusRequest, focusTarget = state.focusTarget,
			}
		end,
		key = function(state, key, cx)
			set_active_cx(cx)
			if hostkey_state.modal then
				local mod = key.ctrl or key.meta or key.alt
				if key.name == "escape" or (key.name == "n" and not mod) then
					action(state, "hostkey-ans", hostkey_state.modal.nonce .. ":no", cx)
				elseif not hostkey_state.modal.changed and (key.name == "enter" or (key.name == "y" and not mod)) then
					action(state, "hostkey-ans", hostkey_state.modal.nonce .. ":yes", cx)
				end
				return true
			end
			if state.mode == "delete" then
				if key.name == "escape" then state.mode = "list"; return true
				elseif key.name == "enter" then delete_selected(state, cx); return true end
				return false
			end
			if state.mode == "confirm-mux" then
				-- Enter may be repeated from the preceding connect confirmation.
				if key.name == "escape" then answer_mux(state, cx, "mux-cancel")
				elseif key.name == "n" then answer_mux(state, cx, "mux-skip")
				elseif key.name == "y" then answer_mux(state, cx, "mux-install") end
				return true
			end
			if state.mode == "confirm-connect" then
				if key.name == "escape" then cancel_pending_connect(state); return true
				elseif key.name == "enter" then confirm_pending_connect(state, cx); return true end
				return false
			end
			if state.mode == "tools" then
				if key.name == "escape" then
					if state.tools and state.tools.running then
						action(state, "tool-stop", nil, cx)
					else
						action(state, "tools-back", nil, cx)
					end
					return true
				end
				return false
			end
			if state.mode == "edit" and state.confirmDiscard then
				if key.name == "escape" then state.confirmDiscard = false; return true
				elseif key.name == "enter" then cancel_edit(state, cx); return true end
				return false
			end
			if key.name == "tab" then tab_field(state, key.shift, cx); return true end
			if state.mode == "edit" then
				if key.name == "escape" then request_cancel_edit(state, cx); return true
				elseif key.name == "enter" and (key.ctrl or key.meta) then save_edit(state, cx, true); return true end
				return text_key(state, key)
			elseif state.mode == "quick" then
				if key.name == "escape" then action(state, "quick-back", nil, cx); return true
				elseif key.name == "enter" then quick_connect(state, cx, key.ctrl or key.meta); return true end
				return text_key(state, key)
			end
			if state.focus ~= "" then
				if key.name == "escape" then state.query, state.focus = "", ""; focus_id(state, ""); return true end
				if state.focus == "main.toolbar.search.query" and (key.name == "up" or key.name == "down" or key.name == "enter") then
					state.focus = ""
					focus_id(state, "")
				else
					return text_key(state, key)
				end
			end
			if key.name == "down" or key.name == "j" or key.name == "up" or key.name == "k" then
				local flat = sync(state, load_book())
				if #flat == 0 then return false end
				state.row = math.clamp(state.row + (if key.name == "up" or key.name == "k" then -1 else 1), 1, #flat)
				state.sel = flat[state.row].id; return true
			elseif key.name == "enter" then open_selected(state, cx, "shell", if key.shift then "beside" else "tab"); return true end
			local keys = { b = "beside", w = "below", s = "sftp", f = "forwards", p = "tools", t = "bg-tunnel", e = "edit", n = "new", d = "duplicate", x = "delete", delete = "delete", i = "import", o = "export", y = "copy-cmd", q = "quick", ["["] = "move-up", ["]"] = "move-down" }
			if keys[key.name] then action(state, keys[key.name], nil, cx); return true
			elseif key.name == "/" then focus_id(state, "main.toolbar.search.query"); return true end
			return false
		end,
		event = function(state: any, ev, cx)
			set_active_cx(cx)
			if type(ev.window) == "string" and ev.window ~= "" then
				state.lastWindow = ev.window
				if cx and cx.pane and pane_peers[cx.pane] then
					pane_peers[cx.pane].windowKey = ev.window
					pane_peers[cx.pane].cx = cx
				end
			end
			if ev.ev == "action" and ev.act then
				-- Window commands, including remote/local peer registration.
				action(state, ev.act, ev.value, cx, ev.mods, ev.item, ev.id)
				return
			end
			local id = ev.key or ""
			if ev.ev == "shortcut" then
				local chord = ev.value
				book_def.key(state, {
					name = chord:match("([^+]+)$"), ctrl = chord:find("ctrl+", 1, true) ~= nil,
					meta = chord:find("cmd+", 1, true) ~= nil, shift = chord:find("shift+", 1, true) ~= nil,
				}, cx)
			elseif ev.ev == "command" or ev.ev == "shift-action" then
				if state.pendingMux and not hostkey_state.modal then
					answer_mux(state, cx, ev.value)
					return
				end
				action(state, ev.value, nil, cx, if ev.ev == "shift-action" then { "shift" } else nil)
			elseif not hostkey_state.modal and not state.confirmDiscard then
				if ev.ev == "focus" and text_slot(state, id) then state.focus = id
				elseif ev.ev == "blur" and state.focus == id then state.focus = ""
				elseif ev.ev == "input" or ev.ev == "secret" then
					local key, field = text_slot(state, id)
					-- A stale write from another window must never turn a password into plain text.
					if key and (ev.ev == "secret") == (field ~= nil and field.kind == "secret") then
						replace_text(state, key, field, ev.value)
					end
				elseif ev.ev == "toggle" and state.mode == "edit" then
					local field = field_for(id)
					if field and field.kind == "bool" then state.values[id], state.dirty[id] = ev.value == "1", true end
					local stepid = id:match("^step%.([%w]+)$")
					if stepid then toggle_step_secret(state, stepid, ev.value == "1") end
				elseif ev.ev == "drop-profile" then
					local item, side = ev.value:match("^([^\t]+)\t(%a+)$")
					if item then action(state, ev.ev, side, cx, nil, item, id) end
				elseif ev.ev == "reorder-step" or ev.ev == "reorder-profile" or ev.ev == "drop-group" then
					local item, index = ev.value:match("^([^\t]+)\t(%d+)$")
					if item then action(state, ev.ev, index, cx, nil, item, id) end
				end
			end
		end,
		save = function(state)
			local values, dirty, stepClear = {}, {}, {}
			for _, field in store.fields do
				if field.kind ~= "secret" then
					values[field.id] = if field.kind == "steps" then copy_steps(state.values[field.id]) else state.values[field.id]
					dirty[field.id] = state.dirty[field.id]
				end
			end
			for key, clear in state.clear do if key:match("^step%.") and clear then stepClear[key] = true end end
			return { sel = state.sel, row = state.row, query = state.query, mode = state.mode,
				section = state.section, values = values, dirty = dirty, quick = state.quick, isNew = state.isNew,
				stepSeq = state.stepSeq, stepClear = stepClear, pwClear = state.clear.password == true, collapsed = state.collapsed }
		end,
	}

	tern.block.define("book", book_def)
end

return M
