-- Shared profile editor, details model builder, and validation logic.
-- Used by window-side modals (local + remote RPC) and host_rpc.luau.
local store = require("./store")
local ssh = require("./ssh")
local i18n = require("./i18n")

local M = {}

local function L(key: string): string
	return i18n.t(key)
end

local function F(key: string, vars: { [string]: any }): string
	return i18n.t(key, vars)
end

function M.format_forwards(profile: any): { string }
	local rules = {}
	if type(profile) ~= "table" then return rules end
	for _, r in profile.localForwards or {} do table.insert(rules, "L " .. tostring(r)) end
	for _, r in profile.remoteForwards or {} do table.insert(rules, "R " .. tostring(r)) end
	for _, r in profile.dynamicForwards or {} do table.insert(rules, "D " .. tostring(r)) end
	return rules
end

function M.profile_search_text(profile: any): string
	if type(profile) ~= "table" then return "" end
	return table.concat({
		tostring(profile.name or ""),
		tostring(profile.group or ""),
		tostring(profile.user or ""),
		tostring(profile.host or ""),
		tostring(profile.proxyJump or ""),
		tostring(profile.port or 22),
		table.concat(profile.localForwards or {}, " "),
		table.concat(profile.remoteForwards or {}, " "),
		table.concat(profile.dynamicForwards or {}, " "),
	}, " "):lower()
end

local function localized_fields(remote: boolean?): { any }
	local out = {}
	for _, field in store.fields do
		local hint = nil
		if field.id == "password" then
			-- The host half has no keychain; on a remote host the password stays in
			-- a private pending file there (see ssh.stage_secret).
			hint = i18n.t(if remote then "ui.secretHintRemote" else "ui.secretHint")
		elseif field.id ~= "agent" and field.id ~= "x11" and field.id ~= "color" and field.id ~= "icon" then
			hint = L("h." .. field.id)
		end
		table.insert(out, {
			id = field.id,
			label = L("f." .. field.id),
			kind = field.kind,
			hint = hint,
		})
	end
	return tern.json.array(out)
end

local function tunnel_status_label(tun: any): string
	if type(tun) ~= "table" then return "" end
	if tun.status == "active" then
		return L("ui.form.active")
	elseif tun.status == "starting" then
		return L("ui.form.connecting")
	elseif tun.status == "reconnecting" then
		return L("ui.form.reconnecting")
	end
	local err = if type(tun.error) == "string" and tun.error ~= "" then tun.error else L("ui.form.tunnelFailed")
	return F("ui.form.error", { error = err })
end

