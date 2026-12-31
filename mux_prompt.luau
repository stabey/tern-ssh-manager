-- Window-side consent. Only the named host may read the offline file or fetch
-- an executable; no executable bytes or arbitrary download URLs cross the RPC.
local i18n = require("./i18n")
local L = i18n.t
local mux = require("./mux_manager")
local ssh = require("./ssh")
local diag = require("./diag")
local M = {}
local waiting = {}
local offered = {}

local function error_key(reason)
	if reason == "checksum" then return "mux.checksum" end
	if reason == "invalid_path" or reason == "read" then return "mux.file" end
	if reason == "download" or (type(reason) == "string" and reason:match("^http:")) then return "mux.downloadFailed" end
	if reason == "unsupported" then return "mux.unsupported" end
	return "mux.failed"
end

local function offer(cx, host, status, resume)
	if waiting[host] then
		if resume then table.insert(waiting[host], resume) end
		return
	end
	if resume and offered[host] == status.version then return resume(cx) end
	offered[host] = status.version
	waiting[host] = if resume then { resume } else {}
	local function finish(fresh)
		local callbacks = waiting[host]
		waiting[host] = nil
		for _, callback in callbacks do
			-- Each launch gets a fresh context and its own preparation budget.
			if fresh then tern.timer(0, callback) else callback(nil) end
		end
	end
	local function request(fresh, action, source)
		if action == "mux_install" then fresh:toast("info", L("mux.title"), L("mux.installing")) end
		fresh.hosts:send(host, {
			rpc = action, arch = status.arch, version = status.version, source = source,
		}, { timeout_ms = 75000 }):next(function(reply, rpc_err, ready)
			if ready then
				if type(reply) ~= "table" or not reply.ok then
					local reason = if type(reply) == "table" then reply.error else rpc_err
					diag.log("mux", action .. " failed", tostring(host), tostring(reason or "unknown"))
					local key
					if action == "mux_skip" then
						key = "mux.save"
					elseif type(reply) ~= "table" and rpc_err ~= nil then
						local msg = tostring(rpc_err):lower()
						if msg:find("timeout", 1, true) or msg:find("connect", 1, true) or msg:find("host", 1, true) or msg:find("disconnect", 1, true) then
							key = "mux.host"
						else
							key = "mux.failed"
						end
					else
						key = error_key(reply and reply.error)
					end
					ready:toast("warning", L("mux.title"), L(key))
				elseif action == "mux_install" then
					ready:toast("info", L("mux.title"), L("mux.ready"))
				end
			end
			finish(ready)
		end)
	end
	local name = if host == "local" then L("mux.local") else tostring(host)
	local filename = "tsm-mux-windows-" .. status.arch .. ".exe"
	cx:pick({
		placeholder = L("mux.title"), icon = "terminal",
		items = {
			{ id = "skip", label = L("mux.skip"), detail = L("mux.skipDetail"),
				group = name .. " · Windows " .. status.arch .. " · v" .. status.version },
			{ id = "download", label = L("mux.download"), detail = L("mux.source") },
			{ id = "offline", label = L("mux.offline"), detail = filename .. " · SHA256" },
		},
	}):next(function(item, _, fresh)
		if not fresh or not item then return finish(fresh) end
		if item.id == "download" then return request(fresh, "mux_install", "") end
		if item.id == "skip" then return request(fresh, "mux_skip") end
		fresh:prompt({ placeholder = L("mux.path"), action = L("mux.install"), icon = "folder" }):next(function(text, _, ready)
			if not ready or not text then return finish(ready) end
			local path = text:match("^%s*(.-)%s*$"):gsub('^"(.*)"$', '%1')
			-- An empty value is reserved for explicitly authorized network installs.
			if path == "" then return finish(ready) end
			request(ready, "mux_install", path)
		end)
	end)
end

function M.local_launch(cx, profile, book, mode, prepare)
	if ssh.win_mux_eligible(profile, book, mode) then
		local status = mux.status()
		if status.available and not status.installed and not status.skipped then
			return offer(cx, "local", status, prepare)
		end
	end
	tern.timer(0, prepare)
end

function M.remote_launch(cx, host, data, done)
	data.rpc = "remote_prepare_launch"
	data.offerMux = true
	local function send(fresh)
		if not fresh then return done(nil, nil, nil) end
		fresh.hosts:send(host, data, { timeout_ms = 60000 }):next(function(reply, err, ready)
			if ready and data.offerMux and type(reply) == "table" and reply.ok and type(reply.mux) == "table" then
				data.offerMux = false
				return offer(ready, host, reply.mux, send)
			end
			done(reply, err, ready)
		end)
	end
	send(cx)
end

i18n.command("mux.title", {
	id = "windows-mux",
	icon = "ssh-manager",
	descriptionKey = "cmd.desc.windowsMux",
	run = function(cx)
		local current = cx.hosts:current()
		local host = if current and current.kind ~= "local" then current.id else "local"
		cx.hosts:send(host, { rpc = "mux_status" }):next(function(reply, _, fresh)
			if not fresh then return end
			local status = if type(reply) == "table" then reply.mux else nil
			if not status then return fresh:toast("warning", L("mux.title"), L("mux.host")) end
			if not status.available then return fresh:toast("info", L("mux.title"), L("mux.unsupported")) end
			if status.installed then return fresh:toast("info", L("mux.title"), L("mux.ready")) end
			offer(fresh, host, status)
		end)
	end,
})

return M
