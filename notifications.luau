-- Window only. Tern suppresses cx:notify while active and restores the linked
-- pane on click. Never put names, endpoints, paths or errors on a lock screen.
local i18n = require("./i18n")
local T = i18n.t
local M = {}
local key = "background_notifications"
local last = {}
local function enabled(group)
	local ok, value = pcall(tern.kv.get, key)
	return ok and (value == "all" or value == group)
end

function M.tunnels_enabled()
	return enabled("tunnels")
end

local function post(cx, id, title, body, pane)
	local now = tern.now()
	if last[id] and now - last[id] < 10000 then return end
	if cx:notify({ id = id, title = title, body = body, pane = pane, sound = false }) then
		last[id] = now
	end
end

function M.transfer(pane, result)
	if result ~= "done" and result ~= "failed" then return end
	tern.timer(0, function(cx)
		if not cx or not enabled("sftp") then return end
		local source = cx.session:pane(pane)
		if not source or source.block ~= "ssh-manager.files" then return end
		post(cx, "sftp-" .. result, if result == "done" then T("ui.extra.done") else T("ui.extra.failed"),
			T("ui.extra.details"), pane)
	end)
end

-- Compare successful snapshots of the same supervised process only. A stopped
-- tunnel disappears; a manual restart has a new serial. Count short outages
-- too, even if recovery completed between two remote polls.
function M.tunnels(cx, before, after, host_id, find_book)
	if not before then return end
	local lost, recovered = false, false
	for id, current in after do
		local previous = before[id]
		if not previous or previous.serial ~= current.serial then continue end
		local outage = (current.outages or 0) > (previous.outages or 0)
		if current.status == "active" then
			recovered = recovered or previous.status == "reconnecting" or outage
		elseif current.status == "reconnecting" or current.status == "error" then
			lost = lost or previous.status == "active" or outage
		end
	end
	if not (lost or recovered) or not enabled("tunnels") then return end
	local book = find_book(cx, host_id)
	local pane = book and book.pane
	if lost then
		post(cx, "tunnel-down", T("ui.extra.disconnected"), T("ui.extra.checkTunnels"), pane)
	end
	if recovered then
		post(cx, "tunnel-up", T("ui.extra.reconnected"), T("ui.extra.resumed"), pane)
	end
end

function M.is_tunnel(id)
	return id == "tunnel-down" or id == "tunnel-up"
end

i18n.command("ui.extra.notifications", {
	id = "notifications",
	icon = "ssh-manager",
	descriptionKey = "cmd.desc.notifications",
	run = function(cx)
		local mode = tern.kv.get(key) or "off"
		local items = {
			{ id = "off", label = T("ui.off") },
			{ id = "sftp", label = T("ui.extra.onlyTransfers") },
			{ id = "tunnels", label = T("ui.extra.onlyTunnels") },
			{ id = "all", label = T("ui.extra.all") },
		}
		for _, item in items do
			if item.id == mode then item.detail = T("ui.extra.current") end
		end
		cx:pick({ items = items, placeholder = T("ui.extra.notify"), action = T("ui.extra.apply") }):next(function(item, _err, fresh)
			if not fresh or not item then return end
			tern.kv.set(key, item.id)
			if not enabled("sftp") then
				fresh:remove_notification("sftp-done")
				fresh:remove_notification("sftp-failed")
			end
			if not enabled("tunnels") then
				fresh:remove_notification("tunnel-down")
				fresh:remove_notification("tunnel-up")
			end
			fresh:toast("info", T("ui.extra.background"), item.label)
		end)
	end,
})

return M
