-- Window-only post-login input. Each row targets the newly opened OpenSSH pane's
-- live prompt; secret values exist only during their one keychain read and send.
local ssh = require("./ssh")
local i18n = require("./i18n")
local diag = require("./diag")
local function L(key) return i18n.t(key) end
local function F(key, vars) return i18n.t(key, vars) end

local M = {}
local active = {}
local POLL_MS = 100

-- Screen failures have stable diagnostic text and localized toast messages.
local screen_errors = {
	["ui.extra.paneClosed"] = "The SSH pane is closed or no longer available.",
	["ui.extra.processExited"] = "The SSH process exited or failed to start.",
	["ui.extra.screenFailed"] = "The live terminal screen could not be read. Continue manually.",
}

local function stop(state, cx, detail, success)
	if active[state.pane] ~= state then
		return
	end
	active[state.pane] = nil
	diag.log("login", "stopped pane", state.pane, screen_errors[detail] or detail or "", if success then "ok" else "")
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	state.steps = nil
	state.before = nil
	state.previousSend = nil
	state.matched = nil
	if cx and detail then
		cx:toast(if success then "success" else "info", success or L("login.stopped"), if screen_errors[detail] then L(detail) else detail)
	end
end

-- session:read can be slow, so it gets a callback of its own; parsing the
-- snapshot happens on a later timer with a fresh budget.
local function take_screen(cx, pane)
	local info = cx.session:pane(pane)
	if not info then
		return nil, "ui.extra.paneClosed"
	end
	if info.exited ~= nil or info.error then
		return nil, "ui.extra.processExited"
	end
	local snapshot = cx.session:read(pane, { as = "table", scrollback = false, lines = 400, max_chars = 32768 })
	if snapshot == nil then return nil, "ui.extra.screenFailed" end
	return snapshot, nil
end
local function parse_screen(snapshot)
	if type(snapshot) ~= "table" or (snapshot.kind ~= "terminal" and snapshot.kind ~= "agent") or snapshot.surface or type(snapshot.lines) ~= "table" then
		return nil, "ui.extra.screenFailed"
	end
	if snapshot.info and (snapshot.info.exited ~= nil or snapshot.info.error) then
		return nil, "ui.extra.processExited"
	end
	local lines = snapshot.lines
	local start = if #lines > 400 then #lines - 399 else 1
	local tail = {}
	local final = ""
	for index = start, #lines do
		local line = lines[index]
		if type(line) ~= "string" then
			return nil, "ui.extra.screenFailed"
		end
		table.insert(tail, line)
		if line:find("%S") then
			final = ssh.prompt_suffix(line)
		end
	end
	return { line = final, signature = table.concat(tail, "\n") }, nil
end
local function loaded_screen(slot)
	-- API errors may contain terminal contents; never echo them into a toast.
	if not slot.ok or slot.snapshot == nil then
		return nil, if slot.ok then slot.read_err else "ui.extra.screenFailed"
	end
	return parse_screen(slot.snapshot)
end


local function expired(state)
	return tern.now() >= state.deadline
end

local function waiting_for_step(state, current)
	local step = state.steps[state.index]
	if step.expect == "" then
		if step.waitPrompt then
			return state.ready == true and current.line ~= ""
		end
		return state.ready == true
	end
	if current.line == "" or current.signature == state.before then
		return false
	end
	if not current.line:find(step.expect, 1, true) then
		return false
	end
	local echo = state.previousSend
	if echo and echo ~= "" then
		if current.line == echo then
			return false
		end
		if #echo >= 2 and #current.line >= 2 and (current.line:sub(-#echo) == echo or echo:sub(-#current.line) == current.line) then
			-- A command echo, including a wrapped final fragment, is not a new prompt.
			return false
		end
	end
	return true
end

local function unchanged_prompt(state, current)
	return waiting_for_step(state, current)
		and current.signature == state.matched.signature
		and current.line == state.matched.line
end

local tick
local function schedule(state, ms)
	if state.timer then
		state.timer:cancel()
	end
	state.timer = tern.timer(ms, function(cx)
		state.timer = nil
		if active[state.pane] ~= state then
			return
		end
		if not cx then
			stop(state, nil, nil)
			return
		end
		local slot = {}
		tern.timer(0, function(fresh)
			if active[state.pane] ~= state then
				return
			end
			if not fresh then
				stop(state, nil, nil)
				return
			end
			local current, err = loaded_screen(slot)
			tick(state, fresh, current, err)
		end)
		slot.ok, slot.snapshot, slot.read_err = pcall(take_screen, cx, state.pane)
	end)
end

local function submit(state, cx, current, text)
	-- Claim this row before touching the pty; no callback can send it twice.
	-- cx:run is last: a slow pty write must not be followed by another call.
	state.phase = "sending"
	local slot = { text = text }
	text = nil
	tern.timer(0, function(fresh)
		slot.text = nil
		if active[state.pane] ~= state then
			return
		end
		if not fresh then
			stop(state, nil, nil)
			return
		end
		if not slot.sent then
			stop(state, fresh, F("login.sendFail", { n = state.index }))
			return
		end
		local step = state.steps[state.index]
		state.before = current.signature
		state.previousSend = if step.secret then nil else ssh.prompt_suffix(step.send)
		step.send = nil
		step.secretValue = nil
		step.credential = nil
		state.matched = nil
		state.index += 1
		if state.index > #state.steps then
			if state.hasUserSteps then
				stop(state, fresh, L("login.sentBody"), L("login.sentTitle"))
			else
				stop(state, fresh, nil, nil)
			end
			return
		end
		state.phase = "waiting"
		schedule(state, POLL_MS)
	end)
	slot.sent = pcall(function()
		cx:run(state.pane, slot.text)
	end)
