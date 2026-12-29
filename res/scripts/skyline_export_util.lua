-- Utility helpers for Skyline Map Exporter (.tpf2map)
-- Pure Lua 5.2 (no external libraries or bit32 required):
-- map boundary probing, JSON serialization, Int16 little-endian + Base64 encoding.

local util = {}

----------------------------------------------------------------------
-- Map boundary discovery (probe valid terrain coordinates outward)
----------------------------------------------------------------------
function util.discoverMapBoundary()
	local bx, by = 0, 0
	local v = api.type.Vec2f.new(0, 0)
	for i = 0, 50000, 10 do
		v.x = i; v.y = 0
		if not api.engine.terrain.isValidCoordinate(v) then
			bx = i - 10
			break
		end
	end
	for i = 0, 50000, 10 do
		v.x = 0; v.y = i
		if not api.engine.terrain.isValidCoordinate(v) then
			by = i - 10
			break
		end
	end
	if bx < 256 then bx = 2048 end
	if by < 256 then by = 2048 end
	-- Snap to TF2 terrain half-tile (128 m) so e.g. 4090 -> exact 4096
	bx = math.floor((bx + 64) / 128) * 128
	by = math.floor((by + 64) / 128) * 128
	return bx, by
end

----------------------------------------------------------------------
-- Compact number formatting (trim trailing zeros, guard NaN/Inf)
----------------------------------------------------------------------
function util.num(n, decimals)
	if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
		return "0"
	end
	local fmt = decimals and ("%." .. tostring(decimals) .. "f") or "%.2f"
	local s = string.format(fmt, n)
	s = s:gsub("%.?0+$", "")
	if s == "" or s == "-0" then s = "0" end
	return s
end

----------------------------------------------------------------------
-- JSON string escaping
----------------------------------------------------------------------
local ESC = {
	['"'] = '\\"',
	['\\'] = '\\\\',
	['\b'] = '\\b',
	['\f'] = '\\f',
	['\n'] = '\\n',
	['\r'] = '\\r',
	['\t'] = '\\t',
}
function util.jsonStr(s)
	if s == nil then return '""' end
	s = tostring(s)
	s = s:gsub('[%z\1-\31\\"]', function(c)
		return ESC[c] or string.format("\\u%04x", string.byte(c))
	end)
	return '"' .. s .. '"'
end

----------------------------------------------------------------------
-- Pure Lua Base64 encoder (works on arbitrary binary strings)
----------------------------------------------------------------------
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_LUT = {}
for i = 1, 64 do B64_LUT[i - 1] = B64:sub(i, i) end

function util.base64(bytes)
	local len = #bytes
	local out = {}
	local n = 0
	local i = 1
	while i <= len do
		local a = string.byte(bytes, i) or 0
		local b = string.byte(bytes, i + 1)
		local c = string.byte(bytes, i + 2)
		local bVal = b or 0
		local cVal = c or 0
		local triple = a * 65536 + bVal * 256 + cVal
		local c1 = math.floor(triple / 262144) % 64
		local c2 = math.floor(triple / 4096) % 64
		local c3 = math.floor(triple / 64) % 64
		local c4 = triple % 64
		n = n + 1
		out[n] = B64_LUT[c1] .. B64_LUT[c2] .. (b and B64_LUT[c3] or "=") .. (c and B64_LUT[c4] or "=")
		i = i + 3
	end
	return table.concat(out)
end

----------------------------------------------------------------------
-- Pack an array of numbers into little-endian signed Int16 bytes,
-- scaled by `scale` (default 10 = 0.1 m precision), then Base64 encode.
----------------------------------------------------------------------
function util.encodeInt16B64(values, scale)
	scale = scale or 10
	local chunks = {}
	local buf = {}
	local bi = 0
	local char = string.char
	local floor = math.floor
	for i = 1, #values do
		local v = values[i]
		if type(v) ~= "number" or v ~= v then v = 0 end
		local q = floor(v * scale + 0.5)
		if q < -32768 then q = -32768 elseif q > 32767 then q = 32767 end
		if q < 0 then q = q + 65536 end
		local lo = q % 256
		local hi = floor(q / 256) % 256
		bi = bi + 1
		buf[bi] = char(lo, hi)
		if bi >= 4096 then
			chunks[#chunks + 1] = table.concat(buf)
			buf = {}
			bi = 0
		end
	end
	if bi > 0 then chunks[#chunks + 1] = table.concat(buf) end
	return util.base64(table.concat(chunks))
end

return util
