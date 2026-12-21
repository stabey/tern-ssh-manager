-- PaneUI services receive bundle events, not the TSP events sent by
-- session:event. Route window operations through the owning plugin host.
local diag = require("./diag")
local M = {}
local panes = {}

function M.attach(cx, kind, state, handle)
	panes[cx.pane] = { cx = cx, kind = kind, state = state, handle = handle }
end

function M.detach(cx, state)
	local pane = panes[cx.pane]
	if pane and pane.state == state then panes[cx.pane] = nil end
end

tern.on("message", function(ev)
	local data = if type(ev) == "table" then ev.data else nil
	if type(data) ~= "table" or data.rpc ~= nil then return nil end
	if data.identify then
		-- A remote pane can have different host and window ids. The link
		-- route supplies the window id; only the requesting window needs it.
		for id, entry in panes do
			if entry.kind == data.kind then
				local ok, err = pcall(function()
					entry.cx:open("ssh-manager://v1/identify/" .. data.identify .. "_" .. id .. "/tab", { window = ev.window or data.window })
				end)
				if not ok then
					diag.log("pane_actions", "identify open failed:", tostring(err))
				end
			end
		end
		return true
	end
	local pane = panes[data.pane]
	if not pane or pane.kind ~= data.kind then return false end
	pane.handle(pane.state, { ev = "action", act = data.action, window = ev.window or data.window }, pane.cx)
	if panes[data.pane] == pane then
		local ok, err = pcall(function() pane.cx:render() end)
		if not ok then
			diag.log("pane_actions", "render failed:", tostring(err))
		end
	end
	return true
end)

return M
