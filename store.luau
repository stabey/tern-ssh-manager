-- Profile book. Both halves share it through tern.kv.

local T = require("./i18n").t
local M = {}

local COLORS = {
	"",
	"red",
	"orange",
	"yellow",
	"green",
	"teal",
	"blue",
	"purple",
	"pink",
}

local ICONS = {
	"server",
	"terminal",
	"database",
	"shield",
	"globe",
	"code",
	"lock",
	"link",
}

M.colors = COLORS
M.icons = ICONS

-- Labels and hints are resolved by field ID in the current locale at render time.
M.fields = {
	{ id = "name", kind = "text" },
	{ id = "group", kind = "text" },
	{ id = "host", kind = "text" },
	{ id = "port", kind = "port" },
	{ id = "user", kind = "text" },
	{ id = "password", kind = "secret" },
	{ id = "identity", kind = "text" },
	{ id = "proxyJump", kind = "text" },
	{ id = "proxyCommand", kind = "text" },
	{ id = "remoteCommand", kind = "text" },
	{ id = "localForwards", kind = "lines" },
	{ id = "remoteForwards", kind = "lines" },
	{ id = "dynamicForwards", kind = "lines" },
	{ id = "env", kind = "lines" },
	{ id = "keepalive", kind = "port" },
	{ id = "agent", kind = "bool" },
	{ id = "x11", kind = "bool" },
	{ id = "multiplex", kind = "bool" },
	{ id = "useDefaults", kind = "bool" },
	{ id = "acceptNew", kind = "bool" },
	{ id = "color", kind = "color" },
	{ id = "icon", kind = "icon" },
	{ id = "extra", kind = "lines" },
	{ id = "loginSteps", kind = "steps" },
	{ id = "loginTimeout", kind = "port" },
	{ id = "defaultPath", kind = "text" },
	{ id = "osc7Hook", kind = "bool" },
	{ id = "confirmConnect", kind = "bool" },
}

function M.trim(s)
	return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.jump_tokens(profile)
	local out = {}
	for part in string.gmatch(profile.proxyJump or "", "[^,]+") do
		local token = M.trim(part)
		if token ~= "" then
			table.insert(out, token)
		end
	end
	return out
end

local function lines_array(v)
	local out = {}
	if type(v) == "table" then
		for _, item in v do
			if type(item) == "string" and item ~= "" then
				table.insert(out, item)
			end
		end
	end
	return tern.json.array(out)
end

function M.blank()
	return {
		id = "",
		name = "",
		group = "",
		host = "",
		port = 22,
		user = "",
		password = false,
		identity = "",
		proxyJump = "",
		proxyCommand = "",
		remoteCommand = "",
		localForwards = tern.json.array(),
		remoteForwards = tern.json.array(),
		dynamicForwards = tern.json.array(),
		env = tern.json.array(),
		extra = tern.json.array(),
		keepalive = 0,
		agent = false,
		x11 = false,
		multiplex = true,
		useDefaults = false,
		acceptNew = false,
		color = "",
		icon = "",
		loginSteps = tern.json.array(),
		loginTimeout = 30,
		defaultPath = "",
		osc7Hook = false,
		confirmConnect = false,
	}
end

local function login_steps(value)
	local out = {}
	local used = {}
	if type(value) == "table" then
		for _, row in value do
			if type(row) == "table" and type(row.id) == "string" and row.id ~= "" then
				used[row.id] = true
			end
		end
		local seq = 0
		for _, row in value do
			row = if type(row) == "table" then row else {}
			local id = row.id
			if type(id) ~= "string" or id == "" then
				repeat seq += 1 until not used["s" .. tostring(seq)]
				id = "s" .. tostring(seq)
				used[id] = true
			end
			local secret = row.secret == true
			table.insert(out, {
				id = id,
				expect = if type(row.expect) == "string" then row.expect else "",
				send = if secret or type(row.send) ~= "string" then "" else row.send,
				secret = secret,
			})
		end
	end
	return tern.json.array(out)
end

