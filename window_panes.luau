local T = require("./i18n").t
local M = {}
local routes = {}
local serial = 0

local function is_silent_action(action): boolean
	return type(action) == "string"
		and (action:match("^window%-ready=") ~= nil or action:match("^window%-peer=") ~= nil)
end

local function has_loud_queued(route): boolean
	if type(route.queue) ~= "table" then return false end
	for _, act in route.queue do
		if not is_silent_action(act) then return true end
	end
	return false
end

local function deliver(cx, pane, route, action, retried)
	if not cx or not cx.hosts then return end
	local data = { pane = route.id, kind = route.kind, action = action, window = cx:window_key() }
	cx.hosts:send(route.host, data):next(function(ok, err, fresh)
		if ok or routes[pane] ~= route then return end
		-- Only an explicit refusal means the host did not execute the action.
		-- Never replay an upload or connection on a transport timeout.
		if ok == false and not route.remote and not retried then
			tern.timer(150, function(nextCx)
				if nextCx and routes[pane] == route then deliver(nextCx, pane, route, action, true) end
			end)
			return
		end
		if route.remote then routes[pane] = nil end
		if fresh and not is_silent_action(action) then
			fresh:toast("error", T("ui.side.paneUnavailable"), err or T("ui.side.paneClosed"))
		end
	end)
end

local function identify(cx, pane, route)
	if not cx or not cx.hosts or routes[pane] ~= route or route.id then return end
	-- A remote host can assign a different id than the window. The link
	-- callback associates each host id with its actual source pane.
	local data = { identify = route.token, kind = route.kind, window = cx:window_key() }
	cx.hosts:send(route.host, data):next(function(ok, err, fresh)
		if not ok and routes[pane] == route and not route.id then
			local loud = has_loud_queued(route)
			routes[pane] = nil
			if fresh and loud then fresh:toast("error", T("ui.side.hostUnavailable"), err) end
		end
	end)
end

function M.send(cx, host, pane, action)
	if not cx or not host then return end
	local info = cx.session:pane(pane)
	if not info or (info.block ~= "ssh-manager.book" and info.block ~= "ssh-manager.files") then return end
	local route = routes[pane]
	local remote = host.kind ~= "local"
	if not route or route.host ~= host.id or route.kind ~= info.block or route.remote ~= remote then
		route = { host = host.id, kind = info.block, remote = remote }
		routes[pane] = route
		if not remote then route.id = pane end
	end
	if route.id then
		deliver(cx, pane, route, action)
	elseif route.queue then
		table.insert(route.queue, action)
	else
		serial += 1
		route.token = tostring(serial)
		route.queue = { action }
		identify(cx, pane, route)
		-- pane_created may precede the block's init on a slow or cold remote host.
		for _, delay in { 300, 1000, 2500 } do
			tern.timer(delay, function(fresh)
				if fresh and routes[pane] == route and not route.id then
					identify(fresh, pane, route)
				end
			end)
		end
		tern.timer(5000, function(fresh)
			if routes[pane] == route and not route.id then
				local loud = has_loud_queued(route)
				routes[pane] = nil
				if fresh and loud then fresh:toast("error", T("ui.side.noResponse")) end
			end
		end)
	end
end

function M.identify(cx, pane, reply)
	if not cx then return end
	local route = routes[pane]
	local token, hostPane = reply:match("^(%d+)_(%d+)$")
	if not route or route.id or not hostPane or token ~= route.token then return end
	route.id = tonumber(hostPane)
	for _, action in route.queue do deliver(cx, pane, route, action) end
	route.queue = nil
end

function M.closed(pane)
	routes[pane] = nil
end

return M
