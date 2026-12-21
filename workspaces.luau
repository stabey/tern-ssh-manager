-- Only names, layout presets and ordered saved-profile IDs belong in kv.
-- Commands, credentials and authentication tokens are rebuilt on every open.
local store = require("./store")
local auth = require("./auth")
local mux_prompt = require("./mux_prompt")
local i18n = require("./i18n")
local T = i18n.t
local layouts = {
	Columns = "ui.extra.columns",
	Rows = "ui.extra.rows",
	Grid = "ui.extra.grid",
}
local M = {}

local function key(host)
	if host.kind == "local" then return "sshWorkspaces:local" end
	if host.address and host.address ~= "" then return "sshWorkspaces:remote:" .. host.address end
	return nil
end

local function current(cx, host)
	if not cx then return false end
	local now = cx.hosts:current()
	if now and now.id == host.id and key(now) == key(host) then return true end
	cx:toast("warning", T("ui.extra.cancelled"), T("ui.extra.hostChanged"))
	return false
end

local function pick(cx, host, title, items, done)
	cx:pick({ placeholder = title, icon = "terminal", items = items }):next(function(item, _, fresh)
		if item and current(fresh, host) then done(fresh, item) end
	end)
end

local function profiles(cx, host, done)
	if host.kind == "local" then return done(cx, store.load().profiles) end
	cx.hosts:send(host.id, { rpc = "state" }, { timeout_ms = 6000 }):next(function(res, err, fresh)
		if not current(fresh, host) then return done(nil) end
		if type(res) ~= "table" or not res.ok or type(res.profiles) ~= "table" then
			fresh:toast("error", T("ui.extra.readProfiles"), err or T("ui.extra.checkRemote"))
			return done(nil)
		end
		done(fresh, res.profiles)
	end)
end

local function load(host)
	return tern.kv.get(key(host)) or {}
end

local function unchanged(saved, space)
	if not saved or saved.layout ~= space.layout or #saved.ids ~= #space.ids then return false end
	for i, id in space.ids do
		if saved.ids[i] ~= id then return false end
	end
	return true
end

local function resolve(cx, host, name, space, list, expected)
	if not unchanged(load(host)[name], space) then
		cx:toast("warning", T("ui.extra.spaceChanged"), T("ui.extra.chooseAgain"))
		return nil
	end
	local by_id = {}
	for _, p in list do by_id[p.id] = p end
	local selected = {}
	for i, id in space.ids do
		local p = by_id[id]
		if not p then
			cx:toast("error", T("ui.extra.missing", { name = name }), T("ui.extra.recreate", { id = id }))
			return nil
		end
		if expected and (store.target(p) ~= store.target(expected[i]) or p.confirmConnect ~= expected[i].confirmConnect) then
			cx:toast("warning", T("ui.extra.profileChanged"), T("ui.extra.review"))
			return nil
		end
		selected[i] = p
	end
	return selected
end

-- Balanced trees keep equal shares even for non-powers of two. Grid divides
-- height among rows, then divides each row among its actual occupants.
local function divide(nodes, dir, first, count)
	if count == 1 then return nodes[first] end
	local n = math.floor(count / 2)
	return {
		split = dir, ratio = n / count,
		divide(nodes, dir, first, n), divide(nodes, dir, first + n, count - n),
	}
end