function M.normalize(p)
	if type(p.loginSteps) ~= "table" then
		local steps = {}
		if type(p.loginCommand) == "string" and M.trim(p.loginCommand) ~= "" then
			table.insert(steps, { id = "s1", expect = p.loginPrompt, send = M.trim(p.loginCommand), secret = false })
			if type(p.passwordPrompt) == "string" and M.trim(p.passwordPrompt) ~= "" then
				-- Keep the original credential id; no plaintext or keychain copy is needed.
				table.insert(steps, { id = "login", expect = p.passwordPrompt, send = "", secret = p.loginPassword == true })
			end
		end
		p.loginSteps = steps
	end
	p.loginSteps = login_steps(p.loginSteps)
	p.loginCommand, p.loginPrompt, p.passwordPrompt, p.loginPassword = nil, nil, nil, nil
	local base = M.blank()
	if type(p.id) ~= "string" then
		p.id = ""
	end
	for key, value in base do
		if p[key] == nil then
			p[key] = value
		end
	end
	for _, key in { "name", "group", "host", "user", "identity", "proxyJump", "proxyCommand", "remoteCommand", "color", "icon", "defaultPath" } do
		if type(p[key]) ~= "string" then
			p[key] = ""
		end
	end
	local dp = p.defaultPath
	if type(dp) ~= "string" or dp:find("[\r\n%z]") or #dp > 512 then
		p.defaultPath = ""
	end
	p.port = tonumber(p.port) or 22
	p.keepalive = tonumber(p.keepalive) or 0
	p.loginTimeout = tonumber(p.loginTimeout) or 30
	p.password = p.password == true
	p.agent = p.agent == true
	p.x11 = p.x11 == true
	p.multiplex = p.multiplex == true
	p.useDefaults = p.useDefaults == true
	p.acceptNew = p.acceptNew == true
	p.osc7Hook = p.osc7Hook == true
	p.confirmConnect = p.confirmConnect == true
	local color_ok = false
	for _, color in COLORS do
		if p.color == color then
			color_ok = true
		end
	end
	if not color_ok then
		p.color = ""
	end
	if p.icon ~= "" and not table.find(ICONS, p.icon) then
		p.icon = ""
	end
	p.localForwards = lines_array(p.localForwards)
	p.remoteForwards = lines_array(p.remoteForwards)
	p.dynamicForwards = lines_array(p.dynamicForwards)
	p.env = lines_array(p.env)
	p.extra = lines_array(p.extra)
	return p
end

function M.retag(p)
	M.normalize(p)
	return p
end

-- `raw` is a kv.get("book") result already read in an earlier callback.
function M.load(raw)
	local book = raw
	if book == nil then
		book = tern.kv.get("book")
	end
	local created = false
	if type(book) ~= "table" then
		book = { seq = 0, profiles = tern.json.array(), recent = tern.json.array() }
		created = true
	end
	if type(book.seq) ~= "number" then
		book.seq = 0
	end
	if type(book.profiles) ~= "table" then
		book.profiles = {}
	end
	if type(book.recent) ~= "table" then
		book.recent = {}
	end
	local migrated = created
	local win_migrate = tern.runtime.os == "windows" and book.winMuxMigrated ~= true
	local profiles = {}
	for _, profile in book.profiles do
		if type(profile) == "table" then
			if profile.loginCommand ~= nil or profile.loginPrompt ~= nil or profile.passwordPrompt ~= nil or profile.loginPassword ~= nil then
				migrated = true
			end
			local norm = M.normalize(profile)
			if win_migrate then
				norm.multiplex = true
			end
			table.insert(profiles, norm)
		end
	end
	if win_migrate then
		book.winMuxMigrated = true
		migrated = true
	end
	book.profiles = tern.json.array(profiles)
	local recent = {}
	for _, id in book.recent do
		if type(id) == "string" then
			table.insert(recent, id)
		end
	end
	book.recent = tern.json.array(recent)
	if migrated then
		tern.kv.set("book", book)
	end
	return book
end

function M.save(book)
	book.profiles = tern.json.array(book.profiles or {})
	book.recent = tern.json.array(book.recent or {})
	for _, profile in book.profiles do
		if type(profile) == "table" then
			M.retag(profile)
		end
	end
	tern.kv.set("book", book)
end

function M.profiles(book)
	local out = {}
	for _, profile in book.profiles do
		if type(profile) == "table" then
			table.insert(out, profile)
		end
	end
	return out
end

function M.find(book, id)
	for _, profile in M.profiles(book) do
		if profile.id == id then
			return profile
		end
	end
	return nil
end

function M.lookup(book, token)
	for _, profile in M.profiles(book) do
		if profile.id == token then
			return profile, nil
		end
	end
	local found = nil
	for _, profile in M.profiles(book) do
		if profile.name == token then
			if found then
				return nil, T("ui.form.duplicateName", { name = token })
			end
			found = profile
		end
	end
	return found, nil
