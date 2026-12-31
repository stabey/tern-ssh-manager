-- LocalCommand invokes a per-launch hidden action through Tern's local IPC.
-- Pending state is memory-only; late notifications cannot revive closed launches.
local diag = require("./diag")
local i18n = require("./i18n")
local M = {}
local POOL_SIZE = 64
local pending = {}
local registered = {}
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
local function alloc_slot()
	for _ = 1, POOL_SIZE do
		cursor = (cursor % POOL_SIZE) + 1
		local token = "SSH_MANAGER_READY_SLOT_" .. tostring(cursor)
		if not pending[token] then
			return token
		end
	end
	repeat
		sequence += 1
		local token = "SSH_MANAGER_READY_SLOT_" .. tostring(POOL_SIZE + sequence)
		if not pending[token] then
			return token
		end
	until false
end
local function register_slot(token)
	if registered[token] then return end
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
function M.begin(hostkey, custom_token)
	local is_remote = type(custom_token) == "string" and custom_token ~= ""
	local token = if is_remote then custom_token else alloc_slot()
	local state = { token = token, hostkey = if is_remote then false else hostkey, ready = false, deadline = tern.now() + 300000 }
	pending[token] = state
	if not is_remote then
		register_slot(token)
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
