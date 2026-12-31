-- Each instance owns its keyed tree, text editing and transient credentials.
local kit = tern.kit
local view = kit.view()
local draft, lastFocus, lastMode, lastLayer, selected
local passwords = {}
local fields = {}
local fieldKeys = {}

local function send_action(ui, ev, act)
	ui.send(ev.key, if ev.shift then "shift-action" else "command", act)
end

local function input_props(item, path, props)
	local secret = item.secret
	local multiline = item.tag == "textarea"
	props.class = item.class or (if multiline then "ssh-editor" else "ssh-input")
	props["aria-label"] = item.aria
	props.placeholder = item.placeholder
	props.spellcheck = "false"
	if not multiline then props.type = if secret then "password" else "text" end
	if secret then
		props.autocomplete = "new-password"
		local localDraft = passwords[secret]
		if localDraft and localDraft.reset ~= item.reset then passwords[secret] = nil end
	else
		props.value = item.value
	end
	props.on = {
		input = function(ui, ev)
			if #ev.value > (if secret then 1024 else 8000) or (not multiline and ev.value:find("[\r\n]")) then
				-- Keep the native editor in sync with the rejected service edit.
				local previous = secret and passwords[secret]
				ui.field(ev.key, if previous then previous.text else item.value or "")
			elseif secret then
				passwords[secret] = { reset = item.reset, text = ev.value }
			end
			ui.send(path, if secret then "secret" else "input", ev.value)
		end,
		focus = function(ui) ui.send(path, "focus", "") end,
		blur = function(ui) ui.send(path, "blur", "") end,
	}
end

