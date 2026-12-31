-- Host-supervised background SSH port-forwarding (-N) tunnels.
local store = require("./store")
local ssh = require("./ssh")
local diag = require("./diag")
local T = require("./i18n").t

local M = {}

export type TunnelStatus = "starting" | "active" | "reconnecting" | "error"

export type TunnelEntry = {
	id: string,
	serial: number,
	forwards: { { kind: string, target: string?, address: string? } },
	name: string,
	target: string,
	status: TunnelStatus,
	error: string,
	last_disconnect: string?,
	diagnostic_key: string?,
	exit_status: number?,
	was_active: boolean,
	outages: number,
	retry_count: number,
	pid: number?,
	stopping: boolean,
	replaced: boolean,
	child: any?,
	retry_timer: any?,
	config: string,
	argv: { string },
	env: { [string]: string },
	stderr_lines: { string },
	on_change: (() -> ())?,
}

local MAX_RETRIES = 5
local BASE_BACKOFF_MS = 2000
local MAX_BACKOFF_MS = 30000
local MAX_STDERR_LINES = 32

local tunnels: { [string]: TunnelEntry } = {}
local revision = 0

function M.revision(): number
	return revision
end

-- Snapshot the actual rules at launch. Never display arbitrary config lines
-- (including socket paths, URLs or userinfo) in a host-wide hover card.
local function endpoint(value: string, listener: boolean): string?
	if listener and value:match("^%d+$") then
		return "localhost:" .. value
	end
	local host, port = value:match("^(.-):(%d+)$")
	if not host then return nil end
	if listener and (host == "" or host == "*") then
		return "*:" .. port
	end
	if host:match("^[%w_.%-]+$") or host:match("^%[[%x:.]+%]$") then
		return value
	end
	return nil
end

local function forward_snapshot(profile)
	local out = {}
	local function append(kind, rules)
		for _, rule in rules or {} do
			local bind, destination = rule:match("^%s*(%S+)%s*(.-)%s*$")
			local address = bind and endpoint(bind, true)
			local target = if destination == "" and kind ~= "Local" then "SOCKS"
				elseif destination then endpoint(destination, false) else nil
			table.insert(out, { kind = kind, target = target, address = address })
		end
	end
	append("Local", profile.localForwards)
	append("Remote", profile.remoteForwards)
	append("Dynamic", profile.dynamicForwards)
	return out
end

function M.supported(): boolean
	return type(tern) == "table" and tern.process ~= nil and tern.process.spawn ~= nil
end

-- Keep log diagnostics stable across locales; only the display text changes.
local function classify_error(stderr_lines: { string }, status: number): (string, string)
	local lower = table.concat(stderr_lines, "\n"):lower()
	if lower:find("address already in use", 1, true)
		or lower:find("cannot listen to port", 1, true)
		or lower:find("could not request local forwarding", 1, true) then
		return "ui.extra.portUsed", "Local forwarded port is already in use"
	end
	if lower:find("remote port forwarding failed", 1, true) then
		return "ui.extra.remotePort", "Remote forwarded port could not be opened on the server"
	end
	if lower:find("permission denied", 1, true)
		or lower:find("authentication failed", 1, true)
		or lower:find("no more authentication methods", 1, true) then
		return "ui.extra.authFailed", "Authentication failed (save password, load key in ssh-agent, or use Forwards only)"
	end
	if lower:find("host key verification failed", 1, true)
		or lower:find("remote host identification has changed", 1, true) then
		return "ui.extra.untrusted", "Host key not trusted yet (connect once in terminal first)"
	end
	if lower:find("could not resolve hostname", 1, true)
		or lower:find("name or service not known", 1, true)
		or lower:find("nodename nor servname provided", 1, true)
		or lower:find("no such host is known", 1, true) then
		return "ui.extra.resolve", "Could not resolve hostname"
	end
	if lower:find("connection refused", 1, true) then
		return "ui.extra.refused", "Connection refused"
	end
	if lower:find("connection timed out", 1, true) or lower:find("operation timed out", 1, true) then
		return "ui.extra.timeout", "Connection timed out"
	end
	if lower:find("network is unreachable", 1, true) or lower:find("no route to host", 1, true) then
		return "ui.extra.unreachable", "Network unreachable"
	end
	if lower:find("connection reset", 1, true)
		or lower:find("broken pipe", 1, true)
		or lower:find("closed by remote host", 1, true) then
		return "ui.extra.closed", "Connection closed by remote host"
	end
	-- Proxy commands and server banners may print secrets. Only publish
	-- known diagnostics or the numeric exit status, never raw stderr.
	return "ui.extra.exitStatus", "SSH tunnel exited with status " .. tostring(status)
end

local function translate_diagnostic(entry: TunnelEntry)
	local key = entry.diagnostic_key
	if not key then return end
	local message = if key == "ui.extra.exitStatus" then T(key, { status = entry.exit_status }) else T(key)
	if entry.status == "reconnecting" then
		entry.last_disconnect = message
	else
		entry.error = message
	end
end

