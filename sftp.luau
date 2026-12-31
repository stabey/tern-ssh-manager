-- Native remote files surface. Paths stay opaque; only numeric row IDs enter actions.
-- Remote records aren't a PaneUI capability view. Bound each model (including
-- progress updates) without limiting selection, search or sorting to the page.
local PAGE_SIZE = 100
local function draft_limit(modal)
	return if modal == "upload" then 16384 else 512
end
local diag = require("./diag")
local i18n = require("./i18n")
local text_edit = require("./text_edit")
local sftp_session = require("./sftp_session")
local transfers = require("./sftp_transfers")
local function L(key) return i18n.t(key) end
local function F(key, vars) return i18n.t(key, vars) end
local pane_actions = require("./pane_actions")
local panes = {}
-- Hex of "/..": the parent of a directory known only by its raw bytes.
local RAW_PARENT = "2f2e2e"

local function set_status(cx: any, block_state: string?, opts: { msg: string?, kind: string?, progress: number? }?)
	if cx and cx.status then
		pcall(function()
			cx:status(block_state, opts)
		end)
	end
end

local function bidi(mark)
	return string.format("<U+%04X>", utf8.codepoint(mark))
end
local function visible(text)
	-- Bidi embeddings/overrides/isolates (U+202A-202E, U+2066-2069) could reorder a name.
	return (text:gsub("\r", "\\r"):gsub("\n", "\\n"):gsub("\t", "\\t")
		:gsub("\xE2\x80[\xAA-\xAE]", bidi):gsub("\xE2\x81[\xA6-\xA9]", bidi))
end
local function size_parts(bytes): (string, string)
	if type(bytes) ~= "number" or bytes < 0 then return "—", "" end
	if bytes < 1024 then return tostring(bytes), "B" end
	for _, unit in { "KiB", "MiB", "GiB", "TiB" } do
		bytes /= 1024
		if bytes < 1024 or unit == "TiB" then return string.format("%.1f", bytes), unit end
	end
	return "—", ""
end
local function size_label(bytes)
	local num, unit = size_parts(bytes)
	return if unit ~= "" then (num .. " " .. unit) else num
end
local function transfer_name(path: string?): string?
	if not path then return nil end
	local base = path:match("([^/\\]+)[/\\]*$")
	if not base or base == "." or base == ".." then return nil end
	local name = visible(base):gsub("%c", "_"):gsub("\xE2\x80[\xA8\xA9]", "_")
	local cut = utf8.offset(name, 41)
	return if cut and cut <= #name then name:sub(1, cut - 1) .. "…" else name
end
local function mode_label(item)
	local prefix = if item.link or item.kind == "link" then "l" elseif item.kind == "directory" then "d" else "\u{2010}"
	local mode = tonumber(item.mode)
	if not mode or mode <= 0 then return prefix .. string.rep("\u{2010}", 9) end
	local chars = { prefix }
	local Triads = { "r", "w", "x" }
	for shift = 6, 0, -3 do
		local bits = math.floor(mode / (2 ^ shift)) % 8
		for i = 1, 3 do
			local mask = 2 ^ (3 - i)
			table.insert(chars, if math.floor(bits / mask) % 2 == 1 then Triads[i] else "\u{2010}")
		end
	end
	return table.concat(chars)
end
local function octal_labels(mode): (string, string, number)
	local num = tonumber(mode)
	if not num or num <= 0 then return "—", "0000", 0 end
	local masked = math.floor(num) % 4096
	return string.format("%03o", masked % 512), string.format("%04o", masked), masked
end
local function time_label(epoch)
	if type(epoch) ~= "number" or epoch <= 0 then return "—" end
	local ok, formatted = pcall(os.date, "%Y-%m-%d %H:%M", math.floor(epoch))
	return if ok and type(formatted) == "string" then formatted else "—"
end
local function short_time_label(epoch)
	if type(epoch) ~= "number" or epoch <= 0 then return "—" end
	local ok, formatted = pcall(os.date, "%b %d, %H:%M", math.floor(epoch))
	return if ok and type(formatted) == "string" then formatted else "—"
end
local function full_time_label(epoch)
	if type(epoch) ~= "number" or epoch <= 0 then return "—" end
	local ok, formatted = pcall(os.date, "%b %d, %Y %H:%M", math.floor(epoch))
	return if ok and type(formatted) == "string" then formatted else "—"
end
local FILE_ICONS = {
	log = { "mi-log", "muted" }, out = { "mi-log", "muted" }, err = { "mi-log", "muted" },
	cfg = { "mi-settings", "info" }, conf = { "mi-settings", "info" }, ini = { "mi-settings", "info" },
	env = { "lock", "warning" }, service = { "mi-settings", "info" }, socket = { "mi-settings", "info" },
	json = { "mi-json", "warning" }, jsonl = { "mi-json", "warning" },
	yml = { "mi-yaml", "live" }, yaml = { "mi-yaml", "live" },
	toml = { "mi-toml", "info" },
	md = { "mi-markdown", "info" }, markdown = { "mi-markdown", "info" }, txt = { "mi-document", "muted" },
	py = { "mi-python", "accent" },
	sh = { "mi-console", "success" }, bash = { "mi-console", "success" }, zsh = { "mi-console", "success" },
	fish = { "mi-console", "success" }, cmd = { "mi-console", "success" }, ps1 = { "mi-console", "success" },
	js = { "mi-javascript", "warning" }, mjs = { "mi-javascript", "warning" }, cjs = { "mi-javascript", "warning" },
	ts = { "mi-typescript", "info" }, tsx = { "mi-typescript", "info" }, jsx = { "mi-javascript", "warning" },
	rs = { "mi-rust", "warning" }, go = { "mi-go", "info" },
	c = { "mi-c", "info" }, h = { "mi-c", "info" },
	cpp = { "mi-cpp", "info" }, cc = { "mi-cpp", "info" }, hpp = { "mi-cpp", "info" },
	php = { "mi-php", "accent" }, rb = { "mi-ruby", "error" },
	lua = { "mi-lua", "info" }, luau = { "mi-luau", "info" },
	html = { "mi-html", "warning" }, htm = { "mi-html", "warning" },
	css = { "mi-css", "info" }, scss = { "mi-css", "info" },
	zip = { "mi-zip", "warning" }, tar = { "mi-zip", "warning" }, gz = { "mi-zip", "warning" },
	tgz = { "mi-zip", "warning" }, bz2 = { "mi-zip", "warning" }, xz = { "mi-zip", "warning" },
	["7z"] = { "mi-zip", "warning" }, rpm = { "mi-zip", "warning" }, deb = { "mi-zip", "warning" },
	png = { "mi-image", "success" }, jpg = { "mi-image", "success" }, jpeg = { "mi-image", "success" },
	gif = { "mi-image", "success" }, webp = { "mi-image", "success" }, svg = { "mi-image", "success" },
	pdf = { "mi-pdf", "error" },
	pem = { "mi-key", "warning" }, key = { "mi-key", "warning" }, pub = { "mi-key", "warning" }, crt = { "mi-key", "warning" },
	db = { "mi-database", "info" }, sqlite = { "mi-database", "info" }, sql = { "mi-database", "info" },
	csv = { "mi-table", "success" }, tsv = { "mi-table", "success" },
	lock = { "mi-lock", "muted" },
}
local KIND_NAMES = {
	yml = "YAML", yaml = "YAML", json = "JSON", jsonl = "JSONL", toml = "TOML",
	py = "Python", sh = "Shell", bash = "Shell", zsh = "Shell",
	js = "JavaScript", mjs = "JavaScript", cjs = "JavaScript", jsx = "JSX",
	ts = "TypeScript", tsx = "TSX", rs = "Rust", go = "Go",
	lua = "Lua", luau = "Luau", rb = "Ruby", php = "PHP",
	c = "C", h = "C Header", cpp = "C++", hpp = "C++ Header",
	html = "HTML", htm = "HTML", css = "CSS", scss = "SCSS",
	md = "Markdown", markdown = "Markdown", txt = "Text", log = "Log",
	conf = "Config", cfg = "Config", ini = "Config", env = "Env",
	zip = "Archive", tar = "Archive", gz = "Archive", tgz = "Archive", bz2 = "Archive", xz = "Archive", ["7z"] = "Archive",
	png = "Image", jpg = "Image", jpeg = "Image", gif = "Image", webp = "Image", svg = "SVG",
	pdf = "PDF", sql = "SQL", db = "Database", sqlite = "SQLite", csv = "CSV",
	pem = "Key", key = "Key", pub = "Public Key", crt = "Certificate",
}
local function entry_icon(item)
	if item.kind == "directory" then return "mi-folder", "accent" end
	if item.link == true or item.kind == "link" then return "link", "muted" end
	local lower = item.name:lower()
	if lower == ".env" or lower:match("^%.env%.") then return "lock", "warning" end
	if lower == "dockerfile" then return "mi-docker", "info" end
	if lower:match("^%.git") then return "mi-git", "warning" end
	if lower == "authorized_keys" or lower == "known_hosts" or lower:match("^id_rsa") or lower:match("^id_ed25519") then
		return "mi-key", "warning"
	end
	local ext = lower:match("%.([^.]+)$")
	local hit = ext and FILE_ICONS[ext]
	if hit then return hit[1], hit[2] end
	return "file", nil
end
local function entry_kind_label(item): string
	if item.link == true or item.kind == "link" then return L("ui.files.kindLink") end
	if item.kind == "directory" then return L("ui.files.kindFolder") end
	local lower = item.name:lower()
	if lower == ".env" or lower:match("^%.env%.") then return "Env" end
	if lower == "dockerfile" then return "Docker" end
	local ext = lower:match("%.([^.]+)$")
	if ext and KIND_NAMES[ext] then return KIND_NAMES[ext] end
	return L("ui.files.kindFile")
end
local function parent_path(path)
	if path == "/" then return "/" end
	return path:match("^(.*)/[^/]+/?$") or "."
end
local function stop(state: any)
	transfers.finish(state)
	sftp_session.stop(state)
end
local function live(state: any)
	if panes[state.pane] ~= state then return false end
	-- Check the host snapshot on async completion and pending mailbox polls;
	-- never render a removed/replaced pane.
	for _, pane in tern.pane.list() do
		if pane.pane == state.pane then return true end
	end
	panes[state.pane] = nil
	stop(state)
	return false
end
local function redraw(state: any, cx: any)
	if live(state) then cx:render(); cx:save() end
end
local function visible_entries(state: any)
	local q = if state.filter ~= "" then state.filter:lower() else ""
	local cached = state.visible
	if cached and cached.query == q and cached.hidden == state.showHidden and cached.sort == state.sortBy then
		return cached.rows
	end
	local out = {}
	for index, item in state.entries do
		if state.showHidden or item.name:sub(1, 1) ~= "." then
			if q == "" or item.name:lower():find(q, 1, true) ~= nil then
				table.insert(out, { index = index, item = item })
			end
		end
	end
	local sort_by = state.sortBy or "name"
	table.sort(out, function(a, b)
		local ai, bi = a.item, b.item
		local a_dir, b_dir = ai.kind == "directory", bi.kind == "directory"
		if a_dir ~= b_dir then
			return a_dir
		end
		if sort_by == "modified" then
			local am, bm = tonumber(ai.modified) or 0, tonumber(bi.modified) or 0
			if am ~= bm then return am > bm end
		elseif sort_by == "size" then
			local asz = if a_dir then 0 else (tonumber(ai.size) or 0)
			local bsz = if b_dir then 0 else (tonumber(bi.size) or 0)
			if asz ~= bsz then return asz > bsz end
		end
		local al, bl = ai.name:lower(), bi.name:lower()
		if al ~= bl then return al < bl end
		if ai.name ~= bi.name then return ai.name < bi.name end
		return a.index < b.index
	end)
	for position, pair in out do pair.item.position = position end
	state.visible = { query = q, hidden = state.showHidden, sort = state.sortBy, rows = out }
	return out
end
local function selected(state: any)
	local entry = state.entries[state.row]
	if not entry then return nil end
	if not state.showHidden and entry.name:sub(1, 1) == "." then return nil end
	if state.filter ~= "" and not entry.name:lower():find(state.filter:lower(), 1, true) then
		return nil
	end
	return entry
