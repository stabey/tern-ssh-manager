-- Host widget: publish a bounded snapshot, never pane state or paths. Build it
-- outside the formatter and coalesce progress from all helpers into one update.
local T = require("./i18n").t
local M = {}
local PAGE_SIZE = 14 -- two rows per task, plus overview and navigation (32 max)
local active = {}
local rates = {}
local serial, page = 0, 1
local snapshot, timer
local enabled = false
local size_label

local function rate_label(rate)
	return if rate > 0 then size_label(rate) .. "/s" else "—"
end

local function progress(bytes, total)
	if total <= 0 then return T("ui.files.unknownSize", { size = size_label(bytes) }), nil end
	local fraction = math.clamp(bytes / total, 0, 1)
	return string.format("%s / %s · %d%%", size_label(bytes), size_label(total), math.floor(fraction * 100)), fraction
end

local function build(sample)
	local count = #active
	if count == 0 then return nil end
	local pages = math.ceil(count / PAGE_SIZE)
	page = math.clamp(page, 1, pages)
	local offset = (page - 1) * PAGE_SIZE
	local bytes, total, rate, unknown = 0, 0, 0, false
	local card = {}
	local cancel = { { id = "cancel", label = T("sftp.cancel") } }
	if count > 1 then
		card[1] = { heading = true, text = T("ui.files.combined"), label = T("ui.files.active", { n = count }) }
		card[2] = {}
	end
	for index, state in active do
		local p = state.progress
		local done = if p then p.bytes else 0
		local size = if p then p.total else 0
		local speed = if p then p.rate else 0
		bytes += done
		total += size
		rate += speed
		if size <= 0 then unknown = true end
		if index <= offset or index > offset + PAGE_SIZE then continue end

		local task = state.transfer
		local label = if state.busy == "upload" then T("sftp.upload") else T("sftp.batchDownload")
		if count > 1 then label ..= " #" .. tostring(index) end
		local batch = state.batchQueue
		if batch and batch.op == state.busy then
			label ..= string.format(" · %d/%d", batch.index, #batch.items)
		elseif state.busy == "upload" and #state.uploadQueue > 0 then
			label ..= " · " .. T("ui.files.queued", { n = #state.uploadQueue })
		end
		table.insert(card, { heading = true, text = task.name or label, label = if task.name then label else nil })
		local text, fraction = progress(done, size)
		-- Legacy one-shot process.run transfers cannot be interrupted.
		local session = state.session
		table.insert(card, {
			id = task.id, label = if p then rate_label(speed) else nil,
			text = if p then text else T("ui.files.waiting"), meter = fraction,
			actions = if session and session.mode == "stdio" then cancel else nil,
		})
	end
	local fraction
	if count > 1 then
		local text, total_fraction = progress(bytes, if unknown then 0 else total)
		fraction = total_fraction
		card[2] = { label = rate_label(rate), text = text, meter = fraction }
	else
		fraction = card[2].meter
	end
	if sample and (rate > 0 or #rates > 0) then
		if #rates == 30 then table.remove(rates, 1) end
		table.insert(rates, { value = rate, title = size_label(rate) .. "/s" })
	end
	if #rates > 1 then card[2].chart = { kind = "spark", series = rates } end
	if pages > 1 then
		local actions = {}
		if page > 1 then table.insert(actions, { id = "prev", label = T("ui.files.previous") }) end
		if page < pages then table.insert(actions, { id = "next", label = T("ui.files.next") }) end
		table.insert(card, { id = "pages", text = T("ui.files.page", { page = page, pages = pages }), actions = actions })
	end
	return {
		text = "SFTP " .. tostring(count) .. (if rate > 0 then " · " .. rate_label(rate) else ""),
		value = fraction, tone = "accent", card = card,
	}
end

function M.changed(state)
	if not state.transfer or timer then return end
	timer = tern.timer(300, function()
		timer = nil
		if not snapshot and #active == 0 then return end
		snapshot = build(true)
		tern.chrome.refresh()
	end)
end

function M.start(state, name, cancel)
	if not enabled then return end
	serial += 1
	-- An old click must never address the next file, even on pane reuse.
	state.transfer = { id = string.format("t%.0f-%d", tern.now(), serial), name = name, cancel = cancel }
	table.insert(active, state)
	M.changed(state)
end

function M.finish(state)
	if not state.transfer then return end
	M.changed(state)
	state.transfer = nil
	table.remove(active, table.find(active, state))
	if #active == 0 then
		page = 1
		table.clear(rates)
	end
end

-- Only terminal outcomes cross the host/window boundary. A cancelled request
-- never calls result; a picker cancellation or overwrite question is not final.
local function report(state, cx, failed)
	local result = if failed then "failed" else "done"
	local opts = if state.lastWindow then { window = state.lastWindow } else nil
	pcall(function() cx:open("ssh-manager://v1/transfer/" .. result .. "/tab", opts) end)
end

function M.result(state, cx, operation, data, meta)
	if operation ~= "upload" and operation ~= "download" then return end
	if type(data) == "table" and (data.cancelled or data.conflict) then return end
	local failed = type(data) ~= "table" or data.ok ~= true
		or (type(meta) == "table" and (meta.spawn_error or meta.timed_out or (meta.status or 0) ~= 0))
	if state.batchQueue then return end
	if not failed and operation == "upload" and #state.uploadQueue > 0 then return end
	report(state, cx, failed)
end

function M.batch_result(state, cx, batch)
	if batch.op ~= "download" and batch.op ~= "upload" then return end
	if batch.failed > 0 or batch.done == #batch.items then report(state, cx, batch.failed > 0) end
end

local function register_widget()
	enabled = pcall(tern.chrome.widget, "transfers", {
		name = T("ui.files.widget"),
		description = T("ui.files.widgetDescription"),
		icon = "sftp-files",
		styles = { "ring", "bar", "text" },
		render = function() return snapshot end,
	})
	if not enabled then
		enabled = pcall(tern.chrome.widget, "transfers", {
			name = T("ui.files.widget"),
			description = T("ui.files.widgetDescription"),
			styles = { "ring", "bar", "text" },
			render = function() return snapshot end,
		})
	end
end

function M.register(format_size)
	if not (tern.chrome and tern.chrome.widget and tern.chrome.refresh) then return end
	size_label = format_size
	register_widget()
	if not enabled then return end
	tern.on("locale", function()
		snapshot = build()
		register_widget()
		tern.chrome.refresh()
	end)
	tern.on("widget_action", function(ev: WidgetActionEvent)
		if ev.widget ~= "transfers" then return false end
		if ev.row == "pages" and (ev.act == "prev" or ev.act == "next") then
			page += if ev.act == "next" then 1 else -1
			snapshot = build()
			tern.chrome.refresh()
			return true
		end
		if ev.act ~= "cancel" then return false end
		for _, state in active do
			if state.transfer.id == ev.row then
				state.transfer.cancel()
				break
			end
		end
		return true
	end)
end

return M
