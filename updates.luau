-- Updates belong to the desktop window, never the selected remote host.
local i18n = require("./i18n")
local installer = require("./update_install")
local M = {}
local DAY = 86400
local API = "https://api.github.com/repos/stabey/tern-ssh-manager/releases/latest"
local KEY = "plugin_updates"
local ID = "ssh-manager-updates"
local source = installer.source()
local supported = source == "official" or source == "local"
local current = installer.current
local asset = if supported then installer.asset() else ""
local opened, checking, installing = false, false, false
local notice, refreshSidebar
local badge = ""

local function parse(version)
	if type(version) ~= "string" then return nil end
	local a, b, c = version:match("^(%d+)%.(%d+)%.(%d+)$")
	if not a then return nil end
	local parts = { a, b, c }
	for _, part in parts do
		if #part > 9 or part:match("^0%d") then return nil end
	end
	return { tonumber(a), tonumber(b), tonumber(c) }
end

local function newer(version)
	local remote, installed = parse(version), parse(current)
	if not remote or not installed then return false end
	for i = 1, 3 do
		if remote[i] ~= installed[i] then return remote[i] > installed[i] end
	end
	return false
end

local function decode(response)
	if response.status ~= 200 or response.error or #response.body > 524288 then return nil end
	local ok, data = pcall(tern.json.decode, response.body)
	if not ok or type(data) ~= "table" or data.draft ~= false or data.prerelease ~= false
		or type(data.tag_name) ~= "string" then return nil end
	local version = data.tag_name:match("^v(.+)$")
	if not parse(version) then return nil end
	local notes = if type(data.body) == "string" then data.body else ""
	-- Release notes are untrusted text, not markup, commands or download URLs.
	notes = notes:gsub("[\000-\008\011\012\014-\031]", ""):gsub("\r\n", "\n")
	if #notes > 8192 then notes = notes:sub(1, utf8.offset(notes, 0, 8192) - 1) .. "…" end
	local digest
	if type(data.assets) == "table" then
		for _, item in data.assets do
			if type(item) == "table" and item.name == asset and type(item.digest) == "string" then
				local hash = item.digest:match("^sha256:(%x+)$")
				if hash and #hash == 64 then digest = hash:lower() end
				break
			end
		end
	end
	return { version = version, notes = notes, digest = digest, asset = asset }
end

local function state()
	local s = tern.kv.get(KEY) or {}
	if s.enabled == nil then s.enabled = source == "official" end
	return s
end

local function model(s)
	local enabled = supported and s.enabled
	local release = enabled and s.release or nil
	local latest = if release then release.version else ""
	local available = newer(latest)
	local skipped = available and s.skip == latest
	local verified = available and release.digest ~= nil and release.asset == asset
	local key = if not supported then source
		elseif installing then "installing" elseif checking then "checking"
		elseif not enabled then (if source == "local" then "local" else "disabled")
		elseif notice then notice elseif s.failed then "offline"
		elseif latest == "" then "idle" elseif not available then "current"
		elseif skipped then "skipped" elseif not verified then "manual" else "available"
	return {
		locale = tern.i18n.locale(), current = current, latest = latest,
		notes = if release then release.notes else "", message = i18n.t("updates." .. key),
		enabled = enabled, available = available, skipped = skipped, checking = checking,
		installing = installing, supported = supported, canInstall = verified and not s.failed and notice ~= "reload",
		releaseUrl = if latest ~= "" then installer.url(latest) else "",
	}
end

local function refresh(cx)
	local s = state()
	local release = s.release
	local nextBadge = ""
	if supported and s.enabled and notice ~= "reload" and release and newer(release.version) and s.skip ~= release.version
		and not (s.later == release.version and os.time() < s.untilTime) then
		nextBadge = release.version
	end
	if opened then
		local ok = pcall(tern.ui.update, ID, model(s))
		if not ok then opened = false end
	end
	if nextBadge ~= badge then
		badge = nextBadge
		if cx then refreshSidebar(cx) end
	end
end

function M.badge()
	return badge
end

