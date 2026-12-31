-- Pure PaneUI modal for connection editing, quick connect, ~/.ssh/config import preview,
-- and full connection details + diagnostics & public key deployment.
-- Keeps drafts (including credentials) isolated in this UI VM until explicit submission.
local T = tern.i18n.t

local DEFAULT_ICONS = { "server", "terminal", "database", "shield", "globe", "code", "lock", "link" }
local VALID_ICONS: { [string]: boolean } = {}
for _, name in DEFAULT_ICONS do VALID_ICONS[name] = true end

local sections = {
	{ title = "ui.modal.connection", icon = "server", ids = { "name", "group", "host", "port", "user", "defaultPath", "icon", "color", "confirmConnect" } },
	{ title = "ui.modal.authentication", icon = "key", ids = { "password", "identity", "agent" } },
	{ title = "ui.modal.jumpHost", icon = "branch", ids = { "proxyJump", "proxyCommand" } },
	{ title = "ui.modal.forwarding", icon = "swap", ids = { "localForwards", "remoteForwards", "dynamicForwards" } },
	{ title = "ui.modal.loginScripts", icon = "terminal", ids = { "loginSteps", "loginTimeout" } },
	{ title = "ui.modal.advanced", icon = "sliders", ids = { "remoteCommand", "osc7Hook", "env", "keepalive", "x11", "multiplex", "useDefaults", "acceptNew", "extra" } },
}
local inspectSections = {
	{ title = "ui.modal.overview", icon = "server" },
	{ title = "ui.modal.diagnoseKeys", icon = "stethoscope" },
}

type Step = { id: string, expect: string, send: string, secret: boolean, key: number }
local model: any
local fields: { [string]: any } = {}
local values: { [string]: string } = {}
local steps: { Step } = {}
local usedIds: { [string]: boolean } = {}
local serial = 0
local excluded: { [number]: boolean } = {}
local selected = 0
local section = 1
local clearPassword = false
local lastDirty = false
local pendingConfirm: { kind: string, key: string, ev: string, value: string }? = nil
local keyPillKeys: { string } = {}
local overviewRoots: { string } = {}
local diagRoots: { string } = {}

local function trim(s: string?): string
	return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function countLines(s: string?): number
	local n = 0
	for line in (tostring(s or "") .. "\n"):gmatch("(.-)\n") do
		if trim(line) ~= "" then n += 1 end
	end
	return n
end

local function iconList(): { string }
	if model and type(model.icons) == "table" and #model.icons > 0 then
		return model.icons
	end
	return DEFAULT_ICONS
end

local function safeIcon(name: string?): string
	if type(name) == "string" and VALID_ICONS[name] then return name end
	return "server"
end

local function autoIcon(): string
	if trim(values.proxyJump) ~= "" or trim(values.proxyCommand) ~= "" then
		return "shield"
	end
	local fwds = countLines(values.localForwards) + countLines(values.remoteForwards) + countLines(values.dynamicForwards)
	if fwds > 0 then
		return "link"
	end
	return "server"
end

local function resolvedIcon(): string
	local chosen = trim(values.icon)
	if chosen ~= "" and VALID_ICONS[chosen] then
		return chosen
	end
	return autoIcon()
end

local function liveTarget(): string
	local host = trim(values.host)
	if host == "" then return "" end
	local user = trim(values.user)
	local port = trim(values.port)
	if host:find(":", 1, true) and host:sub(1, 1) ~= "[" then
		host = "[" .. host .. "]"
	end
	local prefix = if user ~= "" then (user .. "@") else ""
	if port ~= "" and port ~= "22" then
		return prefix .. host .. ":" .. port
	end
	return prefix .. host
end

local function node(ui: PaneUI, key: string, parent: string, tag: string, class: string, text: string?)
	ui.el(key, parent, tag)
	ui.classes(key, class)
	if text then ui.text(key, text) end
end

local function button(ui: PaneUI, key: string, parent: string, text: string?, class: string?)
	node(ui, key, parent, "button", class or "se-button", text)
	ui.attr(key, "type", "button")
	ui.bind(key, "click")
end

local function pressed(ui: PaneUI, key: string, on: boolean)
	ui.attr(key, "aria-pressed", if on then "true" else "false")
end

local function disable(ui: PaneUI, key: string, on: boolean)
	if on then ui.attr(key, "disabled", "disabled") else ui.unset(key, "disabled") end
end

local function focusLater(ui: PaneUI, key: string)
	-- `overlay.modal` runs `mount` before `show_top_layer` blurs outside focus;
	-- scheduling focus on the next tick ensures focus is nowhere and succeeds.
	ui.after(0, function(u: PaneUI)
		u.focus(key)
	end)
end

local function sectionForField(fieldId: string?): number?
	if type(fieldId) ~= "string" or fieldId == "" then return nil end
	for i, sec in sections do
		for _, id in sec.ids do
			if id == fieldId then return i end
		end
	end
	return nil
end

local function inputLabel(ui: PaneUI, key: string, label: string)
	ui.text(key .. ":label", label)
	ui.attr(key, "aria-label", label)
end

local function input(ui: PaneUI, key: string, parent: string, kind: string, value: string)
	node(ui, key .. ":label", parent, "div", "se-label")
	local multi = kind == "lines"
	node(ui, key, parent, if multi then "textarea" else "input", if multi then "se-input se-lines" else "se-input")
	if not multi then ui.attr(key, "type", if kind == "secret" then "password" else "text") end
	if kind == "secret" then ui.attr(key, "autocomplete", "new-password") end
	ui.attr(key, "spellcheck", "false")
	if value ~= "" then ui.field(key, value) end
	ui.bind(key, "input")
end

local function setColorAttr(ui: PaneUI, key: string, color: string)
	if color ~= "" then
		ui.attr(key, "data-color", color)
	else
		ui.unset(key, "data-color")
	end
end

local function syncAppearance(ui: PaneUI)
	if not model or (model.mode ~= "new" and model.mode ~= "edit") then return end
	local color = values.color or ""
	local auto = autoIcon()
	local activeIcon = resolvedIcon()

	-- Live header squircle + target pill
	setColorAttr(ui, "header-squircle", color)
	ui.icon("header-icon", activeIcon)
	local target = liveTarget()
	if target ~= "" then
		ui.text("subtitle", target)
		ui.classes("subtitle", "se-subtitle")
	else
		ui.text("subtitle", "")
		ui.classes("subtitle", "se-hidden")
	end

	-- Icon picker selection + auto preview
	if fields.icon then
		ui.icon("icon:auto:ico", auto)
		local chosen = trim(values.icon)
		pressed(ui, "icon:auto", chosen == "")
		for i, name in iconList() do
			pressed(ui, "icon:" .. i, chosen == name)
		end
	end

	-- Color swatches
	if fields.color then
		for i, c in model.colors do
			pressed(ui, "color:" .. i, c == color)
		end
	end

	-- Inline live squircle preview pill
	setColorAttr(ui, "preview-squircle", color)
	ui.icon("preview-icon", activeIcon)
	local label = trim(values.name)
	if label == "" then label = trim(values.host) end
	if label == "" then label = T("ui.modal.previewUntitled") end
	ui.text("preview-name", label)
end

local function setNavBadge(ui: PaneUI, index: number, kind: string, text: string?)
	local key = "nav-badge:" .. index
	if kind == "dot" then
		ui.text(key, "")
		ui.classes(key, "se-nav-dot")
	elseif kind == "count" and text and text ~= "" then
		ui.text(key, text)
		ui.classes(key, "se-nav-count")
	else
		ui.text(key, "")
		ui.classes(key, "se-hidden")
	end
end