local function append_stderr(entry: TunnelEntry, line: string)
	if line == "" then return end
	table.insert(entry.stderr_lines, line)
	if #entry.stderr_lines > MAX_STDERR_LINES then
		table.remove(entry.stderr_lines, 1)
	end
end

local function spawn_entry(entry: TunnelEntry): (boolean, string?)
	if tunnels[entry.id] ~= entry or entry.stopping then
		return false, T("ui.extra.stopped")
	end
	entry.stderr_lines = {}
	local ok, child_or_err = pcall(tern.process.spawn, entry.argv, {
		split = "lines",
		env = entry.env,
		stdout = function(line)
			if tunnels[entry.id] ~= entry or entry.stopping then return end
			if type(line) == "string" and line:find("__TSM_TUNNEL_READY__", 1, true) then
				revision += 1
				entry.status = "active"
				entry.was_active = true
				entry.retry_count = 0
				entry.last_disconnect = nil
				entry.diagnostic_key = nil
				entry.exit_status = nil
				entry.error = ""
				diag.log("tunnel", "active", entry.id, entry.target)
				if entry.on_change then pcall(entry.on_change) end
			end
		end,
		stderr = function(line)
			if tunnels[entry.id] ~= entry or entry.stopping then return end
			if type(line) == "string" then
				append_stderr(entry, line)
			end
		end,
		exit = function(result)
			if entry.stopping then
				if tunnels[entry.id] == entry then
					tunnels[entry.id] = nil
				end
				if not entry.replaced and entry.on_change then
					pcall(entry.on_change)
				end
				return
			end
			if tunnels[entry.id] ~= entry then return end
			entry.child = nil
			revision += 1
			local exit_stderr = if result and type(result.stderr) == "string" then result.stderr else ""
			if #entry.stderr_lines == 0 and exit_stderr ~= "" then
				for raw in (exit_stderr .. "\n"):gmatch("(.-)\n") do
					append_stderr(entry, (raw:gsub("\r$", "")))
				end
			end
			local status_code = if result and type(result.status) == "number" then result.status else -1
			local diagnostic_key, log_message = classify_error(entry.stderr_lines, status_code)
			entry.diagnostic_key = diagnostic_key
			entry.exit_status = status_code
			if entry.status == "active" then entry.outages += 1 end
			if entry.was_active and entry.retry_count < MAX_RETRIES then
				entry.retry_count += 1
				entry.status = "reconnecting"
				translate_diagnostic(entry)
				entry.error = ""
				local delay = math.min(MAX_BACKOFF_MS, BASE_BACKOFF_MS * (2 ^ (entry.retry_count - 1)))
				diag.log("tunnel", "reconnecting", entry.id, "attempt", entry.retry_count, "delay_ms", delay, "status", status_code)
				entry.retry_timer = tern.timer(delay, function()
					entry.retry_timer = nil
					if tunnels[entry.id] ~= entry or entry.stopping then return end
					spawn_entry(entry)
				end)
				if entry.on_change then pcall(entry.on_change) end
			else
				entry.status = "error"
				translate_diagnostic(entry)
				diag.log("tunnel", "error", entry.id, log_message)
				if entry.on_change then pcall(entry.on_change) end
			end
		end,
	})
	if not ok or not child_or_err then
		revision += 1
		entry.status = "error"
		entry.diagnostic_key = "ui.extra.startFailed"
		translate_diagnostic(entry)
		diag.log("tunnel", "spawn failed", entry.id, "Could not start SSH. Check that ssh is installed and available on PATH.")
		if entry.on_change then pcall(entry.on_change) end
		return false, entry.error
	end
	local child: any = child_or_err
	entry.child = child
	entry.pid = child.pid
	return true, nil
end

local function build_env(askpass: string?): ({ [string]: string }, boolean)
	local env: { [string]: string } = {
		TERM = "xterm-256color",
		LC_ALL = "C",
	}
	if tern.runtime.os ~= "windows" then
		env.SHELL = "/bin/sh"
	end
	if type(askpass) ~= "string" or askpass == "" then
		return env, false
	end
	if tern.runtime.os == "windows" then
		if not tern.fs.exists(askpass) then
			return env, false
		end
		local helper_exe = ssh.helper_exe_path()
		if not helper_exe or helper_exe == "" then
			return env, false
		end
		local win_dir = (tern.plugin.data .. "/askpass"):gsub("/", "\\")
		env.SSH_ASKPASS = helper_exe
		env.SSH_ASKPASS_REQUIRE = "force"
		env.DISPLAY = tern.getenv("DISPLAY") or "1"
		env.SSH_MANAGER_ASKPASS = askpass:gsub("/", "\\")
		env.SSH_MANAGER_ASKPASS_DIR = win_dir
		return env, true
	end
	env.SSH_ASKPASS = askpass
	env.SSH_ASKPASS_REQUIRE = "force"
	env.DISPLAY = tern.getenv("DISPLAY") or ":0"
	return env, true
end

local function build_argv(config: string, alias: string, askpass_ready: boolean): { string }
	local argv = {
		"ssh",
		"-N",
		"-o", "PermitLocalCommand=yes",
		"-o", "LocalCommand=echo __TSM_TUNNEL_READY__",
	}
	if not askpass_ready then
		table.insert(argv, "-o")
		table.insert(argv, "BatchMode=yes")
	end
	table.insert(argv, "-F")
	table.insert(argv, config)
	table.insert(argv, alias)
	return argv
