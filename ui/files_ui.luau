-- Pure PaneUI: the service owns directory order and remote paths. A row's
-- numeric id is meaningful only within the listing that produced it.
local T = tern.i18n.t
local model, menu, draft
local rows = {}
local columns = { "modified", "mode", "size" }
local shortcuts = { "↵", "E", "␣", "T", "/", "M", "B", "F" }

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
	if label then node(ui, key .. ":label", key, "span", "label", label) end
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

local function localize(ui, labels)
	tooltip(ui, "parent", T("ui.files.parent"))
	tooltip(ui, "home", T("ui.files.home"))
	tooltip(ui, "refresh", T("ui.files.refresh"))
	tooltip(ui, "root", T("ui.files.root"))
	tooltip(ui, "cd-terminal", T("ui.files.cdTerminal"))
	tooltip(ui, "goto", T("ui.files.goto"))
	tooltip(ui, "copy-path", T("ui.files.copyCurrent"))
	tooltip(ui, "toggle-filter", T("ui.files.filter"))
	tooltip(ui, "toggle-hidden", T("ui.files.toggleHidden"))
	tooltip(ui, "cycle-sort", T("ui.files.sort"))
	tooltip(ui, "mkdir", T("ui.files.mkdir"))
	tooltip(ui, "edit", T("ui.files.edit"))
	tooltip(ui, "preview", T("ui.files.preview"))
	tooltip(ui, "download", T("ui.files.download"))
	tooltip(ui, "upload", T("ui.files.uploadTip"))
	tooltip(ui, "upload-folder", T("ui.files.uploadFolderTip"))
	tooltip(ui, "clear-filter", T("ui.files.clearFilter"))
	tooltip(ui, "cancel-op", T("ui.files.cancelOperation"))
	tooltip(ui, "page=-1", T("ui.files.previousPage"))
	tooltip(ui, "page=1", T("ui.files.nextPage"))
	ui.text("upload:label", T("ui.files.uploadFiles"))
	ui.text("upload-folder:label", T("ui.files.uploadFolder"))
	ui.text("clear-filter:label", labels.clear)
	ui.text("batch-download:label", labels.download)
	ui.text("batch-delete:label", labels.delete)
	ui.text("clear-marks:label", labels.clearSelection)
	ui.text("cancel-op:label", labels.cancel)
	ui.text("name", T("ui.files.name"))
	ui.text("modified", T("ui.files.modified"))
	ui.text("mode", T("ui.files.mode"))
	ui.text("size", T("ui.files.size"))
	ui.attr("entries", "aria-label", T("ui.files.remoteFiles"))
	for i, label in labels.shortcuts do ui.text("hint:" .. i, label) end
end

local function toolbar(ui)
	node(ui, "bar", "files", "div", "bar")
	node(ui, "nav", "bar", "div", "group")
	button(ui, "nav", "parent", "arrow-up", nil)
	button(ui, "nav", "home", "folder-open", nil)
	button(ui, "nav", "refresh", "revert", nil)
	node(ui, "address", "bar", "div", "group address")
	node(ui, "path", "address", "div", "path")
	button(ui, "path", "root", "server", "/")
	button(ui, "address", "toggle-bookmark", "pin", nil)
	button(ui, "address", "follow-terminal", "link", "")
	button(ui, "address", "cd-terminal", "terminal", nil)
	button(ui, "address", "goto", "folder-go", nil)
	button(ui, "address", "copy-path", "copy", nil)
	node(ui, "tools", "bar", "div", "tools")
	node(ui, "toggles", "tools", "div", "group")
	button(ui, "toggles", "toggle-filter", "search", nil)
	button(ui, "toggles", "toggle-hidden", nil, ".*")
	button(ui, "toggles", "cycle-sort", "sort-x", "")
	button(ui, "tools", "mkdir", "folder-plus", nil)
	button(ui, "tools", "edit", "pen", nil)
	button(ui, "tools", "preview", "eye", nil)
	button(ui, "tools", "download", "download", nil)
	button(ui, "tools", "upload", "push", "", nil, "primary")
	button(ui, "tools", "upload-folder", "folder", "")
	node(ui, "bookmarks", "files", "div", "bookmarks")
	node(ui, "filter", "files", "div", "filter")
	button(ui, "filter", "clear-filter", nil, "")
	node(ui, "batch", "files", "div", "batch")
	node(ui, "count", "batch", "span", "count")
	button(ui, "batch", "batch-download", "download", "", nil, "primary")
	button(ui, "batch", "batch-delete", "trash", "", nil, "danger")
	button(ui, "batch", "clear-marks", nil, "")
