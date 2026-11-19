-- parse and modify an EEPROM image with a versioned layout
-- usage: lua examples/eeprom.lua [image]

package.path = (arg[0]:match('(.*/)') or './') .. '../?.lua;' .. package.path
local ms = require('memspec')

local function mac(s)
   return (s:gsub('.', function(c) return ('%02x:'):format(c:byte()) end):sub(1, -2))
end

local spec = ms.region 'board_info' { endian = 'be',
   ms.str 'magic' { 4, expect = 'BRD1' },
   ms.u16 'version',
   ms.switch 'data' { on = 'version',
      [1] = ms.region 'v1' { ms.str 'serial' { 8 } },
      [2] = ms.region 'v2' { ms.str 'serial' { 16 }, ms.bytes 'mac' { 6, decode = mac } },
   },
   ms.u32 'crc',
}

local img
if arg[1] then
   img = assert(io.open(arg[1], 'rb')):read('a')
else
   img = 'BRD1' .. string.pack('>I2', 2) .. string.pack('c16', 'SN-0042')
      .. '\0\17\34\51\68\85' .. string.pack('>I4', 0)
end

local be = ms.buffer(img)
local ee = ms.new(spec, be)
ee:pp()
ee:dump()
local t = ee:tolua()
print(t.data.serial, t.data.mac)
ee.data.serial = 'SN-0043'
ee:dump()
-- be:tostring() is the modified image
