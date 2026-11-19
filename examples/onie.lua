-- parse an ONIE-style TlvInfo EEPROM (type-length-value records)
-- usage: lua examples/onie.lua [image]

package.path = (arg[0]:match('(.*/)') or './') .. '../?.lua;' .. package.path
local ms = require('memspec')
local str, bytes = ms.str, ms.bytes

local function mac(s)
   return (s:gsub('.', function(c) return ('%02x:'):format(c:byte()) end):sub(1, -2))
end

local spec = ms.region {
   name = 'eeprom',
   endian = 'be',
   str { name = 'magic', 8, expect = 'TlvInfo' },
   ms.u8 { name = 'version' },
   ms.u16 { name = 'total' },                   -- bytes of records that follow
   ms.tlv {
      name = 'tlvs',
      tag = 'u8',
      len = 'u8',
      size = 'total',
      [0x21] = str { name = 'product' },        -- no length: taken from the record
      [0x23] = str { name = 'serial' },
      [0x24] = bytes { name = 'mac', 6, decode = mac },
      [0x2a] = ms.u16 { name = 'num_macs' },
      [0xfe] = ms.u32 { name = 'crc' },
   },
}

local img
if arg[1] then
   img = assert(io.open(arg[1], 'rb')):read('a')
else
   local function rec(tag, v) return string.char(tag, #v) .. v end
   local recs = rec(0x21, 'SW-42') .. rec(0x23, 'SN123') .. rec(0x24, '\0\17\34\51\68\85')
      .. rec(0x2a, '\0\8') .. rec(0x99, '\1\2') .. rec(0xfe, '\222\173\190\239')
   img = 'TlvInfo\0\1' .. string.pack('>I2', #recs) .. recs
end

local ee = ms.new(spec, ms.buffer(img))
ee:pp()
ee:dump()
print(ee.tlvs.serial, ee.tlvs.mac)
