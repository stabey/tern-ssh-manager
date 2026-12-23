-- Non-blocking OpenSSH pre-flight, -vvv troubleshooting, ControlMaster, and key helpers.
local store = require("./store")
local ssh = require("./ssh")
local diag = require("./diag")
local T = require("./i18n").t

local M = {}

export type SshResolved = {
	hostname: string,
	user: string,
	port: number?,
	identityfile: { string },
	proxyjump: string,
	controlpath: string,
}

export type Diagnosis = {
	kind: string,
	summary: string,
	key_path: string?,
	target: string?,
	methods: string?,
}

export type PublicKeyInfo = {
	name: string,
	key_path: string,
	pub_path: string,
	has_private: boolean?,
}

local MAX_TAIL_LINES = 120
local active_jobs: { [any]: { [number]: any } } = {}
local job_seq = 0

local function has_process_api(): boolean
	return type(tern) == "table" and tern.process ~= nil
end

function M.supported(): boolean
	return has_process_api()
end

local function pane_slot(pane: any): any
	return if pane ~= nil then pane else "_global"
end

local function unregister_job(job: any)
	local slot = active_jobs[job.slot]
	if slot then
		slot[job.id] = nil
		if next(slot) == nil then
			active_jobs[job.slot] = nil
		end
	end
end

