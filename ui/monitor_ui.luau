-- Pure PaneUI bundle for the non-modal `overlay.panel` floating SSH monitor.
-- Never steals focus on mount/update and absorbs Escape if focus enters a control.
local T = tern.i18n.t

local VALID_ICONS: { [string]: boolean } = {
	server = true,
	terminal = true,
	database = true,
	shield = true,
	globe = true,
	code = true,
	lock = true,
	link = true,
}

local function safeIcon(name: any): string
	if type(name) == "string" and VALID_ICONS[name] then
		return name
	end
	return "server"
end

local model: any = nil
local bodyRoots: { string } = {}
local connPanes: { [string]: number } = {}
local xferPanes: { [string]: number } = {}
local tunIds: { [string]: string } = {}

local function node(ui: PaneUI, key: string, parent: string, tag: string, class: string, text: string?)
	ui.el(key, parent, tag)
	ui.classes(key, class)
	if text then ui.text(key, text) end
end

local function button(ui: PaneUI, key: string, parent: string, class: string, text: string?)
	node(ui, key, parent, "button", class, text)
	ui.attr(key, "type", "button")
	ui.bind(key, "click")
end

local function clearBody(ui: PaneUI)
	for _, k in bodyRoots do
		ui.remove(k)
	end
	table.clear(bodyRoots)
	table.clear(connPanes)
	table.clear(xferPanes)
	table.clear(tunIds)
end

local function addBodyRoot(ui: PaneUI, key: string, tag: string, class: string, text: string?)
	node(ui, key, "body", tag, class, text)
	table.insert(bodyRoots, key)
end

local function tunnelStatusMeta(status: string): (string, string)
	if status == "active" then
		return "is-ok", T("ui.monitor.active")
	elseif status == "starting" then
		return "is-warn", T("ui.monitor.starting")
	elseif status == "reconnecting" then
		return "is-warn", T("ui.monitor.reconnecting")
	end
	return "is-err", T("ui.monitor.error")
end