end

local function updateToolbar(ui, m, prev)
	local blocked = m.busy or not m.loaded
	disable(ui, "parent", blocked or m.atRoot)
	disable(ui, "home", m.busy)
	disable(ui, "refresh", m.busy or not m.ready)
	disable(ui, "root", m.busy)
	pressed(ui, "root", m.loaded and m.atRoot)
	if not prev or prev.revision ~= m.revision then
		if prev then
			for i in prev.crumbs do ui.remove("part:" .. i) end
		end
		for i, part in m.crumbs do
			local key = "part:" .. i
			node(ui, key, "path", "div", "part")
			node(ui, "sep:" .. i, key, "span", "sep", "›")
			if part.current then
				node(ui, "current", key, "span", "current", part.label)
			else
				button(ui, key, "crumb=" .. (2 * i), nil, part.label)
			end
		end
		if #m.crumbs > 0 then ui.scroll_into_view("current", "nearest") end
	end
	for i, part in m.crumbs do
		if not part.current then disable(ui, "crumb=" .. (2 * i), m.busy or part.disabled) end
	end
	for _, key in { "toggle-bookmark", "cd-terminal", "mkdir", "upload", "upload-folder" } do disable(ui, key, blocked) end
	for _, key in { "goto", "toggle-hidden", "toggle-filter", "cycle-sort", "batch-delete", "clear-marks" } do
		disable(ui, key, m.busy)
	end
	disable(ui, "copy-path", not m.loaded)
	disable(ui, "follow-terminal", not m.ready)
	disable(ui, "edit", m.busy or m.kind ~= "file")
	disable(ui, "preview", m.busy or not m.kind or m.kind == "directory")
	disable(ui, "download", m.busy or (if m.batch then not m.canBatchDownload else not m.kind or m.kind == "link"))
	disable(ui, "select-all", blocked or #m.rows == 0)
	pressed(ui, "select-all", m.allMarked)
	ui.text("select-all:label", if m.allMarked then "✓" elseif m.batch then "−" else "")
	local title = (if m.allMarked then m.labels.clearSelection else m.labels.selectAll) .. " (Ctrl/Cmd+A)"
	tooltip(ui, "select-all", title)
	pressed(ui, "toggle-bookmark", m.bookmarked)
	tooltip(ui, "toggle-bookmark", if m.bookmarked then T("ui.files.unbookmark") else T("ui.files.bookmark"))
	pressed(ui, "follow-terminal", m.follow ~= "off")
	local pin = if m.follow == "pin" and m.pinned then "#" .. m.pinned else ""
	ui.text("follow-terminal:label", pin)
	tooltip(ui, "follow-terminal", if pin ~= "" then T("ui.files.followPin", { pin = pin })
		elseif m.follow == "auto" then T("ui.files.followAuto")
		else T("ui.files.followOff"))
	pressed(ui, "toggle-filter", m.filter ~= nil)
	pressed(ui, "toggle-hidden", m.hidden)
	pressed(ui, "cycle-sort", m.sort ~= "name")
	ui.text("cycle-sort:label", if m.sort == "modified" then T("ui.files.modified") elseif m.sort == "size" then T("ui.files.size") else T("ui.files.name"))
	show(ui, "bookmarks", "bookmarks", #m.bookmarks > 0)
	local old = if prev then #prev.bookmarks else 0
	for i = #m.bookmarks + 1, old do ui.remove("bookmark=" .. i) end
	for i, item in m.bookmarks do
		local key = "bookmark=" .. i
		if i > old then button(ui, "bookmarks", key, "pin", item.label, item.title)
		elseif item.title ~= prev.bookmarks[i].title then
			ui.text(key .. ":label", item.label)
			ui.attr(key, "title", item.title)
			ui.attr(key, "aria-label", item.title)
		end
		pressed(ui, key, item.active)
		disable(ui, key, m.busy)
	end
	show(ui, "filter", "filter", m.filter ~= nil)
	if m.filter ~= nil then
		if not prev or prev.filter == nil then
			field(ui, "query", "filter", T("ui.files.filterEntries"), m.labels.filter, m.filter)
			ui.insert("query", "filter", "clear-filter")
			ui.bind("query", "focus")
			ui.bind("query", "blur")
			ui.shortcut("query", "down", "submit")
			ui.shortcut("query", "up", "submit")
		else
			if prev.locale ~= m.locale then
				ui.attr("query", "aria-label", T("ui.files.filterEntries"))
				ui.attr("query", "placeholder", m.labels.filter)
			end
			if not m.filterFocused and m.filter ~= prev.filter then ui.field("query", m.filter) end
		end
		if m.filterFocused and (not prev or not prev.filterFocused) then ui.focus("query") end
	elseif prev and prev.filter ~= nil then ui.remove("query") end
	show(ui, "batch", "batch", m.batch ~= nil)
	if m.batch then
		ui.text("count", m.batch)
		disable(ui, "batch-download", m.busy or not m.canBatchDownload)
	end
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
	else add("Open", T("ui.files.open"), "Enter") end
	if item.marked and model.canBatchDownload then add("Download selected", T("ui.files.downloadSelected"), "Ctrl/Cmd+D") end
	if item.kind ~= "link" then add("Download", T("ui.files.menuDownload")) end
	add("Rename…", T("ui.files.rename"), "F2")
	if item.kind ~= "link" then add("Permissions…", T("ui.files.permissions"), "M") end
	add("Delete…", T("ui.files.delete"), "X", true)
	add("Copy path", T("ui.files.copyPath"))
	menu = { revision = model.revision, id = item.id }
	ui.menu(ev.key, choices, { x = ev.clientX, y = ev.clientY })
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
			node(ui, key .. ":icon", key, "span", "icon")
			node(ui, key .. ":name", key, "span", "name")
			for _, col in columns do node(ui, key .. ":" .. col, key, "span", col) end
		end
		if not old or not prev.rows[i] or prev.rows[i].id ~= item.id then ui.insert(key, "entries", before) end
		before = key
		local active = m.selected == item.id
		if not old or (prev.selected == item.id) ~= active or old.marked ~= item.marked or (active and prev.batch ~= m.batch) then
			ui.classes(key, "row" .. (if active then " selected" else "") .. (if item.marked then " marked" else ""))
			ui.attr(key, "aria-selected", if item.marked or (active and not m.batch) then "true" else "false")
		end
		if not old or old.marked ~= item.marked then
			ui.text(key .. ":mark", if item.marked then "✓" else "")
			ui.attr(key .. ":mark", "aria-checked", if item.marked then "true" else "false")
		end
		if not old or old.icon ~= item.icon then ui.icon(key .. ":icon", item.icon) end
		if not old or old.tone ~= item.tone then ui.classes(key .. ":icon", "icon " .. (item.tone or "")) end
		if not old or old.kind ~= item.kind then ui.classes(key .. ":name", "name " .. item.kind) end
		if not old or prev.locale ~= m.locale then
			selectionTip = selectionTip or T("ui.files.toggleSelection")
			ui.attr(key .. ":mark", "title", selectionTip)
		end
		if not old or prev.locale ~= m.locale or item.name ~= old.name or item.link ~= old.link then
			ui.text(key .. ":name", item.name .. (if item.link then " ↗" else ""))
			ui.attr(key .. ":mark", "aria-label", T("ui.files.selectItem", { name = item.name }))
		end
		if not old or item.name ~= old.name or item.mode ~= old.mode or item.target ~= old.target then
			ui.attr(key, "title", item.name .. " (" .. item.mode .. ")" .. (if item.target then " → " .. item.target else ""))
		end
		for _, col in columns do
			if not old or old[col] ~= item[col] then ui.text(key .. ":" .. col, item[col]) end
		end
	end
	rows = nextRows
	show(ui, "empty", "empty", #m.rows == 0)
	if #m.rows == 0 then ui.text("empty", m.empty) end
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
		-- A host-side keyboard edit, not an echo over a local composition.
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
	ui.classes("files", if m.narrow then "files compact narrow" elseif m.compact then "files compact" else "files")
	if not prev or prev.locale ~= m.locale then localize(ui, m.labels) end
	updateToolbar(ui, m, prev)
	show(ui, "progress", "progress", m.progress ~= nil)
	if m.progress then
		ui.text("operation", m.progress.label)
		ui.attr("operation", "title", m.progress.label)
		local frac = m.progress.fraction
		if frac then
			ui.canvas("meter", { { "rect", 0, 0, 100, 4, fill = "--l2" }, { "rect", 0, 0, frac * 100, 4, fill = "--accent" } })
		end
		show(ui, "meter", "meter", frac ~= nil)
	end
	show(ui, "error", "error", m.error ~= "" and not m.dialog)
	show(ui, "notice", "notice", m.notice ~= "")
	if m.error ~= "" then ui.text("error", m.error) end
	if m.notice ~= "" then ui.text("notice", m.notice) end
	show(ui, "limit", "limit", m.limit ~= nil)
	if m.limit then ui.text("limit", m.limit) end
	ui.text("selection", m.selection)
	updateRows(ui, m, prev)
	dialog(ui, m, prev)
	if not m.dialog and not m.filterFocused and (not prev or prev.dialog or prev.filterFocused) then ui.focus("entries") end
end

local function mount(ui, m)
	node(ui, "files", "", "div", "files")
	toolbar(ui)
	node(ui, "progress", "files", "div", "progress")
	node(ui, "operation", "progress", "span", "operation")
	ui.attr("operation", "role", "status")
	node(ui, "meter", "progress", "div", "meter")
	button(ui, "progress", "cancel-op", nil, "")
	node(ui, "error", "files", "div", "error")
	ui.attr("error", "role", "alert")
	node(ui, "notice", "files", "div", "notice")
	ui.attr("notice", "role", "status")
	node(ui, "table", "files", "div", "table")
	node(ui, "header", "table", "div", "row header")
	button(ui, "header", "select-all", nil, "", nil, "mark")
	for _, col in { "name", "modified", "mode", "size" } do
		node(ui, col, "header", "span", col)
	end
	node(ui, "empty", "table", "div", "empty")
	node(ui, "entries", "table", "div", "entries")
	ui.attr("entries", "tabindex", "0")
	ui.attr("entries", "role", "listbox")
	ui.attr("entries", "aria-multiselectable", "true")
	node(ui, "limit", "files", "div", "limit")
	node(ui, "dock", "files", "div", "dock")
	node(ui, "selection", "dock", "span", "selection")
	node(ui, "pages", "dock", "div", "pages")
	button(ui, "pages", "page=-1", "arrow-left", nil)
	node(ui, "page-index", "pages", "span", "page-index")
	button(ui, "pages", "page=1", "arrow-right", nil)
	node(ui, "shortcuts", "dock", "div", "shortcuts")
	for i, key in shortcuts do
		node(ui, "key:" .. i, "shortcuts", "span", "key", key)
		node(ui, "hint:" .. i, "shortcuts", "span", "hint")
	end
	for _, chord in { "escape", "up", "down", "shift+up", "shift+down", "home", "end", "backspace", "alt+up",
		"delete", "f2", "f5", "e", "v", "t", "r", "m", "b", "f", "shift+f", "n", "g", "/", "x", "." } do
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
		if target and target.revision == model.revision and rows[target.id] and ev.value ~= "" then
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
			ui.focus("entries")
			ui.send("query", "submit", "")
		elseif ev.ev == "input" and (#ev.value > 255 or ev.value:find("[\r\n]")) then
			ui.field("query", model.filter)
		else ui.send("query", ev.ev, ev.value or "") end
	elseif ev.ev == "shortcut" then
		ui.send(key, "shortcut", ev.value)
	elseif key:sub(1, 4) == "row:" then
		local id = key:sub(5)
		local item = rows[tonumber(id)]
		if model.busy or not item then return end
		local toggle = ev.target == key .. ":mark" or ev.primary or ev.secondary
		if ev.ev == "contextmenu" then contextMenu(ui, ev, item)
		elseif ev.ev == "dblclick" and not toggle and not ev.shift then ui.send("open-row", "action", id)
		elseif ev.ev == "click" then
			ui.focus("entries")
			local action = if ev.shift then "range" elseif toggle then "toggle-mark" else "pick"
			ui.send(action, "action", id)
		end
	elseif ev.ev == "click" then
		local action, arg = key:match("^([^=]+)=(.*)$")
		if key ~= "modal-cancel" then ui.focus("entries") end
		ui.send(action or key, "action", arg or (if ev.shift then "shift" else ""))
	end
end

return { mount = mount, update = update, event = event }