end

function M.alloc(book, prefix)
	book.seq = (tonumber(book.seq) or 0) + 1
	M.save(book)
	return prefix .. tostring(book.seq)
end

local function add_profile(book, profile)
	book.seq = (tonumber(book.seq) or 0) + 1
	profile.id = tostring(book.seq)
	M.normalize(profile)
	table.insert(book.profiles, profile)
	M.save(book)
	return profile
end

function M.create(partial)
	local book = M.load()
	local profile = M.blank()
	if type(partial) == "table" then
		for key, value in partial do
			if key ~= "id" then
				profile[key] = value
			end
		end
	end
	return add_profile(book, profile)
end

function M.duplicate(id)
	local book = M.load()
	local profile = M.find(book, id)
	if not profile then
		return nil
	end
	local copy = M.blank()
	for key, value in profile do
		if key ~= "id" then
			if type(value) == "table" then
				local items = {}
				for _, item in value do
					table.insert(items, item)
				end
				copy[key] = tern.json.array(items)
			else
				copy[key] = value
			end
		end
	end
	copy.name = M.trim(profile.name .. T("ui.copySuffix"))
	-- Keychain entries are per profile id. Copies retain prompts but no saved secrets.
	copy.password = false
	copy.loginSteps = login_steps(profile.loginSteps)
	for _, step in copy.loginSteps do
		if step.secret then
			step.secret = false
			step.send = ""
		end
	end
	return add_profile(book, copy).id
end

function M.delete(id)
	local book = M.load()
	local kept = {}
	for _, profile in M.profiles(book) do
		if profile.id ~= id then
			table.insert(kept, profile)
		end
	end
	book.profiles = tern.json.array(kept)
	local recent = {}
	for _, recent_id in book.recent do
		if recent_id ~= id then
			table.insert(recent, recent_id)
		end
	end
	book.recent = tern.json.array(recent)
	M.save(book)
end

function M.move_in_group(id, dir)
	local book = M.load()
	local profile = M.find(book, id)
	if not profile then
		return
	end
	local indexes = {}
	for index, other in book.profiles do
		if type(other) == "table" and other.group == profile.group then
			table.insert(indexes, index)
		end
	end
	local pos = nil
	for index, at in indexes do
		if book.profiles[at].id == id then
			pos = index
		end
	end
	if not pos then
		return
	end
	local swap = pos + dir
	if swap < 1 or swap > #indexes then
		return
	end
	local a = indexes[pos]
	local b = indexes[swap]
	book.profiles[a], book.profiles[b] = book.profiles[b], book.profiles[a]
	M.save(book)
end