function M.build_inspect_facts(profile: any, jump_chain: { string }, forwards: { string }, tun: any, live_count: number?): { any }
	local forwards_value = if #forwards == 0 then L("ui.noForwards")
		elseif #forwards <= 2 then table.concat(forwards, " · ")
		else F("ui.forwardCount", { n = #forwards }) .. " (" .. forwards[1] .. ", …)"
	local chain_text = if type(jump_chain) == "table" and #jump_chain > 2 then table.concat(jump_chain, " → ") else nil
	local facts = {
		{ label = L("ui.host"), value = if profile.host ~= "" then profile.host else "—" },
		{ label = L("ui.port"), value = tostring(profile.port or 22) },
		{ label = L("ui.user"), value = if profile.user == "" then L("ui.localUser") else profile.user },
		{ label = L("ui.auth"), value = if profile.password then L("ui.authPassword") elseif (profile.identity or "") ~= "" then L("ui.authKey") else L("ui.authAgent") },
		{ label = L("ui.jump"), value = if chain_text then chain_text elseif (profile.proxyJump or "") ~= "" then profile.proxyJump elseif (profile.proxyCommand or "") ~= "" then L("ui.proxy") else L("ui.direct") },
		{ label = L("ui.forwards"), value = forwards_value },
		{ label = L("ui.scripts"), value = if #(profile.loginSteps or {}) == 0 then L("ui.scriptsOff") else F("ui.stepCount", { n = #profile.loginSteps }) },
		{ label = L("ui.multiplex"), value = if profile.multiplex then L("ui.on") else L("ui.off") },
	}
	if type(profile.defaultPath) == "string" and profile.defaultPath ~= "" then
		table.insert(facts, { label = L("ui.form.sftpPath"), value = profile.defaultPath })
	end
	if profile.confirmConnect == true then
		table.insert(facts, { label = L("f.confirmConnect"), value = L("ui.on") })
	end
	if type(live_count) == "number" and live_count > 0 then
		table.insert(facts, { label = L("ui.form.sessions"), value = tostring(live_count) })
	end
	if type(tun) == "table" and type(tun.status) == "string" and tun.status ~= "" then
		table.insert(facts, { label = L("ui.bgTunnel"), value = tunnel_status_label(tun) })
	end
	return tern.json.array(facts)
end

-- Refresh only presentation data. The UI owns draft values and unsaved secrets.
function M.refresh_locale(model: any, inspect: any?)
	model.locale = tern.i18n.locale()
	if model.mode == "quick" then
		model.fields = tern.json.array({ { id = "target", label = L("ui.quickAria"), kind = "text", hint = L("ui.quickHint") } })
	elseif model.mode == "new" or model.mode == "edit" then
		model.fields = localized_fields(model.isRemote)
	elseif model.mode == "inspect" then
		local profile = inspect.profile
		model.profile.group = if profile.group ~= "" then profile.group else L("ui.ungrouped")
		model.facts = M.build_inspect_facts(profile, inspect.jumpChain or model.jumpChain, inspect.forwards or model.forwards, model.tunnel, model.liveCount)
	end
end

function M.open(mode: string, id: string?, opts: any?)
	opts = if type(opts) == "table" then opts else {}
	local session: { [string]: any } = { mode = mode }
	local model: { [string]: any } = {
		mode = mode,
		fields = tern.json.array(),
		values = {},
		colors = store.colors,
		icons = store.icons,
		steps = tern.json.array(),
		imports = tern.json.array(),
		keys = tern.json.array(opts.keys or {}),
		isWindows = opts.isWindows == true,
		hostName = if type(opts.hostName) == "string" then opts.hostName else "",
		isRemote = opts.isRemote == true,
	}
	if mode == "import" then
		local found = opts.imports
		local stats = opts.importStats
		local preview = opts.importPreview
		if found == nil then
			local read_found, read_stats, err = ssh.read_user_config()
			if err then return nil, err, nil end
			found, stats = read_found, read_stats
		end
		if type(found) ~= "table" or #found == 0 then
			return nil, L("ui.form.noHosts"), nil
		end
		session.imports = found
		session.importStats = stats
		if type(preview) == "table" and #preview > 0 then
			model.imports = tern.json.array(preview)
		else
			local existing = {}
			for _, profile in store.load().profiles do existing[profile.name] = true end
			for _, profile in found do
				table.insert(model.imports, {
					name = profile.name,
					target = store.target(profile),
					existing = existing[profile.name] == true,
				})
			end
		end
	elseif mode == "quick" then
		model.values.target = ""
	elseif mode == "new" or mode == "edit" then
		local profile = if mode == "edit"
			then (if opts.isRemote then opts.profile else (opts.profile or store.find(store.load(), id)))
			else store.blank()
		if not profile then return nil, i18n.t("ui.gone"), nil end
		profile = store.normalize(profile)
		session.id = profile.id
		model.hasSavedPassword = (mode == "edit" and profile.password == true)
		local saved_secrets: { [string]: boolean } = {}
		if mode == "edit" then
			for _, step in profile.loginSteps or {} do
				if step.secret == true and type(step.id) == "string" and step.id ~= "" then
					saved_secrets[step.id] = true
				end
			end
		end
		model.savedSecrets = saved_secrets
		for _, field in store.fields do
			local key = field.id
			if field.kind == "steps" then
				model.steps = store.field_text(profile, field)
			elseif field.kind == "bool" then
				model.values[key] = if profile[key] then "1" else "0"
			elseif field.kind == "color" then
				model.values[key] = profile[key]
			else
				model.values[key] = store.field_text(profile, field)
			end
		end
	elseif mode == "inspect" then
		local data = opts.inspectData
		if type(data) ~= "table" or type(data.profile) ~= "table" then
			return nil, i18n.t("ui.gone"), nil
		end
		local profile = store.normalize(data.profile)
		session.id = profile.id
		local forwards = if type(data.forwards) == "table" then data.forwards else M.format_forwards(profile)
		local jump_chain = if type(data.jumpChain) == "table" then data.jumpChain else {}
		local live_count = tonumber(opts.liveCount) or 0
		model.initialTab = if opts.initialTab == 2 then 2 else 1
		model.profile = {
			id = profile.id,
			name = if profile.name ~= "" then profile.name else store.target(profile),
			target = data.target or store.target(profile),
			color = profile.color or "",
			icon = store.resolve_icon(profile),
			confirmConnect = profile.confirmConnect == true,
			knownHostTarget = ssh.known_host_target(profile),
		}
		model.jumpChain = tern.json.array(jump_chain)
		model.forwards = tern.json.array(forwards)
		model.hasForwards = #forwards > 0
		model.tunnelSupported = data.tunnelSupported ~= false
		model.tunnel = data.tunnel
		model.allowCm = data.allowCm == true
		model.liveCount = live_count
		model.isWindows = data.isWindows == true
		model.keys = tern.json.array(data.keys or {})
		model.tools = {
			running = "",
			notice = "",
			probe = nil,
			lines = tern.json.array(),
			diagnoses = tern.json.array(),
			control = nil,
			deploy = nil,
		}
	else
		return nil, L("ui.form.unknownEditor"), nil
	end
	M.refresh_locale(model, opts.inspectData)
	return model, nil, session
end

function M.quick_in_store(target: string?, save: boolean?): (string?, string?)
	local spec, err = ssh.parse_target(target or "")
	if err then return err, nil end
	spec.name, spec.group = spec.host, i18n.t("ui.quickGroup")
	if save then return nil, store.create(spec).id end
	spec.id = store.alloc(store.load(), "e")
	store.put_ephemeral(spec)
	return nil, spec.id
end

local function apply_fields(profile: any, fields: { [string]: any }): (string?, string?)
	for key, value in fields or {} do
		local field = store.field_by_id(key)
		if not field or field.kind == "steps" or type(value) ~= "string" then
			return L("ui.form.invalidField"), key
		end
		if field.kind == "secret" then
			if #value > 1024 or value:find("[\r\n%z]") then
				return i18n.t("ui.passwordLine"), key
			end
			if value ~= "" then profile[key] = true end
		elseif field.kind == "bool" then
			if value ~= "1" and value ~= "0" then
				return F("ui.form.invalidSetting", { field = L("f." .. field.id) }), key
			end
			profile[key] = value == "1"
		elseif field.kind == "color" then
			if not table.find(store.colors, value) then
				return L("ui.form.invalidColor"), key
			end
			profile[key] = value
		else
			local err = store.apply(profile, field, value)
			if err then
				return L("f." .. field.id) .. L("ui.fieldSep") .. err, key
			end
		end
	end
	return nil, nil
end

local function apply_steps(profile: any, steps: { any }, pending: { [string]: string }, forget: { [string]: boolean }): string?
	local saved = {}
	for _, old in profile.loginSteps or {} do
		if old.secret then
			local key = ssh.login_secret_id(profile.id, old.id)
			if key then saved[old.id], forget[key] = true, true end
		end
	end
	local rows = {}
	for index, step in steps do
		if type(step) ~= "table" or type(step.send) ~= "string" then return L("ui.form.invalidStep") end
		rows[index] = { id = step.id, expect = step.expect, secret = step.secret == true, send = if step.secret then "" else step.send }
	end
	profile.loginSteps = rows
	local err = ssh.login_problems(profile)
	if err then return err end
	local retained = {}
	for index, step in steps do
		if not step.secret then continue end
		local key = ssh.login_secret_id(profile.id, step.id)
		if retained[key] then return L("ui.form.duplicateCredential") end
		retained[key], forget[key] = true, nil
		if #step.send > 1024 or step.send:find("[%c]") then
			return i18n.t("ui.stepSecret", { n = index })
		elseif step.send ~= "" then
			pending[key] = step.send
		elseif not saved[step.id] then
			return i18n.t("ui.stepNeed", { n = index })
		end
	end
	return nil
end

-- Saves a new or edited profile into the current VM's `store` and stages secrets.
-- Returns: (err, profile_id, error_field, staged_keys, forget_keys)
function M.save_host_book(mode: string, id: string?, draft: any)
	draft = if type(draft) == "table" then draft else {}
	local book = store.load()
	local profile
	if mode == "new" then
		profile = store.blank()
		book.seq += 1
		profile.id = tostring(book.seq)
		table.insert(book.profiles, profile)
	else
		profile = store.find(book, id)
		if not profile then return i18n.t("ui.gone"), nil, nil, nil, nil end
	end
	local fields_in = if type(draft.fields) == "table" then draft.fields else {}
	local err, err_field = apply_fields(profile, fields_in)
	if err then return err, nil, err_field, nil, nil end

	local pending: { [string]: string } = {}
	local forget: { [string]: boolean } = {}
	local password = fields_in.password
	if password == "-" and mode == "edit" and profile.password == true then
		return F("ui.form.clearPassword", { action = L("ui.clearPassword") }), nil, "password", nil, nil
	end
	if type(password) == "string" and password ~= "" then
		profile.password = true
		pending[profile.id] = password
	elseif draft.clearPassword == true then
		profile.password = false
		forget[profile.id] = true
	end

	if draft.steps ~= nil then
		err = apply_steps(profile, draft.steps, pending, forget)
		if err then return err, nil, "loginSteps", nil, nil end
	else
		err = ssh.login_problems(profile)
		if err then return err, nil, "loginSteps", nil, nil end
	end

	err, err_field = ssh.problems(profile, book)
	if err then return err, nil, err_field, nil, nil end

	local staged = {}
	for key, secret in pending do
		local ok, stageErr = pcall(ssh.stage_secret, key, secret)
		if not ok or stageErr then
			for _, credential in staged do ssh.discard_pending(credential) end
			return (if ok then stageErr else L("ui.form.stageFailed")), nil, "password", nil, nil
		end
		table.insert(staged, key)
	end
	if not pcall(store.save, book) then
		for _, credential in staged do ssh.discard_pending(credential) end
		return L("ui.form.saveFailed"), nil, nil, nil, nil
	end
	return nil, profile.id, nil, staged, forget
end

function M.submit(session: any, draft: any, action: string, cx: any, connect: any)
	if action == "cancel" then return nil, nil, nil end
	if session.mode == "import" and action == "import" then
		local selected = {}
		for index, profile in session.imports do
			local choice = draft.selected[tostring(index)]
			if choice ~= nil and choice ~= "0" and choice ~= "1" then
				return L("ui.form.invalidSelection"), nil, nil
			end
			if choice ~= "0" then table.insert(selected, profile) end
		end
		if #selected == 0 then return L("ui.form.selectHost"), nil, nil end
		local added, updated = store.merge_imported(selected)
		return nil, { added = added, updated = updated, stats = session.importStats }, nil
	elseif session.mode == "quick" and (action == "connect" or action == "save-connect") then
		local err, id = M.quick_in_store(draft.fields.target, action == "save-connect")
		return err, id, if err then "target" else nil
	elseif (session.mode == "new" or session.mode == "edit") and (action == "save" or action == "save-connect") then
		local err, id, err_field, staged, forget = M.save_host_book(session.mode, session.id, draft)
		if err then return err, nil, err_field end
		for _, key in staged or {} do connect(cx, "seal", key, "tab") end
		for key in forget or {} do connect(cx, "forget", key, "tab") end
		return nil, (if action == "save-connect" then id else nil), nil
	end
	return L("ui.form.invalidAction"), nil, nil
end

return M
