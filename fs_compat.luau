-- Backwards-compatible wrappers for tern.fs.write and tern.fs.remove.
-- Tern <= 1.0.7 completes them synchronously (returning nil); Tern >= 1.0.8
-- returns an Awaitable<nil> that settles off-thread via :next(fn).
local M = {}

local function is_awaitable(value: any): boolean
	if value == nil then return false end
	local t = type(value)
	if t ~= "userdata" and t ~= "table" then return false end
	local ok, next_fn = pcall(function() return value.next end)
	return ok and type(next_fn) == "function"
end

local function run_fs(fn: any, done: ((boolean, string?) -> ())?, ...: any)
	local ok, res = pcall(fn, ...)
	if not ok then
		if done then done(false, tostring(res)) end
		return
	end
	if is_awaitable(res) then
		if not done then return end
		local attached, attach_err = pcall(function()
			res:next(function(_val: any, err: any)
				if err ~= nil then
					done(false, tostring(err))
				else
					done(true, nil)
				end
			end)
		end)
		if not attached then
			done(false, tostring(attach_err))
		end
		return
	end
	if done then done(true, nil) end
end

function M.write(path: string, data: string, done: ((boolean, string?) -> ())?)
	run_fs(tern.fs.write, done, path, data)
end

function M.remove(path: string, done: ((boolean, string?) -> ())?)
	run_fs(tern.fs.remove, done, path)
end

-- Runs a list of { path, text } writes sequentially and invokes done(ok, err)
-- once every write has settled (or stops on the first failure).
function M.write_all(files: { { path: string, text: string } }, done: (boolean, string?) -> ())
	local index = 1
	local function step()
		local item = files[index]
		if not item then
			done(true, nil)
			return
		end
		index += 1
		M.write(item.path, item.text, function(ok, err)
			if not ok then
				done(false, err)
				return
			end
			step()
		end)
	end
	step()
end

return M
