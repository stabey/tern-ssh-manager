-- Window-side modal coordinator for New/Edit/Quick/Import/Inspect+Diagnose.
-- Each open uses a fresh mount ID so re-opening while mounted always starts a clean UI VM.
local editor = require("./editor")
local i18n = require("./i18n")
local T = i18n.t

local M = {}

local mount_seq = 0
local active_mount_id: string? = nil
local active_dirty = false
local active_request_replace: (() -> ())? = nil
local active_refresh_locale: (() -> ())? = nil
local active_stop_tools: ((any?) -> ())? = nil
local pending_open: { mode: string, id: string?, opts: any }? = nil
local active_troubleshoot: { hostId: any, session: string, timer: any }? = nil

tern.on("locale", function()
	if active_refresh_locale then active_refresh_locale() end
end)

local function stop_active_troubleshoot(cx: any?)
	local ts = active_troubleshoot
	if not ts then return end
	active_troubleshoot = nil
	if ts.timer then
		pcall(function() ts.timer:cancel() end)
	end
	if cx and cx.hosts then
		pcall(function()
			cx.hosts:send(ts.hostId, { rpc = "tools_stop", session = ts.session })
		end)
	end
end

local function close_active(cx: any?)
	stop_active_troubleshoot(cx)
	if active_stop_tools then
		local stopper = active_stop_tools
		active_stop_tools = nil
		stopper(cx)
	end
	active_dirty = false
	active_request_replace = nil
	active_refresh_locale = nil
	pending_open = nil
	if active_mount_id then
		local prev = active_mount_id
		active_mount_id = nil
		pcall(tern.ui.unmount, prev)
	end
end