local function updateHeader(ui: PaneUI)
	local collapsed = model.collapsed == true
	local conns = if type(model.connections) == "table" then model.connections else {}
	local tuns = if type(model.tunnels) == "table" then model.tunnels else {}
	local xfers = if type(model.transfers) == "table" then model.transfers else {}

	local paneTotal = 0
	for _, c in conns do
		paneTotal += tonumber(c.paneCount) or 1
	end
	local tunErr, tunWarn, tunOk = 0, 0, 0
	for _, t in tuns do
		if t.status == "error" then
			tunErr += 1
		elseif t.status == "reconnecting" or t.status == "starting" then
			tunWarn += 1
		else
			tunOk += 1
		end
	end

	ui.classes("root", if collapsed then "sm-root is-collapsed" else "sm-root")
	ui.attr("root", "aria-label", T("ui.monitor.title"))
	ui.text("title", T("ui.monitor.title"))

	local hostName = tostring(model.hostName or "")
	if model.isRemote and hostName ~= "" then
		ui.text("host-pill", hostName)
		ui.classes("host-pill", "sm-host")
	else
		ui.text("host-pill", "")
		ui.classes("host-pill", "sm-hidden")
	end

	if paneTotal > 0 then
		ui.text("pill-conn", tostring(paneTotal))
		ui.classes("pill-conn", "sm-pill is-ok")
	else
		ui.text("pill-conn", "")
		ui.classes("pill-conn", "sm-hidden")
	end

	if #tuns > 0 then
		local tone = if tunErr > 0 then "is-err" elseif tunWarn > 0 then "is-warn" else "is-accent"
		ui.text("pill-tun", "T " .. tostring(#tuns))
		ui.classes("pill-tun", "sm-pill " .. tone)
	else
		ui.text("pill-tun", "")
		ui.classes("pill-tun", "sm-hidden")
	end

	if #xfers > 0 then
		ui.text("pill-xfer", "SFTP " .. tostring(#xfers))
		ui.classes("pill-xfer", "sm-pill is-accent")
	else
		ui.text("pill-xfer", "")
		ui.classes("pill-xfer", "sm-hidden")
	end

	ui.icon("btn-collapse", if collapsed then "chev-r" else "chev")
	local collapseLabel = if collapsed then T("ui.monitor.expand") else T("ui.monitor.collapse")
	ui.attr("btn-collapse", "title", collapseLabel)
	ui.attr("btn-collapse", "aria-label", collapseLabel)
	ui.attr("btn-collapse", "aria-expanded", if collapsed then "false" else "true")

	local closeLabel = T("ui.monitor.close")
	ui.attr("btn-close", "title", closeLabel)
	ui.attr("btn-close", "aria-label", closeLabel)
end

local function renderBody(ui: PaneUI)
	clearBody(ui)
	if model.collapsed == true then
		ui.classes("body", "sm-hidden")
		return
	end
	ui.classes("body", "sm-body")

	local conns = if type(model.connections) == "table" then model.connections else {}
	local tuns = if type(model.tunnels) == "table" then model.tunnels else {}
	local xfers = if type(model.transfers) == "table" then model.transfers else {}

	if #conns == 0 and #tuns == 0 and #xfers == 0 then
		addBodyRoot(ui, "empty", "div", "sm-empty")
		node(ui, "empty-msg", "empty", "div", "sm-empty-msg", T("ui.monitor.empty"))
		button(ui, "open-mgr", "empty", "sm-btn", T("ui.monitor.openManager"))
		return
	end

	-- Active SSH Connections
	if #conns > 0 then
		addBodyRoot(ui, "sec-conn", "div", "sm-sec")
		node(ui, "sec-conn:hdr", "sec-conn", "div", "sm-sec-hdr")
		node(ui, "sec-conn:lbl", "sec-conn:hdr", "span", "sm-sec-title", T("ui.monitor.connections"))
		node(ui, "sec-conn:cnt", "sec-conn:hdr", "span", "sm-sec-cnt", tostring(#conns))
		node(ui, "sec-conn:list", "sec-conn", "div", "sm-list")

		for idx, item in conns do
			if type(item) ~= "table" then continue end
			local rowKey = "conn:" .. tostring(idx)
			local cls = "sm-row sm-row-btn"
			if item.focused == true then cls ..= " is-focused" end
			button(ui, rowKey, "sec-conn:list", cls)
			ui.attr(rowKey, "title", T("ui.monitor.focusTip"))

			local paneNum = tonumber(item.primaryPane)
			if paneNum then connPanes[rowKey] = paneNum end

			local sqKey = rowKey .. ":sq"
			node(ui, sqKey, rowKey, "span", "sm-squircle")
			local color = tostring(item.color or "")
			if color ~= "" then ui.attr(sqKey, "data-color", color) end
			node(ui, sqKey .. ":ico", sqKey, "span", "sm-sq-ico")
			ui.icon(sqKey .. ":ico", safeIcon(item.icon))

			node(ui, rowKey .. ":main", rowKey, "div", "sm-row-main")
			node(ui, rowKey .. ":top", rowKey .. ":main", "div", "sm-row-top")
			local name = tostring(item.name or "")
			local target = tostring(item.target or "")
			node(ui, rowKey .. ":name", rowKey .. ":top", "span", "sm-name", if name ~= "" then name else target)
			node(ui, rowKey .. ":dot", rowKey .. ":top", "span", if item.parked then "sm-dot is-muted" else "sm-dot is-ok")
			local count = tonumber(item.paneCount) or 1
			if count > 1 then
				node(ui, rowKey .. ":cnt", rowKey .. ":top", "span", "sm-badge", "×" .. tostring(count))
			elseif item.parked == true then
				node(ui, rowKey .. ":park", rowKey .. ":top", "span", "sm-badge is-muted", T("ui.monitor.parked"))
			end
			if target ~= "" and target ~= name then
				node(ui, rowKey .. ":sub", rowKey .. ":main", "div", "sm-sub", target)
			end
		end
	end

	-- Background Tunnels
	if #tuns > 0 then
		addBodyRoot(ui, "sec-tun", "div", "sm-sec")
		node(ui, "sec-tun:hdr", "sec-tun", "div", "sm-sec-hdr")
		node(ui, "sec-tun:lbl", "sec-tun:hdr", "span", "sm-sec-title", T("ui.monitor.tunnels"))
		node(ui, "sec-tun:cnt", "sec-tun:hdr", "span", "sm-sec-cnt", tostring(#tuns))
		node(ui, "sec-tun:list", "sec-tun", "div", "sm-list")

		for idx, item in tuns do
			if type(item) ~= "table" then continue end
			local rowKey = "tun:" .. tostring(idx)
			local id = tostring(item.id or "")
			local status = tostring(item.status or "active")
			local tone, statusText = tunnelStatusMeta(status)

			node(ui, rowKey, "sec-tun:list", "div", "sm-row")
			node(ui, rowKey .. ":dot", rowKey, "span", "sm-dot " .. tone)
			node(ui, rowKey .. ":main", rowKey, "div", "sm-row-main")
			node(ui, rowKey .. ":top", rowKey .. ":main", "div", "sm-row-top")
			local name = tostring(item.name or item.target or id)
			node(ui, rowKey .. ":name", rowKey .. ":top", "span", "sm-name", name)
			node(ui, rowKey .. ":st", rowKey .. ":top", "span", "sm-status " .. tone, statusText)

			local subText = ""
			if status == "error" and type(item.error) == "string" and item.error ~= "" then
				subText = item.error
			elseif type(item.forwards) == "string" and item.forwards ~= "" then
				subText = item.forwards
			elseif type(item.target) == "string" and item.target ~= "" and item.target ~= name then
				subText = item.target
			end
			if subText ~= "" then
				node(ui, rowKey .. ":sub", rowKey .. ":main", "div", if status == "error" then "sm-sub is-err" else "sm-sub", subText)
			end

			if id ~= "" then
				node(ui, rowKey .. ":acts", rowKey, "div", "sm-row-acts")
				if status == "error" then
					local retryKey = "tun-retry:" .. tostring(idx)
					tunIds[retryKey] = id
					button(ui, retryKey, rowKey .. ":acts", "sm-act-btn", T("ui.monitor.retry"))
				else
					local stopKey = "tun-stop:" .. tostring(idx)
					tunIds[stopKey] = id
					button(ui, stopKey, rowKey .. ":acts", "sm-act-btn is-danger", T("ui.monitor.stop"))
				end
			end
		end
	end

	-- Active SFTP Transfers / Sessions
	if #xfers > 0 then
		addBodyRoot(ui, "sec-xfer", "div", "sm-sec")
		node(ui, "sec-xfer:hdr", "sec-xfer", "div", "sm-sec-hdr")
		node(ui, "sec-xfer:lbl", "sec-xfer:hdr", "span", "sm-sec-title", T("ui.monitor.transfers"))
		node(ui, "sec-xfer:cnt", "sec-xfer:hdr", "span", "sm-sec-cnt", tostring(#xfers))
		node(ui, "sec-xfer:list", "sec-xfer", "div", "sm-list")

		for idx, item in xfers do
			if type(item) ~= "table" then continue end
			local rowKey = "xfer:" .. tostring(idx)
			local paneNum = tonumber(item.pane)
			if paneNum then
				button(ui, rowKey, "sec-xfer:list", "sm-row sm-row-btn")
				xferPanes[rowKey] = paneNum
				ui.attr(rowKey, "title", T("ui.monitor.focusTip"))
			else
				node(ui, rowKey, "sec-xfer:list", "div", "sm-row")
			end
			node(ui, rowKey .. ":ico", rowKey, "span", "sm-xfer-ico")
			ui.icon(rowKey .. ":ico", "folder")
			node(ui, rowKey .. ":main", rowKey, "div", "sm-row-main")
			node(ui, rowKey .. ":name", rowKey .. ":main", "span", "sm-name", tostring(item.name or "SFTP"))
			local detail = tostring(item.detail or "")
			if detail ~= "" then
				node(ui, rowKey .. ":sub", rowKey .. ":main", "div", "sm-sub", detail)
			end
		end
	end
end

local function applyUpdate(ui: PaneUI, nextModel: any)
	if type(nextModel) ~= "table" then return end
	model = nextModel
	updateHeader(ui)
	renderBody(ui)
end

return {
	mount = function(ui: PaneUI, initial: any)
		node(ui, "root", "", "div", "sm-root")
		ui.attr("root", "role", "region")
		-- Absorb Escape if focus enters any control so the floating HUD is never dismissed by Escape.
		ui.shortcut("root", "escape", "noop")

		node(ui, "hdr", "root", "div", "sm-hdr")
		node(ui, "hdr-left", "hdr", "div", "sm-hdr-left")
		node(ui, "hdr-ico", "hdr-left", "span", "sm-ico")
		ui.icon("hdr-ico", "terminal")
		node(ui, "title", "hdr-left", "span", "sm-title")
		node(ui, "host-pill", "hdr-left", "span", "sm-hidden")

		node(ui, "hdr-pills", "hdr", "div", "sm-hdr-pills")
		node(ui, "pill-conn", "hdr-pills", "span", "sm-hidden")
		node(ui, "pill-tun", "hdr-pills", "span", "sm-hidden")
		node(ui, "pill-xfer", "hdr-pills", "span", "sm-hidden")

		node(ui, "hdr-acts", "hdr", "div", "sm-hdr-acts")
		button(ui, "btn-collapse", "hdr-acts", "sm-iconbtn")
		button(ui, "btn-close", "hdr-acts", "sm-iconbtn")
		ui.icon("btn-close", "x")

		node(ui, "body", "root", "div", "sm-body")
		applyUpdate(ui, initial)
	end,

	update = applyUpdate,

	event = function(ui: PaneUI, ev: PaneEvent)
		if ev.ev == "shortcut" then
			return
		end
		if ev.ev ~= "click" then return end
		local key = ev.key
		if key == "btn-collapse" then
			ui.send("panel", "collapse", "")
		elseif key == "btn-close" then
			ui.send("panel", "close", "")
		elseif key == "open-mgr" then
			ui.send("panel", "open-manager", "")
		elseif connPanes[key] then
			ui.send("conn", "focus-pane", tostring(connPanes[key]))
		elseif xferPanes[key] then
			ui.send("xfer", "focus-pane", tostring(xferPanes[key]))
		elseif key:sub(1, 10) == "tun-retry:" and tunIds[key] then
			ui.send(tunIds[key], "tunnel-retry", "")
		elseif key:sub(1, 9) == "tun-stop:" and tunIds[key] then
			ui.send(tunIds[key], "tunnel-stop", "")
		end
	end,

	unmount = function(_ui: PaneUI)
		model = nil
		table.clear(bodyRoots)
		table.clear(connPanes)
		table.clear(xferPanes)
		table.clear(tunIds)
	end,
}
