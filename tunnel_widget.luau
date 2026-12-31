-- Host-only: the focused host owns the processes and handles every action.
local tunnels = require("./tunnels")
local T = require("./i18n").t

local M = {}
local STATES = {
	active = { key = "ui.extra.active", tone = "ok" },
	starting = { key = "ui.extra.starting", tone = "muted" },
	reconnecting = { key = "ui.extra.reconnecting", tone = "warn" },
	error = { key = "ui.extra.failure", tone = "error" },
}
local KINDS = { Local = "ui.extra.local", Remote = "ui.extra.remote", Dynamic = "ui.extra.dynamic" }
local STOP, FAILED, COPY
-- At most four groups of seven rows, plus navigation (Tern keeps 32).
local GROUPS = 4
local RULES = 4

local function add_group(card, entry, first)
	local state = STATES[entry.status]
	local key = tostring(entry.serial)
	local name = entry.name:gsub("%c", " ")
	local cut = if #name > 200 then utf8.offset(name, 198) else nil
	if cut then name = name:sub(1, cut - 1) .. "..." end
	table.insert(card, { heading = true, text = name, label = if first > 1 then T("ui.extra.continued") else nil })
	table.insert(card, {
		id = key .. ":state:" .. tostring(first),
		text = T(state.key),
		tone = state.tone,
		label = T("ui.extra.retries", { n = entry.retry_count }),
		actions = if entry.status == "error" then FAILED else STOP,
	})
	local diagnostic = if entry.status == "reconnecting" then entry.last_disconnect else entry.error
	if diagnostic and diagnostic ~= "" then
		table.insert(card, { label = T("ui.extra.lastError"), text = diagnostic, tone = state.tone })
	end
	for i = first, math.min(first + RULES - 1, #entry.forwards) do
		local rule = entry.forwards[i]
		local text = (rule.address or T("ui.extra.listener")) .. " → " .. (rule.target or T("ui.extra.target"))
		if #text > 200 then text = text:sub(1, utf8.offset(text, 198) - 1) .. "..." end
		table.insert(card, {
			id = key .. ":" .. tostring(i), label = T(KINDS[rule.kind]), text = text,
			actions = if rule.address then COPY else nil,
		})
	end
end

function M.register(refresh, retry_tunnel)
	if not tern.chrome or not tern.chrome.widget then return end
	local cached_revision, view = -1, nil
	local page, pages = 1, 1
	local visible = {}
	local pending = nil

	local function render()
		local revision = tunnels.revision()
		if cached_revision == revision then return view end
		local entries = tunnels.widget_entries()
		table.clear(visible)
		if #entries == 0 then
			page, pages, cached_revision, view = 1, 1, revision, nil
			return nil
		end
		local active, failed, groups = 0, 0, 0
		for _, entry in entries do
			if entry.status == "active" then active += 1 end
			if entry.status == "error" then failed += 1 end
			groups += math.max(1, math.ceil(#entry.forwards / RULES))
		end
		pages = math.ceil(groups / GROUPS)
		page = math.min(page, pages)
		local card = {}
		local skip = (page - 1) * GROUPS
		local remaining = GROUPS
		for _, entry in entries do
			local n = math.max(1, math.ceil(#entry.forwards / RULES))
			if skip >= n then
				skip -= n
				continue
			end
			visible[tostring(entry.serial)] = entry.id
			for group = skip, n - 1 do
				add_group(card, entry, group * RULES + 1)
				remaining -= 1
				if remaining == 0 then break end
			end
			if remaining == 0 then break end
			skip = 0
		end
		if pages > 1 then
			table.insert(card, {
				id = "pages", text = tostring(page) .. " / " .. tostring(pages),
				actions = { { id = "prev", label = T("ui.extra.previous") }, { id = "next", label = T("ui.extra.nextPage") } },
			})
		end
		view = {
			text = T("ui.extra.tunnelCount", { count = tostring(active) .. (if active == #entries then "" else "/" .. tostring(#entries)) }),
			tone = if failed > 0 then "error" elseif active < #entries then "warn" else "ok",
			title = T("ui.extra.tunnels"), card = card,
		}
		cached_revision = revision
		return view
	end

	local function register_widget()
		cached_revision = -1
		STOP = { { id = "stop", label = T("tools.stop") } }
		FAILED = { { id = "retry", label = T("ui.extra.retry") }, { id = "stop", label = T("ui.extra.dismiss") } }
		COPY = { { id = "copy", label = T("ui.extra.copy") } }
		local ok = pcall(tern.chrome.widget, "tunnels", {
			name = T("ui.extra.tunnels"), description = T("ui.extra.tunnelDescription"),
			icon = "ssh-tunnel", render = render,
		})
		if not ok then
			pcall(tern.chrome.widget, "tunnels", {
				name = T("ui.extra.tunnels"), description = T("ui.extra.tunnelDescription"),
				icon = "terminal", render = render,
			})
		end
	end
	register_widget()
	tern.on("locale", register_widget)
	pcall(tern.on, "widget_action", function(ev: WidgetActionEvent, cx: EffectCx)
		if type(ev) ~= "table" or ev.widget ~= "tunnels" or type(ev.row) ~= "string" then return false end
		if ev.row == "pages" and (ev.act == "prev" or ev.act == "next") then
			page = (page - 1 + (if ev.act == "next" then 1 else -1)) % pages + 1
			cached_revision = -1
			tern.chrome.refresh()
			return true
		end
		local key, index = ev.row:match("^(%d+):(%d+)$")
		key = key or ev.row:match("^(%d+):state:%d+$")
		local id = visible[key]
		local entry = id and tunnels.get(id)
		if not entry or tostring(entry.serial) ~= key then return false end
		if index then
			local rule = entry.forwards[tonumber(index)]
			if ev.act ~= "copy" or not rule or not rule.address then return false end
			cx:copy(rule.address)
			cx:toast("success", T("ui.extra.copied"))
		elseif ev.act == "stop" then
			tunnels.stop(id)
			refresh()
		elseif ev.act == "retry" and entry.status == "error" then
			retry_tunnel(entry, function(profile)
				-- A host view is shared by all clients. Never arm a global
				-- Confirm button; only the prompting client can repeat Retry.
				if not ev.client and (not ev.window or ev.window == "") then
					cx:toast("info", T("ui.extra.confirmManager"))
					return false
				end
				local now = tern.now()
				if pending and pending.serial == entry.serial and pending.client == ev.client
					and pending.window == ev.window and pending.target == profile.host
					and pending.port == profile.port and pending.user == profile.user and now < pending.until_ms then
					pending = nil
					return true
				end
				pending = { serial = entry.serial, client = ev.client, window = ev.window,
					target = profile.host, port = profile.port, user = profile.user, until_ms = now + 15000 }
				cx:toast("info", T("ui.extra.connectQuestion", { host = profile.host, port = profile.port }),
					T("ui.extra.clickRetry"))
				return false
			end, function(ok)
				if not ok then cx:toast("error", T("ui.extra.retryFailed"), T("ui.extra.checkProfile")) end
			end)
		else
			return false
		end
		return true
	end)
end

return M
