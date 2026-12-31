-- Pure PaneUI: the service owns directory order and remote paths. A row's
-- numeric id is meaningful only within the listing that produced it.
local T = tern.i18n.t
local model, menu, draft
local rows = {}
local shortcuts = { "↵", "F2", "Space", "/" }
local PERM_ROWS = {
	{ id = "owner", labelKey = "ui.files.permOwner", bits = { 256, 128, 64 } },
	{ id = "group", labelKey = "ui.files.permGroup", bits = { 32, 16, 8 } },
	{ id = "other", labelKey = "ui.files.permOther", bits = { 4, 2, 1 } },
}
local chmodState = {
	rowId = nil,
	revision = nil,
	baseOctal = "",
	special = 0,
	bits = 0,
	input = "",
	invalid = false,
	focused = false,
}

local function node(ui, key, parent, tag, class, text)
	ui.el(key, parent, tag)
	ui.classes(key, class)
	if text then ui.text(key, text) end
end

local function show(ui, key, class, visible)
	ui.classes(key, if visible then class else "hidden")
end

local function tooltip(ui, key, title)
	ui.attr(key, "aria-label", title)
	ui.attr(key, "title", title)
end

local function button(ui, parent, key, icon, label, title, variant)
	node(ui, key, parent, "button", "btn " .. (variant or ""))
	ui.attr(key, "type", "button")
	if title then tooltip(ui, key, title) end
	if icon then
		node(ui, key .. ":icon", key, "span", "icon")
		ui.icon(key .. ":icon", icon)
	end
	if label ~= nil then node(ui, key .. ":label", key, "span", "label", label) end
	ui.bind(key, "click")
end

local function disable(ui, key, disabled)
	if disabled then ui.attr(key, "disabled", "disabled") else ui.unset(key, "disabled") end
end

local function pressed(ui, key, on)
	ui.attr(key, "aria-pressed", if on then "true" else "false")
end

local function field(ui, key, parent, label, placeholder, value)
	node(ui, key, parent, "input", "field")
	ui.attr(key, "type", "text")
	ui.attr(key, "aria-label", label)
	ui.attr(key, "placeholder", placeholder)
	ui.attr(key, "spellcheck", "false")
	ui.attr(key, "autocomplete", "off")
	ui.field(key, value)
	ui.bind(key, "input")
	ui.shortcut(key, "enter", "submit")
end

local function toneClass(tone)
	if tone == "accent" or tone == "info" then return "tone-accent"
	elseif tone == "live" then return "tone-live"
	elseif tone == "warning" then return "tone-warning"
	elseif tone == "success" then return "tone-success"
	elseif tone == "error" then return "tone-error"
	elseif tone == "muted" then return "tone-muted"
	end
	return "tone-neutral"
end

local function syncChmodUI(ui, busy)
	for _, r in PERM_ROWS do
		for _, mask in r.bits do
			local on = bit32.band(chmodState.bits, mask) ~= 0
			local key = "perm-bit:" .. tostring(mask)
			pressed(ui, key, on)
			disable(ui, key, busy)
		end
	end
	local trimmed = chmodState.input:gsub("^%s+", ""):gsub("%s+$", "")
	local changed = not chmodState.invalid and trimmed ~= "" and trimmed ~= chmodState.baseOctal
	ui.classes("insp-chmod-apply", if changed then "btn chmod-apply primary" else "btn chmod-apply")
	disable(ui, "insp-chmod-apply", busy or chmodState.invalid or trimmed == "")
	disable(ui, "insp-chmod-input", busy)
	show(ui, "insp-chmod-err", "insp-chmod-err", chmodState.invalid)
	if chmodState.invalid then
		ui.text("insp-chmod-err", T("ui.files.invalidMode"))
	end
end

local function localize(ui, labels)
	tooltip(ui, "toggle-places", T("ui.files.togglePlaces"))
	tooltip(ui, "places-narrow", T("ui.files.togglePlaces"))
	tooltip(ui, "toggle-inspector", T("ui.files.toggleInspector"))
	tooltip(ui, "info-dock", T("ui.files.toggleInspector"))
	tooltip(ui, "close-inspector", T("ui.files.closePanel"))
	tooltip(ui, "close-inspector-empty", T("ui.files.closePanel"))
	tooltip(ui, "close-places", T("ui.files.closePanel"))
	tooltip(ui, "parent", T("ui.files.parent"))
	tooltip(ui, "refresh", T("ui.files.refresh"))
	tooltip(ui, "root", T("ui.files.root"))
	tooltip(ui, "copy-path", T("ui.files.copyCurrent"))
	tooltip(ui, "mkdir", T("ui.files.mkdir"))
	tooltip(ui, "toggle-hidden", T("ui.files.toggleHidden"))
	tooltip(ui, "empty-show-hidden", T("ui.files.toggleHidden"))
	tooltip(ui, "upload", T("ui.files.uploadTip"))
	tooltip(ui, "more-actions", T("ui.files.moreActions"))
	tooltip(ui, "clear-filter", T("ui.files.clearFilter"))
	tooltip(ui, "cancel-op", T("ui.files.cancelOperation"))
	tooltip(ui, "page=-1", T("ui.files.previousPage"))
	tooltip(ui, "page=1", T("ui.files.nextPage"))
	tooltip(ui, "insp-copy-path", T("ui.files.copyPath"))
	tooltip(ui, "insp-preview", T("ui.files.preview"))
	tooltip(ui, "insp-edit", T("ui.files.edit"))
	tooltip(ui, "insp-download", T("ui.files.menuDownload"))
	tooltip(ui, "insp-rename", T("ui.files.rename"))

	ui.text("places-narrow:label", T("ui.files.places"))
	ui.text("empty-show-hidden:label", T("ui.files.showHidden"))
	ui.text("mkdir:label", T("ui.files.newFolderBtn"))
	ui.text("upload:label", labels.upload)
	ui.text("info-dock:label", T("ui.files.info"))
	ui.text("places-hdr-title", T("ui.files.places"))
	ui.text("place-home:label", T("ui.files.homePlace"))
	ui.text("place-root:label", T("ui.files.rootPlace"))
	ui.text("bookmarks-hdr-title", T("ui.files.bookmarksHeading"))
	ui.text("bookmarks-empty", T("ui.files.noBookmarks"))
	ui.text("recent-hdr-title", T("ui.files.recentHeading"))
	ui.text("recent-empty", T("ui.files.noRecent"))
	ui.text("batch-download:label", labels.download)
	ui.text("batch-delete:label", labels.delete)
	ui.text("clear-marks:label", labels.clearSelection)
	ui.text("col-perm-hdr", T("ui.files.permCol"))
	ui.text("insp-empty-title", T("ui.files.inspector"))
	ui.text("insp-empty", T("ui.files.noSelection"))
	ui.text("insp-preview:label", T("ui.files.menuPreview"))
	ui.text("insp-edit:label", T("ui.edit"))
	ui.text("insp-download:label", T("ui.files.menuDownload"))
	ui.text("insp-rename:label", T("ui.files.dockRename"))
	ui.text("insp-info-title", T("ui.files.infoSection"))
	ui.text("insp-path-lbl", T("ui.files.pathLabel"))
	ui.text("insp-mod-lbl", T("ui.files.modified"))
	ui.text("insp-size-lbl", T("ui.files.size"))
	ui.text("insp-mode-lbl", T("ui.files.mode"))
	ui.text("insp-target-lbl", T("ui.files.targetLabel"))
	ui.text("insp-perm-title", T("ui.files.mode"))
	ui.text("insp-chmod-apply:label", T("ui.files.apply"))
	for _, r in PERM_ROWS do
		ui.text("perm-row-lbl:" .. r.id, T(r.labelKey))
	end
	ui.attr("query", "aria-label", T("ui.files.filterEntries"))
	ui.attr("query", "placeholder", labels.filter)
	ui.attr("entries", "aria-label", T("ui.files.remoteFiles"))
	for i, label in labels.shortcuts do
		ui.text("hint:" .. i, label)
	end