end

local function verify_and_submit_secret(state, fresh, secret)
	if active[state.pane] ~= state then
		secret = nil
		return
	end
	if not fresh or expired(state) then
		secret = nil
		stop(state, fresh, L("login.expired"))
		return
	end
	if type(secret) ~= "string" or secret == "" or #secret > 1024 or secret:find("[%c]") then
		secret = nil
		stop(state, fresh, L("login.badSecret"))
		return
	end
	local slot = { secret = secret }
	secret = nil
	tern.timer(0, function(later)
		if active[state.pane] ~= state then
			slot.secret = nil
			return
		end
		if not later or expired(state) then
			slot.secret = nil
			stop(state, later, L("login.expired"))
			return
		end
		local latest, read_err = loaded_screen(slot)
		if not latest or not unchanged_prompt(state, latest) then
			slot.secret = nil
			stop(state, later, read_err or L("login.changedBefore"))
			return
		end
		local text = slot.secret .. "\r"
		slot.secret = nil
		submit(state, later, latest, text)
	end)
	slot.ok, slot.snapshot, slot.read_err = pcall(take_screen, fresh, state.pane)
end

local function read_secret(state, cx, current)
	-- Claim the asynchronous read before starting it. Ticks only monitor the
	-- prompt and whole-flow deadline until this one credential read completes.
	state.phase = "secret"
	state.matched = current
	local step = state.steps[state.index]
	if type(step.secretValue) == "string" and step.secretValue ~= "" then
		local inline = step.secretValue
		step.secretValue = nil
		verify_and_submit_secret(state, cx, inline)
		return
	end
	if state.remote then
		stop(state, cx, L("login.badSecret"))
		return
	end
	if type(step.rawId) == "string" and step.rawId ~= "" then
		local pending_ok, pending_val = pcall(ssh.read_pending, step.rawId)
		if pending_ok and type(pending_val) == "string" and pending_val ~= "" then
			verify_and_submit_secret(state, cx, pending_val)
			return
		end
	end
	local ok = pcall(function()
		tern.secrets.get(step.credential):next(function(secret, err, fresh)
			if active[state.pane] ~= state then
				secret = nil
				return
			end
			if err then
				secret = nil
				stop(state, fresh, L("login.badSecret"))
				return
			end
			verify_and_submit_secret(state, fresh, secret)
		end)
	end)
	if not ok then
		stop(state, cx, L("login.secretFail"))
	end
end

tick = function(state, cx, current, err)
	if not cx then
		stop(state, nil, nil)
		return
	end
	if expired(state) then
		stop(state, cx, F("login.timeout", { n = state.index }))
		return
	end
	if not current then
		stop(state, cx, err)
		return
	end
	if state.authentication and state.authentication.failed then
		stop(state, cx, L("login.ready"))
		return
	end
	state.ready = state.authentication ~= nil and state.authentication.ready == true
	if state.phase == "waiting" and waiting_for_step(state, current) then
		local step = state.steps[state.index]
		if step.secret then
			read_secret(state, cx, current)
		else
			submit(state, cx, current, step.send .. "\r")
		end
	elseif state.phase == "secret" and not unchanged_prompt(state, current) then
		stop(state, cx, L("login.changed"))
		return
	end
	if state.phase ~= "sending" and active[state.pane] == state and not state.timer then
		schedule(state, POLL_MS)
	end
end

function M.start(cx, pane, profile, mode, authentication, is_remote)
	if mode ~= "shell" then
		return
	end
	local raw_steps = if type(profile.loginSteps) == "table" then profile.loginSteps else {}
	if #raw_steps > 0 then
		local problem = ssh.login_problems(profile)
		if problem then
			cx:toast("info", L("login.disabled"), F("login.disabledBody", { problem = problem }))
			return
		end
	end
	if active[pane] then
		stop(active[pane], nil, nil)
	end
	local steps = {}
	for _, step in raw_steps do
		local raw_id = if step.secret and not is_remote then ssh.login_secret_id(profile.id, step.id) else nil
		local credential = if raw_id then ssh.secret_name(raw_id) else nil
		if step.secret and not is_remote and not credential then
			cx:toast("info", L("login.disabled"), L("login.badId"))
			return
		end
		table.insert(steps, {
			expect = if ssh.prompt_suffix(step.expect):find("%S") then ssh.prompt_suffix(step.expect) else "",
			send = step.send,
			secret = step.secret,
			credential = credential,
			rawId = raw_id,
			secretValue = if step.secret and type(step.secretValue) == "string" then step.secretValue else nil,
		})
	end
	local has_user_steps = #steps > 0
	if (profile :: any).osc7Hook == true and tostring((profile :: any).remoteCommand or "") == "" then
		table.insert(steps, {
			expect = "",
			send = ssh.osc7_hook_command(),
			secret = false,
			silent = true,
			waitPrompt = true,
		})
	end
	if #steps == 0 then
		return
	end
	local state = {
		pane = pane,
		phase = "waiting",
		steps = steps,
		index = 1,
		deadline = tern.now() + (tonumber(profile.loginTimeout) or 30) * 1000,
		authentication = authentication,
		ready = false,
		remote = is_remote == true,
		hasUserSteps = has_user_steps,
	}
	active[pane] = state
	-- Launching the terminal and reading it use separate window hook budgets.
	schedule(state, 0)
end

function M.cancel(pane)
	if active[pane] then
		stop(active[pane], nil, nil)
	end
end

function M.forget(credential_id)
	local name = ssh.secret_name(credential_id)
	if not name then
		return
	end
	for _, state in active do
		if not state.remote then
			for index = state.index, #state.steps do
				if state.steps[index].credential == name then
					stop(state, nil, nil)
					break
				end
			end
		end
	end
end

return M