end
local function clamp_selection(state: any)
	if selected(state) then return end
	local shown = visible_entries(state)
	state.row = if #shown > 0 then shown[1].index else 0
end
local function entry_key(entry: any): string
	if type(entry.raw) == "string" and entry.raw ~= "" then
		return "raw:" .. entry.raw
	end
	return "path:" .. tostring(entry.path or "")
end
local function is_marked(state: any, entry: any): boolean
	return type(state.marked) == "table" and state.marked[entry_key(entry)] == true
end
local function marked_entries(state: any): { any }
	local out = {}
	if type(state.marked) ~= "table" or next(state.marked) == nil then
		return out
	end
	for _, pair in visible_entries(state) do
		if state.marked[entry_key(pair.item)] then
			table.insert(out, pair.item)
		end
	end
	return out
end
local function marked_count(state: any): (number, boolean)
	local count, downloadable = 0, false
	if next(state.marked) then
		for _, pair in visible_entries(state) do
			if is_marked(state, pair.item) then
				count += 1
				if pair.item.kind ~= "link" then downloadable = true end
			end
		end
	end
	return count, downloadable
end
local function toggle_mark(state: any, entry: any, force_val: boolean?)
	if not entry then return end
	state.marked = state.marked or {}
	local k = entry_key(entry)
	if force_val ~= nil then
		state.marked[k] = if force_val then true else nil
	else
		state.marked[k] = if state.marked[k] then nil else true
	end
end
local function clear_marks(state: any)
	state.marked = {}
end
local function safe_local_name(name: string): string
	local cleaned = tostring(name or "item"):gsub("[/\\:%z%c]", "_")
	if cleaned == "" or cleaned == "." or cleaned == ".." then
		return "item"
	end
	return cleaned
end
local function join_local_path(dir: string, name: string): string
	local sep = if tern.runtime.os == "windows" then "\\" else "/"
	local clean_dir = dir:gsub("[/\\]+$", "")
	if clean_dir == "" then
		return (if tern.runtime.os == "windows" then "\\" else "/") .. name
	end
	return clean_dir .. sep .. name
end
local function prepare_entries(entries: { any })
	for _, item in entries do
		local is_dir = item.kind == "directory"
		local icon, tone = entry_icon(item)
		local octal, full_octal, mode_num = octal_labels(item.mode)
		local s_num, s_unit = "—", ""
		if not is_dir then s_num, s_unit = size_parts(item.size) end
		item.visName = visible(item.name)
		item.icon = icon
		item.tone = tone
		item.isHidden = item.name:sub(1, 1) == "."
		item.modeText = mode_label(item)
		item.octal = octal
		item.fullOctal = full_octal
		item.modeNum = mode_num
		item.timeText = time_label(item.modified)
		item.shortTime = short_time_label(item.modified)
		item.fullTime = full_time_label(item.modified)
		item.sizeNum = s_num
		item.sizeUnit = s_unit
		item.sizeText = if is_dir then "—" else (if s_unit ~= "" then (s_num .. " " .. s_unit) else s_num)
	end
end
local function record_recent_dir(state: any, path: string?)
	if type(path) ~= "string" or path == "" or path:sub(1, 1) ~= "/" then return end
	state.recentDirs = state.recentDirs or {}
	local next_list = { path }
	for _, existing in state.recentDirs do
		if existing ~= path and #next_list < 8 then
			table.insert(next_list, existing)
		end
	end
	state.recentDirs = next_list
end
local function valid_entries(entries)
	if type(entries) ~= "table" then return false end
	for _, entry in entries do
		if type(entry) ~= "table" or type(entry.name) ~= "string" or type(entry.path) ~= "string"
			or (entry.kind ~= "directory" and entry.kind ~= "file" and entry.kind ~= "link")
			or (entry.raw ~= nil and type(entry.raw) ~= "string")
			or (entry.link_target ~= nil and type(entry.link_target) ~= "string") then return false end
	end
	return true
end

local function bookmark_key(state: any): string?
	if type(state.args) ~= "table" then return nil end
	if type(state.args[1]) == "string" and state.args[1] ~= "" then return state.args[1] end
	if type(state.args[4]) == "string" and state.args[4] ~= "" then return state.args[4] end
	return nil
end
local function load_bookmarks(state: any): { string }
	local key = bookmark_key(state)
	if not key or not tern.kv then return {} end
	local ok, store_map = pcall(tern.kv.get, "sftp_bookmarks")
	if not ok or type(store_map) ~= "table" then return {} end
	local raw_list = store_map[key]
	if type(raw_list) ~= "table" then return {} end
	local out = {}
	for _, item in raw_list do
		if type(item) == "string" and item ~= "" then
			table.insert(out, item)
		end
	end
	return out
end
local function save_bookmarks(state: any, list: { string })
	local key = bookmark_key(state)
	if not key or not tern.kv then return end
	local ok, store_map = pcall(tern.kv.get, "sftp_bookmarks")
	local next_map = if ok and type(store_map) == "table" then table.clone(store_map) else {}
	if #list > 0 then
		next_map[key] = tern.json.array(table.clone(list))
	else
		next_map[key] = nil
	end
	pcall(tern.kv.set, "sftp_bookmarks", next_map)
end
local function is_bookmarked(state: any, path: string): boolean
	if type(path) ~= "string" or path == "" then return false end
	for _, item in (state.bookmarks or {}) do
		if item == path then return true end
	end
	return false
end
local function bookmark_label(path: string): string
	if path == "/" then return "/" end
	local base = path:match("([^/]+)/?$")
	return if base and base ~= "" then visible(base) else visible(path)
end
local function toggle_bookmark(state: any)
	if not state.loaded or type(state.path) ~= "string" or state.path == "" then return end
	local list = load_bookmarks(state)
	local found_idx: number? = nil
	for i, item in list do
		if item == state.path then
			found_idx = i
			break
		end
	end
	if found_idx then
		table.remove(list, found_idx)
		state.notice = F("ui.files.removedBookmark", { path = visible(state.path) })
	else
		while #list >= 24 do
			table.remove(list, 1)
		end
		table.insert(list, state.path)
		state.notice = F("ui.files.bookmarked", { path = visible(state.path) })
	end
	save_bookmarks(state, list)
	state.bookmarks = list
end

local function headless_gui()
	if tern.getenv("SSH_MANAGER_HEADLESS") == "1" then return true end
	if tern.runtime.os == "windows" or tern.runtime.os == "macos" then return false end
	return (tern.getenv("DISPLAY") or "") == "" and (tern.getenv("WAYLAND_DISPLAY") or "") == ""
end

local run, spawn, open_modal, run_edit_put
local function interrupt(state: any, cx: any)
	transfers.finish(state)
	state.request += 1
	sftp_session.cancel(state)
	sftp_session.clear_inflight_edits(state.pane)
	state.busy = nil
	state.isSilentFollow = false
	state.progress = nil
	state.preserveDoneStatus = nil
	state.error = ""
	state.notice = L("ui.files.cancelled")
	set_status(cx, nil)
end
local function cancel_op(state: any, cx: any)
	interrupt(state, cx)
	state.pendingFollow = nil
	state.uploadQueue = {}
	state.batchQueue = nil
	redraw(state, cx)
end
local function decode_action_payload(encoded: any): any
	if type(encoded) ~= "string" or encoded == "" then return nil end
	local ok, decoded = pcall(function()
		return tern.json.decode(tern.base64.decode(encoded))
	end)
	return if ok and type(decoded) == "table" then decoded else nil
end
local function normalize_follow_target(state: any, raw_dir: any): string?
	if type(raw_dir) ~= "string" or raw_dir == "" or raw_dir:find("[%z\r\n%c]") then
		return nil
	end
	local path = (raw_dir:gsub("^%s+", ""):gsub("%s+$", ""))
	if path == "" then return nil end
	if path == "~" or path == "~/" then
		if type(state.homePath) == "string" and state.homePath ~= "" then
			path = state.homePath
		else
			path = "~"
		end
	elseif path:sub(1, 2) == "~/" then
		if type(state.homePath) == "string" and state.homePath ~= "" then
			local base = if state.homePath == "/" then "" else state.homePath:gsub("/+$", "")
			path = base .. "/" .. path:sub(3):gsub("^/+", "")
		end
	end
	if path ~= "/" and path ~= "~" then
		path = path:gsub("/+$", "")
		if path == "" then path = "/" end
	end
	if path:sub(1, 1) ~= "/" and path:sub(1, 1) ~= "~" then
		return nil
	end
	return path
end
local function follow_blocked(state: any): boolean
	return state.modal ~= nil or #(state.uploadQueue or {}) > 0 or state.batchQueue ~= nil or not state.ready
end
local function drain_pending_follow(state: any, cx: any)
	local pf = state.pendingFollow
	if not pf or state.busy or follow_blocked(state) or not state.loaded or not live(state) then
		return
	end
	state.pendingFollow = nil
	local target = normalize_follow_target(state, pf.dir)
	if not target or (state.raw == nil and state.path == target) or target == state.lastFailedFollowPath then
		return
	end
	tern.timer(0, function()
		if live(state) and not state.busy and not follow_blocked(state) then
			run(state, cx, "list", target, state.notice, nil, nil, nil, nil, { silent_follow = true })
		end
	end)
end
local function apply_follow_dir(state: any, cx: any, raw_dir: any, source_pane: number?, force_notice: boolean?, is_focus_switch: boolean?)
	if source_pane ~= nil then
		if is_focus_switch and state.activeSourcePane == source_pane and not force_notice then
			return
		end
		state.activeSourcePane = source_pane
	end
	if state.followMode == "off" then return end
	if state.followMode == "pin" and state.pinnedPane ~= nil and source_pane ~= nil and source_pane ~= state.pinnedPane then
		return
	end
	if not state.ready or not live(state) then return end
	local target = normalize_follow_target(state, raw_dir)
	if not target then
		if force_notice then redraw(state, cx) end
		return
	end
	if state.loaded and state.raw == nil and state.path == target then
		if force_notice then redraw(state, cx) end
		return
	end
	if not force_notice and target == state.lastFailedFollowPath then
		return
	end
	if follow_blocked(state) then
		state.pendingFollow = { dir = target, pane = source_pane }
		if force_notice then redraw(state, cx) end
		return
	end
	if state.busy then
		if state.isSilentFollow and state.pending == target then
			return
		end
		state.pendingFollow = { dir = target, pane = source_pane }
		if force_notice then redraw(state, cx) end
		return
	end
	state.pendingFollow = nil
	if state.loaded then
		run(state, cx, "list", target, if force_notice then state.notice else nil, nil, nil, nil, nil, { silent_follow = true })
	else
		state.pendingFollow = { dir = target, pane = source_pane }
	end
end
local start_batch_upload
local function drain_upload_queue(state: any, cx: any): boolean
	-- A batch owns this session even between steps; starting an upload in
	-- that gap would leave the next download waiting behind a busy session.
	if state.busy or state.batchQueue or state.modal or not state.loaded or not state.ready or not live(state) then
		return false
	end
	while #state.uploadQueue > 0 do
		local next_upload = table.remove(state.uploadQueue, 1)
		if type(next_upload) == "string" and next_upload ~= "" then
			tern.timer(0, function() redraw(state, cx) end)
			-- Files supplies an absolute path or a JSON array for one selection.
			if next_upload:sub(1, 1) == "[" then
				local ok, paths = pcall(tern.json.decode, next_upload)
				if not ok or type(paths) ~= "table" or #paths == 0 then
					state.error = L("ui.files.invalidSelection")
					return false
				end
				start_batch_upload(state, cx, paths)
			else
				run(state, cx, "upload", state.path, nil, state.raw, nil, next_upload)
			end
			return true
		end
	end
	return false
