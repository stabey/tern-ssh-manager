-- Persistent Python SFTP backend discovery and process supervision (--stdio with --session/run fallback).
local T = require("./i18n").t
local diag = require("./diag")
local fs_compat = require("./fs_compat")
local ssh = require("./ssh")
local store = require("./store")

local M = {}

-- Backstop above the backend's 86400s max idle/dialog timeout so long transfers can finish.
local PROCESS_TIMEOUT = 87000000

-- Which Python runs sftp.py is probed, not assumed. On Windows `python` and
-- `python3` are often Microsoft Store stubs (exit 9009) while python.org
-- installs `py`; Homebrew's python3 may lack Tk. The first candidate with
-- Python 3.8+ and tkinter wins; one without Tk is kept as a last resort so
-- sftp.py can name the missing package. $SSH_MANAGER_PYTHON is probed too.
local CANDIDATES = if tern.runtime.os == "windows"
	then { { "py", "-3" }, { "python" }, { "python3" } }
	elseif tern.runtime.os == "macos" then { { "/opt/homebrew/bin/python3" }, { "/usr/local/bin/python3" }, { "python3" }, { "/usr/bin/python3" }, { "python" } }
	else { { "python3" }, { "python" } }
local PROBE = "import os, sys\nif sys.version_info < (3, 8): sys.exit(3)\nif sys.platform == 'darwin' and os.path.exists('/usr/bin/osascript'): sys.exit(0)\ntry:\n import tkinter, _tkinter\nexcept Exception: sys.exit(4)\n"
local NO_TK = 4

local interpreter: { string } | false | nil = nil
local cached_override: string? = nil
local waiting: { ({ string } | false) -> () }? = nil
local active_sessions: { [any]: boolean } = {}
local active_edits: { [number]: { [string]: any } } = {}
local mailbox_serial = 0

export type RequestOpts = {
	op: string,
	path: string,
	raw: string?,
	name: string?,
	["local"]: string?,
	headless: boolean?,
	overwrite: boolean?,
	expected_mtime: number?,
	expected_size: number?,
	mode_hint: string?,
	is_live: (() -> boolean)?,
}

export type EditWatchOpts = {
	pane: number,
	cx: any,
	name: string,
	remote_path: string,
	remote_raw: string?,
	local_path: string,
	remote_mtime: number?,
	remote_size: number?,
	is_live: () -> boolean,
	is_busy: () -> boolean,
	on_save_needed: (watcher: any, current_hash: string, from_exit: boolean) -> (),
}

--- Discovers a usable Python 3.8+ interpreter, probing `$SSH_MANAGER_PYTHON` first when set.
function M.with_python(done: (found: { string } | false) -> ())
	local override = tern.getenv("SSH_MANAGER_PYTHON")
	local norm_override = if type(override) == "string" and override ~= "" then override else nil
	if interpreter and cached_override == norm_override then
		done(interpreter)
		return
	end
	if waiting then
		table.insert(waiting, done)
		return
	end
	waiting = { done }
	local function settle(found: { string } | false)
		diag.log("sftp", "python:", if found then table.concat(found, " ") else "none usable")
		interpreter = found
		cached_override = norm_override
		local queue = waiting
		waiting = nil
		if queue then
			for _, fn in queue do
				fn(found)
			end
		end
	end
	local candidates: { { string } } = {}
	if norm_override then
		table.insert(candidates, { norm_override })
	end
	for _, candidate in CANDIDATES do
		table.insert(candidates, candidate)
	end
	local partial: { string }? = nil
	local function try(index: number)
		local candidate = candidates[index]
		if not candidate then
			settle(partial or false)
			return
		end
		local argv = table.clone(candidate)
		table.insert(argv, "-I")
		table.insert(argv, "-c")
		table.insert(argv, PROBE)
		local ok = pcall(tern.process.run, argv, { timeout_ms = 10000 }, function(result: any)
			diag.log("sftp", "probe", candidate[1], "exit", result.status)
			if result.status == 0 then
				settle(candidate)
				return
			end
			if result.status == NO_TK and not partial then
				partial = candidate
			end
			try(index + 1)
		end)
		if not ok then
			try(index + 1)
		end
	end
	try(1)