local function check(cx, manual)
	if not supported or checking or installing or notice == "reload" then return end
	local s, now = state(), os.time()
	if not s.enabled or (not manual and s.at and now >= s.at and now - s.at < DAY) then return end
	if s.request and now >= s.at and now - s.at < 20 then return end
	-- Reserve the interval before starting I/O. Other windows and reloads read
	-- the same KV record. A failed request must not cause a startup retry loop.
	s.at = now
	s.request = tostring(tern.now()) .. ":" .. tostring(now)
	tern.kv.set(KEY, s)
	checking, notice = true, nil
	refresh(cx)
	local function finish(response, fresh)
		checking = false
		local shared = state()
		if shared.enabled and shared.request == s.request then
			local release = decode(response)
			shared.failed = release == nil
			shared.request = nil
			if release then shared.release = release end
			tern.kv.set(KEY, shared)
		end
		refresh(fresh)
	end
	local started = pcall(tern.fetch, API, { timeout_ms = 15000, headers = { Accept = "application/vnd.github+json" } }, finish)
	if not started then finish({ status = 0 }, cx) end
end

local function close(cx)
	opened = false
	pcall(tern.ui.unmount, ID)
	if installing and cx then
		cx:toast("info", i18n.t("ui.updates.title"), i18n.t("updates.installing"))
	end
end

local function event(ev, cx)
	if ev.ev ~= "click" then return end
	local action = ev.key
	if action == "close" then return close(cx) end
	if not supported or installing then return end
	local s = state()
	if action == "toggle" then
		s.enabled = not s.enabled
		s.request = nil
		if notice ~= "reload" then notice = nil end
		tern.kv.set(KEY, s)
		refresh(cx)
		if s.enabled then check(cx, false) end
		return
	end
	if not s.enabled then return end
	if action == "check" then return check(cx, true) end
	local release = s.release
	if not release or ev.value ~= release.version then return refresh(cx) end
	if action == "copy" then
		cx:copy(installer.url(release.version))
		cx:toast("success", i18n.t("ui.updates.title"), i18n.t("updates.copied"))
		return
	end
	if checking or not newer(release.version) then return end
	if action == "skip" or action == "later" then
		if action == "skip" then s.skip = release.version
		else s.later, s.untilTime = release.version, os.time() + DAY end
		tern.kv.set(KEY, s)
		close()
		refresh(cx)
	elseif action == "install" and model(s).canInstall and installer.source() == source then
		installing = true
		refresh(cx)
		installer.start(release, function(result, fresh)
			if result == "installing" then return end
			installing, notice = false, result
			refresh(fresh)
			if fresh and not opened then
				fresh:toast(if result == "reload" then "info" else "error", i18n.t("ui.updates.title"), i18n.t("updates." .. result))
			end
		end)
	end
end

function M.open(cx)
	if opened then return refresh(cx) end
	local ok, err = pcall(tern.ui.mount, ID, {
		ui = "updates", slot = "overlay.modal", model = model(state()), event = event,
		closed = function(reason, message, fresh)
			opened = false
			if reason == "failed" and fresh then
				fresh:toast("error", i18n.t("ui.updates.title"), message or i18n.t("updates.failed"))
			elseif reason == "dismissed" and installing and fresh then
				fresh:toast("info", i18n.t("ui.updates.title"), i18n.t("updates.installing"))
			end
		end,
	})
	if ok then
		opened = true
	else
		opened = false
		if cx then cx:toast("error", i18n.t("ui.updates.title"), tostring(err or i18n.t("updates.failed"))) end
	end
end

local function tick(cx)
	local progress = installer.recover()
	installing = progress == "installing"
	if progress and not installing then
		notice = progress
		if cx then cx:toast(if progress == "installed" then "success" else "error", i18n.t("ui.updates.title"), i18n.t("updates." .. progress)) end
	end
	refresh(cx)
	check(cx, false)
	tern.timer(60000, tick)
end

function M.register(updateSidebar)
	refreshSidebar = updateSidebar
	i18n.command("updates.command", {
		id = "updates",
		icon = "ssh-manager",
		descriptionKey = "updates.commandDesc",
		run = M.open,
	})
	tern.on("locale", function(_, cx) if opened then refresh(cx) end end)
	if supported then
		tern.timer(0, refresh)
		tern.timer(5000, tick)
	end
end

return M
