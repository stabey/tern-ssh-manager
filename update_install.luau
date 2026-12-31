-- Window only. Install a verified release ZIP, never the moving default branch.
local fs_compat = require("./fs_compat")
local M = {}
local repo = "https://github.com/stabey/tern-ssh-manager"
local windows = tern.runtime.os == "windows"
local pendingKey = "plugin_update_pending"
local staging = tern.plugin.data .. "/plugin-update-"
local cli = tern.getenv("TERN_EXE") or "tern"

local function normalized(path)
	path = path:gsub("\\", "/"):gsub("/+$", "")
	return if windows then path:lower() else path
end

local function manifest(dir)
	local text = tern.fs.read(dir .. "/plugin.toml", 65536)
	local id = text:match('\nid%s*=%s*"([^"]+)"')
	if id ~= tern.plugin.id then return nil end
	return text:match('\nversion%s*=%s*"([^"]+)"')
end

M.current = manifest(tern.plugin.dir)

-- Linked packages resolve to their source directory. A directory/ZIP install
-- has no origin, so it must opt in before the first request to GitHub.
function M.source()
	if tern.runtime.os == "ios" then return "unsupported" end
	if not normalized(tern.plugin.dir):match("/plugins/ssh%-manager$") then return "linked" end
	if tern.fs.exists(tern.plugin.dir .. ".path") then return "linked" end
	local file = tern.plugin.dir .. "/.tern-origin.json"
	if not tern.fs.exists(file) then return "local" end
	local ok, origin = pcall(function() return tern.json.decode(tern.fs.read(file, 4096)) end)
	if ok and type(origin) == "table" and (origin.url == repo or origin.url == repo .. ".git")
		and (not origin.path or origin.path == "") then return "official" end
	return "unsupported"
end

function M.asset()
	if windows and tern.fs.exists(tern.plugin.dir .. "/bin/tsm-mux.exe") then
		local arch = require("./mux_manager").arch
		if arch == "amd64" or arch == "arm64" then return "tern-ssh-manager-windows-" .. arch .. ".zip" end
	end
	return "tern-ssh-manager.zip"
end

function M.url(version)
	return repo .. "/releases/tag/v" .. version
end

local function clear(job)
	tern.kv.set(pendingKey, nil)
	if job.id:match("^%x+$") then fs_compat.remove(staging .. job.id) end
end

-- The CLI can outlive its original VM. The newly loaded manifest, not a
-- successful process exit, proves the requested version is now running.
function M.recover()
	local job = tern.kv.get(pendingKey)
	if not job then return nil end
	if job.version == M.current then
		clear(job)
		return "installed"
	end
	if os.time() - job.started > 300 or job.started > os.time() then
		clear(job)
		return "failed"
	end
	return "installing"
end

function M.start(release, done)
	if tern.kv.get(pendingKey) then return done("installing") end
	local version, asset = release.version, M.asset()
	local origin = M.source()
	if origin ~= "official" and origin ~= "local" then return done("unsupported") end
	local id = tern.sha256(tostring(tern.now()) .. ":" .. tostring(os.time())):sub(1, 20)
	local folder = staging .. id
	local zip, source = folder .. "/plugin.zip", folder .. "/source"
	local job = { id = id, version = version, started = os.time() }
	tern.kv.set(pendingKey, job)

	local function finish(key, cx)
		local active = tern.kv.get(pendingKey)
		if not active or active.id ~= id then return end
		clear(job)
		done(key, cx)
	end

	local function process(argv, failure, callback)
		local started = pcall(tern.process.run, argv, { cwd = tern.plugin.data, timeout_ms = 60000 }, function(result, cx)
			if result.status ~= 0 or result.timed_out then return finish(failure, cx) end
			callback(result.stdout, cx)
		end)
		if not started then finish(failure) end
	end

	local function install(_, cx)
		local lock = tern.kv.get(pendingKey)
		if not lock or lock.id ~= id then return end
		local ok, actual = pcall(manifest, source)
		if not ok or actual ~= version then return finish("invalid", cx) end
		local readable, installed = pcall(manifest, tern.plugin.dir)
		if not readable or installed ~= M.current or M.source() ~= origin then return finish("failed", cx) end
		process({ cli, "plugin", "install", source, "--force" }, "failed", function(_, fresh)
			-- Some installations report success before the window watcher reloads.
			local readOK, disk = pcall(manifest, tern.plugin.dir)
			finish(if readOK and disk == version then "reload" else "failed", fresh)
		end)
	end

	local function download(dir, cx)
		if normalized(dir:gsub("[\r\n]+$", "") .. "/ssh-manager") ~= normalized(tern.plugin.dir) then
			return finish("linked", cx)
		end
		local url = repo .. "/releases/download/v" .. version .. "/" .. asset
		local started = pcall(tern.fetch, url, { timeout_ms = 60000 }, function(response, fresh)
			if response.error or response.status ~= 200 then return finish("download", fresh) end
			if tern.sha256(response.body) ~= release.digest then return finish("invalid", fresh) end
			if not pcall(tern.fs.mkdir, source) then return finish("failed", fresh) end
			fs_compat.write(zip, response.body, function(ok)
				if not ok then
					if not pcall(tern.timer, 0, function(live_cx) finish("failed", live_cx) end) then
						finish("failed", nil)
					end
					return
				end
				local active = tern.kv.get(pendingKey)
				if not active or active.id ~= id then return end
				local argv = if windows then { "tar.exe", "-xf", zip, "-C", source }
					else { "unzip", "-q", zip, "-d", source }
				process(argv, "extract", install)
			end)
		end)
		if not started then finish("download", cx) end
	end
	process({ cli, "plugin", "dir" }, "failed", download)
end

return M