end

local function close_session_record(session: any)
	if not session then
		return
	end
	active_sessions[session] = nil
	if session.state and session.state.session == session then
		session.state.session = nil
	end
	session.closed = true
	session.inflight = nil
	session.pending_queue = {}
	if session.mode == "stdio" and session.child then
		pcall(function()
			session.child:close_stdin()
		end)
		pcall(function()
			session.child:kill("terminate")
		end)
	elseif session.mode == "mailbox" then
		if session.timer then
			pcall(function()
				session.timer:cancel()
			end)
		end
		session.done = nil
		pcall(tern.fs.write, session.folder .. "/close", "")
	end
end

--- Cancels any active session/transfer on `state`, terminating the supervised child.
function M.cancel(state: any): boolean
	local session = if state then state.session else nil
	if not session then
		return false
	end
	active_sessions[session] = nil
	state.session = nil
	session.closed = true
	session.cancelled = true
	session.inflight = nil
	session.pending_queue = {}
	if session.mode == "stdio" and session.child then
		pcall(function()
			session.child:close_stdin()
		end)
		pcall(function()
			session.child:kill("terminate")
		end)
		return true
	elseif session.mode == "mailbox" then
		if session.timer then
			pcall(function()
				session.timer:cancel()
			end)
		end
		session.done = nil
		pcall(tern.fs.write, session.folder .. "/close", "")
		return true
	end
	return false
end

--- Stops any persistent backend session associated with `state`.
function M.stop(state: any)
	if state and state.session then
		close_session_record(state.session)
	end
end

--- Stops all active supervised SFTP backend sessions across all panes.
function M.stop_all()
	local snapshot = {}
	for session in active_sessions do
		table.insert(snapshot, session)
	end
	for _, session in snapshot do
		close_session_record(session)
	end
end

--- Returns a lookup set of active mailbox folder basenames for startup GC.
function M.active_mailbox_folders(): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for session in active_sessions do
		if type(session) == "table" and session.mode == "mailbox" and type(session.folder) == "string" then
			local base = session.folder:match("([^/\\]+)$")
			if base and base ~= "" then
				out[base] = true
			end
		end
	end
	return out
end

local function flush_queue(session: any)
	if session.closed or session.exited or not session.ready or not session.child or session.inflight ~= nil then
		return
	end
	local req_entry = table.remove(session.pending_queue, 1)
	if not req_entry then
		return
	end
	session.sequence += 1
	local ident = session.sequence
	local payload: { [string]: any } = {
		locale = tern.i18n.locale(),
		id = ident,
		op = req_entry.op,
		path = req_entry.path,
	}
	if req_entry.raw and req_entry.raw ~= "" then
		payload.raw = req_entry.raw
	end
	if req_entry.name and req_entry.name ~= "" then
		payload.name = req_entry.name
	end
	if req_entry["local"] and req_entry["local"] ~= "" then
		payload["local"] = req_entry["local"]
	end
	if req_entry.overwrite then
		payload.overwrite = true
	end
	if req_entry.headless then
		payload.headless = true
	end
	if req_entry.expected_mtime ~= nil then
		payload.expected_mtime = req_entry.expected_mtime
	end
	if req_entry.expected_size ~= nil then
		payload.expected_size = req_entry.expected_size
	end
	if req_entry.mode_hint and req_entry.mode_hint ~= "" then
		payload.mode_hint = req_entry.mode_hint
	end
	local ok_enc, encoded = pcall(tern.json.encode, payload)
	if not ok_enc or type(encoded) ~= "string" then
		req_entry.done({ ok = false, error = T("ui.files.encodeRequest") }, { status = 0 })
		flush_queue(session)
		return
	end
	session.inflight = {
		id = ident,
		op = req_entry.op,
		done = req_entry.done,
		on_progress = req_entry.on_progress,
	}
	local ok_write, write_err = pcall(function()
		session.child:write(encoded .. "\n")
	end)
	if not ok_write then
		diag.log("sftp", "stdio write failed", tostring(write_err))
		local inflight = session.inflight
		local queued = session.pending_queue
		close_session_record(session)
		local meta = { status = 1, stderr = session.stderr_tail }
		if inflight and inflight.done then
			inflight.done(nil, meta)
		end
		for _, item in queued do
			if item.done then
				item.done(nil, meta)
			end
		end
	end