function M.reorder_profile(id, target_group, target_index)
	local book = M.load()
	local profile = nil
	local current_idx = nil
	for index, other in book.profiles do
		if type(other) == "table" and other.id == id then
			profile = other
			current_idx = index
			break
		end
	end
	if not profile or not current_idx then
		return false
	end
	local grp = M.trim(target_group or "")
	profile.group = grp
	table.remove(book.profiles, current_idx)
	local group_indices = {}
	for index, other in book.profiles do
		if type(other) == "table" and other.group == grp then
			table.insert(group_indices, index)
		end
	end
	local insert_at = #book.profiles + 1
	if type(target_index) == "number" then
		local pos = math.clamp(math.floor(target_index), 1, #group_indices + 1)
		if pos <= #group_indices then
			insert_at = group_indices[pos]
		elseif #group_indices > 0 then
			insert_at = group_indices[#group_indices] + 1
		end
	elseif #group_indices > 0 then
		insert_at = group_indices[#group_indices] + 1
	end
	table.insert(book.profiles, insert_at, profile)
	M.save(book)
	return true
end

function M.move_profile_relative(id, target_id, side)
	if id == target_id then
		return false
	end
	local book = M.load()
	local profile = nil
	local current_idx = nil
	local anchor = nil
	for index, other in book.profiles do
		if type(other) == "table" then
			if other.id == id then
				profile = other
				current_idx = index
			elseif other.id == target_id then
				anchor = other
			end
		end
	end
	if not profile or not current_idx or not anchor then
		return false
	end
	profile.group = anchor.group
	table.remove(book.profiles, current_idx)
	local anchor_idx = nil
	for index, other in book.profiles do
		if type(other) == "table" and other.id == target_id then
			anchor_idx = index
			break
		end
	end
	if not anchor_idx then
		table.insert(book.profiles, profile)
	else
		local insert_at = if side == "after" then anchor_idx + 1 else anchor_idx
		table.insert(book.profiles, insert_at, profile)
	end
	M.save(book)
	return true
end

function M.remember(id)
	local book = M.load()
	-- Already first: skip the kv.json rewrite (a disk write in a timer).
	if not M.find(book, id) or book.recent[1] == id then
		return
	end
	local recent = { id }
	for _, recent_id in book.recent do
		if recent_id ~= id and #recent < 12 then
			table.insert(recent, recent_id)
		end
	end
	book.recent = tern.json.array(recent)
	M.save(book)
end

function M.recent_profiles(book)
	local out = {}
	for _, id in book.recent do
		local profile = M.find(book, id)
		if profile then
			table.insert(out, profile)
		end
	end
	return out
end

function M.put_ephemeral(profile)
	M.normalize(profile)
	profile.createdAt = os.time()
	local all = tern.kv.get("ephemeral")
	if type(all) ~= "table" then
		all = {}
	end
	all[profile.id] = profile
	tern.kv.set("ephemeral", all)
	return profile
end

function M.prune_ephemerals(keep_ids, max_age_sec)
	local all = tern.kv.get("ephemeral")
	if type(all) ~= "table" then
		return 0
	end
	local limit = if type(max_age_sec) == "number" and max_age_sec >= 0 then max_age_sec else 86400
	local now = os.time()
	local removed = 0
	local drop = {}
	for id, entry in all do
		if not (type(keep_ids) == "table" and keep_ids[id]) then
			if type(entry) ~= "table" or type(entry.createdAt) ~= "number" or (now - entry.createdAt) > limit then
				table.insert(drop, id)
			end
		end
	end
	for _, id in drop do
		all[id] = nil
		removed += 1
	end
	if removed > 0 then
		tern.kv.set("ephemeral", all)
	end
	return removed
end

function M.peek_ephemeral(id)
	local all = tern.kv.get("ephemeral")
	if type(all) ~= "table" or type(all[id]) ~= "table" then
		return nil
	end
	return M.normalize(all[id])
end

function M.drop_ephemeral(id)
	local all = tern.kv.get("ephemeral")
	if type(all) ~= "table" then
		return
	end
	all[id] = nil
	tern.kv.set("ephemeral", all)
end

function M.resolve(id, raw)
	local book = M.load(raw)
	local profile = M.find(book, id)
	if profile then
		return profile, book, false
	end
	profile = M.peek_ephemeral(id)
	if profile then
		return profile, book, true
	end
	return nil, book, false
end

function M.field_by_id(id)
	for _, field in M.fields do
		if field.id == id then
			return field
		end
	end
	return nil
end

function M.field_text(profile, field)
	local value = if type(profile) == "table" then profile[field.id] else nil
	if field.kind == "steps" then
		return login_steps(value)
	end
	if field.kind == "lines" then
		if type(value) ~= "table" then
			return ""
		end
		return table.concat(value, "\n")
	end
	if field.kind == "port" then
		local number = tonumber(value) or 0
		if field.id == "port" and number == 22 then
			return ""
		end
		if number == 0 then
			return ""
		end
		return tostring(number)
	end
	if field.kind == "secret" then
		return ""
	end
	if field.kind == "bool" then
		return if value == true then "yes" else "no"
	end
	if field.kind == "color" then
		return if value == "" then "none" else value
	end
	if field.kind == "icon" then
		return tostring(value or "")
	end
	return tostring(value or "")
end

function M.apply(profile, field, draft)
	if field.kind == "steps" then
		if type(draft) ~= "table" then
			return T("ui.form.orderedRows")
		end
		profile[field.id] = login_steps(draft)
		return nil
	end
	if field.kind == "bool" or field.kind == "color" or field.kind == "secret" then
		return nil
	end
	if field.kind == "icon" then
		local text = M.trim(tostring(draft or ""))
		if text ~= "" and not table.find(ICONS, text) then
			return T("ui.form.invalidField")
		end
		profile[field.id] = text
		return nil
	end
	draft = tostring(draft or "")
	if #draft > 8000 then
		return T("ui.tooLong")
	end
	if draft:find("[\r\n%z]") and field.kind ~= "lines" then
		return T("ui.oneLine")
	end
	if field.kind == "text" then
		local text = M.trim(draft)
		if field.id == "name" and text:find(",") then
			return T("ui.form.comma")
		end
		if field.id == "defaultPath" then
			if #text > 512 then
				return T("ui.form.pathLength")
			end
		end
		profile[field.id] = text
		return nil
	end
	if field.kind == "port" then
		local text = M.trim(draft)
		local fallback = if field.id == "port" then 22 elseif field.id == "loginTimeout" then 30 else 0
		if text == "" then
			profile[field.id] = fallback
			return nil
		end
		if not text:match("^%d+$") then
			return T("ui.form.integer")
		end
		local number = tonumber(text)
		local limit = if field.id == "port" then 65535 elseif field.id == "loginTimeout" then 300 else 86400
		local least = if field.id == "port" or field.id == "loginTimeout" then 1 else 0
		if not number or number < least or number > limit then
			return T("ui.form.range", { min = least, max = limit })
		end
		profile[field.id] = number
		return nil
	end
	local items = {}
	for line in (draft .. "\n"):gmatch("(.-)\n") do
		local text = M.trim(line)
		if text ~= "" then
			table.insert(items, text)
		end
	end
	profile[field.id] = tern.json.array(items)
	return nil
end

function M.toggle(profile, field)
	if field.kind == "bool" then
		profile[field.id] = profile[field.id] ~= true
		return
	end
	if field.kind == "color" then
		local index = 1
		for at, color in COLORS do
			if color == profile.color then
				index = at
			end
		end
		profile.color = COLORS[(index % #COLORS) + 1]
		return
	end
	if field.kind == "icon" then
		if profile.icon == "" or not profile.icon then
			profile.icon = ICONS[1]
			return
		end
		local idx = table.find(ICONS, profile.icon)
		if not idx or idx >= #ICONS then
			profile.icon = ""
		else
			profile.icon = ICONS[idx + 1]
		end
	end
end

function M.resolve_icon(profile)
	if type(profile) ~= "table" then
		return "server"
	end
	if type(profile.icon) == "string" and profile.icon ~= "" and table.find(ICONS, profile.icon) then
		return profile.icon
	end
	if (type(profile.proxyJump) == "string" and M.trim(profile.proxyJump) ~= "")
		or (type(profile.proxyCommand) == "string" and M.trim(profile.proxyCommand) ~= "") then
		return "shield"
	end
	local has_forwards = (type(profile.localForwards) == "table" and #profile.localForwards > 0)
		or (type(profile.remoteForwards) == "table" and #profile.remoteForwards > 0)
		or (type(profile.dynamicForwards) == "table" and #profile.dynamicForwards > 0)
		or (type(profile.forwards) == "table" and #profile.forwards > 0)
		or (type(profile.forwardCount) == "number" and profile.forwardCount > 0)
	if has_forwards then
		return "link"
	end
	return "server"
end

function M.target(profile)
	if type(profile) ~= "table" then
		return ""
	end
	local user = if type(profile.user) == "string" and profile.user ~= "" then profile.user .. "@" else ""
	local host = tostring(profile.host or "")
	if host:find(":", 1, true) and host:sub(1, 1) ~= "[" then
		host = "[" .. host .. "]"
	end
	local port = tonumber(profile.port) or 22
	if port ~= 22 then
		return user .. host .. ":" .. tostring(port)
	end
	return user .. host
end

function M.merge_imported(found)
	local book = M.load()
	local added = 0
	local updated = 0
	for _, incoming in found do
		M.normalize(incoming)
		local existing = nil
		for _, profile in M.profiles(book) do
			if profile.name == incoming.name then
				existing = profile
			end
		end
		if existing then
			for _, key in {
				"host",
				"port",
				"user",
				"identity",
				"proxyJump",
				"proxyCommand",
				"remoteCommand",
				"localForwards",
				"remoteForwards",
				"dynamicForwards",
				"env",
				"keepalive",
				"agent",
				"x11",
				"extra",
			} do
				existing[key] = incoming[key]
			end
			M.normalize(existing)
			updated += 1
		else
			-- Allocate in this same book: reloading it here would drop the
			-- updates made to existing profiles earlier in the loop.
			book.seq = (tonumber(book.seq) or 0) + 1
			incoming.id = tostring(book.seq)
			M.normalize(incoming)
			table.insert(book.profiles, incoming)
			added += 1
		end
	end
	M.save(book)
	return added, updated
end

return M
