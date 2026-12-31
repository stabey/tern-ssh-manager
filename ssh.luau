-- OpenSSH config import, generated configs, and the local command line.
-- Shells and the file browser both use OpenSSH on this machine.

local store = require("./store")
local mux_manager = require("./mux_manager")
local fs_compat = require("./fs_compat")

local diag = require("./diag")
local T = require("./i18n").t
local M = {}

local prepared_mux_by_config: { [string]: boolean } = {}

local function norm_path(path: string): string
	local p = (path:gsub("/", "\\"))
	if tern.runtime.os == "windows" then
		p = p:lower()
	end
	return p
end

local function mux_spec_path(profile): string
	return tern.plugin.data .. "/configs/mux-" .. M.alias(profile) .. ".json"
end

local function node_blocks_win_mux(node: any): boolean
	if type(node) ~= "table" then
		return true
	end
	if node.x11 == true or node.useDefaults == true then
		return true
	end
	if store.trim(node.proxyCommand) ~= "" then
		return true
	end
	if type(node.extra) == "table" and #node.extra > 0 then
		return true
	end
	return false
end

function M.win_mux_eligible(profile, book, mode): boolean
	if tern.runtime.os ~= "windows" or (mode ~= "shell" and mode ~= "sftp") then
		return false
	end
	if type(profile) ~= "table" or profile.multiplex ~= true then
		return false
	end
	local resolved_book = if type(book) == "table"
		then book
		elseif #store.jump_tokens(profile) > 0 then store.load()
		else nil
	local seen: { [string]: boolean } = {}
	local function walk_ok(node: any): boolean
		if node_blocks_win_mux(node) then
			return false
		end
		local id = if type(node.id) == "string" then node.id else ""
		if id ~= "" then
			if seen[id] then
				return true
			end
			seen[id] = true
		end
		if resolved_book then
			for _, token in store.jump_tokens(node) do
				local hop, err = store.lookup(resolved_book, token)
				if err then
					return false
				end
				-- Only OpenSSH can read options for unimported aliases in ~/.ssh/config.
				if not hop or not walk_ok(hop) then
					return false
				end
			end
		end
		return true
	end
	return walk_ok(profile)
end

function M.can_use_win_mux(profile, book, mode): boolean
	return M.win_mux_eligible(profile, book, mode) and mux_manager.path() ~= nil
end

function M.is_win_mux_config(config: string?, profile: any?): boolean
	if tern.runtime.os ~= "windows" or type(config) ~= "string" or config == "" then
		return false
	end
	return prepared_mux_by_config[norm_path(config)] == true
		and mux_manager.path() ~= nil
		and (not profile or tern.fs.exists(mux_spec_path(profile)))
end

local EXTRA_OK = {
	AddKeysToAgent = true,
	AddressFamily = true,
	BindAddress = true,
	BindInterface = true,
	CanonicalizeHostname = true,
	CertificateFile = true,
	Ciphers = true,
	Compression = true,
	ConnectTimeout = true,
	ConnectionAttempts = true,
	EscapeChar = true,
	FingerprintHash = true,
	GSSAPIAuthentication = true,
	GlobalKnownHostsFile = true,
	HostKeyAlgorithms = true,
	IPQoS = true,
	IdentityAgent = true,
	IdentityFile = true,
	KexAlgorithms = true,
	LogLevel = true,
	MACs = true,
	NumberOfPasswordPrompts = true,
	PKCS11Provider = true,
	PreferredAuthentications = true,
	PubkeyAcceptedAlgorithms = true,
	RekeyLimit = true,
	SendEnv = true,
	UpdateHostKeys = true,
	UserKnownHostsFile = true,
	VisualHostKey = true,
}

function M.home()
	local home = tern.getenv("HOME")
	if home and home ~= "" then
		return home
	end
	home = tern.getenv("USERPROFILE")
	if home and home ~= "" then
		return home
	end
	return nil
end

function M.config_path()
	local home = M.home()
	if not home then
		return nil
	end
	return home .. "/.ssh/config"
end

function M.alias(profile)
	return "h" .. profile.id
end

function M.known_host_target(profile): string
	if type(profile) ~= "table" then
		return ""
	end
	local host = tostring(profile.host or "")
	if host == "" then
		return ""
	end
	local port = tonumber(profile.port) or 22
	if port == 22 then
		return host
	end
	if host:sub(1, 1) == "[" and host:sub(-1) == "]" then
		return host .. ":" .. tostring(port)
	end
	return "[" .. host .. "]:" .. tostring(port)
end

function M.url(mode, id, how)
	return "ssh-manager://v1/" .. mode .. "/" .. id .. "/" .. how
end

function M.parse_url(url)
	return url:match("^ssh%-manager://v1/([%a]+)/([%w_%-]+)/([%a]+)$")
end

function M.encode_url_payload(value)
	return tern.base64.encode(tern.json.encode(value), { url = true })
end

function M.decode_url_payload(encoded)
	if type(encoded) ~= "string" or encoded == "" then return nil end
	local ok, decoded = pcall(function() return tern.json.decode(tern.base64.decode(encoded)) end)
	return if ok and type(decoded) == "table" then decoded else nil
end

function M.osc7_hook_command(): string
	return " __tsm_osc7(){ printf '\\033]7;file://%s%s\\007' \"${HOSTNAME:-}\" \"$PWD\"; }; if [ -n \"${ZSH_VERSION:-}\" ]; then eval 'precmd_functions+=(__tsm_osc7)'; elif [ -n \"${BASH_VERSION:-}\" ]; then PROMPT_COMMAND=\"__tsm_osc7; ${PROMPT_COMMAND#;}\"; else cd(){ command cd \"$@\" && __tsm_osc7; }; fi; __tsm_osc7"
end

local function sh_quote(text)
	return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

local function win_quote(text)
	return '"' .. tostring(text):gsub('"', '""') .. '"'
end

function M.secret_name(id)
	if type(id) ~= "string" or not id:match("^%w[%w._-]*$") or #id > 60 then
		return nil
	end
	return "p." .. id
end

local function pending_path(id)
	if type(id) ~= "string" or not id:match("^%w+$") then
		return nil
	end
	return tern.plugin.data .. "/secrets-pending/" .. id
end

-- Pending passwords, askpass helpers and generated configs all live under the
-- plugin data directory. Keeping it 0700 means a file written before its own
-- chmod lands is still unreadable to other local users. Both halves call this
-- at load, so the directory is private before the first password is staged.
function M.lock_data()
	if tern.runtime.os == "windows" then
		-- Only the host half runs icacls; spawning console helpers in the window
		-- half starts on the UI thread.
		if tern.context == "window" then return end
		tern.timer(0, function()
			local user = tern.getenv("USERNAME") or ""
			local domain = tern.getenv("USERDOMAIN") or ""
			local account = if domain ~= "" and user ~= "" then (domain .. "\\" .. user) else user
			if account == "" then return end
			pcall(function()
				if not tern.fs.exists(tern.plugin.data) then tern.fs.mkdir(tern.plugin.data) end
				tern.process.run({ "icacls", tern.plugin.data:gsub("/", "\\"), "/inheritance:r", "/grant:r", account .. ":(OI)(CI)F" }, function() end)
			end)
		end)
		return
	end
	tern.timer(0, function()
		pcall(tern.process.run, { "sh", "-c", 'mkdir -p -- "$1" "$1/secrets-pending" && chmod 700 "$1" "$1/secrets-pending"', "sh", tern.plugin.data }, function() end)
	end)
end

function M.stage_secret(id, secret)
	if type(secret) ~= "string" or secret == "" or #secret > 1024 or secret:find("[\r\n]") then
		return T("ui.passwordLine")
	end
	local path = pending_path(id)
	if not path or not M.secret_name(id) then
		return T("ui.ssh.badProfileId")
	end
	local dir = tern.plugin.data .. "/secrets-pending"
	if not tern.fs.exists(dir) then
		tern.fs.mkdir(dir)
		if tern.runtime.os ~= "windows" then
			pcall(tern.process.run, { "sh", "-c", 'chmod 700 "$1" "$2" 2>/dev/null || chmod 700 "$2" 2>/dev/null || true', "sh", tern.plugin.data, dir }, function() end)
		end
	end
	fs_compat.write(path, secret, function(ok)
		if ok and tern.runtime.os ~= "windows" then
			pcall(tern.process.run, { "sh", "-c", 'chmod 700 "$1" "$2" 2>/dev/null || true; [ -e "$3" ] && chmod 600 "$3" 2>/dev/null || true', "sh", tern.plugin.data, dir, path }, function() end)
		end
	end)
	return nil
end

function M.read_pending(id)
	local path = pending_path(id)
	if not path or not tern.fs.exists(path) then
		return nil
	end
	local text = tern.fs.read(path)
	if type(text) ~= "string" or text == "" then
		return nil
	end
	return text
end

function M.discard_pending(id)
	local path = pending_path(id)
	if path and tern.fs.exists(path) then
		tern.fs.remove(path)
	end
end

function M.take_pending(id)
	local text = M.read_pending(id)
	M.discard_pending(id)
	return text
end

-- The program stays a bare token. PowerShell treats a quoted first word as an
-- expression (`"ssh" "-F"` → Unexpected token). cmd and a generated .cmd accept it too.
local function joined_windows(argv)
	local parts = {}
	for i, arg in argv do
		local value = if i > 1 and argv[i - 1] == "-F" and type(arg) == "string" then (arg:gsub("/", "\\")) else arg
		table.insert(parts, win_quote(value))
	end
	local program = argv[1]
	if type(program) == "string" and program:match("^[%w._%-]+$") then
		parts[1] = program
	end
	return table.concat(parts, " ")
end

-- Native filesystem time is excluded from Tern's Lua budget, but callbacks
-- still have a wall-time ceiling (500 ms in the window half). Skip unchanged
-- files and write one per callback to avoid unnecessary IO and long stalls.
local function dead_cx(cx)
	return tern.context == "window" and not cx
end

local function write_direct(files, done)
	local index = 1
	local write_err = nil
	local stage = nil
	local function step()
		tern.timer(0, function(cx)
			diag.leave(stage)
			stage = nil
			if dead_cx(cx) then return end
			if write_err then done(write_err, cx); return end
			if index > #files then done(nil, cx); return end
			local file = files[index]
			index += 1
			local dir = file.path:match("^(.*)[/\\]")
			local function write_alone()
				diag.leave(stage)
				diag.log("files", "write", file.path)
				stage = diag.enter("fs.write " .. file.path)
				fs_compat.write(file.path, file.text, function(ok, err)
					if not ok then
						diag.log("files", "write failed", file.path, tostring(err or ""))
						write_err = T("ui.ssh.prepareFiles")
					end
					step()
				end)
			end
			if dir and not tern.fs.exists(dir) then
				tern.timer(0, function(creating)
					diag.leave(stage)
					if dead_cx(creating) then return end
					tern.timer(0, write_alone)
					stage = diag.enter("fs.mkdir " .. dir)
					tern.fs.mkdir(dir)
				end)
				return
			end
			tern.timer(0, write_alone)
		end)
	end
	step()
end