end

local function buildChrome(ui)
	node(ui, "chrome", "files", "div", "chrome")
	node(ui, "bar-main", "chrome", "div", "bar-row chrome-bar")
	button(ui, "bar-main", "toggle-places", "sidebar", nil, nil, "ghost icon-btn toggle-places-btn")
	node(ui, "nav", "bar-main", "div", "sftp-nav")
	button(ui, "nav", "parent", "arrow-up", nil, nil, "ghost icon-btn")
	button(ui, "nav", "refresh", "refresh", nil, nil, "ghost icon-btn")

	node(ui, "address", "bar-main", "div", "address")
	button(ui, "address", "root", nil, "", nil, "host-pill")
	node(ui, "path", "address", "div", "path")
	button(ui, "address", "copy-path", "copy", nil, nil, "ghost mini-icon-btn copy-path-btn")

	node(ui, "bar-break", "bar-main", "div", "bar-break")

	node(ui, "filter-box", "bar-main", "div", "filter-box")
	node(ui, "filter-icon", "filter-box", "span", "icon filter-icon")
	ui.icon("filter-icon", "search")
	field(ui, "query", "filter-box", T("ui.files.filterEntries"), T("ui.files.filterShort"), "")
	ui.classes("query", "filter-input")
	ui.bind("query", "focus")
	ui.bind("query", "blur")
	ui.shortcut("query", "escape", "clear-filter")
	ui.shortcut("query", "down", "submit")
	ui.shortcut("query", "up", "submit")
	button(ui, "filter-box", "clear-filter", "x", nil, nil, "ghost mini-icon-btn")

	button(ui, "bar-main", "toggle-hidden", nil, ".*", nil, "subtle-btn hidden-btn")
	button(ui, "bar-main", "places-narrow", "pin", "", nil, "subtle-btn places-narrow-btn")
	button(ui, "bar-main", "follow-terminal", "link", "", nil, "pill-btn follow-btn")
	button(ui, "bar-main", "mkdir", "plus", "", nil, "subtle-btn mkdir-btn")
	button(ui, "bar-main", "upload", "push", "", nil, "primary upload-btn")
	button(ui, "bar-main", "more-actions", "more", nil, nil, "ghost icon-btn more-btn")
	button(ui, "bar-main", "toggle-inspector", "dock-right", nil, nil, "ghost icon-btn toggle-inspector-btn")
end

local function buildPlaces(ui)
	node(ui, "places-pane", "workspace", "div", "places-pane")
	node(ui, "places-hdr", "places-pane", "div", "pane-section-hdr")
	node(ui, "places-hdr-title", "places-hdr", "span", "pane-section-title")
	button(ui, "places-hdr", "close-places", "x", nil, nil, "ghost mini-icon-btn close-places-btn")

	node(ui, "places-core", "places-pane", "div", "places-list")
	button(ui, "places-core", "place-home", "home", "", nil, "place-item")
	button(ui, "places-core", "place-root", "server", "", nil, "place-item")

	node(ui, "bookmarks-hdr", "places-pane", "div", "pane-section-hdr")
	node(ui, "bookmarks-hdr-title", "bookmarks-hdr", "span", "pane-section-title")
	button(ui, "bookmarks-hdr", "toggle-bookmark", "pin", nil, nil, "ghost mini-icon-btn")

	node(ui, "bookmarks-list", "places-pane", "div", "places-list")
	node(ui, "bookmarks-empty", "bookmarks-list", "div", "places-empty")

	node(ui, "recent-hdr", "places-pane", "div", "pane-section-hdr")
	node(ui, "recent-hdr-title", "recent-hdr", "span", "pane-section-title")

	node(ui, "recent-list", "places-pane", "div", "places-list")
	node(ui, "recent-empty", "recent-list", "div", "places-empty")
end

