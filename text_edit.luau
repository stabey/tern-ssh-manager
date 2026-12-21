-- Shared UTF-16 <-> UTF-8 editing helpers for native Tern text inputs and editors.
local M = {}

--- Counts UTF-16 code units in a UTF-8 string (supplementary codepoints count as 2).
function M.units(text: string): number
	local count = 0
	for _, cp in utf8.codes(text) do
		count += if cp > 0xFFFF then 2 else 1
	end
	return count
end

--- Resolves a zero-based UTF-16 `offset` to `(byte_index, aligned_unit_offset)`.
function M.byte_at(text: string, offset: number): (number, number)
	local count = 0
	for at, cp in utf8.codes(text) do
		local width = if cp > 0xFFFF then 2 else 1
		if count + width > offset then
			return at, count
		end
		count += width
	end
	return #text + 1, count
end

--- Applies a key press to `text` at `cursor_units`.
--- Returns `(new_text, new_cursor, handled)`; `new_text` is nil when only the cursor moved.
function M.apply_key(text: string, cursor_units: number, key: any, opts: { allow_space: boolean? }?): (string?, number?, boolean)
	if type(key) ~= "table" then
		return nil, nil, false
	end
	local length = M.units(text)
	local at, cursor = M.byte_at(text, math.clamp(cursor_units, 0, length))
	if key.shift and (not key.text or key.text == "") then
		return nil, nil, false
	end
	local mod = key.ctrl or key.meta or key.alt
	if key.name == "left" and not mod then
		local previous = if at > 1 then (utf8.offset(text, -1, at) or 1) else 1
		return nil, M.units(text:sub(1, previous - 1)), true
	elseif key.name == "right" and not mod then
		local next_at = if at <= #text then (utf8.offset(text, 2, at) or (#text + 1)) else (#text + 1)
		return nil, M.units(text:sub(1, next_at - 1)), true
	elseif key.name == "home" then
		local first = 0
		if not (key.ctrl or key.meta) then
			local before = text:sub(1, at - 1)
			local line_start = before:match(".*()\n")
			first = if line_start then M.units(before:sub(1, line_start)) else 0
		end
		return nil, first, true
	elseif key.name == "end" then
		local last = length
		if not (key.ctrl or key.meta) then
			local line_end = text:find("\n", at, true)
			last = if line_end then M.units(text:sub(1, line_end - 1)) else length
		end
		return nil, last, true
	elseif key.name == "backspace" then
		if at == 1 then
			return nil, nil, false
		end
		local first: number = utf8.offset(text, -1, at) or 1
		if key.ctrl or key.alt then
			while first > 1 and text:sub(first, at - 1):match("^%s+$") do
				first = utf8.offset(text, -1, first) or 1
			end
			while first > 1 do
				local previous: number = utf8.offset(text, -1, first) or 1
				if text:sub(previous, first - 1):match("%s") then
					break
				end
				first = previous
			end
		end
		local new_text = text:sub(1, first - 1) .. text:sub(at)
		return new_text, M.units(text:sub(1, first - 1)), true
	elseif key.name == "delete" then
		if at > #text then
			return nil, nil, false
		end
		local last: number = utf8.offset(text, 2, at) or (#text + 1)
		if key.ctrl or key.alt then
			while last <= #text and text:sub(at, last - 1):match("^%s+$") do
				last = utf8.offset(text, 2, last) or (#text + 1)
			end
			while last <= #text do
				local next_at: number = utf8.offset(text, 2, last) or (#text + 1)
				if text:sub(last, next_at - 1):match("%s") then
					break
				end
				last = next_at
			end
		end
		local new_text = text:sub(1, at - 1) .. text:sub(last)
		return new_text, cursor, true
	end
	local allow_space = not opts or opts.allow_space ~= false
	if key.text and key.text ~= "" and not mod then
		if not allow_space and key.text == " " then
			return nil, nil, false
		end
		return text:sub(1, at - 1) .. key.text .. text:sub(at), cursor + M.units(key.text), true
	elseif key.name == "space" and not mod then
		if not allow_space then
			return nil, nil, false
		end
		return text:sub(1, at - 1) .. " " .. text:sub(at), cursor + 1, true
	end
	return nil, nil, false
end

return M