end
-- raw: hex bytes from the listing when a remote path is not valid UTF-8.
run = function(state: any, cx: any, operation: string, path: string, notice: string?, raw: string?, extra_name: string?, local_file: string?, overwrite: boolean?, extra_opts: any?)
	local on_done = if type(extra_opts) == "table" then extra_opts.on_done else nil
	if state.busy or not state.ready or not live(state) then
		if on_done then on_done(nil, false) end
		return
	end
	local request_tag = state.request
	sftp_session.with_python(function(python)
		if not live(state) or state.busy or state.request ~= request_tag then
			if on_done then on_done(nil, false) end
			return
		end
		if not python then
			state.error = if tern.runtime.os == "windows"
				then L("ui.files.noPythonWindows")
				else L("ui.files.noPython")
			transfers.result(state, cx, operation, nil, nil)
			if operation == "upload" and not state.batchQueue then state.uploadQueue = {} end
			set_status(cx, "error", { msg = state.error:sub(1, 500) })
			if on_done then on_done(nil, false) end
			redraw(state, cx); return
		end
		spawn(state, cx, python, operation, path, notice, raw, extra_name, local_file, overwrite, extra_opts)
	end)
end
spawn = function(state: any, cx: any, python: { string }, operation: string, path: string, notice: string?, raw: string?, extra_name: string?, local_file: string?, overwrite: boolean?, extra_opts: any?)
	local on_done = if type(extra_opts) == "table" then extra_opts.on_done else nil
	local silent_follow = type(extra_opts) == "table" and extra_opts.silent_follow == true
	if state.busy or not state.ready or not live(state) then
		if on_done then on_done(nil, false) end
		return
	end
	state.isSilentFollow = silent_follow
	if silent_follow then
		state.busy, state.progress = operation, nil
	else
		state.busy, state.progress, state.error, state.notice = operation, nil, "", notice or ""
	end
	if operation ~= "list" then
		state.preserveDoneStatus = nil
	end
	state.request += 1
	local request = state.request
	state.pending = if operation == "upload" and local_file then transfer_name(local_file) or path else path
	if operation == "upload" or operation == "download" then
		local lbl = if operation == "upload" then L("sftp.busyUpload") else L("sftp.busyDownload")
		set_status(cx, "working", { msg = (lbl .. " " .. visible(path)):sub(1, 500) })
		local name = transfer_name(if operation == "upload" then local_file else path)
		transfers.start(state, name, function()
			if not live(state) or state.request ~= request or state.busy ~= operation then return end
			if not state.session or state.session.mode ~= "stdio" then return end
			-- Unlike Esc, a widget click targets only this item, not its queue.
			interrupt(state, cx)
			if on_done then on_done({ cancelled = true }, false) end
			if not drain_upload_queue(state, cx) then drain_pending_follow(state, cx) end
			redraw(state, cx)
		end)
	end
	local function on_progress(msg: any)
		if not live(state) or state.request ~= request or not state.busy then return end
		local bytes = tonumber(msg.bytes) or 0
		local total = tonumber(msg.total) or 0
		local rate = tonumber(msg.rate) or 0
		state.progress = { bytes = bytes, total = total, rate = rate }
		transfers.changed(state)
		if operation == "upload" or operation == "download" then
			local lbl = if operation == "upload" then L("sftp.busyUpload") else L("sftp.busyDownload")
			local pct: number? = if total > 0 then math.clamp(math.floor((bytes / total) * 100 + 0.5), 0, 100) else nil
			set_status(cx, "working", { msg = (lbl .. " " .. visible(state.pending)):sub(1, 500), progress = pct })
		end
		cx:render()
	end
	sftp_session.execute(state, python, {
		op = operation,
		path = path,
		raw = raw,
		name = extra_name,
		["local"] = local_file,
		-- A regular file in a batch can be skipped in the pane. Folder
		-- merges still require native per-child overwrite decisions.
		headless = headless_gui() or (state.batchQueue ~= nil and (operation == "upload"
			or (operation == "download" and state.batchQueue.items[state.batchQueue.index].kind == "file"))),
		overwrite = overwrite,
		expected_mtime = if type(extra_opts) == "table" then extra_opts.expected_mtime else nil,
		expected_size = if type(extra_opts) == "table" then extra_opts.expected_size else nil,
		mode_hint = if type(extra_opts) == "table" then extra_opts.mode_hint else nil,
		is_live = function() return live(state) end,
	}, function(data: any, meta: any)
		if not live(state) or state.request ~= request then
			if on_done then on_done(nil, false) end
			return
		end
		transfers.result(state, cx, operation, data, meta)
		transfers.finish(state)
		state.busy = nil
		state.isSilentFollow = false
		state.progress = nil
		local status = if type(meta) == "table" and type(meta.status) == "number" then meta.status else 0
		local timed_out = type(meta) == "table" and meta.timed_out == true
		local stderr_tail = if type(meta) == "table" and type(meta.stderr) == "string" then meta.stderr:sub(-400) else ""
		local function silent_follow_abort(err_data: any)
			state.lastFailedFollowPath = path
			if on_done then on_done(err_data, false) end
			drain_pending_follow(state, cx)
			redraw(state, cx)
		end
		if type(meta) == "table" and meta.spawn_error then
			diag.log("sftp", "could not spawn", python[1])
			if silent_follow and operation == "list" then silent_follow_abort(nil); return end
			state.error = F("ui.files.startFail", { python = python[1] })
			if operation == "upload" and not state.batchQueue then state.uploadQueue = {} end
			set_status(cx, "error", { msg = state.error:sub(1, 500) })
			if on_done then on_done(nil, false) end
			redraw(state, cx); return
		end
		if timed_out or status ~= 0 then
			diag.log("sftp", operation, "exit", status, if timed_out then "timed out" else "", stderr_tail)
		end
		if timed_out then
			if silent_follow and operation == "list" then silent_follow_abort(nil); return end
			state.error = if operation == "list" then L("ui.files.listTimeout")
				else L("ui.files.transferTimeout")
			if operation == "upload" and not state.batchQueue then state.uploadQueue = {} end
			set_status(cx, "error", { msg = state.error:sub(1, 500) })
			if on_done then on_done(nil, false) end
			redraw(state, cx); return
		end
		if type(data) ~= "table" and tern.runtime.os == "windows" and status == 9009 then
			if silent_follow and operation == "list" then silent_follow_abort(nil); return end
			-- The WindowsApps python.exe stub exits 9009 without running anything.
			state.error = F("ui.files.storeAlias", { python = python[1] })
			if operation == "upload" and not state.batchQueue then state.uploadQueue = {} end
			set_status(cx, "error", { msg = state.error:sub(1, 500) })
			if on_done then on_done(nil, false) end
		elseif type(data) ~= "table" or type(data.ok) ~= "boolean" then
			if silent_follow and operation == "list" then silent_follow_abort(nil); return end
			state.error = F("ui.files.noResponse", { status = status })
			if operation == "upload" and not state.batchQueue then state.uploadQueue = {} end
			set_status(cx, "error", { msg = state.error:sub(1, 500) })
			if on_done then on_done(nil, false) end
		elseif not data.ok and data.conflict == true and (operation == "upload" or operation == "download") then
			state.pendingOverwrite = {
				op = operation,
				path = path,
				raw = raw,
				["local"] = local_file,
				target = if type(data.target) == "string" and data.target ~= "" then data.target else path,
				batch = state.batchQueue ~= nil,
				on_done = on_done,
			}
			set_status(cx, nil)
			open_modal(state, "overwrite", cx)
		elseif not data.ok and data.edit_conflict == true and operation == "edit_put" then
			set_status(cx, nil)
			if on_done then on_done(data, false) end
		elseif not data.ok then
			if silent_follow and operation == "list" then silent_follow_abort(data); return end
			if operation == "list" and state.initialFallback and not state.loaded then
				state.initialFallback = false
				state.path = "."
				state.raw = nil
				tern.timer(0, function() redraw(state, cx) end)
				run(state, cx, "list", ".", L("ui.files.initialMissing"))
				return
			end
			state.error = if type(data.error) == "string" then data.error else L("ui.files.failed")
			diag.log("sftp", operation, "failed:", state.error)
			if operation == "upload" and not state.batchQueue then state.uploadQueue = {} end
			set_status(cx, "error", { msg = state.error:sub(1, 500) })
			if on_done then on_done(data, false) end
		elseif status ~= 0 then
			if silent_follow and operation == "list" then silent_follow_abort(data); return end
			state.error = F("ui.files.unexpectedExit", { status = status })
			if operation == "upload" and not state.batchQueue then state.uploadQueue = {} end
			set_status(cx, "error", { msg = state.error:sub(1, 500) })
			if on_done then on_done(data, false) end
		elseif data.cancelled then
			state.notice = L("ui.files.transferCancelled")
			set_status(cx, nil)
			if on_done then on_done(data, false) end
			if drain_upload_queue(state, cx) then return end
		elseif operation == "list" then
			state.initialFallback = false
			if type(data.path) ~= "string" or data.path:sub(1, 1) ~= "/" or not valid_entries(data.entries) then
				if silent_follow then silent_follow_abort(data); return end
				state.error = L("ui.files.invalidListing")
				state.preserveDoneStatus = nil
				set_status(cx, "error", { msg = state.error:sub(1, 500) })
			else
				state.lastFailedFollowPath = nil
				if silent_follow then state.error = "" end
				if type(data.home) == "string" and data.home:sub(1, 1) == "/" then
					state.homePath = data.home
				elseif (path == "." or path == "~") and type(data.path) == "string" and data.path:sub(1, 1) == "/" and type(data.raw) ~= "string" then
					state.homePath = data.path
				end
				local want_path = state.focusPath
				state.focusPath = nil
				local changed_dir = state.path ~= data.path or state.raw ~= data.raw
				local previous = if not want_path and not changed_dir then state.entries[state.row] else nil
				-- sftp.py already sorts (folders first, casefolded) and caps the rows.
				prepare_entries(data.entries)
				state.visible = nil
				state.listRevision += 1
				state.path, state.entries, state.loaded, state.row = data.path, data.entries, true, 0
				if changed_dir then
					state.filter, state.filterCursor, state.filterOpen, state.filterFocused = "", 0, false, false
					clear_marks(state)
				elseif type(state.marked) == "table" and next(state.marked) ~= nil then
					local valid_keys = {}
					for _, item in data.entries do
						valid_keys[entry_key(item)] = true
					end
					for k in state.marked do
						if not valid_keys[k] then
							state.marked[k] = nil
						end
					end
				end
				state.raw = if type(data.raw) == "string" then data.raw else nil
				if state.raw == nil then
					record_recent_dir(state, data.path)
				end
				state.total = if type(data.total) == "number" then data.total else #data.entries
				if want_path then
					for index, entry in state.entries do
						if entry.path == want_path then state.row = index; break end
					end
				elseif previous then
					for index, entry in state.entries do
						if entry.path == previous.path and entry.raw == previous.raw then state.row = index; break end
					end
				end
				clamp_selection(state)
				if state.preserveDoneStatus then
					state.preserveDoneStatus = nil
				else
					set_status(cx, nil)
				end
				if drain_upload_queue(state, cx) then return end
				drain_pending_follow(state, cx)
			end
		elseif operation == "preview" then
			state.notice = if type(data.message) == "string" then data.message else L("ui.files.previewOpened")
			local local_path = data["local"]
			if type(local_path) == "string" and local_path ~= "" then
				cx:open(local_path)
			end
			set_status(cx, nil)
			if drain_upload_queue(state, cx) then return end
		else
			if not operation:match("^choose_") then
				state.notice = if type(data.message) == "string" then data.message else L("ui.files.complete")
			end
			if operation == "upload" or operation == "download" then
				set_status(cx, "done", { msg = state.notice:sub(1, 500) })
			else
				set_status(cx, nil)
			end
			if on_done then
				on_done(data, true)
			end
			local skip_refresh = type(extra_opts) == "table" and extra_opts.skip_refresh == true
			if not skip_refresh and (operation == "upload" or operation == "mkdir" or operation == "rename" or operation == "delete" or operation == "chmod") then
				if type(data.path) == "string" and (operation == "mkdir" or operation == "rename" or operation == "chmod") then
					state.focusPath = data.path
				end
				if operation == "upload" then
					state.preserveDoneStatus = true
				end
				-- Defer refresh redraw into its own callback.
				tern.timer(0, function() redraw(state, cx) end)
				run(state, cx, "list", state.path, state.notice, state.raw)
				return
			end
			if drain_upload_queue(state, cx) then return end
		end
		if not state.modal and state.pendingEditConflict and not state.busy and not state.batchQueue then
			open_modal(state, "edit-conflict", cx)
		end
		redraw(state, cx)
	end, on_progress)
end

