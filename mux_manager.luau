-- Resolve the helper on the machine running SSH. Neither path nor status
-- initiates a download; installation always requires an explicit request.
local release = require("./mux_release")
local diag = require("./diag")
local fs_compat = require("./fs_compat")
local M = {}

local MAX_BYTES = 16 * 1024 * 1024 -- tern.fetch's whole-response limit
local SKIP_KEY = "mux_skipped_version"
local SKIP_DIGEST_KEY = "mux_skipped_digest"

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
local bin_root = tern.plugin.data .. "/bin"
local leaf_dir = if digest then arch .. "-" .. digest else ""
-- Content-addressed by arch+SHA-256 so plugin upgrades reuse an unchanged binary.
local directory = if digest then bin_root .. "/" .. leaf_dir else ""
local target = if digest then directory .. "/tsm-mux.exe" else ""
local bundled = tern.plugin.dir .. "/bin/tsm-mux.exe"

local function exists(path: string): boolean
	if path == "" then return false end
	local ok, found = pcall(tern.fs.exists, path)
	return ok and found
end

local function verified(path: string): boolean
	local ok, bytes = pcall(tern.fs.read, path, MAX_BYTES)
	return ok and type(bytes) == "string" and tern.sha256(bytes) == digest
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

-- Scan legacy versioned directories (<data>/bin/v*/<arch>-<digest>/tsm-mux.exe)
-- written by older releases so upgrades reuse an identical verified binary.
local function find_legacy_installed(): string?
	if not digest or not exists(bin_root) then return nil end
	local ok, entries = pcall(tern.fs.list, bin_root)
	if not ok or type(entries) ~= "table" then return nil end
	for _, entry in entries do
		if type(entry) == "string" and entry:match("^v.+") then
			local candidate = bin_root .. "/" .. entry .. "/" .. leaf_dir .. "/tsm-mux.exe"
			if exists(candidate) and verified(candidate) then
				return candidate
			end
		end
	end
	return nil
end

function M.path(): string?
	if not digest then return nil end
	if cached then
		if exists(cached) then return native end
		cached, native = nil, nil
	end
	if exists(target) and verified(target) then return remember(target) end
	local legacy = find_legacy_installed()
	if legacy then return remember(legacy) end
	if exists(bundled) and verified(bundled) then return remember(bundled) end
	return nil
end

function M.status()
	local installed = M.path() ~= nil
	local skipped = false
	if digest and not installed then
		local ok_d, skipped_digest = pcall(tern.kv.get, SKIP_DIGEST_KEY)
		if ok_d and skipped_digest == digest then
			skipped = true
		else
			local ok_v, version = pcall(tern.kv.get, SKIP_KEY)
			skipped = ok_v and version == release.version
		end
	end
	return {
		arch = arch, version = release.version, available = digest ~= nil,
		installed = installed, skipped = skipped,
	}
end

function M.skip()
	if digest then
		pcall(tern.kv.set, SKIP_DIGEST_KEY, digest)
		pcall(tern.kv.set, SKIP_KEY, release.version)
	end
end

type Done = (boolean, string) -> ()

local function save(bytes: string, done: Done)
	if tern.sha256(bytes) ~= digest then
		diag.log("mux", "install checksum mismatch", arch, "v" .. release.version)
		return done(false, "checksum")
	end
	-- A second VM may have finished installing while the fetch was in flight.
	if M.path() then return done(true, "") end
	-- Tern has no rename primitive. A partial write is never cached or
	-- accepted by another VM: both must verify the final on-disk bytes.
	if not exists(directory) then
		local mk_ok, mk_err = pcall(tern.fs.mkdir, directory)
		if not mk_ok then
			diag.log("mux", "mkdir failed", directory, tostring(mk_err))
			return done(false, "write")
		end
	end
	fs_compat.write(target, bytes, function(w_ok, w_err)
		if not w_ok then
			diag.log("mux", "write failed", target, tostring(w_err))
			return done(false, "write")
		end
		-- Retry briefly if Windows Defender holds a transient share lock
		-- immediately after writing a freshly downloaded executable.
		local attempts = 0
		local function verify_disk()
			attempts += 1
			local r_ok, disk_bytes = pcall(tern.fs.read, target, MAX_BYTES)
			if r_ok and type(disk_bytes) == "string" and tern.sha256(disk_bytes) == digest then
				remember(target)
				diag.log("mux", "installed", arch, "v" .. release.version, target)
				done(true, "")
				return
			end
			local detail = if not r_ok then tostring(disk_bytes) else "digest mismatch"
			if attempts < 4 and tern.timer then
				diag.log("mux", "verify retry", attempts, detail)
				tern.timer(250, verify_disk)
				return
			end
			diag.log("mux", "verify failed", target, detail)
			done(false, "write")
		end
		verify_disk()
	end)
end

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
		if not ok then
			diag.log("mux", "offline read failed", source, tostring(bytes))
			return done(false, "read")
		end
		pending = { done }
		save(bytes, finish)
		return
	end
	if M.path() then return done(true, "") end
	pending = { done }
	local url = "https://github.com/stabey/tern-ssh-manager/releases/download/v" .. release.version
		.. "/tsm-mux-windows-" .. arch .. ".exe"
	local started, start_err = pcall(tern.fetch, url, { timeout_ms = 60000 }, function(response)
		if response.error then
			diag.log("mux", "download error", url, tostring(response.error))
			return finish(false, "download")
		end
		if response.status ~= 200 then
			diag.log("mux", "download http status", url, tostring(response.status))
			return finish(false, "http:" .. tostring(response.status))
		end
		save(response.body, finish)
	end)
	if not started then
		diag.log("mux", "fetch start failed", url, tostring(start_err))
		finish(false, "download")
	end
end

return M