local function tree(specs, preset)
	local leaves = {}
	for i, spec in specs do leaves[i] = { launch = spec.opts } end
	if preset ~= "Grid" then
		return divide(leaves, if preset == "Rows" then "down" else "right", 1, #leaves)
	end
	local width = math.ceil(math.sqrt(#leaves))
	local rows = {}
	for first = 1, #leaves, width do
		table.insert(rows, divide(leaves, "right", first, math.min(width, #leaves - first + 1)))
	end
	return divide(rows, "down", 1, #rows)
end

local function match_panes(wanted, actual, panes)
	if not actual then return false end
	if wanted.launch then
		if not actual.pane then return false end
		table.insert(panes, actual.pane)
		return true
	end
	return wanted.split == actual.split and match_panes(wanted[1], actual[1], panes)
		and match_panes(wanted[2], actual[2], panes)
end

local function prepare(cx, host, name, space, selected, hooks)
	local specs = {}
	local function cancel()
		for _, spec in specs do auth.cancel(spec.authentication) end
	end
	local function launch(fresh, list)
		if not fresh or not resolve(fresh, host, name, space, list, selected) then return cancel() end
		local root = tree(specs, space.layout)
		root.name = name
		local tab, err = fresh.layout:tab(root)
		local layout = tab and fresh.session:layout(tab)
		local panes = {}
		-- A failed split can omit an entire subtree. Never send login steps
		-- to a guessed pane or include the launch command in a failure toast.
		if err or not layout or not match_panes(root, layout.root, panes) then
			cancel()
			fresh:toast("error", if tab then T("ui.extra.incomplete") else T("ui.extra.openFailed"),
				if tab then T("ui.extra.checkPanes") else name)
			return
		end
		for i, spec in specs do spec.authentication.pane = panes[i] end
		tern.timer(0, function(ready)
			if not ready then return cancel() end
			for i, spec in specs do hooks.finish(ready, spec, panes[i]) end
			if host.kind ~= "local" then hooks.sync(ready, host, true) end
		end)
	end
	local function advance(fresh)
		if not current(fresh, host) then return cancel() end
		local p = selected[#specs + 1]
		if not p then return profiles(fresh, host, launch) end
		local function collect(ready, spec)
			if not spec then return cancel() end
			table.insert(specs, spec)
			if spec.ephemeral or spec.profile.id ~= p.id or store.target(spec.profile) ~= store.target(p)
				or (spec.is_local and spec.profile.confirmConnect ~= p.confirmConnect) then
				ready:toast("warning", T("ui.extra.profileChanged"), T("ui.extra.reopen"))
				return cancel()
			end
			tern.timer(0, advance)
		end
		if host.kind == "local" then return hooks.prepare_local(fresh, p.id, collect) end
		mux_prompt.remote_launch(fresh, host.id, {
			id = p.id, mode = "shell", how = "tab", window = fresh:window_key(),
		}, function(res, err, ready)
			if not current(ready, host) then return cancel() end
			if type(res) ~= "table" or not res.ok or type(res.launch) ~= "table" or res.launch.mode ~= "shell" then
				ready:toast("error", T("ui.extra.prepare", { target = store.target(p) }), (type(res) == "table" and res.error) or err)
				return cancel()
			end
			hooks.prepare_remote(ready, host, res.launch, collect)
		end)
	end
	advance(cx)
end

local function open(cx, host, name, space, hooks)
	profiles(cx, host, function(fresh, list)
		if not fresh then return end
		local selected = resolve(fresh, host, name, space, list)
		if not selected then return end
		local function confirm(ready, i)
			while selected[i] and not selected[i].confirmConnect do i += 1 end
			local p = selected[i]
			if not p then return prepare(ready, host, name, space, selected, hooks) end
			pick(ready, host, T("ui.extra.confirm", { name = name }), {
				{ label = T("ui.cancel") }, { label = T("ui.extra.connect", { target = store.target(p) }), detail = p.name, connect = true },
			}, function(next_cx, item)
				if item.connect then confirm(next_cx, i + 1) end
			end)
		end
		confirm(fresh, 1)
	end)
end

local function choose(cx, host, name, list, ids)
	local items = {}
	if #ids >= 2 then table.insert(items, { label = T("ui.extra.chooseLayout"), detail = T("sftp.batchSelected", { n = #ids }) }) end
	local positions = {}
	for i, id in ids do positions[id] = i end
	for _, p in list do
		local pos = positions[p.id]
		local target = store.target(p)
		table.insert(items, {
			label = if p.name ~= "" then p.name else target, id = p.id, current = pos ~= nil,
			detail = (if pos then "#" .. tostring(pos) .. " · " else "") .. target, group = p.group,
		})
	end
	pick(cx, host, T("ui.extra.selectProfiles"), items, function(fresh, item)
		if item.id then
			local pos = positions[item.id]
			if pos then table.remove(ids, pos) else table.insert(ids, item.id) end
			return choose(fresh, host, name, list, ids)
		end
		pick(fresh, host, T("ui.extra.saveLayout", { name = name }), {
			{ preset = "Columns", label = T(layouts.Columns), detail = T("ui.extra.widths") },
			{ preset = "Rows", label = T(layouts.Rows), detail = T("ui.extra.heights") },
			{ preset = "Grid", label = T(layouts.Grid), detail = T("ui.extra.fill") },
		}, function(ready, layout)
			local spaces = load(host)
			if spaces[name] then return ready:toast("warning", T("ui.extra.exists"), name) end
			spaces[name] = { ids = tern.json.array(ids), layout = layout.preset }
			tern.kv.set(key(host), spaces)
			ready:toast("success", T("ui.extra.saved"), name)
		end)
	end)
end

local function create(cx, host)
	profiles(cx, host, function(fresh, list)
		if not fresh then return end
		if #list < 2 then return fresh:toast("info", T("ui.extra.needProfiles")) end
		fresh:prompt({ placeholder = T("ui.extra.spaceName"), action = T("ui.extra.next") }):next(function(value, _, ready)
			if not value or not current(ready, host) then return end
			local name = value:match("^%s*(.-)%s*$")
			if name == "" or name:find("%c") then return ready:toast("warning", T("ui.extra.validName")) end
			if load(host)[name] then return ready:toast("warning", T("ui.extra.exists"), name) end
			choose(ready, host, name, list, {})
		end)
	end)
end

local function menu(cx, hooks)
	local host = cx.hosts:current()
	if not host or not key(host) then return cx:toast("error", T("ui.extra.noHost")) end
	local spaces = load(host)
	local items = {}
	for name, space in spaces do
		local layout = layouts[space.layout]
		local detail = T("ui.extra.layoutDetail", { layout = if layout then T(layout) else space.layout, n = #space.ids })
		table.insert(items, { label = name, detail = detail, name = name })
	end
	table.sort(items, function(a, b) return a.label < b.label end)
	local count = #items
	table.insert(items, { label = T("ui.extra.create"), create = true })
	if count > 0 then table.insert(items, { label = T("ui.extra.delete") }) end
	pick(cx, host, T("ui.extra.spaces", { host = host.name }), items, function(fresh, item)
		if item.create then return create(fresh, host) end
		if item.name then return open(fresh, host, item.name, spaces[item.name], hooks) end
		table.remove(items)
		table.remove(items)
		pick(fresh, host, T("ui.extra.which"), items, function(ready, selected)
			local name = selected.name
			pick(ready, host, T("ui.extra.deleteConfirm"), {
				{ label = T("ui.cancel") }, { label = T("ui.extra.deleteName", { name = name }), detail = T("ui.extra.keep"), delete = true },
			}, function(final, choice)
				if not choice.delete then return end
				local latest = load(host)
				if not unchanged(latest[name], spaces[name]) then return final:toast("warning", T("ui.extra.spaceChanged")) end
				latest[name] = nil
				tern.kv.set(key(host), if next(latest) then latest else nil)
				final:toast("success", T("ui.extra.deleted"), name)
			end)
		end)
	end)
end

function M.register(hooks)
	i18n.command("ui.extra.workspaces", {
		id = "workspaces", icon = "terminal",
		run = function(cx) menu(cx, hooks) end,
	})
end

return M
