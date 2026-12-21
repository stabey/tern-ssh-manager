-- Host and window VMs load locales/*.json automatically. PaneUI bundles
-- read their own ui.* subset directly through tern.i18n.t.
local T = tern.i18n.t
local M = { t = T }

-- Tern stores command labels at registration time. Replacing a row by ID
-- updates its title, but submitting its shortcuts again would append binds.
local commands = {}
local function refresh_commands()
	for key, def in commands do
		def.title = T(key)
		tern.command(def)
	end
end

function M.command(key, def)
	if not next(commands) then tern.on("locale", refresh_commands) end
	def.title = T(key)
	tern.command(def)
	def.keys = nil
	commands[key] = def
end

return M
