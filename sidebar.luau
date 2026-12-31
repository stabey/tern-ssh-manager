-- Window-local mount. A hidden sidebar does not build or publish snapshots.
local i18n = require("./i18n")
local M = {}
local build, handle, is_available, fallback_toggle
local current
local want_open: boolean? = nil

local function is_mobile_os(): boolean
	local os_name = tern.runtime and tern.runtime.os
	return os_name == "ios" or os_name == "android"
end

local function can_mount(cx): boolean
	return cx ~= nil and (is_mobile_os() or not is_available or is_available(cx))
end

local function same_rows(a, b)
	if #a ~= #b then return false end
	for i, row in a do
		local other = b[i]
		if type(other) ~= "table" then return false end
		for key, value in row do
			if other[key] ~= value then return false end
		end
		for key, value in other do
			if row[key] ~= value then return false end
		end
	end
	return true
end

local function unchanged(model)
	if not current then return false end
	for key, value in model do
		if key == "profiles" then
			if not same_rows(value, current.profiles or {}) then return false end
		elseif key == "recentIds" then
			local prev = current.recentIds or {}
			if #value ~= #prev then return false end
			for i, id in value do
				if prev[i] ~= id then return false end
			end
		elseif value ~= current[key] then
			return false
		end
	end
	for key in current do
		if model[key] == nil then return false end
	end
	return true
end

function M.is_mounted(): boolean
	return current ~= nil
end

local function preferences()
	local prefs = tern.kv.get("sidebar_prefs")
	if prefs then return prefs end
	-- Import only the previous companion's visibility preference on upgrade.
	local old = tern.plugin.data:gsub("[/\\]$", "") .. "-ui/kv.json"
	if tern.fs.exists(old) then
		local ok, data = pcall(function() return tern.json.decode(tern.fs.read(old, 65536)) end)
		if ok and type(data) == "table" and type(data.sidebar_prefs) == "table" then
			prefs = { open = data.sidebar_prefs.open ~= false }
			tern.kv.set("sidebar_prefs", prefs)
			return prefs
		end
	end
	return { open = true }
end

local function mount(cx)
	local model = build(cx)
	model.locale = tern.i18n.locale()
	local layout = tern.kv.get("sidebar_layout")
	local initial = table.clone(model)
	initial.layout = layout
	tern.ui.mount("ssh-sidebar", {
		ui = "sidebar", slot = "sidebar.panel", model = initial,
		event = function(ev, fresh)
			if ev.ev == "layout" then
				tern.kv.set("sidebar_layout", ev.value)
			else
				handle(ev, fresh)
			end
		end,
		closed = function(reason, err, fresh)
			current = nil
			if reason == "failed" then
				want_open = false
				if fresh then fresh:toast("error", i18n.t("ui.side.sidebar"), err) end
			end
		end,
	})
	current = model
end

function M.update(cx)
	if not cx then return end
	if not can_mount(cx) then
		if current then
			tern.ui.unmount("ssh-sidebar")
			current = nil
		end
		return
	end
	if not current then
		if want_open == nil then want_open = preferences().open ~= false end
		if want_open then mount(cx) end
		return
	end
	local model = build(cx)
	model.locale = tern.i18n.locale()
	if unchanged(model) then return end
	tern.ui.update("ssh-sidebar", model)
	current = model
end

function M.show(cx)
	if not can_mount(cx) then return end
	want_open = true
	if current then M.update(cx); return end
	mount(cx)
	tern.kv.set("sidebar_prefs", { open = true })
end

function M.hide()
	want_open = false
	if current then
		tern.ui.unmount("ssh-sidebar")
		current = nil
	end
	tern.kv.set("sidebar_prefs", { open = false })
end

function M.toggle(cx)
	if not can_mount(cx) then
		if current then
			tern.ui.unmount("ssh-sidebar")
			current = nil
		end
		if fallback_toggle then fallback_toggle(cx) end
		return
	end
	if current then
		M.hide()
	else
		M.show(cx)
	end
end

function M.register(buildModel, onEvent, checkAvailable, onFallbackToggle)
	build, handle, is_available, fallback_toggle = buildModel, onEvent, checkAvailable, onFallbackToggle
	i18n.command("ui.side.toggle", {
		id = "sidebar",
		icon = "ssh-sidebar",
		descriptionKey = "cmd.desc.sidebar",
		run = function(cx)
			M.toggle(cx)
		end,
	})
	tern.on("locale", function(_, cx)
		if current then M.update(cx) end
	end)
	tern.timer(25, function(cx)
		if can_mount(cx) and not current then
			want_open = preferences().open ~= false
			if want_open then mount(cx) end
		end
	end)
end

return M