local function buildInspector(ui)
	node(ui, "inspector-pane", "workspace", "div", "inspector-pane")
	node(ui, "insp-empty-wrap", "inspector-pane", "div", "insp-empty-wrap")
	node(ui, "insp-empty-hdr", "insp-empty-wrap", "div", "pane-section-hdr")
	node(ui, "insp-empty-title", "insp-empty-hdr", "span", "pane-section-title")
	button(ui, "insp-empty-hdr", "close-inspector-empty", "x", nil, nil, "ghost mini-icon-btn")
	node(ui, "insp-empty", "insp-empty-wrap", "div", "insp-empty")

	node(ui, "insp-content", "inspector-pane", "div", "insp-content")
	node(ui, "insp-header", "insp-content", "div", "insp-header")
	node(ui, "insp-squircle", "insp-header", "div", "insp-squircle")
	node(ui, "insp-icon", "insp-squircle", "span", "icon insp-icon")
	node(ui, "insp-title-wrap", "insp-header", "div", "insp-title-wrap")
	node(ui, "insp-name", "insp-title-wrap", "div", "insp-name")
	node(ui, "insp-sub", "insp-title-wrap", "div", "insp-sub")
	button(ui, "insp-header", "close-inspector", "x", nil, nil, "ghost mini-icon-btn")

	node(ui, "insp-actions", "insp-content", "div", "insp-actions")
	button(ui, "insp-actions", "insp-preview", "eye", "", nil, "subtle-btn insp-act")
	button(ui, "insp-actions", "insp-edit", "pen", "", nil, "subtle-btn insp-act")
	button(ui, "insp-actions", "insp-download", "download", "", nil, "subtle-btn insp-act")
	button(ui, "insp-actions", "insp-rename", "pen", "", nil, "subtle-btn insp-act")

	node(ui, "insp-div-1", "insp-content", "div", "insp-divider")
	node(ui, "insp-info-sec", "insp-content", "div", "insp-section")
	node(ui, "insp-info-title", "insp-info-sec", "div", "pane-section-title")

	node(ui, "insp-path-row", "insp-info-sec", "div", "insp-kv insp-kv-path")
	node(ui, "insp-path-lbl", "insp-path-row", "span", "insp-k")
	node(ui, "insp-path-right", "insp-path-row", "div", "insp-v-copy")
	node(ui, "insp-path-val", "insp-path-right", "span", "insp-v mono")
	button(ui, "insp-path-right", "insp-copy-path", "copy", nil, nil, "ghost mini-icon-btn")

	node(ui, "insp-mod-row", "insp-info-sec", "div", "insp-kv")
	node(ui, "insp-mod-lbl", "insp-mod-row", "span", "insp-k")
	node(ui, "insp-mod-val", "insp-mod-row", "span", "insp-v mono")

	node(ui, "insp-size-row", "insp-info-sec", "div", "insp-kv")
	node(ui, "insp-size-lbl", "insp-size-row", "span", "insp-k")
	node(ui, "insp-size-val", "insp-size-row", "span", "insp-v mono")

	node(ui, "insp-mode-row", "insp-info-sec", "div", "insp-kv")
	node(ui, "insp-mode-lbl", "insp-mode-row", "span", "insp-k")
	node(ui, "insp-mode-val", "insp-mode-row", "span", "insp-v mono")

	node(ui, "insp-target-row", "insp-info-sec", "div", "insp-kv")
	node(ui, "insp-target-lbl", "insp-target-row", "span", "insp-k")
	node(ui, "insp-target-val", "insp-target-row", "span", "insp-v mono")

	node(ui, "insp-perm-div", "insp-content", "div", "insp-divider")
	node(ui, "insp-perm-sec", "insp-content", "div", "insp-section")
	node(ui, "insp-perm-title", "insp-perm-sec", "div", "pane-section-title")

	node(ui, "chmod-grid", "insp-perm-sec", "div", "chmod-grid")
	node(ui, "chmod-hdr", "chmod-grid", "div", "chmod-row chmod-hdr")
	node(ui, "chmod-hdr-sp", "chmod-hdr", "span", "chmod-lbl")
	for _, col in { "R", "W", "X" } do
		node(ui, "chmod-hdr-" .. col, "chmod-hdr", "span", "chmod-col-lbl", col)
	end
	for _, r in PERM_ROWS do
		local rowKey = "chmod-row:" .. r.id
		node(ui, rowKey, "chmod-grid", "div", "chmod-row")
		node(ui, "perm-row-lbl:" .. r.id, rowKey, "span", "chmod-lbl")
		for idx, mask in r.bits do
			local bKey = "perm-bit:" .. tostring(mask)
			node(ui, bKey, rowKey, "button", "perm-switch")
			ui.attr(bKey, "type", "button")
			ui.attr(bKey, "aria-pressed", "false")
			local bitName = if idx == 1 then "R" elseif idx == 2 then "W" else "X"
			tooltip(ui, bKey, r.id .. " " .. bitName)
			node(ui, bKey .. ":knob", bKey, "span", "perm-knob")
			ui.bind(bKey, "click")
		end
	end

	node(ui, "chmod-foot", "insp-perm-sec", "div", "chmod-foot")
	field(ui, "insp-chmod-input", "chmod-foot", T("ui.files.mode"), "0644", "")
	ui.classes("insp-chmod-input", "field chmod-input")
	ui.bind("insp-chmod-input", "focus")
	ui.bind("insp-chmod-input", "blur")
	ui.shortcut("insp-chmod-input", "escape", "cancel")
	button(ui, "chmod-foot", "insp-chmod-apply", nil, "", nil, "chmod-apply")
	node(ui, "insp-chmod-err", "insp-perm-sec", "div", "hidden")
end