local function esc_pat(text: string): string
	return (text:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"))
end

local function expand_tilde(path: string): string
	if path == "~" then
		return ssh.home() or path
	end
	if path:sub(1, 2) == "~/" or path:sub(1, 2) == "~\\" then
		local home = ssh.home()
		if home and home ~= "" then
			return home .. path:sub(2)
		end
	end
	return path
end

local function sh_quote(text: string): string
	return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

local function win_quote(text: string): string
	return '"' .. tostring(text):gsub('"', '""') .. '"'
end

local function windows_account(): string
	local user = tern.getenv("USERNAME") or ""
	local domain = tern.getenv("USERDOMAIN") or ""
	if domain ~= "" and user ~= "" then
		return domain .. "\\" .. user
	end
	return user
end

local function split_lines_into(text: string, sink: ((string) -> ())?)
	if not sink or text == "" then
		return
	end
	for raw in (text .. "\n"):gmatch("(.-)\n") do
		local clean = (raw:gsub("\r$", ""))
		if clean ~= "" then
			sink(clean)
		end
	end
end

local function run_supervised(
	pane: any,
	argv: { string },
	opts: { env: { [string]: string }?, cwd: string?, stdin: string?, timeout_ms: number?, split: ("lines" | "chunks")? }?,
	callbacks: ((number, string, string, boolean) -> ()) | {
		on_stdout: ((string) -> ())?,
		on_stderr: ((string) -> ())?,
		on_exit: (number, string, string, boolean) -> (),
	}
)
	local cbs: {
		on_stdout: ((string) -> ())?,
		on_stderr: ((string) -> ())?,
		on_exit: (number, string, string, boolean) -> (),
	} = if type(callbacks) == "function" then { on_exit = callbacks } else callbacks
	if not has_process_api() then
		cbs.on_exit(-1, "", T("ui.diag.processApi"), false)
		return
	end
	job_seq += 1
	local job: any = {
		id = job_seq,
		slot = pane_slot(pane),
		cancelled = false,
		exited = false,
		timed_out = false,
		child = nil,
		timer = nil,
	}
	active_jobs[job.slot] = active_jobs[job.slot] or {}
	active_jobs[job.slot][job.id] = job

	local options = opts or {}
	local timeout_ms = options.timeout_ms or 15000

	if tern.process.spawn ~= nil then
		local stdout_buf: { string } = {}
		local stderr_buf: { string } = {}
		local function handle_out(line: string)
			if job.cancelled or type(line) ~= "string" then
				return
			end
			local clean = (line:gsub("\r$", ""))
			table.insert(stdout_buf, clean)
			if cbs.on_stdout then
				pcall(cbs.on_stdout, clean)
			end
		end
		local function handle_err(line: string)
			if job.cancelled or type(line) ~= "string" then
				return
			end
			local clean = (line:gsub("\r$", ""))
			table.insert(stderr_buf, clean)
			if cbs.on_stderr then
				pcall(cbs.on_stderr, clean)
			end
		end
		local ok_spawn, child_or_err = pcall(tern.process.spawn, argv, {
			cwd = options.cwd,
			env = options.env,
			split = options.split or "lines",
			stdout = handle_out,
			stderr = handle_err,
			exit = function(res: any)
				job.exited = true
				if job.timer then
					pcall(function()
						job.timer:cancel()
					end)
					job.timer = nil
				end
				unregister_job(job)
				if job.cancelled then
					return
				end
				local status = if type(res) == "table" and type(res.status) == "number" then res.status else -1
				local out_str = table.concat(stdout_buf, "\n")
				local err_str = table.concat(stderr_buf, "\n")
				if err_str == "" and type(res) == "table" and type(res.stderr) == "string" then
					err_str = res.stderr
				end
				cbs.on_exit(status, out_str, err_str, job.timed_out == true)
			end,
		})
		if not ok_spawn or not child_or_err then
			unregister_job(job)
			cbs.on_exit(-1, "", tostring(child_or_err or T("ui.diag.spawn")), false)
			return
		end
		if job.exited or job.cancelled then
			return
		end
		local child: any = child_or_err
		job.child = child
		if options.stdin and options.stdin ~= "" then
			pcall(function()
				child:write(options.stdin)
			end)
		end
		pcall(function()
			child:close_stdin()
		end)
		if timeout_ms > 0 and tern.timer then
			job.timer = tern.timer(timeout_ms, function()
				job.timer = nil
				if job.cancelled or job.exited then
					return
				end
				job.timed_out = true
				pcall(function()
					child:kill("terminate")
				end)
			end)
		end
		return
	end

	local ok_run, run_err = pcall(tern.process.run, argv, {
		cwd = options.cwd,
		env = options.env,
		stdin = options.stdin,
		timeout_ms = timeout_ms,
	}, function(res: any)
		job.exited = true
		unregister_job(job)
		if job.cancelled then
			return
		end
		local status = if type(res) == "table" and type(res.status) == "number" then res.status else -1
		local stdout = if type(res) == "table" and type(res.stdout) == "string" then res.stdout else ""
		local stderr = if type(res) == "table" and type(res.stderr) == "string" then res.stderr else ""
		local timed_out = type(res) == "table" and res.timed_out == true
		if cbs.on_stdout then
			split_lines_into(stdout, cbs.on_stdout)
		end
		if cbs.on_stderr then
			split_lines_into(stderr, cbs.on_stderr)
		end
		cbs.on_exit(status, stdout, stderr, timed_out)
	end)
	if not ok_run then
		unregister_job(job)
		cbs.on_exit(-1, "", tostring(run_err or T("ui.diag.run")), false)
	end
end

--- Cancels any running tool process started for `pane`.
function M.cancel(pane: any): boolean
	local slot = active_jobs[pane_slot(pane)]
	if not slot then
		return false
	end
	local snapshot = {}
	for _, job in slot do
		table.insert(snapshot, job)
	end
	active_jobs[pane_slot(pane)] = nil
	local cancelled_any = false
	for _, job in snapshot do
		cancelled_any = true
		job.cancelled = true
		if job.timer then
			pcall(function()
				job.timer:cancel()
			end)
			job.timer = nil
		end
		if job.child then
			pcall(function()
				job.child:kill("terminate")
			end)
			job.child = nil
		end
	end
	return cancelled_any
end

--- Cancels every active supervised tool process across all panes.
function M.stop_all()
	local slots = {}
	for slot in active_jobs do
		table.insert(slots, slot)
	end
	for _, slot in slots do
		M.cancel(if slot == "_global" then nil else slot)
	end
end

--- Redacts internal plugin paths and secret/token environment values from diagnostic lines.
function M.redact_line(line: string): string
	local out = tostring(line or "")
	if type(tern) == "table" and tern.plugin then
		if type(tern.plugin.data) == "string" and tern.plugin.data ~= "" then
			local d1 = tern.plugin.data
			local d2 = d1:gsub("/", "\\")
			out = out:gsub(esc_pat(d1), "<plugin-data>")
			if d2 ~= d1 then
				out = out:gsub(esc_pat(d2), "<plugin-data>")
			end
		end
		if type(tern.plugin.dir) == "string" and tern.plugin.dir ~= "" then
			local p1 = tern.plugin.dir
			local p2 = p1:gsub("/", "\\")
			out = out:gsub(esc_pat(p1), "<plugin-dir>")
			if p2 ~= p1 then
				out = out:gsub(esc_pat(p2), "<plugin-dir>")
			end
		end
	end
	out = out:gsub("(SSH_AUTH_SOCK=)([^%s;\"']+)", "%1<redacted>")
	out = out:gsub("([Aa]uthorization:%s*[Bb]earer%s+)([^%s]+)", "%1<redacted>")
	out = out:gsub("([%w_]*[Tt][Oo][Kk][Ee][Nn]%s*[=:]%s*)([^%s;\"']+)", "%1<redacted>")
	out = out:gsub("([%w_]*[Ss][Ee][Cc][Rr][Ee][Tt]%s*[=:]%s*)([^%s;\"']+)", "%1<redacted>")
	out = out:gsub("([%w_]*[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]%s*[=:]%s*)([^%s;\"']+)", "%1<redacted>")
	return out
end

--- Parses `ssh -G` key/value output into resolved connection parameters.
function M.parse_ssh_g(text: string): SshResolved
	local resolved: SshResolved = {
		hostname = "",
		user = "",
		port = nil,
		identityfile = {},
		proxyjump = "",
		controlpath = "",
	}
	if type(text) ~= "string" or text == "" then
		return resolved
	end
	for raw in (text .. "\n"):gmatch("(.-)\n") do
		local line = store.trim(raw:gsub("\r$", ""))
		if line ~= "" then
			local key, value = line:match("^(%S+)%s+(.*)$")
			if key and value then
				local k = key:lower()
				local v = store.trim(value)
				if k == "hostname" then
					resolved.hostname = v
				elseif k == "user" then
					resolved.user = v
				elseif k == "port" then
					resolved.port = tonumber(v)
				elseif k == "identityfile" then
					if v ~= "" and v ~= "none" then
						table.insert(resolved.identityfile, v)
					end
				elseif k == "proxyjump" then
					resolved.proxyjump = if v == "none" then "" else v
				elseif k == "controlpath" then
					resolved.controlpath = if v == "none" then "" else v
				end
			end
		end
	end
	return resolved
end

--- Classifies a BatchMode SSH probe exit status and output.
function M.classify_probe(status: number, output: string, elapsed_ms: number, timed_out: boolean?): {
	probe_ok: boolean,
	reachable: boolean,
	auth_needed: boolean,
	summary: string,
}
	local ms = math.max(0, math.floor(elapsed_ms + 0.5))
	if status == 0 and not timed_out then
		return {
			probe_ok = true,
			reachable = true,
			auth_needed = false,
			summary = T("ui.diag.probeOk", { ms = ms }),
		}
	end
	local lower = tostring(output or ""):lower()
	if lower:find("permission denied", 1, true)
		or lower:find("authentication failed", 1, true)
		or lower:find("no more authentication methods", 1, true) then
		return {
			probe_ok = false,
			reachable = true,
			auth_needed = true,
			summary = T("ui.diag.probeAuth", { ms = ms }),
		}
	end
	if lower:find("remote host identification has changed", 1, true) then
		return {
			probe_ok = false,
			reachable = false,
			auth_needed = false,
			summary = T("ui.diag.probeChanged", { ms = ms }),
		}
	end
	if lower:find("host key verification failed", 1, true) then
		return {
			probe_ok = false,
			reachable = false,
			auth_needed = false,
			summary = T("ui.diag.probeHostKey", { ms = ms }),
		}
	end
	if lower:find("could not resolve hostname", 1, true)
		or lower:find("name or service not known", 1, true)
		or lower:find("nodename nor servname provided", 1, true)
		or lower:find("temporary failure in name resolution", 1, true)
		or lower:find("no such host is known", 1, true) then
		return {
			probe_ok = false,
			reachable = false,
			auth_needed = false,
			summary = T("ui.diag.probeDns"),
		}
	end
	if lower:find("connection refused", 1, true) then
		return {
			probe_ok = false,
			reachable = false,
			auth_needed = false,
			summary = T("ui.diag.probeRefused", { ms = ms }),
		}
	end
	if timed_out or lower:find("connection timed out", 1, true) or lower:find("operation timed out", 1, true) then
		return {
			probe_ok = false,
			reachable = false,
			auth_needed = false,
			summary = T("ui.diag.probeTimeout", { ms = ms }),
		}
	end
	if lower:find("network is unreachable", 1, true) or lower:find("no route to host", 1, true) then
		return {
			probe_ok = false,
			reachable = false,
			auth_needed = false,
			summary = T("ui.diag.probeNetwork"),
		}
	end
	if lower:find("connection reset", 1, true)
		or lower:find("broken pipe", 1, true)
		or lower:find("closed by remote host", 1, true) then
		return {
			probe_ok = false,
			reachable = false,
			auth_needed = false,
			summary = T("ui.diag.probeClosed", { ms = ms }),
		}
	end
	local first_err = ""
	for raw in (tostring(output or "") .. "\n"):gmatch("(.-)\n") do
		local line = store.trim(raw)
		if line ~= "" then
			first_err = line
			break
		end
	end
	if first_err ~= "" then
		if #first_err > 140 then
			first_err = first_err:sub(1, 137) .. "..."
		end
		return {
			probe_ok = false,
			reachable = false,
			auth_needed = false,
			summary = first_err,
		}
	end
	return {
		probe_ok = false,
		reachable = false,
		auth_needed = false,
		summary = T("ui.diag.probeFailed", { status = status }),
	}
end

local function create_stream_analyzer(profile: any?)
	local analyzer = {
		bad_keys = {} :: { string },
		bad_key_seen = {} :: { [string]: boolean },
		saw_unprotected_key = false,
		hostkey_changed = false,
		hostkey_failed = false,
		dns_failed = false,
		conn_refused = false,
		conn_timed_out = false,
		unreachable = false,
		auth_failed = false,
		auth_methods = nil :: string?,
	}
	local function add_bad_key(path: string?)
		local clean = store.trim(path or "")
		if clean ~= "" and not analyzer.bad_key_seen[clean] then
			analyzer.bad_key_seen[clean] = true
			table.insert(analyzer.bad_keys, clean)
		end
	end
	function analyzer.feed(line: string)
		if type(line) ~= "string" or line == "" then
			return
		end
		local lower = line:lower()
		local perm_path = line:match("[Pp]ermissions%s+%S+%s+for%s+['\"]([^'\"]+)['\"]%s+are%s+too%s+open")
		if perm_path then
			analyzer.saw_unprotected_key = true
			add_bad_key(perm_path)
		end
		local load_path = line:match("[Ll]oad%s+key%s+['\"]([^'\"]+)['\"]:%s*[Bb]ad%s+permissions")
		if load_path then
			analyzer.saw_unprotected_key = true
			add_bad_key(load_path)
		end
		if lower:find("unprotected private key file", 1, true) or lower:find("bad permissions", 1, true) then
			analyzer.saw_unprotected_key = true
		end
		if lower:find("remote host identification has changed", 1, true) then
			analyzer.hostkey_changed = true
		elseif lower:find("host key verification failed", 1, true) then
			analyzer.hostkey_failed = true
		end
		if lower:find("could not resolve hostname", 1, true)
			or lower:find("name or service not known", 1, true)
			or lower:find("nodename nor servname provided", 1, true)
			or lower:find("temporary failure in name resolution", 1, true)
			or lower:find("no such host is known", 1, true) then
			analyzer.dns_failed = true
		end
		if lower:find("connection refused", 1, true) then
			analyzer.conn_refused = true
		end
		if lower:find("connection timed out", 1, true) or lower:find("operation timed out", 1, true) then
			analyzer.conn_timed_out = true
		end
		if lower:find("network is unreachable", 1, true) or lower:find("no route to host", 1, true) then
			analyzer.unreachable = true
		end
		local methods = line:match("[Aa]uthentications that can continue:%s*(.+)$")
		if methods then
			local trimmed = store.trim(methods)
			if trimmed ~= "" then
				analyzer.auth_methods = trimmed
			end
		end
		local denied_methods = line:match("[Pp]ermission denied %(([^)]+)%)")
		if denied_methods then
			local trimmed = store.trim(denied_methods)
			if trimmed ~= "" then
				analyzer.auth_methods = trimmed
			end
		end
		if lower:find("permission denied", 1, true)
			or lower:find("authentication failed", 1, true)
			or lower:find("no more authentication methods", 1, true) then
			analyzer.auth_failed = true
		end
	end
	function analyzer.finish(status: number?, timed_out: boolean?): {
		diagnoses: { Diagnosis },
		actions: { Diagnosis },
		auth_methods: string?,
	}
		local diagnoses: { Diagnosis } = {}
		local actions: { Diagnosis } = {}
		local key_perm_summary = if #analyzer.bad_keys > 0 or analyzer.saw_unprotected_key
			then T(if tern.runtime.os == "windows" then "ui.diag.keyAcl" else "ui.diag.keyMode")
			else ""
		if #analyzer.bad_keys > 0 then
			for _, key_path in analyzer.bad_keys do
				local item: Diagnosis = {
					kind = "chmod_key",
					key_path = key_path,
					summary = key_perm_summary,
				}
				table.insert(diagnoses, item)
				table.insert(actions, item)
			end
		elseif analyzer.saw_unprotected_key then
			local fallback_key = if type(profile) == "table" and type(profile.identity) == "string" and profile.identity ~= ""
				then expand_tilde(profile.identity)
				else ""
			local item: Diagnosis = {
				kind = "chmod_key",
				key_path = fallback_key,
				summary = key_perm_summary,
			}
			table.insert(diagnoses, item)
			table.insert(actions, item)
		end
		if analyzer.hostkey_changed then
			local item: Diagnosis = {
				kind = "reset_hostkey",
				target = ssh.known_host_target(profile),
				summary = T("ui.diag.hostKeyChanged"),
			}
			table.insert(diagnoses, item)
			table.insert(actions, item)
		elseif analyzer.hostkey_failed then
			table.insert(diagnoses, {
				kind = "unknown_hostkey",
				target = ssh.known_host_target(profile),
				summary = T("ui.diag.hostKeyUntrusted"),
			})
		end
		if analyzer.dns_failed then
			table.insert(diagnoses, { kind = "dns", summary = T("ui.diag.dns") })
		end
		if analyzer.conn_refused then
			table.insert(diagnoses, { kind = "refused", summary = T("ui.diag.refused") })
		end
		if timed_out == true or analyzer.conn_timed_out then
			table.insert(diagnoses, { kind = "timeout", summary = T("ui.diag.timeout") })
		end
		if analyzer.unreachable then
			table.insert(diagnoses, { kind = "unreachable", summary = T("ui.diag.unreachable") })
		end
		if analyzer.auth_failed then
			local msg = if analyzer.auth_methods and analyzer.auth_methods ~= ""
				then T("ui.diag.authAccepted", { methods = analyzer.auth_methods })
				else T("ui.diag.authFailed")
			table.insert(diagnoses, {
				kind = "auth",
				methods = analyzer.auth_methods,
				summary = msg,
			})
		elseif analyzer.auth_methods and analyzer.auth_methods ~= "" and status ~= nil and status ~= 0 then
			table.insert(diagnoses, {
				kind = "auth_methods",
				methods = analyzer.auth_methods,
				summary = T("ui.diag.authOffered", { methods = analyzer.auth_methods }),
			})
		end
		if status == 0 and not timed_out and #diagnoses == 0 then
			table.insert(diagnoses, {
				kind = "ok",
				methods = analyzer.auth_methods,
				summary = T("ui.diag.connected"),
			})
		elseif status ~= nil and status ~= 0 and #diagnoses == 0 then
			table.insert(diagnoses, {
				kind = "error",
				summary = T("ui.diag.troubleshootExit", { status = status }),
			})
		end
		return {
			diagnoses = diagnoses,
			actions = actions,
			auth_methods = analyzer.auth_methods,
		}
	end
	return analyzer
end

--- Analyzes `ssh -vvv` output lines into structured diagnoses and recovery actions.
function M.analyze_troubleshoot(lines: { string }, profile: any?, status: number?, timed_out: boolean?): {
	diagnoses: { Diagnosis },
	actions: { Diagnosis },
	auth_methods: string?,
}
	local analyzer = create_stream_analyzer(profile)
	for _, line in lines or {} do
		analyzer.feed(line)
	end
	return analyzer.finish(status, timed_out)
end

local function ssh_base_env(): { [string]: string }
	local env: { [string]: string } = { LC_ALL = "C" }
	if tern.runtime.os ~= "windows" then
		env.SHELL = "/bin/sh"
	end
	return env
end

--- Runs `ssh -G` to inspect resolved options and a timed `BatchMode=yes` probe.
function M.inspect_and_probe(pane: any, profile: any, book: any, on_done: (res: any) -> ())
	if type(profile) ~= "table" then
		local msg = T("ui.diag.noProfile")
		on_done({ ok = false, error = msg, summary = msg })
		return
	end
	local config, _argv, err = ssh.prepare(profile, book, "shell")
	if err or not config then
		local msg = err or T("ui.diag.prepareConfig")
		on_done({ ok = false, error = msg, summary = msg })
		return
	end
	local id_set = type(profile.identity) == "string" and profile.identity ~= ""
	local id_path = if id_set then expand_tilde(profile.identity) else nil
	local id_exists: boolean? = nil
	if id_path then
		local ok_ex, exists = pcall(tern.fs.exists, id_path)
		id_exists = ok_ex and exists == true
	end

	local alias = ssh.alias(profile)
	diag.log("tools", "inspect_and_probe", profile.id, alias)
	run_supervised(pane, { "ssh", "-F", config, "-G", alias }, {
		timeout_ms = 10000,
		env = ssh_base_env(),
	}, function(g_status, g_stdout, g_stderr, g_timed_out)
		if g_timed_out or g_status ~= 0 then
			local g_msg = if g_timed_out
				then T("ui.diag.commandTimeout", { command = "ssh -G" })
				elseif g_stderr ~= "" then g_stderr
				else T("ui.diag.configExit", { status = g_status })
			on_done({
				ok = false,
				error = g_msg,
				summary = g_msg,
				identity_set = id_set,
				identity_path = id_path,
				identity_exists = id_exists,
			})
			return
		end
		local resolved = M.parse_ssh_g(g_stdout)
		if resolved.proxyjump == "" then
			local jump_spec = ssh.jump_spec(profile, book)
			if type(jump_spec) == "string" and jump_spec ~= "" and jump_spec:lower() ~= "none" then
				resolved.proxyjump = jump_spec
			end
		end
		local probe_argv = {
			"ssh",
			"-F",
			config,
			"-o",
			"BatchMode=yes",
			"-o",
			"ConnectTimeout=5",
		}
		if type(profile.remoteCommand) == "string" and profile.remoteCommand ~= "" then
			table.insert(probe_argv, "-o")
			table.insert(probe_argv, "RemoteCommand=none")
			table.insert(probe_argv, "-o")
			table.insert(probe_argv, "RequestTTY=no")
		end
		table.insert(probe_argv, alias)
		table.insert(probe_argv, "exit")

		local started_ms = tern.now()
		run_supervised(pane, probe_argv, {
			timeout_ms = 12000,
			env = ssh_base_env(),
		}, function(p_status, p_stdout, p_stderr, p_timed_out)
			local elapsed_ms = tern.now() - started_ms
			local combined = if p_stderr ~= "" then p_stderr else p_stdout
			local classified = M.classify_probe(p_status, combined, elapsed_ms, p_timed_out)
			on_done({
				ok = true,
				resolved = resolved,
				identity_set = id_set,
				identity_path = id_path,
				identity_exists = id_exists,
				probe_ok = classified.probe_ok,
				reachable = classified.reachable,
				auth_needed = classified.auth_needed,
				probe_status = p_status,
				latency_ms = math.max(0, math.floor(elapsed_ms + 0.5)),
				summary = classified.summary,
				probe_detail = store.trim(M.redact_line(combined)),
			})
		end)
	end)
end

--- Streams `ssh -vvv` diagnostics, retains up to 120 redacted tail lines, and detects recovery actions.
function M.troubleshoot(
	pane: any,
	profile: any,
	book: any,
	on_line: ((line: string, tail: { string }) -> ())?,
	on_done: (res: any) -> ()
)
	if type(profile) ~= "table" then
		on_done({ ok = false, lines = {}, text = "", diagnoses = {}, actions = {}, error = T("ui.diag.noProfile") })
		return
	end
	local config, _argv, err = ssh.prepare(profile, book, "shell")
	if err or not config then
		local msg = err or T("ui.diag.prepareConfig")
		on_done({ ok = false, lines = {}, text = "", diagnoses = {}, actions = {}, error = msg })
		return
	end
	local tail_lines: { string } = {}
	local analyzer = create_stream_analyzer(profile)
	local function push_line(raw_line: string)
		analyzer.feed(raw_line)
		local safe = M.redact_line(raw_line)
		table.insert(tail_lines, safe)
		if #tail_lines > MAX_TAIL_LINES then
			table.remove(tail_lines, 1)
		end
		if on_line then
			pcall(on_line, safe, tail_lines)
		end
	end

	local argv = {
		"ssh",
		"-vvv",
		"-F",
		config,
		"-o",
		"BatchMode=yes",
		"-o",
		"ConnectTimeout=8",
	}
	if type(profile.remoteCommand) == "string" and profile.remoteCommand ~= "" then
		table.insert(argv, "-o")
		table.insert(argv, "RemoteCommand=none")
		table.insert(argv, "-o")
		table.insert(argv, "RequestTTY=no")
	end
	table.insert(argv, ssh.alias(profile))
	table.insert(argv, "exit")

	diag.log("tools", "troubleshoot", profile.id, ssh.alias(profile))
	run_supervised(pane, argv, {
		split = "lines",
		timeout_ms = 20000,
		env = ssh_base_env(),
	}, {
		on_stdout = push_line,
		on_stderr = push_line,
		on_exit = function(status, _stdout, _stderr, timed_out)
			local analysis = analyzer.finish(status, timed_out)
			on_done({
				ok = status == 0 and not timed_out,
				status = status,
				timed_out = timed_out,
				lines = tail_lines,
				text = table.concat(tail_lines, "\n"),
				diagnoses = analysis.diagnoses,
				actions = analysis.actions,
				auth_methods = analysis.auth_methods,
			})
		end,
	})
end

--- Runs `chmod 600 <path>` on Unix or `icacls` on Windows to repair overly permissive private key permissions.
function M.fix_key_mode(path: string, on_done: (res: any) -> ())
	if type(path) ~= "string" or path == "" or path:find("[%z\r\n]") then
		on_done({ ok = false, error = T("ui.diag.keyPath") })
		return
	end
	if tern.runtime.os == "windows" then
		local expanded = (expand_tilde(path):gsub("/", "\\"))
		local account = windows_account()
		if account == "" then
			on_done({ ok = false, path = expanded, error = T("ui.diag.windowsAccount") })
			return
		end
		diag.log("tools", "fix_key_mode", expanded, account)
		run_supervised(nil, { "icacls", expanded, "/inheritance:r", "/grant:r", account .. ":F" }, { timeout_ms = 5000 }, function(status, stdout, stderr, timed_out)
			if status == 0 and not timed_out then
				on_done({
					ok = true,
					status = status,
					path = expanded,
					message = T("ui.diag.restrictedAcl", { account = account, path = expanded }),
				})
			else
				local detail = store.trim(if stderr ~= "" then stderr else stdout)
				on_done({
					ok = false,
					status = status,
					path = expanded,
					error = if timed_out then T("ui.diag.commandTimeout", { command = "icacls" }) elseif detail ~= "" then detail else T("ui.diag.commandFailed", { command = "icacls" }),
				})
			end
		end)
		return
	end
	local expanded = expand_tilde(path)
	diag.log("tools", "fix_key_mode", expanded)
	run_supervised(nil, { "chmod", "600", expanded }, { timeout_ms = 5000 }, function(status, _stdout, stderr, timed_out)
		if status == 0 and not timed_out then
			on_done({
				ok = true,
				status = status,
				path = expanded,
				message = T("ui.diag.updatedMode", { path = expanded }),
			})
		else
			on_done({
				ok = false,
				status = status,
				path = expanded,
				error = if timed_out then T("ui.diag.commandTimeout", { command = "chmod" }) elseif stderr ~= "" then store.trim(stderr) else T("ui.diag.commandFailed", { command = "chmod 600" }),
			})
		end
	end)
end

--- Runs `ssh-keygen -R <known_host_target>` to remove a changed host key entry.
function M.reset_hostkey(profile: any, on_done: (res: any) -> ())
	local target = ssh.known_host_target(profile)
	if target == "" or target:find("[%z\r\n]") then
		on_done({ ok = false, error = T("ui.diag.badHostKeyTarget") })
		return
	end
	diag.log("tools", "reset_hostkey", target)
	run_supervised(nil, { "ssh-keygen", "-R", target }, {
		timeout_ms = 5000,
		env = { LC_ALL = "C" },
	}, function(status, stdout, stderr, timed_out)
		local detail = store.trim(if stderr ~= "" then stderr else stdout)
		if status == 0 and not timed_out then
			on_done({
				ok = true,
				status = status,
				target = target,
				message = T("ui.diag.removedHost", { target = target }),
				detail = detail,
			})
		else
			on_done({
				ok = false,
				status = status,
				target = target,
				error = if timed_out then T("ui.diag.commandTimeout", { command = "ssh-keygen -R" }) elseif detail ~= "" then detail else T("ui.diag.commandFailed", { command = "ssh-keygen -R" }),
			})
		end
	end)
end

local function control_cmd(profile: any, book: any, op: "check" | "exit", on_done: (res: any) -> ())
	if type(profile) ~= "table" or profile.multiplex ~= true then
		on_done({
			ok = false,
			supported = false,
			active = false,
			summary = T("ui.diag.cmDisabled"),
		})
		return
	end
	local is_win = tern.runtime.os == "windows"
	local argv: { string }
	local env: { [string]: string }? = nil
	if is_win then
		if not ssh.win_mux_eligible(profile, book, "shell") then
			on_done({
				ok = false,
				supported = false,
				active = false,
				summary = T("ui.diag.cmWindows"),
			})
			return
		end
		local config, _argv, err = ssh.prepare(profile, book, "shell")
		if err or not config then
			on_done({ ok = false, supported = true, active = false, error = err, summary = err or T("ui.diag.prepareConfig") })
			return
		end
		local mux_exe, mux_spec_win = ssh.win_mux_launch(profile, book, "shell")
		if not mux_exe or not mux_spec_win then
			on_done({
				ok = false,
				supported = false,
				active = false,
				summary = T("ui.diag.cmFiles"),
			})
			return
		end
		diag.log("tools", "control", op, profile.id, "win-mux")
		argv = { mux_exe, op, "--spec", mux_spec_win }
	else
		if not ssh.control_path() then
			on_done({
				ok = false,
				supported = false,
				active = false,
				summary = T("ui.diag.cmPath"),
			})
			return
		end
		local config, _argv, err = ssh.prepare(profile, book, "shell")
		if err or not config then
			on_done({ ok = false, supported = true, active = false, error = err, summary = err or T("ui.diag.prepareConfig") })
			return
		end
		diag.log("tools", "control", op, profile.id)
		argv = { "ssh", "-F", config, "-O", op, ssh.alias(profile) }
		env = ssh_base_env()
	end
	run_supervised(nil, argv, {
		timeout_ms = 5000,
		env = env,
	}, function(status, stdout, stderr, timed_out)
		local out_s = store.trim(stdout or "")
		local err_s = store.trim(stderr or "")
		local combined = if out_s ~= "" and err_s ~= "" then (err_s .. "\n" .. out_s) elseif err_s ~= "" then err_s else out_s
		local pid = tonumber(combined:match("pid=(%d+)"))
		local sessions = tonumber(combined:match("sessions=(%d+)"))
		if op == "check" then
			if timed_out then
				on_done({ ok = false, supported = true, active = false, summary = T("ui.diag.cmCheckTimeout") })
			elseif status == 0 then
				local detail_parts = {}
				if pid then table.insert(detail_parts, T("ui.diag.cmPid", { pid = pid })) end
				if sessions then table.insert(detail_parts, T("ui.diag.cmSessions", { n = sessions })) end
				on_done({
					ok = true,
					supported = true,
					active = true,
					pid = pid,
					sessions = sessions,
					summary = if #detail_parts > 0 then T("ui.diag.cmDetails", { details = table.concat(detail_parts, ", ") }) else T("ui.diag.cmActive"),
					detail = combined,
				})
			else
				on_done({
					ok = true,
					supported = true,
					active = false,
					pid = nil,
					summary = if is_win then T("ui.diag.cmInactive") else T("ui.diag.cmNoSocket"),
					detail = combined,
				})
			end
			return
		end
		if status == 0 and not timed_out then
			on_done({
				ok = true,
				supported = true,
				active = false,
				summary = T("ui.diag.cmClosed"),
				detail = combined,
			})
		else
			on_done({
				ok = false,
				supported = true,
				active = false,
				summary = if timed_out then T("ui.diag.cmCloseTimeout") elseif combined ~= "" then combined else T("ui.diag.cmNone"),
				detail = combined,
			})
		end
	end)
end

--- Checks whether a ControlMaster socket is currently running for `profile`.
function M.control_status(profile: any, book: any, on_done: (res: any) -> ())
	control_cmd(profile, book, "check", on_done)
end

--- Sends `-O exit` to close an active ControlMaster socket for `profile`.
function M.control_exit(profile: any, book: any, on_done: (res: any) -> ())
	control_cmd(profile, book, "exit", on_done)
end

--- Scans `ssh.home() .. '/.ssh/*.pub'` and returns discovered SSH public/private key pairs.
function M.list_public_keys(): { PublicKeyInfo }
	local home = ssh.home()
	if not home or home == "" then
		return {}
	end
	local is_win = tern.runtime.os == "windows"
	local sep = if is_win then "\\" else "/"
	local ssh_dir = home .. "/.ssh"
	if is_win then
		ssh_dir = (ssh_dir:gsub("/", "\\"))
	end
	local ok_ex, dir_exists = pcall(tern.fs.exists, ssh_dir)
	if not ok_ex or not dir_exists then
		return {}
	end
	local ok_list, names = pcall(tern.fs.list, ssh_dir)
	if not ok_list or type(names) ~= "table" then
		return {}
	end
	local out: { PublicKeyInfo } = {}
	for _, fname in names do
		if type(fname) == "string" and fname:match("%.pub$") then
			local base = fname:sub(1, -5)
			if base ~= "" and not base:find("[/\\]") and not base:match("%-cert$") then
				local pub_path = ssh_dir .. sep .. fname
				local key_path = ssh_dir .. sep .. base
				local ok_priv, priv_exists = pcall(tern.fs.exists, key_path)
				table.insert(out, {
					name = base,
					key_path = key_path,
					pub_path = pub_path,
					has_private = ok_priv and priv_exists == true,
				})
			end
		end
	end
	table.sort(out, function(a, b)
		return a.name < b.name
	end)
	return out
end

--- Generates `~/.ssh/id_ed25519` with `ssh-keygen` if it does not already exist.
function M.generate_ed25519(on_done: (res: any) -> ())
	local home = ssh.home()
	if not home or home == "" then
		on_done({ ok = false, error = T("ui.diag.noHome") })
		return
	end
	local is_win = tern.runtime.os == "windows"
	local ssh_dir = home .. "/.ssh"
	local key_path = ssh_dir .. "/id_ed25519"
	local pub_path = key_path .. ".pub"
	if is_win then
		ssh_dir = (ssh_dir:gsub("/", "\\"))
		key_path = (key_path:gsub("/", "\\"))
		pub_path = (pub_path:gsub("/", "\\"))
	end
	if tern.fs.exists(key_path) or tern.fs.exists(pub_path) then
		on_done({
			ok = false,
			already_exists = true,
			key_path = key_path,
			pub_path = pub_path,
			error = T("ui.diag.keyExists", { path = key_path }),
		})
		return
	end
	local created_dir = false
	if not tern.fs.exists(ssh_dir) then
		local ok_mk, mk_err = pcall(tern.fs.mkdir, ssh_dir)
		if not ok_mk then
			on_done({ ok = false, error = T("ui.diag.createDir", { error = tostring(mk_err) }) })
			return
		end
		created_dir = true
	end
	local function run_keygen()
		diag.log("tools", "generate_ed25519", key_path)
		run_supervised(nil, { "ssh-keygen", "-t", "ed25519", "-N", "", "-f", key_path }, {
			timeout_ms = 10000,
			env = { LC_ALL = "C" },
		}, function(status, _stdout, stderr, timed_out)
			if status == 0 and not timed_out and tern.fs.exists(pub_path) then
				on_done({
					ok = true,
					status = status,
					key_path = key_path,
					pub_path = pub_path,
					message = T("ui.diag.generated", { path = key_path }),
				})
			else
				on_done({
					ok = false,
					status = status,
					key_path = key_path,
					pub_path = pub_path,
					error = if timed_out then T("ui.diag.commandTimeout", { command = "ssh-keygen" }) elseif stderr ~= "" then store.trim(stderr) else T("ui.diag.commandFailed", { command = "ssh-keygen" }),
				})
			end
		end)
	end
	if created_dir then
		if is_win then
			local account = windows_account()
			if account ~= "" then
				run_supervised(nil, { "icacls", ssh_dir, "/inheritance:r", "/grant:r", account .. ":(OI)(CI)F" }, { timeout_ms = 5000 }, function()
					run_keygen()
				end)
				return
			end
		else
			run_supervised(nil, { "chmod", "700", ssh_dir }, { timeout_ms = 5000 }, function()
				run_keygen()
			end)
			return
		end
	end
	run_keygen()
end

local function build_deploy_env(askpass: string?): ({ [string]: string }, boolean)
	local env = ssh_base_env()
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
		env.SSH_ASKPASS = helper_exe
		env.SSH_ASKPASS_REQUIRE = "force"
		env.DISPLAY = tern.getenv("DISPLAY") or "1"
		env.SSH_MANAGER_ASKPASS = askpass:gsub("/", "\\")
		env.SSH_MANAGER_ASKPASS_DIR = (tern.plugin.data .. "/askpass"):gsub("/", "\\")
		return env, true
	end
	env.SSH_ASKPASS = askpass
	env.SSH_ASKPASS_REQUIRE = "force"
	env.DISPLAY = tern.getenv("DISPLAY") or ":0"
	return env, true
end

local REMOTE_DEPLOY_SH = "sh -c '"
	.. 'umask 077 && mkdir -p ~/.ssh && chmod 700 ~/.ssh && IFS= read -r key && key=$(printf "%s" "$key" | tr -d "\\r") && [ -n "$key" ] && '
	.. 'touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && '
	.. 'if grep -qxF -- "$key" ~/.ssh/authorized_keys; then echo __TSM_KEY_EXISTS__; '
	.. 'else [ -s ~/.ssh/authorized_keys ] && [ -n "$(tail -c 1 ~/.ssh/authorized_keys 2>/dev/null || true)" ] && printf "\\n" >> ~/.ssh/authorized_keys; '
	.. 'printf "%s\\n" "$key" >> ~/.ssh/authorized_keys && echo __TSM_KEY_ADDED__; fi'
	.. "'"

local function build_copy_cmd(pub_path: string, pub_line: string, config: string, alias: string, has_remote_cmd: boolean): string
	local remote_opts = if has_remote_cmd then " -o RemoteCommand=none -o RequestTTY=no" else ""
	if tern.runtime.os == "windows" then
		local win_cfg = config:gsub("/", "\\")
		local trimmed = store.trim(pub_line)
		local key_type, key_b64, comment = trimmed:match("^(%S+)%s+([A-Za-z0-9+/=]+)%s*(.*)$")
		local safe_comment = store.trim(((comment or ""):gsub("[^%w%._@%-+=:/ ]", ""):gsub("%s+", " ")))
		local safe_key = if key_type and key_b64
			then (key_type:gsub("[^%w%-]", "") .. " " .. key_b64 .. (if safe_comment ~= "" then (" " .. safe_comment) else ""))
			else store.trim((trimmed:gsub("[^%w%._@%-+=:/ ]", ""):gsub("%s+", " ")))
		local remote = '"umask 077; mkdir -p ~/.ssh; chmod 700 ~/.ssh; touch ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys; grep -qxF \''
			.. safe_key
			.. "' ~/.ssh/authorized_keys || printf '%s\\n' '"
			.. safe_key
			.. "' >> ~/.ssh/authorized_keys\""
		return "ssh -F " .. win_quote(win_cfg) .. remote_opts .. " " .. alias .. " " .. remote
	end
	return "cat " .. sh_quote(pub_path) .. " | ssh -F " .. sh_quote(config) .. remote_opts .. " " .. alias .. " " .. REMOTE_DEPLOY_SH
end

--- Reads a single-line public key and deploys it idempotently to `~/.ssh/authorized_keys`.
function M.deploy_public_key(pane: any, profile: any, book: any, pub_path: string, askpass: string?, on_done: (res: any) -> ())
	if type(profile) ~= "table" then
		on_done({ ok = false, error = T("ui.diag.noProfile") })
		return
	end
	if type(pub_path) ~= "string" or pub_path == "" or pub_path:find("[%z\r\n]") then
		on_done({ ok = false, error = T("ui.diag.publicPath") })
		return
	end
	local expanded = expand_tilde(pub_path)
	local rok, raw = pcall(tern.fs.read, expanded, 16384)
	if not rok or type(raw) ~= "string" then
		on_done({ ok = false, error = T("ui.diag.readPublic", { path = expanded }) })
		return
	end
	local pub_line = store.trim(raw)
	if pub_line == "" or pub_line:find("[%c%z]") then
		on_done({ ok = false, error = T("ui.diag.publicLine") })
		return
	end
	local valid_prefix = pub_line:match("^ssh%-[%w%-]+%s+[A-Za-z0-9+/=]+")
		or pub_line:match("^ecdsa%-[%w%-]+%s+[A-Za-z0-9+/=]+")
		or pub_line:match("^sk%-ssh%-[%w%-]+%s+[A-Za-z0-9+/=]+")
		or pub_line:match("^sk%-ecdsa%-[%w%-]+%s+[A-Za-z0-9+/=]+")
	if not valid_prefix then
		on_done({ ok = false, error = T("ui.diag.publicFormat") })
		return
	end
	local config, _argv, err = ssh.prepare(profile, book, "shell")
	if err or not config then
		on_done({ ok = false, error = err or T("ui.diag.prepareConfig") })
		return
	end

	local alias = ssh.alias(profile)
	local has_remote_cmd = type(profile.remoteCommand) == "string" and profile.remoteCommand ~= ""
	local copy_cmd = build_copy_cmd(expanded, pub_line, config, alias, has_remote_cmd)

	local function start_deploy()
		local env, has_askpass = build_deploy_env(askpass)

		local argv = { "ssh", "-F", config }
		if not has_askpass then
			table.insert(argv, "-o")
			table.insert(argv, "BatchMode=yes")
		end
		table.insert(argv, "-o")
		table.insert(argv, "ConnectTimeout=8")
		if has_remote_cmd then
			table.insert(argv, "-o")
			table.insert(argv, "RemoteCommand=none")
			table.insert(argv, "-o")
			table.insert(argv, "RequestTTY=no")
		end
		table.insert(argv, alias)
		table.insert(argv, REMOTE_DEPLOY_SH)

		diag.log("tools", "deploy_public_key", profile.id, expanded, "askpass=" .. tostring(has_askpass))
		run_supervised(pane, argv, {
			stdin = pub_line .. "\n",
			timeout_ms = 20000,
			env = env,
		}, function(status, stdout, stderr, timed_out)
			if status == 0 and not timed_out then
				local exists_already = stdout:find("__TSM_KEY_EXISTS__", 1, true) ~= nil
				on_done({
					ok = true,
					already_installed = exists_already,
					message = if exists_already
						then T("ui.diag.installed", { target = store.target(profile) })
						else T("ui.diag.deployed", { target = store.target(profile) }),
				})
				return
			end
			local combined = if stderr ~= "" then stderr else stdout
			local lower = combined:lower()
			local needs_interactive = not has_askpass
				and (
					lower:find("permission denied", 1, true) ~= nil
					or lower:find("authentication failed", 1, true) ~= nil
					or lower:find("no more authentication methods", 1, true) ~= nil
					or lower:find("host key verification failed", 1, true) ~= nil
				)
			local classified = M.classify_probe(status, combined, 0, timed_out)
			on_done({
				ok = false,
				needs_interactive = needs_interactive,
				copy_cmd = copy_cmd,
				error = if needs_interactive
					then T("ui.diag.interactiveDeploy")
					else classified.summary,
				detail = store.trim(M.redact_line(combined)),
			})
		end)
	end

	if tern.runtime.os == "windows" and type(askpass) == "string" and askpass ~= "" and ssh.helper_exe_path() == nil then
		job_seq += 1
		local prep_job: any = {
			id = job_seq,
			slot = pane_slot(pane),
			cancelled = false,
			exited = false,
			timed_out = false,
			child = nil,
			timer = nil,
		}
		active_jobs[prep_job.slot] = active_jobs[prep_job.slot] or {}
		active_jobs[prep_job.slot][prep_job.id] = prep_job
		ssh.ensure_helper(function(_err)
			prep_job.exited = true
			unregister_job(prep_job)
			if prep_job.cancelled then
				return
			end
			start_deploy()
		end)
		return
	end
	start_deploy()
end

return M
