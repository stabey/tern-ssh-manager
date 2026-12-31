-- Host and window VMs load locales/*.json automatically. PaneUI bundles
-- read their own ui.* subset directly through tern.i18n.t.
local T = tern.i18n.t
local M = { t = T }

-- Tern stores command labels and descriptions at registration time. Replacing a
-- row by ID updates its title, description and default keys.
local commands = {}

local function apply_command(entry)
	local def = entry.def
	def.title = T(entry.titleKey)
	if entry.descriptionKey then
		def.description = T(entry.descriptionKey)
	end
	tern.command(def)
end

local function refresh_commands()
	for _, entry in commands do
		apply_command(entry)
	end
end

function M.command(key: string, def: { [string]: any }, descriptionKey: string?)
	if not next(commands) then tern.on("locale", refresh_commands) end
	local desc_key = descriptionKey or def.descriptionKey
	def.descriptionKey = nil
	local entry = {
		titleKey = key,
		descriptionKey = if type(desc_key) == "string" and desc_key ~= "" then desc_key else nil,
		def = def,
	}
	apply_command(entry)
	commands[def.id] = entry
end

return M