local function update_entry_stat(state: any, remote_path: string, new_size: number?, new_mtime: number?)
	for _, item in state.entries do
		if item.path == remote_path then
			state.visible = nil
			if type(new_size) == "number" then
				item.size = new_size
				local s_num, s_unit = "—", ""
				if item.kind ~= "directory" then s_num, s_unit = size_parts(new_size) end
				item.sizeNum = s_num
				item.sizeUnit = s_unit
				item.sizeText = if item.kind == "directory" then "—" else (if s_unit ~= "" then (s_num .. " " .. s_unit) else s_num)
			end
			if type(new_mtime) == "number" then
				item.modified = new_mtime
				item.timeText = time_label(new_mtime)
				item.shortTime = short_time_label(new_mtime)
				item.fullTime = full_time_label(new_mtime)
			end
			break
		end
	end
end

run_edit_put = function(state: any, cx: any, watcher: any, new_hash: string, force: boolean, from_exit: boolean)
	if watcher.closed or state.busy or not state.ready or not live(state) then
		return
	end
	watcher.in_flight = true
	run(state, cx, "edit_put", watcher.remote_path, nil, watcher.remote_raw, watcher.name, watcher.local_path, force, {
		expected_mtime = watcher.remote_mtime,
		expected_size = watcher.remote_size,
		on_done = function(data: any, ok_res: boolean)
			watcher.in_flight = false
			if ok_res and type(data) == "table" then
				watcher.baseline_hash = new_hash
				watcher.dismissed_hash = nil
				watcher.conflict = false
				if type(data.remote_mtime) == "number" then watcher.remote_mtime = data.remote_mtime end
				if type(data.remote_size) == "number" then watcher.remote_size = data.remote_size end
				state.notice = F("ui.files.saved", { name = watcher.name })
				update_entry_stat(state, watcher.remote_path, tonumber(data.remote_size), tonumber(data.remote_mtime))
				if from_exit then
					sftp_session.stop_edit(watcher, true)
				end
			elseif type(data) == "table" and data.edit_conflict == true then
				watcher.conflict = true
				state.pendingEditConflict = {
					watcher = watcher,
					local_path = watcher.local_path,
					path = watcher.remote_path,
					raw = watcher.remote_raw,
					name = watcher.name,
					target = if type(data.target) == "string" and data.target ~= "" then data.target else watcher.remote_path,
					hash = new_hash,
					from_exit = from_exit,
				}
				set_status(cx, nil)
				if not state.modal then
					open_modal(state, "edit-conflict", cx)
				else
					state.error = F("ui.files.changed", { name = visible(watcher.name) })
				end
			else
				if from_exit then
					sftp_session.stop_edit(watcher, true)
				end
			end
		end,
	})
end

local function edit_selected(state: any, cx: any)
	local entry = selected(state)
	if not entry or entry.kind ~= "file" then return end
	local existing = sftp_session.find_edit(state.pane, entry.path, entry.raw)
	if existing then
		state.notice = F("ui.files.alreadyEditing", { name = visible(entry.name) })
		local tern_exe = tern.getenv("TERN_EXE")
		if type(tern_exe) ~= "string" or tern_exe == "" then
			tern_exe = if tern.runtime.os == "windows" then "tern.exe" else "tern"
		end
		local focused = false
		if tern.process and tern.process.run ~= nil then
			focused = pcall(tern.process.run, { tern_exe, "open", existing.local_path }, { env = { TERN_PANE = tostring(state.pane) }, timeout_ms = 5000 }, function(res: any)
				if not res or res.status ~= 0 then
					pcall(function() cx:open(existing.local_path) end)
				end
			end)
		end
		if not focused then
			pcall(function() cx:open(existing.local_path) end)
		end
		redraw(state, cx)
		return
	end
	local edits_dir = sftp_session.edits_dir(state.pane)
	run(state, cx, "edit_get", entry.path, nil, entry.raw, entry.name, edits_dir, nil, {
		on_done = function(data: any, ok_res: boolean)
			if not ok_res or type(data) ~= "table" or type(data["local"]) ~= "string" or data["local"] == "" then
				return
			end
			local remote_path = if type(data.path) == "string" and data.path ~= "" then data.path else entry.path
			local remote_raw = if type(data.raw) == "string" then data.raw else entry.raw
			sftp_session.start_edit({
				pane = state.pane,
				cx = cx,
				name = entry.name,
				remote_path = remote_path,
				remote_raw = remote_raw,
				local_path = data["local"],
				remote_mtime = tonumber(data.remote_mtime),
				remote_size = tonumber(data.remote_size),
				is_live = function() return live(state) end,
				is_busy = function() return state.busy ~= nil end,
				on_save_needed = function(watcher: any, cur_hash: string, from_exit: boolean)
					run_edit_put(state, cx, watcher, cur_hash, false, from_exit)
				end,
			})
			state.notice = if type(data.message) == "string" then data.message else F("ui.files.editing", { name = visible(entry.name) })
		end,
	})
end