local function write_windows_files(files, done)
	local changed = {}
	local function check(index)
		tern.timer(0, function(cx)
			local previous = files[index - 1]
			if previous then
				diag.leave(previous.stage)
				if not previous.same then table.insert(changed, previous) end
			end
			if dead_cx(cx) then return end
			if index > #files then
				if #changed == 0 then done(nil, cx); return end
				diag.log("files", "writing", #changed, "of", #files, "file(s)")
				write_direct(changed, done)
				return
			end
			local file = files[index]
			check(index + 1)
			file.stage = diag.enter("compare " .. file.path)
			local same, current = pcall(tern.fs.read, file.path, #file.text + 1)
			file.same = same and current == file.text
		end)
	end
	check(1)
end
M.write_windows_files = write_windows_files

function M.command_line(argv, title, askpass, done, ready_token, window_key, opts)
	local remote = type(opts) == "table" and opts.remote == true
	local expect_spec_path = if type(opts) == "table" and type(opts.expect_spec) == "string" then opts.expect_spec else nil
	local no_exec = type(opts) == "table" and opts.no_exec == true
	if ready_token then
		assert(type(ready_token) == "string" and ready_token:match("^SSH_MANAGER_READY_[%w_]+$"), "invalid readiness token")
		if not remote then
			assert(type(window_key) == "string" and not window_key:find("[%z\r\n]"), "invalid readiness window")
		end
	end
	if tern.runtime.os == "windows" then
		-- Copy command stays a directly runnable SSH command, without credentials.
		if not done then return joined_windows(argv) end
		if no_exec or (type(opts) == "table" and opts.direct == true) then
			local command = joined_windows(argv)
			tern.timer(0, function(cx) done(command, nil, cx) end)
			return
		end
		local forward = argv[2] == "-N"
		local config = argv[if forward then 4 else 3]
		local alias = argv[if forward then 5 else 4]
		local use_mux = not forward and (type(opts) ~= "table" or opts.mux ~= false)
			and M.is_win_mux_config(config, if type(opts) == "table" then opts.profile else nil)
		local payload = tern.base64.encode(tern.json.encode({
			config = config, alias = alias, forward = forward,
			askpass = askpass or "", ready = ready_token or "",
			window = if remote then "" else (window_key or ""),
			remote = remote,
			mux = use_mux,
		}))
		-- Only inert base64 crosses the user's shell. The spawn hook decodes it
		-- into environment entries; the shipped launcher never changes on connect.
		local command = "cmd.exe /d /c ssh-manager-launch " .. payload
		tern.timer(0, function(cx) done(command, nil, cx) end)
		return
	end
	if not done and not (type(opts) == "table" and opts.full_shell == true) then
		local parts = {}
		for index, arg in argv do
			table.insert(parts, if index == 1 and type(arg) == "string" and arg:match("^[%w._%-]+$") then arg else sh_quote(arg))
		end
		return table.concat(parts, " ")
	end
	local forward = argv[2] == "-N"
	if ready_token then
		-- OpenSSH expands % tokens before invoking the local shell: escape literal
		-- percent signs even inside shell quotes.
		local local_command
		if remote then
			local ready_dir = tern.plugin.data .. "/askpass"
			local ready_file = ready_dir .. "/ready-" .. ready_token
			local_command = 'mkdir -p -- ' .. sh_quote(ready_dir) .. ' && : > ' .. sh_quote(ready_file)
		else
			local_command = 'if [ -n "${TERN_EXE:-}" ]; then TERN_PANE= TERN_WINDOW_KEY=' .. sh_quote(window_key or "")
				.. ' "$TERN_EXE" ctl plugins run '
				.. sh_quote("plugin.ssh-manager." .. ready_token) .. ' >/dev/null 2>&1 || true; fi'
		end
		if forward then
			local_command ..= "; printf '%s\\n' " .. sh_quote(T("ui.launch.forwardActive"))
		end
		local_command = local_command:gsub("%%", "%%%%")
		local tracked = { argv[1], "-o", "PermitLocalCommand=yes", "-o", "LocalCommand=" .. local_command }
		for index = 2, #argv do table.insert(tracked, argv[index]) end
		argv = tracked
	end
	local function finish(command)
		-- fish and POSIX shells disagree about backslashes inside single quotes.
		-- Escape backslashes and apostrophes outside the quoted segments instead.
		local quoted = "'" .. command:gsub("[\\']", function(char)
			return "'\\" .. char .. "'"
		end) .. "'"
		command = (if no_exec then "" else "exec ") .. "/bin/sh -c " .. quoted
		if done then
			tern.timer(0, function(cx) done(command, nil, cx) end)
			return nil
		else
			return command
		end
	end
	local prefix = {}
	if forward then
		table.insert(prefix, "printf '%s\\n' " .. sh_quote(T("ui.launch.forwardConnecting")) .. ";")
	end
	if title and title ~= "" then
		local clean = title:gsub("[%c]", " "):gsub("%s+", " ")
		if utf8 and utf8.len and utf8.offset and utf8.len(clean) and utf8.len(clean) > 60 then
			local at = utf8.offset(clean, 61)
			if at then
				clean = clean:sub(1, at - 1)
			end
		end
		table.insert(prefix, "printf '\\033]0;%s\\007' " .. sh_quote(clean) .. ";")
	end
	-- Use widely installed terminfo, not the local emulator's terminal name, and
	-- force POSIX /bin/sh for OpenSSH LocalCommand/ProxyCommand under non-POSIX login shells (e.g. fish).
	local env_parts = { "TERM=xterm-256color", "SHELL=/bin/sh" }
	if type(askpass) == "string" and askpass ~= "" then
		table.insert(env_parts, "SSH_ASKPASS=" .. sh_quote(askpass))
		table.insert(env_parts, "SSH_ASKPASS_REQUIRE=force")
		table.insert(env_parts, 'DISPLAY="${DISPLAY:-:0}"')
	end
	if remote then
		table.insert(env_parts, "SSH_MANAGER_REMOTE_READY=1")
	elseif type(window_key) == "string" and window_key ~= "" then
		table.insert(env_parts, "SSH_MANAGER_WINDOW=" .. sh_quote(window_key))
	end
	local env_str = table.concat(env_parts, " ")
	local ssh_args = {}
	for _, arg in argv do
		table.insert(ssh_args, sh_quote(arg))
	end
	local ssh_str = table.concat(ssh_args, " ")
	local run_kw = if no_exec then "" else "exec "
	local use_guard = not forward and not (type(opts) == "table" and opts.direct == true)
	local guard_py = sh_quote(tern.plugin.dir .. "/ssh_hostkey_guard.py")
	local askpass_dir = sh_quote(tern.plugin.data .. "/askpass")
	if expect_spec_path and expect_spec_path ~= "" then
		local expect_py = sh_quote(tern.plugin.dir .. "/ssh_expect.py")
		local spec_q = sh_quote(expect_spec_path)
		local py_find = '_tsm_py=${SSH_MANAGER_PYTHON:-}; [ -n "$_tsm_py" ] || _tsm_py=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true); '
		local inner_guarded = '"$_tsm_py" ' .. expect_py .. " " .. spec_q .. ' "$_tsm_py" ' .. guard_py .. " --askpass-dir " .. askpass_dir .. " -- " .. ssh_str
		local inner_plain = '"$_tsm_py" ' .. expect_py .. " " .. spec_q .. " " .. ssh_str
		local py_wrap
		if use_guard then
			py_wrap = py_find .. 'if [ -n "$_tsm_py" ]; then '
				.. 'if [ -f ' .. guard_py .. ' ]; then ' .. env_str .. " " .. run_kw .. inner_guarded
				.. "; else " .. env_str .. " " .. run_kw .. inner_plain .. "; fi"
				.. "; else rm -f -- " .. spec_q .. "; " .. env_str .. " " .. run_kw .. ssh_str .. "; fi"
		else
			py_wrap = py_find .. 'if [ -n "$_tsm_py" ]; then ' .. env_str .. " " .. run_kw .. inner_plain
				.. "; else rm -f -- " .. spec_q .. "; " .. env_str .. " " .. run_kw .. ssh_str .. "; fi"
		end
		table.insert(prefix, py_wrap)
		return finish(table.concat(prefix, " "))
	end
	if use_guard then
		local guard_wrap = '_tsm_py=${SSH_MANAGER_PYTHON:-}; [ -n "$_tsm_py" ] || _tsm_py=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true); '
			.. 'if [ -n "$_tsm_py" ] && [ -f ' .. guard_py .. ' ]; then ' .. env_str .. " " .. run_kw .. '"$_tsm_py" '
			.. guard_py .. " --askpass-dir " .. askpass_dir .. " -- " .. ssh_str
			.. "; else " .. env_str .. " " .. run_kw .. ssh_str .. "; fi"
		table.insert(prefix, guard_wrap)
		return finish(table.concat(prefix, " "))
	end
	table.insert(prefix, env_str .. " " .. run_kw .. ssh_str)
	return finish(table.concat(prefix, " "))
end

function M.restore_unix_command(profile, book, mode, askpass, no_exec, opts): string?
	local _path, argv, err = M.prepare(profile, book, mode)
	if err or not argv then
		return nil
	end
	local name = if type(profile.name) == "string" then profile.name else ""
	local title = if name ~= "" and name ~= profile.host then name else store.target(profile)
	local remote = type(opts) == "table" and opts.remote == true
	local window_key = if type(opts) == "table" and type(opts.window) == "string" then opts.window else nil
	return M.command_line(argv, title, askpass, nil, nil, window_key, {
		full_shell = true,
		no_exec = no_exec == true,
		remote = remote,
	})
end

local command_fields = { "identity", "proxyCommand", "remoteCommand" }

local function bad_line(text: string)
	return text:find("[\r\n]") ~= nil or #text > 2000
end

local function ok_host(text)
	if text == "" or #text > 253 or text:sub(1, 1) == "-" then
		return false
	end
	return text:find("[%s\r\n#\"'\\@]") == nil
end

local function ok_user(text)
	if text == "" then
		return true
	end
	return #text <= 128 and text:find("[%s\r\n#\"'@]") == nil
end

local function ok_forward(text)
	return text ~= "" and #text <= 400 and text:find("[\r\n#\"']") == nil and text:sub(1, 1) ~= "-"
end

local function ok_jump_literal(text)
	return text ~= "" and #text <= 300 and text:find("[%s\r\n#\"';|&<>`$\\]") == nil
end

function M.jump_spec(profile, book)
	local parts = {}
	for _, token in store.jump_tokens(profile) do
		local other, err = store.lookup(book, token)
		if err then
			return nil, err
		end
		if other then
			if other.id == profile.id then
				return nil, T("ui.ssh.jumpSelf", { name = profile.name })
			end
			table.insert(parts, M.alias(other))
		else
			if not ok_jump_literal(token) then
				return nil, T("ui.ssh.jumpCharacter", { token = token })
			end
			table.insert(parts, token)
		end
	end
	if #parts == 0 then
		return "", nil
	end
	return table.concat(parts, ","), nil
end

function M.jump_chain_labels(profile, book): { string }
	local labels: { string } = { T("ui.ssh.local") }
	if type(profile) ~= "table" then
		return labels
	end
	local seen: { [string]: boolean } = {}
	if type(profile.id) == "string" and profile.id ~= "" then
		seen[profile.id] = true
	end
	local function append_hops(node: any)
		for _, token in store.jump_tokens(node) do
			local other = if book then store.lookup(book, token) else nil
			if other then
				if not seen[other.id] then
					seen[other.id] = true
					append_hops(other)
					local label = if type(other.name) == "string" and other.name ~= "" and other.name ~= other.host
						then other.name
						else store.target(other)
					table.insert(labels, label)
				end
			else
				table.insert(labels, token)
			end
		end
	end
	append_hops(profile)
	table.insert(labels, store.target(profile))
	return labels
end

local function walk(id, stack, book)
	if stack[id] == "gray" then
		return T("ui.ssh.jumpCycle")
	end
	if stack[id] == "black" then
		return nil
	end
	stack[id] = "gray"
	local profile = store.find(book, id)
	if not profile then
		profile = store.peek_ephemeral(id)
	end
	if not profile then
		return T("ui.ssh.jumpMissing")
	end
	if not ok_host(profile.host) then
		local label = if profile.name ~= "" then profile.name else profile.id
		return T("ui.ssh.jumpHostname", { name = label })
	end
	for _, token in store.jump_tokens(profile) do
		local other, err = store.lookup(book, token)
		if err then
			return err
		end
		if other then
			local cycle = walk(other.id, stack, book)
			if cycle then
				return cycle
			end
		end
	end
	stack[id] = "black"
	return nil
end

local function check_env(line)
	local key, value = line:match("^([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
	if not key or value:find("[%s\r\n#\"]") then
		return T("ui.ssh.environment")
	end
	return nil
end

local function check_extra(line)
	local keyword, value = line:match("^([A-Za-z][A-Za-z0-9]*)%s+(.+)$")
	if not keyword or not value or bad_line(value) or value:find("#", 1, true) then
		return T("ui.ssh.extraFormat")
	end
	if not EXTRA_OK[keyword] then
		return T("ui.ssh.extraUnsupported", { keyword = keyword })
	end
	return nil
end
-- Ignore trailing terminal cell padding, but keep case and leading text literal.
function M.prompt_suffix(text)
	return (text:gsub(" +$", ""))
end

function M.login_secret_id(profile_id, step_id)
	if type(profile_id) ~= "string" or not profile_id:match("^%w+$") or type(step_id) ~= "string" or not step_id:match("^%w+$") or #step_id > 32 then
		return nil
	end
	local id = profile_id .. (if step_id == "login" then "login" else "l" .. step_id)
	return if M.secret_name(id) then id else nil
end

-- Automation is optional and must never prevent a usable manual SSH connection.
function M.login_problems(profile)
	local steps = profile.loginSteps
	if steps == nil then
		return nil
	end
	if type(steps) ~= "table" then
		return T("ui.ssh.scriptArray")
	end
	local count = 0
	for key in steps do
		if type(key) ~= "number" or key % 1 ~= 0 or key < 1 then
			return T("ui.ssh.scriptArray")
		end
		count += 1
	end
	if count == 0 then
		return nil
	end
	if count > 32 then
		return T("ui.stepLimit")
	end
	local used = {}
	for index = 1, count do
		local step = steps[index]
		if type(step) ~= "table" then
			return T("ui.ssh.rowFields", { n = index })
		end
		if type(step.id) ~= "string" or not step.id:match("^%w+$") or #step.id > 32 or used[step.id] then
			return T("ui.ssh.rowId", { n = index })
		end
		used[step.id] = true
		if type(step.expect) ~= "string" or #step.expect > 256 or step.expect:find("[%c]") then
			return T("ui.ssh.rowExpect", { n = index })
		end
		if type(step.secret) ~= "boolean" or type(step.send) ~= "string" then
			return T("ui.ssh.rowSecret", { n = index })
		end
		if step.secret then
			if store.trim(step.expect) == "" then
				return T("ui.ssh.rowPrompt", { n = index })
			end
			if step.send ~= "" then
				return T("ui.ssh.rowKeychain", { n = index })
			end
			-- New editor candidates receive their profile id only after validation.
			if profile.id ~= "" and not M.login_secret_id(profile.id, step.id) then
				return T("ui.ssh.rowCredential", { n = index })
			end
		elseif store.trim(step.send) == "" or #step.send > 2000 or step.send:find("[%c]") then
			return T("ui.ssh.rowSend", { n = index })
		end
		if index == 1 then
			local initial = store.trim(M.prompt_suffix(step.expect)):lower()
			if initial:match("^[%$#>]+$") or initial:find("login:", 1, true) or initial:find("username:", 1, true) or initial:find("password", 1, true) or initial:find("passphrase", 1, true) then
				return T("ui.ssh.firstExpect")
			end
		end
	end
	local seconds = tonumber(profile.loginTimeout)
	if not seconds or seconds ~= seconds or seconds % 1 ~= 0 or seconds < 1 or seconds > 300 then
		return T("ui.ssh.loginTimeout")
	end
	return nil
end


function M.problems(profile, book)
	store.normalize(profile)
	if profile.name == "" then
		return T("ui.ssh.name"), "name"
	end
	if profile.name:find(",") then
		return T("ui.ssh.nameComma"), "name"
	end
	if not ok_host(profile.host) then
		return T("ui.ssh.hostname"), "host"
	end
	if profile.port < 1 or profile.port > 65535 then
		return T("ui.ssh.port"), "port"
	end
	if not ok_user(profile.user) then
		return T("ui.ssh.unsupportedUser"), "user"
	end
	for _, field in command_fields do
		if bad_line(profile[field]) then
			return T("ui.ssh.lineBreak"), field
		end
	end
	for _, field in command_fields do
		if profile[field]:find("#", 1, true) then
			return T("ui.ssh.hash"), field
		end
	end
	if profile.proxyCommand ~= "" and #store.jump_tokens(profile) > 0 then
		return T("ui.ssh.proxyConflict"), "proxyJump"
	end
	if profile.keepalive < 0 or profile.keepalive > 86400 then
		return T("ui.ssh.keepalive"), "keepalive"
	end
	for _, line in profile.localForwards do
		if not ok_forward(line) then
			return T("ui.ssh.localForward", { line = line }), "localForwards"
		end
	end
	for _, line in profile.remoteForwards do
		if not ok_forward(line) then
			return T("ui.ssh.remoteForward", { line = line }), "remoteForwards"
		end
	end
	for _, line in profile.dynamicForwards do
		if not ok_forward(line) then
			return T("ui.ssh.dynamicForward", { line = line }), "dynamicForwards"
		end
	end
	for _, line in profile.env do
		local err = check_env(line)
		if err then
			return err, "env"
		end
	end
	for _, line in profile.extra do
		local err = check_extra(line)
		if err then
			return err, "extra"
		end
	end
	local spec, err = M.jump_spec(profile, book)
	if not err and spec ~= nil then
		err = walk(profile.id, {}, book)
	end
	return err, if err then "proxyJump" else nil
end

local function qcfg(text)
	if tostring(text):find("[%s#\"']") then
		return '"' .. tostring(text):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
	end
	return tostring(text)
end

local function emit(lines, key, value)
	table.insert(lines, "  " .. key .. " " .. value)
end

-- OpenSSH's implicit ProxyCommand does not quote the inherited -F path.
-- Use a relative -F for the child so any remaining -J hops inherit a safe path.
local function jump_command(path, jump, profile)
	if tern.runtime.os == "windows" or jump:lower() == "none" or not path:find("[^%w_./%-]") then
		return nil
	end
	local dir, file = path:match("^(.*)/([^/]+)$")
	if not dir or dir == "" or not file then
		return nil
	end
	local prefix, last = jump:match("^(.*),([^,]+)$")
	local hop = M.parse_target(last or jump)
	if not hop then
		return nil
	end
	local args = { "ssh", "-F", sh_quote("./" .. file), "-W", sh_quote("[" .. profile.host .. "]:" .. profile.port) }
	if prefix then
		table.insert(args, "-J " .. sh_quote(prefix))
	end
	if hop.user ~= "" then
		table.insert(args, "-l " .. sh_quote(hop.user))
	end
	if (last or jump):match(":%d+$") then
		table.insert(args, "-p " .. hop.port)
	end
	table.insert(args, "-- " .. sh_quote(hop.host))
	local command = "cd " .. sh_quote(dir) .. " && exec " .. table.concat(args, " ")
	return "sh -c " .. (sh_quote(command):gsub("%%", "%%%%"))
end

local function emit_profile(lines, profile, book, target_id, mode, path)
	local is_target = profile.id == target_id
	table.insert(lines, "")
	table.insert(lines, "Host " .. M.alias(profile))
	-- HostName expands % tokens; an IPv6 zone (fe80::1%en0) needs %% to survive.
	emit(lines, "HostName", qcfg((profile.host:gsub("%%", "%%%%"))))
	if profile.user ~= "" then
		emit(lines, "User", qcfg(profile.user))
	end
	if profile.port ~= 22 then
		emit(lines, "Port", tostring(profile.port))
	end
	if profile.identity ~= "" then
		emit(lines, "IdentityFile", qcfg(profile.identity))
		emit(lines, "IdentitiesOnly", "yes")
	end
	if profile.agent or not profile.useDefaults then
		emit(lines, "ForwardAgent", if profile.agent then "yes" else "no")
	end
	if is_target and mode ~= "sftp" and (profile.x11 or not profile.useDefaults) then
		emit(lines, "ForwardX11", if profile.x11 then "yes" else "no")
	end
	local jump = M.jump_spec(profile, book)
	local proxy = if jump and jump ~= "" then jump_command(path, jump, profile) else nil
	if proxy then
		emit(lines, "ProxyCommand", proxy)
	elseif jump and jump ~= "" then
		emit(lines, "ProxyJump", jump)
	end
	local control = if profile.multiplex then M.control_path() else nil
	if control and proxy then
		-- %C includes ProxyJump, but not ProxyCommand; keep different routes apart.
		local key = tern.sha256(table.concat({ profile.user, profile.host, tostring(profile.port), jump }, "\n")):sub(1, 40)
		control = control:gsub("%%C", key)
	end
	if profile.proxyCommand ~= "" then
		emit(lines, "ProxyCommand", profile.proxyCommand)
	end
	local keepalive = if profile.keepalive > 0 then profile.keepalive else 30
	emit(lines, "ServerAliveInterval", tostring(keepalive))
	emit(lines, "ServerAliveCountMax", "3")
	if profile.acceptNew then
		emit(lines, "StrictHostKeyChecking", "accept-new")
	end
	if is_target and mode ~= "sftp" then
		for _, line in profile.localForwards do
			emit(lines, "LocalForward", line)
		end
		for _, line in profile.remoteForwards do
			emit(lines, "RemoteForward", line)
		end
		for _, line in profile.dynamicForwards do
			emit(lines, "DynamicForward", line)
		end
	end
	if is_target and mode == "shell" and profile.remoteCommand ~= "" then
		emit(lines, "RemoteCommand", profile.remoteCommand)
		emit(lines, "RequestTTY", "yes")
	end
	for _, line in profile.env do
		emit(lines, "SetEnv", line)
	end
	if is_target and mode == "forward" then
		emit(lines, "ExitOnForwardFailure", "yes")
		emit(lines, "ControlMaster", "no")
		emit(lines, "ControlPath", "none")
	elseif mode == "sftp" then
		if control then
			local has_forwards_or_x11 = is_target and (
				profile.x11 == true
				or #(profile.localForwards or {}) > 0
				or #(profile.remoteForwards or {}) > 0
				or #(profile.dynamicForwards or {}) > 0
			)
			if has_forwards_or_x11 then
				emit(lines, "ControlMaster", "no")
				emit(lines, "ControlPath", qcfg(control))
			else
				emit(lines, "ControlMaster", "auto")
				emit(lines, "ControlPath", qcfg(control))
				emit(lines, "ControlPersist", "10m")
			end
		else
			emit(lines, "ControlMaster", "no")
			emit(lines, "ControlPath", "none")
		end
	else
		if control then
			emit(lines, "ControlMaster", "auto")
			emit(lines, "ControlPath", qcfg(control))
			emit(lines, "ControlPersist", "10m")
		end
	end
	for _, line in profile.extra do
		table.insert(lines, "  " .. line)
	end
end

local function export_alias(profile)
	local raw = store.trim(profile.name)
	if raw == "" or raw:find("[%s#\"',]") or raw:sub(1, 1) == "-" then
		return M.alias(profile)
	end
	return raw
end

function M.export_config(book)
	local profiles = store.profiles(book)
	if #profiles == 0 then
		return nil, 0
	end
	local lines = {
		"# Exported by SSH Manager for Tern",
		"# Passwords and login-script secrets are stored in the system keychain and are not included.",
	}
	for _, profile in profiles do
		table.insert(lines, "")
		if profile.group ~= "" then
			table.insert(lines, "# Group: " .. profile.group)
		end
		table.insert(lines, "Host " .. export_alias(profile))
		emit(lines, "HostName", qcfg((profile.host:gsub("%%", "%%%%"))))
		if profile.user ~= "" then
			emit(lines, "User", qcfg(profile.user))
		end
		if profile.port ~= 22 then
			emit(lines, "Port", tostring(profile.port))
		end
		if profile.identity ~= "" then
			emit(lines, "IdentityFile", qcfg(profile.identity))
			emit(lines, "IdentitiesOnly", "yes")
		end
		if profile.agent then emit(lines, "ForwardAgent", "yes") end
		if profile.x11 then emit(lines, "ForwardX11", "yes") end
		local jumps = {}
		for _, token in store.jump_tokens(profile) do
			local other = store.lookup(book, token)
			table.insert(jumps, if other then export_alias(other) else token)
		end
		if #jumps > 0 then
			emit(lines, "ProxyJump", table.concat(jumps, ","))
		end
		if profile.proxyCommand ~= "" then
			emit(lines, "ProxyCommand", profile.proxyCommand)
		end
		if profile.keepalive > 0 then
			emit(lines, "ServerAliveInterval", tostring(profile.keepalive))
			emit(lines, "ServerAliveCountMax", "3")
		end
		if profile.acceptNew then
			emit(lines, "StrictHostKeyChecking", "accept-new")
		end
		for _, line in profile.localForwards do emit(lines, "LocalForward", line) end
		for _, line in profile.remoteForwards do emit(lines, "RemoteForward", line) end
		for _, line in profile.dynamicForwards do emit(lines, "DynamicForward", line) end
		if profile.remoteCommand ~= "" then
			emit(lines, "RemoteCommand", profile.remoteCommand)
			emit(lines, "RequestTTY", "yes")
		end
		for _, line in profile.env do emit(lines, "SetEnv", line) end
		for _, line in profile.extra do table.insert(lines, "  " .. line) end
	end
	return table.concat(lines, "\n") .. "\n", #profiles
end

function M.argv(profile, config_path, mode)
	if mode == "forward" then
		return { "ssh", "-N", "-F", config_path, M.alias(profile) }
	end
	return { "ssh", "-F", config_path, M.alias(profile) }
end

-- A unix socket path holds 104 bytes on macOS (108 on Linux), and the master
-- first binds "<path>.<16 random chars>". %C alone is 40 hex characters, so
-- the plugin data directory is far too deep; ~/.ssh is short and private,
-- unlike /tmp, where another user could plant a socket at a predictable name.
-- Nil when even that would not fit: multiplexing is then left off.
function M.control_path()
	local home = M.home()
	if not home or tern.runtime.os == "windows" then
		return nil
	end
	local path = home .. "/.ssh/tsm-%C"
	if #path - 2 + 40 + 17 >= 104 then
		return nil
	end
	return path
end

function M.password_chain(profile, book)
	local chain = {}
	local extra = 0
	local function add(id, seen)
		if seen[id] then
			return
		end
		seen[id] = true
		local other = store.find(book, id) or store.peek_ephemeral(id)
		if not other then
			return
		end
		for _, token in store.jump_tokens(other) do
			local hop = store.lookup(book, token)
			if hop then
				add(hop.id, seen)
			else
				extra += 1
			end
		end
		if other.proxyCommand ~= "" then
			extra += 1
		end
		table.insert(chain, other)
	end
	add(profile.id, {})
	local out = {}
	for _, other in chain do
		if other.password == true then
			table.insert(out, { id = other.id, user = other.user, host = other.host })
		end
	end
	-- Only a lone host may answer an unlabelled prompt: with any other hop,
	-- that prompt could come from a server that must not see this password.
	-- ~/.ssh/config pulled in by useDefaults may add a ProxyJump of its own.
	if #out == 1 and #chain == 1 and extra == 0 and not profile.useDefaults then
		out[1].solo = true
	end
	return out
end

-- OpenSSH labels a password prompt "user@host's password:" and prefixes
-- keyboard-interactive prompts with "(user@host) ". Helpers match a needle
-- only at the start of the prompt, and each needle ends in ' or ), so
-- 10.0.0.1 never answers 10.0.0.10. An unlabelled prompt gets nothing unless
-- the connection has a single hop.
local function askpass_arms(entries)
	local arms = {}
	local fallback = nil
	for _, entry in entries do
		if type(entry.id) == "string" and entry.id:match("^%w+$") and type(entry.secret) == "string" and entry.secret ~= "" and not entry.secret:find("[\r\n]") then
			if entry.solo == true and #entries == 1 then
				fallback = entry
			end
			-- With no User, ssh logs in as the local account and names it.
			local user = if entry.user ~= "" then entry.user else (tern.getenv("USER") or tern.getenv("USERNAME") or "")
			if user ~= "" then
				local who = user .. "@" .. string.lower(entry.host)
				table.insert(arms, { needle = who .. "'s password", id = entry.id })
				table.insert(arms, { needle = "(" .. who .. ")", id = entry.id })
			end
		end
	end
	table.sort(arms, function(a, b)
		return #a.needle > #b.needle
	end)
	return arms, fallback
end

local function cmd_needle(text)
	if type(text) ~= "string" or text == "" or #text > 300 then
		return nil
	end
	if text:find("[^%w%._:@%-%(%)' %%+]") then
		return nil
	end
	return text
end

-- Windows OpenSSH delivers every prompt, including the multiline host-key
-- question, as argv to SSH_ASKPASS. helper-<hash>.exe is compiled locally with
-- the .NET Framework compiler; the plugin does not ship a binary. Rules
-- list password-file paths only. A host-key question never reads them.
local HELPER_CS = [==[
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

static class Ask {
    const uint GENERIC_READ = 0x80000000;
    const uint GENERIC_WRITE = 0x40000000;
    const uint SHARE = 3;
    const uint OPEN_EXISTING = 3;
    static readonly IntPtr Invalid = new IntPtr(-1);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool WriteConsoleW(IntPtr h, string s, uint n, out uint written, IntPtr reserved);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool ReadConsoleW(IntPtr h, StringBuilder buf, uint n, out uint read, IntPtr reserved);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetConsoleMode(IntPtr h, out uint mode);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetConsoleMode(IntPtr h, uint mode);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);

    static bool HostKey(string prompt) {
        if (string.Equals(Environment.GetEnvironmentVariable("SSH_ASKPASS_PROMPT"), "confirm", StringComparison.OrdinalIgnoreCase))
            return true;
        return prompt.IndexOf("continue connecting", StringComparison.OrdinalIgnoreCase) >= 0
            || prompt.IndexOf("authenticity of host", StringComparison.OrdinalIgnoreCase) >= 0
            || prompt.IndexOf("or the fingerprint", StringComparison.OrdinalIgnoreCase) >= 0;
    }

    static bool WriteAll(IntPtr handle, string text) {
        uint written;
        for (int i = 0; i < text.Length; ) {
            int n = Math.Min(4000, text.Length - i);
            if (!WriteConsoleW(handle, text.Substring(i, n), (uint)n, out written, IntPtr.Zero)) return false;
            i += n;
        }
        return true;
    }

    static int Emit(string path) {
        byte[] data;
        try { data = File.ReadAllBytes(path); }
        catch { return 1; }
        if (data.Length == 0) return 1;
        using (var stdout = Console.OpenStandardOutput()) {
            stdout.Write(data, 0, data.Length);
            stdout.Flush();
        }
        return 0;
    }

    static int Password(string prompt) {
        string rulesPath = Environment.GetEnvironmentVariable("SSH_MANAGER_ASKPASS");
        if (string.IsNullOrEmpty(rulesPath)) return 1;
        string[] lines;
        try { lines = File.ReadAllLines(rulesPath); }
        catch { return 1; }
        string fallback = null;
        foreach (string raw in lines) {
            if (raw.Length == 0 || raw[0] == '#') continue;
            string[] parts = raw.Split('\t');
            if (parts.Length == 3 && parts[0] == "P") {
                if (prompt.StartsWith(parts[1], StringComparison.OrdinalIgnoreCase)) return Emit(parts[2]);
            } else if (parts.Length == 2 && parts[0] == "F") {
                fallback = parts[1];
            }
        }
        return fallback == null ? 1 : Emit(fallback);
    }

    static int WriteAnswer(string line) {
        if (line == null || line.Length == 0) return 1;
        using (var stdout = Console.OpenStandardOutput()) {
            byte[] data = new UTF8Encoding(false).GetBytes(line + "\n");
            stdout.Write(data, 0, data.Length);
            stdout.Flush();
        }
        return 0;
    }

    static void WakeTern() {
        try {
            if (string.Equals(Environment.GetEnvironmentVariable("SSH_MANAGER_REMOTE_READY"), "1", StringComparison.Ordinal))
                return;
            string ternExe = Environment.GetEnvironmentVariable("TERN_EXE");
            if (string.IsNullOrEmpty(ternExe)) return;
            var psi = new ProcessStartInfo();
            psi.FileName = ternExe;
            psi.Arguments = "ctl plugins run plugin.ssh-manager.SSH_MANAGER_HOSTKEY_WAKE";
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.EnvironmentVariables["TERN_PANE"] = "";
            string wk = Environment.GetEnvironmentVariable("SSH_MANAGER_WINDOW") ?? "";
            psi.EnvironmentVariables["TERN_WINDOW_KEY"] = wk;
            using (var p = Process.Start(psi)) {
                if (p != null) p.WaitForExit(1500);
            }
        } catch {}
    }

    static int HostDialog(string prompt) {
        if (string.Equals(Environment.GetEnvironmentVariable("TSM_HOSTKEY_PROBE"), "1", StringComparison.Ordinal))
            return WriteAnswer("no");
        string rules = Environment.GetEnvironmentVariable("SSH_MANAGER_ASKPASS");
        if (string.IsNullOrEmpty(rules)) return 1;
        string dir = Path.GetDirectoryName(rules);
        if (string.IsNullOrEmpty(dir)) return 1;
        string nonce = Guid.NewGuid().ToString("N");
        string req = Path.Combine(dir, "hostkey-" + nonce + ".req");
        string tmp = req + ".tmp";
        string ans = Path.Combine(dir, "hostkey-" + nonce + ".ans");
        string shown = prompt.Replace("\r\n", "\n").Replace("\r", "\n");
        try {
            if (File.Exists(ans)) File.Delete(ans);
            if (File.Exists(tmp)) File.Delete(tmp);
            File.WriteAllText(tmp, nonce + "\n" + shown, new UTF8Encoding(false));
            File.Move(tmp, req);
        } catch {
            try { if (File.Exists(tmp)) File.Delete(tmp); } catch {}
            return 1;
        }
        WakeTern();
        var start = DateTime.UtcNow;
        while ((DateTime.UtcNow - start).TotalMinutes < 5) {
            if (File.Exists(ans)) {
                string text = "";
                try { text = File.ReadAllText(ans, Encoding.UTF8).Trim(); }
                catch { System.Threading.Thread.Sleep(50); continue; }
                string prefix = nonce + " ";
                if (text.StartsWith(prefix, StringComparison.Ordinal)) {
                    try { File.Delete(ans); } catch {}
                    try { File.Delete(req); } catch {}
                    return WriteAnswer(text.Substring(prefix.Length).Trim().ToLowerInvariant() == "yes" ? "yes" : "no");
                }
            }
            System.Threading.Thread.Sleep(100);
        }
        try { File.Delete(req); } catch {}
        return WriteAnswer("no");
    }

    static int Confirm(string prompt) {
        bool isHostKey = HostKey(prompt);
        if (isHostKey) {
            int dialog = HostDialog(prompt);
            if (dialog == 0) return 0;
        }
        IntPtr hin = CreateFileW("CONIN$", GENERIC_READ | GENERIC_WRITE, SHARE, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
        IntPtr hout = CreateFileW("CONOUT$", GENERIC_WRITE, SHARE, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
        if (hin == Invalid || hout == Invalid) {
            if (hin != Invalid) CloseHandle(hin);
            if (hout != Invalid) CloseHandle(hout);
            Console.Error.WriteLine("Could not read a host-key answer from this terminal.");
            return 1;
        }
        uint mode = 0;
        bool hasMode = GetConsoleMode(hin, out mode);
        bool wrotePrompt = false;
        try {
            if (hasMode) {
                uint nextMode = isHostKey ? (mode | 1u | 2u | 4u) : ((mode | 1u | 2u) & ~4u);
                SetConsoleMode(hin, nextMode);
            }
            string shown = prompt.Replace("\r\n", "\n").Replace("\n", "\r\n");
            wrotePrompt = WriteAll(hout, shown);
            if (!wrotePrompt) return 1;
            var buf = new StringBuilder(1024);
            uint read;
            if (!ReadConsoleW(hin, buf, 1023, out read, IntPtr.Zero)) return 1;
            string line = buf.ToString(0, (int)read);
            while (line.Length > 0 && (line[line.Length - 1] == '\r' || line[line.Length - 1] == '\n'))
                line = line.Substring(0, line.Length - 1);
            return WriteAnswer(line);
        } finally {
            if (!isHostKey && wrotePrompt) WriteAll(hout, "\r\n");
            if (hasMode) SetConsoleMode(hin, mode);
            CloseHandle(hin);
            CloseHandle(hout);
        }
    }

    static int Main(string[] args) {
        string prompt = args.Length == 0 ? "" : string.Join(" ", args);
        try {
            if (prompt.IndexOf("password", StringComparison.OrdinalIgnoreCase) >= 0 && !HostKey(prompt))
                return Password(prompt);
            return Confirm(prompt);
        } catch {
            return 1;
        }
    }
}
]==]

local function csc_path()
	local windir = tern.getenv("SystemRoot") or tern.getenv("WINDIR") or "C:\\Windows"
	for _, name in { "Framework64", "Framework" } do
		local path = windir .. "\\Microsoft.NET\\" .. name .. "\\v4.0.30319\\csc.exe"
		if tern.fs.exists(path) then
			return path
		end
	end
	return nil
end

local function helper_names()
	local hash = (if tern.sha256 then tern.sha256(HELPER_CS) else tostring(#HELPER_CS)):sub(1, 16)
	return "helper-" .. hash .. ".exe", "helper-" .. hash .. ".cs"
end

local function write_helper_path(dir, win_exe, on_done: (() -> ())?)
	local path_file = dir .. "/helper.path"
	local same, current = pcall(tern.fs.read, path_file, #win_exe + 4)
	if not same or current ~= win_exe then
		fs_compat.write(path_file, win_exe, function()
			if on_done then on_done() end
		end)
		return
	end
	if on_done then on_done() end
end

local function clean_stale_helpers(dir, exe_name, cs_name)
	local ok, items = pcall(tern.fs.list, dir)
	if not ok or type(items) ~= "table" then return end
	for _, name in items do
		if name ~= exe_name and name ~= cs_name and (name:match("^helper%-.+%.exe$") or name:match("^helper%-.+%.cs$")) then
			pcall(tern.fs.remove, dir .. "/" .. name)
		end
	end
end

local function ensure_helper(done: (err: string?, cx: any?) -> (), cx: any?)
	local dir = tern.plugin.data .. "/askpass"
	local exe_name, cs_name = helper_names()
	local exe = dir .. "/" .. exe_name
	local win_exe = exe:gsub("/", "\\")
	if tern.fs.exists(exe) then
		write_helper_path(dir, win_exe, function()
			done(nil, cx)
		end)
		return
	end
	local csc = csc_path()
	if not csc then
		done(T("ui.ssh.compiler"), cx)
		return
	end
	if not tern.fs.exists(dir) then
		pcall(tern.fs.mkdir, dir)
	end
	local cs_path = dir .. "/" .. cs_name
	local cs = cs_path:gsub("/", "\\")
	local function compile_helper()
		local ok_run, run_err = pcall(function()
			tern.process.run({ csc, "/nologo", "/optimize", "/target:exe", "/out:" .. win_exe, cs }):next(function(result, err, cx2)
				if dead_cx(cx2) then return end
				if err or not result or result.status ~= 0 or not tern.fs.exists(exe) then
					local detail = err
					if not detail and result then
						detail = if result.stderr and result.stderr ~= "" then result.stderr else result.stdout
					end
					done(detail or T("ui.ssh.compileHelper"), cx2)
					return
				end
				write_helper_path(dir, win_exe, function()
					clean_stale_helpers(dir, exe_name, cs_name)
					done(nil, cx2)
				end)
			end)
		end)
		if not ok_run then
			done(tostring(run_err or T("ui.ssh.compileHelper")), cx)
		end
	end
	if not tern.fs.exists(cs_path) then
		fs_compat.write(cs_path, HELPER_CS, function(ok, w_err)
			if not ok then
				done(tostring(w_err or T("ui.ssh.compileHelper")), cx)
				return
			end
			compile_helper()
		end)
		return
	end
	compile_helper()
end
M.ensure_helper = ensure_helper

--- Resolves the Windows askpass helper executable path if already built on disk.
function M.helper_exe_path(): string?
	local dir = tern.plugin.data .. "/askpass"
	local exe_name = helper_names()
	local primary = dir .. "/" .. exe_name
	if tern.fs.exists(primary) then
		return (primary:gsub("/", "\\"))
	end
	local ok_read, raw_path = pcall(tern.fs.read, dir .. "/helper.path", 4096)
	if ok_read and type(raw_path) == "string" then
		local trimmed = store.trim(raw_path)
		if trimmed ~= "" and tern.fs.exists(trimmed) then
			return (trimmed:gsub("/", "\\"))
		end
	end
	local ok_list, items = pcall(tern.fs.list, dir)
	if ok_list and type(items) == "table" then
		for _, name in items do
			if type(name) == "string" and name ~= "helper-4.exe" and name:match("^helper%-.+%.exe$") then
				local candidate = dir .. "/" .. name
				if tern.fs.exists(candidate) then
					return (candidate:gsub("/", "\\"))
				end
			end
		end
	end
	local legacy = dir .. "/helper-4.exe"
	if tern.fs.exists(legacy) then
		return (legacy:gsub("/", "\\"))
	end
	return nil
end

local function write_askpass_script(profile_id, entries, files)
	if type(profile_id) ~= "string" or not profile_id:match("^%w+$") then
		return nil, T("ui.ssh.badProfileId")
	end
	local dir = tern.plugin.data .. "/askpass"
	local bad_dir = if tern.runtime.os == "windows" then '[&%%!"\r\n]' else "[\r\n%z]"
	if dir:find(bad_dir) then
		return nil, T("ui.ssh.askpassPath")
	end
	local arms, fallback = askpass_arms(entries)
	if tern.runtime.os == "windows" then
		local root = dir:gsub("/", "\\")
		local rules = {}
		for _, arm in arms do
			local needle = cmd_needle(arm.needle)
			if needle then
				table.insert(rules, "P\t" .. needle .. "\t" .. root .. "\\pw-" .. arm.id)
			end
		end
		if fallback then
			table.insert(rules, "F\t" .. root .. "\\pw-" .. fallback.id)
		end
		local path = dir .. "/ask-" .. profile_id .. ".rules"
		local text = table.concat(rules, "\r\n") .. "\r\n"
		if files then table.insert(files, { path = path, text = text }) else tern.fs.write(path, text) end
		local exe_name, cs_name = helper_names()
		if files and not tern.fs.exists(dir .. "/" .. exe_name) then
			table.insert(files, { path = dir .. "/" .. cs_name, text = HELPER_CS })
		end
		return path, nil
	end
	local lines = {
		"#!/bin/sh",
		"prompt=$1",
		'dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd) || exit 1',
		"if [ \"${SSH_ASKPASS_PROMPT:-}\" = \"confirm\" ] || printf '%s' \"$prompt\" | grep -qi -e 'continue connecting' -e 'authenticity of host' -e 'or the fingerprint'; then",
		"  if [ \"${TSM_HOSTKEY_PROBE:-}\" = \"1\" ]; then",
		"    printf 'no\\n'",
		"    exit 0",
		"  fi",
		"  nonce=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d '[:space:]')",
		"  [ -n \"$nonce\" ] || exit 1",
		"  req=$dir/hostkey-$nonce.req",
		"  ans=$dir/hostkey-$nonce.ans",
		"  rm -f -- \"$ans\"",
		"  tmp=$req.$$",
		"  { printf '%s\\n' \"$nonce\"; printf '%s' \"$prompt\"; } > \"$tmp\" && mv -f -- \"$tmp\" \"$req\" || exit 1",
		"  if [ \"${SSH_MANAGER_REMOTE_READY:-}\" != \"1\" ] && [ -n \"${TERN_EXE:-}\" ]; then",
		"    TERN_PANE= TERN_WINDOW_KEY=\"${SSH_MANAGER_WINDOW:-}\" \"$TERN_EXE\" ctl plugins run plugin.ssh-manager.SSH_MANAGER_HOSTKEY_WAKE >/dev/null 2>&1 || true",
		"  fi",
		"  if sleep 0.1 2>/dev/null; then step_sleep='sleep 0.1'; limit=3000; else step_sleep='sleep 1'; limit=300; fi",
		"  i=0",
		"  while [ \"$i\" -lt \"$limit\" ]; do",
		"    if [ -f \"$ans\" ]; then",
		"      text=$(tr -d '\\r' < \"$ans\")",
		"      case \"$text\" in",
		"        \"$nonce \"*)",
		"          rest=${text#\"$nonce \"}",
		"          rm -f -- \"$ans\" \"$req\"",
		"          printf '%s' \"$rest\" | grep -qi '^yes$' && printf 'yes\\n' || printf 'no\\n'",
		"          exit 0",
		"          ;;",
		"      esac",
		"    fi",
		"    $step_sleep",
		"    i=$((i + 1))",
		"  done",
		"  rm -f -- \"$req\"",
		"  printf 'no\\n'",
		"  exit 0",
		"fi",
		"if printf '%s' \"$prompt\" | grep -qi password; then",
		"  :",
		"elif [ -r /dev/tty ]; then",
		"  old_tty=$(stty -g </dev/tty 2>/dev/null || true)",
		"  trap '[ -n \"$old_tty\" ] && stty \"$old_tty\" </dev/tty 2>/dev/null || stty echo </dev/tty 2>/dev/null || true' EXIT INT TERM",
		"  stty -echo </dev/tty 2>/dev/null || true",
		"  printf '%s' \"$prompt\" >/dev/tty",
		"  if ! IFS= read -r line </dev/tty; then",
		"    printf '\\n' >/dev/tty 2>/dev/null || true",
		"    exit 1",
		"  fi",
		"  printf '\\n' >/dev/tty",
		"  [ -n \"$old_tty\" ] && stty \"$old_tty\" </dev/tty 2>/dev/null || stty echo </dev/tty 2>/dev/null || true",
		"  trap - EXIT INT TERM",
		"  printf '%s\\n' \"$line\"",
		"  exit 0",
		"else",
		"  exit 1",
		"fi",
	}
	-- The label OpenSSH adds opens the prompt; text a server puts after it
	-- must not be able to name another hop, so only a prefix counts.
	table.insert(lines, "lower=$(printf '%s' \"$prompt\" | tr '[:upper:]' '[:lower:]')")
	for _, arm in arms do
		table.insert(lines, "case $lower in " .. sh_quote(string.lower(arm.needle)) .. "*)")
		table.insert(lines, '  if [ -r "$dir/pw-' .. arm.id .. '" ]; then cat -- "$dir/pw-' .. arm.id .. '"; exit 0; fi')
		table.insert(lines, "  exit 1")
		table.insert(lines, "esac")
	end
	if fallback then
		table.insert(lines, 'if [ -r "$dir/pw-' .. fallback.id .. '" ]; then cat -- "$dir/pw-' .. fallback.id .. '"; exit 0; fi')
		table.insert(lines, "exit 1")
	else
		table.insert(lines, "exit 1")
	end
	local path = dir .. "/ask-" .. profile_id .. ".sh"
	return path, nil, table.concat(lines, "\n") .. "\n"
end

-- The script and password files are created private under umask 077 and
-- renamed into place; they are never readable by others, not even briefly.
local PRIVATE_WRITE = 'umask 077 && mkdir -p -- "$1" && chmod 700 "$1" && cat > "$2.$$" && chmod 700 "$2.$$" && mv -f -- "$2.$$" "$2"'
local UNIX_ASKPASS_WRITE = table.concat({
	'umask 077 && mkdir -p -- "$1" && chmod 700 "$1" || exit 1',
	'if [ ! -e "$1/.pw-split-v1" ]; then rm -f -- "$1"/ask-*.sh && : > "$1/.pw-split-v1"; fi',
	"tab=$(printf '\\t')",
	'while IFS= read -r line; do',
	'  [ -n "$line" ] || break',
	'  id=${line%%"$tab"*}',
	'  secret=${line#*"$tab"}',
	'  tmp="$1/pw-$id.$$"',
	'  printf \'%s\\n\' "$secret" > "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$1/pw-$id" || exit 1',
	'done',
	'tmp="$2.$$"',
	'cat > "$tmp" && chmod 700 "$tmp" && mv -f -- "$tmp" "$2"',
}, "\n")

function M.write_private(path, text, done)
	local dir = path:match("^(.*)/[^/]+$")
	if not dir then
		tern.timer(0, function(cx) if not dead_cx(cx) then done(T("ui.ssh.badPath"), cx) end end)
		return
	end
	tern.process.run({ "sh", "-c", PRIVATE_WRITE, "sh", dir, path }, { stdin = text }, function(result, cx)
		if dead_cx(cx) then return end
		if result.status ~= 0 then
			done(if result.stderr ~= "" then result.stderr else T("ui.ssh.writePrivate"), cx)
			return
		end
		done(nil, cx)
	end)
end

function M.write_askpass(profile_id, entries, done, skip_helper)
	-- Credentials callbacks only schedule work. Each Windows password file
	-- and helper script is written in a separate callback budget.
	tern.timer(0, function(cx)
		if dead_cx(cx) then return end
		diag.log("askpass", "preparing", profile_id, #entries, "password(s)")
		for _, entry in entries do
			if type(entry.id) ~= "string" or not entry.id:match("^%w+$") or type(entry.secret) ~= "string" or entry.secret == "" or entry.secret:find("[\r\n]") then
				done(nil, T("ui.ssh.badPasswordEntry"), cx)
				return
			end
		end
		local files = if tern.runtime.os == "windows" then {} else nil
		if files then
			for _, entry in entries do
				table.insert(files, { path = tern.plugin.data .. "/askpass/pw-" .. entry.id, text = entry.secret .. "\n" })
			end
		end
		local ok, path, err, text = pcall(write_askpass_script, profile_id, entries, files)
		if not ok then done(nil, T("ui.ssh.passwordHelper"), cx)
		elseif err or not path then done(nil, err or T("ui.ssh.passwordHelper"), cx)
		elseif files then
			write_windows_files(files, function(write_err, fresh)
				if dead_cx(fresh) then return end
				if write_err then done(nil, write_err, fresh); return end
				if skip_helper == true and mux_manager.path() ~= nil then
					done(path, nil, fresh)
					return
				end
				ensure_helper(function(help_err, ready)
					done(if help_err then nil else path, help_err, ready)
				end, fresh)
			end)
		else
			local dir = tern.plugin.data .. "/askpass"
			local all_same = tern.fs.exists(dir .. "/.pw-split-v1")
			if all_same then
				local ok_s, cur_sh = pcall(tern.fs.read, path, #text + 1)
				if not ok_s or cur_sh ~= text then
					all_same = false
				end
			end
			if all_same then
				for _, entry in entries do
					local expected = entry.secret .. "\n"
					local ok_pw, cur_pw = pcall(tern.fs.read, dir .. "/pw-" .. entry.id, #expected + 1)
					if not ok_pw or cur_pw ~= expected then
						all_same = false
						break
					end
				end
			end
			if all_same then
				done(path, nil, cx)
				return
			end
			local payload_parts = {}
			for _, entry in entries do
				table.insert(payload_parts, entry.id .. "\t" .. entry.secret)
			end
			table.insert(payload_parts, "")
			table.insert(payload_parts, text)
			local stdin_payload = table.concat(payload_parts, "\n")
			tern.process.run({ "sh", "-c", UNIX_ASKPASS_WRITE, "sh", dir, path }, { stdin = stdin_payload }, function(result, fresh)
				if dead_cx(fresh) then return end
				if result.status ~= 0 then
					local msg = if result.stderr and result.stderr ~= "" then result.stderr else T("ui.ssh.writePrivate")
					done(nil, msg, fresh)
					return
				end
				done(path, nil, fresh)
			end)
		end
	end)
end

function M.clear_askpass(profile_id)
	if type(profile_id) ~= "string" or not profile_id:match("^%w+$") then
		return
	end
	local dir = tern.plugin.data .. "/askpass/"
	if tern.runtime.os ~= "windows" then
		-- One-time cleanup of legacy ask-*.sh scripts that embedded inline secrets.
		local ask_dir = tern.plugin.data .. "/askpass"
		if tern.fs.exists(ask_dir) and not tern.fs.exists(ask_dir .. "/.pw-split-v1") then
			pcall(tern.process.run, { "sh", "-c", 'umask 077 && rm -f -- "$1"/ask-*.sh && : > "$1/.pw-split-v1"', "sh", ask_dir }, function() end)
		end
		for _, name in { "ask-" .. profile_id .. ".sh", "ask-" .. profile_id .. ".rules", "pw-" .. profile_id } do
			local path = dir .. name
			if tern.fs.exists(path) then
				pcall(tern.fs.remove, path)
			end
		end
		return
	end
	-- Windows rules only name pw-<id> files; the password lives in that file alone.
	for _, name in { "ask-" .. profile_id .. ".cmd", "ask-" .. profile_id .. ".rules", "pw-" .. profile_id } do
		local path = dir .. name
		if tern.fs.exists(path) then
			tern.fs.remove(path)
		end
	end
end

local function str_array(list)
	local out = {}
	if type(list) == "table" then
		for _, item in list do
			if type(item) == "string" and item ~= "" then
				table.insert(out, item)
			end
		end
	end
	return tern.json.array(out)
end

local function build_mux_hop(node)
	return {
		id = tostring(node.id or ""),
		host = tostring(node.host or ""),
		port = tonumber(node.port) or 22,
		user = tostring(node.user or ""),
		identity = tostring(node.identity or ""),
		agent = node.agent == true,
		acceptNew = node.acceptNew == true,
		keepalive = tonumber(node.keepalive) or 0,
	}
end

local function build_mux_hops(profile, book)
	local hops = {}
	local seen: { [string]: boolean } = {}
	if type(profile.id) == "string" and profile.id ~= "" then
		seen[profile.id] = true
	end
	local function append_hops(node)
		for _, token in store.jump_tokens(node) do
			local other = if book then store.lookup(book, token) else nil
			if other then
				if not seen[other.id] then
					seen[other.id] = true
					append_hops(other)
					table.insert(hops, build_mux_hop(other))
				end
			else
				local parsed = M.parse_target(token)
				if parsed then
					table.insert(hops, {
						id = "",
						host = parsed.host,
						port = tonumber(parsed.port) or 22,
						user = parsed.user or "",
						identity = "",
						agent = false,
						acceptNew = false,
						keepalive = 0,
					})
				else
					local at_u, at_h = token:match("^(.+)@([^@]+)$")
					table.insert(hops, {
						id = "",
						host = if at_h then at_h else token,
						port = 22,
						user = if at_u then at_u else "",
						identity = "",
						agent = false,
						acceptNew = false,
						keepalive = 0,
					})
				end
			end
		end
	end
	append_hops(profile)
	return tern.json.array(hops)
end

local function build_mux_spec(profile, book)
	return {
		version = 1,
		id = tostring(profile.id or ""),
		name = tostring(profile.name or ""),
		persistSeconds = 600,
		hops = build_mux_hops(profile, book),
		target = {
			id = tostring(profile.id or ""),
			host = tostring(profile.host or ""),
			port = tonumber(profile.port) or 22,
			user = tostring(profile.user or ""),
			identity = tostring(profile.identity or ""),
			agent = profile.agent == true,
			acceptNew = profile.acceptNew == true,
			keepalive = tonumber(profile.keepalive) or 0,
			remoteCommand = tostring(profile.remoteCommand or ""),
			env = str_array(profile.env),
			localForwards = str_array(profile.localForwards),
			remoteForwards = str_array(profile.remoteForwards),
			dynamicForwards = str_array(profile.dynamicForwards),
		},
	}
end

-- Restored panes and SFTP blocks can outlive both the installer and the
-- profile settings. Never select a transport from the spec's existence alone.
function M.win_mux_launch(profile, book, mode): (string?, string?)
	if not M.win_mux_eligible(profile, book, mode) then return nil, nil end
	local exe = mux_manager.path()
	if not exe then return nil, nil end
	local path = mux_spec_path(profile)
	local expected = tern.json.encode(build_mux_spec(profile, book))
	local ok, current = pcall(tern.fs.read, path, #expected + 1)
	if not ok or current ~= expected then return nil, nil end
	return exe, (path:gsub("/", "\\"))
end

-- With `files` (Windows window half) the config is queued there for
-- write_windows_files instead of written here.
function M.prepare(profile, book, mode, files)
	local err = M.problems(profile, book)
	if err then
		return nil, nil, err
	end
	local chain = {}
	local function add(id, seen)
		if seen[id] then
			return
		end
		seen[id] = true
		local other = store.find(book, id) or store.peek_ephemeral(id)
		if not other then
			return
		end
		for _, token in store.jump_tokens(other) do
			local hop = store.lookup(book, token)
			if hop then
				add(hop.id, seen)
			end
		end
		table.insert(chain, other)
	end
	add(profile.id, {})
	for _, other in chain do
		if other.id ~= profile.id then
			local hop_err = M.problems(other, book)
			if hop_err then
				return nil, nil, other.name .. T("ui.fieldSep") .. hop_err
			end
		end
	end

	local dir = tern.plugin.data .. "/configs"
	if not tern.fs.exists(dir) then
		tern.fs.mkdir(dir)
	end
	local need_cm = false
	for _, other in chain do
		if other.multiplex then
			need_cm = true
		end
	end
	local control = if need_cm and mode ~= "forward" then M.control_path() else nil
	if control then
		local cm = control:match("^(.*)/[^/]+$")
		if cm and not tern.fs.exists(cm) then
			tern.fs.mkdir(cm)
		end
	end
	local path = dir .. "/" .. M.alias(profile) .. "-" .. mode .. ".conf"
	local lines = {
		"# generated by SSH Manager — do not edit",
		"# profile " .. profile.name,
	}
	for _, other in chain do
		-- A hop's remote command would run on the jump connection. Only the
		-- destination keeps one, and only for an interactive shell.
		emit_profile(lines, other, book, profile.id, mode, path)
	end
	local external = false
	for _, other in chain do
		for _, token in store.jump_tokens(other) do
			if token:lower() ~= "none" and not store.lookup(book, token) then
				external = true
				break
			end
		end
		if external then break end
	end
	if profile.useDefaults or external then
		local user_config = M.config_path()
		if user_config and tern.fs.exists(user_config) then
			table.insert(lines, "")
			if profile.useDefaults then
				table.insert(lines, "Match all")
			else
				-- Allow external aliases and their own hops to read the user config,
				-- without applying its defaults to generated profiles.
				local match = { "*" }
				for _, other in chain do table.insert(match, "!" .. M.alias(other)) end
				table.insert(lines, "Match originalhost " .. table.concat(match, ","))
			end
			emit(lines, "Include", qcfg(user_config))
		end
	end
	local body = table.concat(lines, "\n")
	local argv = M.argv(profile, path, mode)
	local use_win_mux = M.can_use_win_mux(profile, book, mode)
	if tern.runtime.os == "windows" then
		prepared_mux_by_config[norm_path(path)] = use_win_mux
	end
	local mux_path = mux_spec_path(profile)
	local mux_body = if use_win_mux then tern.json.encode(build_mux_spec(profile, book)) else nil
	if tern.runtime.os == "windows" and (mode == "shell" or mode == "sftp") and not use_win_mux then
		if tern.fs.exists(mux_path) then
			pcall(tern.fs.remove, mux_path)
		end
	end
	if files then
		table.insert(files, { path = path, text = body })
		if mux_body then
			table.insert(files, { path = mux_path, text = mux_body })
		end
		return path, argv, nil
	end
	local same, current = pcall(tern.fs.read, path, #body + 1)
	if not same or current ~= body then tern.fs.write(path, body) end
	if mux_body then
		local mux_same, mux_current = pcall(tern.fs.read, mux_path, #mux_body + 1)
		if not mux_same or mux_current ~= mux_body then tern.fs.write(mux_path, mux_body) end
	end
	return path, argv, nil
end

function M.write_changed_files(files, done)
	local changed = {}
	for _, file in files or {} do
		local dir = file.path:match("^(.*)[/\\]")
		if dir and not tern.fs.exists(dir) then
			pcall(tern.fs.mkdir, dir)
		end
		local same, current = pcall(tern.fs.read, file.path, #file.text + 1)
		if not same or current ~= file.text then
			table.insert(changed, file)
		end
	end
	if #changed == 0 then
		done(true, nil)
		return
	end
	fs_compat.write_all(changed, done)
end

function M.prepare_async(profile, book, mode, done)
	local files = {}
	local path, argv, err = M.prepare(profile, book, mode, files)
	if err or not path then
		done(nil, nil, err or T("ui.ssh.prepareFiles"))
		return
	end
	M.write_changed_files(files, function(ok, w_err)
		if not ok then
			diag.log("files", "prepare_async write failed", tostring(w_err or ""))
			done(nil, nil, T("ui.ssh.prepareFiles"))
			return
		end
		done(path, argv, nil)
	end)
end

function M.parse_target(text)
	local spec = store.trim(text)
	spec = spec:gsub("^ssh://", "")
	spec = spec:gsub("^[Ss][Ff][Tt][Pp]://", "")
	spec = spec:gsub("/.*$", "")
	if spec == "" then
		return nil, T("ui.ssh.enterHost")
	end
	local user = ""
	-- ssh splits at the last @, so a@b@c is user a@b, which ok_user refuses.
	local at, rest = spec:match("^(.+)@([^@]+)$")
	if at then
		user, spec = at, rest
	end
	local host, port
	if spec:sub(1, 1) == "[" then
		local bracket_host, bracket_port = spec:match("^%[([^%]]+)%]:(%d+)$")
		if bracket_host then
			host, port = bracket_host, tonumber(bracket_port)
		else
			bracket_host = spec:match("^%[([^%]]+)%]$")
			if not bracket_host then
				return nil, T("ui.ssh.ipv6Example")
			end
			host, port = bracket_host, 22
		end
	else
		local colons = select(2, spec:gsub(":", ""))
		if colons > 1 then
			return nil, T("ui.ssh.ipv6Brackets")
		elseif colons == 1 then
			local split_host, split_port = spec:match("^([^:]+):(%d+)$")
			if not split_host then
				return nil, T("ui.ssh.badPort")
			end
			host, port = split_host, tonumber(split_port)
		else
			host, port = spec, 22
		end
	end
	if not ok_host(host) or not port or port < 1 or port > 65535 then
		return nil, T("ui.ssh.badAddress")
	end
	if not ok_user(user) then
		return nil, T("ui.ssh.badUser")
	end
	return { user = user, host = host, port = port }, nil
end

local function strip_comment(line: string)
	local out = {}
	local quote = nil
	for index = 1, #line do
		local char = line:sub(index, index)
		if quote then
			table.insert(out, char)
			if char == quote then
				quote = nil
			end
		elseif char == '"' or char == "'" then
			quote = char
			table.insert(out, char)
		elseif char == "#" then
			break
		else
			table.insert(out, char)
		end
	end
	return store.trim(table.concat(out))
end

local function tokens(text: string)
	local out = {}
	local index = 1
	local last = #text
	while index <= last do
		local char = text:sub(index, index)
		if char == " " or char == "\t" then
			index += 1
		else
			local buf = {}
			local quote = nil
			if char == '"' or char == "'" then
				quote = char
				index += 1
			end
			while index <= last do
				local next_char = text:sub(index, index)
				if quote then
					if next_char == quote then
						index += 1
						break
					end
					table.insert(buf, next_char)
					index += 1
				elseif next_char == " " or next_char == "\t" then
					break
				else
					table.insert(buf, next_char)
					index += 1
				end
			end
			table.insert(out, table.concat(buf))
		end
	end
	return out
end

local function concrete(token)
	if token == "" or token:sub(1, 1) == "!" then
		return false
	end
	return token:find("[%*%?]") == nil
end

local function yes(value)
	local text = value:lower()
	if text == "yes" or text == "true" then
		return true
	end
	if text == "no" or text == "false" then
		return false
	end
	return nil
end

local function dirname(path)
	local parent = path:match("^(.*)[/\\][^/\\]+$")
	if not parent or parent == "" then
		return if path:sub(1, 1) == "/" then "/" else "."
	end
	if parent:match("^%a:$") then
		return parent .. "/"
	end
	return parent
end

local function expand_path(spec, base)
	if spec:sub(1, 2) == "~/" or spec:sub(1, 2) == "~\\" or spec == "~" then
		local home = M.home()
		if not home then
			return nil
		end
		if spec == "~" then
			return home
		end
		return home:gsub("[/\\]+$", "") .. "/" .. spec:sub(3):gsub("\\", "/")
	end
	if spec:sub(1, 1) == "/" or spec:sub(1, 2) == "\\\\" or spec:match("^%a:[/\\]") then
		return (spec:gsub("\\", "/"))
	end
	local clean_base = base:gsub("\\", "/"):gsub("/+$", "")
	if clean_base == "" then
		clean_base = "/"
	end
	return clean_base .. "/" .. spec:gsub("\\", "/")
end

local function glob_to_lua_pattern(seg: string): string
	local out = { "^" }
	local i = 1
	local len = #seg
	while i <= len do
		local ch = seg:sub(i, i)
		if ch == "*" then
			table.insert(out, ".*")
			i += 1
		elseif ch == "?" then
			table.insert(out, ".")
			i += 1
		elseif ch == "[" then
			local j = i + 1
			local neg = false
			if j <= len and (seg:sub(j, j) == "!" or seg:sub(j, j) == "^") then
				neg = true
				j += 1
			end
			if j <= len and seg:sub(j, j) == "]" then
				j += 1
			end
			local close = seg:find("]", j, true)
			if close then
				local inner_start = i + 1 + (if neg then 1 else 0)
				local inner = seg:sub(inner_start, close - 1):gsub("%%", "%%%%")
				table.insert(out, "[" .. (if neg then "^" else "") .. inner .. "]")
				i = close + 1
			else
				table.insert(out, "%[")
				i += 1
			end
		elseif ch:match("[%^%$%(%)%%%.%[%]%*%+%-%?]") then
			table.insert(out, "%" .. ch)
			i += 1
		else
			table.insert(out, ch)
			i += 1
		end
	end
	table.insert(out, "$")
	return table.concat(out)
end

local function expand_include_glob(pattern_path: string, limit: number?): { string }
	local norm = (pattern_path:gsub("\\", "/"))
	if not norm:find("[%*%?%[]") then
		return if tern.fs.exists(norm) then { norm } else {}
	end
	local prefix, rest
	if norm:match("^%a:/") then
		prefix = norm:sub(1, 3)
		rest = norm:sub(4)
	elseif norm:sub(1, 1) == "/" then
		prefix = "/"
		rest = norm:sub(2)
	else
		prefix = "."
		rest = norm
	end
	local segments = {}
	for part in rest:gmatch("[^/]+") do
		table.insert(segments, part)
	end
	local idx = 1
	while idx <= #segments and not segments[idx]:find("[%*%?%[]") do
		local seg = segments[idx]
		prefix = if prefix == "/" or prefix:sub(-1) == "/" then (prefix .. seg) else (prefix .. "/" .. seg)
		idx += 1
	end
	if idx > #segments then
		return if tern.fs.exists(prefix) then { prefix } else {}
	end
	if not tern.fs.exists(prefix) then
		return {}
	end
	local max_files = limit or 64
	local results = {}
	local function walk(dir: string, seg_idx: number, glob_depth: number)
		if #results >= max_files then
			return
		end
		if seg_idx > #segments then
			table.insert(results, dir)
			return
		end
		local seg = segments[seg_idx]
		if not seg:find("[%*%?%[]") then
			local next_path = if dir == "/" or dir:sub(-1) == "/" then (dir .. seg) else (dir .. "/" .. seg)
			if tern.fs.exists(next_path) then
				walk(next_path, seg_idx + 1, glob_depth)
			end
			return
		end
		local ok_list, names = pcall(tern.fs.list, dir)
		if not ok_list or type(names) ~= "table" then
			return
		end
		table.sort(names)
		local pat = glob_to_lua_pattern(seg)
		local allow_dot = seg:sub(1, 1) == "."
		for _, name in names do
			if #results >= max_files then
				break
			end
			if type(name) == "string" and name ~= "." and name ~= ".." and (allow_dot or name:sub(1, 1) ~= ".") and name:match(pat) then
				local next_path = if dir == "/" or dir:sub(-1) == "/" then (dir .. name) else (dir .. "/" .. name)
				if seg_idx == #segments then
					table.insert(results, next_path)
				elseif glob_depth < 4 then
					walk(next_path, seg_idx + 1, glob_depth + 1)
				end
			end
		end
	end
	walk(prefix, idx, 0)
	return results
end

local function new_bucket()
	return {
		hostname = nil,
		user = nil,
		port = nil,
		identity = {},
		proxyJump = nil,
		proxyCommand = nil,
		remoteCommand = nil,
		localForwards = {},
		remoteForwards = {},
		dynamicForwards = {},
		env = {},
		keepalive = nil,
		agent = nil,
		x11 = nil,
		extra = {},
	}
end

local function bucket_profile(name, fields)
	local profile = store.blank()
	profile.name = name
	profile.host = fields.hostname or name
	profile.user = fields.user or ""
	profile.port = fields.port or 22
	if fields.identity[1] then
		profile.identity = fields.identity[1]
	end
	for index = 2, #fields.identity do
		table.insert(profile.extra, "IdentityFile " .. qcfg(fields.identity[index]))
	end
	profile.proxyJump = fields.proxyJump or ""
	profile.proxyCommand = fields.proxyCommand or ""
	profile.remoteCommand = fields.remoteCommand or ""
	profile.localForwards = tern.json.array(fields.localForwards)
	profile.remoteForwards = tern.json.array(fields.remoteForwards)
	profile.dynamicForwards = tern.json.array(fields.dynamicForwards)
	profile.env = tern.json.array(fields.env)
	profile.extra = tern.json.array(profile.extra)
	for _, line in fields.extra do
		table.insert(profile.extra, line)
	end
	profile.keepalive = fields.keepalive or 0
	profile.agent = fields.agent == true
	profile.x11 = fields.x11 == true
	return store.normalize(profile)
end

local function apply_keyword(fields, keyword, rest, stats)
	local value = store.trim(rest)
	if keyword == "hostname" then
		if fields.hostname == nil then
			fields.hostname = tokens(value)[1] or value
		end
	elseif keyword == "user" then
		if fields.user == nil then
			fields.user = tokens(value)[1] or value
		end
	elseif keyword == "port" then
		if fields.port == nil then
			local port = tonumber(tokens(value)[1] or "")
			if port then
				fields.port = port
			end
		end
	elseif keyword == "identityfile" then
		local path = tokens(value)[1]
		if path then
			table.insert(fields.identity, path)
		end
	elseif keyword == "proxyjump" then
		if fields.proxyJump == nil then
			fields.proxyJump = value
		end
	elseif keyword == "proxycommand" then
		if fields.proxyCommand == nil then
			fields.proxyCommand = value
		end
	elseif keyword == "remotecommand" then
		if fields.remoteCommand == nil then
			fields.remoteCommand = value
		end
	elseif keyword == "localforward" then
		table.insert(fields.localForwards, value)
	elseif keyword == "remoteforward" then
		table.insert(fields.remoteForwards, value)
	elseif keyword == "dynamicforward" then
		table.insert(fields.dynamicForwards, value)
	elseif keyword == "serveraliveinterval" then
		if fields.keepalive == nil then
			local seconds = tonumber(tokens(value)[1] or "")
			if seconds then
				fields.keepalive = seconds
			end
		end
	elseif keyword == "forwardagent" then
		if fields.agent == nil then
			local flag = yes(tokens(value)[1] or "")
			if flag ~= nil then
				fields.agent = flag
			end
		end
	elseif keyword == "forwardx11" then
		if fields.x11 == nil then
			local flag = yes(tokens(value)[1] or "")
			if flag ~= nil then
				fields.x11 = flag
			end
		end
	elseif keyword == "setenv" then
		table.insert(fields.env, value)
	else
		local canonical = nil
		for name, _enabled in EXTRA_OK do
			if name:lower() == keyword then
				canonical = name
			end
		end
		if canonical then
			table.insert(fields.extra, canonical .. " " .. value)
		elseif stats then
			stats.ignored += 1
		end
	end
end

function M.parse_config(text, path, depth, seen, stats, by_name, order)
	depth = depth or 0
	seen = seen or {}
	stats = stats or { wild = 0, match = 0, ignored = 0, includes = 0, errors = 0 }
	local is_root = by_name == nil
	by_name = by_name or {}
	order = order or {}
	if seen[path] or depth > 4 then
		return {}, stats
	end
	seen[path] = true
	local physical = {}
	for line in (text .. "\n"):gmatch("(.-)\n") do
		if line:sub(-1) == "\r" then
			line = line:sub(1, -2)
		end
		table.insert(physical, strip_comment(line))
	end
	local current_buckets = nil
	local skipping = false
	local function get_bucket(name)
		local bucket = by_name[name]
		if not bucket then
			bucket = new_bucket()
			by_name[name] = bucket
			table.insert(order, name)
		end
		return bucket
	end
	for _, line in physical do
		if line ~= "" then
			-- ssh_config takes "Keyword value", "Keyword=value" and "Keyword = value".
			local keyword, rest = line:match("^([^%s=]+)%s*=?%s*(.*)$")
			keyword = keyword and keyword:lower() or nil
			if keyword == "match" then
				current_buckets = nil
				skipping = true
				stats.match += 1
			elseif keyword == "host" then
				skipping = false
				current_buckets = nil
				local names = {}
				local line_seen = {}
				local wild = false
				for _, token in tokens(rest) do
					if concrete(token) then
						if not line_seen[token] then
							line_seen[token] = true
							table.insert(names, token)
						end
					else
						wild = true
					end
				end
				if #names == 0 then
					if wild then
						stats.wild += 1
					end
				else
					current_buckets = {}
					for _, name in names do
						table.insert(current_buckets, get_bucket(name))
					end
				end
			elseif keyword == "include" and not current_buckets and not skipping then
				for _, token in tokens(rest) do
					local has_glob = token:find("[%*%?%[]") ~= nil
					local expanded = expand_path(token, dirname(path))
					if not expanded then
						if not has_glob then
							stats.errors += 1
						end
					elseif has_glob then
						local matched = expand_include_glob(expanded, 64)
						for _, include_path in matched do
							local is_dir = pcall(tern.fs.list, include_path)
							if not is_dir then
								local ok, included = pcall(function()
									return tern.fs.read(include_path, 1024 * 1024)
								end)
								if ok then
									stats.includes += 1
									M.parse_config(included, include_path, depth + 1, seen, stats, by_name, order)
								else
									stats.errors += 1
								end
							end
						end
					elseif tern.fs.exists(expanded) then
						local ok, included = pcall(function()
							return tern.fs.read(expanded, 1024 * 1024)
						end)
						if ok then
							stats.includes += 1
							M.parse_config(included, expanded, depth + 1, seen, stats, by_name, order)
						else
							stats.errors += 1
						end
					else
						stats.errors += 1
					end
				end
			elseif current_buckets and not skipping and keyword then
				for b_idx, bucket in current_buckets do
					apply_keyword(bucket, keyword, rest or "", if b_idx == 1 then stats else nil)
				end
			end
		end
	end
	if is_root then
		local found = {}
		for _, name in order do
			table.insert(found, bucket_profile(name, by_name[name]))
		end
		return found, stats
	end
	return {}, stats
end

function M.read_user_config()
	local path = M.config_path()
	if not path then
		return nil, nil, T("ui.ssh.noHome")
	end
	if not tern.fs.exists(path) then
		return nil, nil, T("ui.ssh.noFile", { path = path })
	end
	local ok, text = pcall(function()
		return tern.fs.read(path, 1024 * 1024)
	end)
	if not ok then
		return nil, nil, T("ui.ssh.readFile", { path = path })
	end
	local found, stats = M.parse_config(text, path)
	return found, stats, nil
end

return M