end

local function append_mux_args(argv: { string }, state: any)
	if tern.runtime.os ~= "windows" or type(state) ~= "table" or type(state.args) ~= "table" then
		return
	end
	local alias = state.args[4] or ""
	if type(alias) ~= "string" or not alias:match("^h%w+$") then
		return
	end
	local profile, book = store.resolve(alias:sub(2))
	local mux_bin, mux_spec = ssh.win_mux_launch(profile, book, "sftp")
	if mux_bin and mux_spec then
		table.insert(argv, "--mux-bin")
		table.insert(argv, mux_bin)
		table.insert(argv, "--mux-spec")
		table.insert(argv, mux_spec)
	end
end

local function stdio_run(state: any, python: { string }, opts: RequestOpts, done: (any, any) -> (), on_progress: ((any) -> ())?)
	local session = state.session
	if session and (session.closed or session.exited or session.mode ~= "stdio") then
		close_session_record(session)
		session = nil
	end
	local req_entry = {
		op = opts.op,
		path = opts.path,
		raw = opts.raw,
		name = opts.name,
		["local"] = opts["local"],
		overwrite = opts.overwrite == true,
		headless = opts.headless == true,
		expected_mtime = opts.expected_mtime,
		expected_size = opts.expected_size,
		mode_hint = opts.mode_hint,
		done = done,
		on_progress = on_progress,
	}
	if session then
		table.insert(session.pending_queue, req_entry)
		flush_queue(session)
		return
	end
	local new_session: any = {
		mode = "stdio",
		state = state,
		child = nil,
		ready = false,
		closed = false,
		cancelled = false,
		exited = false,
		sequence = 0,
		pending_queue = { req_entry },
		inflight = nil,
		stderr_tail = "",
		startup_result = nil,
	}
	state.session = new_session
	active_sessions[new_session] = true
	local argv = table.clone(python)
	for _, arg in {
		tern.plugin.dir .. "/sftp.py",
		"--locale",
		tern.i18n.locale(),
		"--config",
		state.args[3] or "",
		"--host",
		state.args[4] or "",
		"--askpass",
		state.args[5] or "",
		"--data",
		tern.plugin.data,
		"--stdio",
	} do
		table.insert(argv, arg)
	end
	-- Headless is per request: a batch may use pane overwrite prompts
	-- without disabling native pickers for the rest of this session.
	append_mux_args(argv, state)
	local spawn_env: { [string]: string }? = nil
	if type(state.lastWindow) == "string" and state.lastWindow ~= "" then
		spawn_env = { TERN_SFTP_WINDOW = state.lastWindow }
	end
	local ok_spawn, child = pcall(tern.process.spawn, argv, {
		split = "lines",
		env = spawn_env,
		stdout = function(line: string)
			if new_session.closed or type(line) ~= "string" or line == "" then
				return
			end
			local ok_dec, msg = pcall(tern.json.decode, line)
			if not ok_dec or type(msg) ~= "table" then
				diag.log("sftp", "stdio non-json stdout:", line:sub(1, 200))
				return
			end
			if msg.type == "ready" then
				new_session.ready = true
				flush_queue(new_session)
			elseif msg.type == "progress" then
				local inflight = new_session.inflight
				if inflight and inflight.id == msg.id and inflight.on_progress then
					inflight.on_progress(msg)
				end
			elseif msg.type == "result" then
				local inflight = new_session.inflight
				if inflight and inflight.id == msg.id then
					new_session.inflight = nil
					flush_queue(new_session)
					if inflight.done then
						inflight.done(msg.result, { status = 0, stderr = new_session.stderr_tail })
					end
				end
			elseif type(msg.ok) == "boolean" then
				new_session.startup_result = msg
			end
		end,
		stderr = function(line: string)
			if type(line) == "string" and line ~= "" then
				new_session.stderr_tail = (new_session.stderr_tail .. "\n" .. line):sub(-4000)
			end
		end,
		exit = function(res: any)
			new_session.exited = true
			active_sessions[new_session] = nil
			if state.session == new_session then
				state.session = nil
			end
			local inflight = new_session.inflight
			new_session.inflight = nil
			local queued = new_session.pending_queue
			new_session.pending_queue = {}
			if new_session.closed or new_session.cancelled then
				return
			end
			local stderr_text = if type(res) == "table" and type(res.stderr) == "string" and res.stderr ~= ""
				then res.stderr
				else new_session.stderr_tail
			local status = if type(res) == "table" and type(res.status) == "number" then res.status else 1
			local meta = { status = status, stderr = stderr_text }
			if inflight and inflight.done then
				inflight.done(new_session.startup_result, meta)
			end
			for _, item in queued do
				if item.done then
					item.done(new_session.startup_result, meta)
				end
			end
		end,
	})
	if not ok_spawn or not child then
		diag.log("sftp", "could not spawn", python[1], tostring(child))
		active_sessions[new_session] = nil
		if state.session == new_session then
			state.session = nil
		end
		done(nil, { status = 1, spawn_error = true, stderr = tostring(child) })
		return
	end
	new_session.child = child
	if new_session.exited or new_session.closed then
		return
	end
	flush_queue(new_session)