local function collect(draft: any, ev: any)
	local key, value, kind = ev.key, ev.value, ev.ev
	if kind == "field" then
		draft.fields[key] = value
	elseif kind == "clear-secret" and key == "password" then
		draft.clearPassword = (value == "1")
	elseif kind == "select" then
		draft.selected[key] = value
	elseif kind == "reset" then
		draft.steps = {}
	elseif kind == "step" then
		draft.steps = draft.steps or {}
		table.insert(draft.steps, { id = key, secret = value == "1", expect = "", send = "" })
	elseif kind == "expect" or kind == "send" then
		if type(draft.steps) == "table" and #draft.steps > 0 then
			local row = draft.steps[#draft.steps]
			if row and row.id == key then row[kind] = value end
		end
	end
end

local function collect_live_draft(live_draft: any, ev: any)
	local act, value = tostring(ev.ev or ""), tostring(ev.value or "")
	if act:sub(1, 6) == "field:" then
		local fid = act:sub(7)
		if fid ~= "" and fid ~= "password" then
			live_draft.fields[fid] = value
		end
	elseif act == "secret" then
		live_draft.hasPasswordSecret = (value == "1")
	elseif act == "clear-password" then
		live_draft.clearPassword = (value == "1")
	elseif act == "section" then
		live_draft.section = tonumber(value) or 1
	elseif act == "steps-reset" then
		live_draft.steps = {}
	elseif act:sub(1, 5) == "step:" then
		local sid = act:sub(6)
		if sid ~= "" then
			live_draft.steps = live_draft.steps or {}
			table.insert(live_draft.steps, { id = sid, secret = (value == "1"), expect = "", send = "" })
		end
	elseif act:sub(1, 12) == "step-expect:" then
		local sid = act:sub(13)
		if type(live_draft.steps) == "table" and #live_draft.steps > 0 then
			local row = live_draft.steps[#live_draft.steps]
			if row and row.id == sid then row.expect = value end
		end
	elseif act:sub(1, 10) == "step-send:" then
		local sid = act:sub(11)
		if type(live_draft.steps) == "table" and #live_draft.steps > 0 then
			local row = live_draft.steps[#live_draft.steps]
			if row and row.id == sid and not row.secret then row.send = value end
		end
	elseif act == "step-secret" then
		live_draft.hasStepSecret = (value == "1")
	end
end

local mount_session

mount_session = function(cx: any, mode: string, id: string?, opts: any, session: any, model: any, inspect_data: any, restore_draft: any, confirm_discard: boolean, fetch_keys: boolean)
	local target_host = opts.host
	local is_remote = target_host ~= nil and target_host.kind ~= "local"
	local host_id = if is_remote then target_host.id else "local"

	mount_seq += 1
	local my_mount_id = "ssh-editor-" .. tostring(mount_seq)
	local my_session_tag = tostring(mount_seq)
	active_mount_id = my_mount_id
	active_dirty = restore_draft ~= nil
	local draft: { [string]: any } = { fields = {}, selected = {}, clearPassword = false }
	-- In-memory non-secret draft mirror so host Escape dismissal (`closed("dismissed")`)
	-- never silently loses unsaved edits. Secrets are never mirrored here.
	local live_draft = if type(restore_draft) == "table" then {
		fields = table.clone(restore_draft.fields or {}),
		clearPassword = restore_draft.clearPassword == true,
		steps = if type(restore_draft.steps) == "table" then restore_draft.steps else nil,
		section = tonumber(restore_draft.section) or 1,
		hasPasswordSecret = restore_draft.hasPasswordSecret == true,
		hasStepSecret = restore_draft.hasStepSecret == true,
	} else {
		fields = {},
		clearPassword = false,
		steps = nil :: any,
		section = 1,
		hasPasswordSecret = false,
		hasStepSecret = false,
	}
	-- A remote submit is in flight: ignore further submits (double click,
	-- Ctrl+S then Ctrl+Enter) so the host does not save the profile twice.
	local inflight = false

	local function still_open(): boolean
		return active_mount_id == my_mount_id
	end

	local function clear_oneshot()
		-- One-shot UI directives: jump-to-field, auto-fill identity, replace-confirm,
		-- and draft restoration must not re-fire on later background updates.
		model.errorField = nil
		model.autoFillIdentity = nil
		model.confirmReplace = nil
		model.confirmDiscard = nil
		model.draftValues = nil
		model.draftSteps = nil
		model.draftClearPassword = nil
		model.initialSection = nil
		model.restoredHadSecret = nil
	end

	local function push_model()
		if still_open() then
			pcall(tern.ui.update, my_mount_id, model)
		end
		clear_oneshot()
	end

	active_stop_tools = function(stop_cx: any?)
		if mode == "inspect" and type(model.tools) == "table" and tostring(model.tools.running or "") ~= "" then
			model.tools.running = ""
			if stop_cx and stop_cx.hosts then
				pcall(function()
					stop_cx.hosts:send(host_id, { rpc = "tools_stop", session = my_session_tag })
				end)
			end
		end
	end

	active_refresh_locale = function()
		-- A rejected draft (including any passwords) is never retained for
		-- replay. Drop its stale validation banner; the next submit validates
		-- in the new locale. Keep remote tool output in its original language.
		if not is_remote and mode ~= "inspect" then model.error = "" end
		editor.refresh_locale(model, inspect_data)
		push_model()
	end

	active_request_replace = function()
		if still_open() then
			model.confirmReplace = true
			push_model()
		end
	end

	if type(restore_draft) == "table" then
		model.draftValues = live_draft.fields
		model.draftClearPassword = live_draft.clearPassword
		if type(live_draft.steps) == "table" then
			model.draftSteps = tern.json.array(live_draft.steps)
		end
		model.initialSection = live_draft.section
		model.confirmDiscard = confirm_discard == true
		model.restoredHadSecret = live_draft.hasPasswordSecret or live_draft.hasStepSecret
	end

	local function start_troubleshoot_poll()
		if active_troubleshoot and active_troubleshoot.timer then
			pcall(function() active_troubleshoot.timer:cancel() end)
		end
		local rec = { hostId = host_id, session = my_session_tag, timer = nil :: any }
		active_troubleshoot = rec
		local function tick(fresh: any)
			if not fresh or active_troubleshoot ~= rec or not still_open() then return end
			fresh.hosts:send(host_id, { rpc = "troubleshoot_poll", session = my_session_tag }):next(function(res, _err, fresh2)
				if not still_open() or active_troubleshoot ~= rec then return end
				if type(res) == "table" and res.ok then
					model.tools.lines = res.lines or tern.json.array()
					model.tools.diagnoses = res.diagnoses or tern.json.array()
					model.tools.notice = tostring(res.notice or "")
					if not res.running then
						model.tools.running = ""
						active_troubleshoot = nil
						push_model()
						return
					end
					push_model()
				end
				if fresh2 and active_troubleshoot == rec and still_open() then
					rec.timer = tern.timer(180, tick)
				end
			end)
		end
		rec.timer = tern.timer(180, tick)
	end

	local function handle_tools_event(ev: any, fresh: any)
		local act = tostring(ev.ev or "")
		local val = tostring(ev.value or "")
		if act == "gen-ed25519" then
			if mode == "new" or mode == "edit" then
				model.generatingKey = true
				push_model()
			elseif mode == "inspect" then
				model.tools.running = "gen-key"
				model.tools.notice = T("ui.form.generating")
				push_model()
			end
			fresh.hosts:send(host_id, { rpc = "gen_ed25519" }, { timeout_ms = 60000 }):next(function(res, rpc_err, fresh2)
				if not still_open() then return end
				local ok_gen = type(res) == "table" and res.ok == true
				local gen_res = if type(res) == "table" then res.result else nil
				if type(res) == "table" and type(res.keys) == "table" then
					model.keys = res.keys
				end
				if mode == "new" or mode == "edit" then
					model.generatingKey = false
					if ok_gen and type(gen_res) == "table" and type(gen_res.key_path) == "string" then
						model.autoFillIdentity = gen_res.key_path
						if fresh2 then fresh2:toast("success", T("ui.form.key"), gen_res.message or T("ui.form.generated", { path = gen_res.key_path })) end
					elseif fresh2 then
						fresh2:toast("error", T("ui.form.key"), (gen_res and gen_res.error) or rpc_err or T("ui.form.generateFailed"))
					end
				elseif mode == "inspect" then
					model.tools.running = ""
					model.tools.notice = if ok_gen and gen_res then (gen_res.message or T("ui.form.generated", { path = "id_ed25519" }))
						else ((gen_res and gen_res.error) or rpc_err or T("ui.form.generateFailed"))
				end
				push_model()
			end)
			return
		end

		if mode ~= "inspect" then return end
		local tools = model.tools

		if act == "stop" then
			stop_active_troubleshoot(fresh)
			fresh.hosts:send(host_id, { rpc = "tools_stop", session = my_session_tag }):next(function()
				if not still_open() then return end
				tools.running = ""
				tools.notice = T("ui.form.stopped")
				push_model()
			end)
			return
		elseif act == "refresh-keys" then
			fresh.hosts:send(host_id, { rpc = "list_keys" }):next(function(res)
				if not still_open() then return end
				if type(res) == "table" and type(res.keys) == "table" then
					model.keys = res.keys
					tools.notice = T("ui.form.keysRefreshed")
					push_model()
				end
			end)
			return
		elseif act == "copy-deploy" then
			if type(tools.deploy) == "table" and type(tools.deploy.copy_cmd) == "string" and tools.deploy.copy_cmd ~= "" then
				fresh:copy(tools.deploy.copy_cmd)
				tools.notice = T("ui.form.deployCopied")
				fresh:toast("success", T("ui.form.copied"), T("ui.form.deployPaste"))
				push_model()
			end
			return
		end

		if tools.running ~= "" then return end

		if act == "probe" then
			tools.running = "probe"
			tools.probe = nil
			tools.notice = T("ui.form.probing")
			push_model()
			fresh.hosts:send(host_id, { rpc = "probe", id = session.id, session = my_session_tag }, { timeout_ms = 60000 }):next(function(res, rpc_err)
				if not still_open() then return end
				tools.running = ""
				if type(res) == "table" and res.ok and type(res.probe) == "table" then
					tools.probe = res.probe
					tools.notice = tostring(res.probe.summary or "")
				else
					tools.notice = (type(res) == "table" and res.error) or rpc_err or T("ui.form.probeFailed")
				end
				push_model()
			end)
		elseif act == "troubleshoot" then
			tools.running = "troubleshoot"
			tools.lines = tern.json.array()
			tools.diagnoses = tern.json.array()
			tools.notice = T("ui.form.streaming")
			push_model()
			fresh.hosts:send(host_id, { rpc = "troubleshoot_start", id = session.id, session = my_session_tag }):next(function(res, rpc_err)
				if not still_open() then return end
				if type(res) == "table" and res.ok then
					start_troubleshoot_poll()
				else
					tools.running = ""
					tools.notice = (type(res) == "table" and res.error) or rpc_err or T("ui.form.troubleshootFailed")
					push_model()
				end
			end)
		elseif act == "fix-key" then
			local idx = tonumber(val)
			local item = idx and tools.diagnoses and tools.diagnoses[idx]
			local kp = if type(item) == "table" and type(item.key_path) == "string" then item.key_path else ""
			if kp == "" then return end
			tools.running = "fix-key"
			tools.notice = T("ui.form.permissionsUpdating")
			push_model()
			fresh.hosts:send(host_id, { rpc = "fix_key", id = session.id, keyPath = kp }, { timeout_ms = 30000 }):next(function(res, rpc_err)
				if not still_open() then return end
				tools.running = ""
				local r = if type(res) == "table" then res.result else nil
				tools.notice = if type(r) == "table" and r.ok then (r.message or T("ui.form.permissionsUpdated"))
					else ((type(r) == "table" and r.error) or (type(res) == "table" and res.error) or rpc_err or T("ui.form.permissionsFailed"))
				push_model()
			end)
		elseif act == "reset-hostkey" then
			tools.running = "reset-hostkey"
			tools.notice = T("ui.form.removingKey")
			push_model()
			fresh.hosts:send(host_id, { rpc = "reset_hostkey", id = session.id }, { timeout_ms = 30000 }):next(function(res, rpc_err)
				if not still_open() then return end
				tools.running = ""
				local r = if type(res) == "table" then res.result else nil
				tools.notice = if type(r) == "table" and r.ok then (r.message or T("ui.form.keyRemoved"))
					else ((type(r) == "table" and r.error) or (type(res) == "table" and res.error) or rpc_err or T("ui.form.removeKeyFailed"))
				push_model()
			end)
		elseif act == "cm-check" or act == "cm-exit" then
			tools.running = act
			tools.notice = T(if act == "cm-check" then "ui.form.checkSocket" else "ui.form.closeSocket")
			push_model()
			local rpc_name = if act == "cm-check" then "cm_check" else "cm_exit"
			fresh.hosts:send(host_id, { rpc = rpc_name, id = session.id }, { timeout_ms = 30000 }):next(function(res, rpc_err)
				if not still_open() then return end
				tools.running = ""
				if type(res) == "table" and res.ok and type(res.control) == "table" then
					tools.control = res.control
					tools.notice = tostring(res.control.summary or "")
				else
					tools.notice = (type(res) == "table" and res.error) or rpc_err or T("ui.form.socketFailed")
				end
				push_model()
			end)
		elseif act == "deploy-key" then
			local idx = tonumber(val)
			local item = idx and model.keys and model.keys[idx]
			if type(item) ~= "table" then return end
			tools.running = "deploy-key"
			tools.deploy = nil
			tools.notice = T("ui.form.deploying", { name = tostring(item.name) })
			push_model()
			local function send_deploy(use_cx: any, askpass: string?)
				if not use_cx or not still_open() then return end
				use_cx.hosts:send(host_id, {
					rpc = "deploy_key",
					id = session.id,
					pubPath = item.pub_path,
					keyName = item.name,
					askpass = askpass or "",
					session = my_session_tag,
				}, { timeout_ms = 90000 }):next(function(res, rpc_err)
					if not still_open() then return end
					tools.running = ""
					if type(res) == "table" and res.ok and type(res.deploy) == "table" then
						tools.deploy = res.deploy
						tools.notice = if res.deploy.ok then (res.deploy.message or T("ui.form.deployed"))
							else (res.deploy.error or T("ui.form.deployFailed"))
					else
						tools.notice = (type(res) == "table" and res.error) or rpc_err or T("ui.form.deployFailed")
					end
					push_model()
				end)
			end
			if not is_remote and opts.prepareAskpass then
				opts.prepareAskpass(fresh, session.id, function(done_cx: any, askpass: string?)
					if not done_cx or not still_open() then return end
					send_deploy(done_cx, askpass)
				end)
			else
				send_deploy(fresh, nil)
			end
		end
	end

	local function handle_inspect_event(ev: any, fresh: any)
		local act = tostring(ev.ev or "")
		local val = tostring(ev.value or "")
		if act == "connect" then
			local cmode, how = val:match("^([^\t]+)\t([^\t]+)$")
			close_active(fresh)
			if opts.launch then opts.launch(fresh, target_host, cmode or "shell", session.id, how or "tab") end
		elseif act == "sftp" then
			close_active(fresh)
			if opts.launch then opts.launch(fresh, target_host, "sftp", session.id, "beside") end
		elseif act == "copy-cmd" then
			if opts.copyCmd then opts.copyCmd(fresh, target_host, session.id) end
		elseif act == "edit" then
			M.open(fresh, "edit", session.id, opts)
		elseif act == "duplicate" then
			close_active(fresh)
			if opts.duplicate then opts.duplicate(fresh, target_host, session.id) end
		elseif act == "delete" then
			close_active(fresh)
			if opts.delete then opts.delete(fresh, target_host, session.id) end
		elseif act == "bg-tunnel" and opts.toggleTunnel then
			opts.toggleTunnel(fresh, target_host, session.id, function(done_cx: any, res: any)
				if not still_open() then return end
				if type(res) == "table" then
					model.tunnel = res.tunnel
					if type(res.error) == "string" and res.error ~= "" then
						model.error = res.error
					else
						model.error = ""
					end
				end
				if done_cx then
					done_cx.hosts:send(host_id, { rpc = "inspect_get", id = session.id }):next(function(fresh_data)
						if not still_open() then return end
						if type(fresh_data) == "table" and fresh_data.ok and type(fresh_data.profile) == "table" then
							model.tunnel = fresh_data.tunnel
							inspect_data = fresh_data
							editor.refresh_locale(model, inspect_data)
						end
						push_model()
					end)
				else
					push_model()
				end
			end)
		end
	end

	local ok_mount, mount_err = pcall(tern.ui.mount, my_mount_id, {
		ui = "editor", slot = "overlay.modal", model = model,
		closed = function(reason, message, fresh)
			if active_mount_id ~= my_mount_id then return end
			local was_dirty = active_dirty
			local stopper = active_stop_tools
			active_mount_id = nil
			active_request_replace = nil
			active_refresh_locale = nil
			active_stop_tools = nil
			stop_active_troubleshoot(fresh)
			if stopper then stopper(fresh) end
			-- Protect unsaved edits if the host dismissed the overlay.modal (e.g.
			-- Escape while focus was outside the form or phone Back): reopen with
			-- the preserved non-secret draft and ask before discarding.
			local can_recover = (reason == "dismissed")
				and was_dirty
				and not inflight
				and fresh ~= nil
				and (mode == "new" or mode == "edit" or mode == "quick")
			if can_recover then
				pending_open = nil
				mount_session(fresh, mode, id, opts, session, model, inspect_data, live_draft, true, false)
				return
			end
			active_dirty = false
			pending_open = nil
			if reason == "failed" and fresh then
				fresh:toast("error", T("ui.form.dialog"), message)
			end
		end,
		event = function(ev, fresh)
			if not fresh or not still_open() then return end
			if ev.key == "tools" then
				handle_tools_event(ev, fresh)
				return
			elseif ev.key == "inspect" then
				handle_inspect_event(ev, fresh)
				return
			elseif ev.key == "draft" then
				collect_live_draft(live_draft, ev)
				return
			elseif ev.key == "dirty" then
				if ev.ev == "state" then
					active_dirty = (ev.value == "1")
				elseif ev.ev == "replace-cancelled" then
					pending_open = nil
				end
				return
			elseif ev.key ~= "submit" then
				collect(draft, ev)
				return
			end

			local action = ev.ev
			if action == "cancel" or action == "cancel-confirmed" then
				close_active(fresh)
				return
			elseif action == "replace-confirmed" then
				local next_req = pending_open
				pending_open = nil
				active_dirty = false
				close_active(fresh)
				if next_req then
					M.open(fresh, next_req.mode, next_req.id, next_req.opts)
				end
				return
			end

			if inflight then return end
			local submitted = draft
			-- The bundle resends all differences from its initial values on retry.
			draft = { fields = {}, selected = {}, clearPassword = false }

			if is_remote then
				inflight = true
				model.saving = true
				model.error = ""
				model.errorField = nil
				push_model()
				local function settle()
					inflight = false
					model.saving = false
				end
				if session.mode == "import" and action == "import" then
					local selected = {}
					for index, profile in session.imports do
						local choice = submitted.selected[tostring(index)]
						if choice ~= nil and choice ~= "0" and choice ~= "1" then
							settle()
							model.error = T("ui.form.invalidSelection")
							push_model()
							return
						end
						if choice ~= "0" then table.insert(selected, profile) end
					end
					if #selected == 0 then
						settle()
						model.error = T("ui.form.selectHost")
						push_model()
						return
					end
					fresh.hosts:send(host_id, { rpc = "import_apply", profiles = tern.json.array(selected) }):next(function(res, rpc_err, fresh2)
						settle()
						if not fresh2 or not still_open() then return end
						if type(res) ~= "table" or not res.ok then
							model.error = (type(res) == "table" and res.error) or rpc_err or T("ui.importFail")
							push_model()
							return
						end
						close_active(fresh2)
						if opts.refresh then opts.refresh(fresh2, target_host) end
						local stats = session.importStats or { wild = 0, match = 0, ignored = 0 }
						fresh2:toast("success", i18n.t("ui.importOk"), i18n.t("ui.imported", {
							added = res.added or 0,
							updated = res.updated or 0,
							wild = stats.wild or 0,
							match = stats.match or 0,
							ignored = stats.ignored or 0,
						}))
					end)
				elseif session.mode == "quick" and (action == "connect" or action == "save-connect") then
					fresh.hosts:send(host_id, {
						rpc = "remote_quick",
						target = submitted.fields.target or "",
						save = action == "save-connect",
					}):next(function(res, rpc_err, fresh2)
						settle()
						if not fresh2 or not still_open() then return end
						if type(res) ~= "table" or not res.ok or not res.id then
							model.error = (type(res) == "table" and res.error) or rpc_err or T("ui.form.invalidTarget")
							model.errorField = "target"
							push_model()
							return
						end
						close_active(fresh2)
						if action == "save-connect" and opts.refresh then opts.refresh(fresh2, target_host) end
						if opts.launch then opts.launch(fresh2, target_host, "shell", res.id, "tab") end
					end)
				elseif (session.mode == "new" or session.mode == "edit") and (action == "save" or action == "save-connect") then
					fresh.hosts:send(host_id, {
						rpc = "remote_save",
						mode = session.mode,
						id = session.id,
						draft = submitted,
					}):next(function(res, rpc_err, fresh2)
						settle()
						if not fresh2 or not still_open() then return end
						if type(res) ~= "table" or not res.ok then
							model.error = (type(res) == "table" and res.error) or rpc_err or T("ui.form.saveFailed")
							model.errorField = if type(res) == "table" then res.errorField else nil
							push_model()
							return
						end
						close_active(fresh2)
						if opts.refresh then opts.refresh(fresh2, target_host) end
						fresh2:toast("success", "SSH", i18n.t("ui.saved"))
						if action == "save-connect" and res.id and opts.launch then
							opts.launch(fresh2, target_host, "shell", res.id, "tab")
						end
					end)
				else
					settle()
					model.error = T("ui.form.invalidAction")
					push_model()
				end
				return
			end

			local problem, result, err_field = editor.submit(session, submitted, action, fresh, opts.connect)
			if problem then
				model.error = problem
				model.errorField = err_field
				push_model()
				return
			end
			close_active(fresh)
			if action ~= "connect" and opts.refresh then opts.refresh(fresh, target_host) end
			if session.mode == "import" and type(result) == "table" then
				local stats = result.stats or { wild = 0, match = 0, ignored = 0 }
				fresh:toast("success", i18n.t("ui.importOk"), i18n.t("ui.imported", {
					added = result.added or 0,
					updated = result.updated or 0,
					wild = stats.wild or 0,
					match = stats.match or 0,
					ignored = stats.ignored or 0,
				}))
			elseif session.mode == "new" or session.mode == "edit" then
				fresh:toast("success", "SSH", i18n.t("ui.saved"))
				if type(result) == "string" and opts.launch then
					opts.launch(fresh, target_host, "shell", result, "tab")
				end
			elseif session.mode == "quick" and type(result) == "string" and opts.launch then
				opts.launch(fresh, target_host, "shell", result, "tab")
			end
		end,
	})
	clear_oneshot()
	if not ok_mount then
		if active_mount_id == my_mount_id then
			active_mount_id = nil
			active_dirty = false
			active_request_replace = nil
			active_refresh_locale = nil
			active_stop_tools = nil
			pending_open = nil
		end
		if cx then cx:toast("error", T("ui.form.dialog"), tostring(mount_err or T("ui.form.dialog"))) end
		return
	end

	if fetch_keys and cx.hosts then
		cx.hosts:send("local", { rpc = "list_keys" }, { timeout_ms = 5000 }):next(function(res)
			if not still_open() or type(res) ~= "table" or not res.ok or type(res.keys) ~= "table" then return end
			model.keys = res.keys
			push_model()
		end)
	end
end

local function mount_dialog(cx: any, mode: string, id: string?, opts: any, preloaded: any)
	close_active(cx)
	local target_host = opts.host
	local is_remote = target_host ~= nil and target_host.kind ~= "local"
	local open_opts = {
		profile = preloaded and preloaded.profile or nil,
		keys = preloaded and preloaded.keys or nil,
		isWindows = preloaded and preloaded.isWindows or (not is_remote and tern.runtime.os == "windows"),
		imports = preloaded and preloaded.found or nil,
		importPreview = preloaded and preloaded.preview or nil,
		importStats = preloaded and preloaded.stats or nil,
		inspectData = preloaded and preloaded.inspectData or nil,
		initialTab = opts.initialTab,
		liveCount = opts.liveCount,
		hostName = if is_remote then tostring(target_host.name or "") else "",
		isRemote = is_remote,
	}
	local model, err, session = editor.open(mode, id, open_opts)
	if err then
		cx:toast("error", "SSH", err)
		return
	end
	mount_session(cx, mode, id, opts, session, model, open_opts.inspectData, nil, false, preloaded and preloaded.fetchKeys == true)
end

function M.open(cx: any, mode: string, id: string?, opts: any)
	if not cx then return end
	opts = if type(opts) == "table" then opts else {}
	local target_host = opts.host or (cx.hosts and cx.hosts:current())
	opts.host = target_host
	local is_remote = target_host ~= nil and target_host.kind ~= "local"
	local host_id = if is_remote then target_host.id else "local"

	if active_mount_id ~= nil and active_dirty and active_request_replace ~= nil then
		pending_open = { mode = mode, id = id, opts = opts }
		active_request_replace()
		return
	end

	if mode == "quick" then
		mount_dialog(cx, "quick", nil, opts, nil)
		return
	end

	if mode == "inspect" then
		cx.hosts:send(host_id, { rpc = "inspect_get", id = id }):next(function(res, rpc_err, fresh)
			if not fresh then return end
			if type(res) ~= "table" or not res.ok then
				fresh:toast("error", "SSH", (type(res) == "table" and res.error) or rpc_err or i18n.t("ui.gone"))
				return
			end
			mount_dialog(fresh, "inspect", id, opts, { inspectData = res })
		end)
		return
	end

	if mode == "import" then
		if is_remote then
			cx.hosts:send(host_id, { rpc = "import_preview" }):next(function(res, rpc_err, fresh)
				if not fresh then return end
				if type(res) ~= "table" or not res.ok then
					fresh:toast("error", "SSH", (type(res) == "table" and res.error) or rpc_err or T("ui.form.readRemoteFailed"))
					return
				end
				mount_dialog(fresh, "import", nil, opts, res)
			end)
		else
			mount_dialog(cx, "import", nil, opts, nil)
		end
		return
	end

	if mode == "new" or mode == "edit" then
		if is_remote then
			cx.hosts:send(host_id, { rpc = "editor_meta", id = if mode == "edit" then id else nil }):next(function(res, rpc_err, fresh)
				if not fresh then return end
				if type(res) ~= "table" or not res.ok then
					fresh:toast("error", "SSH", (type(res) == "table" and res.error) or rpc_err or T("ui.form.loadRemoteFailed"))
					return
				end
				mount_dialog(fresh, mode, id, opts, res)
			end)
		else
			-- Open right away; the ~/.ssh/*.pub key pills fill in once list_keys answers.
			mount_dialog(cx, mode, id, opts, { keys = tern.json.array(), isWindows = tern.runtime.os == "windows", fetchKeys = true })
		end
		return
	end

	cx:toast("error", "SSH", T("ui.form.unknownDialog"))
end

function M.close(cx: any?)
	close_active(cx)
end

return M
