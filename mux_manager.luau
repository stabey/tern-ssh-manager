-- Resolve the helper on the machine running SSH. Neither path nor status
-- initiates a download; installation always requires an explicit request.
local release = require("./mux_release")
local M = {}

local MAX_BYTES = 16 * 1024 * 1024 -- tern.fetch's whole-response limit
local SKIP_KEY = "mux_skipped_version"

local function native_arch(): string
	if tern.runtime.os ~= "windows" then return "" end
	-- Under WOW64 the process architecture can differ from the host's.
	local cpu = tern.getenv("PROCESSOR_ARCHITEW6432")
	if not cpu or cpu == "" then cpu = tern.getenv("PROCESSOR_ARCHITECTURE") or "" end
	cpu = cpu:lower()
	if cpu == "amd64" or cpu == "x64" or cpu == "x86_64" then return "amd64" end
	if cpu == "arm64" or cpu == "aarch64" then return "arm64" end
	return ""
end

local arch = native_arch()
M.arch = arch
local digest = release.sha256[arch]
local directory = if digest then tern.plugin.data .. "/bin/v" .. release.version .. "/" .. arch .. "-" .. digest else ""
local target = directory .. "/tsm-mux.exe"
local bundled = tern.plugin.dir .. "/bin/tsm-mux.exe"

local function exists(path: string): boolean
	local ok, found = pcall(tern.fs.exists, path)
	return ok and found
end

local function verified(path: string): boolean
	local ok, bytes = pcall(tern.fs.read, path, MAX_BYTES)
	return ok and tern.sha256(bytes) == digest
end

-- Only cache a successful verification in this VM. Another VM may install
-- the helper after a miss; on reload always verify from disk again.
local cached: string? = nil
local native: string? = nil
local function remember(path: string): string
	cached = path
	native = path:gsub("/", "\\")
	return native
end

function M.path(): string?
	if not digest then return nil end
	if cached then
		if exists(cached) then return native end
		cached, native = nil, nil
	end
	if exists(target) and verified(target) then return remember(target) end
	if exists(bundled) and verified(bundled) then return remember(bundled) end
	return nil
end

function M.status()
	local installed = M.path() ~= nil
	local skipped = false
	if digest and not installed then
		local ok, version = pcall(tern.kv.get, SKIP_KEY)
		skipped = ok and version == release.version
	end
	return {
		arch = arch, version = release.version, available = digest ~= nil,
		installed = installed, skipped = skipped,
	}
end

function M.skip()
	if digest then tern.kv.set(SKIP_KEY, release.version) end
end

local function save(bytes: string): (boolean, string)
	if tern.sha256(bytes) ~= digest then return false, "checksum" end
	-- A second VM may have finished installing while the fetch was in flight.
	if M.path() then return true, "" end
	-- Tern has no rename primitive. A partial write is never cached or
	-- accepted by another VM: both must verify the final on-disk bytes.
	if not exists(directory) and not pcall(tern.fs.mkdir, directory) then return false, "write" end
	if not pcall(tern.fs.write, target, bytes) or not verified(target) then
		return false, "write"
	end
	remember(target)
	return true, ""
end

type Done = (boolean, string) -> ()
local pending: { Done }? = nil

local function finish(ok: boolean, message: string)
	local callbacks = pending
	pending = nil
	if not callbacks then return end
	for _, callback in callbacks do
		local delivered, err = pcall(callback, ok, message)
		if not delivered then tern.log.warn("Mux install callback failed", err) end
	end
end

function M.install(source: string, done: Done)
	if not digest then return done(false, "unsupported") end
	if pending then
		if source ~= "" then return done(false, "busy") end
		table.insert(pending, done)
		return
	end
	if source ~= "" then
		-- Local drive paths only: don't open UNC shares or device namespaces.
		if not source:match("^%a:[/\\]") or source:find("%z") then return done(false, "invalid_path") end
		local ok, bytes = pcall(tern.fs.read, source, MAX_BYTES)
		if not ok then return done(false, "read") end
		return done(save(bytes))
	end
	if M.path() then return done(true, "") end
	pending = { done }
	local url = "https://github.com/stabey/tern-ssh-manager/releases/download/v" .. release.version
		.. "/tsm-mux-windows-" .. arch .. ".exe"
	local started = pcall(tern.fetch, url, { timeout_ms = 60000 }, function(response)
		if response.error then return finish(false, "download") end
		if response.status ~= 200 then return finish(false, "http:" .. tostring(response.status)) end
		finish(save(response.body))
	end)
	if not started then finish(false, "download") end
end

return M