local function drop(ui, ev, item, path)
	local kind, moved, index = ev.value:match("^(%a+):([^\t]+)\t(%d+)\t")
	if not moved or (kind == "step") ~= (item.drop == "reorder-step") then return end
	-- Native indices refer to the insertion slot before removing the source.
	local slot = tonumber(index)
	if item.drop == "reorder-profile" and #item.children > 0 then
		-- Resolve relative to a stable profile even if a second window
		-- reorders the book while the pointer is down.
		local before = item.children[slot + 1]
		local target = before or item.children[#item.children]
		ui.send(path .. "." .. target.key, "drop-profile", moved .. (if before then "\tbefore" else "\tafter"))
		return
	elseif item.drop ~= "drop-group" then
		for i, row in item.children do
			if row.key == moved and i <= slot then slot -= 1; break end
		end
	end
	ui.send(path, item.drop, moved .. "\t" .. slot)
end

local function draw(ui, parent, item, key, path, ctx)
	local tag = item.tag
	local props = { class = item.class, text = item.text }
	if item.title then props.title = item.title end
	if item.attrs then for name, value in item.attrs do props[name] = value end end
	if item.role == "alertdialog" then
		props.role = item.role
		props["aria-label"] = item["aria-label"]
		props["aria-modal"] = "true"
	elseif item.role then props["data-role"] = item.role end
	local field = tag == "input" or tag == "textarea"
	local is_icon_node = tag == "icon"
	local icon_only_btn = false
	if is_icon_node then
		tag = "span"
		props.text = nil
		props.icon = item.icon
	elseif tag == "col" or tag == "row" then
		local base = "ssh-" .. tag .. (if path == "main" or path == "dock" or path == "layer" then " ssh-" .. path else "")
		props.class = if type(item.class) == "string" and item.class ~= "" then base .. " " .. item.class else base
		tag = "div"
	elseif tag == "button" then
		props.type = "button"
		if item.disabled then props.disabled = "disabled" end
		if item.busy then props["aria-busy"] = "true" end
		if item.pressed ~= nil then props["aria-pressed"] = tostring(item.pressed == true) end
		if item.size == "sm" then props.class = (props.class or "") .. " small" end
		if item.toggle then
			if not item.checked then passwords[item.toggle] = nil end
			props["aria-pressed"] = tostring(item.checked)
			props.on = { click = function(api) api.send(item.toggle, "toggle", if item.checked then "0" else "1") end }
		elseif item.menu then
			props.on = {
				click = function(api, ev)
					api.menu(ev.key, item.menu)
				end,
			}
		elseif item.actions then
			props.on = { click = function(api, ev) send_action(api, ev, item.actions.click) end }
			if item.actions.dblclick then
				props.on.dblclick = function(api, ev) send_action(api, ev, item.actions.dblclick) end
			end
		end
		icon_only_btn = item.icon ~= nil and (item.text == nil or item.text == "") and not item.keys and not item.busy
		if item.icon or item.keys or item.busy then props.text = nil end
	elseif field then
		input_props(item, path, props)
		-- A change of secrecy or an explicit clear creates a new undo history.
		if item.secret then key ..= ":password:" .. item.reset end
	elseif item.actions then
		props.on = { click = function(api, ev) send_action(api, ev, item.actions.click) end }
		if item.actions.dblclick then
			props.on.dblclick = function(api, ev) send_action(api, ev, item.actions.dblclick) end
		end
	end
	if item.contextMenu then
		props.on = props.on or {}
		props.on.contextmenu = function(api, ev)
			if item.contextSelect then
				api.send(ev.key, "command", item.contextSelect)
			end
			api.menu(ev.key, item.contextMenu, { x = ev.clientX, y = ev.clientY })
		end
	end
	if item.drop then
		props.on = props.on or {}
		props.on.drop = function(api, ev) drop(api, ev, item, path) end
	end
	if path == "layer" then props.tabindex = "-1" end
	local el = kit.el(parent, key, tag, props)
	if field then
		ctx.fields[path] = el.key
		ctx.fieldKeys[el.key] = true
		if item.secret and fields[path] ~= el.key and passwords[item.secret] then
			ui.field(el.key, passwords[item.secret].text)
		end
	elseif item.draggable or item.dragStep then
		local axis = if item.dragStep then "y" else (item.dragAxis or "y")
		ui.drag(el.key, if item.dragStep then "step:" .. item.dragStep else "profile:" .. key, { axis = axis })
	end
	if item.selected or item.class == "ssh-profile selected" then ctx.selected = el.key end
	if not is_icon_node then
		if item.icon then kit.el(el, "icon", "span", { class = "ssh-btn-ico", icon = item.icon }) end
		if not icon_only_btn and (item.icon or item.keys or item.busy) then
			kit.el(el, "label", "span", { text = (item.text or "") .. (if item.busy then "…" else "") })
			if item.keys then kit.el(el, "hint", "span", { class = "ssh-key", text = table.concat(item.keys, " ") }) end
		end
	end
	for i, child in item.children or {} do
		local id = child.key or tostring(i)
		draw(ui, el, child, id, path .. "." .. id, ctx)
	end
	return el.key
end

local listKeys = { "up", "down", "j", "k", "n", "q", "i", "o", "b", "w", "s", "f", "p", "t", "e", "d", "x", "delete", "y", "[", "]", "/", "enter", "shift+enter" }
local function render(ui, model)
	if draft ~= model.draft then
		draft = model.draft
		table.clear(passwords)
		table.clear(fields)
	end
	local ctx = { fields = {}, fieldKeys = {} }
	local rootKey, layerKey
	view.render(ui, "", nil, function(root)
		local book_props: { [string]: any } = {
			class = "ssh-book", tabindex = "-1",
			["data-role"] = if model.narrow then "ssh.narrow" else "ssh.main",
		}
		if type(model.paneMenu) == "table" and #model.paneMenu > 0 then
			book_props.on = {
				contextmenu = function(api, ev)
					if model.layer then return end
					if type(ev.target) == "string" and fieldKeys[ev.target] then return end
					api.menu(ev.key, model.paneMenu, { x = ev.clientX, y = ev.clientY })
				end,
			}
		end
		local book = kit.el(root, "book", "div", book_props)
		rootKey = book.key
		draw(ui, book, model.main, "main:" .. tostring(model.draft or 0), "main", ctx)
		draw(ui, book, model.dock, "dock", "dock", ctx)
		if model.layer then layerKey = draw(ui, book, model.layer, "layer", "layer", ctx) end
	end)
	fields = ctx.fields
	fieldKeys = ctx.fieldKeys
	if lastMode ~= model.mode then
		for _, chord in listKeys do
			ui.shortcut(rootKey, chord, if model.mode == "list" then chord else nil)
		end
		ui.shortcut(rootKey, "escape", "escape")
		ui.shortcut(rootKey, "cmd+enter", "cmd+enter")
		ui.shortcut(rootKey, "ctrl+enter", "ctrl+enter")
		if model.mode == "quick" then ui.shortcut(fields["main.quick.target"], "enter", "enter") end
	end
	if layerKey then
		if not lastLayer then
			ui.layer(layerKey, "modal", { trap = "modal", focus = layerKey })
			for _, chord in { "escape", "enter", "y", "n" } do ui.shortcut(layerKey, chord, chord) end
		end
	elseif model.mode == "quick" and lastMode ~= "quick" then
		ui.focus(fields["main.quick.target"])
	elseif model.focusRequest ~= lastFocus or lastMode ~= model.mode then
		local target = if model.focusRequest ~= lastFocus then fields[model.focusTarget] or rootKey else rootKey
		ui.focus(target)
		if target ~= rootKey then ui.scroll_into_view(target, "nearest") end
	end
	if ctx.selected and selected ~= ctx.selected and not layerKey then ui.scroll_into_view(ctx.selected, "nearest") end
	selected, lastMode, lastLayer, lastFocus = ctx.selected, model.mode, layerKey, model.focusRequest
end

return {
	mount = render,
	update = render,
	event = function(ui, ev)
		if ev.ev == "shortcut" then
			ui.send(ev.key, "shortcut", ev.value)
		elseif ev.ev == "menu" then
			if ev.value ~= "" then ui.send(ev.key, "command", ev.value) end
		else
			view.event(ui, ev)
		end
	end,
}
