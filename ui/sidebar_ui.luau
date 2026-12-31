-- Pure PaneUI bundle for Tern's non-pane sidebar slot (`sidebar.panel`).
-- Runs in an isolated client-side UI VM with no I/O or cx access; all actions
-- that mutate state or open sessions are routed to window.luau via ui.send.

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

local function safe_icon(name: any): string
	if type(name) == "string" and VALID_ICONS[name] then
		return name
	end
	return "server"
end

type FlatRow = {
	rowKey: string,
	id: string,
	live: boolean,
}

local state = {
	model = {
		profiles = {},
		recentIds = {},
		focusedProfileId = "",
		activeCount = 0,
		tunnelCount = 0,
		tunnelSupported = true,
		isRemote = false,
		remoteRpc = false,
		remoteHostName = "",
		remoteNeedsOpen = false,
		updateVersion = "",
		isMobile = false,
	},
	query = "",
	selectedId = "",
	selectedRowKey = "",
	collapsed = {} :: { [string]: boolean },
	listRoots = {} :: { string },
	flatRows = {} :: { FlatRow },
	rowByKey = {} :: { [string]: FlatRow },
	profileById = {} :: { [string]: any },
	rowsByProfile = {} :: { [string]: { FlatRow } },
	groupByDropKey = {} :: { [string]: string },
	groupItemsByDropKey = {} :: { [string]: { string } },
	foldKeyByDropKey = {} :: { [string]: string },
	menuTarget = nil :: any,
	pendingConfirm = nil :: { kind: string, id: string, action: string, value: string }?,
}

local function trim(s: string?): string
	return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function has_forwards(p: any): boolean
	return type(p) == "table" and ((p.forwardCount or 0) > 0)
end

local function tunnel_active(p: any): boolean
	if type(p) ~= "table" then return false end
	local st = p.tunnelStatus
	return st == "active" or st == "starting" or st == "reconnecting"
end

local function matches_query(p: any, q: string): boolean
	if q == "" then
		return true
	end
	if type(p.searchText) == "string" and p.searchText ~= "" then
		return p.searchText:find(q, 1, true) ~= nil
	end
	local hay = (tostring(p.name or "") .. "\t" .. tostring(p.group or "") .. "\t" .. tostring(p.target or "")):lower()
	return hay:find(q, 1, true) ~= nil
end

local function row_class_for(row_key: string, id: string, live: boolean): string
	local cls = "ssh-sb-row"
	if state.selectedRowKey == row_key then
		cls ..= " is-selected"
	end
	if state.model.focusedProfileId == id then
		cls ..= " is-focused"
	end
	if live then
		cls ..= " is-live"
	end
	return cls
end

local function apply_selection(ui: PaneUI, next_row_key: string, next_id: string, scroll: boolean?)
	local prev_row_key = state.selectedRowKey
	if prev_row_key == next_row_key then
		if scroll and next_row_key ~= "" and state.rowByKey[next_row_key] then
			ui.scroll_into_view(next_row_key, "nearest")
		end
		return
	end
	state.selectedRowKey = next_row_key
	state.selectedId = next_id
	if prev_row_key ~= "" then
		local prev_row = state.rowByKey[prev_row_key]
		if prev_row then
			ui.classes(prev_row.rowKey, row_class_for(prev_row.rowKey, prev_row.id, prev_row.live))
		end
	end
	if next_row_key ~= "" then
		local next_row = state.rowByKey[next_row_key]
		if next_row then
			ui.classes(next_row.rowKey, row_class_for(next_row.rowKey, next_row.id, next_row.live))
			if scroll then
				ui.scroll_into_view(next_row.rowKey, "nearest")
			end
		end
	end
end