end

local function build_oneshot_argv(state: any, python: { string }, opts: RequestOpts): { string }
	local argv = table.clone(python)
	for _, arg in {
		tern.plugin.dir .. "/sftp.py",
		"--locale",
		tern.i18n.locale(),
		"--config",
		state.args[3] or "",
		"--host",
		state.args[4] or "",
		"--askpass",
		state.args[5] or "",
		"--data",
		tern.plugin.data,
		"--op",
		opts.op,
		"--path",
		opts.path,
	} do
		table.insert(argv, arg)
	end
	if opts.raw and opts.raw ~= "" then
		table.insert(argv, "--raw-path")
		table.insert(argv, opts.raw)
	end
	if opts.name and opts.name ~= "" then
		table.insert(argv, "--name")
		table.insert(argv, opts.name)
	end
	if opts["local"] and opts["local"] ~= "" then
		table.insert(argv, "--local")
		table.insert(argv, opts["local"])
	end
	if opts.headless then
		table.insert(argv, "--headless")
	end
	if opts.overwrite then
		table.insert(argv, "--overwrite")
	end
	if opts.expected_mtime ~= nil then
		table.insert(argv, "--expected-mtime")
		table.insert(argv, tostring(math.floor(opts.expected_mtime)))
	end
	if opts.expected_size ~= nil then
		table.insert(argv, "--expected-size")
		table.insert(argv, tostring(math.floor(opts.expected_size)))
	end
	if opts.mode_hint and opts.mode_hint ~= "" then
		table.insert(argv, "--mode-hint")
		table.insert(argv, opts.mode_hint)
	end
	append_mux_args(argv, state)
	return argv
end