local function syncNavBadges(ui: PaneUI)
	if not model or (model.mode ~= "new" and model.mode ~= "edit") then return end
	-- 2: Authentication
	local hasAuth = (model.hasSavedPassword and not clearPassword)
		or (values.password or "") ~= ""
		or trim(values.identity) ~= ""
		or values.agent == "1"
	setNavBadge(ui, 2, if hasAuth then "dot" else "none")
	-- 3: Jump Host
	local hasJump = trim(values.proxyJump) ~= "" or trim(values.proxyCommand) ~= ""
	setNavBadge(ui, 3, if hasJump then "dot" else "none")
	-- 4: Forwarding
	local fwdCount = countLines(values.localForwards) + countLines(values.remoteForwards) + countLines(values.dynamicForwards)
	setNavBadge(ui, 4, if fwdCount > 0 then "count" else "none", tostring(fwdCount))
	-- 5: Login Scripts
	setNavBadge(ui, 5, if #steps > 0 then "count" else "none", tostring(#steps))
	-- 6: Advanced
	local hasAdv = trim(values.remoteCommand) ~= ""
		or countLines(values.env) > 0
		or countLines(values.extra) > 0
		or trim(values.keepalive) ~= ""
		or values.x11 == "1"
		or values.useDefaults == "1"
		or values.acceptNew == "1"
		or values.osc7Hook == "1"
	setNavBadge(ui, 6, if hasAdv then "dot" else "none")
end

local function syncPasswordMeta(ui: PaneUI)
	if not fields.password then return end
	local text
	if clearPassword then
		text = T("ui.modal.willClear")
	elseif (values.password or "") ~= "" then
		text = T("ui.modal.willUpdate")
	elseif model.hasSavedPassword then
		text = if model.isRemote
			then T("ui.modal.savedRemote")
			else T("ui.modal.savedKeychain")
	else
		text = T("ui.modal.noPassword")
	end
	ui.text("pw-status", text)
	if model.hasSavedPassword then
		pressed(ui, "clear-password", clearPassword)
		ui.text("clear-password", if clearPassword then T("ui.modal.keepPassword") else T("ui.modal.clearPassword"))
	end
end

local function sameKeyPath(a: string?, b: string?): boolean
	if type(a) ~= "string" or type(b) ~= "string" or a == "" or b == "" then return false end
	if model and model.isWindows then
		return a:gsub("/", "\\"):lower() == b:gsub("/", "\\"):lower()
	end
	return a == b
end

local function renderIdentityKeyPills(ui: PaneUI)
	if not fields.identity then return end
	for _, k in keyPillKeys do ui.remove(k) end
	keyPillKeys = {}
	local keys = if type(model.keys) == "table" then model.keys else {}
	local has_ed25519 = false
	for idx, item in keys do
		if type(item) == "table" then
			if item.name == "id_ed25519" then has_ed25519 = true end
			if idx <= 12 then
				local k = "keypick:" .. idx
				button(ui, k, "identity-keys", tostring(item.name or ""), "se-pill")
				pressed(ui, k, sameKeyPath(values.identity, item.key_path))
				table.insert(keyPillKeys, k)
			end
		end
	end
	if not has_ed25519 then
		local gk = "gen-ed25519"
		local busy = model.generatingKey == true
		button(ui, gk, "identity-keys", if busy then T("ui.modal.generatingKey") else T("ui.modal.generateKey"), "se-pill")
		disable(ui, gk, busy)
		table.insert(keyPillKeys, gk)
	end
end

local function stepHasSavedSecret(stepId: string): boolean
	return type(model.savedSecrets) == "table" and model.savedSecrets[stepId] == true
end

local function stepSecretPlaceholder(stepId: string): string
	if stepHasSavedSecret(stepId) then
		return T("ui.modal.blankToKeep")
	end
	return T("ui.modal.stepPassword")
end

local function syncOrder(ui: PaneUI)
	for i, step in steps do
		ui.text("number:" .. step.key, T("ui.modal.step", { n = i }))
		ui.classes("up:" .. step.key, if i == 1 then "se-hidden" else "se-link")
		ui.classes("down:" .. step.key, if i == #steps then "se-hidden" else "se-link")
	end
end

local function stepLabels(ui: PaneUI, step: Step)
	local i = step.key
	ui.text("up:" .. i, T("ui.modal.moveUp"))
	ui.text("down:" .. i, T("ui.modal.moveDown"))
	ui.text("remove:" .. i, T("ui.modal.remove"))
	inputLabel(ui, "expect:" .. i, T("ui.modal.expect"))
	ui.attr("expect:" .. i, "placeholder", if step.secret then T("ui.modal.requiredPrompt") else T("ui.modal.optionalPrompt"))
	inputLabel(ui, "send:" .. i, T("ui.modal.send"))
	ui.text("secret:" .. i .. ":lbl", T("ui.modal.sendPassword"))
	if step.secret then
		ui.attr("send:" .. i, "placeholder", stepSecretPlaceholder(step.id))
	end
end

local function stepRow(ui: PaneUI, step: Step)
	local i = step.key
	local row = "row:" .. i
	local bar = "bar:" .. i
	node(ui, row, "step-list", "div", "se-step")
	ui.drag(row, "step:" .. i, { axis = "y" })
	node(ui, bar, row, "div", "se-row se-step-handle")
	node(ui, "number:" .. i, bar, "span", "se-grow se-label")
	button(ui, "up:" .. i, bar, nil, "se-link")
	button(ui, "down:" .. i, bar, nil, "se-link")
	button(ui, "remove:" .. i, bar, nil, "se-link se-remove")
	input(ui, "expect:" .. i, row, "text", step.expect)
	input(ui, "send:" .. i, row, if step.secret then "secret" else "text", step.send)
	button(ui, "secret:" .. i, row, "", "se-switch-row se-switch-inline")
	node(ui, "secret:" .. i .. ":lbl", "secret:" .. i, "span", "se-switch-title")
	node(ui, "secret:" .. i .. ":knob", "secret:" .. i, "span", "se-switch-track")
	pressed(ui, "secret:" .. i, step.secret)
	stepLabels(ui, step)
end

-- Rows keep their native fields (including undo and masked text) across moves.
local function changeStep(ui: PaneUI, key: number, action: string, value: string)
	for i, step in steps do
		if step.key ~= key then continue end
		if action == "expect" then
			step.expect = value
		elseif action == "send" then
			step.send = value
		elseif action == "secret" then
			local send = "send:" .. key
			local exp = "expect:" .. key
			if step.secret then
				-- Never turn a typed secret into visible text or a stored command.
				step.send = ""
				ui.field(send, "")
				ui.unset(send, "placeholder")
				ui.unset(send, "autocomplete")
				ui.attr(send, "type", "text")
				ui.attr(exp, "placeholder", T("ui.modal.optionalPrompt"))
			else
				step.send = ""
				ui.field(send, "")
				ui.attr(send, "type", "password")
				ui.attr(send, "autocomplete", "new-password")
				ui.attr(send, "placeholder", stepSecretPlaceholder(step.id))
				ui.attr(exp, "placeholder", T("ui.modal.requiredPrompt"))
			end
			step.secret = not step.secret
			pressed(ui, "secret:" .. key, step.secret)
			ui.focus(send)
		elseif action == "remove" then
			table.remove(steps, i)
			ui.remove("row:" .. key)
			syncOrder(ui)
			ui.focus("add")
		elseif action == "up" or action == "down" then
			local dest = if action == "up" then i - 1 else i + 1
			local other = steps[dest]
			if not other then return end
			local first = math.min(i, dest)
			ui.insert("row:" .. steps[first + 1].key, "step-list", "row:" .. steps[first].key)
			steps[i], steps[dest] = other, step
			syncOrder(ui)
			ui.scroll_into_view("row:" .. key, "nearest")
		end
		return
	end
end

local function moveStepToSlot(ui: PaneUI, stepKey: number, rawSlot: number)
	local fromIdx: number? = nil
	for i, s in steps do
		if s.key == stepKey then fromIdx = i; break end
	end
	if not fromIdx then return end
	local slot = math.floor(rawSlot)
	if fromIdx <= slot then slot -= 1 end
	local toIdx = math.clamp(slot + 1, 1, #steps)
	if toIdx == fromIdx then return end
	local moved = table.remove(steps, fromIdx)
	if not moved then return end
	table.insert(steps, toIdx, moved)
	local before = if toIdx < #steps then ("row:" .. steps[toIdx + 1].key) else nil
	ui.insert("row:" .. moved.key, "step-list", before)
	syncOrder(ui)
	ui.scroll_into_view("row:" .. moved.key, "nearest")
end

local function showErrorText(ui: PaneUI, message: string)
	ui.text("error", message)
	ui.classes("error", if message == "" then "se-hidden" else "se-error")
end

local function appendStep(ui: PaneUI, expect: string, send: string, secret: boolean): number?
	if #steps >= 32 then
		showErrorText(ui, T("ui.modal.stepLimit"))
		return nil
	end
	showErrorText(ui, "")
	repeat serial += 1 until not usedIds["s" .. serial]
	local id = "s" .. serial
	usedIds[id] = true
	local step: Step = { key = serial, id = id, expect = expect, send = send, secret = secret }
	table.insert(steps, step)
	stepRow(ui, step)
	syncOrder(ui)
	return serial
end

local function addStep(ui: PaneUI)
	local k = appendStep(ui, "", "", false)
	if k then
		ui.scroll_into_view("row:" .. k, "nearest")
		ui.focus("expect:" .. k)
	end
end

local function addPreset(ui: PaneUI, preset: string)
	local need = if preset == "cd" then 1 else 2
	if #steps + need > 32 then
		showErrorText(ui, T("ui.modal.stepLimit"))
		return
	end
	if preset == "su" or preset == "sudo" then
		appendStep(ui, "", if preset == "su" then "su -" else "sudo -i", false)
		local k2 = appendStep(ui, if preset == "su" then "Password:" else "[sudo] password", "", true)
		if k2 then
			ui.scroll_into_view("row:" .. k2, "nearest")
			ui.focus("send:" .. k2)
		end
	elseif preset == "cd" then
		local k1 = appendStep(ui, "", "cd /opt", false)
		if k1 then
			ui.scroll_into_view("row:" .. k1, "nearest")
			ui.focus("send:" .. k1)
		end
	end
end

local function fieldLabels(ui: PaneUI, field: any)
	local id, kind = field.id, field.kind
	if kind == "bool" then
		ui.text("toggle:" .. id .. ":lbl", field.label)
		if field.hint and field.hint ~= "" then
			ui.text("toggle:" .. id .. ":hint", field.hint)
		end
	elseif kind == "color" then
		ui.text("palette-label", T("ui.modal.badgeColor"))
		ui.text("color-hint", T("ui.modal.colorTabHint"))
		for i, color in model.colors do
			local label = T("ui.modal.color." .. (if color == "" then "default" else color))
			local key = "color:" .. i
			ui.attr(key, "title", label)
			ui.attr(key, "aria-label", label)
		end
	elseif kind == "icon" then
		ui.text("icon-label", field.label)
		ui.text("icon:auto:lbl", T("ui.modal.iconAuto"))
		ui.attr("icon:auto", "title", T("ui.modal.iconAuto"))
		for i, name in iconList() do
			local key = "icon:" .. i
			local label = T("ui.modal.icon." .. name)
			ui.attr(key, "title", label)
			ui.attr(key, "aria-label", label)
		end
	elseif kind == "steps" then
		ui.text("step-title", field.label)
		ui.text("add", T("ui.modal.addStep"))
		ui.text("preset-lbl", T("ui.modal.templates"))
		if field.hint and field.hint ~= "" then ui.text("hint:" .. id, field.hint) end
	else
		inputLabel(ui, "field:" .. id, field.label)
		if id == "port" then
			ui.attr("field:port", "placeholder", "22")
		elseif id == "user" then
			ui.attr("field:user", "placeholder", T("ui.modal.localUserPlaceholder"))
		elseif id == "defaultPath" then
			ui.attr("field:defaultPath", "placeholder", "~")
		elseif kind == "secret" then
			ui.attr("field:" .. id, "placeholder", if model.hasSavedPassword then T("ui.modal.blankToKeep") else T("ui.modal.enterPassword"))
			syncPasswordMeta(ui)
		end
		if field.hint and field.hint ~= "" then
			if id == "name" or id == "group" or id == "host" or id == "port" or id == "user" or id == "defaultPath" then
				ui.attr("field:" .. id, "title", field.hint)
			else
				ui.text("hint:" .. id, field.hint)
			end
		end
	end
end

local function renderSwitchField(ui: PaneUI, parent: string, field: any)
	local id = field.id
	local wrap = "wrap:" .. id
	local value = values[id] or ""
	node(ui, wrap, parent, "div", "se-field se-field-switch")
	button(ui, "toggle:" .. id, wrap, "", "se-switch-row")
	node(ui, "toggle:" .. id .. ":copy", "toggle:" .. id, "div", "se-switch-copy")
	node(ui, "toggle:" .. id .. ":lbl", "toggle:" .. id .. ":copy", "div", "se-switch-title")
	if field.hint and field.hint ~= "" then
		node(ui, "toggle:" .. id .. ":hint", "toggle:" .. id .. ":copy", "div", "se-switch-hint")
	end
	node(ui, "toggle:" .. id .. ":knob", "toggle:" .. id, "span", "se-switch-track")
	pressed(ui, "toggle:" .. id, value == "1")
	fieldLabels(ui, field)
end

local function renderCompactInput(ui: PaneUI, parent: string, field: any)
	local id = field.id
	local wrap = "wrap:" .. id
	node(ui, wrap, parent, "div", "se-field se-field-compact")
	input(ui, "field:" .. id, wrap, field.kind, values[id] or "")
	fieldLabels(ui, field)
end

local function renderField(ui: PaneUI, parent: string, field: any)
	local id, kind = field.id, field.kind
	if kind == "bool" then
		renderSwitchField(ui, parent, field)
		return
	end
	local wrap = "wrap:" .. id
	local value = values[id] or ""
	node(ui, wrap, parent, "div", "se-field")
	if kind == "steps" then
		node(ui, "step-title", wrap, "div", "se-label")
	else
		input(ui, "field:" .. id, wrap, kind, value)
		if kind == "secret" then
			node(ui, "pw-bar", wrap, "div", "se-row se-wrap se-secret-bar")
			node(ui, "pw-status", "pw-bar", "span", "se-hint")
			if model.hasSavedPassword then
				button(ui, "clear-password", "pw-bar", nil, "se-button se-small")
			end
		elseif id == "identity" then
			node(ui, "identity-keys", wrap, "div", "se-pills")
			renderIdentityKeyPills(ui)
		end
	end
	if field.hint and field.hint ~= "" then
		node(ui, "hint:" .. id, wrap, "div", "se-hint")
	end
	if kind == "steps" then
		node(ui, "step-list", wrap, "div", "se-stack")
		ui.bind("step-list", "drop")
		for _, step in steps do stepRow(ui, step) end
		syncOrder(ui)
		node(ui, "step-bar", wrap, "div", "se-pills")
		button(ui, "add", "step-bar", nil, "se-button se-small")
		node(ui, "preset-lbl", "step-bar", "span", "se-hint")
		button(ui, "preset:su", "step-bar", "+ su -", "se-pill")
		button(ui, "preset:sudo", "step-bar", "+ sudo -i", "se-pill")
		button(ui, "preset:cd", "step-bar", "+ cd /path", "se-pill")
	end
	fieldLabels(ui, field)
end

local function renderConnectionPage(ui: PaneUI, page: string)
	-- Compact 2-column core fields (fits on one screen without scrolling)
	node(ui, "conn-grid-1", page, "div", "se-grid-2")
	if fields.name then renderCompactInput(ui, "conn-grid-1", fields.name) end
	if fields.group then renderCompactInput(ui, "conn-grid-1", fields.group) end

	node(ui, "conn-grid-2", page, "div", "se-grid-host")
	if fields.host then renderCompactInput(ui, "conn-grid-2", fields.host) end
	if fields.port then renderCompactInput(ui, "conn-grid-2", fields.port) end

	node(ui, "conn-grid-3", page, "div", "se-grid-2")
	if fields.user then renderCompactInput(ui, "conn-grid-3", fields.user) end
	if fields.defaultPath then renderCompactInput(ui, "conn-grid-3", fields.defaultPath) end

	-- Appearance & Identity
	node(ui, "appear-sec", page, "div", "se-appear")
	node(ui, "appear-head", "appear-sec", "div", "se-appear-head", T("ui.modal.appearance"))

	-- Icon Picker
	if fields.icon then
		node(ui, "wrap:icon", "appear-sec", "div", "se-appear-block")
		node(ui, "icon-label", "wrap:icon", "div", "se-label")
		node(ui, "icon-picker", "wrap:icon", "div", "se-icon-picker")
		button(ui, "icon:auto", "icon-picker", "", "se-icon-auto")
		node(ui, "icon:auto:ico", "icon:auto", "span", "se-icon-glyph")
		node(ui, "icon:auto:lbl", "icon:auto", "span", "se-icon-auto-lbl")
		for i, name in iconList() do
			local key = "icon:" .. i
			button(ui, key, "icon-picker", "", "se-icon-opt")
			node(ui, key .. ":ico", key, "span", "se-icon-glyph")
			ui.icon(key .. ":ico", safeIcon(name))
		end
		fieldLabels(ui, fields.icon)
	end

	-- Badge Color + Live Squircle Preview Pill
	if fields.color then
		node(ui, "wrap:color", "appear-sec", "div", "se-appear-split")
		node(ui, "color-col", "wrap:color", "div", "se-color-col")
		node(ui, "palette-label", "color-col", "div", "se-label")
		node(ui, "palette", "color-col", "div", "se-swatches")
		for i, color in model.colors do
			local key = "color:" .. i
			button(ui, key, "palette", "", if color == "" then "se-swatch is-default" else "se-swatch")
			if color ~= "" then ui.attr(key, "data-color", color) end
		end
		node(ui, "color-hint", "color-col", "div", "se-color-hint")

		node(ui, "preview-pill", "wrap:color", "div", "se-preview-pill")
		node(ui, "preview-squircle", "preview-pill", "span", "se-squircle se-squircle-sm")
		node(ui, "preview-icon", "preview-squircle", "span", "se-squircle-glyph")
		node(ui, "preview-name", "preview-pill", "span", "se-preview-name")
		fieldLabels(ui, fields.color)
	end

	-- Confirm before connecting switch
	if fields.confirmConnect then
		renderSwitchField(ui, "appear-sec", fields.confirmConnect)
	end
end

local function showSection(ui: PaneUI, index: number, reportDraft: boolean?)
	local list = if model.mode == "inspect" then inspectSections else sections
	section = math.clamp(index, 1, #list)
	for i in list do
		pressed(ui, "nav:" .. i, i == section)
		ui.classes("page:" .. i, if i == section then "se-page" else "se-hidden")
	end
	if reportDraft and (model.mode == "new" or model.mode == "edit") then
		ui.send("draft", "section", tostring(section))
	end
end

local function renderNavTabs(ui: PaneUI, list: { any })
	for i, tab in list do
		local key = "nav:" .. i
		button(ui, key, "nav", "", "se-tab")
		node(ui, key .. ":ico", key, "span", "se-tab-ico")
		ui.icon(key .. ":ico", tab.icon)
		node(ui, key .. ":lbl", key, "span", "se-tab-lbl", T(tab.title))
		node(ui, "nav-badge:" .. i, key, "span", "se-hidden")
	end
end

local function profile(ui: PaneUI)
	for _, field in model.fields do fields[field.id] = field end
	node(ui, "body", "root", "div", "se-body")
	node(ui, "nav", "body", "div", "se-nav")
	renderNavTabs(ui, sections)
	for i, tab in sections do
		local page = "page:" .. i
		node(ui, page, "body", "div", "se-hidden")
		if i == 1 then
			renderConnectionPage(ui, page)
		else
			for _, id in tab.ids do
				if fields[id] then renderField(ui, page, fields[id]) end
			end
		end
	end
	showSection(ui, tonumber(model.initialSection) or 1, false)
	syncAppearance(ui)
	syncNavBadges(ui)
	node(ui, "save-hint", "actions", "span", "se-foot-hint")
	button(ui, "submit:save-connect", "actions", nil)
	button(ui, "submit:save", "actions", nil, "se-button se-primary")
	ui.shortcut("root", "cmd+s", "save")
	ui.shortcut("root", "ctrl+s", "save")
	ui.shortcut("root", "cmd+enter", "save-connect")
	ui.shortcut("root", "ctrl+enter", "save-connect")
	if not model.confirmDiscard then
		focusLater(ui, "field:name")
	end
end

local function renderInspectOverview(ui: PaneUI)
	for _, k in overviewRoots do ui.remove(k) end
	overviewRoots = {}
	local function addRoot(key: string, tag: string, class: string, text: string?)
		node(ui, key, "page:1", tag, class, text)
		table.insert(overviewRoots, key)
	end

	local p = model.profile or {}
	local tun = model.tunnel
	local tun_running = type(tun) == "table" and (tun.status == "active" or tun.status == "starting" or tun.status == "reconnecting")

	-- Visual jump route chain pills: [Local] → [bastion] → [target]
	if type(model.jumpChain) == "table" and #model.jumpChain > 2 then
		addRoot("ov-chain", "div", "se-chain-bar")
		for idx, hop in model.jumpChain do
			if idx > 1 then
				node(ui, "ov-chain:arr:" .. idx, "ov-chain", "span", "se-chain-arr", "→")
			end
			local hopCls = if idx == #model.jumpChain then "se-hop is-dest" elseif idx == 1 then "se-hop is-local" else "se-hop"
			node(ui, "ov-chain:hop:" .. idx, "ov-chain", "span", hopCls, tostring(hop))
		end
	end

	addRoot("ov-connect", "div", "se-pills")
	button(ui, "ov:connect", "ov-connect", T("ui.modal.openTerminal"), "se-button se-primary")
	button(ui, "ov:beside", "ov-connect", T("ui.modal.splitRight"), "se-button")
	button(ui, "ov:below", "ov-connect", T("ui.modal.splitDown"), "se-button")
	button(ui, "ov:sftp", "ov-connect", "SFTP", "se-button")
	if model.hasForwards then
		button(ui, "ov:forward", "ov-connect", T("ui.modal.forwardsOnly"), "se-button")
		if model.tunnelSupported then
			button(
				ui,
				"ov:bg-tunnel",
				"ov-connect",
				if tun_running then T("ui.modal.stopTunnel") else T("ui.modal.startTunnel"),
				if tun_running then "se-danger" else "se-button"
			)
		end
	end

	addRoot("ov-facts", "div", "se-facts")
	for idx, item in model.facts or {} do
		local fk = "ov-fact:" .. idx
		node(ui, fk, "ov-facts", "div", "se-fact")
		node(ui, fk .. ":l", fk, "div", "se-fact-label", tostring(item.label or ""))
		node(ui, fk .. ":v", fk, "div", "se-fact-val", tostring(item.value or "—"))
	end

	addRoot("ov-more", "div", "se-pills")
	button(ui, "ov:edit", "ov-more", T("ui.modal.editConnection"), "se-button")
	button(ui, "ov:copy-cmd", "ov-more", T("ui.modal.copyCommand"), "se-button")
	button(ui, "ov:duplicate", "ov-more", T("ui.modal.duplicate"), "se-button")
	button(ui, "ov:delete", "ov-more", T("ui.modal.deleteAction"), "se-danger")

	if type(p.group) == "string" and p.group ~= "" then
		addRoot("ov-note", "div", "se-hint", T("ui.modal.groupNote", { group = p.group }))
	end
end

local function renderInspectDiag(ui: PaneUI)
	for _, k in diagRoots do ui.remove(k) end
	diagRoots = {}
	local function addRoot(key: string, tag: string, class: string, text: string?)
		node(ui, key, "page:2", tag, class, text)
		table.insert(diagRoots, key)
	end

	local tools = model.tools or {}
	local running = tostring(tools.running or "")
	local busy = running ~= ""
	setNavBadge(ui, 2, if busy then "dot" else "none")

	addRoot("dg-actions", "div", "se-pills")
	button(ui, "tool:probe", "dg-actions", if running == "probe" then T("ui.modal.probing") else T("ui.modal.probe"), if busy then "se-button" else "se-button se-primary")
	disable(ui, "tool:probe", busy)
	button(ui, "tool:troubleshoot", "dg-actions", if running == "troubleshoot" then T("ui.modal.streaming") else T("ui.modal.troubleshoot"), "se-button")
	disable(ui, "tool:troubleshoot", busy)
	if model.allowCm then
		button(ui, "tool:cm-check", "dg-actions", if running == "cm-check" then T("ui.modal.checking") else T("ui.modal.checkMaster"), "se-button")
		disable(ui, "tool:cm-check", busy)
		button(ui, "tool:cm-exit", "dg-actions", if running == "cm-exit" then T("ui.modal.closing") else T("ui.modal.closeMaster"), "se-button")
		disable(ui, "tool:cm-exit", busy)
	end
	if busy then
		button(ui, "tool:stop", "dg-actions", T("ui.modal.stop"), "se-danger")
	end

	if type(tools.notice) == "string" and tools.notice ~= "" then
		addRoot("dg-notice", "div", "se-notice", tools.notice)
	end

	-- Pre-flight results
	if type(tools.probe) == "table" then
		local probe = tools.probe
		addRoot("dg-probe-h", "div", "se-sec-head", T("ui.modal.preflight"))
		local tone = if probe.probe_ok then "is-ok" elseif probe.auth_needed then "is-warn" else "is-bad"
		addRoot("dg-probe-b", "div", "se-badge " .. tone, tostring(probe.summary or T("ui.modal.probeFinished")))
		if type(probe.resolved) == "table" then
			local r = probe.resolved
			local id_list = if type(r.identityfile) == "table" and #r.identityfile > 0 then table.concat(r.identityfile, ", ") else T("ui.modal.defaultIdentity")
			local kv_items = {
				{ T("ui.modal.hostname"), if (r.hostname or "") ~= "" then r.hostname else "—" },
				{ T("ui.modal.user"), if (r.user or "") ~= "" then r.user else "—" },
				{ T("ui.modal.port"), if r.port then tostring(r.port) else "—" },
				{ T("ui.modal.identityFile"), id_list },
				{ T("ui.modal.proxyJump"), if (r.proxyjump or "") ~= "" then r.proxyjump else T("ui.modal.none") },
				{ T("ui.modal.controlPath"), if (r.controlpath or "") ~= "" then r.controlpath else T("ui.modal.none") },
			}
			if probe.identity_set then
				local id_status = if probe.identity_exists then T("ui.modal.exists") else T("ui.modal.missing")
				table.insert(kv_items, { T("ui.modal.configuredKey"), tostring(probe.identity_path or "") .. " (" .. id_status .. ")" })
			end
			addRoot("dg-probe-f", "div", "se-facts")
			for i, pair in kv_items do
				local fk = "dg-pf:" .. i
				node(ui, fk, "dg-probe-f", "div", "se-fact")
				node(ui, fk .. ":l", fk, "div", "se-fact-label", pair[1])
				node(ui, fk .. ":v", fk, "div", "se-fact-val", tostring(pair[2]))
			end
		end
		if not probe.probe_ok and type(probe.probe_detail) == "string" and probe.probe_detail ~= "" and probe.probe_detail ~= probe.summary then
			addRoot("dg-probe-err", "pre", "se-code", probe.probe_detail)
		end
	end

	-- Troubleshoot stream & diagnoses
	local lines = if type(tools.lines) == "table" then tools.lines else {}
	local diagnoses = if type(tools.diagnoses) == "table" then tools.diagnoses else {}
	if running == "troubleshoot" or #lines > 0 or #diagnoses > 0 then
		addRoot("dg-ts-h", "div", "se-sec-head", T("ui.modal.troubleshoot"))
		for idx, item in diagnoses do
			local tone = if item.kind == "ok" then "is-ok" elseif item.kind == "auth_methods" then "is-info" else "is-warn"
			addRoot("dg-diag:" .. idx, "div", "se-badge " .. tone, tostring(item.summary or ""))
			if item.kind == "chmod_key" and type(item.key_path) == "string" and item.key_path ~= "" then
				local lbl = T(if model.isWindows then "ui.modal.fixAcl" else "ui.modal.fixMode", { path = item.key_path })
				addRoot("dg-fixw:" .. idx, "div", "se-pills")
				button(ui, "tool-fix-key:" .. idx, "dg-fixw:" .. idx, lbl, "se-button se-primary se-small")
				disable(ui, "tool-fix-key:" .. idx, busy)
			elseif item.kind == "reset_hostkey" then
				local hk = item.target or (model.profile and model.profile.knownHostTarget) or ""
				addRoot("dg-hkw:" .. idx, "div", "se-pills")
				button(ui, "tool:reset-hostkey", "dg-hkw:" .. idx, T("ui.modal.resetKey", { host = tostring(hk) }), "se-danger se-small")
				disable(ui, "tool:reset-hostkey", busy)
			end
		end
		local text = if #lines > 0 then table.concat(lines, "\n") else T("ui.modal.streamingOutput")
		addRoot("dg-ts-log", "pre", "se-code", text)
	end

	-- ControlMaster results
	if model.allowCm and type(tools.control) == "table" then
		local cm = tools.control
		addRoot("dg-cm-h", "div", "se-sec-head", "ControlMaster")
		local tone = if cm.active then "is-ok" elseif cm.ok then "" else "is-warn"
		addRoot("dg-cm-b", "div", "se-badge " .. tone, tostring(cm.summary or T("ui.modal.checked")))
		if type(cm.detail) == "string" and cm.detail ~= "" and cm.detail ~= cm.summary then
			addRoot("dg-cm-d", "div", "se-hint", cm.detail)
		end
	end

	-- Deploy public key
	addRoot("dg-dep-h", "div", "se-sec-head", T("ui.modal.deployKey"))
	addRoot("dg-dep-keys", "div", "se-pills")
	local keys = if type(model.keys) == "table" then model.keys else {}
	local has_ed25519 = false
	for idx, item in keys do
		if type(item) == "table" then
			if item.name == "id_ed25519" then has_ed25519 = true end
			if idx <= 12 then
				local k = "deploy-key:" .. idx
				button(ui, k, "dg-dep-keys", T("ui.modal.deploy", { file = tostring(item.name) .. ".pub" }), "se-pill")
				disable(ui, k, busy)
			end
		end
	end
	if not has_ed25519 then
		button(ui, "tool:gen-ed25519", "dg-dep-keys", if running == "gen-key" then T("ui.modal.generating") else T("ui.modal.generateKey"), "se-pill")
		disable(ui, "tool:gen-ed25519", busy)
	end
	button(ui, "tool:refresh-keys", "dg-dep-keys", T("ui.modal.refreshKeys"), "se-pill")
	disable(ui, "tool:refresh-keys", busy)

	if type(tools.deploy) == "table" then
		local dep = tools.deploy
		if dep.ok then
			addRoot("dg-dep-res", "div", "se-badge is-ok", tostring(dep.message or T("ui.modal.deployed")))
		else
			addRoot("dg-dep-res", "div", "se-badge is-warn", tostring(dep.error or T("ui.modal.deployFailed")))
			if type(dep.copy_cmd) == "string" and dep.copy_cmd ~= "" then
				addRoot("dg-dep-cmd", "pre", "se-code", dep.copy_cmd)
				addRoot("dg-dep-cw", "div", "se-pills")
				button(ui, "tool:copy-deploy", "dg-dep-cw", T("ui.modal.copyDeploy"), "se-button se-small")
			end
			if type(dep.detail) == "string" and dep.detail ~= "" then
				addRoot("dg-dep-det", "div", "se-hint", dep.detail)
			end
		end
	end
end

local function inspectView(ui: PaneUI)
	node(ui, "body", "root", "div", "se-body")
	node(ui, "nav", "body", "div", "se-nav")
	renderNavTabs(ui, inspectSections)
	for i in inspectSections do
		node(ui, "page:" .. i, "body", "div", "se-hidden")
	end
	renderInspectOverview(ui)
	renderInspectDiag(ui)
	showSection(ui, model.initialTab or 1)
	node(ui, "esc-hint", "actions", "span", "se-foot-hint")
	focusLater(ui, if (model.initialTab or 1) == 2 then "tool:probe" else "ov:connect")
end

local function syncImport(ui: PaneUI)
	ui.text("count", T("ui.modal.selection", { selected = selected, total = #model.imports }))
	disable(ui, "submit:import", selected == 0)
end

local function selectImport(ui: PaneUI, i: number, on: boolean)
	if (not excluded[i]) == on then return end
	excluded[i] = not on
	selected += if on then 1 else -1
	pressed(ui, "select:" .. i, on)
end

local function importPreview(ui: PaneUI)
	selected = #model.imports
	node(ui, "tools", "root", "div", "se-row se-tools")
	node(ui, "count", "tools", "span", "se-grow se-hint")
	button(ui, "all", "tools", nil, "se-link")
	button(ui, "none", "tools", nil, "se-link")
	node(ui, "preview", "root", "div", "se-preview")
	if selected == 0 then node(ui, "empty", "preview", "div", "se-hint") end
	for i, entry in model.imports do
		local key = "select:" .. i
		button(ui, key, "preview", "", "se-toggle se-import")
		pressed(ui, key, true)
		node(ui, "host:" .. i, key, "span", "se-grow se-name", entry.name)
		node(ui, "target:" .. i, key, "span", "se-target", entry.target)
		if entry.existing then node(ui, "existing:" .. i, key, "span", "se-badge") end
	end
	button(ui, "submit:import", "actions", nil, "se-button se-primary")
	focusLater(ui, "all")
end

local function quick(ui: PaneUI)
	node(ui, "quick", "root", "div", "se-page")
	input(ui, "field:target", "quick", "text", values.target or "")
	node(ui, "help", "quick", "div", "se-hint")
	ui.shortcut("field:target", "enter", "connect")
	ui.shortcut("root", "cmd+enter", "save-connect")
	ui.shortcut("root", "ctrl+enter", "save-connect")
	button(ui, "submit:save-connect", "actions", nil)
	button(ui, "submit:connect", "actions", nil, "se-button se-primary")
	if not model.confirmDiscard then
		focusLater(ui, "field:target")
	end
end

local function modalLabels(ui: PaneUI)
	local title = if model.mode == "inspect" and type(model.profile) == "table" and model.profile.name
		then tostring(model.profile.name)
		else T("ui.modal." .. model.mode)
	ui.attr("root", "aria-label", title)
	ui.text("title", title)
	ui.attr("close", "aria-label", T("ui.modal.close"))
	ui.text("submit:cancel", if model.mode == "inspect" then T("ui.modal.close") else T("ui.modal.cancel"))
	if model.mode == "quick" then
		inputLabel(ui, "field:target", T("ui.modal.destination"))
		ui.attr("field:target", "placeholder", T("ui.modal.targetPlaceholder"))
		ui.text("help", T("ui.modal.quickHelp"))
		ui.text("submit:save-connect", T("ui.modal.saveConnect"))
		ui.text("submit:connect", T("ui.modal.connect"))
	elseif model.mode == "import" then
		ui.text("all", T("ui.modal.selectAll"))
		ui.text("none", T("ui.modal.clearSelection"))
		if #model.imports == 0 then ui.text("empty", T("ui.modal.emptyImport")) end
		for i, entry in model.imports do
			if entry.existing then ui.text("existing:" .. i, T("ui.modal.existing")) end
		end
		ui.text("submit:import", T("ui.modal.importSelected"))
		syncImport(ui)
	elseif model.mode == "inspect" then
		ui.text("esc-hint", T("ui.modal.escHint"))
	else
		ui.text("appear-head", T("ui.modal.appearance"))
		ui.text("save-hint", T("ui.modal.saveHint"))
		ui.text("submit:save-connect", T("ui.modal.saveConnect"))
		ui.text("submit:save", T("ui.modal.save"))
		syncAppearance(ui)
	end
end

local function stepsChanged(): boolean
	if #steps ~= #model.steps then return true end
	for i, step in steps do
		local old = model.steps[i]
		if step.id ~= old.id or step.secret ~= old.secret or step.expect ~= old.expect or step.send ~= old.send then
			return true
		end
	end
	return false
end

local function isDirty(): boolean
	if not model then return false end
	if model.mode == "quick" then
		return (values.target or "") ~= (model.values.target or "")
	end
	if model.mode ~= "new" and model.mode ~= "edit" then return false end
	if clearPassword then return true end
	for id, value in values do
		if value ~= (model.values[id] or "") then return true end
	end
	if stepsChanged() then return true end
	return false
end

local function syncDraftField(ui: PaneUI, id: string, value: string)
	if not model or (model.mode ~= "new" and model.mode ~= "edit" and model.mode ~= "quick") then return end
	if id == "password" then
		-- Never mirror password plaintext; only track whether a password draft existed.
		ui.send("draft", "secret", if value ~= "" then "1" else "0")
	else
		ui.send("draft", "field:" .. id, value)
	end
end

local function syncDraftSteps(ui: PaneUI)
	if not model or (model.mode ~= "new" and model.mode ~= "edit") then return end
	ui.send("draft", "steps-reset", "")
	local anySecret = false
	for _, step in steps do
		if step.secret and step.send ~= "" then anySecret = true end
		ui.send("draft", "step:" .. step.id, if step.secret then "1" else "0")
		ui.send("draft", "step-expect:" .. step.id, step.expect)
		if not step.secret then
			ui.send("draft", "step-send:" .. step.id, step.send)
		end
	end
	ui.send("draft", "step-secret", if anySecret then "1" else "0")
end

local function syncDirty(ui: PaneUI)
	local d = isDirty()
	if d ~= lastDirty then
		lastDirty = d
		ui.send("dirty", "state", if d then "1" else "0")
	end
end

local function submit(ui: PaneUI, action: string)
	if action == "cancel" then
		if model and model.mode == "inspect" and model.tools and tostring(model.tools.running or "") ~= "" then
			ui.send("tools", "stop", "")
			return
		end
		if isDirty() then
			pendingConfirm = { kind = "discard", key = "submit", ev = "cancel-confirmed", value = "" }
			ui.confirm("root", {
				title = T("ui.modal.discardTitle"),
				message = T("ui.modal.discardMessage"),
				confirm = T("ui.modal.discard"),
				cancel = T("ui.modal.keepEditing"),
				destructive = true,
				default = "cancel",
			})
			return
		end
		ui.send("submit", "cancel", "")
		return
	end
	if action == "import" then
		if selected == 0 then return end
		for i, skip in excluded do
			if skip then ui.send(tostring(i), "select", "0") end
		end
	else
		for id, value in values do
			if value ~= (model.values[id] or "") then ui.send(id, "field", value) end
		end
		if clearPassword then
			ui.send("password", "clear-secret", "1")
		end
		if model.mode ~= "quick" and stepsChanged() then
			ui.send("steps", "reset", "")
			for _, step in steps do
				ui.send(step.id, "step", if step.secret then "1" else "0")
				ui.send(step.id, "expect", step.expect)
				ui.send(step.id, "send", step.send)
			end
		end
	end
	ui.send("submit", action, "")
end

local function triggerInspectAction(ui: PaneUI, act: string)
	local p = model.profile or {}
	if act == "connect" or act == "beside" or act == "below" or act == "forward" then
		local mode = if act == "forward" then "forward" else "shell"
		local how = if act == "beside" or act == "below" then act else "tab"
		if p.confirmConnect == true then
			pendingConfirm = { kind = "connect", key = "inspect", ev = "connect", value = mode .. "\t" .. how }
			ui.confirm("root", {
				title = T("ui.modal.connectTitle", { name = tostring(p.name or p.target or "") }),
				message = T(if mode == "forward" then "ui.modal.confirmForward" else "ui.modal.confirmTerminal", { target = tostring(p.target or "") }),
				confirm = T("ui.modal.connect"),
				cancel = T("ui.modal.cancel"),
				default = "confirm",
			})
			return
		end
		ui.send("inspect", "connect", mode .. "\t" .. how)
	elseif act == "bg-tunnel" then
		local tun = model.tunnel
		local tun_running = type(tun) == "table" and (tun.status == "active" or tun.status == "starting" or tun.status == "reconnecting")
		if not tun_running and p.confirmConnect == true then
			pendingConfirm = { kind = "bg-tunnel", key = "inspect", ev = "bg-tunnel", value = "" }
			ui.confirm("root", {
				title = T("ui.modal.tunnelTitle", { name = tostring(p.name or p.target or "") }),
				message = T("ui.modal.confirmTunnel", { target = tostring(p.target or "") }),
				confirm = T("ui.modal.start"),
				cancel = T("ui.modal.cancel"),
				default = "confirm",
			})
			return
		end
		ui.send("inspect", "bg-tunnel", "")
	elseif act == "delete" then
		pendingConfirm = { kind = "delete", key = "inspect", ev = "delete", value = "" }
		ui.confirm("root", {
			title = T("ui.modal.deleteTitle", { name = tostring(p.name or p.target or "") }),
			message = T("ui.modal.confirmDelete"),
			confirm = T("ui.modal.delete"),
			cancel = T("ui.modal.cancel"),
			destructive = true,
			default = "cancel",
		})
	elseif act == "sftp" or act == "edit" or act == "copy-cmd" or act == "duplicate" then
		ui.send("inspect", act, "")
	end
end

local function applyUpdate(ui: PaneUI, nextModel: any)
	if type(nextModel) ~= "table" then return end
	local localeChanged = nextModel.locale ~= model.locale
	model = nextModel
	if localeChanged then
		-- Update labels only: preserve native input contents, undo, and draft order.
		modalLabels(ui)
		if model.mode == "inspect" or model.mode == "new" or model.mode == "edit" then
			local tabs = if model.mode == "inspect" then inspectSections else sections
			for i, tab in tabs do ui.text("nav:" .. i .. ":lbl", T(tab.title)) end
		end
		if model.mode == "new" or model.mode == "edit" then
			for _, field in model.fields do
				fields[field.id] = field
				fieldLabels(ui, field)
			end
			for _, step in steps do stepLabels(ui, step) end
			syncOrder(ui)
		end
	end
	showErrorText(ui, tostring(nextModel.error or ""))
	-- A remote save is in flight: keep the submit buttons disabled until it answers.
	local saving = nextModel.saving == true
	if model.mode == "new" or model.mode == "edit" then
		disable(ui, "submit:save", saving)
		disable(ui, "submit:save-connect", saving)
	elseif model.mode == "quick" then
		disable(ui, "submit:connect", saving)
		disable(ui, "submit:save-connect", saving)
	end
	if model.mode == "inspect" then
		renderInspectOverview(ui)
		renderInspectDiag(ui)
		return
	end
	if model.mode == "new" or model.mode == "edit" then
		if localeChanged then
			-- A locale refresh must not replay a prior autofill, focus, or confirmation.
			renderIdentityKeyPills(ui)
			return
		end
		if type(nextModel.autoFillIdentity) == "string" and nextModel.autoFillIdentity ~= "" and (values.identity or "") == "" then
			values.identity = nextModel.autoFillIdentity
			ui.field("field:identity", values.identity)
			syncDraftField(ui, "identity", values.identity)
			syncNavBadges(ui)
			syncDirty(ui)
		end
		renderIdentityKeyPills(ui)
		if type(nextModel.errorField) == "string" and nextModel.errorField ~= "" then
			local sec_idx = sectionForField(nextModel.errorField)
			if sec_idx and sec_idx ~= section then
				showSection(ui, sec_idx)
			end
			local target_key = if nextModel.errorField == "loginSteps" then "add" else ("field:" .. nextModel.errorField)
			if fields[nextModel.errorField] then
				ui.focus(target_key)
			end
		end
		if nextModel.confirmReplace == true then
			if isDirty() then
				pendingConfirm = { kind = "replace", key = "submit", ev = "replace-confirmed", value = "" }
				ui.confirm("root", {
					title = T("ui.modal.discardTitle"),
					message = T("ui.modal.discardMessage"),
					confirm = T("ui.modal.discard"),
					cancel = T("ui.modal.keepEditing"),
					destructive = true,
					default = "cancel",
				})
			else
				ui.send("submit", "replace-confirmed", "")
			end
		end
	end
end

return {
	mount = function(ui: PaneUI, initial: any)
		table.clear(fields)
		table.clear(values)
		table.clear(steps)
		table.clear(usedIds)
		table.clear(excluded)
		table.clear(keyPillKeys)
		table.clear(overviewRoots)
		table.clear(diagRoots)
		serial = 0
		selected = 0
		section = 1
		clearPassword = false
		lastDirty = false
		pendingConfirm = nil
		model = initial
		values = table.clone(model.values or {})
		if type(initial.draftValues) == "table" then
			for id, value in initial.draftValues do
				if id ~= "password" and type(value) == "string" then
					values[id] = value
				end
			end
		end
		clearPassword = initial.draftClearPassword == true
		local initialSteps = if type(initial.draftSteps) == "table" then initial.draftSteps else (model.steps or {})
		for _, step in initialSteps do
			usedIds[step.id] = true
			serial += 1
			local row = table.clone(step)
			row.key = serial
			table.insert(steps, row)
		end
		node(ui, "backdrop", "", "div", "se-backdrop")
		ui.bind("backdrop", "click")
		node(ui, "root", "backdrop", "div", if model.mode == "quick" then "se-root se-quick" else "se-root")
		ui.attr("root", "role", "dialog")
		ui.attr("root", "tabindex", "-1")
		ui.shortcut("root", "escape", "cancel")

		-- Header with 32x32 Squircle icon tile + title + target pill
		node(ui, "header", "root", "div", "se-row se-header")
		node(ui, "header-squircle", "header", "span", "se-squircle")
		node(ui, "header-icon", "header-squircle", "span", "se-squircle-glyph")
		if model.mode == "inspect" and type(model.profile) == "table" then
			setColorAttr(ui, "header-squircle", tostring(model.profile.color or ""))
			ui.icon("header-icon", safeIcon(model.profile.icon))
		elseif model.mode == "quick" then
			ui.icon("header-icon", "bolt")
		elseif model.mode == "import" then
			ui.icon("header-icon", "download")
		else
			ui.icon("header-icon", "server")
		end
		node(ui, "title", "header", "span", "se-title")
		if model.mode == "inspect" and type(model.profile) == "table" and tostring(model.profile.target or "") ~= "" then
			node(ui, "subtitle", "header", "span", "se-subtitle", tostring(model.profile.target))
		elseif model.mode == "new" or model.mode == "edit" then
			node(ui, "subtitle", "header", "span", "se-hidden")
		end
		node(ui, "header-space", "header", "span", "se-grow")
		if type(model.hostName) == "string" and model.hostName ~= "" then
			node(ui, "host-pill", "header", "span", "se-host-pill", model.hostName)
		end
		button(ui, "close", "header", "", "se-close")
		ui.icon("close", "x")

		node(ui, "error", "root", "div", "se-hidden")
		ui.attr("error", "role", "alert")
		node(ui, "actions", "root", "div", "se-row se-actions")
		button(ui, "submit:cancel", "actions", nil, "se-button se-cancel")
		if model.mode == "new" or model.mode == "edit" or model.mode == "inspect" then
			-- Hint sits beside Cancel on left, spacer pushes Save buttons right
		end
		node(ui, "space", "actions", "span", "se-grow")
		if model.mode == "quick" then quick(ui)
		elseif model.mode == "import" then importPreview(ui)
		elseif model.mode == "inspect" then inspectView(ui)
		else profile(ui) end
		if model.mode == "new" or model.mode == "edit" then
			ui.insert("save-hint", "actions", "space")
		elseif model.mode == "inspect" then
			ui.insert("esc-hint", "actions", "space")
		end
		modalLabels(ui)
		ui.insert("error", "root")
		ui.insert("actions", "root")
		showErrorText(ui, tostring(initial.error or ""))
		lastDirty = isDirty()
		if initial.confirmDiscard == true then
			local restoredHadSecret = initial.restoredHadSecret == true
			local focusTarget = if model.mode == "quick" then "field:target" else "root"
			ui.after(0, function(u: PaneUI)
				u.focus(focusTarget)
				pendingConfirm = { kind = "discard", key = "submit", ev = "cancel-confirmed", value = "" }
				u.confirm("root", {
					title = T("ui.modal.discardTitle"),
					message = if restoredHadSecret then T("ui.restored") else T("ui.modal.discardMessage"),
					confirm = T("ui.modal.discard"),
					cancel = T("ui.modal.keepEditing"),
					destructive = true,
					default = "cancel",
				})
			end)
		end
	end,

	update = applyUpdate,

	event = function(ui: PaneUI, ev: PaneEvent)
		if ev.ev == "confirm" and ev.key == "root" then
			local pending = pendingConfirm
			pendingConfirm = nil
			if pending then
				if ev.value == "confirm" then
					ui.send(pending.key, pending.ev, pending.value)
				elseif pending.kind == "replace" then
					ui.send("dirty", "replace-cancelled", "")
				elseif pending.kind == "discard" then
					lastDirty = isDirty()
					ui.send("dirty", "state", if lastDirty then "1" else "0")
				end
			end
			return
		end
		if ev.ev == "shortcut" then
			submit(ui, ev.value)
			return
		end
		if ev.ev == "drop" and ev.key == "step-list" then
			local keyStr, idxStr = tostring(ev.value or ""):match("^step:(%d+)\t(%d+)")
			local stepKey, slot = tonumber(keyStr), tonumber(idxStr)
			if stepKey and slot then
				moveStepToSlot(ui, stepKey, slot)
				syncDraftSteps(ui)
				syncNavBadges(ui)
				syncDirty(ui)
			end
			return
		end
		local key = ev.key
		local action, id = key:match("^([^:]+):(.+)$")
		local i = tonumber(id)
		if ev.ev == "input" then
			if action == "field" then
				values[id] = ev.value
				if id == "password" then
					if ev.value ~= "" and clearPassword then
						clearPassword = false
						ui.send("draft", "clear-password", "0")
					end
					syncPasswordMeta(ui)
				elseif id == "identity" then
					renderIdentityKeyPills(ui)
				end
				syncDraftField(ui, id, ev.value)
				syncAppearance(ui)
				syncNavBadges(ui)
				syncDirty(ui)
			elseif i then
				changeStep(ui, i, action, ev.value)
				syncDraftSteps(ui)
				syncNavBadges(ui)
				syncDirty(ui)
			end
		elseif ev.ev == "click" then
			if key == "backdrop" then
				if ev.target == "backdrop" then ui.focus("root") end
				return
			elseif key == "close" then submit(ui, "cancel")
			elseif action == "submit" then submit(ui, id)
			elseif action == "nav" and i and section ~= i then showSection(ui, i, true)
			elseif action == "toggle" then
				values[id] = if values[id] == "1" then "0" else "1"
				pressed(ui, key, values[id] == "1")
				syncDraftField(ui, id, values[id])
				syncNavBadges(ui)
				syncDirty(ui)
			elseif key == "clear-password" then
				clearPassword = not clearPassword
				if clearPassword then
					values.password = ""
					ui.field("field:password", "")
					ui.send("draft", "secret", "0")
				end
				ui.send("draft", "clear-password", if clearPassword then "1" else "0")
				syncPasswordMeta(ui)
				syncNavBadges(ui)
				syncDirty(ui)
			elseif action == "keypick" and i then
				local item = model.keys and model.keys[i]
				if type(item) == "table" and type(item.key_path) == "string" then
					values.identity = item.key_path
					ui.field("field:identity", item.key_path)
					renderIdentityKeyPills(ui)
					syncDraftField(ui, "identity", item.key_path)
					syncNavBadges(ui)
					syncDirty(ui)
				end
			elseif key == "gen-ed25519" then
				ui.send("tools", "gen-ed25519", "")
			elseif key == "icon:auto" then
				values.icon = ""
				syncAppearance(ui)
				syncDraftField(ui, "icon", "")
				syncDirty(ui)
			elseif action == "icon" and i then
				local chosen = iconList()[i]
				if type(chosen) == "string" and VALID_ICONS[chosen] then
					values.icon = chosen
					syncAppearance(ui)
					syncDraftField(ui, "icon", chosen)
					syncDirty(ui)
				end
			elseif action == "color" and i then
				values.color = model.colors[i]
				syncAppearance(ui)
				syncDraftField(ui, "color", values.color)
				syncDirty(ui)
			elseif key == "add" then
				addStep(ui)
				syncDraftSteps(ui)
				syncNavBadges(ui)
				syncDirty(ui)
			elseif action == "preset" and id then
				addPreset(ui, id)
				syncDraftSteps(ui)
				syncNavBadges(ui)
				syncDirty(ui)
			elseif (action == "remove" or action == "secret" or action == "up" or action == "down") and i then
				changeStep(ui, i, action, "")
				syncDraftSteps(ui)
				syncNavBadges(ui)
				syncDirty(ui)
			elseif action == "select" and i then
				selectImport(ui, i, excluded[i] == true)
				syncImport(ui)
			elseif key == "all" or key == "none" then
				for index in model.imports do selectImport(ui, index, key == "all") end
				syncImport(ui)
			elseif action == "ov" and id then
				triggerInspectAction(ui, id)
			elseif action == "tool" and id then
				ui.send("tools", id, "")
			elseif action == "tool-fix-key" and i then
				ui.send("tools", "fix-key", tostring(i))
			elseif action == "deploy-key" and i then
				ui.send("tools", "deploy-key", tostring(i))
			end
		end
	end,

	unmount = function(_ui: PaneUI)
		model = nil
		table.clear(fields)
		table.clear(values)
		table.clear(steps)
		table.clear(usedIds)
		table.clear(excluded)
		table.clear(keyPillKeys)
		table.clear(overviewRoots)
		table.clear(diagRoots)
		serial = 0
		selected = 0
		section = 1
		clearPassword = false
		lastDirty = false
		pendingConfirm = nil
	end,
}
