-- Diagnostics shared by both plugin halves. Lines live in memory only;
-- the host half flushes to diag-host.log in its own callback. Tern 0.9.9
-- excludes native calls from the Lua budget but caps total wall time and
-- temporarily pauses overrunning hooks. Never log secrets.
local fs_compat = require("./fs_compat")
local M = {}
local MAX = 300
local lines = {}
local host_dirty = false
local host_flushing = false
local host_path = tern.plugin.data .. "/diag-host.log"
local prev_host_path = tern.plugin.data .. "/diag-host.prev.log"

-- Keep a stage across the native call and its queued continuation so the
-- report can identify stalled work even while its hook is paused.
local open = {}
local open_seq = 0
-- Bumped by a 1 s timer; a stale beat indicates delayed or paused timers.
M.beat = 0

local function clock()
	local ok, text = pcall(os.date, "%H:%M:%S")
	return if ok and type(text) == "string" then text else tostring(math.floor(tern.now()))
end

function M.enter(stage)
	open_seq += 1
	local key = tostring(open_seq)
	open[key] = { stage = stage, at = tern.now() }
	return key
end

-- Also logs the stage when it took long; the time includes the queue wait
-- before the continuation ran, which does not count toward the budget.
function M.leave(key)
	local entry = if key then open[key] else nil
	if not entry then return end
	open[key] = nil
	M.slow(entry.stage, entry.at)
end

function M.log(tag, ...)
	local parts = { clock(), "[" .. tostring(tag) .. "]" }
	for index = 1, select("#", ...) do
		table.insert(parts, tostring((select(index, ...))))
	end
	table.insert(lines, table.concat(parts, " "))
	if #lines > MAX then table.remove(lines, 1) end
	host_dirty = true
end

-- `started` is a tern.now() taken before a call that can stall, measured in
-- the following callback; only clear outliers are logged.
function M.slow(label, started)
	if type(started) ~= "number" then return end
	local took = tern.now() - started
	if took >= 250 then M.log("late", label, string.format("%.0f ms incl. queue wait", took)) end
end

-- Host only: write the buffer to disk after it changes, the write alone in
-- its callback.
function M.flush_host()
	tern.timer(0, function()
		if tern.fs.exists(host_path) then
			local ok, prev = pcall(tern.fs.read, host_path, 65536)
			if ok and type(prev) == "string" and prev ~= "" then
				pcall(tern.fs.write, prev_host_path, prev)
			end
		end
	end)
	local function tick()
		tern.timer(1000, tick)
		if not host_dirty or host_flushing then return end
		host_dirty = false
		host_flushing = true
		fs_compat.write(host_path, table.concat(lines, "\n") .. "\n", function(ok)
			host_flushing = false
			if not ok then
				host_dirty = true
			end
		end)
	end
	tern.timer(1000, tick)
end

function M.report(extra)
	local now = tern.now()
	local out = {
		"ssh-manager diagnostics " .. clock(),
		"os=" .. tostring(tern.runtime.os) .. " data=" .. tostring(tern.plugin.data),
	}
	if M.beat == 0 then
		table.insert(out, "timers: no heartbeat yet")
	else
		local age = now - M.beat
		table.insert(out, string.format("timers: last heartbeat %.0f ms ago%s", age,
			if age > 5000 then " (delayed or paused; see budget events)" else ""))
	end
	for _, entry in open do
		if now - entry.at > 50 then
			table.insert(out, string.format("unfinished stage: %s (%.0f ms ago)", entry.stage, now - entry.at))
		end
	end
	table.insert(out, "")
	table.insert(out, "== window")
	for _, line in lines do table.insert(out, line) end
	if extra then
		table.insert(out, "")
		table.insert(out, "== host")
		table.insert(out, extra)
	end
	return table.concat(out, "\n")
end

function M.host_log_path()
	return host_path
end

function M.prev_host_log_path()
	return prev_host_path
end

return M