local function mailbox_run(state: any, argv: { string }, opts: RequestOpts, done: (any, any) -> ())
	local session = state.session
	if session and session.mode ~= "mailbox" then
		close_session_record(session)
		session = nil
	end
	local first_launch = false
	if not session then
		mailbox_serial += 1
		session = {
			mode = "mailbox",
			state = state,
			folder = tern.plugin.data
				.. "/sftp-session-"
				.. tostring(state.pane)
				.. "-"
				.. string.format("%.0f", tern.now() * 1000)
				.. "-"
				.. tostring(mailbox_serial),
			sequence = 0,
			closed = false,
			exited = false,
		}
		state.session = session
		active_sessions[session] = true
		first_launch = true
		local start_argv = table.clone(argv)
		table.insert(start_argv, "--session")
		table.insert(start_argv, session.folder)
		local ok = pcall(tern.process.run, start_argv, { timeout_ms = PROCESS_TIMEOUT }, function(result: any)
			session.exited = true
			active_sessions[session] = nil
			if session.timer then
				session.timer:cancel()
			end
			if state.session == session then
				state.session = nil
			end
			if session.done and not session.closed then
				local callback = session.done
				session.done = nil
				if result.status == 0 then
					callback({ ok = false, error = T("ui.files.sessionClosed") }, { status = 0 })
				else
					local decoded, data = pcall(tern.json.decode, result.stdout)
					callback(if decoded and type(data) == "table" then data else nil, {
						status = result.status,
						timed_out = result.timed_out,
						stderr = result.stderr,
					})
				end
			end
		end)
		if not ok then
			active_sessions[session] = nil
			state.session = nil
			done(nil, { status = 1, spawn_error = true })
			return
		end
	end
	session.done = done
	session.sequence += 1
	local sequence, sent, sending, send_err, started, polls = session.sequence, first_launch, false, nil, tern.now(), 0
	local result_path = session.folder .. "/result-" .. tostring(sequence) .. ".json"
	local function poll()
		if session.exited then
			return
		end
		polls += 1
		if session.closed or (opts.is_live and not opts.is_live()) then
			session.closed = true
			active_sessions[session] = nil
			local closed = pcall(tern.fs.write, session.folder .. "/close", "")
			if not closed and tern.now() - started < 10000 then
				session.timer = tern.timer(40, poll)
			end
			return
		end
		local ok, response = pcall(function(): any
			if send_err then
				error(send_err)
			end
			if not sent then
				if sending then
					return nil
				end
				if not tern.fs.exists(session.folder .. "/ready.json") then
					return nil
				end
				local ready = tern.json.decode(tern.fs.read(session.folder .. "/ready.json", 1024))
				if type(ready) ~= "table" or ready.ready ~= true then
					error("Invalid session mailbox")
				end
				local request = tern.json.encode({
					locale = tern.i18n.locale(),
					id = sequence,
					op = opts.op,
					path = opts.path,
					raw = opts.raw,
					name = opts.name,
					mode_hint = opts.mode_hint,
				})
				if #request > 65536 then
					error("Remote path exceeds session request limit")
				end
				sending = true
				fs_compat.write(session.folder .. "/request.json", request, function(ok_req, err_req)
					if not ok_req then
						sending = false
						send_err = err_req or "write request.json failed"
						return
					end
					fs_compat.write(session.folder .. "/request.ready", "", function(ok_ready, err_ready)
						sending = false
						if not ok_ready then
							send_err = err_ready or "write request.ready failed"
							return
						end
						sent = true
					end)
				end)
				if not sent then
					return nil
				end
			end
			if not tern.fs.exists(result_path) then
				return nil
			end
			local data = tern.json.decode(tern.fs.read(result_path, 16 * 1024 * 1024))
			if type(data) ~= "table" or data.id ~= sequence then
				return nil
			end
			return data.result
		end)
		if not ok or tern.now() - started > 610000 then
			session.done = nil
			M.stop(state)
			done({
				ok = false,
				error = if ok
					then T("ui.files.listTimeout")
					else T("ui.files.sessionAccess"),
			}, { status = 0 })
		elseif response then
			session.done = nil
			done(response, { status = 0 })
		else
			session.timer = tern.timer(if sent and polls <= 8 then 12 else 35, poll)
		end
	end
	session.timer = tern.timer(0, poll)
end

