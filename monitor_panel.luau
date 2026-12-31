-- Non-modal `overlay.panel` floating HUD monitor for active SSH connections,
-- background tunnels, and SFTP sessions/transfers.
-- Never traps terminal input and degrades gracefully on Tern versions lacking `overlay.panel`.
local i18n = require("./i18n")

local M = {}

local ID = "ssh-monitor"
local PREFS_KEY = "monitor_prefs"

export type MonitorDeps = {
	buildSnapshot: (cx: any) -> any,
	focusPane: ((cx: any, paneId: number) -> ())?,
	tunnelAction: ((cx: any, profileId: string, action: string) -> ())?,
	openManager: ((cx: any) -> ())?,
	onShow: ((cx: any) -> ())?,
}

local deps: MonitorDeps? = nil
local mounted = false
local current: any = nil
local want_open: boolean? = nil
local collapsed = false

local function load_prefs(): { open: boolean, collapsed: boolean }
	local ok, raw = pcall(tern.kv.get, PREFS_KEY)
	if ok and type(raw) == "table" then
		return {
			open = raw.open == true,
			collapsed = raw.collapsed == true,
		}
	end
	return { open = false, collapsed = false }
end

local function save_prefs()
	pcall(tern.kv.set, PREFS_KEY, {
		open = want_open == true,
		collapsed = collapsed == true,
	})
end

local function deep_equal(a: any, b: any): boolean
	if a == b then return true end
	if type(a) ~= "table" or type(b) ~= "table" then return false end
	for k, v in a do
		if not deep_equal(v, b[k]) then return false end
	end
	for k in b do
		if a[k] == nil then return false end
	end
	return true
end

local function normalize_model(cx: any): any
	local snap = if deps and deps.buildSnapshot then deps.buildSnapshot(cx) else nil
	if type(snap) ~= "table" then snap = {} end
	return {
		locale = tern.i18n.locale(),
		collapsed = collapsed == true,
		hostName = if type(snap.hostName) == "string" then snap.hostName else "",
		isRemote = snap.isRemote == true,
		connections = tern.json.array(if type(snap.connections) == "table" then snap.connections else {}),
		tunnels = tern.json.array(if type(snap.tunnels) == "table" then snap.tunnels else {}),
		transfers = tern.json.array(if type(snap.transfers) == "table" then snap.transfers else {}),
	}
end

local function focus_pane_default(cx: any, pane_id: number)
	if not cx or not cx.layout or not cx.session then return end
	local info = cx.session:pane(pane_id)
	if not info or info.exited ~= nil or info.error then
		cx:toast("info", i18n.t("ui.side.sessionUnavailable"), i18n.t("ui.side.sessionClosed"))
		return
	end
	if info.parked then
		local ok, err = cx.layout:unpark(pane_id)
		if not ok then
			cx:toast("error", i18n.t("ui.side.unparkFailed"), tostring(err or ""))
		end
	else
		cx.layout:focus(pane_id)
	end
end

local function handle_event(ev: any, fresh: any)
	if type(ev) ~= "table" then return end
	local act = tostring(ev.ev or "")
	local key = tostring(ev.key or "")
	local val = tostring(ev.value or "")
	if act == "collapse" then
		collapsed = not collapsed
		save_prefs()
		if fresh then M.update(fresh) end
	elseif act == "close" then
		M.hide()
	elseif act == "focus-pane" then
		local pane_id = tonumber(val)
		if pane_id and fresh then
			if deps and deps.focusPane then
				deps.focusPane(fresh, pane_id)
			else
				focus_pane_default(fresh, pane_id)
			end
			M.update(fresh)
		end
	elseif (act == "tunnel-stop" or act == "tunnel-retry") and key ~= "" and fresh then
		if deps and deps.tunnelAction then
			deps.tunnelAction(fresh, key, if act == "tunnel-retry" then "retry" else "stop")
		end
	elseif act == "open-manager" and fresh then
		if deps and deps.openManager then
			deps.openManager(fresh)
		end
	end
end

local function mount(cx: any): boolean
	if not cx then return false end
	local model = normalize_model(cx)
	local ok, _err = pcall(tern.ui.mount, ID, {
		ui = "monitor",
		slot = "overlay.panel",
		model = model,
		event = handle_event,
		closed = function(reason, message, fresh)
			mounted = false
			current = nil
			if reason == "failed" then
				want_open = false
				save_prefs()
				if fresh then
					fresh:toast("info", i18n.t("ui.monitor.title"), message or i18n.t("ui.monitor.unsupported"))
				end
			end
		end,
	})
	if not ok then
		mounted = false
		current = nil
		want_open = false
		save_prefs()
		cx:toast("info", i18n.t("ui.monitor.title"), i18n.t("ui.monitor.unsupported"))
		return false
	end
	mounted = true
	current = model
	if deps and deps.onShow then
		pcall(deps.onShow, cx)
	end
	return true
end

function M.is_mounted(): boolean
	return mounted
end

function M.update(cx: any)
	if not cx or not mounted then return end
	local model = normalize_model(cx)
	if current and deep_equal(model, current) then return end
	local ok = pcall(tern.ui.update, ID, model)
	if ok then
		current = model
	else
		mounted = false
		current = nil
	end
end

function M.show(cx: any)
	if not cx then return end
	if want_open == nil then
		local prefs = load_prefs()
		collapsed = prefs.collapsed
	end
	want_open = true
	save_prefs()
	if mounted then
		M.update(cx)
		return
	end
	mount(cx)
end

function M.hide()
	want_open = false
	save_prefs()
	if mounted then
		mounted = false
		current = nil
		pcall(tern.ui.unmount, ID)
	end
end

function M.toggle(cx: any)
	if mounted then
		M.hide()
	else
		M.show(cx)
	end
end

function M.register(monitor_deps: MonitorDeps)
	deps = monitor_deps
	local prefs = load_prefs()
	want_open = prefs.open
	collapsed = prefs.collapsed

	i18n.command("ui.monitor.toggle", {
		id = "monitor",
		icon = "ssh-manager",
		descriptionKey = "ui.monitor.toggleDesc",
		run = function(cx)
			M.toggle(cx)
		end,
	})

	tern.on("locale", function(_, cx)
		if mounted and cx then M.update(cx) end
	end)

	tern.timer(40, function(cx)
		if cx and want_open == true and not mounted then
			mount(cx)
		end
	end)
end

return M