end

function M.stop(id: string): boolean
	local entry = if type(id) == "string" then tunnels[id] else nil
	if not entry then return false end
	revision += 1
	entry.stopping = true
	if entry.retry_timer then
		pcall(function() entry.retry_timer:cancel() end)
		entry.retry_timer = nil
	end
	local child = entry.child
	entry.child = nil
	tunnels[id] = nil
	if child then
		pcall(function() child:kill("terminate") end)
	end
	diag.log("tunnel", "stopped", id)
	return true
end

function M.stop_all()
	local ids = {}
	for id in tunnels do
		table.insert(ids, id)
	end
	for _, id in ids do
		local entry = tunnels[id]
		if entry then entry.replaced = true end
		M.stop(id)
	end
end

function M.start(profile: any, book: any, askpass: string?, on_change: (() -> ())?): (boolean, string?)
	if not M.supported() then
		return false, T("ui.bgTunnelUnsupported")
	end
	if type(profile) ~= "table" or type(profile.id) ~= "string" or profile.id == "" then
		return false, T("ui.extra.gone")
	end
	local existing = tunnels[profile.id]
	if existing then
		existing.replaced = true
		M.stop(profile.id)
	end
	local files = {}
	local config, _argv, err = ssh.prepare(profile, book, "forward", files)
	if err or not config then
		return false, err or T("ui.extra.prepareTunnel")
	end
	local has_askpass = type(askpass) == "string" and askpass ~= ""
	local alias = ssh.alias(profile)
	local env, askpass_ready = build_env(askpass)
	local argv = build_argv(config, alias, askpass_ready)

	revision += 1
	local entry: TunnelEntry = {
		id = profile.id,
		serial = revision,
		forwards = forward_snapshot(profile),
		name = if type(profile.name) == "string" then profile.name else "",
		target = store.target(profile),
		status = "starting",
		error = "",
		was_active = false,
		outages = 0,
		retry_count = 0,
		pid = nil,
		stopping = false,
		replaced = false,
		child = nil,
		retry_timer = nil,
		config = config,
		argv = argv,
		env = env,
		stderr_lines = {},
		on_change = on_change,
	}
	tunnels[profile.id] = entry
	local final_ok, final_err: string? = true, nil
	ssh.write_changed_files(files, function(w_ok, w_err)
		if tunnels[profile.id] ~= entry or entry.stopping then
			return
		end
		if not w_ok then
			diag.log("tunnel", "prepare write failed", profile.id, tostring(w_err or ""))
			entry.status = "error"
			entry.error = T("ui.extra.prepareTunnel")
			final_ok, final_err = false, entry.error
			revision += 1
			if entry.on_change then pcall(entry.on_change, entry) end
			return
		end
		if tern.runtime.os == "windows" and has_askpass and ssh.helper_exe_path() == nil then
			diag.log("tunnel", "starting", profile.id, entry.target, "compiling_helper=true")
			ssh.ensure_helper(function(help_err)
				if tunnels[profile.id] ~= entry or entry.stopping then
					return
				end
				if help_err then
					diag.log("tunnel", "helper compile failed", profile.id, tostring(help_err))
				end
				local ready_env, ready_askpass = build_env(askpass)
				entry.env = ready_env
				entry.argv = build_argv(config, alias, ready_askpass)
				diag.log("tunnel", "starting", profile.id, entry.target, "askpass=" .. tostring(ready_askpass))
				final_ok, final_err = spawn_entry(entry)
			end)
			return
		end
		diag.log("tunnel", "starting", profile.id, entry.target, "askpass=" .. tostring(askpass_ready))
		final_ok, final_err = spawn_entry(entry)
	end)
	return final_ok, final_err
end

function M.get(id: string): TunnelEntry?
	if type(id) ~= "string" then return nil end
	return tunnels[id]
end

local function sorted_entries(include_errors: boolean): { TunnelEntry }
	local out: { TunnelEntry } = {}
	for _, entry in tunnels do
		if include_errors or entry.status ~= "error" then
			table.insert(out, entry)
		end
	end
	table.sort(out, function(a, b)
		local an = a.name or ""
		local bn = b.name or ""
		if an ~= bn then
			return an < bn
		end
		return a.id < b.id
	end)
	return out
end

function M.list(): { TunnelEntry }
	return sorted_entries(false)
end

function M.widget_entries(): { TunnelEntry }
	return sorted_entries(true)
end

function M.counts(): (number, { [string]: number })
	local total = 0
	local by_id: { [string]: number } = {}
	for id, entry in tunnels do
		if entry.status == "active" or entry.status == "starting" or entry.status == "reconnecting" then
			total += 1
			by_id[id] = (by_id[id] or 0) + 1
		end
	end
	return total, by_id
end

if type(tern) == "table" and tern.on then
	tern.on("locale", function()
		for _, entry in tunnels do translate_diagnostic(entry) end
	end)
	tern.on("unload", function()
		M.stop_all()
	end)
end

return M
