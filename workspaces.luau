-- Only names, layout presets/split trees and ordered saved-profile IDs belong in kv.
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
	Custom = "ui.extra.custom",
}
local MIN_RATIO = 0.05
local MAX_RATIO = 0.95
local RATIO_EPS = 0.0005

local M = {}

-- Maps live tab ID -> { host_key, name, splits = { [splitId] = path }, snapshot, zoomed }.
local tracked_tabs = {}
local subscribed = false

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

local function round_ratio(r: number): number
	return math.floor(r * 10000 + 0.5) / 10000
end

local function clamp_ratio(r: any): number
	if type(r) ~= "number" or r ~= r or r == math.huge or r == -math.huge then
		return 0.5
	end
	if r < MIN_RATIO then return MIN_RATIO end
	if r > MAX_RATIO then return MAX_RATIO end
	return round_ratio(r)
end

-- Saved trees store children in a JSON array (`children = { left, right }`)
-- so `tern.kv` round-trips cleanly without stringifying integer keys.
-- Also reads `[1]`/`[2]` or `"1"`/`"2"` defensively.
local function split_children(node)
	if type(node) ~= "table" then return nil, nil end
	if type(node.children) == "table" then
		return node.children[1], node.children[2]
	end
	return node[1] or node["1"], node[2] or node["2"]
end

local function clone_tree(node)
	if type(node) ~= "table" then return nil end
	if type(node.id) == "string" and node.id ~= "" then
		return { id = node.id }
	end
	if node.split ~= "right" and node.split ~= "down" then return nil end
	local left, right = split_children(node)
	local c1 = clone_tree(left)
	local c2 = clone_tree(right)
	if not c1 or not c2 then return nil end
	return {
		split = node.split,
		ratio = clamp_ratio(node.ratio),
		children = tern.json.array({ c1, c2 }),
	}
end

local function clone_space(space)
	if type(space) ~= "table" then return nil end
	local ids = {}
	if type(space.ids) == "table" then
		for i, id in space.ids do ids[i] = id end
	end
	local copy: { [string]: any } = {
		ids = tern.json.array(ids),
		layout = space.layout,
	}
	if type(space.tree) == "table" then
		copy.tree = clone_tree(space.tree)
	end
	return copy
end

local function trees_equal(a, b): boolean
	if a == nil and b == nil then return true end
	if type(a) ~= "table" or type(b) ~= "table" then return false end
	if a.id ~= nil or b.id ~= nil then
		return a.id == b.id and a.split == nil and b.split == nil
	end
	if a.split ~= b.split then return false end
	local ra = if type(a.ratio) == "number" then round_ratio(a.ratio) else nil
	local rb = if type(b.ratio) == "number" then round_ratio(b.ratio) else nil
	if ra ~= rb then return false end
	local a1, a2 = split_children(a)
	local b1, b2 = split_children(b)
	return trees_equal(a1, b1) and trees_equal(a2, b2)
end

local function unchanged(saved, space): boolean
	if type(saved) ~= "table" or type(space) ~= "table" then return false end
	if saved.layout ~= space.layout then return false end
	if type(saved.ids) ~= "table" or type(space.ids) ~= "table" or #saved.ids ~= #space.ids then
		return false
	end
	for i, id in space.ids do
		if saved.ids[i] ~= id then return false end
	end
	return trees_equal(saved.tree, space.tree)
end

local function validate_saved_tree(node, ids, cursor): (boolean, number)
	if type(node) ~= "table" then return false, cursor end
	if type(node.id) == "string" and node.id ~= "" then
		cursor += 1
		if ids[cursor] ~= node.id then return false, cursor end
		return true, cursor
	end
	if node.split ~= "right" and node.split ~= "down" then
		return false, cursor
	end
	local left, right = split_children(node)
	if not left or not right then return false, cursor end
	local ok1, c1 = validate_saved_tree(left, ids, cursor)
	if not ok1 then return false, c1 end
	return validate_saved_tree(right, ids, c1)
end