--- Executes an SFTP operation using persistent `--stdio` spawn when available, else `tern.process.run` fallback.
function M.execute(state: any, python: { string }, opts: RequestOpts, done: (data: any, meta: any) -> (), on_progress: ((msg: any) -> ())?)
	if tern.process and tern.process.spawn ~= nil then
		stdio_run(state, python, opts, done, on_progress)
		return
	end
	local argv = build_oneshot_argv(state, python, opts)
	local op = opts.op
	if op == "list" or op == "mkdir" or op == "rename" or op == "delete" or op == "preview" or op == "chmod" then
		mailbox_run(state, argv, opts, done)
	else
		local ok = pcall(tern.process.run, argv, { timeout_ms = PROCESS_TIMEOUT }, function(result: any)
			local decoded, data = pcall(tern.json.decode, result.stdout)
			done(if decoded and type(data) == "table" then data else nil, {
				status = result.status,
				timed_out = result.timed_out,
				stderr = result.stderr,
			})
		end)
		if not ok then
			done(nil, { status = 1, spawn_error = true })
		end
	end
end

--- Returns the staging directory for live remote file edits belonging to `pane`.
function M.edits_dir(pane: number): string
	return tern.plugin.data .. "/edits/p" .. tostring(pane)
end

--- Finds an active edit watcher on `pane` matching `remote_path` / `remote_raw`.
function M.find_edit(pane: number, remote_path: string, remote_raw: string?): any?
	local pane_edits = active_edits[pane]
	if not pane_edits then
		return nil
	end
	for _, watcher in pane_edits do
		if not watcher.closed and watcher.remote_path == remote_path and watcher.remote_raw == remote_raw then
			return watcher
		end
	end
	return nil
end

--- Stops a single edit watcher, optionally deleting its local staging file.
function M.stop_edit(watcher: any, remove_file: boolean?)
	if not watcher then
		return
	end
	watcher.closed = true
	if watcher.timer then
		pcall(function()
			watcher.timer:cancel()
		end)
		watcher.timer = nil
	end
	if watcher.child then
		local child = watcher.child
		watcher.child = nil
		pcall(function()
			child:kill("terminate")
		end)
	end
	local pane_edits = active_edits[watcher.pane]
	if pane_edits then
		pane_edits[watcher.local_path] = nil
		if next(pane_edits) == nil then
			active_edits[watcher.pane] = nil
		end
	end
	if remove_file and type(watcher.local_path) == "string" and watcher.local_path ~= "" then
		if tern.fs and tern.fs.exists and tern.fs.exists(watcher.local_path) then
			pcall(tern.fs.remove, watcher.local_path)
		end
	end
end

--- Clears in-flight upload flags on active edit watchers for `pane` (e.g. after cancel).
function M.clear_inflight_edits(pane: number)
	local pane_edits = active_edits[pane]
	if not pane_edits then
		return
	end
	for _, watcher in pane_edits do
		watcher.in_flight = false
	end
end

--- Stops all active edit watchers for `pane` and removes its `edits/` directory.
function M.stop_edits(pane: number)
	local pane_edits = active_edits[pane]
	if pane_edits then
		local snapshot = {}
		for _, watcher in pane_edits do
			table.insert(snapshot, watcher)
		end
		for _, watcher in snapshot do
			M.stop_edit(watcher, false)
		end
		active_edits[pane] = nil
	end
	local dir = M.edits_dir(pane)
	if tern.fs and tern.fs.exists and tern.fs.exists(dir) then
		pcall(tern.fs.remove, dir)
	end
end

--- Stops all active edit watchers across all panes and cleans up `edits/`.
function M.stop_all_edits()
	local panes_snapshot = {}
	for pane in active_edits do
		table.insert(panes_snapshot, pane)
	end
	for _, pane in panes_snapshot do
		M.stop_edits(pane)
	end
	local root_dir = tern.plugin.data .. "/edits"
	if tern.fs and tern.fs.exists and tern.fs.exists(root_dir) then
		pcall(tern.fs.remove, root_dir)
	end
end

