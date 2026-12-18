-- Real Inflate/Deflate for headless mode, via LuaJIT FFI on runtime/zlib1.dll.
-- HeadlessWrapper's stubs return "", which breaks build codes (share codes / pobb.in style).
local ffi = require("ffi")

ffi.cdef[[
typedef unsigned long uLongf;
unsigned long compressBound(unsigned long sourceLen);
int compress2(uint8_t *dest, uLongf *destLen, const uint8_t *source, unsigned long sourceLen, int level);
int uncompress(uint8_t *dest, uLongf *destLen, const uint8_t *source, unsigned long sourceLen);
]]

local zlib = ffi.load(POB_ROOT .. "/runtime/zlib1.dll")
local Z_OK, Z_BUF_ERROR = 0, -5

function Deflate(data)
	local bound = zlib.compressBound(#data)
	local buf = ffi.new("uint8_t[?]", bound)
	local len = ffi.new("uLongf[1]", bound)
	local rc = zlib.compress2(buf, len, data, #data, 9)
	if rc ~= Z_OK then return nil, "compress2 failed: " .. rc end
	return ffi.string(buf, len[0])
end

function Inflate(data)
	local size = math.max(#data * 8, 65536)
	while size < 512 * 1024 * 1024 do
		local buf = ffi.new("uint8_t[?]", size)
		local len = ffi.new("uLongf[1]", size)
		local rc = zlib.uncompress(buf, len, data, #data)
		if rc == Z_OK then
			return ffi.string(buf, len[0])
		elseif rc ~= Z_BUF_ERROR then
			return nil, "uncompress failed: " .. rc
		end
		size = size * 4
	end
	return nil, "inflated data too large"
end
