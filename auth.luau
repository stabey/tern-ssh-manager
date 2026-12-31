-- LocalCommand invokes a per-launch hidden action through Tern's local IPC.
-- Pending state is memory-only; late notifications cannot revive closed launches.
local diag = require("./diag")
local i18n = require("./i18n")
local M = {}
local POOL_SIZE = 64
local PRE_REGISTER = 4
local SLOTS_KV_KEY = "auth_ready_slots"
local pending = {}
local registered = {}
local pool_limit = PRE_REGISTER
local persisted_slots = 0
local cursor = 0
local sequence = 0
local timer = nil
local function sweep(cx)
	timer = nil
	for token, state in pending do
		local pane = state.pane and cx and cx.session:pane(state.pane)
		if tern.now() >= state.deadline or (state.pane and (not pane or pane.exited ~= nil or pane.error)) then
			diag.log("auth", "failed", token, "pane", state.pane,
				if tern.now() >= state.deadline then "deadline" else "pane exited " .. tostring(pane and pane.exited))
			-- cmd.exe exits 9009 when ssh.exe is missing on PATH or the host
			-- spawn hook did not rewrite ssh-manager-launch into the launcher.
			if tern.runtime.os == "windows" and pane and pane.exited == 9009 then
				diag.log("auth", "launcher or ssh command failed (9009)", token, "pane", state.pane)
				if cx then
					cx:toast("error", i18n.t("toast.sshStartFailTitle"), i18n.t("toast.sshStartFailBody"))
				end
			end
			state.failed = true
			pending[token] = nil
		end
	end
	if next(pending) then timer = tern.timer(200, sweep) end
end
function M.ready(token, cx)
	local current = pending[token]
	if not current then
		diag.log("auth", "notification for a finished launch (Restart?)", token)
		return
	end
	local pane = current.pane and cx and cx.session:pane(current.pane)
	if tern.now() >= current.deadline or (current.pane and cx and (not pane or pane.exited ~= nil or pane.error)) then
		current.failed = true
		pending[token] = nil
		if not next(pending) and timer then timer:cancel(); timer = nil end
		return
	end
	diag.log("auth", "authenticated", token, "pane", current.pane)
	current.ready = true
	if current.on_ready and cx then pcall(current.on_ready, cx) end
	pending[token] = nil
	if not next(pending) and timer then timer:cancel(); timer = nil end
end
local function read_persisted_slots()
	if not (tern and tern.kv and tern.kv.get) then return 0 end
	local ok, saved = pcall(tern.kv.get, SLOTS_KV_KEY)
	if ok and type(saved) == "number" and saved >= 0 then
		return math.min(math.floor(saved), POOL_SIZE)
	end
	return 0
end
local function persist_slots(count)
	local clamped = math.min(math.max(math.floor(count), 0), POOL_SIZE)
	if clamped <= persisted_slots then return end
	persisted_slots = clamped
	if tern and tern.kv and tern.kv.set then
		pcall(tern.kv.set, SLOTS_KV_KEY, clamped)
	end
end
local function alloc_slot()
	-- Rotate within the already-registered pool first so sequential launches
	-- avoid immediate Restart collisions without growing Settings > Keyboard.
	for _ = 1, pool_limit do
		cursor = (cursor % pool_limit) + 1
		local token = "SSH_MANAGER_READY_SLOT_" .. tostring(cursor)
		if not pending[token] then
			return token, cursor
		end
	end
	for i = pool_limit + 1, POOL_SIZE do
		local token = "SSH_MANAGER_READY_SLOT_" .. tostring(i)
		if not pending[token] then
			pool_limit = i
			cursor = i
			return token, i
		end
	end
	repeat
		sequence += 1
		local n = POOL_SIZE + sequence
		local token = "SSH_MANAGER_READY_SLOT_" .. tostring(n)
		if not pending[token] then
			return token, n
		end
	until false
end
local function register_slot(token)
	if registered[token] then return end
	if not (tern and tern.command) then return end
	registered[token] = true
	-- Hidden callbacks are never shown in the palette; don't register a
	-- locale listener for each live authentication slot.
	tern.command({
		id = token,
		title = i18n.t("ui.extra.auth"),
		description = i18n.t("cmd.desc.auth"),
		icon = "ssh-manager",
		available = function() return false end,
		run = function(cx)
			M.ready(token, cx)
		end,
	})
end
-- Pre-register the reusable readiness slots so panes restored across a Tern
-- restart or plugin reload can invoke LocalCommand on Restart without hitting
-- "No plugin has this action". Called after user-facing commands register so
-- internal callbacks stay at the end of Settings > Keyboard.
function M.warm()
	local saved = read_persisted_slots()
	if saved > persisted_slots then persisted_slots = saved end
	if saved > pool_limit then pool_limit = saved end
	for i = 1, pool_limit do
		register_slot("SSH_MANAGER_READY_SLOT_" .. tostring(i))
	end
end
function M.begin(hostkey, custom_token)
	local is_remote = type(custom_token) == "string" and custom_token ~= ""
	local token, slot_index
	if is_remote then
		token = custom_token
	else
		token, slot_index = alloc_slot()
	end
	local state = { token = token, hostkey = if is_remote then false else hostkey, ready = false, deadline = tern.now() + 300000 }
	pending[token] = state
	if not is_remote then
		register_slot(token)
		if slot_index and slot_index > PRE_REGISTER then
			persist_slots(slot_index)
		end
	end
	if not timer then timer = tern.timer(200, sweep) end
	return state
end
function M.bind(state, pane)
	state.pane = pane
	if not next(pending) and timer then timer:cancel(); timer = nil end
	if next(pending) and not timer then timer = tern.timer(200, sweep) end
end
function M.cancel(state)
	if not state then return end
	pending[state.token] = nil
	state.failed = true
	if not next(pending) and timer then timer:cancel(); timer = nil end
end
function M.close(pane)
	for _, state in pending do
		if state.pane == pane then M.cancel(state) end
	end
end
-- Whether a launch with a saved password is still authenticating.
function M.authenticating()
	for _, state in pending do
		if state.hostkey then return true end
	end
	return false
end
return M