--- Spawns Tern's editor (`tern open --split right --wait`) and polls `local_path` every 1200ms for save-back.
function M.start_edit(opts: EditWatchOpts): any
	local local_path = opts.local_path
	if tern.runtime.os == "windows" and type(local_path) == "string" then
		local_path = local_path:gsub("/", "\\")
	end
	local ok_read, bytes = pcall(tern.fs.read, local_path)
	local baseline_hash = if ok_read and type(bytes) == "string" then tern.sha256(bytes) else ""
	local watcher: any = {
		pane = opts.pane,
		name = opts.name,
		remote_path = opts.remote_path,
		remote_raw = opts.remote_raw,
		local_path = local_path,
		baseline_hash = baseline_hash,
		remote_mtime = opts.remote_mtime,
		remote_size = opts.remote_size,
		in_flight = false,
		conflict = false,
		dismissed_hash = nil,
		closed = false,
		timer = nil,
		child = nil,
	}
	local pane_edits = active_edits[opts.pane]
	if not pane_edits then
		pane_edits = {}
		active_edits[opts.pane] = pane_edits
	end
	pane_edits[local_path] = watcher

	local function schedule_poll()
		if watcher.closed then
			return
		end
		watcher.timer = tern.timer(1200, function()
			watcher.timer = nil
			if watcher.closed or not opts.is_live() then
				M.stop_edits(opts.pane)
				return
			end
			if not watcher.in_flight and not watcher.conflict and not opts.is_busy() then
				local ok_r, cur_bytes = pcall(tern.fs.read, watcher.local_path)
				if ok_r and type(cur_bytes) == "string" then
					local cur_hash = tern.sha256(cur_bytes)
					if cur_hash ~= watcher.baseline_hash and cur_hash ~= watcher.dismissed_hash then
						opts.on_save_needed(watcher, cur_hash, false)
					end
				end
			end
			if not watcher.closed then
				schedule_poll()
			end
		end)
	end

	local tern_exe = tern.getenv("TERN_EXE")
	if type(tern_exe) ~= "string" or tern_exe == "" then
		tern_exe = if tern.runtime.os == "windows" then "tern.exe" else "tern"
	end
	local spawn_started = tern.now()
	local exited = false
	local fallback_opened = false
	local spawned = false
	if tern.process and tern.process.spawn ~= nil then
		local ok_spawn, child = pcall(tern.process.spawn, {
			tern_exe,
			"open",
			"--split",
			"right",
			"--wait",
			local_path,
		}, {
			env = { TERN_PANE = tostring(opts.pane) },
			exit = function(res: any)
				exited = true
				if watcher.closed then
					return
				end
				if watcher.timer then
					pcall(function()
						watcher.timer:cancel()
					end)
					watcher.timer = nil
				end
				watcher.child = nil
				local status = if type(res) == "table" and type(res.status) == "number" then res.status else 1
				if status ~= 0 and (tern.now() - spawn_started) < 2000 and (not opts.is_live or opts.is_live()) then
					fallback_opened = true
					if opts.cx and opts.cx.open then
						pcall(function()
							opts.cx:open(watcher.local_path)
						end)
					end
					schedule_poll()
					return
				end
				local function finish_exit()
					if watcher.closed then
						return
					end
					if watcher.in_flight then
						watcher.timer = tern.timer(100, finish_exit)
						return
					end
					if status == 0 and opts.is_live() then
						if opts.is_busy() then
							watcher.timer = tern.timer(100, finish_exit)
							return
						end
						local ok_r, cur_bytes = pcall(tern.fs.read, watcher.local_path)
						if ok_r and type(cur_bytes) == "string" then
							local cur_hash = tern.sha256(cur_bytes)
							if cur_hash ~= watcher.baseline_hash and cur_hash ~= watcher.dismissed_hash then
								opts.on_save_needed(watcher, cur_hash, true)
								return
							end
						end
					end
					M.stop_edit(watcher, true)
				end
				finish_exit()
			end,
		})
		if ok_spawn and child then
			if not exited then
				watcher.child = child
			end
			spawned = true
		end
	end
	if not spawned and not fallback_opened and not watcher.closed and opts.cx and opts.cx.open then
		pcall(function()
			opts.cx:open(watcher.local_path)
		end)
	end
	if not watcher.closed and not watcher.timer then
		schedule_poll()
	end
	return watcher
end

if tern and tern.on then
	tern.on("unload", function()
		M.stop_all()
		M.stop_all_edits()
	end)
end

return M
