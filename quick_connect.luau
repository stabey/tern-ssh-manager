-- Window only. Keep the prompt a destination field, not an SSH command line.
local editor = require("./editor")
local ssh = require("./ssh")
local store = require("./store")
local T = require("./i18n").t

local function ipv6(address)
	local ip = address:match("^([^%%]+)%%[%w_.%-]+$") or address
	local tail = ip:match(":([%d.]+)$")
	if tail and tail:find(".", 1, true) then
		if not tail:match("^%d+%.%d+%.%d+%.%d+$") then return false end
		for part in tail:gmatch("%d+") do
			if #part > 3 or (#part > 1 and part:sub(1, 1) == "0") or tonumber(part) > 255 then return false end
		end
		ip = ip:sub(1, -#tail - 1) .. "0:0"
	end
	if ip:find("[^%x:]") or ip:find(":::") or ip:match("^:[^:]") or ip:match("[^:]:$") then return false end
	local _, gaps = ip:gsub("::", "")
	local words = 0
	for word in ip:gmatch("%x+") do
		if #word > 4 then return false end
		words += 1
	end
	return (gaps == 1 and words < 8) or (gaps == 0 and words == 8)
end

local function destination(text)
	-- parse_target also handles pasted URLs with paths for other callers. Never
	-- silently discard a suffix or forward user:password from this prompt.
	local target = store.trim(text):gsub("^ssh://", "")
	if #target > 400 or target:find("[%c%s/\\?#]") then return nil, T("ui.form.destination") end
	local user, host = target:match("^([^@]+)@(.+)$")
	if user and (user:find(":") or user:sub(1, 1) == "-") then return nil, T("ui.form.noPassword") end
	host = host or target
	if host:sub(1, 1) ~= "[" and host:match(":.*:") then
		target = (if user then user .. "@" else "") .. "[" .. host .. "]"
	end
	local spec, err = ssh.parse_target(target)
	if not spec then return nil, err end
	if target:find("[", 1, true) then
		if not ipv6(spec.host) then return nil, T("ui.form.ipv6") end
	elseif spec.host:find("[^%w._%-]") or not spec.host:find("[%w_]") or spec.host:find("..", 1, true) then
		return nil, T("ui.form.hostname")
	end
	return target, nil
end

return function(cx, launch, full_form, rpc_hosts, classify)
	if not cx.prompt then full_form(cx, "quick"); return end
	local host = cx.hosts:current()
	cx:prompt({ placeholder = T("ui.form.targetHint"), icon = "terminal", action = T("ui.connectBtn") }):next(function(text, _err, fresh)
		if not fresh or text == nil then return end
		local current = fresh.hosts:current()
		if (current and current.id) ~= (host and host.id) then
			fresh:toast("error", T("ui.quick"), T("ui.form.hostChanged"))
			return
		end
		local target, err = destination(text)
		if not target then fresh:toast("error", T("ui.quick"), err); return end
		if not host or host.kind == "local" then
			local problem, id = editor.quick_in_store(target, false)
			if problem then fresh:toast("error", T("ui.quick"), problem); return end
			launch(fresh, host, "shell", id, "tab")
			return
		end
		fresh.hosts:send(host.id, { rpc = "remote_quick", target = target, save = false }):next(function(res, reason, done)
			if not done then return end
			local selected = done.hosts:current()
			if type(res) == "table" and res.ok and type(res.id) == "string" then
				rpc_hosts[host.id] = true
				launch(done, host, "shell", res.id, "tab")
			elseif classify(done, host.id, res, reason) == "unsupported" and selected and selected.id == host.id then
				full_form(done, "quick")
			else
				done:toast("error", T("ui.quick"), T("ui.form.prepareFailed"))
			end
		end)
	end)
end