local function has_valid_tree(space): boolean
	if type(space) ~= "table" or type(space.tree) ~= "table" or type(space.ids) ~= "table" then
		return false
	end
	local ok, count = validate_saved_tree(space.tree, space.ids, 0)
	return ok and count == #space.ids and count >= 2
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
local function divide_launch(nodes, dir, first, count)
	if count == 1 then return nodes[first] end
	local n = math.floor(count / 2)
	return {
		split = dir, ratio = n / count,
		divide_launch(nodes, dir, first, n), divide_launch(nodes, dir, first + n, count - n),
	}
end

local function preset_launch_tree(specs, preset)
	local leaves = {}
	for i, spec in specs do leaves[i] = { launch = spec.opts } end
	if preset ~= "Grid" then
		return divide_launch(leaves, if preset == "Rows" then "down" else "right", 1, #leaves)
	end
	local width = math.ceil(math.sqrt(#leaves))
	local rows = {}
	for first = 1, #leaves, width do
		table.insert(rows, divide_launch(leaves, "right", first, math.min(width, #leaves - first + 1)))
	end
	return divide_launch(rows, "down", 1, #rows)
end

local function divide_saved(nodes, dir, first, count)
	if count == 1 then return nodes[first] end
	local n = math.floor(count / 2)
	return {
		split = dir,
		ratio = clamp_ratio(n / count),
		children = tern.json.array({
			divide_saved(nodes, dir, first, n),
			divide_saved(nodes, dir, first + n, count - n),
		}),
	}
end

local function build_preset_saved_tree(ids, preset)
	local leaves = {}
	for i, id in ids do leaves[i] = { id = id } end
	if preset ~= "Grid" then
		return divide_saved(leaves, if preset == "Rows" then "down" else "right", 1, #leaves)
	end
	local width = math.ceil(math.sqrt(#leaves))
	local rows = {}
	for first = 1, #leaves, width do
		table.insert(rows, divide_saved(leaves, "right", first, math.min(width, #leaves - first + 1)))
	end
	return divide_saved(rows, "down", 1, #rows)
end

local function build_launch_tree(specs, space)
	if not has_valid_tree(space) then
		return preset_launch_tree(specs, space.layout)
	end
	local cursor = 0
	local function build(node)
		if type(node.id) == "string" and node.id ~= "" then
			cursor += 1
			return { launch = specs[cursor].opts }
		end
		local left, right = split_children(node)
		return {
			split = node.split,
			ratio = clamp_ratio(node.ratio),
			build(left),
			build(right),
		}
	end
	return build(space.tree)
end

local function match_panes(wanted, actual, panes, splits, path)
	if not actual then return false end
	if wanted.launch then
		if not actual.pane then return false end
		table.insert(panes, actual.pane)
		return true
	end
	if wanted.split ~= actual.split then return false end
	if actual.id ~= nil then
		table.insert(splits, {
			id = actual.id,
			path = path,
			wanted_ratio = wanted.ratio,
			actual_ratio = actual.ratio,
		})
	end
	return match_panes(wanted[1], actual[1], panes, splits, path .. "1")
		and match_panes(wanted[2], actual[2], panes, splits, path .. "2")
end

local function node_at_path(tree, path: string)
	local node = tree
	for i = 1, #path do
		if type(node) ~= "table" then return nil end
		local left, right = split_children(node)
		local step = path:sub(i, i)
		if step == "1" then
			node = left
		elseif step == "2" then
			node = right
		else
			return nil
		end
	end
	return node
end

local function find_split_in_layout(node, split_id: number)
	if type(node) ~= "table" then return nil end
	if node.id == split_id then return node end
	if node.pane ~= nil then return nil end
	return find_split_in_layout(node[1], split_id) or find_split_in_layout(node[2], split_id)
end

local function untrack_workspace(host_key: string, name: string)
	for tab_id, entry in tracked_tabs do
		if entry.host_key == host_key and entry.name == name then
			tracked_tabs[tab_id] = nil
		end
	end
end

local function track_tab(tab: number, host_key: string?, name: string, split_paths: { [number]: string }, space, zoomed: boolean)
	if type(tab) ~= "number" or type(host_key) ~= "string" or host_key == "" or not next(split_paths) then
		return
	end
	tracked_tabs[tab] = {
		host_key = host_key,
		name = name,
		splits = split_paths,
		snapshot = clone_space(space),
		zoomed = zoomed == true,
	}
end

local function on_split_resized(ev, cx)
	if type(ev) ~= "table" or type(ev.tab) ~= "number" or type(ev.split) ~= "number" then return end
	local tracked = tracked_tabs[ev.tab]
	if not tracked or tracked.zoomed then return end
	local path = tracked.splits[ev.split]
	if type(path) ~= "string" then return end

	local spaces = tern.kv.get(tracked.host_key)
	if type(spaces) ~= "table" then
		tracked_tabs[ev.tab] = nil
		return
	end
	local saved = spaces[tracked.name]
	if not unchanged(saved, tracked.snapshot) then
		tracked_tabs[ev.tab] = nil
		return
	end

	local prev_snapshot = clone_space(saved)
	local working_tree = if has_valid_tree(saved)
		then clone_tree(saved.tree)
		else build_preset_saved_tree(saved.ids, saved.layout)
	if not working_tree then return end

	local target = node_at_path(working_tree, path)
	if type(target) ~= "table" or (target.split ~= "right" and target.split ~= "down") then
		return
	end

	-- Confirm the live split still matches the saved direction when readable.
	if cx and cx.session and cx.session.layout then
		local ok_l, layout = pcall(function() return cx.session:layout(ev.tab) end)
		if ok_l and type(layout) == "table" and type(layout.root) == "table" then
			local actual_split = find_split_in_layout(layout.root, ev.split)
			if not actual_split or actual_split.split ~= target.split then
				return
			end
		end
	end

	local new_ratio = clamp_ratio(ev.ratio)
	if type(target.ratio) == "number" and math.abs(target.ratio - new_ratio) <= RATIO_EPS then
		return
	end

	target.ratio = new_ratio
	saved.layout = "Custom"
	saved.tree = working_tree
	tern.kv.set(tracked.host_key, spaces)

	local updated_snapshot = clone_space(saved)
	tracked.snapshot = updated_snapshot
	for other_tab, other in tracked_tabs do
		if other_tab ~= ev.tab and other.host_key == tracked.host_key and other.name == tracked.name
			and unchanged(other.snapshot, prev_snapshot) then
			other.snapshot = clone_space(saved)
		end
	end
end

local function on_zoom_changed(ev)
	if type(ev) ~= "table" or type(ev.tab) ~= "number" then return end
	local tracked = tracked_tabs[ev.tab]
	if tracked then
		tracked.zoomed = ev.zoomed == true
	end
end

local function on_tab_closed(ev)
	if type(ev) ~= "table" or type(ev.tab) ~= "number" then return end
	tracked_tabs[ev.tab] = nil
end

local function ensure_subscriptions()
	if subscribed then return end
	subscribed = true
	pcall(tern.on, "split_resized", on_split_resized)
	pcall(tern.on, "zoom_changed", on_zoom_changed)
	pcall(tern.on, "tab_closed", on_tab_closed)
end

local function prepare(cx, host, name, space, selected, hooks)
	local specs = {}
	local function cancel()
		for _, spec in specs do auth.cancel(spec.authentication) end
	end
	local function launch(fresh, list)
		if not fresh or not resolve(fresh, host, name, space, list, selected) then return cancel() end
		local root = build_launch_tree(specs, space)
		root.name = name
		local tab, err = fresh.layout:tab(root)
		local layout = tab and fresh.session:layout(tab)
		local panes = {}
		local splits = {}
		-- A failed split can omit an entire subtree. Never send login steps
		-- to a guessed pane or include the launch command in a failure toast.
		if err or not layout or not match_panes(root, layout.root, panes, splits, "") then
			cancel()
			fresh:toast("error", if tab then T("ui.extra.incomplete") else T("ui.extra.openFailed"),
				if tab then T("ui.extra.checkPanes") else name)
			return
		end
		-- Enforce exact saved ratios if any split drifted during tab creation.
		if fresh.layout and fresh.layout.set_ratio then
			for _, sp in splits do
				if sp.id ~= nil and type(sp.wanted_ratio) == "number" then
					local wanted_r = clamp_ratio(sp.wanted_ratio)
					local actual_r = if type(sp.actual_ratio) == "number" then sp.actual_ratio else -1
					if math.abs(actual_r - wanted_r) > RATIO_EPS then
						pcall(function()
							fresh.layout:set_ratio(tab, sp.id, wanted_r)
						end)
					end
				end
			end
		end
		local split_paths: { [number]: string } = {}
		for _, sp in splits do
			if type(sp.id) == "number" then
				split_paths[sp.id] = sp.path
			end
		end
		track_tab(tab, key(host), name, split_paths, space, layout.zoomed == true)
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

local function active_tab(cx): number?
	if not cx or not cx.session then return nil end
	local ok_f, focused = pcall(function() return cx.session:focused() end)
	if not ok_f or type(focused) ~= "number" then return nil end
	if cx.session.tab_of then
		local ok_t, tab = pcall(function() return cx.session:tab_of(focused) end)
		if ok_t and type(tab) == "number" then return tab end
	end
	local ok_p, info = pcall(function() return cx.session:pane(focused) end)
	if ok_p and type(info) == "table" and type(info.tab) == "number" then return info.tab end
	return nil
end

local function tab_name_for(cx, tab: number): string?
	if not cx or not cx.session or not cx.session.tabs then return nil end
	local ok, tabs = pcall(function() return cx.session:tabs() end)
	if not ok or type(tabs) ~= "table" then return nil end
	for _, info in tabs do
		if type(info) == "table" and info.id == tab and type(info.name) == "string" then
			local trimmed = info.name:match("^%s*(.-)%s*$")
			if trimmed and trimmed ~= "" and not trimmed:find("%c") then
				return trimmed
			end
		end
	end
	return nil
end

-- Walks `layout.root`, keeping only live terminal leaves mapped to saved SSH
-- profiles on `host`. Non-SSH leaves are pruned cleanly (collapsing any split
-- that loses one side). `node_split_ids` records each surviving split's live
-- split ID without polluting the persisted JSON tree.
local function capture_tab_tree(cx, host, node, by_id, hooks, ids, stats, node_split_ids)
	if type(node) ~= "table" then return nil end
	if node.pane ~= nil then
		stats.total += 1
		if (node.kind == nil or node.kind == "terminal") and type(hooks.profile_for_pane) == "function" then
			local ok, pid = pcall(hooks.profile_for_pane, cx, host, node.pane)
			if ok and type(pid) == "string" and pid ~= "" and by_id[pid] then
				table.insert(ids, pid)
				return { id = pid }
			end
		end
		stats.skipped += 1
		return nil
	end
	if node.split ~= "right" and node.split ~= "down" then
		return nil
	end
	local left = capture_tab_tree(cx, host, node[1], by_id, hooks, ids, stats, node_split_ids)
	local right = capture_tab_tree(cx, host, node[2], by_id, hooks, ids, stats, node_split_ids)
	if left and right then
		local split_node = {
			split = node.split,
			ratio = clamp_ratio(node.ratio),
			children = tern.json.array({ left, right }),
		}
		if type(node.id) == "number" then
			node_split_ids[split_node] = node.id
		end
		return split_node
	end
	return left or right
end

local function collect_saved_split_paths(node, node_split_ids, path: string, out: { [number]: string })
	if type(node) ~= "table" or node.id ~= nil then return end
	local sid = node_split_ids[node]
	if type(sid) == "number" then
		out[sid] = path
	end
	local left, right = split_children(node)
	collect_saved_split_paths(left, node_split_ids, path .. "1", out)
	collect_saved_split_paths(right, node_split_ids, path .. "2", out)
end

local function save_current_tab(cx, host, hooks, initial_tab: number?)
	local tab = active_tab(cx) or initial_tab
	if type(tab) ~= "number" or not cx.session or not cx.session.layout then
		return cx:toast("warning", T("ui.extra.noTabLayout"))
	end
	profiles(cx, host, function(fresh, list)
		if not fresh then return end
		local ok_l, layout = pcall(function() return fresh.session:layout(tab) end)
		if not ok_l or type(layout) ~= "table" or type(layout.root) ~= "table" then
			return fresh:toast("warning", T("ui.extra.noTabLayout"))
		end
		local by_id = {}
		for _, p in list do
			if type(p) == "table" and type(p.id) == "string" and p.id ~= "" then
				by_id[p.id] = p
			end
		end
		local ids = {}
		local stats = { total = 0, skipped = 0 }
		local node_split_ids = {}
		local captured = capture_tab_tree(fresh, host, layout.root, by_id, hooks, ids, stats, node_split_ids)
		if not captured or #ids < 2 or not has_valid_tree({ ids = ids, tree = captured }) then
			return fresh:toast("info", T("ui.extra.needTabPanes"))
		end
		local split_paths: { [number]: string } = {}
		collect_saved_split_paths(captured, node_split_ids, "", split_paths)
		local existing = load(host)
		local suggested = tab_name_for(fresh, tab)
		if suggested and existing[suggested] then suggested = nil end
		local prompt_opts: { [string]: any } = {
			placeholder = T("ui.extra.spaceName"),
			action = T("ui.save"),
		}
		if suggested then prompt_opts.value = suggested end
		fresh:prompt(prompt_opts):next(function(value, _, ready)
			if not value or not current(ready, host) then return end
			local name = value:match("^%s*(.-)%s*$")
			if name == "" or name:find("%c") then return ready:toast("warning", T("ui.extra.validName")) end
			local spaces = load(host)
			if spaces[name] then return ready:toast("warning", T("ui.extra.exists"), name) end
			local saved_space = {
				ids = tern.json.array(ids),
				layout = "Custom",
				tree = captured,
			}
			spaces[name] = saved_space
			local host_key = key(host)
			tern.kv.set(host_key, spaces)
			track_tab(tab, host_key, name, split_paths, saved_space, layout.zoomed == true)
			local detail = if stats.skipped > 0
				then T("ui.extra.savedSkipped", { name = name, n = stats.skipped })
				else name
			ready:toast("success", T("ui.extra.saved"), detail)
		end)
	end)
end

local function menu(cx, hooks)
	local host = cx.hosts:current()
	if not host or not key(host) then return cx:toast("error", T("ui.extra.noHost")) end
	local initial_tab = active_tab(cx)
	local spaces = load(host)
	local items = {}
	local space_items = {}
	for name, space in spaces do
		local layout_key = layouts[space.layout]
		local layout_label = if layout_key then T(layout_key)
			elseif has_valid_tree(space) then T(layouts.Custom)
			else space.layout
		local detail = T("ui.extra.layoutDetail", { layout = layout_label, n = #space.ids })
		local entry = { label = name, detail = detail, name = name }
		table.insert(items, entry)
		table.insert(space_items, entry)
	end
	table.sort(items, function(a, b) return a.label < b.label end)
	table.sort(space_items, function(a, b) return a.label < b.label end)
	local count = #space_items
	table.insert(items, { label = T("ui.extra.create"), create = true })
	table.insert(items, { label = T("ui.extra.saveCurrentTab"), detail = T("ui.extra.saveCurrentTabDetail"), save_tab = true })
	if count > 0 then table.insert(items, { label = T("ui.extra.delete"), delete_menu = true }) end
	pick(cx, host, T("ui.extra.spaces", { host = host.name }), items, function(fresh, item)
		if item.create then return create(fresh, host) end
		if item.save_tab then return save_current_tab(fresh, host, hooks, initial_tab) end
		if item.name then return open(fresh, host, item.name, spaces[item.name], hooks) end
		if not item.delete_menu then return end
		pick(fresh, host, T("ui.extra.which"), space_items, function(ready, selected)
			local name = selected.name
			pick(ready, host, T("ui.extra.deleteConfirm"), {
				{ label = T("ui.cancel") }, { label = T("ui.extra.deleteName", { name = name }), detail = T("ui.extra.keep"), delete = true },
			}, function(final, choice)
				if not choice.delete then return end
				local latest = load(host)
				if not unchanged(latest[name], spaces[name]) then return final:toast("warning", T("ui.extra.spaceChanged")) end
				local host_key = key(host)
				latest[name] = nil
				tern.kv.set(host_key, if next(latest) then latest else nil)
				untrack_workspace(host_key, name)
				final:toast("success", T("ui.extra.deleted"), name)
			end)
		end)
	end)
end

function M.register(hooks)
	ensure_subscriptions()
	i18n.command("ui.extra.workspaces", {
		id = "workspaces",
		icon = "ssh-workspace",
		descriptionKey = "ui.extra.workspacesDesc",
		run = function(cx) menu(cx, hooks) end,
	})
end

return M