local finish_batch_queue, drain_batch_queue
finish_batch_queue = function(state: any, cx: any)
	local b = state.batchQueue
	state.batchQueue = nil
	if not b then return end
	transfers.batch_result(state, cx, b)
	if b.op ~= "upload" then clear_marks(state) end
	local summary
	if b.op == "delete" then
		summary = if b.failed == 0 then F("sftp.batchDeletedSummary", { n = b.done })
			else F("sftp.batchDeletedPartial", { done = b.done, total = #b.items, failed = b.failed })
	else
		summary = F(if b.op == "upload" then "ui.files.uploaded" else "ui.files.downloaded",
			{ done = b.done, total = #b.items })
		if b.skipped then summary ..= " · " .. F("ui.files.skipped", { n = b.skipped }) end
		if b.failed > 0 then
			summary ..= " · " .. F("ui.files.failCount", { n = b.failed })
			if b.failure then summary ..= ": " .. b.failure end
		end
	end
	state.notice = summary
	set_status(cx, if b.failed == 0 then "done" else "error", { msg = summary:sub(1, 500) })
	if b.op ~= "download" then
		state.preserveDoneStatus = true
		tern.timer(0, function() redraw(state, cx) end)
		run(state, cx, "list", state.path, summary, state.raw)
	elseif not drain_upload_queue(state, cx) then
		drain_pending_follow(state, cx)
		redraw(state, cx)
	end
end
drain_batch_queue = function(state: any, cx: any)
	local b = state.batchQueue
	if not b or state.busy or state.modal or not live(state) then
		return
	end
	if b.index > #b.items then
		finish_batch_queue(state, cx)
		return
	end
	local index = b.index
	local item = b.items[index]
	local local_path = if b.op == "upload" then item
		elseif b.op == "download" then join_local_path(b.destDir, safe_local_name(item.name)) else nil
	local function step_done(data: any, ok_res: boolean)
		if state.batchQueue ~= b or b.index ~= index or not live(state) then
			return
		end
		if ok_res then
			b.done += 1
		elseif data and data.cancelled then
			b.skipped = (b.skipped or 0) + 1
		else
			b.failed += 1
			if not b.failure and state.error ~= "" then b.failure = visible(state.error) end
		end
		b.index += 1
		if b.index > #b.items then
			finish_batch_queue(state, cx)
		else
			tern.timer(0, function()
				if state.batchQueue == b and live(state) then
					drain_batch_queue(state, cx)
					redraw(state, cx)
				end
			end)
		end
	end
	local remote = if b.op == "upload" then state else item
	run(state, cx, b.op, remote.path, nil, remote.raw, nil, local_path, false, {
		skip_refresh = true,
		on_done = step_done,
	})
end
start_batch_upload = function(state: any, cx: any, paths: { string })
	state.batchQueue = { op = "upload", items = paths, index = 1, done = 0, failed = 0 }
	drain_batch_queue(state, cx)
end
local function choose_upload(state: any, cx: any, folder: boolean)
	if headless_gui() then open_modal(state, "upload", cx); return end
	run(state, cx, if folder then "choose_upload_dir" else "choose_files", state.path, nil, state.raw, nil, nil, nil, {
		on_done = function(data: any, ok_res: boolean)
			if not ok_res then return end
			if folder then
				run(state, cx, "upload", state.path, nil, state.raw, nil, data["local"])
				return
			end
			start_batch_upload(state, cx, data.paths)
		end,
	})
end
local function downloadable_marked(state: any): { any }
	local items = {}
	for _, entry in marked_entries(state) do
		if entry.kind ~= "link" then
			table.insert(items, entry)
		end
	end
	return items
end
local function start_batch_download(state: any, cx: any)
	local items = downloadable_marked(state)
	if #items == 0 then
		state.notice = L("sftp.batchDownloadMissing")
		redraw(state, cx)
		return
	end
	if headless_gui() then
		open_modal(state, "batch-download", cx)
		return
	end
	run(state, cx, "choose_dir", state.path, nil, state.raw, nil, nil, nil, {
		on_done = function(data: any, ok_res: boolean)
			if not ok_res or type(data) ~= "table" or type(data["local"]) ~= "string" or data["local"] == "" then
				return
			end
			state.batchQueue = {
				op = "download",
				items = items,
				index = 1,
				done = 0,
				failed = 0,
				destDir = data["local"],
			}
			drain_batch_queue(state, cx)
		end,
	})
end

local function open_selected(state: any, cx: any)
	local entry = selected(state)
	if entry and (entry.kind == "directory" or entry.kind == "link") then run(state, cx, "list", entry.path, nil, entry.raw) end
end
local function download_selected(state: any, cx: any, single_only: boolean?)
	if not single_only and marked_count(state) > 0 then
		start_batch_download(state, cx)
		return
	end
	local entry = selected(state)
	if not entry or entry.kind == "link" then return end
	if headless_gui() then open_modal(state, "download", cx)
	else run(state, cx, "download", entry.path, nil, entry.raw) end
end
local function preview_selected(state: any, cx: any, mode_hint: string?)
	local entry = selected(state)
	if entry and entry.kind ~= "directory" then
		run(state, cx, "preview", entry.path, nil, entry.raw, tern.plugin.data .. "/previews", nil, nil, { mode_hint = mode_hint })
	end
end
local function activate_selected(state: any, cx: any)
	local entry = selected(state)
	if not entry then return end
	if entry.kind == "directory" or entry.kind == "link" then
		run(state, cx, "list", entry.path, nil, entry.raw)
	else
		download_selected(state, cx, true)
	end
end
open_modal = function(state: any, kind: string, cx: any)
	local entry = selected(state)
	if (kind == "rename" or kind == "delete" or kind == "download" or kind == "chmod") and not entry then return end
	if (kind == "batch-delete" or kind == "batch-download") and marked_count(state) == 0 then return end
	if kind == "chmod" and entry and entry.kind == "link" then return end
	if kind == "overwrite" and not state.pendingOverwrite then return end
	if kind == "edit-conflict" and not state.pendingEditConflict then return end
	if kind ~= "overwrite" then state.pendingOverwrite = nil end
	state.modal = kind
	local home = tern.getenv("HOME")
	if not home or home == "" then home = tern.getenv("USERPROFILE") end
	if not home or home == "" then home = "." end
	local sep = if tern.runtime.os == "windows" then "\\" else "/"
	local base = if home:sub(-1) == "/" or home:sub(-1) == "\\" then home else (home .. sep)
	state.draft = if kind == "rename" and entry then entry.name
		elseif kind == "chmod" and entry then string.format("%03o", entry.mode or 0)
		elseif kind == "goto" then state.path
		elseif kind == "download" and entry then base .. entry.name
		elseif kind == "upload" or kind == "batch-download" then base
		else ""
	state.cursor = text_edit.units(state.draft)
	state.dialogRevision += 1
	state.filterFocused = false
	state.error, state.notice = "", ""
end
local function close_modal(state: any, cx: any)
	local was_edit_conflict = state.modal == "edit-conflict"
	state.modal, state.draft, state.cursor, state.error = nil, "", 0, ""
	state.pendingOverwrite = nil
	if was_edit_conflict then
		state.pendingEditConflict = nil
	end
end
local function open_filter(state: any, _cx: any)
	state.filterOpen = true
	state.filterFocused = true
	state.filterFocusRev = (state.filterFocusRev or 0) + 1
end
local function close_filter(state: any, _cx: any)
	state.filter, state.filterCursor, state.filterOpen, state.filterFocused = "", 0, false, false
	clamp_selection(state)
end
local function cancel_modal(state: any, cx: any)
	local kind = state.modal
	local pending_overwrite = if kind == "overwrite" then state.pendingOverwrite else nil
	local pending_conflict = if kind == "edit-conflict" then state.pendingEditConflict else nil
	close_modal(state, cx)
	if kind == "overwrite" then
		if pending_overwrite and pending_overwrite.batch and state.batchQueue then
			pending_overwrite.on_done({ cancelled = true }, false)
			return
		end
		state.notice = L("ui.files.transferCancelled")
		set_status(cx, nil)
	elseif kind == "edit-conflict" and pending_conflict then
		pending_conflict.watcher.conflict = false
		pending_conflict.watcher.dismissed_hash = pending_conflict.hash
		if pending_conflict.from_exit then
			sftp_session.stop_edit(pending_conflict.watcher, true)
		end
		state.notice = L("ui.files.saveCancelled")
	end
	if state.pendingEditConflict and not state.modal then
		open_modal(state, "edit-conflict", cx)
		return
	end
	drain_upload_queue(state, cx)
end
local function submit_modal(state: any, cx: any)
	local kind = state.modal
	if not kind then return end
	if kind == "goto" then
		local target = state.draft:gsub("^%s+", ""):gsub("%s+$", "")
		if target == "" or target:find("[%z%c]") then
			state.error = L("ui.files.invalidRemoteDir")
			return
		end
		close_modal(state, cx)
		run(state, cx, "list", target)
	elseif kind == "mkdir" then
		local name = state.draft:gsub("^%s+", ""):gsub("%s+$", "")
		if name == "" or name == "." or name == ".." or name:find("[/%z%c]") then
			state.error = L("ui.files.invalidFolderName")
			return
		end
		if name:sub(1, 1) == "." then state.showHidden = true end
		close_modal(state, cx)
		run(state, cx, "mkdir", state.path, nil, state.raw, name)
	elseif kind == "rename" then
		local entry = selected(state)
		if not entry then close_modal(state, cx); return end
		local name = state.draft:gsub("^%s+", ""):gsub("%s+$", "")
		if name == "" or name == "." or name == ".." or name:find("[/%z%c]") then
			state.error = L("ui.files.invalidName")
			return
		end
		if name == entry.name then close_modal(state, cx); return end
		if name:sub(1, 1) == "." then state.showHidden = true end
		close_modal(state, cx)
		run(state, cx, "rename", entry.path, nil, entry.raw, name)
	elseif kind == "chmod" then
		local entry = selected(state)
		if not entry then close_modal(state, cx); return end
		local mode_str = state.draft:gsub("^%s+", ""):gsub("%s+$", "")
		if not mode_str:match("^[0-7][0-7][0-7][0-7]?$") then
			state.error = L("ui.files.invalidMode")
			return
		end
		close_modal(state, cx)
		run(state, cx, "chmod", entry.path, nil, entry.raw, mode_str)
	elseif kind == "upload" then
		local target = state.draft
		if target:match("^%s*%[") then
			local ok, paths = pcall(tern.json.decode, target)
			if not ok or type(paths) ~= "table" or #paths == 0 then
				state.error = L("ui.files.invalidPaths")
				return
			end
			for i, path in paths do
				if type(path) ~= "string" or not path:find("%S") or path:find("%z") then
					state.error = F("ui.files.invalidPathIndex", { i = i })
					return
				end
			end
			close_modal(state, cx)
			start_batch_upload(state, cx, paths)
		elseif not target:find("%S") or target:find("[%z%c]") then
			state.error = L("ui.files.invalidLocal")
		else
			close_modal(state, cx)
			run(state, cx, "upload", state.path, nil, state.raw, nil, target)
		end
	elseif kind == "download" then
		local entry = selected(state)
		if not entry then close_modal(state, cx); return end
		local target = state.draft:gsub("^%s+", ""):gsub("%s+$", "")
		if target == "" or target:find("[%z%c]") then
			state.error = L("ui.files.invalidDestination")
			return
		end
		close_modal(state, cx)
		run(state, cx, "download", entry.path, nil, entry.raw, nil, target)
	elseif kind == "delete" then
		local entry = selected(state)
		close_modal(state, cx)
		if entry then run(state, cx, "delete", entry.path, nil, entry.raw) end
	elseif kind == "batch-delete" then
		local items = marked_entries(state)
		close_modal(state, cx)
		if #items > 0 then
			state.batchQueue = { op = "delete", items = items, index = 1, done = 0, failed = 0 }
			drain_batch_queue(state, cx)
		end
	elseif kind == "batch-download" then
		local target = state.draft:gsub("^%s+", ""):gsub("%s+$", "")
		if target == "" or target:find("[%z%c]") then
			state.error = L("ui.files.invalidDestinationFolder")
			return
		end
		local items = downloadable_marked(state)
		close_modal(state, cx)
		if #items > 0 then
			state.batchQueue = { op = "download", items = items, index = 1, done = 0, failed = 0, destDir = target }
			drain_batch_queue(state, cx)
		end
	elseif kind == "overwrite" then
		local pending = state.pendingOverwrite
		close_modal(state, cx)
		if pending then
			local extra = if pending.on_done then { skip_refresh = true, on_done = pending.on_done } else nil
			run(state, cx, pending.op, pending.path, nil, pending.raw, nil, pending["local"], true, extra)
		end
	elseif kind == "edit-conflict" then
		local pending = state.pendingEditConflict
		close_modal(state, cx)
		if pending then
			pending.watcher.conflict = false
			run_edit_put(state, cx, pending.watcher, pending.hash, true, pending.from_exit)
		end
	end
end
local function breadcrumbs(state: any)
	local parts = tern.json.array({})
	if state.path:sub(1, 1) ~= "/" then
		table.insert(parts, { label = visible(state.path), current = true })
		return parts
	end
	local lossy = false
	for part in state.path:gmatch("[^/]+") do
		-- Display text cannot address components after an undecodable name.
		lossy = lossy or (state.raw ~= nil and part:find("\u{FFFD}", 1, true) ~= nil)
		table.insert(parts, { label = visible(part), disabled = lossy })
	end
	if #parts > 0 then parts[#parts].current = true end
	return parts
end
local function crumb_path(state: any, value: any)
	local wanted, index, path = tonumber(value), 2, ""
	for part in state.path:gmatch("[^/]+") do
		path ..= "/" .. part
		if index == wanted then return path end
		index += 2
	end
	return nil
end
local function dialog_model(state: any)
	if not state.modal then return nil end
	local entry = selected(state)
	local function confirm(title, target, hint, submit)
		return { title = title, target = target, hint = hint, submit = submit, destructive = true }
	end
	if state.modal == "delete" then
		local is_dir = entry and entry.kind == "directory"
		return confirm(if is_dir then L("sftp.deleteEmptyTitle") else L("sftp.deleteFileTitle"),
			if entry then visible(entry.name) else L("ui.files.thisItem"),
			if is_dir then L("sftp.deleteEmptyHint") else L("sftp.deleteFileHint"), L("sftp.batchDelete"))
	elseif state.modal == "batch-delete" then
		local items = marked_entries(state)
		local names = {}
		for i = 1, math.min(3, #items) do table.insert(names, visible(items[i].name)) end
		if #items > 3 then table.insert(names, "… +" .. tostring(#items - 3)) end
		return confirm(F("sftp.batchDeleteTitle", { n = #items }), table.concat(names, ", "),
			L("sftp.batchDeleteHint"), L("sftp.batchDelete"))
	elseif state.modal == "overwrite" or state.modal == "edit-conflict" then
		local pending = if state.modal == "overwrite" then state.pendingOverwrite else state.pendingEditConflict
		local target = if type(pending.target) == "string" then visible(pending.target) else L("ui.files.thisFile")
		if state.modal == "edit-conflict" then
			return confirm(L("sftp.editConflictTitle"), target, L("sftp.editConflictHint"), L("ui.files.overwrite"))
		end
		local dialog = confirm(L("sftp.overwriteTitle"), target, if pending.op == "upload"
			then L("ui.files.replaceRemote")
			else L("ui.files.replaceLocal"), L("ui.files.replace"))
		dialog.batch = pending.batch
		return dialog
	end
	local is_mkdir = state.modal == "mkdir"
	local is_goto = state.modal == "goto"
	local is_upload = state.modal == "upload"
	local is_download = state.modal == "download"
	local is_batch_download = state.modal == "batch-download"
	local is_chmod = state.modal == "chmod"
	local is_dir_entry = entry and entry.kind == "directory"
	local batch_dl_items = if is_batch_download then downloadable_marked(state) else {}
	local title = if is_mkdir then L("sftp.mkdirTitle")
		elseif is_goto then L("sftp.gotoTitle")
		elseif is_upload then L("ui.files.uploadTitle")
		elseif is_batch_download then F("sftp.batchDownloadTitle", { n = #batch_dl_items })
		elseif is_download then (if is_dir_entry then L("sftp.downloadFolderTitle") else L("sftp.downloadFileTitle"))
		elseif is_chmod then L("sftp.chmodTitle")
		else L("sftp.renameTitle")
	local hint = if is_mkdir then F("ui.files.mkdirHint", { path = visible(state.path) })
		elseif is_goto then L("ui.files.gotoHint")
		elseif is_upload then F("ui.files.uploadHint", { path = visible(state.path) })
		elseif is_batch_download then L("sftp.batchDownloadHint")
		elseif is_download then F("ui.files.downloadHint", { name = if entry then visible(entry.name) else "" })
		elseif is_chmod then F("ui.files.chmodHint", { name = if entry then visible(entry.name) else "" })
		else F("ui.files.renameHint", { name = if entry then visible(entry.name) else "" })
	return {
		title = title, hint = hint, draft = state.draft,
		placeholder = if is_mkdir then L("ui.files.folderName") elseif is_goto then "/var/www"
			elseif is_upload or is_download or is_batch_download then (if tern.runtime.os == "windows" then "C:\\path\\to\\file" else "/path/to/file")
			elseif is_chmod then "0644" else L("ui.files.newName"),
		submit = if is_mkdir then L("ui.files.create") elseif is_goto then L("ui.files.go") elseif is_upload then L("sftp.upload")
			elseif is_download or is_batch_download then L("ui.save") elseif is_chmod then L("ui.files.apply") else L("sftp.renameTitle"),
	}
end
local function act(state: any, name: string, value: any, cx: any)
	local encoded, argument = name:match("^([^=]+)=(.*)$")
	if encoded then name, value = encoded, argument end
	if name == "window-peer" then
		state.hasWindowPeer = true
		if type(value) == "string" and value ~= "" then
			state.lastWindow = value
		end
		return
	end
	if name == "hostkey-ans" then
		local nonce, ans = tostring(value or ""):match("^(%x+):(.+)$")
		if nonce and (ans == "yes" or ans == "no" or ans:match("^replace SHA256:[A-Za-z0-9%+/=]+$") ~= nil) then
			pcall(tern.fs.write, tern.plugin.data .. "/askpass/hostkey-" .. nonce .. ".ans", nonce .. " " .. ans)
		end
		return
	end
	if name == "upload-local" then
		state.hasWindowPeer = true
		local pending = if type(value) == "string" and value ~= "" then value else tern.kv.get("sftp_upload_queue")
		if type(pending) == "string" and pending ~= "" then
			if value ~= pending then pcall(tern.kv.set, "sftp_upload_queue", nil) end
			table.insert(state.uploadQueue, pending)
			transfers.changed(state)
			drain_upload_queue(state, cx)
		end
		return
	end
	if name == "close-pane" then
		stop(state)
		sftp_session.stop_edits(state.pane)
		panes[state.pane] = nil
		if cx and cx.exit then
			pcall(function() cx:exit(0) end)
		end
		return
	end
	if name == "cancel-op" or name == "cancel-batch" then
		if state.batchQueue and state.modal == "overwrite" then close_modal(state, cx) end
		if state.busy or state.batchQueue then cancel_op(state, cx) end
		return
	end
	if name == "follow-dir" then
		state.hasWindowPeer = true
		local payload = decode_action_payload(value)
		if type(payload) == "table" and payload.id == state.args[1] then
			apply_follow_dir(state, cx, payload.dir, tonumber(payload.pane), false, payload.fromFocus == true)
		end
		return
	end
	if name == "follow-set" then
		state.hasWindowPeer = true
		local payload = decode_action_payload(value)
		if type(payload) == "table" and (payload.id == state.args[1] or payload.id == nil) then
			local mode = if payload.mode == "off" or payload.mode == "pin" then payload.mode else "auto"
			state.followMode = mode
			state.pinnedPane = if mode == "pin" then tonumber(payload.pinned) else nil
			if payload.pane ~= nil then
				state.activeSourcePane = tonumber(payload.pane)
			end
			state.lastFailedFollowPath = nil
			if payload.closedPin then
				state.notice = F("ui.files.closedPin", { id = payload.closedPin })
			elseif mode == "off" then
				state.notice = L("ui.files.followPaused")
			elseif mode == "pin" and state.pinnedPane then
				state.notice = F("ui.files.followingPane", { id = state.pinnedPane })
			else
				state.notice = L("ui.files.followActive")
			end
			if mode ~= "off" and type(payload.dir) == "string" and payload.dir ~= "" then
				apply_follow_dir(state, cx, payload.dir, tonumber(payload.pane), true, false)
			else
				redraw(state, cx)
			end
		end
		return
	end
	if name == "follow-terminal" then
		if state.modal then return end
		local pick = state.lastShiftClick == true
		state.lastShiftClick = false
		if state.hasWindowPeer and state.args[1] ~= "" then
			local payload = tern.base64.encode(tern.json.encode({
				id = state.args[1],
				mode = state.followMode or "auto",
				pinned = state.pinnedPane,
				pick = pick,
			}), { url = true })
			local open_opts = if state.lastWindow and state.lastWindow ~= "" then { window = state.lastWindow } else nil
			cx:open("ssh-manager://v1/follow/" .. payload .. "/tab", open_opts)
		else
			state.followMode = if state.followMode == "off" then "auto" else "off"
			state.pinnedPane = nil
			state.notice = if state.followMode == "off" then L("ui.files.followPaused") else L("ui.files.followActive")
			redraw(state, cx)
		end
		return
	end
	if state.busy then return end
	if state.modal then
		if name == "modal-cancel" then
			cancel_modal(state, cx)
		elseif name == "modal-submit" then
			submit_modal(state, cx)
		end
		return
	end
	if state.batchQueue then return end
	if name == "page" then
		local rows = visible_entries(state)
		local current = selected(state)
		local delta = tonumber(value)
		if current and (delta == -1 or delta == 1) then
			local start = math.floor((current.position - 1) / PAGE_SIZE + delta) * PAGE_SIZE + 1
			if rows[start] then state.row = rows[start].index end
		end
	elseif name == "range" then
		local rows = visible_entries(state)
		local current, target = selected(state), state.entries[tonumber(value)]
		if current and target and target.position and rows[target.position] and rows[target.position].item == target then
			for i = math.min(current.position, target.position), math.max(current.position, target.position) do
				toggle_mark(state, rows[i].item, true)
			end
			state.row = tonumber(value)
		end
	elseif name == "pick" or name == "open-row" then
		local row = tonumber(value)
		if row and state.entries[row] then
			state.row = row
			if name == "open-row" then activate_selected(state, cx) end
		end
	elseif name == "Open" then
		local row = tonumber(value)
		if row and state.entries[row] then state.row = row end
		open_selected(state, cx)
	elseif name == "Edit" or name == "edit" then
		local row = tonumber(value)
		if row and state.entries[row] then state.row = row end
		edit_selected(state, cx)
	elseif name == "Preview" or name == "preview" then
		local row = tonumber(value)
		if row and state.entries[row] then state.row = row end
		preview_selected(state, cx)
	elseif name == "Tail 256 KiB" then
		local row = tonumber(value)
		if row and state.entries[row] then state.row = row end
		preview_selected(state, cx, "tail")
	elseif name == "Download" then
		local row = tonumber(value)
		if row and state.entries[row] then state.row = row end
		download_selected(state, cx, true)
	elseif name == "Rename…" or name == "rename" then
		local row = tonumber(value)
		if row and state.entries[row] then state.row = row end
		open_modal(state, "rename", cx)
	elseif name == "Permissions…" or name == "chmod" then
		local row = tonumber(value)
		if row and state.entries[row] then state.row = row end
		open_modal(state, "chmod", cx)
	elseif name == "Select" or name == "Deselect" or name == "toggle-mark" then
		local row = tonumber(value)
		if row and state.entries[row] then
			state.row = row
			toggle_mark(state, state.entries[row], if name == "toggle-mark" then nil else name == "Select")
		end
	elseif name == "select-all" then
		local shown = visible_entries(state)
		local all_marked = #shown > 0
		for _, pair in shown do
			if not is_marked(state, pair.item) then
				all_marked = false
				break
			end
		end
		if all_marked then
			clear_marks(state)
		else
			for _, pair in shown do
				toggle_mark(state, pair.item, true)
			end
		end
	elseif name == "clear-marks" then
		clear_marks(state)
	elseif name == "batch-download" then
		start_batch_download(state, cx)
	elseif name == "batch-delete" then
		if marked_count(state) > 0 then
			open_modal(state, "batch-delete", cx)
		end
	elseif name == "Delete…" or name == "delete" then
		local row = tonumber(value)
		if row and state.entries[row] then state.row = row end
		open_modal(state, "delete", cx)
	elseif name == "Copy path" then
		local row = tonumber(value)
		local target = if row and state.entries[row] then state.entries[row] else selected(state)
		if target then
			cx:copy(target.path)
			state.notice = F("ui.files.copied", { path = visible(target.path) })
		end
	elseif name == "copy-path" then
		if state.loaded then
			cx:copy(state.path)
			state.notice = F("ui.files.copied", { path = visible(state.path) })
		end
	elseif name == "toggle-places-narrow" then
		local is_open = state.overlayPanel == "places" or state.placesPref == true
		if is_open then
			state.overlayPanel = nil
			if state.placesPref == true then state.placesPref = nil end
		else
			state.overlayPanel = "places"
			if state.inspectorPref == true then state.inspectorPref = nil end
		end
	elseif name == "toggle-inspector-dock" then
		local is_open = state.overlayPanel == "inspector" or state.inspectorPref == true
		if is_open then
			state.overlayPanel = nil
			if state.inspectorPref == true then state.inspectorPref = nil end
		else
			state.overlayPanel = "inspector"
			if state.placesPref == true then state.placesPref = nil end
		end
	elseif name == "toggle-places" then
		local cols = tonumber(cx.cols) or 80
		if state.overlayPanel == "places" or state.placesPref == true then
			state.overlayPanel = nil
			state.placesPref = false
		elseif state.placesPref == false then
			state.overlayPanel = nil
			state.placesPref = true
			if cols < 100 then state.inspectorPref = false end
		else
			-- Currently "auto": open on wide, closed on compact/narrow.
			if cols >= 100 then
				state.placesPref = false
			else
				state.placesPref = true
				state.inspectorPref = false
			end
		end
	elseif name == "toggle-inspector" then
		local cols = tonumber(cx.cols) or 80
		if state.overlayPanel == "inspector" or state.inspectorPref == true then
			state.overlayPanel = nil
			state.inspectorPref = false
		elseif state.inspectorPref == false then
			state.overlayPanel = nil
			state.inspectorPref = true
			if cols < 100 then state.placesPref = false end
		else
			if cols >= 100 then
				state.inspectorPref = false
			else
				state.inspectorPref = true
				state.placesPref = false
			end
		end
	elseif name == "close-drawer" then
		state.overlayPanel = nil
		if state.placesPref == true then state.placesPref = nil end
		if state.inspectorPref == true then state.inspectorPref = nil end
	elseif name == "close-inspector" then
		if state.overlayPanel == "inspector" then
			state.overlayPanel = nil
			if state.inspectorPref == true then state.inspectorPref = nil end
		else
			state.overlayPanel = nil
			state.inspectorPref = false
		end
	elseif name == "close-places" then
		if state.overlayPanel == "places" then
			state.overlayPanel = nil
			if state.placesPref == true then state.placesPref = nil end
		else
			state.overlayPanel = nil
			state.placesPref = false
		end
	elseif name == "chmod-apply" then
		local entry = selected(state)
		if entry and entry.kind ~= "link" then
			local mode_str = tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
			if mode_str:match("^[0-7][0-7][0-7][0-7]?$") then
				run(state, cx, "chmod", entry.path, nil, entry.raw, mode_str)
			else
				state.error = L("ui.files.invalidMode")
			end
		end
	elseif name == "copy-selected-path" then
		local target = selected(state)
		if target then
			cx:copy(target.path)
			state.notice = F("ui.files.copied", { path = visible(target.path) })
		end
	elseif name == "toggle-bookmark" then
		toggle_bookmark(state)
	elseif name == "bookmark" then
		local idx = tonumber(value)
		local target = if idx and state.bookmarks then state.bookmarks[idx] else nil
		if type(target) == "string" and target ~= "" then
			state.overlayPanel = nil
			run(state, cx, "list", target)
		end
	elseif name == "recent" then
		local idx = tonumber(value)
		local target = if idx and state.recentDirs then state.recentDirs[idx] else nil
		if type(target) == "string" and target ~= "" then
			state.overlayPanel = nil
			run(state, cx, "list", target)
		end
	elseif name == "cd-terminal" then
		if state.loaded then
			if state.hasWindowPeer and state.args[1] ~= "" then
				local target_pane = if state.followMode == "pin" and state.pinnedPane then state.pinnedPane else state.activeSourcePane
				local payload = tern.base64.encode(tern.json.encode({ id = state.args[1], path = state.path, pane = target_pane }), { url = true })
				local open_opts = if state.lastWindow and state.lastWindow ~= "" then { window = state.lastWindow } else nil
				cx:open("ssh-manager://v1/cdterm/" .. payload .. "/tab", open_opts)
			else
				cx:copy("cd -- '" .. state.path:gsub("'", "'\\''") .. "'")
				state.notice = F("ui.files.copiedCd", { path = visible(state.path) })
			end
		end
	elseif name == "cycle-sort" then
		state.sortBy = if state.sortBy == "modified" then "size" elseif state.sortBy == "size" then "name" else "modified"
	elseif name == "set-sort" then
		if value == "name" or value == "modified" or value == "size" then
			state.sortBy = value
		end
	elseif name == "goto" then
		open_modal(state, "goto", cx)
	elseif name == "toggle-filter" then
		if state.filterFocused and state.filter ~= "" then close_filter(state, cx) else open_filter(state, cx) end
	elseif name == "clear-filter" then
		close_filter(state, cx)
	elseif name == "toggle-hidden" then
		state.showHidden = not state.showHidden
		clamp_selection(state)
	elseif name == "mkdir" and state.loaded then
		open_modal(state, "mkdir", cx)
	elseif name == "refresh" then run(state, cx, "list", state.path, nil, state.raw)
	elseif name == "parent" then
		state.overlayPanel = nil
		if state.raw then run(state, cx, "list", parent_path(state.path), nil, state.raw .. RAW_PARENT)
		else run(state, cx, "list", if parent_path(state.path) == "" then "/" else parent_path(state.path)) end
	elseif name == "home" then
		state.overlayPanel = nil
		run(state, cx, "list", ".")
	elseif name == "root" then
		state.overlayPanel = nil
		if state.path ~= "/" or not state.loaded then run(state, cx, "list", "/") end
	elseif name == "crumb" then
		local path = crumb_path(state, value)
		if path then
			state.overlayPanel = nil
			run(state, cx, "list", path)
		end
	elseif name == "open" then open_selected(state, cx)
	elseif name == "download" then download_selected(state, cx)
	elseif (name == "upload" or name == "upload-folder") and state.loaded then
		choose_upload(state, cx, name == "upload-folder")
	end
end

local files
files = {
	init = function(cx: any, args: { string }, saved: any)
		local restored = type(saved) == "table" and saved or {}
		local launch = if #args >= 4 then args else (if type(restored.args) == "table" and #restored.args >= 4 then restored.args else {})
		local need_askpass_entries = nil
		local need_askpass_id = nil
		local prepare_files = nil
		if #launch < 4 then
			local ok_q, queued = pcall(tern.kv.get, "sftp_launch")
			if ok_q and type(queued) == "table" and #queued >= 4 then
				pcall(tern.kv.set, "sftp_launch", nil)
				launch = queued
			else
				local store = require("./store")
				local ssh = require("./ssh")
				local book = store.load()
				local profiles = store.profiles(book)
				local pick = if book.recent and book.recent[1] then store.find(book, book.recent[1]) else nil
				if not pick and #profiles > 0 then pick = profiles[1] end
				if pick then
					local files = {}
					local cfg = select(1, ssh.prepare(pick, book, "sftp", files))
					if type(cfg) == "string" and cfg ~= "" then
						prepare_files = files
						local wanted = ssh.password_chain(pick, book)
						local ask = ""
						if #wanted > 0 then
							local candidate = tern.plugin.data .. "/askpass/ask-" .. pick.id .. (if tern.runtime.os == "windows" then ".rules" else ".sh")
							if tern.fs.exists(candidate) then
								ask = candidate
							else
								local entries = {}
								for _, item in wanted do
									local secret = ssh.read_pending(item.id)
									if type(secret) == "string" and secret ~= "" then
										table.insert(entries, { id = item.id, user = item.user, host = item.host, secret = secret, solo = item.solo })
									end
								end
								if #entries > 0 then
									need_askpass_entries = entries
									need_askpass_id = pick.id
								end
							end
						end
						local default_dir = if type((pick :: any).defaultPath) == "string" then (pick :: any).defaultPath else ""
						launch = {
							pick.id,
							pick.name,
							cfg,
							ssh.alias(pick),
							ask,
							default_dir,
							"",
						}
					end
				end
			end
		end
		local connection = {}
		for index = 1, 8 do connection[index] = if type(launch[index]) == "string" then launch[index] else "" end
		-- connection[6]: optional initial remote path; connection[7]: queued local upload; connection[8]: initial SSH source pane id.
		local same = type(restored.args) == "table" and restored.args[1] == connection[1]
			and restored.args[3] == connection[3] and restored.args[4] == connection[4]
		local initial_path = if same and type(restored.path) == "string" then restored.path
			elseif not same and connection[6] ~= "" then connection[6]
			else "."
		local sort_by = if restored.sortBy == "modified" or restored.sortBy == "size" then restored.sortBy else "name"
		local restored_mode = if same and (restored.followMode == "off" or restored.followMode == "pin" or restored.followMode == "auto")
			then restored.followMode
			else "auto"
		local restored_pin = if same and restored_mode == "pin" then tonumber(restored.pinnedPane) else nil
		if restored_pin then
			local pin_alive = false
			for _, p in tern.pane.list() do
				if p.pane == restored_pin and p.exited == nil and not p.error then
					pin_alive = true
					break
				end
			end
			if not pin_alive then
				restored_mode = "auto"
				restored_pin = nil
			end
		end
		-- Never replay an upload on pane restore.
		local uploads = if not same and connection[7] ~= "" then { connection[7] } else {}
		connection[7] = ""
		local initial_src_pane = tonumber(connection[8])
		if not initial_src_pane and same then
			initial_src_pane = tonumber(restored.activeSourcePane)
		end
		local restored_home = if same and type(restored.homePath) == "string" and restored.homePath:sub(1, 1) == "/"
			then restored.homePath
			else nil
		local restored_recent = {}
		if same and type(restored.recentDirs) == "table" then
			for _, item in restored.recentDirs do
				if type(item) == "string" and item:sub(1, 1) == "/" and #restored_recent < 8 then
					table.insert(restored_recent, item)
				end
			end
		end
		local state: any = { pane = cx.pane, args = connection, path = initial_path,
			initialFallback = (not same and connection[6] ~= ""),
			followMode = restored_mode, pinnedPane = restored_pin, activeSourcePane = initial_src_pane,
			homePath = restored_home, isSilentFollow = false, pendingFollow = nil,
			lastFailedFollowPath = nil, lastShiftClick = false,
			sortBy = sort_by, bookmarks = {}, recentDirs = restored_recent,
			placesPref = if same and type(restored.placesPref) == "boolean" then restored.placesPref else nil,
			inspectorPref = if same and type(restored.inspectorPref) == "boolean" then restored.inspectorPref else nil,
			overlayPanel = nil, filterFocusRev = 0,
			lastWindow = nil, hasWindowPeer = (not same and connection[8] ~= ""), pendingEditConflict = nil,
			entries = {}, row = 0, marked = {}, batchQueue = nil, loaded = false, ready = connection[3] ~= "" and connection[4] ~= "",
			showHidden = restored.showHidden == true, modal = nil, draft = "", cursor = 0,
			filter = "", filterCursor = 0, filterOpen = false, filterFocused = false,
			listRevision = 0, dialogRevision = 0,
			uploadQueue = uploads, pendingOverwrite = nil,
			progress = nil, request = 0, error = "", notice = "", pending = "" }
		state.bookmarks = load_bookmarks(state)
		state.raw = if same and type(restored.raw) == "string" then restored.raw else nil
		if panes[cx.pane] then stop(panes[cx.pane]) end
		sftp_session.stop_edits(cx.pane)
		panes[cx.pane] = state
		pane_actions.attach(cx, "ssh-manager.files", state, files.event)
		if not state.ready then
			state.error = L("ui.files.missingConfig")
		else
			tern.timer(0, function()
				if not live(state) then return end
				local function start_list()
					if not live(state) then return end
					-- Spawning is the slow call and goes last; the busy view draws in its own callback.
					tern.timer(0, function() redraw(state, cx) end)
					run(state, cx, "list", state.path, nil, state.raw)
				end
				local function after_prepare()
					if not live(state) then return end
					if need_askpass_entries and need_askpass_id then
						local ssh = require("./ssh")
						ssh.write_askpass(need_askpass_id, need_askpass_entries, function(path)
							if path then state.args[5] = path end
							start_list()
						end, ssh.is_win_mux_config(state.args[3], nil))
						return
					end
					start_list()
				end
				if prepare_files and #prepare_files > 0 then
					local ssh = require("./ssh")
					ssh.write_changed_files(prepare_files, function()
						after_prepare()
					end)
					return
				end
				after_prepare()
			end)
		end
		return state
	end,
	unmount = function(state: any, cx: any)
		stop(state)
		if cx and cx.pane then
			pane_actions.detach(cx, state)
			if panes[cx.pane] == state then
				sftp_session.stop_edits(cx.pane)
				panes[cx.pane] = nil
			end
		end
	end,
	title = function(state: any)
		return F("ui.files.files", { host = if state.args[2] ~= "" then state.args[2] else state.args[4] })
	end,
	model = function(state: any, cx: any)
		local entry, busy = selected(state), state.busy ~= nil
		local shown = visible_entries(state)
		local page = if entry then math.floor((entry.position - 1) / PAGE_SIZE) else 0
		local rows = tern.json.array({})
		local total_bytes = 0
		for _, pair in shown do
			local it = pair.item
			if it.kind == "file" and type(it.size) == "number" and it.size > 0 then
				total_bytes += it.size
			end
		end
		for i = page * PAGE_SIZE + 1, math.min(#shown, (page + 1) * PAGE_SIZE) do
			local pair = shown[i]
			local item = pair.item
			table.insert(rows, {
				id = pair.index, name = item.visName, kind = item.kind,
				link = item.link == true or item.kind == "link",
				hidden = item.isHidden == true,
				target = if item.link_target and item.link_target ~= "" then visible(item.link_target) else nil,
				icon = item.icon, tone = item.tone, mode = item.modeText,
				octal = item.octal,
				modified = item.shortTime or item.timeText,
				size = item.sizeText, sizeNum = item.sizeNum, sizeUnit = item.sizeUnit,
				tail = type(item.size) == "number" and item.size > 524288,
				marked = is_marked(state, item),
			})
		end
		local hidden_cap = (state.total or #state.entries) - #state.entries
		local hidden_dots = #state.entries - #shown
		local empty_msg = if state.filter ~= "" then L("ui.files.noMatch")
			elseif state.loaded then
			(if hidden_dots > 0 then F("ui.files.onlyHidden", { n = hidden_dots })
				else L("ui.files.empty"))
			elseif busy then L("ui.files.connecting")
			else L("ui.files.notLoaded")
		local bookmarks = tern.json.array({})
		for _, path in state.bookmarks do
			table.insert(bookmarks, {
				label = bookmark_label(path),
				sub = if #path <= 28 then visible(path) else "…/" .. bookmark_label(path),
				title = F("ui.files.jump", { path = visible(path) }), active = path == state.path,
			})
		end
		local recent = tern.json.array({})
		for idx, path in (state.recentDirs or {}) do
			if path ~= "/" and path ~= state.homePath and #recent < 6 then
				table.insert(recent, {
					index = idx,
					label = if #path <= 24 then visible(path) else "…/" .. bookmark_label(path),
					title = F("ui.files.jump", { path = visible(path) }),
					active = path == state.path,
				})
			end
		end
		local sel_count, can_download = marked_count(state)
		local progress
		if busy and not state.isSilentFollow then
			local label = if state.busy == "list" then L("sftp.busyList")
				elseif state.busy == "upload" then L("sftp.busyUpload")
				elseif state.busy == "download" then L("sftp.busyDownload")
				elseif state.busy == "preview" then L("sftp.busyPreview")
				elseif state.busy == "edit_get" then L("sftp.busyEditGet")
				elseif state.busy == "edit_put" then L("sftp.busyEditPut")
				elseif state.busy == "chmod" then L("sftp.busyChmod")
				elseif state.busy == "mkdir" then L("sftp.busyMkdir")
				elseif state.busy == "rename" then L("sftp.busyRename")
				elseif state.busy == "choose_dir" then L("ui.files.chooseDestination")
				elseif state.busy == "choose_files" then L("ui.files.chooseFiles")
				elseif state.busy == "choose_upload_dir" then L("ui.files.chooseFolder")
				else L("sftp.busyDelete")
			local batch_tag = if type(state.batchQueue) == "table" and #(state.batchQueue.items or {}) > 0
				then string.format(" [%d/%d]", math.min(state.batchQueue.index, #state.batchQueue.items), #state.batchQueue.items)
				else ""
			local frac: number? = nil
			local short_name = transfer_name(state.pending) or visible(state.pending)
			local short_text = label .. batch_tag .. " " .. short_name
			local progress_text = label .. batch_tag .. " · " .. visible(state.pending)
			local p = state.progress
			if type(p) == "table" and type(p.bytes) == "number" and type(p.total) == "number" then
				local rate_str = if type(p.rate) == "number" and p.rate > 0 then (" · " .. size_label(p.rate) .. "/s") else ""
				if p.total > 0 then
					frac = math.clamp(p.bytes / p.total, 0, 1)
					local pct = math.clamp(math.floor(frac * 100 + 0.5), 0, 100)
					short_text = string.format("%s%s %s · %d%%", label, batch_tag, short_name, pct)
					progress_text = string.format("%s%s · %d%% · %s / %s%s · %s", label, batch_tag, pct, size_label(p.bytes), size_label(p.total), rate_str, visible(state.pending))
				elseif p.bytes > 0 then
					short_text = string.format("%s%s %s · %s", label, batch_tag, short_name, size_label(p.bytes))
					progress_text = string.format("%s%s · %s (%s%s)", label, batch_tag, visible(state.pending), size_label(p.bytes), rate_str)
				end
			end
			progress = { fraction = frac, label = progress_text, shortLabel = short_text }
		end
		local host_name = if state.args[2] ~= "" then state.args[2] else state.args[4]
		local count_text = if hidden_dots > 0 then F("ui.files.hiddenCount", { n = #shown, hidden = hidden_dots })
			else F("ui.files.itemCount", { n = #shown })
		local size_summary = if total_bytes > 0 then (" · " .. size_label(total_bytes)) else ""
		local cols = tonumber(cx.cols) or 80
		local narrow = cols < 84
		local wide = cols >= 100
		local compact = not narrow and not wide
		local places_state = if state.overlayPanel == "places" or state.placesPref == true then "open"
			elseif state.placesPref == false then "closed"
			else "auto"
		local inspector_state = if state.overlayPanel == "inspector" or state.inspectorPref == true then "open"
			elseif state.inspectorPref == false then "closed"
			else "auto"
		local places_open = places_state == "open" or (places_state == "auto" and wide)
		local inspector_open = inspector_state == "open" or (inspector_state == "auto" and wide)
		local inspector = nil
		if entry then
			inspector = {
				id = state.row,
				name = entry.visName or visible(entry.name),
				path = visible(entry.path),
				kind = entry.kind,
				kindLabel = entry_kind_label(entry),
				link = entry.link == true or entry.kind == "link",
				target = if entry.link_target and entry.link_target ~= "" then visible(entry.link_target) else nil,
				icon = entry.icon,
				tone = entry.tone,
				size = entry.sizeText or "—",
				modified = entry.fullTime or entry.timeText or "—",
				modeText = entry.modeText or "",
				modeNum = entry.modeNum or 0,
				octal = entry.octal or "—",
				fullOctal = entry.fullOctal or "0000",
			}
		end
		return {
			locale = tern.i18n.locale(), ready = state.ready, loaded = state.loaded, busy = busy, progress = progress,
			narrow = narrow, compact = compact, wide = wide,
			placesState = places_state, inspectorState = inspector_state,
			placesOpen = places_open, inspectorOpen = inspector_open,
			hostName = visible(host_name),
			rows = rows, selected = state.row, kind = entry and entry.kind, revision = state.listRevision,
			page = page + 1, pages = math.ceil(#shown / PAGE_SIZE), empty = empty_msg,
			emptyHiddenOnly = state.filter == "" and state.loaded and #shown == 0 and hidden_dots > 0,
			limit = if hidden_cap > 0 then F("ui.files.limit", { n = hidden_cap, limit = #state.entries }) else nil,
			selection = count_text .. size_summary,
			selectionWide = count_text .. size_summary .. (if host_name ~= "" then (" · " .. visible(host_name)) else ""),
			atRoot = state.path == "/",
			atHome = state.homePath ~= nil and state.path == state.homePath,
			crumbs = breadcrumbs(state), bookmarks = bookmarks, recent = recent,
			bookmarked = state.loaded and is_bookmarked(state, state.path),
			follow = state.followMode, pinned = state.pinnedPane, sort = state.sortBy, hidden = state.showHidden,
			filter = state.filter, filterFocused = state.filterFocused, filterFocusRev = state.filterFocusRev or 0,
			batch = if sel_count > 0 then F("sftp.batchSelected", { n = sel_count }) else nil,
			canBatchDownload = can_download, allMarked = sel_count > 0 and sel_count == #shown,
			inspector = inspector,
			dialog = dialog_model(state), dialogRevision = state.dialogRevision,
			error = state.error, notice = state.notice,
			labels = {
				cancel = L("sftp.cancel"), filter = L("ui.files.filterShort"), clear = L("sftp.clear"),
				upload = L("sftp.upload"), mkdir = L("sftp.mkdirTitle"),
				download = L("sftp.batchDownload"), delete = L("sftp.batchDelete"),
				selectAll = L("sftp.selectAll"), clearSelection = L("sftp.clearSelection"),
				shortcuts = { L("ui.files.open"), L("ui.files.dockRename"), L("sftp.dockPreview"), L("sftp.dockFilter") },
			},
		}
	end,
	key = function(state: any, key: any, cx: any)
		if state.busy or (state.batchQueue and not state.modal) then
			if key.name == "escape" and not (key.ctrl or key.meta or key.alt) then
				cancel_op(state, cx)
				return true
			end
			return false
		end
		if state.modal then
			if key.name == "escape" then
				cancel_modal(state, cx)
				return true
			elseif key.name == "enter" then submit_modal(state, cx); return true end
			if state.modal == "delete" or state.modal == "batch-delete" or state.modal == "overwrite" or state.modal == "edit-conflict" then return false end
			local text = state.draft
			local length = text_edit.units(text)
			local new_text, new_cursor, handled = text_edit.apply_key(text, state.cursor or length, key)
			if not handled then return false end
			if new_text ~= nil then
				if new_text:find("[\r\n]") or #new_text > draft_limit(state.modal) then return false end
				if new_text ~= text then
					state.draft = new_text
					state.error = ""
				end
			end
			if new_cursor ~= nil then state.cursor = new_cursor end
			return true
		end
		if state.filterOpen and state.filterFocused then
			if key.name == "escape" then close_filter(state, cx); return true
			elseif key.name == "enter" or key.name == "down" or key.name == "up" then
				state.filterFocused = false
				clamp_selection(state)
				return true
			end
			local text = state.filter
			local length = text_edit.units(text)
			local new_text, new_cursor, handled = text_edit.apply_key(text, state.filterCursor or length, key)
			if not handled then return false end
			if new_text ~= nil then
				if new_text:find("[\r\n]") or #new_text > 255 then return false end
				if new_text ~= text then
					state.filter = new_text
					clamp_selection(state)
				end
			end
			if new_cursor ~= nil then state.filterCursor = new_cursor end
			return true
		end
		local shown = visible_entries(state)
		if key.name == "escape" and (state.filterOpen or state.filter ~= "") then
			close_filter(state, cx); return true
		elseif key.name == "escape" and state.overlayPanel ~= nil then
			state.overlayPanel = nil; return true
		elseif key.name == "escape" and marked_count(state) > 0 then
			clear_marks(state); return true
		elseif key.shift and not (key.alt or key.ctrl or key.meta) and (key.name == "up" or key.name == "down") then
			if #shown == 0 then return false end
			local pos = 0
			for i, pair in shown do
				if pair.index == state.row then pos = i; break end
			end
			if pos == 0 then
				state.row = shown[1].index
				toggle_mark(state, shown[1].item, true)
			else
				toggle_mark(state, shown[pos].item, true)
				local target = math.clamp(pos + (if key.name == "up" then -1 else 1), 1, #shown)
				state.row = shown[target].index
				toggle_mark(state, shown[target].item, true)
			end
			return true
		elseif (key.ctrl or key.meta) and not key.alt and key.name == "a" then
			if #shown == 0 then return false end
			act(state, "select-all", nil, cx)
			return true
		elseif ((key.ctrl or key.meta) and key.name == "space") or (not (key.shift or key.ctrl or key.meta or key.alt) and key.name == "t") then
			local cur = selected(state)
			if not cur then return false end
			toggle_mark(state, cur)
			if key.name == "t" then
				for i, pair in shown do
					if pair.index == state.row and i < #shown then
						state.row = shown[i + 1].index
						break
					end
				end
			end
			return true
		elseif not (key.alt or key.ctrl or key.meta) and (key.name == "up" or key.name == "down" or key.name == "home" or key.name == "end") then
			if #shown == 0 then return false end
			if key.name == "home" then state.row = shown[1].index
			elseif key.name == "end" then state.row = shown[#shown].index
			else
				local pos = 0
				for i, pair in shown do
					if pair.index == state.row then pos = i; break end
				end
				local target = if pos == 0 then (if key.name == "up" then #shown else 1)
					else math.clamp(pos + (if key.name == "up" then -1 else 1), 1, #shown)
				state.row = shown[target].index
			end
			return true
		elseif key.name == "enter" then activate_selected(state, cx); return true
		elseif not (key.ctrl or key.meta or key.alt) and key.name == "e" then
			local cur = selected(state)
			if cur and cur.kind == "file" then edit_selected(state, cx); return true end
		elseif key.name == "space" or (not (key.ctrl or key.meta or key.alt) and key.name == "v") then
			local cur = selected(state)
			if cur and cur.kind ~= "directory" then preview_selected(state, cx); return true end
		elseif key.name == "backspace" or (key.alt and key.name == "up") then
			if state.loaded then act(state, "parent", nil, cx); return true end
		elseif key.name == "f5" or ((key.ctrl or key.meta) and key.name == "r") then act(state, "refresh", nil, cx); return true
		elseif key.name == "f2" or (not (key.ctrl or key.meta or key.alt) and key.name == "r") then
			if selected(state) then open_modal(state, "rename", cx); return true end
		elseif not (key.ctrl or key.meta or key.alt) and key.name == "m" then
			local cur = selected(state)
			if cur and cur.kind ~= "link" then open_modal(state, "chmod", cx); return true end
		elseif not (key.ctrl or key.meta or key.alt) and key.name == "b" then
			if state.loaded then act(state, "toggle-bookmark", nil, cx); return true end
		elseif not (key.ctrl or key.meta or key.alt) and (key.name == "f" or key.name == "F") then
			state.lastShiftClick = (key.shift == true or key.name == "F")
			act(state, "follow-terminal", nil, cx); return true
		elseif not (key.ctrl or key.meta or key.alt) and key.name == "n" then
			if state.loaded then open_modal(state, "mkdir", cx); return true end
		elseif (not (key.ctrl or key.meta or key.alt) and key.name == "g") or ((key.ctrl or key.meta) and key.name == "l") then
			open_modal(state, "goto", cx); return true
		elseif not (key.ctrl or key.meta or key.alt) and key.name == "/" then
			open_filter(state, cx); return true
		elseif key.name == "delete" or (not (key.ctrl or key.meta or key.alt) and key.name == "x") then
			if marked_count(state) > 0 then open_modal(state, "batch-delete", cx); return true
			elseif selected(state) then open_modal(state, "delete", cx); return true end
		elseif not (key.ctrl or key.meta or key.alt) and key.name == "i" then
			act(state, "toggle-inspector", nil, cx); return true
		elseif not (key.ctrl or key.meta or key.alt) and key.name == "." then
			state.showHidden = not state.showHidden
			clamp_selection(state); return true
		elseif (key.ctrl or key.meta) and key.name == "u" then act(state, "upload", nil, cx); return true
		elseif (key.ctrl or key.meta) and key.name == "d" then download_selected(state, cx); return true end
		return false
	end,
	event = function(state: any, ev: any, cx: any)
		if type(ev.window) == "string" then
			state.lastWindow = ev.window
		end
		if ev.ev == "shortcut" then
			local chord = ev.value
			files.key(state, {
				name = chord:match("[^+]+$"), shift = chord:sub(1, 6) == "shift+",
				ctrl = chord:sub(1, 5) == "ctrl+" or chord:sub(1, 4) == "cmd+",
				alt = chord:sub(1, 4) == "alt+",
			}, cx)
		elseif ev.key == "query" and not state.modal then
			if ev.ev == "input" and not ev.value:find("[\r\n]") and #ev.value <= 255 then
				state.filter, state.filterCursor = ev.value, text_edit.units(ev.value)
				state.filterOpen = state.filter ~= "" or true
				clamp_selection(state)
			end
			state.filterFocused = ev.ev ~= "blur" and ev.ev ~= "submit"
			if not state.filterFocused and state.filter == "" then
				state.filterOpen = false
			end
		elseif ev.key == "draft" and state.modal and (ev.ev == "input" or ev.ev == "submit") then
			local limit = draft_limit(state.modal)
			if ev.value:find("[\r\n]") or #ev.value > limit then
				state.error = F("ui.files.lineLimit", { limit = limit })
				return
			end
			state.draft, state.cursor, state.error = ev.value, text_edit.units(ev.value), ""
			if ev.ev == "submit" then submit_modal(state, cx) end
		elseif ev.ev == "action" then
			local action = ev.act or ev.key
			if not action then return end
			state.filterFocused = false
			state.lastShiftClick = ev.shift == true or (type(ev.mods) == "table" and ev.mods.shift == true) or ev.value == "shift"
			act(state, action, ev.item or ev.value, cx)
		end
	end,
	save = function(state: any)
		return {
			args = state.args,
			path = state.path,
			raw = state.raw,
			showHidden = state.showHidden,
			sortBy = state.sortBy,
			followMode = state.followMode,
			pinnedPane = state.pinnedPane,
			activeSourcePane = state.activeSourcePane,
			homePath = state.homePath,
			recentDirs = state.recentDirs,
			placesPref = state.placesPref,
			inspectorPref = state.inspectorPref,
		}
	end,
}
tern.block.define("files", files)
transfers.register(size_label)

tern.on("pane_exited", function(ev: any)
	local state = panes[ev.pane]
	if state then stop(state) end
	sftp_session.stop_edits(ev.pane)
	panes[ev.pane] = nil
end)

return {}
