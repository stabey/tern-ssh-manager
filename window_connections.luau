-- Window pane ids, not the remote daemon's ids, are layout targets. Keep a
-- small live index outside the formatter; no commands or credentials in rows.
local T = require("./i18n").t
local M = {}
local tracked = {}
local rows = {}
local serial = 0
local generation = 0
local page = 1
local page_size = 30 -- reserve a mode selector and a pager
local commands = false
local status_panes, clip

local function live(cx, host, pane)
	local entry = status_panes[tostring(pane)]
	if not entry or entry.mode ~= "shell" then return nil end
	if entry.remote then
		if entry.remote.hostId ~= host.id then return nil end
	elseif host.kind ~= "local" then
		return nil
	end
	local info = cx.session:pane(pane)
	if not info or info.exited ~= nil or info.error or (info.kind ~= "terminal" and info.kind ~= "agent") then return nil end
	return entry, info
end

-- The window has no pane_exited hook. Reuse the existing server-command
-- tick for exits, invalidating chrome only if the visible set changed.
function M.update(cx, host, refreshing)
	if not cx or not status_panes or (#rows == 0 and next(status_panes) == nil) then return end
	host = host or cx.hosts:current()
	generation += 1
	local changed = false
	for _, pane in host.panes do
		local entry, info = live(cx, host, pane)
		if not entry then continue end
		local row = tracked[pane]
		if not row or row.host ~= host.id or row.id ~= entry.id then
			serial += 1
			row = { pane = pane, host = host.id, id = entry.id, key = "session:" .. tostring(serial) }
			tracked[pane] = row
			changed = true
		end
		row.seen = generation
		if row.name ~= entry.name or row.target ~= entry.target or row.parked ~= info.parked then
			row.name, row.target, row.parked = entry.name, entry.target, info.parked
			local name = if entry.name ~= "" and entry.name ~= entry.host then entry.name
				elseif entry.target ~= "" then entry.target else entry.name
			row.text = if name ~= "" then clip(name, 200) else nil
			changed = true
		end
	end
	for pane, row in tracked do
		if row.seen ~= generation then
			tracked[pane] = nil
			changed = true
		end
	end
	if not changed then return end
	table.clear(rows)
	for _, row in tracked do table.insert(rows, row) end
	table.sort(rows, function(a, b) return a.pane < b.pane end)
	page = math.max(1, math.min(page, math.ceil(#rows / page_size)))
	if #rows == 0 then commands = false end
	if not refreshing then tern.chrome.refresh() end
end

-- Check again at execution, after credentials/RPCs. A closed or reassigned
-- pane must never turn an anchored action into an action on current focus.
function M.resolve(cx, row)
	local host = cx.hosts:current()
	if row and tracked[row.pane] == row and host.id == row.host and table.find(host.panes, row.pane) then
		local entry, info = live(cx, host, row.pane)
		if entry and entry.id == row.id then return host, entry, info end
	end
	cx:toast("info", T("ui.side.sessionUnavailable"), T("ui.side.sessionClosed"))
	M.update(cx, host)
	return nil
end

function M.can_open(cx, row, profile_id, host_id)
	local host, _, info = M.resolve(cx, row)
	if not host then return false end
	local matches_host = if host_id == "local" then host.kind == "local" else row.host == host_id
	if row.id ~= profile_id or not matches_host or host.state ~= "connected" or info.parked or not info.tab then
		cx:toast("info", T("ui.side.sessionUnavailable"), T("ui.side.selectConnected"))
		return false
	end
	return true
end

local session_actions, parked_actions, copy_actions

local function localize_actions()
	session_actions = {
		{ id = "focus", label = T("ui.side.focus") },
		{ id = "sftp", label = "SFTP" },
		{ id = "split", label = T("ui.side.split") },
	}
	parked_actions = { { id = "focus", label = T("ui.side.unpark") } }
	copy_actions = { { id = "copy", label = T("ui.side.copy") } }
end

local function render(focused)
	if #rows == 0 then return nil end
	local card = {
		{ id = "mode", tabs = true, actions = {
			{ id = "sessions", label = T("ui.side.sessions"), selected = not commands },
			{ id = "commands", label = T("ui.side.commands"), selected = commands },
		} },
	}
	for i = (page - 1) * page_size + 1, math.min(page * page_size, #rows) do
		local row = rows[i]
		local current = focused and focused.pane == row.pane
		table.insert(card, {
			id = row.key,
			label = if row.parked then T("ui.side.parked", { n = i }) elseif current then T("ui.side.current", { n = i }) else "#" .. tostring(i),
			text = row.text or T("ui.side.session"),
			tone = if current then "accent" elseif row.parked then "muted" else nil,
			actions = if commands then copy_actions elseif row.parked then parked_actions else session_actions,
		})
	end
	if #rows > page_size then
		local pages = math.ceil(#rows / page_size)
		local actions = {}
		if page > 1 then table.insert(actions, { id = "prev", label = T("ui.side.previous") }) end
		if page < pages then table.insert(actions, { id = "next", label = T("ui.side.next") }) end
		table.insert(card, { id = "page", text = tostring(page) .. " / " .. tostring(pages), actions = actions })
	end
	return {
		text = tostring(#rows) .. " SSH", tone = "accent", card = card,
		title = T(if #rows == 1 then "ui.side.sessionOne" else "ui.side.sessionMany", { n = #rows }),
		command = "plugin.ssh-manager.open",
	}
end

function M.register(panes, utf8_clip, launch, copy)
	if not (tern.chrome and tern.chrome.widget) then return end
	status_panes, clip = panes, utf8_clip
	local function localize_widget()
		localize_actions()
		tern.chrome.widget("active", {
			name = T("ui.side.connections"), icon = "terminal", styles = { "text" },
			description = T("ui.side.description"), render = render,
		})
	end
	localize_widget()
	tern.on("locale", localize_widget)
	tern.on("widget_action", function(ev, cx)
		if ev.widget ~= "active" then return false end
		if ev.row == "mode" then
			commands = ev.act == "commands"
			tern.chrome.refresh()
			return true
		elseif ev.row == "page" then
			if ev.act == "prev" and page > 1 then page -= 1 end
			if ev.act == "next" and page * page_size < #rows then page += 1 end
			tern.chrome.refresh()
			return true
		end
		local target
		for _, row in rows do
			if row.key == ev.row then target = row; break end
		end
		local host, entry, info = M.resolve(cx, target)
		if not host then return true end
		if ev.act == "focus" then
			if info.parked then
				local ok, err = cx.layout:unpark(target.pane)
				if not ok then cx:toast("error", T("ui.side.unparkFailed"), err) end
			else
				cx.layout:focus(target.pane)
			end
		elseif ev.act == "copy" then
			copy(cx, host, entry.id, target)
		elseif ev.act == "sftp" or ev.act == "split" then
			if info.parked or not info.tab then
				cx:toast("info", T("ui.side.unparkFirst"))
			elseif host.state ~= "connected" then
				cx:toast("info", T("ui.side.hostUnavailable"), T("ui.side.tryConnected"))
			else
				cx.layout:focus(target.pane)
				launch(cx, host, entry, target, ev.act)
			end
		else
			return false
		end
		return true
	end)
end

return M