local function sync_chrome(ui: PaneUI)
	local m = state.model
	local profiles = if type(m.profiles) == "table" then m.profiles else {}
	ui.text("hdr-count", tostring(#profiles))

	local version = m.updateVersion
	if type(version) == "string" and version ~= "" then
		local label = T("ui.side.updateAvailable", { version = version })
		ui.attr("hdr-update", "title", label)
		ui.attr("hdr-update", "aria-label", label)
		ui.classes("hdr-update", "ssh-sb-iconbtn ssh-sb-update")
	else
		ui.classes("hdr-update", "is-hidden")
	end

	if m.isRemote and type(m.remoteHostName) == "string" and m.remoteHostName ~= "" then
		ui.classes("hdr-host", "ssh-sb-host")
		ui.text("hdr-host", m.remoteHostName)
	else
		ui.classes("hdr-host", "ssh-sb-host is-hidden")
		ui.text("hdr-host", "")
	end

	if state.query ~= "" then
		ui.classes("search-clear", "ssh-sb-clear")
	else
		ui.classes("search-clear", "ssh-sb-clear is-hidden")
	end

	local active = tonumber(m.activeCount) or 0
	local tun = tonumber(m.tunnelCount) or 0
	if active > 0 and tun > 0 then
		ui.text("ftr-status", T("ui.side.activeTunnels", { active = active, tunnels = tun }))
	elseif active > 0 then
		ui.text("ftr-status", T("ui.side.active", { n = active }))
	elseif tun > 0 then
		ui.text("ftr-status", T(if tun == 1 then "ui.side.tunnelOne" else "ui.side.tunnelMany", { n = tun }))
	elseif m.isRemote then
		ui.text("ftr-status", if m.remoteHostName ~= "" then T("ui.side.remote", { host = m.remoteHostName }) else T("ui.side.remoteHost"))
	else
		ui.text("ftr-status", T("ui.side.local"))
	end
end

local function clear_list(ui: PaneUI)
	for _, key in state.listRoots do
		ui.remove(key)
	end
	state.listRoots = {}
	state.flatRows = {}
	state.rowByKey = {}
	state.rowsByProfile = {}
	state.groupByDropKey = {}
	state.groupItemsByDropKey = {}
	state.foldKeyByDropKey = {}
end

local function add_list_root(key: string)
	table.insert(state.listRoots, key)
end

local function add_profile_row(ui: PaneUI, parent: string, scope: string, p: any, draggable: boolean)
	local id = tostring(p.id or "")
	local row_key = "row:" .. scope .. ":" .. id
	local live_count = tonumber(p.liveCount) or 0
	local is_live = live_count > 0
	local tstat = tostring(p.tunnelStatus or "")
	local has_tun = tstat == "active" or tstat == "starting" or tstat == "reconnecting"

	ui.el(row_key, parent, "div")
	ui.classes(row_key, row_class_for(row_key, id, is_live or has_tun))
	ui.attr(row_key, "tabindex", "-1")
	ui.bind(row_key, "click")
	ui.bind(row_key, "dblclick")
	ui.bind(row_key, "contextmenu")
	if draggable then
		ui.drag(row_key, "profile:" .. id, { axis = "y" })
	end

	local ico_key = "rico:" .. scope .. ":" .. id
	ui.el(ico_key, row_key, "span")
	ui.classes(ico_key, "ssh-sb-squircle")
	if type(p.color) == "string" and p.color ~= "" then
		ui.attr(ico_key, "data-color", p.color)
	end
	ui.icon(ico_key, safe_icon(p.icon))

	local main_key = "rmain:" .. scope .. ":" .. id
	ui.el(main_key, row_key, "div")
	ui.classes(main_key, "ssh-sb-row-main")

	local top_key = "rtop:" .. scope .. ":" .. id
	ui.el(top_key, main_key, "div")
	ui.classes(top_key, "ssh-sb-row-top")

	local name_key = "rname:" .. scope .. ":" .. id
	ui.el(name_key, top_key, "span")
	ui.classes(name_key, "ssh-sb-row-name")
	local disp_name = if type(p.name) == "string" and p.name ~= "" then p.name else T("ui.unnamed")
	ui.text(name_key, disp_name)

	if is_live then
		local live_key = "rlive:" .. scope .. ":" .. id
		ui.el(live_key, top_key, "span")
		ui.classes(live_key, "ssh-sb-live")
		ui.text(live_key, "●" .. (if live_count > 1 then " " .. tostring(live_count) else ""))
	end

	if has_tun or tstat == "error" then
		local tun_key = "rtun:" .. scope .. ":" .. id
		ui.el(tun_key, top_key, "span")
		local tun_cls = "ssh-sb-tunnel"
		if tstat == "starting" or tstat == "reconnecting" then
			tun_cls ..= " is-warn"
		elseif tstat == "error" then
			tun_cls ..= " is-err"
		end
		ui.classes(tun_key, tun_cls)
		ui.text(tun_key, if tstat == "error" then "!" else "⇄")
		ui.attr(tun_key, "title", if tstat == "active" then T("ui.side.tunnelActive")
			elseif tstat == "reconnecting" then T("ui.side.reconnecting")
			elseif tstat == "starting" then T("ui.bgTunnelStarting")
			else T("ui.side.tunnelError", { error = tostring(p.tunnelError or "") }))
	end

	local tgt_key = "rtgt:" .. scope .. ":" .. id
	ui.el(tgt_key, main_key, "div")
	ui.classes(tgt_key, "ssh-sb-row-target")
	ui.text(tgt_key, tostring(p.target or ""))

	local acts_key = "racts:" .. scope .. ":" .. id
	ui.el(acts_key, row_key, "div")
	ui.classes(acts_key, "ssh-sb-row-acts")

	local sftp_key = "act-sftp:" .. scope .. ":" .. id
	ui.el(sftp_key, acts_key, "button")
	ui.classes(sftp_key, "ssh-sb-rowbtn")
	ui.attr(sftp_key, "type", "button")
	local sftp_label = T("ui.side.openSftp")
	ui.attr(sftp_key, "title", sftp_label)
	ui.attr(sftp_key, "aria-label", sftp_label)
	ui.icon(sftp_key, "folder")
	ui.bind(sftp_key, "click")

	local edit_key = "act-edit:" .. scope .. ":" .. id
	ui.el(edit_key, acts_key, "button")
	ui.classes(edit_key, "ssh-sb-rowbtn")
	ui.attr(edit_key, "type", "button")
	local edit_label = T("ui.edit")
	ui.attr(edit_key, "title", edit_label)
	ui.attr(edit_key, "aria-label", edit_label)
	ui.icon(edit_key, "pen")
	ui.bind(edit_key, "click")

	local more_key = "act-more:" .. scope .. ":" .. id
	ui.el(more_key, acts_key, "button")
	ui.classes(more_key, "ssh-sb-rowbtn")
	ui.attr(more_key, "type", "button")
	ui.attr(more_key, "title", T("ui.side.actions"))
	ui.attr(more_key, "aria-label", T("ui.side.more"))
	ui.icon(more_key, "more")
	ui.bind(more_key, "click")

	local row_rec: FlatRow = { rowKey = row_key, id = id, live = is_live or has_tun }
	table.insert(state.flatRows, row_rec)
	state.rowByKey[row_key] = row_rec
	state.rowsByProfile[id] = state.rowsByProfile[id] or {}
	table.insert(state.rowsByProfile[id], row_rec)
end

local function render_list(ui: PaneUI)
	clear_list(ui)

	local m = state.model
	local profiles = if type(m.profiles) == "table" then m.profiles else {}
	state.profileById = {}
	for _, p in profiles do
		if type(p) == "table" and type(p.id) == "string" and p.id ~= "" then
			state.profileById[p.id] = p
		end
	end

	if m.isRemote and m.remoteNeedsOpen then
		ui.el("sync-box", "list", "div")
		ui.classes("sync-box", "ssh-sb-empty")
		add_list_root("sync-box")

		ui.el("sync-ico", "sync-box", "span")
		ui.classes("sync-ico", "ssh-sb-empty-ico")
		ui.icon("sync-ico", "server")

		ui.el("sync-msg", "sync-box", "div")
		ui.classes("sync-msg", "ssh-sb-empty-msg")
		ui.text("sync-msg", T("ui.side.syncNeeded"))

		ui.el("sync-btn", "sync-box", "button")
		ui.classes("sync-btn", "ssh-sb-btn is-primary")
		ui.attr("sync-btn", "type", "button")
		ui.text("sync-btn", T("ui.side.sync"))
		ui.bind("sync-btn", "click")
		return
	end

	if #profiles == 0 then
		ui.el("empty-box", "list", "div")
		ui.classes("empty-box", "ssh-sb-empty")
		add_list_root("empty-box")

		ui.el("empty-ico", "empty-box", "span")
		ui.classes("empty-ico", "ssh-sb-empty-ico")
		ui.icon("empty-ico", "terminal")

		ui.el("empty-msg", "empty-box", "div")
		ui.classes("empty-msg", "ssh-sb-empty-msg")
		ui.text("empty-msg", T("ui.side.empty"))

		ui.el("empty-acts", "empty-box", "div")
		ui.classes("empty-acts", "ssh-sb-empty-acts")

		ui.el("empty-new", "empty-acts", "button")
		ui.classes("empty-new", "ssh-sb-btn is-primary")
		ui.attr("empty-new", "type", "button")
		ui.text("empty-new", T("ui.new"))
		ui.bind("empty-new", "click")

		if not m.isRemote or m.remoteRpc == true then
			ui.el("empty-import", "empty-acts", "button")
			ui.classes("empty-import", "ssh-sb-btn")
			ui.attr("empty-import", "type", "button")
			ui.text("empty-import", T("ui.side.importFile"))
			ui.bind("empty-import", "click")
		end
		return
	end

	local q = trim(state.query):lower()
	local order: { string } = {}
	local groups: { [string]: { any } } = {}
	for _, p in profiles do
		if type(p) == "table" and matches_query(p, q) then
			local grp = tostring(p.group or "")
			if not groups[grp] then
				groups[grp] = {}
				table.insert(order, grp)
			end
			table.insert(groups[grp], p)
		end
	end

	local recent_items = {}
	if q == "" and type(m.recentIds) == "table" then
		for _, rid in m.recentIds do
			local p = state.profileById[rid]
			if p then
				table.insert(recent_items, p)
				if #recent_items >= 5 then
					break
				end
			end
		end
	end

	if #order == 0 and #recent_items == 0 then
		ui.el("nomatch-box", "list", "div")
		ui.classes("nomatch-box", "ssh-sb-empty")
		add_list_root("nomatch-box")

		ui.el("nomatch-msg", "nomatch-box", "div")
		ui.classes("nomatch-msg", "ssh-sb-empty-msg")
		ui.text("nomatch-msg", T("ui.noMatch"))
		return
	end

	if state.selectedId ~= "" and not state.profileById[state.selectedId] then
		state.selectedId = ""
		state.selectedRowKey = ""
	end

	local can_mutate = (not m.isRemote) or (m.remoteRpc == true)

	local function build_group(sec_key: string, scope: string, title: string, items: { any }, fold_key: string, is_recent: boolean, group_name: string?)
		if #items == 0 then
			return
		end
		local folded = state.collapsed[fold_key] == true
		local allow_drag = (not is_recent) and (q == "") and can_mutate

		ui.el(sec_key, "list", "div")
		ui.classes(sec_key, "ssh-sb-sec")
		add_list_root(sec_key)

		local head_key = "grp-head:" .. fold_key
		ui.el(head_key, sec_key, "button")
		ui.classes(head_key, "ssh-sb-sec-head")
		ui.attr(head_key, "type", "button")
		ui.attr(head_key, "aria-expanded", if folded then "false" else "true")
		ui.bind(head_key, "click")
		if allow_drag and group_name ~= nil then
			state.groupByDropKey[head_key] = group_name
			state.foldKeyByDropKey[head_key] = fold_key
			ui.attr(head_key, "data-drop-accept", "profile:")
			ui.bind(head_key, "drop")
		end

		local chev_key = "grp-chev:" .. fold_key
		ui.el(chev_key, head_key, "span")
		ui.classes(chev_key, "ssh-sb-sec-chev")
		ui.icon(chev_key, if folded then "chev-r" else "chev")

		local lbl_key = "grp-lbl:" .. fold_key
		ui.el(lbl_key, head_key, "span")
		ui.classes(lbl_key, "ssh-sb-sec-title")
		ui.text(lbl_key, title)

		local cnt_key = "grp-cnt:" .. fold_key
		ui.el(cnt_key, head_key, "span")
		ui.classes(cnt_key, "ssh-sb-sec-count")
		ui.text(cnt_key, tostring(#items))

		if not folded then
			local items_key = "grp-items:" .. fold_key
			ui.el(items_key, sec_key, "div")
			ui.classes(items_key, "ssh-sb-sec-items")
			if allow_drag and group_name ~= nil then
				state.groupByDropKey[items_key] = group_name
				local id_list: { string } = {}
				for _, p in items do
					table.insert(id_list, tostring(p.id or ""))
				end
				state.groupItemsByDropKey[items_key] = id_list
				ui.attr(items_key, "data-drop-accept", "profile:")
				ui.bind(items_key, "drop")
			end
			for _, p in items do
				add_profile_row(ui, items_key, scope, p, allow_drag)
			end
		end
	end

	if #recent_items > 0 then
		build_group("sec:recent", "recent", T("ui.recent"), recent_items, "recent", true, nil)
	end
	for idx, grp_name in order do
		local label = if grp_name == "" then T("ui.ungrouped") else grp_name
		build_group("sec:g" .. tostring(idx), "g" .. tostring(idx), label, groups[grp_name], "grp:" .. grp_name, false, grp_name)
	end

	if state.selectedRowKey ~= "" and not state.rowByKey[state.selectedRowKey] then
		local fallback = state.selectedId ~= "" and state.rowsByProfile[state.selectedId]
		if fallback and fallback[1] then
			state.selectedRowKey = fallback[1].rowKey
			ui.classes(fallback[1].rowKey, row_class_for(fallback[1].rowKey, fallback[1].id, fallback[1].live))
		else
			state.selectedRowKey = ""
		end
	end
end

local function list_unchanged(prev: any, next_m: any): boolean
	if type(prev) ~= "table" or type(next_m) ~= "table" then return false end
	if prev.isRemote ~= next_m.isRemote or prev.remoteRpc ~= next_m.remoteRpc
		or prev.remoteNeedsOpen ~= next_m.remoteNeedsOpen
		or prev.tunnelSupported ~= next_m.tunnelSupported then
		return false
	end
	local pa = if type(prev.profiles) == "table" then prev.profiles else {}
	local pb = if type(next_m.profiles) == "table" then next_m.profiles else {}
	if #pa ~= #pb then return false end
	for i, a in pa do
		local b = pb[i]
		if type(b) ~= "table"
			or a.id ~= b.id or a.name ~= b.name or a.group ~= b.group
			or a.target ~= b.target or a.color ~= b.color or a.icon ~= b.icon
			or a.confirmConnect ~= b.confirmConnect or a.forwardCount ~= b.forwardCount
			or a.liveCount ~= b.liveCount or a.tunnelStatus ~= b.tunnelStatus
			or a.tunnelError ~= b.tunnelError or a.searchText ~= b.searchText then
			return false
		end
	end
	local ra = if type(prev.recentIds) == "table" then prev.recentIds else {}
	local rb = if type(next_m.recentIds) == "table" then next_m.recentIds else {}
	if #ra ~= #rb then return false end
	for i, id in ra do
		if rb[i] ~= id then return false end
	end
	return true
end

local function trigger_connect(ui: PaneUI, profile: any, mode: string, how: string)
	if not profile or type(profile.id) ~= "string" then
		return
	end
	if profile.confirmConnect == true and (mode == "shell" or mode == "forward") then
		state.pendingConfirm = {
			kind = "connect",
			id = profile.id,
			action = "connect",
			value = mode .. "\t" .. how,
		}
		local label = if type(profile.name) == "string" and profile.name ~= "" then profile.name else tostring(profile.target or profile.id)
		ui.confirm("list", {
			title = T("ui.side.connectTitle", { name = label }),
			message = T(if mode == "forward" then "ui.side.openForwards" else "ui.side.openTerminal", { target = tostring(profile.target or "") }),
			confirm = T("ui.connectBtn"),
			cancel = T("ui.cancel"),
			default = "confirm",
		})
		return
	end
	ui.send(profile.id, "connect", mode .. "\t" .. how)
end

local function trigger_bg_tunnel(ui: PaneUI, profile: any)
	if not profile or type(profile.id) ~= "string" then
		return
	end
	if tunnel_active(profile) then
		ui.send(profile.id, "bg-tunnel", "")
		return
	end
	if profile.confirmConnect == true then
		state.pendingConfirm = {
			kind = "bg-tunnel",
			id = profile.id,
			action = "bg-tunnel",
			value = "",
		}
		local label = if type(profile.name) == "string" and profile.name ~= "" then profile.name else tostring(profile.target or profile.id)
		ui.confirm("list", {
			title = T("ui.side.tunnelTitle", { name = label }),
			message = T("ui.side.tunnelBody", { target = tostring(profile.target or "") }),
			confirm = T("ui.startTunnel"),
			cancel = T("ui.cancel"),
			default = "confirm",
		})
		return
	end
	ui.send(profile.id, "bg-tunnel", "")
end

local function trigger_delete(ui: PaneUI, profile: any)
	if not profile or type(profile.id) ~= "string" then
		return
	end
	state.pendingConfirm = {
		kind = "delete",
		id = profile.id,
		action = "delete",
		value = "",
	}
	local label = if type(profile.name) == "string" and profile.name ~= "" then profile.name else tostring(profile.target or profile.id)
	ui.confirm("list", {
		title = T("ui.side.deleteTitle", { name = label }),
		message = T("ui.deleteBody"),
		confirm = T("ui.delete"),
		cancel = T("ui.cancel"),
		destructive = true,
		default = "cancel",
	})
end

local function open_row_menu(ui: PaneUI, profile: any, x: number?, y: number?)
	if not profile then
		return
	end
	state.menuTarget = profile
	local can_mutate = (state.model.isRemote ~= true) or (state.model.remoteRpc == true)
	local rows: { any } = {
		{ id = "connect-tab", label = T("ui.connect"), keys = "↵" },
		{ id = "connect-beside", label = T("ui.beside"), keys = "⇧↵" },
		{ id = "connect-below", label = T("ui.below") },
		{ id = "sftp", label = T("ui.side.openSftp"), keys = "S" },
	}
	if has_forwards(profile) then
		table.insert(rows, { id = "forward", label = T("ui.forwardOnly") })
		if state.model.tunnelSupported ~= false and can_mutate then
			table.insert(rows, {
				id = "bg-tunnel",
				label = if tunnel_active(profile) then T("ui.side.stopTunnel") else T("ui.side.startTunnel"),
				keys = "T",
				destructive = tunnel_active(profile),
			})
		end
	end
	table.insert(rows, "-")
	if can_mutate then
		table.insert(rows, { id = "inspect", label = T("ui.side.details"), keys = "I" })
		table.insert(rows, { id = "diagnose", label = T("ui.side.diagnose"), keys = "P" })
	end
	table.insert(rows, { id = "edit", label = T("ui.editProfile") .. "…", keys = "E" })
	table.insert(rows, { id = "copy-cmd", label = T("ui.copyCmd"), keys = "Y" })
	if can_mutate then
		table.insert(rows, { id = "duplicate", label = T("ui.duplicate"), keys = "D" })
		table.insert(rows, "-")
		table.insert(rows, { id = "delete", label = T("ui.delete") .. "…", keys = "X", destructive = true })
	end
	ui.menu("list", rows, if x and y then { x = x, y = y } else nil)
end

-- The selected profile only while its row is visible: a search filter can hide
-- the selection, and shortcuts must not act on a connection the user cannot see.
-- `allow_first` falls back to the first visible row (Enter in the search box).
local function selected_profile(allow_first: boolean?): any
	local row = state.rowByKey[state.selectedRowKey]
	if row and row.id == state.selectedId and state.profileById[row.id] then
		return state.profileById[row.id]
	end
	local rows = state.selectedId ~= "" and state.rowsByProfile[state.selectedId]
	if rows and rows[1] and state.profileById[state.selectedId] then
		return state.profileById[state.selectedId]
	end
	if not allow_first then return nil end
	local first = state.flatRows[1]
	return if first then state.profileById[first.id] else nil
end

local function step_selection(ui: PaneUI, delta: number)
	local total = #state.flatRows
	if total == 0 then
		return
	end
	local cur_idx = 0
	if state.selectedRowKey ~= "" then
		for i, row in state.flatRows do
			if row.rowKey == state.selectedRowKey then
				cur_idx = i
				break
			end
		end
	end
	if cur_idx == 0 and state.selectedId ~= "" then
		for i, row in state.flatRows do
			if row.id == state.selectedId then
				cur_idx = i
				break
			end
		end
	end
	local next_idx = if cur_idx == 0
		then (if delta > 0 then 1 else total)
		else math.clamp(cur_idx + delta, 1, total)
	local target = state.flatRows[next_idx]
	apply_selection(ui, target.rowKey, target.id, true)
end

local offset = 0
local maximized = false
local folded = false
local dragStart: number? = nil
local fromMax = false

local function resize(ui: PaneUI, delta: number)
	local base = if maximized or fromMax then 80 else 40
	ui.attr("root", "--ssh-height", `calc({base}vh + {delta}px)`)
end

local function apply_layout(ui: PaneUI, save: boolean)
	local mobile = state.model.isMobile == true
	local root_cls = "ssh-sb"
	if mobile then root_cls ..= " is-mobile" end
	if folded then root_cls ..= " is-folded" end
	ui.classes("root", root_cls)
	if not mobile then
		resize(ui, if maximized then 0 else offset)
	end
	ui.attr("hdr-left", "aria-expanded", tostring(not folded))
	ui.attr("hdr-left", "title", if folded then T("ui.side.expand") else T("ui.side.collapse"))
	ui.text("btn-size", if maximized and not folded then "↙" else "↗")
	local label = if maximized and not folded then T("ui.side.restore") else T("ui.side.maximize")
	ui.attr("btn-size", "title", label)
	ui.attr("btn-size", "aria-label", label)
	if save then
		ui.send("root", "layout", `{offset}:{if maximized then 1 else 0}:{if folded then 1 else 0}:{if fromMax then 1 else 0}`)
	end
end

local function localize_controls(ui: PaneUI)
	ui.attr("grip", "title", T("ui.side.resize"))
	local new_label = T("ui.new")
	ui.attr("btn-new", "title", new_label)
	ui.attr("btn-new", "aria-label", new_label)
	ui.attr("btn-quick", "title", T("ui.side.quickHint"))
	ui.attr("btn-quick", "aria-label", T("ui.quick"))
	local import_label = T("ui.side.import")
	ui.attr("btn-open", "title", import_label)
	ui.attr("btn-open", "aria-label", import_label)
	ui.attr("search-input", "placeholder", T("ui.side.search"))
	ui.attr("search-input", "aria-label", T("ui.side.searchAria"))
	local clear_label = T("ui.side.clear")
	ui.attr("search-clear", "title", clear_label)
	ui.attr("search-clear", "aria-label", clear_label)
	ui.text("ftr-mgr", T("ui.export"))
	apply_layout(ui, false)
end

local function parse_row_key(key: string): (string?, string?)
	local scope, id = key:match("^row:([^:]+):(.+)$")
	if scope and id then
		return scope, id
	end
	return nil, nil
end

return {
	mount = function(ui: PaneUI, model: any)
		if type(model) == "table" then
			state.model = model
		end

		ui.el("root", "", "div")
		local saved, large, small, high = tostring(model.layout or ""):match("^(-?%d+):([01]):([01]):([01])$")
		fromMax = high == "1"
		offset = tonumber(saved) or 0
		maximized = large == "1"
		folded = small == "1"
		dragStart = nil

		ui.el("grip", "root", "div")
		ui.classes("grip", "ssh-sb-grip")
		for _, event in { "pointerdown", "pointermove", "pointerup", "pointercancel", "dblclick" } do
			ui.bind("grip", event)
		end
		ui.drag("grip", "resize", { axis = "y", threshold = 1 })

		-- Header
		ui.el("hdr", "root", "div")
		ui.classes("hdr", "ssh-sb-hdr")

		ui.el("hdr-left", "hdr", "button")
		ui.attr("hdr-left", "type", "button")
		ui.bind("hdr-left", "click")
		ui.classes("hdr-left", "ssh-sb-title")

		ui.el("hdr-ico", "hdr-left", "span")
		ui.classes("hdr-ico", "ssh-sb-ico")
		ui.icon("hdr-ico", "terminal")

		ui.el("hdr-label", "hdr-left", "span")
		ui.classes("hdr-label", "ssh-sb-name")
		ui.text("hdr-label", "SSH")

		ui.el("hdr-update", "hdr", "button")
		ui.attr("hdr-update", "type", "button")
		ui.bind("hdr-update", "click")

		ui.el("hdr-meta", "hdr", "div")
		ui.classes("hdr-meta", "ssh-sb-meta")

		ui.el("hdr-count", "hdr-meta", "span")
		ui.classes("hdr-count", "ssh-sb-badge")

		ui.el("hdr-host", "hdr-meta", "span")
		ui.classes("hdr-host", "ssh-sb-host is-hidden")

		ui.el("hdr-actions", "hdr", "div")
		ui.classes("hdr-actions", "ssh-sb-actions")

		ui.el("btn-new", "hdr-actions", "button")
		ui.classes("btn-new", "ssh-sb-iconbtn")
		ui.attr("btn-new", "type", "button")
		ui.icon("btn-new", "plus")
		ui.bind("btn-new", "click")

		ui.el("btn-quick", "hdr-actions", "button")
		ui.classes("btn-quick", "ssh-sb-iconbtn")
		ui.attr("btn-quick", "type", "button")
		ui.icon("btn-quick", "bolt")
		ui.bind("btn-quick", "click")
		ui.bind("btn-quick", "contextmenu")

		ui.el("btn-open", "hdr-actions", "button")
		ui.classes("btn-open", "ssh-sb-iconbtn")
		ui.attr("btn-open", "type", "button")
		ui.icon("btn-open", "file")
		ui.bind("btn-open", "click")

		ui.el("btn-size", "hdr-actions", "button")
		ui.classes("btn-size", "ssh-sb-iconbtn ssh-sb-size")
		ui.attr("btn-size", "type", "button")
		ui.bind("btn-size", "click")

		-- Search
		ui.el("search-wrap", "root", "div")
		ui.classes("search-wrap", "ssh-sb-search")

		ui.el("search-ico", "search-wrap", "span")
		ui.classes("search-ico", "ssh-sb-search-ico")
		ui.icon("search-ico", "search")

		ui.el("search-input", "search-wrap", "input")
		ui.classes("search-input", "ssh-sb-input")
		ui.attr("search-input", "type", "text")
		ui.bind("search-input", "input")
		ui.debounce("search-input", 80)
		ui.shortcut("search-input", "escape", "clear-search")
		ui.shortcut("search-input", "enter", "nav-connect")
		ui.shortcut("search-input", "down", "nav-down")
		ui.shortcut("search-input", "up", "nav-up")

		ui.el("search-clear", "search-wrap", "button")
		ui.classes("search-clear", "ssh-sb-clear is-hidden")
		ui.attr("search-clear", "type", "button")
		ui.icon("search-clear", "x")
		ui.bind("search-clear", "click")

		-- Scrollable list
		ui.el("list", "root", "div")
		ui.classes("list", "ssh-sb-list")
		ui.attr("list", "tabindex", "0")
		ui.shortcut("list", "down", "nav-down")
		ui.shortcut("list", "up", "nav-up")
		ui.shortcut("list", "enter", "nav-connect")
		ui.shortcut("list", "shift+enter", "nav-beside")
		ui.shortcut("list", "/", "focus-search")
		ui.shortcut("list", "e", "act-edit")
		ui.shortcut("list", "i", "act-inspect")
		ui.shortcut("list", "p", "act-diagnose")
		ui.shortcut("list", "s", "act-sftp")
		ui.shortcut("list", "t", "act-bg-tunnel")
		ui.shortcut("list", "d", "act-duplicate")
		ui.shortcut("list", "y", "act-copy-cmd")
		ui.shortcut("list", "x", "act-delete")
		ui.shortcut("list", "delete", "act-delete")
		ui.shortcut("list", "n", "act-new")
		ui.shortcut("list", "q", "act-quick")

		-- Footer
		ui.el("ftr", "root", "div")
		ui.classes("ftr", "ssh-sb-ftr")

		ui.el("ftr-status", "ftr", "span")
		ui.classes("ftr-status", "ssh-sb-ftr-text")

		ui.el("ftr-mgr", "ftr", "button")
		ui.classes("ftr-mgr", "ssh-sb-ftr-btn")
		ui.attr("ftr-mgr", "type", "button")
		ui.bind("ftr-mgr", "click")

		localize_controls(ui)
		sync_chrome(ui)
		render_list(ui)
	end,

	update = function(ui: PaneUI, model: any)
		local prev = state.model
		if type(model) == "table" then
			state.model = model
		end
		sync_chrome(ui)
		if prev.isMobile ~= state.model.isMobile then
			apply_layout(ui, false)
		end
		if prev.locale ~= state.model.locale then
			localize_controls(ui)
		elseif list_unchanged(prev, state.model) then
			local prev_focus = tostring(prev.focusedProfileId or "")
			local next_focus = tostring(state.model.focusedProfileId or "")
			if prev_focus ~= next_focus then
				if prev_focus ~= "" and state.rowsByProfile[prev_focus] then
					for _, row in state.rowsByProfile[prev_focus] do
						ui.classes(row.rowKey, row_class_for(row.rowKey, row.id, row.live))
					end
				end
				if next_focus ~= "" and state.rowsByProfile[next_focus] then
					for _, row in state.rowsByProfile[next_focus] do
						ui.classes(row.rowKey, row_class_for(row.rowKey, row.id, row.live))
					end
				end
			end
			return
		end
		render_list(ui)
	end,

	event = function(ui: PaneUI, ev: PaneEvent)
		local key = tostring(ev.key or "")
		local kind = tostring(ev.ev or "")

		if key == "grip" then
			if kind == "dblclick" then
				dragStart = nil
				offset, maximized, fromMax = 0, false, false
				apply_layout(ui, true)
			elseif kind == "pointerdown" and ev.button == "primary" then
				dragStart = ev.clientY
			elseif kind == "pointercancel" then
				dragStart = nil
				apply_layout(ui, false)
			elseif dragStart and (kind == "pointermove" or kind == "pointerup") then
				local delta = math.round(dragStart - ev.clientY)
				local dragBase = if maximized then 0 else offset
				if kind == "pointermove" then
					resize(ui, dragBase + delta)
				else
					dragStart = nil
					if delta == 0 then
						resize(ui, dragBase)
					else
						if maximized then
							maximized, fromMax = false, true
						end
						offset = dragBase + delta
						apply_layout(ui, true)
					end
				end
			end
			return
		elseif kind == "click" and key == "hdr-update" then
			ui.send("updates", "click", "")
			return
		elseif kind == "click" and key == "hdr-left" then
			folded = not folded
			apply_layout(ui, true)
			return
		elseif kind == "click" and key == "btn-size" then
			maximized = folded or not maximized
			folded = false
			apply_layout(ui, true)
			return
		end

		if kind == "input" and key == "search-input" then
			state.query = tostring(ev.value or "")
			sync_chrome(ui)
			render_list(ui)
			return
		end

		if kind == "shortcut" then
			local act = tostring(ev.value or "")
			local can_mutate = (state.model.isRemote ~= true) or (state.model.remoteRpc == true)
			if act == "clear-search" then
				if state.query ~= "" then
					state.query = ""
					ui.field("search-input", "")
					sync_chrome(ui)
					render_list(ui)
				else
					ui.focus("list")
				end
			elseif act == "focus-search" then
				ui.focus("search-input")
			elseif act == "nav-down" then
				step_selection(ui, 1)
			elseif act == "nav-up" then
				step_selection(ui, -1)
			elseif act == "nav-connect" or act == "nav-beside" then
				local profile = selected_profile(true)
				if profile then
					trigger_connect(ui, profile, "shell", if act == "nav-beside" then "beside" else "tab")
				end
			elseif act == "act-new" then
				ui.send("toolbar", "new", "")
			elseif act == "act-quick" then
				ui.send("toolbar", "quick", "")
			elseif act == "act-edit" then
				local profile = selected_profile(true)
				if profile then ui.send(profile.id, "edit", "") end
			elseif act == "act-inspect" and can_mutate then
				local profile = selected_profile(true)
				if profile then ui.send(profile.id, "inspect", "1") end
			elseif act == "act-diagnose" and can_mutate then
				local profile = selected_profile(true)
				if profile then ui.send(profile.id, "inspect", "2") end
			elseif act == "act-sftp" then
				local profile = selected_profile(true)
				if profile then ui.send(profile.id, "sftp", "") end
			elseif act == "act-bg-tunnel" and can_mutate and state.model.tunnelSupported ~= false then
				local profile = selected_profile()
				if profile and has_forwards(profile) then trigger_bg_tunnel(ui, profile) end
			elseif act == "act-duplicate" and can_mutate then
				local profile = selected_profile()
				if profile then ui.send(profile.id, "duplicate", "") end
			elseif act == "act-copy-cmd" then
				local profile = selected_profile(true)
				if profile then ui.send(profile.id, "copy-cmd", "") end
			elseif act == "act-delete" and can_mutate then
				local profile = selected_profile()
				if profile then trigger_delete(ui, profile) end
			end
			return
		end

		if kind == "menu" and key == "btn-quick" then
			if ev.value == "quick-form" then ui.send("toolbar", "quick-form", "") end
			return
		end
		if kind == "menu" and key == "list" then
			local profile = state.menuTarget
			state.menuTarget = nil
			local choice = tostring(ev.value or "")
			if not profile or choice == "" then
				return
			end
			if choice == "connect-tab" then
				trigger_connect(ui, profile, "shell", "tab")
			elseif choice == "connect-beside" then
				trigger_connect(ui, profile, "shell", "beside")
			elseif choice == "connect-below" then
				trigger_connect(ui, profile, "shell", "below")
			elseif choice == "sftp" then
				ui.send(profile.id, "sftp", "")
			elseif choice == "forward" then
				trigger_connect(ui, profile, "forward", "tab")
			elseif choice == "bg-tunnel" then
				trigger_bg_tunnel(ui, profile)
			elseif choice == "inspect" then
				ui.send(profile.id, "inspect", "1")
			elseif choice == "diagnose" then
				ui.send(profile.id, "inspect", "2")
			elseif choice == "copy-cmd" then
				ui.send(profile.id, "copy-cmd", "")
			elseif choice == "edit" then
				ui.send(profile.id, "edit", "")
			elseif choice == "duplicate" then
				ui.send(profile.id, "duplicate", "")
			elseif choice == "delete" then
				trigger_delete(ui, profile)
			end
			return
		end

		if kind == "confirm" and key == "list" then
			local pending = state.pendingConfirm
			state.pendingConfirm = nil
			if pending and ev.value == "confirm" then
				ui.send(pending.id, pending.action, pending.value)
			end
			return
		end

		if kind == "drop" then
			local grp_name = state.groupByDropKey[key]
			if grp_name == nil then
				return
			end
			local moved_id, idx_str = tostring(ev.value or ""):match("^profile:([^\t]+)\t([^\t]*)")
			if not moved_id or moved_id == "" then
				return
			end
			local fold_key = state.foldKeyByDropKey[key]
			if fold_key and state.collapsed[fold_key] then
				state.collapsed[fold_key] = nil
			end
			local target_idx = ""
			if key:sub(1, 10) == "grp-items:" then
				local n = tonumber(idx_str)
				if n ~= nil then
					local slot = math.floor(n)
					local items = state.groupItemsByDropKey[key]
					if items then
						for i, existing_id in items do
							if existing_id == moved_id then
								if slot == i - 1 or slot == i then
									return
								end
								if i <= slot then
									slot -= 1
								end
								break
							end
						end
					end
					target_idx = tostring(slot + 1)
				end
			end
			ui.send("reorder", "reorder", moved_id .. "\t" .. grp_name .. "\t" .. target_idx)
			return
		end

		if kind == "click" then
			if key == "search-clear" then
				state.query = ""
				ui.field("search-input", "")
				sync_chrome(ui)
				render_list(ui)
				ui.focus("search-input")
				return
			elseif key == "btn-new" or key == "empty-new" then
				ui.send("toolbar", "new", "")
				return
			elseif key == "btn-quick" then
				ui.send("toolbar", "quick", "")
				return
			elseif key == "ftr-mgr" then
				ui.send("toolbar", "export", "")
				return
			elseif key == "sync-btn" then
				ui.send("toolbar", "open-manager", "")
				return
			elseif key == "empty-import" or key == "btn-open" then
				ui.send("toolbar", "import", "")
				return
			end

			local fold_key = key:match("^grp%-head:(.+)$")
			if fold_key then
				state.collapsed[fold_key] = not state.collapsed[fold_key]
				render_list(ui)
				return
			end

			local sftp_id = key:match("^act%-sftp:[^:]+:(.+)$")
			if sftp_id then
				ui.send(sftp_id, "sftp", "")
				return
			end

			local edit_id = key:match("^act%-edit:[^:]+:(.+)$")
			if edit_id then
				ui.send(edit_id, "edit", "")
				return
			end

			local more_id = key:match("^act%-more:[^:]+:(.+)$")
			if more_id then
				local scope = key:match("^act%-more:([^:]+):")
				local profile = state.profileById[more_id]
				if profile then
					if scope then
						apply_selection(ui, "row:" .. scope .. ":" .. more_id, more_id, false)
					end
					open_row_menu(ui, profile, ev.clientX, ev.clientY)
				end
				return
			end

			local _, row_id = parse_row_key(key)
			if row_id then
				if type(ev.target) == "string" and ev.target:sub(1, 4) == "act-" then
					return
				end
				if state.model.isMobile and state.selectedRowKey == key then
					local profile = state.profileById[row_id]
					if profile then
						trigger_connect(ui, profile, "shell", "tab")
					end
					return
				end
				apply_selection(ui, key, row_id, false)
				if ev.shift then
					local profile = state.profileById[row_id]
					if profile then
						trigger_connect(ui, profile, "shell", "beside")
					end
				end
				return
			end
		end

		if kind == "dblclick" then
			local _, row_id = parse_row_key(key)
			if row_id then
				if type(ev.target) == "string" and ev.target:sub(1, 4) == "act-" then
					return
				end
				local profile = state.profileById[row_id]
				if profile then
					trigger_connect(ui, profile, "shell", if ev.shift then "beside" else "tab")
				end
			end
			return
		end

		if kind == "contextmenu" then
			if key == "btn-quick" then
				ui.menu(key, { { id = "quick-form", label = T("ui.side.quickSave") } }, { x = ev.clientX, y = ev.clientY })
				return
			end
			local _, row_id = parse_row_key(key)
			if row_id then
				apply_selection(ui, key, row_id, false)
				local profile = state.profileById[row_id]
				if profile then
					open_row_menu(ui, profile, ev.clientX, ev.clientY)
				end
			end
			return
		end
	end,

	unmount = function(_ui: PaneUI)
		state.query = ""
		state.selectedId = ""
		state.selectedRowKey = ""
		state.menuTarget = nil
		state.pendingConfirm = nil
		state.listRoots = {}
		state.flatRows = {}
		state.rowByKey = {}
		state.rowsByProfile = {}
		state.groupByDropKey = {}
		state.groupItemsByDropKey = {}
		state.foldKeyByDropKey = {}
	end,
}