local function updateChrome(ui, m, prev)
	local blocked = m.busy or not m.loaded

	pressed(ui, "toggle-places", m.placesState == "open" or (m.placesState == "auto" and m.wide))
	pressed(ui, "places-narrow", m.placesState == "open")
	pressed(ui, "toggle-inspector", m.inspectorState == "open" or (m.inspectorState == "auto" and m.wide))
	pressed(ui, "info-dock", m.inspectorState == "open")

	disable(ui, "parent", blocked or m.atRoot)
	disable(ui, "refresh", m.busy or not m.ready)
	disable(ui, "root", m.busy)
	ui.text("root:label", if m.hostName and m.hostName ~= "" then m.hostName else "/")
	disable(ui, "copy-path", not m.loaded)
	disable(ui, "follow-terminal", not m.ready)
	disable(ui, "mkdir", blocked)
	disable(ui, "toggle-hidden", m.busy)
	pressed(ui, "toggle-hidden", m.hidden)
	disable(ui, "upload", blocked)
	disable(ui, "more-actions", m.busy)

	if not prev or prev.revision ~= m.revision or prev.atRoot ~= m.atRoot then
		if prev then
			ui.remove("root-slash")
			for i in prev.crumbs do ui.remove("part:" .. i) end
		end
		if m.atRoot and #m.crumbs == 0 then
			node(ui, "root-slash", "path", "span", "current", "/")
		else
			button(ui, "path", "root-slash", nil, "/", T("ui.files.root"), "crumb-btn")
		end
		for i, part in m.crumbs do
			local key = "part:" .. i
			node(ui, key, "path", "div", "part")
			node(ui, "sep:" .. i, key, "span", "sep", "›")
			if part.current then
				node(ui, "current", key, "span", "current", part.label)
			else
				button(ui, key, "crumb=" .. (2 * i), nil, part.label, nil, "crumb-btn")
			end
		end
		if #m.crumbs > 0 then ui.scroll_into_view("current", "nearest") end
	end
	if not m.atRoot or #m.crumbs > 0 then
		disable(ui, "root-slash", m.busy)
	end
	for i, part in m.crumbs do
		if not part.current then disable(ui, "crumb=" .. (2 * i), m.busy or part.disabled) end
	end

	pressed(ui, "follow-terminal", m.follow ~= "off")
	local pin = if m.follow == "pin" and m.pinned then " #" .. m.pinned else ""
	ui.text("follow-terminal:label", T("ui.files.followBtn") .. pin)
	tooltip(ui, "follow-terminal", if pin ~= "" then T("ui.files.followPin", { pin = "#" .. m.pinned })
		elseif m.follow == "auto" then T("ui.files.followAuto")
		else T("ui.files.followOff"))

	local filterVal = m.filter or ""
	if not prev or (not m.filterFocused and filterVal ~= (prev.filter or "")) then
		ui.field("query", filterVal)
	end
	if (m.filterFocusRev or 0) ~= (if prev then (prev.filterFocusRev or 0) else 0) then
		ui.focus("query")
	end
	show(ui, "clear-filter", "btn ghost mini-icon-btn", filterVal ~= "")

	-- Sort column headers
	local function sortMark(col)
		return if m.sort == col then " ▴" else ""
	end
	ui.text("col-name-hdr:label", T("ui.files.name") .. sortMark("name"))
	ui.text("col-mod-hdr:label", T("ui.files.modified") .. sortMark("modified"))
	ui.text("col-size-hdr:label", T("ui.files.size") .. sortMark("size"))
	pressed(ui, "col-name-hdr", m.sort == "name")
	pressed(ui, "col-mod-hdr", m.sort == "modified")
	pressed(ui, "col-size-hdr", m.sort == "size")

	disable(ui, "select-all", blocked or #m.rows == 0)
	pressed(ui, "select-all", m.allMarked)
	ui.text("select-all:label", if m.allMarked then "✓" elseif m.batch then "−" else "")
	local selTitle = (if m.allMarked then m.labels.clearSelection else m.labels.selectAll) .. " (Ctrl/Cmd+A)"
	tooltip(ui, "select-all", selTitle)
end

local function updatePlaces(ui, m, prev)
	disable(ui, "place-home", m.busy)
	disable(ui, "place-root", m.busy)
	pressed(ui, "place-home", m.loaded and m.atHome)
	pressed(ui, "place-root", m.loaded and m.atRoot)

	disable(ui, "toggle-bookmark", m.busy or not m.loaded)
	pressed(ui, "toggle-bookmark", m.bookmarked)
	tooltip(ui, "toggle-bookmark", if m.bookmarked then T("ui.files.unbookmark") else T("ui.files.bookmark"))

	show(ui, "bookmarks-empty", "places-empty", #m.bookmarks == 0)
	local oldBm = if prev then #prev.bookmarks else 0
	for i = #m.bookmarks + 1, oldBm do ui.remove("bookmark=" .. i) end
	for i, item in m.bookmarks do
		local key = "bookmark=" .. i
		if i > oldBm then
			button(ui, "bookmarks-list", key, "pin", item.label, item.title, "place-item")
		elseif item.title ~= prev.bookmarks[i].title or item.label ~= prev.bookmarks[i].label then
			ui.text(key .. ":label", item.label)
			tooltip(ui, key, item.title)
		end
		pressed(ui, key, item.active)
		disable(ui, key, m.busy)
	end

	local rec = m.recent or {}
	local prevRec = if prev and prev.recent then prev.recent else {}
	show(ui, "recent-empty", "places-empty", #rec == 0)
	for i = #rec + 1, #prevRec do ui.remove("recent-slot:" .. i) end
	for i, item in rec do
		local key = "recent-slot:" .. i
		if i > #prevRec then
			button(ui, "recent-list", key, "folder", item.label, item.title, "place-item")
		elseif item.title ~= prevRec[i].title or item.label ~= prevRec[i].label then
			ui.text(key .. ":label", item.label)
			tooltip(ui, key, item.title)
		end
		pressed(ui, key, item.active)
		disable(ui, key, m.busy)
	end
end

local function updateInspector(ui, m, prev)
	if m.inspectorState == "closed" then chmodState.focused = false end
	local insp = m.inspector
	show(ui, "insp-empty-wrap", "insp-empty-wrap", insp == nil)
	show(ui, "insp-content", "insp-content", insp ~= nil)
	if not insp then return end

	local prevInsp = if prev then prev.inspector else nil
	local changed = not prevInsp or prevInsp.id ~= insp.id or prev.revision ~= m.revision
		or prevInsp.name ~= insp.name or prevInsp.modeNum ~= insp.modeNum or prevInsp.size ~= insp.size

	if changed then
		ui.classes("insp-squircle", "insp-squircle " .. toneClass(insp.tone))
		ui.icon("insp-icon", insp.icon)
		ui.text("insp-name", insp.name)
		ui.attr("insp-name", "title", insp.name)
		local sub = if insp.kind == "directory" then insp.kindLabel
			elseif insp.size and insp.size ~= "—" then (insp.size .. " · " .. insp.kindLabel)
			else insp.kindLabel
		ui.text("insp-sub", sub)
		ui.text("insp-path-val", insp.path)
		ui.attr("insp-path-val", "title", insp.path)
		ui.text("insp-mod-val", insp.modified)
		ui.text("insp-size-val", insp.size)
		local modeDisplay = if insp.octal and insp.octal ~= "—" then (insp.modeText .. " (" .. insp.octal .. ")") else insp.modeText
		ui.text("insp-mode-val", modeDisplay)
		show(ui, "insp-target-row", "insp-kv", insp.target ~= nil)
		if insp.target then
			ui.text("insp-target-val", insp.target)
			ui.attr("insp-target-val", "title", insp.target)
		end
	end

	disable(ui, "insp-preview", m.busy or insp.kind == "directory")
	disable(ui, "insp-edit", m.busy or insp.kind ~= "file")
	disable(ui, "insp-download", m.busy or insp.kind == "link")
	disable(ui, "insp-rename", m.busy)

	local showPerms = insp.kind ~= "link"
	show(ui, "insp-perm-div", "insp-divider", showPerms)
	show(ui, "insp-perm-sec", "insp-section", showPerms)
	if showPerms then
		if chmodState.rowId ~= insp.id or chmodState.revision ~= m.revision or chmodState.baseOctal ~= insp.fullOctal then
			local mode = tonumber(insp.modeNum) or 0
			chmodState.rowId = insp.id
			chmodState.revision = m.revision
			chmodState.baseOctal = insp.fullOctal
			chmodState.special = math.floor(mode / 512) % 8
			chmodState.bits = mode % 512
			chmodState.input = insp.fullOctal
			chmodState.invalid = false
			ui.field("insp-chmod-input", chmodState.input)
		end
		syncChmodUI(ui, m.busy)
	end
end

local function openToolbarMenu(ui, ev)
	local choices = {}
	local function add(id, label, keys)
		table.insert(choices, { id = id, label = label, keys = keys })
	end
	local m = model
	add("toggle-hidden", if m.hidden then T("ui.files.hideHidden") else T("ui.files.showHidden"), ".")
	add("set-sort=name", (if m.sort == "name" then "✓ " else "   ") .. T("ui.files.sortByName"))
	add("set-sort=modified", (if m.sort == "modified" then "✓ " else "   ") .. T("ui.files.sortByModified"))
	add("set-sort=size", (if m.sort == "size" then "✓ " else "   ") .. T("ui.files.sortBySize"))
	add("toggle-bookmark", if m.bookmarked then T("ui.files.unbookmark") else T("ui.files.bookmark"), "B")
	if m.loaded then
		add("upload-folder", T("ui.files.uploadFolder"))
		add("cd-terminal", T("ui.files.cdTerminal"))
		add("copy-path", T("ui.files.copyCurrent"))
	end
	add("goto", T("ui.files.goto"), "G")
	if m.loaded and #m.rows > 0 then
		add("select-all", if m.allMarked then m.labels.clearSelection else m.labels.selectAll, "Ctrl/Cmd+A")
	end
	add("toggle-inspector", T("ui.files.inspector"), "I")
	menu = { kind = "toolbar" }
	ui.menu(ev.key, choices, { x = ev.clientX, y = ev.clientY })
end

local function contextMenu(ui, ev, item)
	local choices = {}
	local function add(id, label, keys, destructive)
		table.insert(choices, { id = id, label = label, keys = keys, destructive = destructive })
	end
	add(if item.marked then "Deselect" else "Select", if item.marked then T("ui.files.deselect") else T("ui.files.select"), "T")
	if item.kind == "file" then
		add("Edit", T("ui.edit"), "E")
		add("Preview", T("ui.files.menuPreview"), "Space")
		if item.tail then add("Tail 256 KiB", T("ui.files.tail")) end
	else
		add("Open", T("ui.files.open"), "Enter")
	end
	if item.marked and model.canBatchDownload then add("Download selected", T("ui.files.downloadSelected"), "Ctrl/Cmd+D") end
	if item.kind ~= "link" then add("Download", T("ui.files.menuDownload")) end
	add("Rename…", T("ui.files.rename"), "F2")
	if item.kind ~= "link" then add("Permissions…", T("ui.files.permissions"), "M") end
	add("Delete…", T("ui.files.delete"), "X", true)
	add("Copy path", T("ui.files.copyPath"))
	table.insert(choices, "-")
	add("close-pane", T("ui.closePane"))
	menu = { kind = "row", revision = model.revision, id = item.id }
	ui.menu(ev.key, choices, { x = ev.clientX, y = ev.clientY })
end

local function paneContextMenu(ui, ev)
	local m = model
	if not m then return end
	local blocked = m.busy or not m.loaded
	local choices = {
		{ id = "refresh", label = T("ui.refresh"), keys = "F5", disabled = m.busy or not m.ready },
		{ id = "mkdir", label = m.labels.mkdir, keys = "N", disabled = blocked },
		{ id = "upload", label = T("ui.files.uploadFiles"), keys = "Ctrl/Cmd+U", disabled = blocked },
		{ id = "toggle-hidden", label = if m.hidden then T("ui.files.hideHidden") else T("ui.files.showHidden"), keys = ".", disabled = blocked },
		"-",
		{ id = "close-pane", label = T("ui.closePane") },
	}
	menu = { kind = "pane" }
	ui.menu("files", choices, { x = ev.clientX, y = ev.clientY })
end

local function quickBtn(ui, parent, key, icon, title)
	node(ui, key, parent, "button", "row-qbtn")
	ui.attr(key, "type", "button")
	tooltip(ui, key, title)
	node(ui, key .. ":icon", key, "span", "icon")
	ui.icon(key .. ":icon", icon)
	ui.bind(key, "click")
end

local function updateRows(ui, m, prev)
	local selectionTip
	local reveal = not prev or m.selected ~= prev.selected or m.revision ~= prev.revision or m.sort ~= prev.sort or m.filter ~= prev.filter
	local nextRows = {}
	for _, item in m.rows do nextRows[item.id] = item end
	for id in rows do
		if not nextRows[id] then ui.remove("row:" .. id) end
	end
	local before = nil
	for i = #m.rows, 1, -1 do
		local item = m.rows[i]
		local key = "row:" .. item.id
		local old = rows[item.id]
		if not old then
			node(ui, key, "entries", "div", "row")
			ui.attr(key, "role", "option")
			ui.bind(key, "click")
			ui.bind(key, "dblclick")
			ui.bind(key, "contextmenu")
			node(ui, key .. ":mark", key, "span", "mark")
			ui.attr(key .. ":mark", "role", "checkbox")
			node(ui, key .. ":icon", key, "span", "icon row-icon")
			node(ui, key .. ":title", key, "div", "row-title")
			node(ui, key .. ":name", key .. ":title", "span", "name")
			node(ui, key .. ":target", key .. ":title", "span", "hidden")
			node(ui, key .. ":modified", key, "span", "col-modified")
			node(ui, key .. ":perm", key, "span", "col-perm")
			node(ui, key .. ":perm-pill", key .. ":perm", "span", "perm-pill")
			node(ui, key .. ":size", key, "span", "col-size")
			node(ui, key .. ":size-num", key .. ":size", "span", "size-num")
			node(ui, key .. ":size-unit", key .. ":size", "span", "size-unit")
			node(ui, key .. ":quick", key, "div", "row-quick")
			quickBtn(ui, key .. ":quick", "rq-preview:" .. item.id, "eye", T("ui.files.menuPreview"))
			quickBtn(ui, key .. ":quick", "rq-edit:" .. item.id, "pen", T("ui.edit"))
			quickBtn(ui, key .. ":quick", "rq-download:" .. item.id, "download", T("ui.files.menuDownload"))
			quickBtn(ui, key .. ":quick", "rq-more:" .. item.id, "more", T("ui.files.moreActions"))
		end
		if not old or not prev.rows[i] or prev.rows[i].id ~= item.id then ui.insert(key, "entries", before) end
		before = key
		local active = m.selected == item.id
		if not old or (prev.selected == item.id) ~= active or old.marked ~= item.marked
			or old.hidden ~= item.hidden or old.kind ~= item.kind or (active and prev.batch ~= m.batch) then
			ui.classes(key, "row"
				.. (if active then " selected" else "")
				.. (if item.marked then " marked" else "")
				.. (if item.hidden then " is-hidden-file" else "")
				.. (if item.kind == "directory" then " is-dir" else "")
				.. (if item.link then " is-link" else ""))
			ui.attr(key, "aria-selected", if item.marked or (active and not m.batch) then "true" else "false")
		end
		if not old or old.marked ~= item.marked then
			ui.text(key .. ":mark", if item.marked then "✓" else "")
			ui.attr(key .. ":mark", "aria-checked", if item.marked then "true" else "false")
		end
		if not old or old.icon ~= item.icon then ui.icon(key .. ":icon", item.icon) end
		if not old or old.tone ~= item.tone then ui.classes(key .. ":icon", "icon row-icon " .. toneClass(item.tone)) end
		if not old or old.kind ~= item.kind then
			ui.classes(key .. ":name", "name " .. item.kind)
			show(ui, "rq-preview:" .. item.id, "row-qbtn", item.kind ~= "directory")
			show(ui, "rq-edit:" .. item.id, "row-qbtn", item.kind == "file")
			show(ui, "rq-download:" .. item.id, "row-qbtn", item.kind ~= "link")
		end
		if not old or prev.locale ~= m.locale then
			selectionTip = selectionTip or T("ui.files.toggleSelection")
			ui.attr(key .. ":mark", "title", selectionTip)
		end
		if not old or prev.locale ~= m.locale or item.name ~= old.name or item.link ~= old.link or item.target ~= old.target then
			ui.text(key .. ":name", item.name)
			local hasTarget = item.target ~= nil and item.target ~= ""
			show(ui, key .. ":target", "link-target", hasTarget or item.link)
			if hasTarget then
				ui.text(key .. ":target", "→ " .. item.target)
			elseif item.link then
				ui.text(key .. ":target", "↗")
			end
			ui.attr(key .. ":mark", "aria-label", T("ui.files.selectItem", { name = item.name }))
		end
		if not old or item.name ~= old.name or item.mode ~= old.mode or item.target ~= old.target then
			ui.attr(key, "title", item.name .. " (" .. item.mode .. ")" .. (if item.target then " → " .. item.target else ""))
		end
		if not old or old.modified ~= item.modified then ui.text(key .. ":modified", item.modified) end
		if not old or old.octal ~= item.octal then ui.text(key .. ":perm-pill", item.octal or "—") end
		if not old or old.sizeNum ~= item.sizeNum or old.sizeUnit ~= item.sizeUnit then
			ui.text(key .. ":size-num", item.sizeNum or item.size or "—")
			local hasUnit = item.sizeUnit ~= nil and item.sizeUnit ~= ""
			show(ui, key .. ":size-unit", "size-unit", hasUnit)
			if hasUnit then ui.text(key .. ":size-unit", " " .. item.sizeUnit) end
		end
	end
	rows = nextRows
	show(ui, "empty", "empty", #m.rows == 0)
	if #m.rows == 0 then
		ui.text("empty-msg", m.empty)
		show(ui, "empty-show-hidden", "btn subtle-btn empty-action", m.emptyHiddenOnly == true)
		disable(ui, "empty-show-hidden", m.busy)
	end
	if reveal and rows[m.selected] then ui.scroll_into_view("row:" .. m.selected, "nearest") end
	show(ui, "pages", "pages", m.pages > 1)
	if m.pages > 1 then
		ui.text("page-index", m.page .. " / " .. m.pages)
		disable(ui, "page=-1", m.busy or m.page == 1)
		disable(ui, "page=1", m.busy or m.page == m.pages)
	end
end

local function dialog(ui, m, prev)
	local d = m.dialog
	local fresh = not prev or prev.dialogRevision ~= m.dialogRevision
	if prev and prev.dialog and (fresh or not d) then
		ui.remove("overlay")
		draft = nil
	end
	if not d then return end
	if fresh then
		draft = d.draft
		node(ui, "overlay", "", "div", "overlay")
		ui.bind("overlay", "dismiss")
		ui.shortcut("overlay", "escape", "cancel")
		node(ui, "dialog", "overlay", "div", "dialog")
		ui.attr("dialog", "role", if d.destructive then "alertdialog" else "dialog")
		ui.attr("dialog", "aria-modal", "true")
		ui.attr("dialog", "aria-label", d.title)
		node(ui, "title", "dialog", "div", "title", d.title)
		if d.target then node(ui, "target", "dialog", "div", "target", d.target) end
		node(ui, "hint", "dialog", "div", "hint", d.hint)
		if draft then field(ui, "draft", "dialog", d.title, d.placeholder, draft) end
		node(ui, "validation", "dialog", "div", "error")
		ui.attr("validation", "role", "alert")
		node(ui, "actions", "dialog", "div", "actions")
		if d.batch then button(ui, "actions", "cancel-batch", nil, T("ui.files.cancelBatch")) end
		button(ui, "actions", "modal-cancel", nil, if d.batch then T("ui.files.skip") else m.labels.cancel)
		button(ui, "actions", "modal-submit", nil, d.submit, nil, if d.destructive then "danger" else "primary")
		ui.layer("overlay", "modal", { trap = "modal", focus = if draft then "draft" elseif d.batch then "modal-cancel" else "modal-submit" })
	elseif d.draft and prev.dialog.draft ~= d.draft and draft == prev.dialog.draft then
		draft = d.draft
		ui.field("draft", draft)
	end
	if not fresh and prev.locale ~= m.locale then
		ui.attr("dialog", "aria-label", d.title)
		ui.text("title", d.title)
		ui.text("hint", d.hint)
		if d.target then ui.text("target", d.target) end
		if draft then
			ui.attr("draft", "aria-label", d.title)
			ui.attr("draft", "placeholder", d.placeholder)
		end
		if d.batch then ui.text("cancel-batch:label", T("ui.files.cancelBatch")) end
		ui.text("modal-cancel:label", if d.batch then T("ui.files.skip") else m.labels.cancel)
		ui.text("modal-submit:label", d.submit)
	end
	show(ui, "validation", "error", m.error ~= "")
	if m.error ~= "" then ui.text("validation", m.error) end
end

local function update(ui, m)
	local prev = model
	model = m
	local cls = "files"
		.. " places-" .. (m.placesState or "auto")
		.. " insp-" .. (m.inspectorState or "auto")
		.. (if m.batch then " has-marks" else "")
		.. (if m.progress then " has-transfer" else "")
	ui.classes("files", cls)
	if not prev or prev.locale ~= m.locale then localize(ui, m.labels) end
	updateChrome(ui, m, prev)
	updatePlaces(ui, m, prev)
	updateInspector(ui, m, prev)

	show(ui, "transfer-pill", "floating-transfer", m.progress ~= nil)
	if m.progress then
		ui.text("operation", m.progress.shortLabel or m.progress.label)
		ui.attr("operation", "title", m.progress.label)
		local frac = m.progress.fraction
		if frac then
			ui.canvas("meter", { { "rect", 0, 0, 100, 3, fill = "--l2" }, { "rect", 0, 0, frac * 100, 3, fill = "--accent" } })
		end
		show(ui, "meter", "meter", frac ~= nil)
	end

	show(ui, "batch-pill", "floating-batch", m.batch ~= nil)
	if m.batch then
		ui.text("batch-count", m.batch)
		disable(ui, "batch-download", m.busy or not m.canBatchDownload)
		disable(ui, "batch-delete", m.busy)
		disable(ui, "clear-marks", m.busy)
	end

	show(ui, "error", "banner-error", m.error ~= "" and not m.dialog)
	show(ui, "notice", "banner-notice", m.notice ~= "")
	if m.error ~= "" then ui.text("error", m.error) end
	if m.notice ~= "" then ui.text("notice", m.notice) end
	show(ui, "limit", "limit", m.limit ~= nil)
	if m.limit then ui.text("limit", m.limit) end

	ui.text("selection", if m.wide and m.selectionWide then m.selectionWide else m.selection)

	updateRows(ui, m, prev)
	dialog(ui, m, prev)
	if not m.dialog and not m.filterFocused and not chmodState.focused and (not prev or prev.dialog) then
		ui.focus("entries")
	end
end

local function mount(ui, m)
	node(ui, "files", "", "div", "files")
	ui.bind("files", "contextmenu")
	buildChrome(ui)

	node(ui, "workspace", "files", "div", "workspace")
	node(ui, "drawer-backdrop", "workspace", "div", "drawer-backdrop")
	ui.bind("drawer-backdrop", "click")

	buildPlaces(ui)

	node(ui, "main-pane", "workspace", "div", "main-pane")
	node(ui, "error", "main-pane", "div", "hidden")
	ui.attr("error", "role", "alert")
	node(ui, "notice", "main-pane", "div", "hidden")
	ui.attr("notice", "role", "status")

	node(ui, "header", "main-pane", "div", "list-header")
	button(ui, "header", "select-all", nil, "", nil, "mark hdr-mark")
	button(ui, "header", "col-name-hdr", nil, "", nil, "col-hdr col-hdr-name")
	button(ui, "header", "col-mod-hdr", nil, "", nil, "col-hdr col-hdr-mod")
	node(ui, "col-perm-hdr", "header", "span", "col-hdr-static col-perm")
	button(ui, "header", "col-size-hdr", nil, "", nil, "col-hdr col-hdr-size")
	node(ui, "col-actions-hdr", "header", "span", "col-actions-hdr")

	node(ui, "empty", "main-pane", "div", "hidden")
	node(ui, "empty-msg", "empty", "div", "empty-msg")
	button(ui, "empty", "empty-show-hidden", nil, "", nil, "subtle-btn empty-action")
	node(ui, "entries", "main-pane", "div", "entries")
	ui.attr("entries", "tabindex", "0")
	ui.attr("entries", "role", "listbox")
	ui.attr("entries", "aria-multiselectable", "true")
	node(ui, "limit", "main-pane", "div", "hidden")

	-- Floating batch action pill
	node(ui, "batch-pill", "main-pane", "div", "hidden")
	node(ui, "batch-count", "batch-pill", "span", "batch-count")
	button(ui, "batch-pill", "batch-download", "download", "", nil, "primary compact-btn")
	button(ui, "batch-pill", "batch-delete", "trash", "", nil, "danger compact-btn")
	button(ui, "batch-pill", "clear-marks", "x", "", nil, "ghost compact-btn")

	-- Floating non-blocking transfer capsule
	node(ui, "transfer-pill", "main-pane", "div", "hidden")
	node(ui, "transfer-top", "transfer-pill", "div", "transfer-top")
	node(ui, "operation", "transfer-top", "span", "operation")
	ui.attr("operation", "role", "status")
	button(ui, "transfer-top", "cancel-op", "x", nil, nil, "ghost mini-icon-btn")
	node(ui, "meter", "transfer-pill", "div", "meter")

	buildInspector(ui)

	-- Bottom status dock
	node(ui, "dock", "files", "div", "dock")
	node(ui, "dock-left", "dock", "div", "dock-left")
	node(ui, "selection", "dock-left", "span", "selection")
	node(ui, "pages", "dock-left", "div", "pages")
	button(ui, "pages", "page=-1", "arrow-left", nil, nil, "ghost mini-icon-btn")
	node(ui, "page-index", "pages", "span", "page-index")
	button(ui, "pages", "page=1", "arrow-right", nil, nil, "ghost mini-icon-btn")

	node(ui, "dock-right", "dock", "div", "dock-right")
	node(ui, "shortcuts", "dock-right", "div", "shortcuts")
	for i, key in shortcuts do
		node(ui, "key:" .. i, "shortcuts", "span", "key", key)
		node(ui, "hint:" .. i, "shortcuts", "span", "hint")
	end
	button(ui, "dock-right", "info-dock", "info", "", nil, "subtle-btn info-dock-btn")

	for _, chord in { "escape", "up", "down", "shift+up", "shift+down", "home", "end", "backspace", "alt+up",
		"delete", "f2", "f5", "e", "v", "t", "r", "m", "b", "f", "shift+f", "n", "g", "/", "x", ".", "i" } do
		ui.shortcut("files", chord, chord)
	end
	for _, chord in { "enter", "space", "cmd+a", "ctrl+a", "cmd+space", "ctrl+space", "cmd+r", "ctrl+r",
		"cmd+l", "ctrl+l", "cmd+u", "ctrl+u", "cmd+d", "ctrl+d" } do
		ui.shortcut("entries", chord, chord)
	end
	update(ui, m)
end

local function event(ui, ev)
	local key = ev.key
	if ev.ev == "menu" then
		local target = menu
		menu = nil
		if not target or ev.value == "" then return end
		if ev.value == "close-pane" then
			ui.send("close-pane", "action", "")
		elseif target.kind == "toolbar" or target.kind == "pane" then
			local action, arg = ev.value:match("^([^=]+)=(.*)$")
			ui.send(action or ev.value, "action", arg or "")
		elseif target.kind == "row" and target.revision == model.revision and rows[target.id] then
			ui.send(if ev.value == "Download selected" then "batch-download" else ev.value, "action", tostring(target.id))
		end
	elseif key == "overlay" and (ev.ev == "dismiss" or ev.ev == "shortcut") then
		ui.send("modal-cancel", "action", "")
	elseif (key == "draft" and ev.ev == "shortcut") or (key == "modal-submit" and ev.ev == "click") then
		if draft then ui.send("draft", "submit", draft) else ui.send("modal-submit", "action", "") end
	elseif key == "draft" and ev.ev == "input" then
		draft = ev.value
		show(ui, "validation", "error", false)
	elseif key == "query" then
		if ev.ev == "shortcut" then
			if ev.value == "clear-filter" then
				ui.field("query", "")
				ui.focus("entries")
				ui.send("clear-filter", "action", "")
			else
				ui.focus("entries")
				ui.send("query", "submit", "")
			end
		elseif ev.ev == "input" and (#ev.value > 255 or ev.value:find("[\r\n]")) then
			ui.field("query", model.filter or "")
		else
			ui.send("query", ev.ev, ev.value or "")
		end
	elseif key == "insp-chmod-input" then
		if ev.ev == "focus" then
			chmodState.focused = true
		elseif ev.ev == "blur" then
			chmodState.focused = false
		elseif ev.ev == "shortcut" then
			if ev.value == "cancel" then
				chmodState.focused = false
				ui.focus("entries")
			elseif ev.value == "submit" and not chmodState.invalid and not model.busy then
				local trimmed = chmodState.input:gsub("^%s+", ""):gsub("%s+$", "")
				if trimmed:match("^[0-7][0-7][0-7][0-7]?$") then
					chmodState.focused = false
					ui.focus("entries")
					ui.send("chmod-apply", "action", trimmed)
				end
			end
		elseif ev.ev == "input" then
			chmodState.input = ev.value or ""
			local trimmed = chmodState.input:gsub("^%s+", ""):gsub("%s+$", "")
			if trimmed:match("^[0-7][0-7][0-7][0-7]?$") then
				local val = tonumber(trimmed, 8) or 0
				chmodState.special = math.floor(val / 512) % 8
				chmodState.bits = val % 512
				chmodState.invalid = false
			else
				chmodState.invalid = true
			end
			syncChmodUI(ui, model.busy)
		end
	elseif ev.ev == "shortcut" then
		if chmodState.focused then return end
		ui.send(key, "shortcut", ev.value)
	elseif key:sub(1, 3) == "rq-" and ev.ev == "click" then
		if model.busy then return end
		local kind, idStr = key:match("^rq%-([^:]+):(%d+)$")
		local id = tonumber(idStr)
		local item = id and rows[id]
		if not item then return end
		if kind == "preview" then
			ui.send("preview", "action", idStr)
		elseif kind == "edit" then
			ui.send("edit", "action", idStr)
		elseif kind == "download" then
			ui.send("Download", "action", idStr)
		elseif kind == "more" then
			contextMenu(ui, ev, item)
		end
	elseif key == "files" and ev.ev == "contextmenu" then
		if model and model.dialog then return end
		if type(ev.target) == "string" then
			if ev.target:sub(1, 4) == "row:" or ev.target:sub(1, 3) == "rq-" then return end
			if ev.target == "query" or ev.target == "insp-chmod-input" then return end
		end
		paneContextMenu(ui, ev)
	elseif key:sub(1, 4) == "row:" then
		if type(ev.target) == "string" and ev.target:sub(1, 3) == "rq-" then return end
		local id = key:sub(5)
		local item = rows[tonumber(id)]
		if ev.ev == "contextmenu" then
			if model.busy or not item then
				paneContextMenu(ui, ev)
			else
				contextMenu(ui, ev, item)
			end
			return
		end
		if model.busy or not item then return end
		local toggle = ev.target == key .. ":mark" or ev.primary or ev.secondary
		if ev.ev == "dblclick" and not toggle and not ev.shift then
			ui.send("open-row", "action", id)
		elseif ev.ev == "click" then
			ui.focus("entries")
			local action = if ev.shift then "range" elseif toggle then "toggle-mark" else "pick"
			ui.send(action, "action", id)
		end
	elseif ev.ev == "click" then
		if key == "more-actions" then
			openToolbarMenu(ui, ev)
			return
		elseif key == "drawer-backdrop" then
			ui.send("close-drawer", "action", "")
			return
		elseif key == "places-narrow" then
			ui.send("toggle-places-narrow", "action", "")
			return
		elseif key == "info-dock" then
			ui.send("toggle-inspector-dock", "action", "")
			return
		elseif key == "empty-show-hidden" then
			ui.send("toggle-hidden", "action", "")
			return
		elseif key == "close-inspector-empty" then
			ui.send("close-inspector", "action", "")
			return
		elseif key == "root-slash" then
			ui.send("root", "action", "")
			return
		elseif key == "place-home" then
			ui.send("home", "action", "")
			return
		elseif key == "place-root" then
			ui.send("root", "action", "")
			return
		elseif key == "col-name-hdr" then
			ui.send("set-sort", "action", "name")
			return
		elseif key == "col-mod-hdr" then
			ui.send("set-sort", "action", "modified")
			return
		elseif key == "col-size-hdr" then
			ui.send("set-sort", "action", "size")
			return
		elseif key == "insp-preview" then
			ui.send("preview", "action", "")
			return
		elseif key == "insp-edit" then
			ui.send("edit", "action", "")
			return
		elseif key == "insp-download" then
			ui.send("Download", "action", "")
			return
		elseif key == "insp-rename" then
			ui.send("rename", "action", "")
			return
		elseif key == "insp-copy-path" then
			ui.send("copy-selected-path", "action", "")
			return
		elseif key == "insp-chmod-apply" then
			if not chmodState.invalid and not model.busy then
				local trimmed = chmodState.input:gsub("^%s+", ""):gsub("%s+$", "")
				if trimmed:match("^[0-7][0-7][0-7][0-7]?$") then
					ui.send("chmod-apply", "action", trimmed)
				end
			end
			return
		end
		local maskStr = key:match("^perm%-bit:(%d+)$")
		if maskStr then
			if model.busy then return end
			local mask = tonumber(maskStr)
			if mask then
				chmodState.bits = bit32.bxor(chmodState.bits, mask)
				chmodState.input = string.format("%04o", chmodState.special * 512 + chmodState.bits)
				chmodState.invalid = false
				ui.field("insp-chmod-input", chmodState.input)
				syncChmodUI(ui, model.busy)
			end
			return
		end
		local recSlot = key:match("^recent%-slot:(%d+)$")
		if recSlot then
			local rec = model.recent and model.recent[tonumber(recSlot)]
			if rec and rec.index then
				ui.send("recent", "action", tostring(rec.index))
			end
			return
		end
		local action, arg = key:match("^([^=]+)=(.*)$")
		if key ~= "modal-cancel" and key ~= "clear-filter" then ui.focus("entries") end
		if key == "clear-filter" then ui.field("query", "") end
		ui.send(action or key, "action", arg or (if ev.shift then "shift" else ""))
	end
end

return { mount = mount, update = update, event = event }
