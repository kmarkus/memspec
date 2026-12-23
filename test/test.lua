-- memspec tests (luaunit)
-- usage: lua test/test.lua [luaunit options]
--        LUA_CPATH=<devmem-builddir>/?.so lua test/test.lua  (+ devmem tests)

package.path = (arg[0]:match('(.*/)') or './') .. '../?.lua;' .. package.path
local lu = require('luaunit')
local ms = require('memspec')
local region, bits, str, bytes = ms.region, ms.bits, ms.str, ms.bytes
local u8, u16, u32, u64 = ms.u8, ms.u16, ms.u32, ms.u64
local s8, s16, s32, s64, f32, f64 = ms.s8, ms.s16, ms.s32, ms.s64, ms.f32, ms.f64

local function zeros(n) return string.rep('\0', n) end
local function buf(s) return ms.buffer(s, 'le') end

-- buffer backend that logs accesses as "r@off" / "w@off=val"
local function logged(s)
   local be = buf(s)
   local l = { log = {}, be = be }
   function l:read(off, w)
      self.log[#self.log + 1] = ('r@%x'):format(off)
      return be:read(off, w)
   end
   function l:write(off, w, v)
      self.log[#self.log + 1] = ('w@%x=%x'):format(off, v & ((1 << (w * 8)) - 1))
      return be:write(off, w, v)
   end
   function l:reads(off)
      local n = 0
      for _, e in ipairs(self.log) do if e == ('r@%x'):format(off) then n = n + 1 end end
      return n
   end
   function l:clear() self.log = {} end
   return l
end

local CC = io.popen('command -v cc'):read('l')

local function compile(src)
   local base = os.tmpname()
   local f = assert(io.open(base .. '.c', 'w'))
   f:write('#include <stdint.h>\n#include <stddef.h>\n', src)
   f:close()
   local log = base .. '.log'
   local ok = os.execute(('cc -std=c11 -Wall -Werror -o %s %s.c >%s 2>&1 && %s')
			 :format(base, base, log, base))
   local msg = io.open(log):read('a')
   os.remove(base .. '.c'); os.remove(base); os.remove(log)
   return ok, msg
end

-- one object over a fresh buffer
local function obj(spec, s) local be = buf(s); return ms.new(spec, be), be end

local function uart_t(name, p)
   return region {
      name = name,
      count = p.count,
      stride = 0x100,
      u32 { name = 'rbr', access = 'ro', precious = true },
      u32 {
	 name = 'ier',
	 bits { name = 'erbfi', 0 },
	 bits { name = 'mode', 5, 4, enum = { [0] = 'off', 'irq', 'dma' } },
      },
      u32 {
	 name = 'lsr',
	 at = 0x14,
	 access = 'ro',
	 bits { name = 'dr', 0 },
	 bits { name = 'oe', 1, precious = true },
      },
      u32 { name = 'thr', access = 'wo' },
      u32 { name = 'rsv', reserved = true },
   }
end

local function soc_spec()
   return region {
      name = 'soc',
      uart_t('uart', { count = 4 }),
      u32 {
	 name = 'cfg',
	 at = 0x400,
	 volatile = false,
	 bits { name = 'en', 0 },
	 bits { name = 'div', 8, 15 },
	 bits { name = 'id', 16, 23, access = 'ro' },
	 bits { name = 'pad', 24, 31, reserved = true },
      },
      u16 { name = 'ver', endian = 'be' },
      s16 { name = 'temp' },
   }
end

-- soc memory: uart[1] ier=0x21 lsr=0x3 rbr=0x41, cfg=0x00420a01,
-- ver=0x0102 (be), temp=-10
local function soc_mem()
   local be = buf(zeros(0x408))
   be:write(0x104, 4, 0x21)
   be:write(0x114, 4, 0x3)
   be:write(0x100, 4, 0x41)
   be:write(0x400, 4, 0x00420a01)
   be:write(0x404, 2, 0x0201)
   be:write(0x406, 2, 0xfff6)
   return be:tostring()
end

------------------------------------------------------------------------
TestSpec = {}

function TestSpec:test_unit_widths()
   for typ, w in pairs({ u8 = 1, u16 = 2, u32 = 4, u64 = 8, s8 = 1, s16 = 2,
			 s32 = 4, s64 = 8, f32 = 4, f64 = 8 }) do
      local n = ms[typ] { name = 'x' }
      lu.assertEquals(n.width, w, typ)
      lu.assertEquals(n.size, w, typ)
      lu.assertEquals(n.type, typ)
   end
   lu.assertEquals(str { name = 's', 7 }.size, 7)
   lu.assertEquals(bytes { name = 'b', 3 }.size, 3)
end

function TestSpec:test_name()
   local r = region { name = 'r', u8 { name = 'a' }, u16 { name = 'b' } }
   lu.assertEquals(r.byname.b.off, 1)
   lu.assertEquals(r.size, 3)
   lu.assertEquals(r.name, 'r')
   lu.assertNil(r.byname.name)	-- name is not a field
   lu.assertEquals(region { name = 'r', str { name = 'name', 4 } }.byname.name.off, 0)
end

function TestSpec:test_sequential_layout_and_at()
   local r = region { name = 'r', u8 { name = 'a' }, u32 { name = 'b' }, u16 { name = 'c', at = 0x10 }, u8 { name = 'd' } }
   lu.assertEquals(r.byname.a.off, 0)
   lu.assertEquals(r.byname.b.off, 1)	-- no implicit alignment
   lu.assertEquals(r.byname.c.off, 0x10)
   lu.assertEquals(r.byname.d.off, 0x12)
   lu.assertEquals(r.size, 0x13)
end

function TestSpec:test_explicit_size()
   lu.assertEquals(region { name = 'r', size = 0x20, u32 { name = 'a' } }.size, 0x20)
   lu.assertErrorMsgContains('size 0x2 < content 0x4', function()
      return region { name = 'r', size = 2, u32 { name = 'a' } } end)
end

function TestSpec:test_arrays()
   local a = u32 { name = 'a', count = 4 }
   lu.assertEquals(a.stride, 4)
   lu.assertEquals(a.span, 16)
   local b = u32 { name = 'b', count = 3, stride = 0x10 }
   lu.assertEquals(b.span, 0x24)
   local r = region { name = 'r', b, u8 { name = 'c' } }
   lu.assertEquals(r.byname.c.off, 0x24)
   lu.assertErrorMsgContains('stride 0x2 < size 0x4', function() return u32 { name = 'x', count = 2, stride = 2 } end)
   lu.assertErrorMsgContains('stride without count', function() return u32 { name = 'x', stride = 8 } end)
   lu.assertErrorMsgContains('count must be', function() return u32 { name = 'x', count = 0 } end)
   lu.assertErrorMsgContains('count must be', function() return u32 { name = 'x', count = 1.5 } end)
end

function TestSpec:test_bits()
   local r = u32 { name = 'r', bits { name = 'a', 3 }, bits { name = 'b', 7, 4 }, bits { name = 'c', 8, 31 } }
   lu.assertEquals({ r.byname.a.lo, r.byname.a.hi, r.byname.a.nbits }, { 3, 3, 1 })
   lu.assertEquals({ r.byname.b.lo, r.byname.b.hi }, { 4, 7 })
   lu.assertEquals(r.byname.c.nbits, 24)
   lu.assertEquals(u64 { name = 'q', bits { name = 'top', 63 } }.byname.top.lo, 63)
end

function TestSpec:test_precious_bit_marks_register()
   lu.assertTrue(u32 { name = 'r', bits { name = 'a', 0, precious = true } }._bprecious)
   lu.assertNil(u32 { name = 'r', bits { name = 'a', 0 } }._bprecious)
end

function TestSpec:test_enum_reverse()
   local b = bits { name = 'm', 0, 1, enum = { [0] = 'off', 'on' } }
   lu.assertEquals(b._rev, { off = 0, on = 1 })
end

function TestSpec:test_errors()
   local cases = {
      { "unknown attribute 'acess'", function() return u32 { name = 'x', acess = 'ro' } end },
      { "unknown attribute 'enum'", function() return region { name = 'x', enum = {} } end },
      { "unknown attribute 'size'", function() return u32 { name = 'x', size = 4 } end },
      { "unknown attribute 'at'", function() return bits { name = 'x', 0, at = 1 } end },
      { "unknown attribute 'volatile'", function() return bits { name = 'x', 0, volatile = false } end },
      { 'access must be', function() return u8 { name = 'x', access = 'r' } end },
      { 'endian must be le, be or native', function() return u8 { name = 'x', endian = 'big' } end },
      { "invalid field name '1x'", function() return u8 { name = '1x' } end },
      { "invalid field name 'a.b'", function() return u8 { name = 'a.b' } end },
      { "invalid field name '5'", function() return u8 { name = 5 } end },
      { 'expected a table with a name', function() return u8(5) end },
      { 'expected a table with a name', function() return u8() end },
      { 'missing name', function() return u8 { access = 'ro' } end },
      { 'missing name', function() return region { u8 { name = 'a' } } end },
      { 'missing name', function() return bits { 0 } end },
      { 'missing name', function() return ms.switch { on = 'x', [1] = u8 { name = 'a' } } end },
      { 'missing name', function() return ms.tlv { tag = 'u8', len = 'u8', size = 1 } end },
      { 'not a memspec node', function() return region { name = 'r', u8 } end },
      { 'overlaps another bitfield', function() return u32 { name = 'x', bits { name = 'a', 0, 3 }, bits { name = 'b', 3 } } end },
      { 'bit 8 beyond u8', function() return u8 { name = 'x', bits { name = 'a', 8 } } end },
      { 'bits on a float', function() return f32 { name = 'x', bits { name = 'a', 0 } } end },
      { 'expected {lo [, hi]}', function() return bits { name = 'a' } end },
      { 'expected {lo [, hi]}', function() return bits { name = 'a', -1 } end },
      { 'r.s: needs a length outside of a tlv', function() return region { name = 'r', str { name = 's' } } end },
      { 'r.s: needs a length outside of a tlv', function() return region { name = 'r', str { name = 's' } } end },
      { 'expected {length}', function() return bytes { name = 'b', 0 } end },
      { 'overlaps previous', function() return region { name = 'r', u32 { name = 'a' }, u32 { name = 'b', at = 2 } } end },
      { "duplicate field 'a'", function() return region { name = 'r', u32 { name = 'a' }, u8 { name = 'a' } } end },
      { "duplicate field 'a'", function() return u32 { name = 'r', bits { name = 'a', 0 }, bits { name = 'a', 1 } } end },
      { 'bits outside a register need a width', function() return region { name = 'r', bits { name = 'a', 0 } } end },
      { 'only bits allowed', function() return u32 { name = 'r', u8 { name = 'a' } } end },
      { 'not a memspec node', function() return region { name = 'r', {} } end },
   }
   for _, c in ipairs(cases) do lu.assertErrorMsgContains(c[1], c[2]) end
end

function TestSpec:test_attribute_values()
   local cases = {
      { "at must be a non-negative integer, got 0x10", function() return u8 { name = 'x', at = '0x10' } end },
      { 'at must be a non-negative integer, got -1', function() return u8 { name = 'x', at = -1 } end },
      { 'at must be a non-negative integer, got 1.5', function() return u8 { name = 'x', at = 1.5 } end },
      { 'size must be a non-negative integer', function() return region { name = 'r', size = 'big' } end },
      { 'stride must be a non-negative integer', function() return u8 { name = 'x', count = 2, stride = true } end },
      { 'reset must be an integer', function() return u8 { name = 'x', reset = '0' } end },
      { 'volatile must be a boolean, got no', function() return u8 { name = 'x', volatile = 'no' } end },
      { 'precious must be a boolean, got 1', function() return u8 { name = 'x', precious = 1 } end },
      { 'reserved must be a boolean', function() return bits { name = 'x', 0, reserved = 'yes' } end },
      { 'doc must be a string', function() return u8 { name = 'x', doc = 5 } end },
      { 'enum must be a table', function() return u8 { name = 'x', enum = 'a' } end },
      { 'enum must map integers to strings', function() return u8 { name = 'x', enum = { a = 1 } } end },
      { 'enum must map integers to strings', function() return u8 { name = 'x', enum = { [0] = 5 } } end },
      { "duplicate enum name 'on'", function() return u8 { name = 'x', enum = { [0] = 'on', 'on' } } end },
      { 'decode must be a function', function() return u8 { name = 'x', decode = 'tostring' } end },
      { 'encode must be a function', function() return bits { name = 'x', 0, encode = {} } end },
      { 'access must be ro, rw or wo, got r', function() return u8 { name = 'x', access = 'r' } end },
   }
   for _, c in ipairs(cases) do lu.assertErrorMsgContains(c[1], c[2]) end
end

function TestSpec:test_positional_values()
   local cases = {
      { 'expected at most 2 positional values, got 3', function() return bits { name = 'a', 0, 3, 5 } end },
      { 'expected at most 1 positional values, got 2', function() return str { name = 's', 4, 8 } end },
      { 'expected at most 1 positional values', function() return bytes { name = 'b', 4, u8 { name = 'x' } } end },
      { 'positional values must not have holes', function() return bits { name = 'a', [1] = 0, [3] = 2 } end },
      { 'positional values must not have holes', function() return region { name = 'r', u8 { name = 'a' }, [5] = u8 { name = 'b' } } end },
      { 'positional values must not have holes', function() return u32 { name = 'r', [2] = bits { name = 'a', 0 } } end },
      { 'positional values must not have holes', function() return region { name = 'r', [1.5] = u8 { name = 'a' } } end },
      { 'empty region without size', function() return region { name = 'r' } end },
   }
   for _, c in ipairs(cases) do lu.assertErrorMsgContains(c[1], c[2]) end
   lu.assertEquals(region { name = 'r', size = 4 }.size, 4)
end

function TestSpec:test_method_names_reserved()
   for _, m in ipairs({ 'tolua', 'fromlua', 'dump', 'pp', 'cstruct', 'fields',
			'lookup', 'refresh', 'verify' }) do
      lu.assertErrorMsgContains('clashes with a method', function() return u8 { name = m } end)
      lu.assertErrorMsgContains('clashes with a method', function() return bits { name = m, 0 } end)
   end
end


function TestSpec:test_top_level_varlen()
   lu.assertErrorMsgContains('s: needs a length outside of a tlv',
			     function() return ms.new(str { name = 's' }, buf(zeros(4))) end)
end

------------------------------------------------------------------------
TestRead = {}

function TestRead:test_unsigned_le()
   local o = obj(region { name = 'r', u8 { name = 'a' }, u16 { name = 'b' }, u32 { name = 'c' }, u64 { name = 'd' } },
		 '\xab' .. string.pack('<I2I4i8', 0xbeef, 0xdeadbeef, -2))
   lu.assertEquals(o.a, 0xab)
   lu.assertEquals(o.b, 0xbeef)
   lu.assertEquals(o.c, 0xdeadbeef)
   lu.assertEquals(o.d, -2)	-- u64 with bit 63 set wraps in a Lua integer
end

function TestRead:test_big_endian()
   local o = obj(region { name = 'r', endian = 'be', u16 { name = 'a' }, u32 { name = 'b' }, u64 { name = 'c' }, u8 { name = 'd' } },
		 string.pack('>I2I4I8B', 0x0102, 0x01020304, 0x0102030405060708, 7))
   lu.assertEquals(o.a, 0x0102)
   lu.assertEquals(o.b, 0x01020304)
   lu.assertEquals(o.c, 0x0102030405060708)
   lu.assertEquals(o.d, 7)
end

function TestRead:test_endian_override()
   local o = obj(region { name = 'r', endian = 'be', u16 { name = 'a', endian = 'le' } }, '\1\2')
   lu.assertEquals(o.a, 0x0201)
end

function TestRead:test_signed()
   local o = obj(region { name = 'r', s8 { name = 'a' }, s16 { name = 'b' }, s32 { name = 'c' }, s64 { name = 'd' }, s8 { name = 'e' } },
		 string.pack('<i1i2i4i8i1', -1, -300, -70000, math.mininteger, 127))
   lu.assertEquals(o.a, -1)
   lu.assertEquals(o.b, -300)
   lu.assertEquals(o.c, -70000)
   lu.assertEquals(o.d, math.mininteger)
   lu.assertEquals(o.e, 127)
end

function TestRead:test_float()
   local o = obj(region { name = 'r', f32 { name = 'a' }, f64 { name = 'b' }, f32 { name = 'c', endian = 'be' } },
		 string.pack('<f<d>f', 1.5, -2.25, 3.0))
   lu.assertEquals(o.a, 1.5)
   lu.assertEquals(o.b, -2.25)
   lu.assertEquals(o.c, 3.0)
end

function TestRead:test_str_bytes()
   local o = obj(region { name = 'r', str { name = 'a', 6 }, str { name = 'b', 3 }, bytes { name = 'c', 3 } },
		 'ab\0cd\0' .. 'xyz' .. '\0\1\255')
   lu.assertEquals(o.a, 'ab')	-- cut at the first NUL
   lu.assertEquals(o.b, 'xyz')
   lu.assertEquals(o.c, '\0\1\255')
end

function TestRead:test_bits_and_enum()
   local o = obj(u32 {
      name = 'r',
      bits { name = 'a', 0 },
      bits { name = 'm', 4, 5, enum = { [0] = 'off', 'irq' } },
      bits { name = 'top', 24, 31 },
   }, string.pack('<I4', 0xa5000031))
   lu.assertEquals(o.a, 1)
   lu.assertEquals(o.m, 3)	-- not in enum: number
   lu.assertEquals(o.top, 0xa5)
   lu.assertEquals(o(), 0xa5000031)
end

function TestRead:test_u64_high_bits()
   local o = obj(u64 { name = 'r', bits { name = 'hi', 60, 63 }, bits { name = 'lo', 0, 3 } }, string.pack('<i8', -1))
   lu.assertEquals(o.hi, 0xf)
   lu.assertEquals(o.lo, 0xf)
end

function TestRead:test_decode()
   local o = obj(region {
      name = 'r',
      u16 { name = 'mv', decode = function(v) return v / 1000 end },
      u32 { name = 'r', bits { name = 'x', 0, 7, decode = function(v) return v * 2 end } },
   }, string.pack('<I2I4', 1500, 21))
   lu.assertEquals(o.mv, 1.5)
   lu.assertEquals(o.r.x, 42)
end

function TestRead:test_arrays()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertEquals(#soc.uart, 4)
   lu.assertEquals(soc.uart[1].ier.mode, 'dma')
   lu.assertEquals(soc.uart[0].ier.mode, 'off')
   lu.assertErrorMsgContains('index 4 out of range [0, 4)', function() return soc.uart[4] end)
   lu.assertErrorMsgContains('index -1 out of range', function() return soc.uart[-1] end)
   lu.assertErrorMsgContains('index 1.5 out of range', function() return soc.uart[1.5] end)
   lu.assertErrorMsgContains('index x out of range', function() return soc.uart.x end)
end

function TestRead:test_scalar_array()
   local o = obj(region { name = 'r', u16 { name = 'v', count = 3, stride = 4 } },
		 string.pack('<I4I4I2', 1, 2, 3))
   lu.assertEquals(#o.v, 3)
   lu.assertEquals({ o.v[0], o.v[1], o.v[2] }, { 1, 2, 3 })
end

function TestRead:test_top_level_array_and_base()
   local o = ms.new(u32 { name = 'r', count = 2, bits { name = 'a', 0, 7 } },
		    buf(string.pack('<I4I4I4', 9, 7, 5)), 4)
   lu.assertEquals(#o, 2)
   lu.assertEquals(o[0].a, 7)
   lu.assertEquals(o[1].a, 5)
end

function TestRead:test_values()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertEquals(soc.uart[1].ier.erbfi, 1)
   lu.assertEquals(soc.uart[1].ier(), 0x21)
   lu.assertEquals(soc.cfg.div, 10)
   lu.assertEquals(soc.cfg.id, 0x42)
   lu.assertEquals(soc.ver, 0x0102)
   lu.assertEquals(soc.temp, -10)
end

function TestRead:test_precious_explicit_read()
   local be = logged(soc_mem())
   local soc = ms.new(soc_spec(), be)
   lu.assertEquals(soc.uart[1].rbr, 0x41)
   lu.assertEquals(soc.uart[1].lsr.oe, 1)
   lu.assertEquals(be:reads(0x100), 1)
end

function TestRead:test_errors()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertErrorMsgContains("soc: no field 'nope'", function() return soc.nope end)
   lu.assertErrorMsgContains("soc.uart[1].ier: no field 'x'", function() return soc.uart[1].ier.x end)
   lu.assertErrorMsgContains('soc.uart[0].thr: write-only', function() return soc.uart[0].thr end)
   lu.assertErrorMsgContains('not a register', function() return soc.uart[0]() end)
   lu.assertErrorMsgContains('not a register', function() return soc.uart() end)
   local o = obj(u32 { name = 'r', bits { name = 'w', 0, access = 'wo' } }, zeros(4))
   lu.assertErrorMsgContains('r.w: write-only', function() return o.w end)
   local b = obj(region { name = 'r', u32 { name = 'a' }, u32 { name = 'b' } }, zeros(4))
   lu.assertErrorMsgContains('out of range', function() return b.b end)
end

function TestRead:test_lookup()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertEquals(soc:lookup('uart[1].ier.mode'), 'dma')
   lu.assertEquals(soc:lookup('.uart[1].ier.mode'), 'dma')
   lu.assertEquals(soc:lookup('cfg.div'), 10)
   lu.assertEquals(soc:lookup('temp'), -10)
   lu.assertIs(soc:lookup(''), soc)
   lu.assertEquals(soc.uart:lookup('[1].ier.erbfi'), 1)
   lu.assertEquals(tostring(soc:lookup('uart[2].ier')), 'memspec u32 soc.uart[2].ier @0x204')
   lu.assertErrorMsgContains("bad path 'uart[x]'", function() return soc:lookup('uart[x]') end)
   lu.assertErrorMsgContains("no field 'nope'", function() return soc:lookup('uart[1].nope') end)
end

function TestRead:test_tostring()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertEquals(tostring(soc), 'memspec region soc @0x0')
   lu.assertEquals(tostring(soc.uart), 'memspec region soc.uart @0x0')
   lu.assertEquals(tostring(soc.uart[3]), 'memspec region soc.uart[3] @0x300')
end

------------------------------------------------------------------------
TestEndian = {}

local function rev(e) return e == 'le' and 'be' or 'le' end

function TestEndian:test_native_follows_backend()
   local spec = region { name = 'r', u16 { name = 'a' }, u32 { name = 'b', bits { name = 'x', 0, 7 } }, s16 { name = 'c' }, f32 { name = 'f' } }
   for _, e in ipairs({ 'le', 'be' }) do
      local p = e == 'le' and '<' or '>'
      local be = ms.buffer(string.pack(p .. 'I2I4i2f', 0x0102, 0x11223344, -5, 2.5), e)
      local o = ms.new(spec, be)
      lu.assertEquals({ o.a, o.b(), o.b.x, o.c, o.f }, { 0x0102, 0x11223344, 0x44, -5, 2.5 }, e)
      o.a = 0x0a0b
      o.b.x = 0x55
      lu.assertEquals(be:tostring():sub(1, 6), string.pack(p .. 'I2I4', 0x0a0b, 0x11223355), e)
   end
end

function TestEndian:test_explicit_swaps_only_when_different()
   for _, e in ipairs({ 'le', 'be' }) do
      local o = ms.new(region { name = 'r', u16 { name = 'same', endian = e }, u16 { name = 'other', endian = rev(e) } },
		       ms.buffer('\1\2\1\2', e))
      local nat = e == 'le' and 0x0201 or 0x0102
      lu.assertEquals(o.same, nat, e)
      lu.assertEquals(o.other, ((nat & 0xff) << 8) | (nat >> 8), e)
   end
end

function TestEndian:test_inherited_and_overridden()
   local o = obj(region {
      name = 'r',
      endian = 'be',
      u16 { name = 'a' },
      u16 { name = 'b', endian = 'native' },
			      region { name = 'sub', u16 { name = 'c' } } }, '\1\2\1\2\1\2')
   lu.assertEquals(o.a, 0x0102)
   lu.assertEquals(o.b, 0x0201)	-- buffer is le
   lu.assertEquals(o.sub.c, 0x0102)
end

function TestEndian:test_u64_and_float_swap()
   local o, be = obj(region { name = 'r', endian = 'be', u64 { name = 'q' }, f64 { name = 'd' } },
		     string.pack('>i8>d', 0x0102030405060708, -1.25))
   lu.assertEquals(o.q, 0x0102030405060708)
   lu.assertEquals(o.d, -1.25)
   o.d = 3.5
   lu.assertEquals(be:tostring():sub(9), string.pack('>d', 3.5))
end

function TestEndian:test_backend_defaults()
   lu.assertTrue(ms.host_endian == 'le' or ms.host_endian == 'be')
   lu.assertEquals(ms.buffer('').endian, ms.host_endian)
   local saved = package.loaded.devmem
   package.loaded.devmem = { new = function() return {} end }
   lu.assertEquals(ms.devmem('x', 0, 4).endian, ms.host_endian)
   package.loaded.devmem = saved
   lu.assertErrorMsgContains('buffer: endian must be le or be', function() ms.buffer('', 'native') end)
   -- custom backend without endian: host order
   local raw = { read = function() return 0x0102 end, write = function() end }
   local o = ms.new(region {
      name = 'r',
      u16 { name = 'n' },
      u16 { name = 'h', endian = ms.host_endian },
				 u16 { name = 'x', endian = rev(ms.host_endian) } }, raw)
   lu.assertEquals({ o.n, o.h, o.x }, { 0x0102, 0x0102, 0x0201 })
end

function TestEndian:test_strings_not_swapped()
   local o = obj(region { name = 'r', endian = 'be', str { name = 's', 4 }, bytes { name = 'b', 2 } }, 'abcd\1\2')
   lu.assertEquals(o.s, 'abcd')
   lu.assertEquals(o.b, '\1\2')
end

function TestEndian:test_pp_shows_explicit_only()
   local s = ms.pps(region { name = 'r', u16 { name = 'a', endian = 'native' }, u16 { name = 'b', endian = 'be' } })
   lu.assertStrContains(s, 'a                              0x000000 u16\n')
   lu.assertStrContains(s, 'b                              0x000002 u16      be')
end

------------------------------------------------------------------------
TestExpect = {}

local function chip_spec(part)
   return region {
      name = 'soc',
      u32 {
	 name = 'chipid',
	 access = 'ro',
	 bits { name = 'part', 12, 27, expect = part or 0xb978 },
	 bits { name = 'rev', 28, 31 },
      },
      u32 {
	 name = 'ctrl',
	 count = 2,
	 bits { name = 'mode', 0, 1, enum = { [0] = 'off', 'on' }, expect = 'on' },
      },
      u32 { name = 'data' },
   }
end

local function chip_mem(id, m0, m1)
   return string.pack('<I4I4I4I4', id or 0x2b978000, m0 or 1, m1 or 1, 0)
end

function TestExpect:test_spec()
   lu.assertTrue(chip_spec()._hasexpect)
   lu.assertNil(region { name = 'r', u8 { name = 'a' } }._hasexpect)
   local cases = {
      { 'x: expect on a precious or write-only register', function() return u32 { name = 'x', precious = true, expect = 1 } end },
      { 'x: expect on a precious or write-only register', function() return u32 { name = 'x', access = 'wo', expect = 1 } end },
      { 'x: expect on a precious or write-only register', function()
	 return u32 { name = 'x', bits { name = 'a', 0, expect = 1 }, bits { name = 'b', 1, precious = true } } end },
      { 'x.a: expect on a write-only field', function() return u32 { name = 'x', bits { name = 'a', 0, access = 'wo', expect = 1 } } end },
      { 's: expect on a precious or write-only field', function() return str { name = 's', 4, precious = true, expect = 'a' } end },
      { 'expect must be a number, string or function, got true', function() return u8 { name = 'x', expect = true } end },
      { "unknown attribute 'expect'", function() return region { name = 'r', expect = 1, u8 { name = 'a' } } end },
   }
   for _, c in ipairs(cases) do lu.assertErrorMsgContains(c[1], c[2]) end
end

function TestExpect:test_new_passes_and_reads_only_anchors()
   local be = logged(chip_mem())
   local o = ms.new(chip_spec(), be)
   lu.assertEquals(be.log, { 'r@0', 'r@4', 'r@8' })
   lu.assertEquals(o.chipid.rev, 2)
   lu.assertEquals({ o:verify() }, { true, {} })
end

function TestExpect:test_new_fails_with_all_mismatches()
   local ok, err = pcall(ms.new, chip_spec(), buf(chip_mem(0, 1, 0)))
   lu.assertFalse(ok)
   lu.assertStrContains(err, 'expect mismatch (wrong base or backend?)')
   lu.assertStrContains(err, 'soc.chipid.part: expected 0xb978, got 0x0')
   lu.assertStrContains(err, 'soc.ctrl[1].mode: expected "on", got "off"')
   lu.assertNotStrContains(err, 'ctrl[0]')
end

function TestExpect:test_wrong_base()
   lu.assertErrorMsgContains('expect mismatch', function() ms.new(chip_spec(), buf(chip_mem() .. zeros(4)), 4) end)
   lu.assertEquals(ms.new(chip_spec(), buf(zeros(4) .. chip_mem()), 4).chipid.rev, 2)
end

function TestExpect:test_verify_false_and_later_verify()
   local be = logged(zeros(16))
   local o = ms.new(chip_spec(), be, 0, { verify = false })
   lu.assertEquals(be.log, {})
   local ok, errs = o:verify()
   lu.assertFalse(ok)
   lu.assertEquals(#errs, 3)
   o.ctrl = { [0] = { mode = 'on' }, [1] = { mode = 'on' } }
   lu.assertEquals(#select(2, o:verify()), 1)
   lu.assertEquals({ o.ctrl:verify() }, { true, {} })	-- subtree
   lu.assertEquals({ o.ctrl[1]:verify() }, { true, {} })
   lu.assertFalse((o.chipid:verify()))
end

function TestExpect:test_new_option_errors()
   lu.assertErrorMsgContains("unknown option 'verfy'", function() ms.new(chip_spec(), buf(chip_mem()), 0, { verfy = false }) end)
   lu.assertErrorMsgContains('options must be a table', function() ms.new(chip_spec(), buf(chip_mem()), 0, false) end)
end

function TestExpect:test_literal_matches_raw_or_decoded()
   local spec = function(e) return u32 { name = 'r', bits { name = 'm', 0, 1, enum = { [0] = 'off', 'on' }, expect = e } } end
   lu.assertTrue((ms.new(spec('on'), buf(string.pack('<I4', 1))):verify()))
   lu.assertTrue((ms.new(spec(1), buf(string.pack('<I4', 1))):verify()))
   lu.assertErrorMsgContains('expected 0x2, got "on"', function() ms.new(spec(2), buf(string.pack('<I4', 1))) end)
end

function TestExpect:test_scalars_strings_functions()
   local spec = region {
      name = 'ee',
      endian = 'be',
      str { name = 'magic', 4, expect = 'BRD1' },
      u16 { name = 'version', expect = function(v) return v >= 2 end },
      s8 { name = 't', expect = -1 },
      f32 { name = 'g', expect = 1.5 },
   }
   local good = 'BRD1' .. string.pack('>I2i1>f', 3, -1, 1.5)
   lu.assertNotNil(ms.new(spec, buf(good)))
   local ok, err = pcall(ms.new, spec, buf('\255\255\255\255' .. string.pack('>I2i1>f', 1, 0, 0)))
   lu.assertFalse(ok)
   lu.assertStrContains(err, 'ee.magic: expected "BRD1", got "\255\255\255\255"')
   lu.assertStrContains(err, 'ee.version: expected check function, got 0x1')
   lu.assertStrContains(err, 'ee.t: expected -1, got 0x0')
   lu.assertStrContains(err, 'ee.g: expected 1.5, got 0.0')
end

function TestExpect:test_inherited_precious_reported()
   local spec = region { name = 'r', precious = true, u32 { name = 'id', expect = 1 } }
   lu.assertErrorMsgContains('r.id: expect on a precious or write-only register',
			     function() ms.new(spec, buf(string.pack('<I4', 1))) end)
end

function TestExpect:test_blank_eeprom_init()
   local be = buf(string.rep('\255', 4))
   local o = ms.new(region { name = 'ee', str { name = 'magic', 4, expect = 'BRD1' } }, be, 0, { verify = false })
   o.magic = 'BRD1'
   lu.assertTrue((o:verify()))
   lu.assertNotNil(ms.new(region { name = 'ee', str { name = 'magic', 4, expect = 'BRD1' } }, be))
end

function TestExpect:test_dump_and_pp()
   local o = ms.new(chip_spec(), buf(chip_mem(nil, 1, 0)), 0, { verify = false })
   local d = ms.dumps(o)
   lu.assertStrContains(d, 'part                         = 0xb978\n')
   lu.assertStrContains(d, 'mode%s+= off %(0x0%) %(expected "on"%)', true)
   local pp = ms.pps(chip_spec())
   lu.assertStrContains(pp, 'part                                  [27:12]  expect=0xb978')
   lu.assertStrContains(pp, 'mode                                  [1:0]    enum expect="on"')
   lu.assertStrContains(ms.cstruct(chip_spec()), 'uint32_t part:16;\t/* expect=0xb978 */')
end

------------------------------------------------------------------------
TestW1C = {}

local function irq_spec(w1c_reg)
   return u32 {
      name = 'irq',
      w1c = w1c_reg,
      bits { name = 'en', 0 },
      bits { name = 'mode', 1, 2 },
      bits { name = 'pend', 4, w1c = true },
      bits { name = 'err', 5, w1c = true },
   }
end

function TestW1C:test_rmw_does_not_clear_pending()
   local be = logged(string.pack('<I4', 0xff30))	-- pend, err set, unnamed 0xff00
   local o = ms.new(irq_spec(), be)
   o.en = 1
   lu.assertEquals(be.log, { 'r@0', 'w@0=ff01' })
end

function TestW1C:test_explicit_write_clears()
   local be = logged(string.pack('<I4', 0x30))
   local o = ms.new(irq_spec(), be)
   o.pend = 1
   lu.assertEquals(be.log[2], 'w@0=10')
   be:clear()
   o:fromlua({ err = 1, mode = 2 })
   lu.assertEquals(be.log, { 'r@0', 'w@0=24' })
end

function TestW1C:test_whole_register()
   local be = logged(string.pack('<I4', 0xffffffff))
   local o = ms.new(irq_spec(true), be)
   o.mode = 1
   lu.assertEquals(be.log[2], 'w@0=2')
   lu.assertEquals(irq_spec(true)._w1c, 0xffffffff)
   lu.assertEquals(irq_spec()._w1c, 0x30)
end

function TestW1C:test_raw_and_full_writes_unchanged()
   local be = logged(zeros(4))
   local o = ms.new(irq_spec(), be)
   o(0x31)
   o:fromlua({ en = 1, mode = 0, pend = 1, err = 0 })
   lu.assertEquals(be.log, { 'w@0=31', 'r@0', 'w@0=11' })
end

function TestW1C:test_wo_shadow()
   local be = logged(zeros(4))
   local o = ms.new(u32 { name = 'w', access = 'wo', bits { name = 'a', 0 }, bits { name = 'c', 1, w1c = true } }, be)
   o.c = 1
   o.a = 1
   lu.assertEquals(be.log, { 'w@0=2', 'w@0=1' })
end

function TestW1C:test_spec_and_output()
   lu.assertErrorMsgContains('w1c must be a boolean', function() return bits { name = 'x', 0, w1c = 1 } end)
   lu.assertErrorMsgContains("unknown attribute 'w1c'", function() return region { name = 'r', w1c = true, u8 { name = 'a' } } end)
   lu.assertStrContains(ms.pps(irq_spec()), 'pend%s+%[4%]%s+w1c', true)
   lu.assertStrContains(ms.cstruct(irq_spec()), 'uint32_t pend:1;\t/* w1c */')
end


function TestW1C:test_tolua_drops_w1c()
   local o = obj(irq_spec(), string.pack('<I4', 0x33))
   lu.assertEquals(o:tolua(), { en = 1, mode = 1 })
   lu.assertEquals(o:tolua{ access = 'rw' }, { en = 1, mode = 1 })
   lu.assertStrContains(ms.dumps(o), 'pend%s+= 1', true)
   lu.assertNil(obj(irq_spec(true), zeros(4)):tolua())
   local be = logged(string.pack('<I4', 0x33))
   local w = ms.new(irq_spec(), be)
   w:fromlua(w:tolua())
   lu.assertEquals(be.log, { 'r@0', 'r@0', 'w@0=3' })	-- tolua, rmw
end

------------------------------------------------------------------------
TestFile = {}

local function tmpfile(content)
   local name = os.tmpname()
   local f = assert(io.open(name, 'wb'))
   f:write(content)
   f:close()
   return name
end

local function slurp(name)
   local f = assert(io.open(name, 'rb'))
   local s = f:read('a')
   f:close()
   return s
end

function TestFile:test_read_write()
   local name = tmpfile('BRD1' .. string.pack('>I2', 3) .. zeros(2))
   local be = ms.file(name, 'be')
   local o = ms.new(region {
      name = 'ee',
      endian = 'be',
      ms.str { name = 'magic', 4, expect = 'BRD1' },
				  u16 { name = 'version' }, u16 { name = 'flags' } }, be)
   lu.assertEquals(o.version, 3)
   o.version = 4
   o.flags = 0x0102
   lu.assertEquals(slurp(name), 'BRD1\0\4\1\2')
   lu.assertEquals(o.version, 4)
   be:close()
   os.remove(name)
end

function TestFile:test_endian()
   local name = tmpfile(string.pack('<I4', 0x01020304))
   lu.assertEquals(ms.file(name).endian, ms.host_endian)
   lu.assertEquals(ms.file(name, 'le'):read(0, 4), 0x01020304)
   lu.assertEquals(ms.file(name, 'be'):read(0, 4), 0x04030201)
   lu.assertErrorMsgContains('file: endian must be le or be', function() ms.file(name, 'x') end)
   os.remove(name)
end

function TestFile:test_errors()
   lu.assertErrorMsgContains('file: /nonexistent/x', function() ms.file('/nonexistent/x') end)
   local name = tmpfile('\1\2')
   local be = ms.file(name, 'le')
   lu.assertErrorMsgContains('short read at 0x0+4', function() be:read(0, 4) end)
   lu.assertErrorMsgContains('short read at 0x2+1', function() be:read(2, 1) end)
   os.remove(name)
end

function TestFile:test_read_only()
   local name = tmpfile('\7\0')
   os.execute('chmod 444 ' .. name)
   local w = io.open(name, 'r+')	-- root ignores the mode, e.g. in ci
   if w then w:close(); os.remove(name) end
   lu.skipIf(w ~= nil, 'file still writable (root?)')
   local be = ms.file(name, 'le')
   local o = ms.new(u16 { name = 'v' }, be)
   lu.assertEquals(o(), 7)
   lu.assertErrorMsgContains('opened read-only', function() o(1) end)
   os.remove(name)
end

------------------------------------------------------------------------
TestStaged = {}

local function staged_soc()
   local be = logged(soc_mem())
   local st = ms.staged(be)
   return ms.new(soc_spec(), st), st, be
end

function TestStaged:test_writes_are_kept()
   local o, st, be = staged_soc()
   be:clear()
   o.temp = 5
   o.uart[2].ier.mode = 'dma'
   lu.assertEquals(be.be:read(0x406, 2), 0xfff6)	-- backend untouched
   lu.assertEquals(be.be:read(0x204, 4), 0)
   lu.assertEquals(o.temp, 5)				-- reads see pending
   lu.assertEquals(o.uart[2].ier.mode, 'dma')
   lu.assertEquals(o.uart[1].ier.mode, 'dma')		-- others read live
   for _, e in ipairs(be.log) do lu.assertNotStrContains(e, 'w@') end
   lu.assertEquals(st:pending(), {
      { off = 0x406, width = 2, value = 5 },
      { off = 0x204, width = 4, value = 0x20 },
   })
end

function TestStaged:test_commit_order_and_once_per_address()
   local o, st, be = staged_soc()
   o.uart[2].ier.mode = 'irq'
   o.temp = 5
   o.uart[2].ier.erbfi = 1
   o.temp = 6
   be:clear()
   st:commit()
   local w = {}
   for _, e in ipairs(be.log) do if e:find('^w@') then w[#w + 1] = e end end
   lu.assertEquals(w, { 'w@204=11', 'w@406=6' })
   lu.assertEquals(st:pending(), {})
   lu.assertEquals(be.be:read(0x204, 4), 0x11)
   lu.assertEquals(o.temp, 6)
end

function TestStaged:test_overlapping_widths()
   local b = buf(zeros(4))
   local st = ms.staged(b)
   local o = ms.new(region { name = 'r', u32 { name = 'w' } }, st)
   local o8 = ms.new(region { name = 'r', u8 { name = 'a' }, u8 { name = 'b' } }, st)
   o.w = 0x11223344
   o8.b = 0xaa
   lu.assertEquals(o.w, 0x1122aa44)
   lu.assertEquals(st:pending(), { { off = 0, width = 4, value = 0x1122aa44 }, { off = 1, width = 1, value = 0xaa } })
   st:commit()
   lu.assertEquals(b:read(0, 4), 0x1122aa44)
end

function TestStaged:test_discard()
   local o, st, be = staged_soc()
   o.temp = 5
   st:discard()
   lu.assertEquals(o.temp, -10)
   lu.assertEquals(st:pending(), {})
   st:commit()
   lu.assertEquals(be.be:read(0x406, 2), 0xfff6)
end

function TestStaged:test_big_endian_and_u64()
   local b = ms.buffer(zeros(10), 'be')
   local st = ms.staged(b)
   lu.assertEquals(st.endian, 'be')
   local o = ms.new(region { name = 'r', u16 { name = 'a' }, u64 { name = 'q' } }, st)
   o.a = 0x0102
   o.q = -2
   lu.assertEquals({ o.a, o.q }, { 0x0102, -2 })
   st:commit()
   lu.assertEquals(b:tostring(), '\1\2' .. string.pack('>i8', -2))
end

function TestStaged:test_verify_and_partial_failure()
   local b = buf(zeros(6))
   local stuck = { endian = 'le',
      read = function(_, off, w) return b:read(off, w) end,
      write = function(_, off, w, v) if off ~= 2 then b:write(off, w, v) end end }
   local st = ms.staged(stuck)
   local o = ms.new(region { name = 'r', u16 { name = 'a' }, u16 { name = 'b' }, u16 { name = 'c' } }, st)
   o.a = 1; o.b = 2; o.c = 3
   st:commit()					-- no verify: write to b is lost silently
   lu.assertEquals(b:read(2, 2), 0)
   o.a = 4; o.b = 5; o.c = 6
   lu.assertErrorMsgContains('staged: commit failed after 1 of 3 writes: 0x2: wrote 0x5, read back 0x0',
			     function() st:commit({ verify = true }) end)
   lu.assertEquals(b:read(0, 2), 4)
   lu.assertEquals(st:pending(), { { off = 2, width = 2, value = 5 }, { off = 4, width = 2, value = 6 } })
   lu.assertEquals(o.a, 4)				-- committed, read live
   lu.assertEquals(o.c, 6)				-- still pending
   local failing = { read = function() return 0 end, write = function() error('bus error') end }
   local st2 = ms.staged(failing)
   local o2 = ms.new(u16 { name = 'x' }, st2)
   o2(1)
   lu.assertErrorMsgContains('commit failed after 0 of 1 writes: ', function() st2:commit() end)
   lu.assertStrContains(select(2, pcall(st2.commit, st2)), 'bus error')
   lu.assertEquals(#st2:pending(), 1)
end

function TestStaged:test_over_file_with_anchor()
   local name = tmpfile('BRD1' .. string.pack('>I2', 3) .. zeros(2))
   local st = ms.staged(ms.file(name, 'be'))
   local o = ms.new(region {
      name = 'ee',
      endian = 'be',
      str { name = 'magic', 4, expect = 'BRD1' },
			      u16 { name = 'version' }, u16 { name = 'flags' } }, st)
   o.version = 4
   o.flags = 0x0102
   lu.assertEquals(slurp(name), 'BRD1\0\3\0\0')
   st:commit({ verify = true })
   lu.assertEquals(slurp(name), 'BRD1\0\4\1\2')
   st:close()
   os.remove(name)
end

function TestStaged:test_discard_drops_cache()
   local st = ms.staged(buf(zeros(4)))
   local o = ms.new(region { name = 'r', volatile = false, u32 { name = 'a' } }, st)
   o.a = 7
   lu.assertEquals(o.a, 7)
   st:discard()
   lu.assertEquals(o.a, 0)
end

-- backend that returns sign-extended values, like a signed read
local function signed(b)
   return { endian = 'le',
      read = function(_, off, w)
	 local v = b:read(off, w)
	 return w < 8 and v >= 1 << (w * 8 - 1) and v - (1 << (w * 8)) or v
      end,
      write = function(_, off, w, v) b:write(off, w, v) end }
end

function TestStaged:test_sign_extending_backend()
   local b = buf('\xff\xff')
   local st = ms.staged(signed(b))
   local o = ms.new(region { name = 'r', u8 { name = 'lo' }, u8 { name = 'hi' } }, st)
   local o16 = ms.new(u16 { name = 'w' }, st)
   o.lo = 0x12
   lu.assertEquals(o16(), 0xff12)
   o.hi = 0xfe
   st:commit({ verify = true })
   lu.assertEquals(b:read(0, 2), 0xfe12)
end

function TestStaged:test_verify_read_error()
   local b = buf(zeros(4))
   local be = { endian = 'le', fail = false,
      read = function(self, off, w)
	 if self.fail then error('rd') end
	 return b:read(off, w)
      end,
      write = function(self, off, w, v) b:write(off, w, v); self.fail = true end }
   local st = ms.staged(be)
   local o = ms.new(region { name = 'r', u16 { name = 'a' }, u16 { name = 'b' } }, st)
   o.a = 1; o.b = 2
   lu.assertErrorMsgContains('commit failed after 0 of 2 writes: ',
			     function() st:commit({ verify = true }) end)
   lu.assertEquals(st:pending(), { { off = 0, width = 2, value = 1 }, { off = 2, width = 2, value = 2 } })
end

function TestStaged:test_no_backend_read_when_fully_pending()
   local be = logged(zeros(4))
   local st = ms.staged(be)
   local o = ms.new(u32 { name = 'x' }, st)
   o(5)
   be:clear()
   lu.assertEquals(o(), 5)
   lu.assertEquals(be.log, {})
end

function TestStaged:test_readonly_file_fails_at_write()
   local name = tmpfile(zeros(2))
   local f = ms.file(name)
   f.readonly = true
   local st = ms.staged(f)
   local o = ms.new(u16 { name = 'x' }, st)
   lu.assertErrorMsgContains('opened read-only', function() o(1) end)
   lu.assertEquals(st:pending(), {})
   st:close()
   lu.assertErrorMsgContains('closed file', function() f.f:read(1) end)
   os.remove(name)
end

function TestStaged:test_errors()
   lu.assertErrorMsgContains('staged: expected a backend', function() ms.staged({}) end)
   local st = ms.staged(buf(zeros(2)))
   lu.assertErrorMsgContains("staged: unknown commit option 'verfy'",
			     function() st:commit({ verfy = true }) end)
   lu.assertErrorMsgContains('staged: commit options must be a table',
			     function() st:commit(true) end)
end

------------------------------------------------------------------------
TestDiff = {}

function TestDiff:test_snapshots()
   local o, be = obj(soc_spec(), soc_mem())
   local a = o:tolua()
   o.uart[2].ier.mode = 'irq'
   o.cfg.div = 3
   o.temp = 5
   local d = ms.diff(a, o:tolua())
   lu.assertEquals(d, {
      { path = 'cfg.div', old = 10, new = 3 },
      { path = 'temp', old = -10, new = 5 },
      { path = 'uart[2].ier.mode', old = 'off', new = 'irq' },
   })
   lu.assertEquals(ms.diff(a, a), {})
end

function TestDiff:test_order_and_missing()
   local d = ms.diff({ b = 1, a = { [10] = 1, [2] = 2, x = 1 } },
		     { a = { [10] = 1, [2] = 3, y = 2 }, c = 3 })
   lu.assertEquals(d, {
      { path = 'a[2]', old = 2, new = 3 },
      { path = 'a.x', old = 1 },
      { path = 'a.y', new = 2 },
      { path = 'b', old = 1 },
      { path = 'c', new = 3 },
   })
   lu.assertEquals(ms.diff(1, 2), { { path = '', old = 1, new = 2 } })
   lu.assertEquals(ms.diff({ a = 1 }, { a = { b = 1 } }), { { path = 'a', old = 1, new = { b = 1 } } })
end

------------------------------------------------------------------------
TestSwitch = {}

local function board_spec()
   return region {
      name = 'board',
      endian = 'be',
      str { name = 'magic', 4, expect = 'BRD1' },
      u16 { name = 'version' },
      ms.switch {
	 name = 'data',
	 on = 'version',
	 [1] = region { name = 'v1', str { name = 'serial', 8 } },
	 [2] = region {
	    name = 'v2',
	    str { name = 'serial', 16, expect = function(v) return #v > 0 end },
			     bytes { name = 'mac', 6 } },
      },
      u32 { name = 'crc' },
   }
end

local function board_img(ver, body)
   body = body .. zeros(22 - #body)
   return 'BRD1' .. string.pack('>I2', ver) .. body .. string.pack('>I4', 0xdeadbeef)
end

function TestSwitch:test_layout()
   local b = board_spec()
   lu.assertEquals(b.byname.data.spec.size, 22)	-- largest variant
   lu.assertEquals(b.byname.crc.off, 4 + 2 + 22)
   lu.assertEquals(ms.switch { name = 'x', on = function() end, size = 0x40, [0] = u8 { name = 'a' } }.size, 0x40)
end

function TestSwitch:test_select_by_version()
   local o = ms.new(board_spec(), buf(board_img(1, 'SN-1')))
   lu.assertEquals(o.data.serial, 'SN-1')
   lu.assertErrorMsgContains("board.data: no field 'mac'", function() return o.data.mac end)
   lu.assertEquals(o.crc, 0xdeadbeef)
   local o2 = ms.new(board_spec(), buf(board_img(2, 'SN-22' .. zeros(11) .. '\1\2\3\4\5\6')))
   lu.assertEquals(o2.data.serial, 'SN-22')
   lu.assertEquals(o2.data.mac, '\1\2\3\4\5\6')
   lu.assertEquals(tostring(o2.data), 'memspec region board.data @0x6')
end

function TestSwitch:test_tolua_dump_lookup()
   local o = ms.new(board_spec(), buf(board_img(1, 'SN-1')))
   lu.assertEquals(o:tolua(), { magic = 'BRD1', version = 1, data = { serial = 'SN-1' }, crc = 0xdeadbeef })
   lu.assertStrContains(ms.dumps(o), '  data\n    serial                       = "SN-1"')
   lu.assertEquals(o:lookup('data.serial'), 'SN-1')
end

function TestSwitch:test_unknown_variant()
   local ok, err = pcall(ms.new, board_spec(), buf(board_img(3, '')))
   lu.assertFalse(ok)
   lu.assertStrContains(err, 'board.data: no variant for version=0x3')
   local o = ms.new(board_spec(), buf(board_img(3, '')), 0, { verify = false })
   lu.assertErrorMsgContains('board.data: no variant for version=0x3', function() return o.data end)
   lu.assertStrContains(ms.dumps(o), 'data%s+<no variant for version=0x3>', true)
   lu.assertNil(o:tolua().data)
   lu.assertEquals(o.crc, 0xdeadbeef)
end

function TestSwitch:test_expect_inside_variant()
   lu.assertErrorMsgContains('board.data.serial: expected check function', function()
      ms.new(board_spec(), buf(board_img(2, ''))) end)
   lu.assertNotNil(ms.new(board_spec(), buf(board_img(1, ''))))	-- v1 has no anchor
end

function TestSwitch:test_default()
   local spec = region {
      name = 'r',
      u8 { name = 'type' },
      ms.switch { name = 'body', on = 'type', [1] = u16 { name = 'a' }, default = bytes { name = 'raw', 2 } } }
   lu.assertEquals(ms.new(spec, buf('\1\5\0')).body, 5)
   lu.assertEquals(ms.new(spec, buf('\9\5\0')).body, '\5\0')
end

function TestSwitch:test_enum_selector()
   local spec = region {
      name = 'r',
      u8 { name = 'kind', enum = { [0] = 'none', 'temp', 'volt' } },
      ms.switch { name = 'val', on = 'kind', temp = s16 { name = 't' }, volt = u16 { name = 'mv' }, [0] = region { name = 'none', size = 2 } },
   }
   lu.assertEquals(ms.new(spec, buf('\1\246\255')).val, -10)
   lu.assertEquals(ms.new(spec, buf('\2\246\255')).val, 0xfff6)
   lu.assertEquals(ms.new(spec, buf('\0\0\0')):tolua().val, nil)
   lu.assertErrorMsgContains("case 'amps' is not an enum name of 'kind'", function()
      return region {
	 name = 'r',
	 u8 { name = 'kind', enum = { [0] = 'none' } },
			  ms.switch { name = 'v', on = 'kind', amps = u8 { name = 'a' } } } end)
end

function TestSwitch:test_string_and_nested_selectors()
   local spec = region {
      name = 'r',
      str { name = 'magic', 4 },
      u32 { name = 'hdr', bits { name = 'ver', 0, 3 }, bits { name = 'flags', 4, 7 } },
      ms.switch { name = 'a', on = 'magic', BRD1 = u8 { name = 'one' }, BRD2 = u16 { name = 'two' } },
      ms.switch { name = 'b', on = 'hdr.ver', [5] = u8 { name = 'five' } },
   }
   local o = ms.new(spec, buf('BRD2' .. string.pack('<I4I2B', 0x15, 0x0102, 9)))
   lu.assertEquals(o.a, 0x0102)
   lu.assertEquals(o.b, 9)
end

function TestSwitch:test_function_selector()
   local spec = region {
      name = 'r',
      u8 { name = 'x' },
      u8 { name = 'y' },
      ms.switch { name = 'v', on = function(p) return p.x + p.y end, [3] = u8 { name = 'three' }, [4] = u8 { name = 'four' } } }
   lu.assertEquals(ms.new(spec, buf('\1\2\7')).v, 7)
   lu.assertErrorMsgContains('no variant for on()=0x5', function() ms.new(spec, buf('\2\3\7')) end)
end

function TestSwitch:test_writes()
   local o, be = obj(board_spec(), board_img(1, ''))
   o.data.serial = 'X'
   lu.assertEquals(be:tostring():sub(7, 8), 'X\0')
   o:fromlua({ version = 2, data = { serial = 'Y', mac = '\1\1\1\1\1\1' } })	-- spec order
   lu.assertEquals(o.data.mac, '\1\1\1\1\1\1')
   lu.assertEquals(o.data.serial, 'Y')
   o.data = { serial = 'Z' }
   lu.assertEquals(o.data.serial, 'Z')
end

function TestSwitch:test_inherits()
   local spec = region {
      name = 'r',
      endian = 'be',
      u8 { name = 'k' },
      ms.switch { name = 's', on = 'k', access = 'ro', [1] = u16 { name = 'v' } } }
   local o = obj(spec, '\1\1\2')
   lu.assertEquals(o.s, 0x0102)
   lu.assertErrorMsgContains('r.s: read-only', function() o.s = 1 end)
end

function TestSwitch:test_arrays_of_regions_with_switch()
   local rec = region { name = 'rec', count = 2, u8 { name = 't' }, ms.switch { name = 'v', on = 't', [1] = u8 { name = 'a' }, [2] = s8 { name = 'b' } } }
   local o = obj(region { name = 'r', rec }, '\1\5\2\255')
   lu.assertEquals({ o.rec[0].v, o.rec[1].v }, { 5, -1 })
   lu.assertEquals(o:tolua(), { rec = { [0] = { t = 1, v = 5 }, [1] = { t = 2, v = -1 } } })
end

function TestSwitch:test_spec_errors()
   local cases = {
      { "missing 'on'", function() return ms.switch { name = 's', [1] = u8 { name = 'a' } } end },
      { 'no cases', function() return ms.switch { name = 's', on = 'x' } end },
      { "unknown attribute 'onn'", function() return ms.switch { name = 's', onn = 'x', [1] = u8 { name = 'a' } } end },
      { 'on must be a path or a function', function() return ms.switch { name = 's', on = 1, [1] = u8 { name = 'a' } } end },
      { "duplicate variant name 'a'", function() return ms.switch { name = 's', on = 'x', [1] = u8 { name = 'a' }, [2] = u16 { name = 'a' } } end },
      { 'bits outside a register need a width', function() return ms.switch { name = 's', on = 'x', [1] = bits { name = 'b', 0 } } end },
      { 'size 0x1 < largest variant 0x2', function() return ms.switch { name = 's', on = 'x', size = 1, [1] = u16 { name = 'a' } } end },
      { "r.s: selector 'x': no field 'x'", function() return region { name = 'r', ms.switch { name = 's', on = 'x', [1] = u8 { name = 'a' } } } end },
      { "selector 'k': no field 'k'", function()	-- must precede the switch
	 return region { name = 'r', ms.switch { name = 's', on = 'k', [1] = u8 { name = 'a' } }, u8 { name = 'k' } } end },
      { "selector 'k' is precious or write-only", function()
	 return region { name = 'r', u8 { name = 'k', precious = true }, ms.switch { name = 's', on = 'k', [1] = u8 { name = 'a' } } } end },
      { "selector 'k' is precious or write-only", function()
	 return region { name = 'r', u8 { name = 'k', access = 'wo' }, ms.switch { name = 's', on = 'k', [1] = u8 { name = 'a' } } } end },
      { "selector 'h' must be a plain register", function()
	 return region { name = 'r', u8 { name = 'h', bits { name = 'x', 0 } }, ms.switch { name = 's', on = 'h', [1] = u8 { name = 'a' } } } end },
      { "selector 'h.x.y': no field 'y'", function()
	 return region { name = 'r', u8 { name = 'h', bits { name = 'x', 0 } }, ms.switch { name = 's', on = 'h.x.y', [1] = u8 { name = 'a' } } } end },
      { "bad selector path 'a..b'", function()
	 return region { name = 'r', u8 { name = 'a' }, ms.switch { name = 's', on = 'a..b', [1] = u8 { name = 'c' } } } end },
      { 'switch needs an enclosing region', function()
	 ms.new(ms.switch { name = 's', on = 'x', [1] = u8 { name = 'a' } }, buf('\0')) end },
   }
   for _, c in ipairs(cases) do lu.assertErrorMsgContains(c[1], c[2]) end
end

function TestSwitch:test_pp_and_cstruct()
   local pp = ms.pps(board_spec())
   lu.assertStrContains(pp, 'data                           0x000006 {0x16}   on=version')
   lu.assertStrContains(pp, 'case 0x1: v1                 0x000006 {0x8}')
   lu.assertStrContains(pp, 'case 0x2: v2                 0x000006 {0x16}')
   local c = ms.cstruct(board_spec())
   lu.assertStrContains(c, '\tunion {\t/* on=version */\n\t\tstruct {\n')
   lu.assertStrContains(c, '\t} data;')
   lu.skipIf(not CC, 'no C compiler')
   local ok, msg = compile(c .. [[
_Static_assert(sizeof(struct board) == 32, "size");
_Static_assert(offsetof(struct board, data.v2.mac) == 22, "mac");
_Static_assert(offsetof(struct board, crc) == 28, "crc");
int main(void) { return 0; }
]])
   lu.assertTrue(ok, msg)
end


function TestSwitch:test_selector_path_inherits_precious_and_wo()
   local function sel(attrs)
      local p = { name = 'p', u8 { name = 'sel' } }
      for k, v in pairs(attrs) do p[k] = v end
      return region {
	 name = 'r',
	 region(p),
	 ms.switch { name = 'd', on = 'p.sel', [0] = u8 { name = 'a' } },
      }
   end
   lu.assertErrorMsgContains("selector 'p.sel' is precious or write-only",
			     function() return sel { precious = true } end)
   lu.assertErrorMsgContains("selector 'p.sel' is precious or write-only",
			     function() return sel { access = 'wo' } end)
   lu.assertErrorMsgContains("o.d: selector 'sel' is precious or write-only",
			     function() return region { name = 'o', precious = true,
							u8 { name = 'sel' },
							ms.switch { name = 'd', on = 'sel', [0] = u8 { name = 'a' } } } end)
   -- a child overrides the inherited value
   local ok = region {
      name = 'r',
      region { name = 'p', access = 'wo', u8 { name = 'sel', access = 'rw' } },
      ms.switch { name = 'd', on = 'p.sel', [0] = u8 { name = 'a' } },
   }
   lu.assertEquals(ok.size, 2)
end


function TestSwitch:test_switch_case_named_like_attribute()
   local spec = region {
      name = 'r',
      u8 { name = 'v', enum = { [0] = 'size', 'doc' } },
      ms.switch {
	 name = 'd',
	 on = 'v',
	 size = region { name = 'a', u8 { name = 'x' } },
	 doc = region { name = 'b', u16 { name = 'y' } },
      },
   }
   local o = obj(spec, '\1\2\3')
   lu.assertEquals(o.d.y, 0x0302)
   o.v = 'size'
   lu.assertEquals(o.d.x, 2)
end

------------------------------------------------------------------------
TestTLV = {}

local function tlv(tag, v) return string.char(tag, #v) .. v end
local MAC = '\0\17\34\51\68\85'
local function macfmt(v) return (v:gsub('.', function(c) return ('%02x:'):format(c:byte()) end):sub(1, -2)) end

local function onie_recs()
   return tlv(0x21, 'SW-42') .. tlv(0x23, 'SN123') .. tlv(0x24, MAC) .. tlv(0x2a, '\0\8')
      .. tlv(0xfd, '\0\0\1\2') .. tlv(0xfd, '\0\0\3') .. tlv(0x99, '\1\2') .. tlv(0xfe, '\1\2\3\4')
end

local function onie_img(total)
   local recs = onie_recs()
   return 'TlvInfo\0' .. '\1' .. string.pack('>I2', total or #recs) .. recs .. '\255\255\255'
end

local function onie_spec(size, extra)
   local t = { name = 'tlvs', tag = 'u8', len = 'u8', size = size or 'total',
      [0x21] = str { name = 'product' },
      [0x22] = str { name = 'part' },
      [0x23] = str { name = 'serial' },
      [0x24] = bytes { name = 'mac', 6, decode = macfmt },
      [0x2a] = u16 { name = 'num_macs' },
      [0xfd] = bytes { name = 'vendor' },
      [0xfe] = u32 { name = 'crc' },
   }
   for k, v in pairs(extra or {}) do t[k] = v end
   return region {
      name = 'eeprom',
      endian = 'be',
      str { name = 'magic', 8, expect = 'TlvInfo' },
      u8 { name = 'version' },
      u16 { name = 'total' },
      ms.tlv(t),
   }
end

function TestTLV:test_read()
   local o = obj(onie_spec(), onie_img())
   lu.assertEquals(o.tlvs.product, 'SW-42')
   lu.assertEquals(o.tlvs.serial, 'SN123')
   lu.assertEquals(o.tlvs.mac, '00:11:22:33:44:55')
   lu.assertEquals(o.tlvs.num_macs, 8)
   lu.assertEquals(o.tlvs.crc, 0x01020304)
   lu.assertEquals(o.tlvs.vendor, '\0\0\1\2')	-- first of two
   lu.assertNil(o.tlvs.part)				-- optional, missing
   lu.assertEquals(o.tlvs[0x99], '\1\2')		-- unknown tag: raw bytes
   lu.assertEquals(o.tlvs[0x21], 'SW-42')
   lu.assertNil(o.tlvs[0x55])
   lu.assertEquals(o:lookup('tlvs.serial'), 'SN123')
   lu.assertErrorMsgContains("eeprom.tlvs: no field 'nope'", function() return o.tlvs.nope end)
   lu.assertEquals(tostring(o.tlvs), 'memspec tlv eeprom.tlvs @0xb')
end

function TestTLV:test_tolua_and_dump()
   local o = obj(onie_spec(), onie_img())
   lu.assertEquals(o:tolua().tlvs, {
      product = 'SW-42', serial = 'SN123', mac = '00:11:22:33:44:55', num_macs = 8,
      vendor = { '\0\0\1\2', '\0\0\3' }, [0x99] = '\1\2', crc = 0x01020304,
   })
   local d = ms.dumps(o.tlvs)
   lu.assertStrContains(d, 'product%s+= "SW%-42"', true)
   lu.assertStrContains(d, '%[0x99%]%s+= 0102', true)
   lu.assertStrContains(d, 'num_macs%s+= 0x0008', true)
   lu.assertEquals(o:tolua{ filter = function(sp) return sp.name == 'serial' end }, { tlvs = { serial = 'SN123' } })
end

function TestTLV:test_writes()
   local o, be = obj(onie_spec(), onie_img())
   o.tlvs.serial = 'SN999'
   lu.assertEquals(o.tlvs.serial, 'SN999')
   o.tlvs.num_macs = 16
   lu.assertEquals(o.tlvs.num_macs, 16)
   o.tlvs[0x99] = '\9\9'
   lu.assertEquals(o.tlvs[0x99], '\9\9')
   o.tlvs = { serial = 'SN777', num_macs = 4 }
   lu.assertEquals({ o.tlvs.serial, o.tlvs.num_macs }, { 'SN777', 4 })
   lu.assertEquals(#be:tostring(), #onie_img())
   lu.assertErrorMsgContains('eeprom.tlvs.part: no such record, adding records is not supported',
			     function() o.tlvs.part = 'x' end)
   lu.assertErrorMsgContains("no field 'nope'", function() o.tlvs = { nope = 1 } end)
   lu.assertErrorMsgContains('expected a table', function() o.tlvs:fromlua(1) end)
end

function TestTLV:test_record_length_mismatch()
   local o = obj(onie_spec(nil, { [0x2a] = u32 { name = 'num_macs' } }), onie_img())
   lu.assertErrorMsgContains('eeprom.tlvs.num_macs: record length 2, expected 4', function() return o.tlvs.num_macs end)
   lu.assertStrContains(ms.dumps(o), 'num_macs%s+<record length 2, expected 4>', true)
   lu.assertNil(o:tolua().tlvs.num_macs)
end

function TestTLV:test_extent()
   local n = #onie_recs()
   lu.assertErrorMsgContains('record 0xff at 0x', function() obj(onie_spec(), onie_img(n + 3)):tolua() end)
   lu.assertErrorMsgContains('truncated record header', function() obj(onie_spec(), onie_img(n + 1)):tolua() end)
   local o = obj(onie_spec(nil, { stop = 0xff }), onie_img(n + 3))
   lu.assertEquals(o.tlvs.crc, 0x01020304)
   o = obj(onie_spec(function(p) return p.total end), onie_img())
   lu.assertEquals(o.tlvs.product, 'SW-42')
   o = obj(onie_spec(function() return 'x' end), onie_img())
   lu.assertErrorMsgContains('eeprom.tlvs: size x is not a non-negative integer', function() return o.tlvs end)
   o = obj(onie_spec(n + 3, { stop = { 0, 0xff } }), onie_img())
   lu.assertEquals(o.tlvs.crc, 0x01020304)
end

function TestTLV:test_wide_headers_and_top_level()
   local spec = ms.tlv {
      name = 't',
      tag = 'u16',
      len = 'u16',
      size = 9,
      endian = 'be',
			     [0x1234] = u8 { name = 'a' }, [7] = str { name = 's' } }
   local o = ms.new(spec, buf('\x12\x34\0\1\9' .. '\0\7\0\0'))
   lu.assertEquals(o.a, 9)
   lu.assertEquals(o.s, '')
   lu.assertErrorMsgContains('tlv with a runtime size needs an enclosing region',
			     function() ms.new(ms.tlv { name = 't', tag = 'u8', len = 'u8', size = 'x', [1] = u8 { name = 'a' } }, buf('')) end)
end

function TestTLV:test_attributes()
   local spec = region { name = 'r', u8 { name = 'n' }, ms.tlv { name = 't', tag = 'u8', len = 'u8', size = 'n', precious = true, [1] = u8 { name = 'a' } } }
   local o = obj(spec, '\3\1\1\5')
   lu.assertStrContains(ms.dumps(o), 't%s+<precious, not read>', true)
   lu.assertNil(o:tolua().t)
   lu.assertEquals(o:tolua{ precious = true }.t, { a = 5 })
   lu.assertEquals(o.t.a, 5)
   local names = {}
   for name, info in pairs(obj(onie_spec(), onie_img()).tlvs) do names[#names + 1] = name .. ':' .. info.tag end
   lu.assertEquals(names, { 'product:33', 'part:34', 'serial:35', 'mac:36', 'num_macs:42', 'vendor:253', 'crc:254' })
end

function TestTLV:test_spec_errors()
   local function t(extra)
      local a = { name = 'x', tag = 'u8', len = 'u8', size = 8, [1] = u8 { name = 'a' } }
      for k, v in pairs(extra) do
	 if v == false then a[k] = nil else a[k] = v end	-- false removes
      end
      return function() return ms.tlv(a) end
   end
   local cases = {
      { "missing 'tag'", t({ tag = false }) },
      { 'tag must be u8, u16 or u32, got u64', t({ tag = 'u64' }) },
      { 'len must be u8, u16 or u32', t({ len = 'x' }) },
      { 'size must be a non-negative integer, a path or a function', t({ size = true }) },
      { 'stop must be an integer or a list of integers', t({ stop = 'x' }) },
      { "unknown attribute 'count'", t({ count = 2 }) },
      { 'tag 0x100 does not fit u8', t({ [0x100] = u8 { name = 'b' } }) },
      { 'x.b: records must be registers, strings or regions', t({ [2] = bits { name = 'b', 0 } }) },
      { 'x.b: records must be registers, strings or regions', t({ [2] = ms.tlv { name = 'b', tag = 'u8', len = 'u8', size = 1 } }) },
      { 'x.b: expect inside a tlv', t({ [2] = u8 { name = 'b', expect = 1 } }) },
      { "duplicate record name 'a'", t({ [2] = u16 { name = 'a' } }) },
      { "field name 'dump' clashes with a method", function() return u16 { name = 'dump' } end },
      { "r.x: size 'n': no field 'n'", function()
	 return region { name = 'r', ms.tlv { name = 'x', tag = 'u8', len = 'u8', size = 'n', [1] = u8 { name = 'a' } } } end },
      { "r.y: follows 'x' whose size is only known at runtime", function()
	 return region { name = 'r', u8 { name = 'n' }, ms.tlv { name = 'x', tag = 'u8', len = 'u8', size = 'n', [1] = u8 { name = 'a' } }, u8 { name = 'y' } } end },
      { 'array of a variable size', function()
	 return region { name = 'r', count = 2, u8 { name = 'n' }, ms.tlv { name = 'x', tag = 'u8', len = 'u8', size = 'n', [1] = u8 { name = 'a' } } } end },
      { 'variant without fixed size', function()
	 return ms.switch { name = 's', on = 'k', [1] = str { name = 'v' } } end },
   }
   for _, c in ipairs(cases) do lu.assertErrorMsgContains(c[1], c[2]) end
   -- a region with a runtime-sized tlv inherits it: nothing may follow
   lu.assertErrorMsgContains("follows 'inner'", function()
      return region { name = 'r', region { name = 'inner', u8 { name = 'n' }, ms.tlv { name = 'x', tag = 'u8', len = 'u8', size = 'n', [1] = u8 { name = 'a' } } }, u8 { name = 'z' } } end)
end

function TestTLV:test_pp_and_cstruct()
   local pp = ms.pps(onie_spec())
   lu.assertStrContains(pp, 'tlvs%s+0x00000b {%?}%s+tag=u8 len=u8 size=total', true)
   lu.assertStrContains(pp, 'tag 0x21: product%s+%-%s+str', true)
   lu.assertStrContains(pp, 'tag 0x24: mac%s+%-%s+bytes%[6%]', true)
   local c = ms.cstruct(onie_spec())
   lu.assertStrContains(c, 'struct __attribute__((packed)) eeprom {')
   lu.assertStrContains(c, 'uint8_t tlvs[];')
   lu.skipIf(not CC, 'no C compiler')
   local ok, msg = compile(c .. [[
_Static_assert(offsetof(struct eeprom, total) == 9, "total");
_Static_assert(offsetof(struct eeprom, tlvs) == 11, "tlvs");
int main(void) { return 0; }
]])
   lu.assertTrue(ok, msg)
end


function TestTLV:test_tlv_repeated_records_roundtrip()
   local o = obj(onie_spec(), onie_img())
   o:fromlua(o:tolua{ raw = true })	-- mac has decode only
   local t = o:tolua{ raw = true }
   t.tlvs.vendor = { '\0\0\9\9', '\0\0\8' }
   o:fromlua(t)
   lu.assertEquals(o:tolua().tlvs.vendor, { '\0\0\9\9', '\0\0\8' })
   lu.assertErrorMsgContains('eeprom.tlvs.vendor: expected a list of 2 values',
			     function() o.tlvs:fromlua({ vendor = '\0\0\1\2' }) end)
end


function TestTLV:test_tlv_str_write_pads()
   local o, be = obj(onie_spec(), onie_img())
   o.tlvs.serial = 'SN1'
   lu.assertEquals(o.tlvs.serial, 'SN1')
   lu.assertEquals(#be:tostring(), #onie_img())
   lu.assertStrContains(be:tostring(), 'SN1\0\0', true)
   lu.assertErrorMsgContains('eeprom.tlvs.serial: expected a string of at most 5 bytes, resizing records is not supported',
			     function() o.tlvs.serial = 'SN12345' end)
end


function TestTLV:test_switch_in_tlv_record()
   lu.assertErrorMsgContains('tlvs.rec: switch inside a tlv record is not supported', function()
      return ms.tlv { name = 'tlvs', tag = 'u8', len = 'u8', size = 8,
		      [1] = region { name = 'rec', u8 { name = 'v' },
				     ms.switch { name = 'd', on = 'v', [0] = u8 { name = 'a' } } } }
   end)
end

------------------------------------------------------------------------
TestWrite = {}

function TestWrite:test_scalars()
   local o, be = obj(region {
      name = 'r',
      u8 { name = 'a' },
      u16 { name = 'b' },
      u32 { name = 'c' },
      u64 { name = 'd' },
      s16 { name = 'e' },
				   f32 { name = 'f' }, f64 { name = 'g' } }, zeros(29))
   o.a, o.b, o.c, o.d, o.e, o.f, o.g = 0xff, 0xbeef, 0xdeadbeef, -1, -2, 0.5, 1e300
   lu.assertEquals(be:tostring(), string.pack('<BI2I4i8i2fd', 0xff, 0xbeef,
					      0xdeadbeef, -1, -2, 0.5, 1e300))
   lu.assertEquals({ o.a, o.b, o.c, o.d, o.e, o.f, o.g },
		   { 0xff, 0xbeef, 0xdeadbeef, -1, -2, 0.5, 1e300 })
end

function TestWrite:test_ranges()
   local o = obj(region { name = 'r', u8 { name = 'a' }, s8 { name = 'b' }, u32 { name = 'c', bits { name = 'x', 0, 2 } } }, zeros(6))
   o.a = -1	-- signed range accepted, stored as two's complement
   lu.assertEquals(o.a, 0xff)
   o.b = 0xff
   lu.assertEquals(o.b, -1)
   lu.assertErrorMsgContains('r.a: value 256 does not fit 8 bits', function() o.a = 256 end)
   lu.assertErrorMsgContains('does not fit 8 bits', function() o.a = -129 end)
   lu.assertErrorMsgContains('r.c.x: value 8 does not fit 3 bits', function() o.c.x = 8 end)
   lu.assertErrorMsgContains('expected integer, got 1.5', function() o.a = 1.5 end)
   lu.assertErrorMsgContains('expected integer, got x', function() o.a = 'x' end)
   o.a = 2.0	-- integral float is fine
   lu.assertEquals(o.a, 2)
end

function TestWrite:test_float_errors()
   local o = obj(f32 { name = 'f', count = 1 }, zeros(4))
   lu.assertErrorMsgContains('expected number', function() o[0] = 'x' end)
end

function TestWrite:test_big_endian()
   local o, be = obj(region { name = 'r', endian = 'be', u16 { name = 'a' }, u32 { name = 'b', bits { name = 'x', 0, 7 } } }, zeros(6))
   o.a = 0x0102
   o.b.x = 0x55
   lu.assertEquals(be:tostring(), '\1\2\0\0\0\x55')
end

function TestWrite:test_str_bytes()
   local o, be = obj(region { name = 'r', str { name = 's', 4 }, bytes { name = 'b', 2 } }, string.rep('x', 6))
   o.s = 'ab'
   o.b = '\1'
   lu.assertEquals(be:tostring(), 'ab\0\0\1\0')
   o.s = 'abcd'
   lu.assertEquals(o.s, 'abcd')
   lu.assertErrorMsgContains('r.s: expected string of at most 4 bytes', function() o.s = 'abcde' end)
   lu.assertErrorMsgContains('expected string', function() o.s = 5 end)
end

function TestWrite:test_enum_and_encode()
   local o = obj(region {
      name = 'r',
      u8 { name = 'm', enum = { [0] = 'off', 'on' } },
      u16 {
	 name = 'mv',
	 decode = function(v) return v / 1000 end,
		 encode = function(v) return math.floor(v * 1000 + 0.5) end },
   }, zeros(3))
   o.m = 'on'
   lu.assertEquals(o.m, 'on')
   o.m = 0	-- raw numbers still accepted
   lu.assertEquals(o.m, 'off')
   lu.assertErrorMsgContains("r.m: unknown enum value 'maybe'", function() o.m = 'maybe' end)
   o.mv = 1.5
   lu.assertEquals(o.mv, 1.5)
end

function TestWrite:test_rmw()
   local o, be = obj(u32 { name = 'r', bits { name = 'a', 0 }, bits { name = 'b', 4, 7 } }, string.pack('<I4', 0xffff0000))
   o.b = 5
   lu.assertEquals(be:read(0, 4), 0xffff0050)	-- unnamed bits preserved
   o.a = 1
   lu.assertEquals(be:read(0, 4), 0xffff0051)
end

function TestWrite:test_raw_write()
   local o, be = obj(u32 { name = 'r', bits { name = 'a', 0 } }, zeros(4))
   o(0xdeadbeef)
   lu.assertEquals(be:read(0, 4), 0xdeadbeef)
   lu.assertErrorMsgContains('does not fit 32 bits', function() o(1 << 32) end)
   o:fromlua(7)	-- integer to a register with bits is a raw write
   lu.assertEquals(o(), 7)
end

function TestWrite:test_read_only()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertErrorMsgContains('soc.uart[0].rbr: read-only', function() soc.uart[0].rbr = 1 end)
   lu.assertErrorMsgContains('soc.uart[0].lsr.dr: read-only', function() soc.uart[0].lsr.dr = 1 end)
   lu.assertErrorMsgContains('soc.uart[0].lsr: read-only', function() soc.uart[0].lsr(1) end)
   lu.assertErrorMsgContains('soc.cfg.id: read-only', function() soc.cfg.id = 1 end)
   local ro = obj(region { name = 'r', access = 'ro', u8 { name = 'a' } }, zeros(1))
   lu.assertErrorMsgContains('r.a: read-only', function() ro.a = 1 end)
end

function TestWrite:test_ro_bit_written_back_unchanged()
   local soc, be = obj(soc_spec(), soc_mem())
   soc.cfg.div = 0x33
   lu.assertEquals(be:read(0x400, 4), 0x00423301)
end

function TestWrite:test_precious()
   local o, be = obj(u32 { name = 'st', precious = true, bits { name = 'a', 0 }, bits { name = 'b', 1, 31 } }, zeros(4))
   lu.assertErrorMsgContains('st: read-modify-write of a precious register',
			     function() o.a = 1 end)
   o:fromlua({ a = 1, b = 3 })	-- all bits covered: no read needed
   lu.assertEquals(be:read(0, 4), 7)
   o(0)
   lu.assertEquals(be:read(0, 4), 0)
end

function TestWrite:test_precious_full_write_does_not_read()
   local be = logged(zeros(4))
   local o = ms.new(u32 { name = 'st', bits { name = 'a', 0, 15 }, bits { name = 'b', 16, 31, precious = true } }, be)
   o:fromlua({ a = 1, b = 2 })
   lu.assertEquals(be.log, { 'w@0=20001' })
end

function TestWrite:test_write_only_shadow()
   local be = logged(zeros(4))
   local o = ms.new(u32 { name = 'w', access = 'wo', reset = 0xf0, bits { name = 'a', 0 }, bits { name = 'b', 4, 7 } }, be)
   o.a = 1
   o.b = 2
   o(0x100)
   o.a = 1
   lu.assertEquals(be.log, { 'w@0=f1', 'w@0=21', 'w@0=100', 'w@0=101' })
end

function TestWrite:test_write_only_default_reset()
   local o, be = obj(u32 { name = 'w', access = 'wo', bits { name = 'a', 0 } }, string.pack('<I4', 0xff))
   o.a = 1
   lu.assertEquals(be:read(0, 4), 1)
end

function TestWrite:test_table_writes()
   local soc, be = obj(soc_spec(), zeros(0x408))
   soc.uart[2].ier = { mode = 'dma', erbfi = 1 }
   lu.assertEquals(be:read(0x204, 4), 0x21)
   soc.uart = { [0] = { ier = { mode = 'irq' } }, [3] = { ier = { erbfi = 1 } } }
   lu.assertEquals(be:read(0x004, 4), 0x10)
   lu.assertEquals(be:read(0x304, 4), 1)
   soc.uart[1] = { ier = 5 }
   lu.assertEquals(be:read(0x104, 4), 5)
end

function TestWrite:test_table_write_one_access_per_register()
   local be = logged(zeros(0x408))
   local soc = ms.new(soc_spec(), be)
   soc.uart[2].ier = { mode = 'dma', erbfi = 1 }
   lu.assertEquals(be.log, { 'r@204', 'w@204=21' })
end

function TestWrite:test_write_order_follows_spec()
   local be = logged(zeros(3))
   local o = ms.new(region { name = 'r', u8 { name = 'c' }, u8 { name = 'a' }, u8 { name = 'b' } }, be)
   o:fromlua({ a = 1, b = 2, c = 3 })
   lu.assertEquals(be.log, { 'w@0=3', 'w@1=1', 'w@2=2' })
end

function TestWrite:test_scalar_array()
   local o, be = obj(region { name = 'r', u8 { name = 'v', count = 3 } }, zeros(3))
   o.v[1] = 7
   o.v = { [0] = 1, [2] = 3 }
   lu.assertEquals(be:tostring(), '\1\7\3')
end

function TestWrite:test_table_write_errors()
   local soc = obj(soc_spec(), zeros(0x408))
   lu.assertErrorMsgContains("soc.uart[0].ier: no field 'foo'", function() soc.uart[0].ier = { foo = 1 } end)
   lu.assertErrorMsgContains("soc: no field 'foo'", function() soc:fromlua({ foo = 1 }) end)
   lu.assertErrorMsgContains('index 4 out of range', function() soc.uart = { [4] = {} } end)
   lu.assertErrorMsgContains('expected table indexed 0..3', function() soc.uart = 1 end)
   lu.assertErrorMsgContains('soc: unexpected number', function() soc:fromlua(1) end)
   lu.assertErrorMsgContains('soc.uart[0].ier.mode: unknown enum', function()
      soc.uart[0].ier = { mode = 'x' } end)
end

function TestWrite:test_failed_table_write_writes_nothing()
   local be = logged(zeros(0x408))
   local soc = ms.new(soc_spec(), be)
   pcall(function() soc.uart[0].ier = { mode = 'dma', foo = 1 } end)
   lu.assertEquals(be.log, {})
end

function TestWrite:test_lookup_write()
   local soc, be = obj(soc_spec(), zeros(0x408))
   soc:lookup('uart[3].ier.erbfi', 1)
   lu.assertEquals(be:read(0x304, 4), 1)
   soc:lookup('temp', -1)
   lu.assertEquals(soc.temp, -1)
end

------------------------------------------------------------------------
TestToLua = {}

function TestToLua:test_default()
   local soc = obj(soc_spec(), soc_mem())
   local t = soc:tolua()
   lu.assertEquals(t.uart[1], { ier = { erbfi = 1, mode = 'dma' } })
   lu.assertEquals(t.uart[0], { ier = { erbfi = 0, mode = 'off' } })
   lu.assertEquals(t.cfg, { en = 1, div = 10, id = 0x42 })
   lu.assertEquals(t.ver, 0x0102)
   lu.assertEquals(t.temp, -10)
end

function TestToLua:test_skips_precious_without_reading()
   local be = logged(soc_mem())
   local soc = ms.new(soc_spec(), be)
   soc:tolua()
   for i = 0, 3 do
      lu.assertEquals(be:reads(i * 0x100), 0, 'rbr')
      lu.assertEquals(be:reads(i * 0x100 + 0x14), 0, 'lsr')
      lu.assertEquals(be:reads(i * 0x100 + 0x18), 0, 'thr')
      lu.assertEquals(be:reads(i * 0x100 + 0x1c), 0, 'rsv')
      lu.assertEquals(be:reads(i * 0x100 + 0x4), 1, 'ier')
   end
   lu.assertEquals(be:reads(0x400), 1)
end

function TestToLua:test_options()
   local soc = obj(soc_spec(), soc_mem())
   local t = soc:tolua({ precious = true })
   lu.assertEquals(t.uart[1].rbr, 0x41)
   lu.assertEquals(t.uart[1].lsr, { dr = 1, oe = 1 })
   t = soc:tolua({ reserved = true })
   lu.assertEquals(t.uart[1].rsv, 0)
   lu.assertEquals(t.cfg.pad, 0)
   t = soc:tolua({ raw = true })
   lu.assertEquals(t.uart[1].ier.mode, 2)
   t = soc:tolua({ access = 'rw' })
   lu.assertEquals(t.cfg, { en = 1, div = 10 })
   lu.assertNil(t.uart[1].lsr)
   t = soc:tolua({ access = 'ro', precious = true })
   lu.assertEquals(t.uart[1], { rbr = 0x41, lsr = { dr = 1, oe = 1 } })
   lu.assertEquals(t.cfg, { id = 0x42 })
end

function TestToLua:test_filter_function()
   local soc = obj(soc_spec(), soc_mem())
   local seen = {}
   local t = soc:tolua({ filter = function(spec, env)
      seen[spec.name] = env.access
      return spec.name == 'div' or spec.name == 'temp'
   end })
   lu.assertEquals(t, { cfg = { div = 10 }, temp = -10 })
   lu.assertEquals(seen.id, 'ro')	-- env holds the inherited access
   lu.assertEquals(seen.erbfi, 'rw')
end

function TestToLua:test_explicit_target_reads_precious()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertEquals(soc.uart[1].lsr:tolua(), { dr = 1, oe = 1 })
   local arr = obj(u32 { name = 'v', count = 2, precious = true }, string.pack('<I4I4', 1, 2))
   lu.assertEquals(arr:tolua(), { [0] = 1, [1] = 2 })
end

function TestToLua:test_subtrees_and_scalars()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertEquals(soc.uart[1]:tolua(), { ier = { erbfi = 1, mode = 'dma' } })
   lu.assertEquals(#soc.uart:tolua(), 3)	-- keys 0..3: # counts 1..3
   lu.assertEquals(soc.uart:tolua()[0].ier.mode, 'off')
   lu.assertEquals(soc.cfg:tolua(), { en = 1, div = 10, id = 0x42 })
   local s = obj(u16 { name = 'x' }, '\5\0')
   lu.assertEquals(s:tolua(), 5)
end

function TestToLua:test_option_errors()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertErrorMsgContains("unknown option 'valueable'", function() soc:tolua({ valueable = true }) end)
   lu.assertErrorMsgContains("unknown option 'acces'", function() soc:dump({ acces = 'rw' }) end)
   lu.assertErrorMsgContains("unknown option 'x'", function() ms.dumps(soc, { x = 1 }) end)
   lu.assertErrorMsgContains('option access must be ro, rw or wo', function() soc:tolua({ access = 'r' }) end)
   lu.assertErrorMsgContains('option filter must be a function', function() soc:tolua({ filter = true }) end)
   lu.assertErrorMsgContains('options must be a table', function() soc:tolua('rw') end)
end

function TestToLua:test_empty_is_nil()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertNil(soc:tolua({ filter = function() return false end }))
   lu.assertNil(obj(u32 { name = 'w', access = 'wo' }, zeros(4)):tolua())
   lu.assertNil(obj(region { name = 'r', reserved = true, u8 { name = 'a' } }, zeros(1)):tolua())
end

function TestToLua:test_roundtrip()
   local src = obj(soc_spec(), soc_mem())
   local saved = src:tolua({ access = 'rw' })
   local dst, be = obj(soc_spec(), zeros(0x408))
   dst:fromlua(saved)
   lu.assertEquals(dst:tolua({ access = 'rw' }), saved)
   lu.assertEquals(dst.cfg.id, 0)	-- ro not written
   lu.assertEquals(be:read(0x100, 4), 0)	-- precious not touched
end

function TestToLua:test_roundtrip_raw()
   local src = obj(soc_spec(), soc_mem())
   local dst = obj(soc_spec(), zeros(0x408))
   dst:fromlua(src:tolua({ access = 'rw', raw = true }))
   lu.assertEquals(dst.uart[1].ier.mode, 'dma')
end

function TestToLua:test_fromlua_rejects_ro()
   local src = obj(soc_spec(), soc_mem())
   local dst = obj(soc_spec(), zeros(0x408))
   lu.assertErrorMsgContains('read-only', function() dst:fromlua(src:tolua()) end)
end

function TestToLua:test_eeprom()
   local function mac(s) return (s:gsub('.', function(c) return ('%02x:'):format(c:byte()) end):sub(1, -2)) end
   local spec = region {
      name = 'board',
      endian = 'be',
      str { name = 'magic', 4 },
      u16 { name = 'version' },
      str { name = 'serial', 8 },
      bytes { name = 'mac', 6, decode = mac },
      f32 { name = 'gain', endian = 'le' },
      u32 { name = 'crc' },
   }
   local img = 'BRD1' .. string.pack('>I2', 3) .. 'SN123\0\0\0' .. '\0\17\34\51\68\85'
      .. string.pack('<f', 1.5) .. string.pack('>I4', 0xdeadbeef)
   local ee, be = obj(spec, img)
   lu.assertEquals(ee:tolua(), { magic = 'BRD1', version = 3, serial = 'SN123',
				 mac = '00:11:22:33:44:55', gain = 1.5, crc = 0xdeadbeef })
   ee:fromlua({ serial = 'X9', version = 4 })
   lu.assertEquals(be:tostring():sub(5, 14), '\0\4X9\0\0\0\0\0\0')
end


function TestToLua:test_fromlua_nil_is_noop()
   local be = logged(zeros(1))
   local o = ms.new(region { name = 'r', access = 'ro', u8 { name = 'a' } }, be)
   local saved = o:tolua{ access = 'rw' }
   lu.assertNil(saved)
   be:clear()
   o:fromlua(saved)
   lu.assertEquals(be.log, {})
end

------------------------------------------------------------------------
TestVolatile = {}

function TestVolatile:test_default_rereads()
   local be = logged(soc_mem())
   local soc = ms.new(soc_spec(), be)
   local _ = soc.uart[1].ier.erbfi, soc.uart[1].ier.mode
   lu.assertEquals(be:reads(0x104), 2)
end

function TestVolatile:test_nonvolatile_caches()
   local be = logged(soc_mem())
   local soc = ms.new(soc_spec(), be)
   local _ = soc.cfg.en, soc.cfg.div, soc.cfg.id, soc.cfg()
   lu.assertEquals(be:reads(0x400), 1)
   be.be:write(0x400, 4, 0)	-- change behind its back
   lu.assertEquals(soc.cfg.div, 10)
   soc:refresh()
   lu.assertEquals(soc.cfg.div, 0)
   lu.assertEquals(be:reads(0x400), 2)
end

function TestVolatile:test_write_updates_cache()
   local be = logged(soc_mem())
   local soc = ms.new(soc_spec(), be)
   soc.cfg.div = 0x33	-- reads once for rmw, then caches the result
   lu.assertEquals(soc.cfg.div, 0x33)
   lu.assertEquals(soc.cfg(), 0x00423301)
   lu.assertEquals(be:reads(0x400), 1)
end

function TestVolatile:test_inherited_and_overridden()
   local be = logged(zeros(8))
   local o = ms.new(region { name = 'r', volatile = false, u32 { name = 'a' }, u32 { name = 'b', volatile = true } }, be)
   local _ = o.a, o.a, o.b, o.b
   lu.assertEquals(be:reads(0), 1)
   lu.assertEquals(be:reads(4), 2)
end

function TestVolatile:test_refresh_from_any_object()
   local be = logged(soc_mem())
   local soc = ms.new(soc_spec(), be)
   local _ = soc.cfg.en
   soc.uart[0]:refresh()	-- cache is per ms.new() tree
   _ = soc.cfg.en
   lu.assertEquals(be:reads(0x400), 2)
end


-- one selector, variants of different widths and endians at offset 1
local function overlap_spec()
   return region {
      name = 'r',
      volatile = false,
      u8 { name = 'v' },
      ms.switch {
	 name = 'd',
	 on = 'v',
	 [1] = region { name = 'a', u32 { name = 'x' } },
	 [2] = region { name = 'b', u16 { name = 'y' }, u16 { name = 'z' } },
	 [3] = region { name = 'c', str { name = 's', 4 } },
	 [4] = region { name = 'e', endian = 'be', u32 { name = 'x' } },
      },
   }
end

function TestVolatile:test_cache_width_endian_and_str()
   local o = obj(overlap_spec(), '\1' .. string.pack('<I4', 0x11223344))
   lu.assertEquals(o.d.x, 0x11223344)
   o.v = 2
   lu.assertEquals(o.d.y, 0x3344)
   o.v = 3
   o.d.s = 'abcd'
   o.v = 1
   lu.assertEquals(o.d.x, 0x64636261)
   o.v = 4
   lu.assertEquals(o.d.x, 0x61626364)
   o.d.x = 0x01020304
   o.v = 2
   lu.assertEquals({ o.d.y, o.d.z }, { 0x0201, 0x0403 })
end

------------------------------------------------------------------------
TestFields = {}

function TestFields:test_region()
   local be = logged(soc_mem())
   local soc = ms.new(soc_spec(), be)
   local got = {}
   for name, info in pairs(soc.uart[1]) do
      got[#got + 1] = ('%s:%x:%s:%s'):format(name, info.off, info.access, tostring(info.precious))
   end
   lu.assertEquals(got, { 'rbr:100:ro:true', 'ier:104:rw:false', 'lsr:114:ro:true',
			  'thr:118:wo:false', 'rsv:11c:rw:false' })
   lu.assertEquals(be.log, {})
end

function TestFields:test_bits_and_info()
   local soc = obj(soc_spec(), soc_mem())
   local got = {}
   for name, info in soc.cfg:fields() do got[name] = info end
   lu.assertEquals(got.div.lo, 8)
   lu.assertEquals(got.div.hi, 15)
   lu.assertEquals(got.id.access, 'ro')
   lu.assertTrue(got.pad.reserved)
   local soc2 = obj(soc_spec(), soc_mem())
   for name, info in soc2:fields() do
      if name == 'uart' then lu.assertEquals(info.count, 4) end
   end
end

function TestFields:test_array()
   local soc = obj(soc_spec(), soc_mem())
   local got = {}
   for i, info in pairs(soc.uart) do got[#got + 1] = ('%d:%x'):format(i, info.off) end
   lu.assertEquals(got, { '0:0', '1:100', '2:200', '3:300' })
end

function TestFields:test_scalar_has_none()
   local o = obj(u32 { name = 'x' }, zeros(4))
   for _ in pairs(o) do lu.fail('unexpected field') end
end

------------------------------------------------------------------------
TestDump = {}

function TestDump:test_format()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertEquals(ms.dumps(soc.uart[1]), table.concat({
      'uart[1]',
      '  rbr                            <precious, not read>',
      '  ier                            = 0x00000021',
      '    erbfi                        = 1',
      '    mode                         = dma (0x2)',
      '  lsr                            <precious, not read>',
   }, '\n'))
end

function TestDump:test_values()
   local o = obj(region {
      name = 'r',
      u16 { name = 'h' }, s8 { name = 'n' }, f32 { name = 'f' }, str { name = 's', 3 }, bytes { name = 'b', 2 },
      u32 { name = 'r', bits { name = 'small', 0, 3 }, bits { name = 'big', 4, 11 } },
   }, string.pack('<I2i1f', 0xab, -3, 0.5) .. 'hi\0' .. '\1\255' .. string.pack('<I4', 0xab9))
   local d = ms.dumps(o)
   lu.assertStrContains(d, 'h                              = 0x00ab')
   lu.assertStrContains(d, 'n                              = -3 (0xfd)')
   lu.assertStrContains(d, 'f                              = 0.5 (0x3f000000)')
   lu.assertStrContains(d, 's                              = "hi"')
   lu.assertStrContains(d, 'b                              = 01ff')
   lu.assertStrContains(d, 'small                        = 9')
   lu.assertStrContains(d, 'big                          = 0xab')
end

function TestDump:test_options_and_print()
   local soc = obj(soc_spec(), soc_mem())
   lu.assertStrContains(ms.dumps(soc, { precious = true }), 'rbr                        = 0x00000041')
   lu.assertEquals(ms.dumps(soc, { filter = function() return false end }), '')
   local out = {}
   local print0 = print
   print = function(s) out[#out + 1] = s end
   soc.cfg:dump()
   print = print0
   lu.assertEquals(out[1], ms.dumps(soc.cfg))
   lu.assertStrContains(out[1], 'cfg                              = 0x00420a01')
end

------------------------------------------------------------------------
TestPP = {}

function TestPP:test_structure()
   lu.assertEquals(ms.pps(uart_t('uart', { count = 2 })), table.concat({
      'uart[2]                          0x000000 {0x20}   stride=0x100',
      '  rbr                            0x000000 u32      ro precious',
      '  ier                            0x000004 u32',
      '    erbfi                                 [0]',
      '    mode                                  [5:4]    enum',
      '  lsr                            0x000014 u32      ro precious',
      '    dr                                    [0]',
      '    oe                                    [1]      precious',
      '  thr                            0x000018 u32      wo',
      '  rsv                            0x00001c u32      reserved',
   }, '\n'))
end

function TestPP:test_object_offsets_and_attrs()
   local soc = obj(soc_spec(), soc_mem())
   local s = ms.pps(soc.uart[2])
   lu.assertStrContains(s, 'ier                            0x000204 u32')
   local o = obj(region { name = 'r', str { name = 's', 4, doc = 'name' }, u8 { name = 'v', endian = 'be', decode = tostring } }, zeros(5))
   s = ms.pps(o)
   lu.assertStrContains(s, 's                              0x000000 str[4]   -- name')
   lu.assertStrContains(s, 'v                              0x000004 u8       be decode')
end

------------------------------------------------------------------------
TestCStruct = {}

function TestCStruct:test_text()
   lu.assertEquals(ms.cstruct(u32 { name = 'r', bits { name = 'a', 1 }, bits { name = 'b', 4, 5, access = 'ro' } }), table.concat({
      '/* bitfield order: GCC on a little-endian host */',
      'union {',
      '\tuint32_t raw;',
      '\tstruct {',
      '\t\tuint32_t :1;',
      '\t\tuint32_t a:1;',
      '\t\tuint32_t :2;',
      '\t\tuint32_t b:2;\t/* ro */',
      '\t\tuint32_t :26;',
      '\t};',
      '} r;',
   }, '\n') .. '\n')
   lu.assertEquals(ms.cstruct(u16 { name = 'x' }), 'uint16_t x;\n')
   lu.assertEquals(ms.cstruct(str { name = 's', 4, count = 2 }), 'char s[2][4];\n')
end

function TestCStruct:test_packed_only_when_misaligned()
   lu.assertNotStrContains(ms.cstruct(soc_spec()), 'packed')
   local c = ms.cstruct(region { name = 'p', u8 { name = 'a' }, u16 { name = 'b' }, region { name = 'in', u8 { name = 'x' }, u32 { name = 'y' } } })
   lu.assertStrContains(c, 'struct __attribute__((packed)) p {')
   lu.assertStrContains(c, 'struct __attribute__((packed)) {')
   lu.skipIf(not CC, 'no C compiler')
   local ok, msg = compile(c .. [[
_Static_assert(offsetof(struct p, b) == 1, "b");
_Static_assert(offsetof(struct p, in.y) == 4, "y");
_Static_assert(sizeof(struct p) == 8, "size");
int main(void) { return 0; }
]])
   lu.assertTrue(ok, msg)
end

function TestCStruct:test_padding_error()
   local r = region { name = 'r', u32 { name = 'a', count = 2, stride = 8 }, u32 { name = 'b' } }
   lu.assertErrorMsgContains('r.b lies in the stride padding', function() ms.cstruct(r) end)
end

function TestCStruct:test_compiles_and_matches_layout()
   lu.skipIf(not CC, 'no C compiler')
   local ee = region { name = 'ee', str { name = 'magic', 4 }, bytes { name = 'mac', 6, count = 2 }, f64 { name = 'g', at = 0x10 } }
   local ok, msg = compile(ms.cstruct(soc_spec()) .. ms.cstruct(ee) .. [[
_Static_assert(sizeof(struct soc) == 0x408, "soc size");
_Static_assert(offsetof(struct soc, uart[1].ier) == 0x104, "ier");
_Static_assert(offsetof(struct soc, uart[1].lsr) == 0x114, "lsr");
_Static_assert(offsetof(struct soc, uart[3].rsv) == 0x31c, "rsv");
_Static_assert(offsetof(struct soc, cfg) == 0x400, "cfg");
_Static_assert(offsetof(struct soc, ver) == 0x404, "ver");
_Static_assert(offsetof(struct soc, temp) == 0x406, "temp");
_Static_assert(offsetof(struct ee, mac[1]) == 10, "mac");
_Static_assert(offsetof(struct ee, g) == 0x10, "g");
int main(void) {
	struct soc s = { 0 };
	s.cfg.raw = 0x00420a01;
	s.uart[1].ier.raw = 0x21;
	return !(s.cfg.div == 10 && s.cfg.id == 0x42 && s.uart[1].ier.mode == 2);
}
]])
   lu.assertTrue(ok, msg)
end


function TestCStruct:test_cstruct_unsigned_bitfields()
   local c = ms.cstruct(s16 { name = 't', bits { name = 'f', 0, 3 } })
   lu.assertStrContains(c, 'int16_t raw;')
   lu.assertStrContains(c, 'uint16_t f:4;')
   lu.assertNotStrContains(c, '\tint16_t f:4;')
end

------------------------------------------------------------------------
TestBackend = {}

function TestBackend:test_buffer()
   local be = buf(zeros(8))
   be:write(2, 2, 0xbeef)
   lu.assertEquals(be:read(2, 2), 0xbeef)
   be:write(0, 8, -1)
   lu.assertEquals(be:read(0, 8), -1)
   lu.assertEquals(#be:tostring(), 8)
   lu.assertErrorMsgContains('buffer: access 0x7+2 out of range (size 0x8)', function() be:read(7, 2) end)
   lu.assertErrorMsgContains('out of range', function() be:write(8, 1, 0) end)
   lu.assertErrorMsgContains('out of range', function() be:read(-1, 1) end)
end

function TestBackend:test_new_errors()
   lu.assertErrorMsgContains('expected a backend', function() ms.new(u8 { name = 'x' }, {}) end)
   lu.assertErrorMsgContains('expected a backend', function() ms.new(u8 { name = 'x' }) end)
   lu.assertErrorMsgContains('expected a backend', function() ms.new(u8 { name = 'x' }, io.stdout) end)
   lu.assertErrorMsgContains('bits need an enclosing region or register', function()
      ms.new(bits { name = 'b', 0 }, buf('\0')) end)
   lu.assertErrorMsgContains('not a memspec node', function() ms.new({}, buf('\0')) end)
end

function TestBackend:test_argument_errors()
   lu.assertErrorMsgContains('base must be a non-negative integer', function() ms.new(u8 { name = 'x' }, buf('\0'), -1) end)
   lu.assertErrorMsgContains('base must be a non-negative integer', function() ms.new(u8 { name = 'x' }, buf('\0'), '4') end)
   lu.assertErrorMsgContains('buffer: expected a string', function() ms.buffer(5) end)
   local o = obj(u8 { name = 'x' }, '\0')
   lu.assertErrorMsgContains('path must be a string', function() o:lookup(1) end)
end


function TestBackend:test_devmem_wrapper()
   local calls, args = {}, nil
   local fake = {
      read_u8 = function(_, off) calls[#calls + 1] = 'r8@' .. off; return 1 end,
      read_u16 = function(_, off) calls[#calls + 1] = 'r16@' .. off; return 2 end,
      read_u32 = function(_, off) calls[#calls + 1] = 'r32@' .. off; return 3 end,
      read_u64 = function(_, off) calls[#calls + 1] = 'r64@' .. off; return 4 end,
      write_u32 = function(_, off, v) calls[#calls + 1] = 'w32@' .. off .. '=' .. v end,
   }
   local saved = package.loaded.devmem
   package.loaded.devmem = { new = function(...) args = { ... }; return fake end }
   local be = ms.devmem('/dev/mem', 0x1000, 16)
   package.loaded.devmem = saved
   lu.assertEquals(args, { '/dev/mem', 0x1000, 16 })
   local o = ms.new(region { name = 'r', u8 { name = 'a' }, u16 { name = 'b', at = 2 }, u32 { name = 'c' }, u64 { name = 'd' } }, be)
   lu.assertEquals({ o.a, o.b, o.c, o.d }, { 1, 2, 3, 4 })
   o.c = 9
   lu.assertEquals(calls, { 'r8@0', 'r16@2', 'r32@4', 'r64@8', 'w32@4=9' })
end

local okdm, devmem = pcall(require, 'devmem')

function TestBackend:test_devmem()
   lu.skipIf(not okdm, 'devmem not found, set LUA_CPATH')
   local file = os.tmpname()
   local fh = io.open(file, 'wb'); fh:write(zeros(0x1000)); fh:close()
   local m = devmem.new(file, 0, 0x408)
   local soc = ms.new(soc_spec(), ms.devmem(file, 0, 0x408))
   soc.uart[1].ier = { mode = 'dma', erbfi = 1 }
   soc.cfg.div = 0x55
   soc.temp = -2
   soc.ver = 0x0102
   lu.assertEquals(m:read_u32(0x104), 0x21)
   lu.assertEquals(m:read_u16(0x404), 0x0201)
   lu.assertEquals(soc.cfg(), 0x5500)
   lu.assertEquals(soc.temp, -2)
   lu.assertEquals(soc:tolua().uart[1].ier.mode, 'dma')
   local wrapped = ms.new(u32 { name = 'x' }, ms.devmem(file, 0x104, 4))
   lu.assertEquals(wrapped(), 0x21)
   os.remove(file)
end

--
-- bits outside a register: packed bit by bit, endian le
--

TestBitLayout = {}

-- id header: 64 bits of fields, then a 2 and an 8 bit field
local function hdr_spec(...)
   return region {
      name = 'id',
      endian = 'le',
      bits { name = 'manufacturer', width = 14 },
      bits { name = 'model', width = 15 },
      bits { name = 'ver_letter', width = 5 },
      bits { name = 'ver_number', width = 6 },
      bits { name = 'serial', width = 24 },
      bits { name = 'sel', width = 2 },
      bits { name = 'tid', width = 8 },
      ...
   }
end

local HDR = { manufacturer = 0x1234, model = 0x5678, ver_letter = 7, ver_number = 33,
	      serial = 0xabcdef, sel = 3, tid = 0x5a }

local function hdr_bytes()
   local h = HDR
   local v = h.manufacturer | h.model << 14 | h.ver_letter << 29 | h.ver_number << 34
      | h.serial << 40
   return string.pack('<i8<I2', v, h.sel | h.tid << 2)
end

-- reference: bit i is bit i % 8 of byte i // 8, counted from the lsb and
-- lsb first (le) or from the msb and msb first (be)
local function refbits(s, pos, n, endian)
   local v = 0
   if endian == 'be' then
      for b = pos, pos + n - 1 do
	 v = v << 1 | (s:byte(b // 8 + 1) >> (7 - b % 8)) & 1
      end
      return v
   end
   for i = 0, n - 1 do
      local b = pos + i
      v = v | (((s:byte(b // 8 + 1) >> (b % 8)) & 1) << i)
   end
   return v
end

function TestBitLayout:test_read()
   local o = obj(hdr_spec(), hdr_bytes())
   for k, v in pairs(HDR) do lu.assertEquals(o[k], v, k) end
   lu.assertEquals(o:tolua(), HDR)
   lu.assertEquals(hdr_spec().size, 10)
end

function TestBitLayout:test_write_keeps_neighbours()
   local be = logged(hdr_bytes())
   local o = ms.new(hdr_spec(), be)
   o.model = 0x1111			-- bits 14..28: bytes 1..3
   lu.assertEquals(be.log, { 'r@1', 'r@3', 'w@1=' .. ('%x'):format(be.be.s:byte(2)),
			     'w@2=' .. ('%x'):format(be.be.s:byte(3)),
			     'w@3=' .. ('%x'):format(be.be.s:byte(4)) })
   local want = {}
   for k, v in pairs(HDR) do want[k] = v end
   want.model = 0x1111
   lu.assertEquals(o:tolua(), want)
   be:clear()
   o.serial = 0x123456			-- bits 40..63: whole bytes, no read
   lu.assertEquals(#be.log, 3)
   for _, e in ipairs(be.log) do lu.assertStrContains(e, 'w@') end
end

function TestBitLayout:test_random_layouts()
   math.randomseed(42)
   for n = 1, 100 do
      local endian = n % 2 == 0 and 'le' or 'be'
      local f, nb = {}, 0
      for i = 1, math.random(1, 12) do
	 local w = math.random(1, 64)
	 f[#f + 1] = bits { name = 'f' .. i, width = w }
	 nb = nb + w
      end
      local spec = region { name = 'r', endian = endian, table.unpack(f) }
      local t = {}
      for i = 1, (nb + 7) // 8 do t[i] = string.char(math.random(0, 255)) end
      local o, be = obj(spec, table.concat(t))
      local function check()
	 local pos = 0
	 for _, b in ipairs(f) do
	    lu.assertEquals(o[b.name], refbits(be.s, pos, b.nbits, endian))
	    pos = pos + b.nbits
	 end
      end
      check()
      for _, b in ipairs(f) do
	 local before = o:tolua()
	 local v = math.random(0, math.maxinteger) & ((1 << b.nbits) - 1)
	 if b.nbits == 64 then v = math.random(0, 0xffffffff) << 32 | math.random(0, 0xffffffff) end
	 o[b.name] = v
	 before[b.name] = v
	 lu.assertEquals(o:tolua(), before)
	 check()
      end
   end
end

function TestBitLayout:test_packed_and_unaligned_str()
   local spec = region {
      name = 'r',
      endian = 'le',
      bits { name = 'p', width = 3 },
      str { name = 't', 5, charbits = 7 },	-- bits 3..37
   }
   lu.assertEquals(spec.size, 5)
   local o, be = obj(spec, zeros(5))
   o.p = 5
   o.t = 'Hi'
   lu.assertEquals(o.t, 'Hi')
   lu.assertEquals(o.p, 5)
   lu.assertEquals(refbits(be.s, 3, 7), ('H'):byte())
   lu.assertEquals(refbits(be.s, 10, 7), ('i'):byte())
   lu.assertErrorMsgContains('at most 5 characters', function() o.t = 'abcdef' end)
   lu.assertErrorMsgContains('does not fit 7 bits', function() o.t = '\200' end)
   -- 8 bit characters at bit 4
   local o2, be2 = obj(region { name = 'r', endian = 'le', bits { name = 'p', width = 4 },
				str { name = 's', 2 } }, zeros(3))
   o2.s = 'AB'
   lu.assertEquals(be2.s, '\x10\x24\x04')
   lu.assertEquals(o2.s, 'AB')
end

function TestBitLayout:test_switch_at_bit_offset()
   local spec = region {
      name = 'r',
      endian = 'le',
      bits { name = 'kind', width = 1 },
      ms.switch {
	 name = 'v',
	 on = 'kind',
	 [0] = region { name = 'a', bits { name = 'x', width = 3 } },
	 [1] = region { name = 'b', bits { name = 'y', width = 5 } },
      },
      bits { name = 'z', width = 4 },	-- after the largest variant: bit 6
   }
   -- kind = 1, y = 22, z = 0xb
   local o = obj(spec, string.pack('<I2', 1 | 22 << 1 | 0xb << 6))
   lu.assertEquals(o.v.y, 22)
   lu.assertEquals(o.z, 0xb)
   lu.assertStrContains(tostring(o.v), '@0x0:1')
   o.kind = 0
   lu.assertEquals(o.v.x, 22 & 7)
   lu.assertEquals(o:tolua(), { kind = 0, v = { x = 6 }, z = 0xb })
end

function TestBitLayout:test_expect_and_verify()
   lu.assertNotNil(obj(hdr_spec(bits { name = 'k', width = 6, expect = 0 }), hdr_bytes() .. '\0'))
   lu.assertErrorMsgContains('id.tid: expected 0x5b, got 0x5a', function()
      local s = hdr_spec()
      s.byname.tid.spec.expect, s._hasexpect, s.byname.tid.spec._hasexpect = 0x5b, true, true
      ms.new(s, buf(hdr_bytes()))
   end)
end

function TestBitLayout:test_round_trip_and_tlv_record()
   local o = obj(hdr_spec(), hdr_bytes())
   local o2, be2 = obj(hdr_spec(), zeros(10))
   o2:fromlua(o:tolua())
   lu.assertEquals(be2.s, hdr_bytes())
   local t = obj(ms.tlv { name = 't', tag = 'u8', len = 'u8', size = 3,
			  [1] = region { name = 'r', bits { name = 'a', width = 4 },
					 bits { name = 'b', width = 4 } } }, '\1\1\x5a')
   lu.assertEquals(t.r.a, 0xa)
   lu.assertEquals(t.r.b, 0x5)
end

function TestBitLayout:test_precious_and_access()
   local o = obj(region { name = 'r', endian = 'le', precious = true,
			  bits { name = 'a', width = 4 }, bits { name = 'b', width = 12 } }, zeros(2))
   lu.assertErrorMsgContains('read-modify-write of a precious or write-only field', function() o.a = 1 end)
   lu.assertEquals(o:tolua(), {})		-- precious: not read, as registers
   local be2 = logged('\x21\x00')
   local o2 = ms.new(region { name = 'r', endian = 'le', bits { name = 'a', width = 8, access = 'ro' },
			      bits { name = 'b', width = 8, access = 'wo' } }, be2)
   lu.assertErrorMsgContains('r.a: read-only', function() o2.a = 1 end)
   lu.assertErrorMsgContains('r.b: write-only', function() return o2.b end)
   be2:clear()
   o2.b = 3				-- whole byte: no read
   lu.assertEquals(be2.log, { 'w@1=3' })
   lu.assertEquals(o2.a, 0x21)
end

-- the example in README.md, "Bits outside a register"
function TestBitLayout:test_readme_example()
   local spec = region {
      name = "id",
      endian = "le",
      bits { name = "manufacturer", width = 14 },
      bits { name = "model", width = 15 },
      bits { name = "version", width = 11 },
      bits { name = "serial", width = 24 },
   }
   local be = logged("\x34\x12\x9e\x75\x24\xef\xcd\xab")
   local o = ms.new(spec, be)
   lu.assertEquals(o.model, 22136)
   be:clear()
   o.model = 0x1111
   lu.assertEquals(#be.log, 5)		-- read-modify-write of bytes 1 to 3
   lu.assertEquals({ be.log[1], be.log[2] }, { 'r@1', 'r@3' })
   lu.assertEquals(ms.dumps(o), table.concat({
      'id',
      '  manufacturer                   = 0x1234',
      '  model                          = 0x1111',
      '  version                        = 0x123',
      '  serial                         = 0xabcdef' }, '\n'))
end

function TestBitLayout:test_wo_partial_write_errors()
   local o = obj(region { name = 'r', endian = 'le', access = 'wo',
			  bits { name = 'a', width = 4 }, bits { name = 'b', width = 4 } }, zeros(1))
   lu.assertErrorMsgContains('r.a: read-modify-write of a precious or write-only field',
			     function() o.a = 1 end)
end

function TestBitLayout:test_precious_or_wo_must_not_share_bytes()
   local msg = 'precious or write-only field must start and end on a byte boundary'
   lu.assertErrorMsgContains('r.p: ' .. msg, function()
      return region { name = 'r', region { name = 'p', precious = true, bits { name = 'a', width = 4 } },
		      bits { name = 'b', width = 4 } }
   end)
   lu.assertErrorMsgContains('r.a: ' .. msg, function()
      return region { name = 'r', bits { name = 'a', width = 3, access = 'wo' }, bits { name = 'b', width = 5 } }
   end)
   lu.assertErrorMsgContains('r.q: ' .. msg, function()		-- below a nested region
      return region { name = 'r', bits { name = 'x', width = 4 },
		      region { name = 'q', bits { name = 'w', width = 4, access = 'wo' } } }
   end)
   lu.assertErrorMsgContains('r.v: ' .. msg, function()		-- in a switch variant
      return region { name = 'r', bits { name = 'k', width = 4 },
		      ms.switch { name = 'v', on = 'k', [0] = bits { name = 'w', width = 4, access = 'wo' } } }
   end)
   -- whole bytes are fine
   lu.assertNotNil(region { name = 'r', region { name = 'p', precious = true, bits { name = 'a', width = 8 } },
			    bits { name = 'b', width = 4 } })
end

function TestBitLayout:test_one_byte_write_reads_once()
   local be = logged('\xff')
   local o = ms.new(region { name = 'r', endian = 'le', bits { name = 'a', width = 2 },
			     bits { name = 'b', width = 4 }, bits { name = 'c', width = 2 } }, be)
   o.b = 0
   lu.assertEquals(be.log, { 'r@0', 'w@0=c3' })
end

function TestBitLayout:test_native_endian_follows_backend()
   local spec = region { name = 'r', bits { name = 'a', width = 4 }, bits { name = 'b', width = 4 } }
   local o = ms.new(spec, ms.buffer('\x21', 'le'))
   lu.assertEquals({ o.a, o.b }, { 1, 2 })
   local o2 = ms.new(spec, ms.buffer('\x21', 'be'))
   lu.assertEquals({ o2.a, o2.b }, { 2, 1 })
end

function TestBitLayout:test_big_endian()
   -- start of an IPv4 header
   local spec = region {
      name = 'ip',
      endian = 'be',
      bits { name = 'version', width = 4 },
      bits { name = 'ihl', width = 4 },
      bits { name = 'dscp', width = 6 },
      bits { name = 'ecn', width = 2 },
      u16 { name = 'len' },
      u16 { name = 'id' },
      bits { name = 'flags', width = 3 },
      bits { name = 'frag', width = 13 },
   }
   local want = { version = 4, ihl = 5, dscp = 0x2e, ecn = 1, len = 0x54, id = 0x1234,
		  flags = 2, frag = 0x123 }
   local img = '\x45\xb9\x00\x54\x12\x34\x41\x23'
   local o = obj(spec, img)
   lu.assertEquals(o:tolua(), want)
   local o2, be2 = obj(spec, zeros(8))
   o2:fromlua(want)
   lu.assertEquals(be2.s, img)
   -- staged and diff
   local be = buf(img)
   local st = ms.staged(be)
   local os = ms.new(spec, st)
   local before = os:tolua()
   os.frag = 0x1abc
   lu.assertEquals(os.frag, 0x1abc)
   lu.assertEquals(be.s, img)
   lu.assertEquals(ms.diff(before, os:tolua()), { { path = 'frag', old = 0x123, new = 0x1abc } })
   st:commit()
   lu.assertEquals(be.s, '\x45\xb9\x00\x54\x12\x34\x5a\xbc')
end

function TestBitLayout:test_big_endian_write_keeps_neighbours()
   local be = logged('\xff\xff\xff')
   local o = ms.new(region { name = 'r', endian = 'be', bits { name = 'a', width = 3 },
			     bits { name = 'b', width = 15 }, bits { name = 'c', width = 6 } }, be)
   o.b = 0
   lu.assertEquals(be.log, { 'r@0', 'r@2', 'w@0=e0', 'w@1=0', 'w@2=3f' })
end

function TestBitLayout:test_big_endian_str()
   local spec = region {
      name = 'r',
      endian = 'be',
      bits { name = 'p', width = 3 },
      str { name = 't', 5, charbits = 7 },	-- bits 3..37
      bits { name = 'q', width = 2 },
   }
   local o, be = obj(spec, zeros(5))
   o.p, o.t, o.q = 5, 'Hi', 3
   lu.assertEquals(o:tolua(), { p = 5, t = 'Hi', q = 3 })
   lu.assertEquals(refbits(be.s, 3, 7, 'be'), ('H'):byte())
   lu.assertEquals(refbits(be.s, 10, 7, 'be'), ('i'):byte())
   -- 8 bit characters at bit 4
   local o2, be2 = obj(region { name = 'r', endian = 'be', bits { name = 'p', width = 4 },
				bytes { name = 's', 2 } }, zeros(3))
   o2.s = 'AB'
   lu.assertEquals(be2.s, '\x04\x14\x20')
   lu.assertEquals(o2.s, 'AB')
end

function TestBitLayout:test_mixed_endian_must_not_share_bytes()
   local function sub(e, w, n) return region { name = n or 's', endian = e, bits { name = 'b', width = w } } end
   local function r(e, ...) return region { name = 'r', endian = e, ... } end
   local function sw(t) t.name, t.on = 'v', 'a'; return ms.switch(t) end
   local function new(spec, e) return ms.new(spec, ms.buffer(zeros(8), e or 'le')) end
   local a, c = bits { name = 'a', width = 4 }, bits { name = 'c', width = 4 }
   local function bad(path, spec, e)
      lu.assertErrorMsgContains(path .. ': endian', function() new(spec, e) end)
   end
   lu.assertErrorMsgContains('test.lua:', function() new(r('le', a, sub('be', 4))) end)
   lu.assertErrorMsgContains('r.s.b: endian be, shares byte 0x0 with r.a of endian le',
			     function() new(r('le', a, sub('be', 4))) end)
   bad('r.a', r('le', sub('be', 4), a))
   bad('r.s.b', r('be', a, sub('le', 4)))
   -- native is the order of the backend, not of the parent
   bad('r.s.b', r(nil, a, sub('be', 4)))
   new(r(nil, a, sub('be', 4)), 'be')
   bad('r.s.b', r('le', a, sub('native', 4)), 'be')
   new(r('le', a, sub('native', 4)))
   -- below other regions
   bad('r.n.s.b', r('le', a, region { name = 'n', sub('be', 8), c }))
   bad('r.n.s.b', r('le', region { name = 'n', endian = 'be', a, sub('le', 4) }))
   new(r('le', region { name = 'n', endian = 'be', a, sub('be', 4) }))
   -- switch variants: against the fields around them, not each other
   bad('r.v.b', r('le', a, sw { [0] = sub('be', 8) }))
   bad('r.v.b', r('le', a, sw { default = sub('be', 4) }))
   for _, w in ipairs({ 4, 12 }) do	-- same byte, longer variant
      for i = 0, 1 do			-- in either order
	 bad('r.c', r('le', bits { name = 'a', width = 8 },
		      sw { [i] = sub('le', 4, 'x'), [1 - i] = sub('be', w, 'y') }, c))
      end
   end
   new(r('le', bits { name = 'a', width = 8 }, sw { [0] = sub('le', 8, 'x'), [1] = sub('be', 4, 'y') }, c))
   -- tlv records
   bad('r.t.rec.s.b', r('le', ms.tlv { name = 't', tag = 'u8', len = 'u8', size = 4,
				       [1] = region { name = 'rec', a, sub('be', 4) } }))
   -- array elements that start within a byte
   local function arr(n) return region { name = 'l', count = n, sub('le', 4, 'x'), sub('be', 4, 'y') } end
   bad('r.l.x.b', r('le', a, arr(2)))
   new(r('le', a, arr(1)))
   bad('r.l.y.b', r('le', arr(1)))
   bad('r.c', r('le', sub('be', 4), region { name = 'l', count = 3, sub('be', 8, 'x') }, c))
   -- no shared byte
   local o = ms.new(r('le', sub('be', 8), a, c), ms.buffer('\x12\x34'))
   lu.assertEquals(o:tolua(), { s = { b = 0x12 }, a = 4, c = 3 })
   o = ms.new(r('be', sub('le', 4, 'x'), sub('le', 4, 'y'), sub('le', 12, 'z')), ms.buffer('\x21\x34\x02'))
   lu.assertEquals(o:tolua(), { x = { b = 1 }, y = { b = 2 }, z = { b = 0x234 } })
   new(r('le', region { name = 's', size = 1, endian = 'be', a }, c))
end

function TestBitLayout:test_failed_write_drops_cache()
   for _, c in ipairs({ { bits { name = 'b', width = 16 }, 0x1234 }, { bytes { name = 'b', 2 }, '\x34\x12' } }) do
      local be = logged(zeros(3))
      local o = ms.new(region { name = 'r', endian = 'le', volatile = false,
				u8 { name = 'k', volatile = true },
				ms.switch { name = 'v', on = 'k', [0] = u16 { name = 'a' }, [1] = c[1] } }, be)
      lu.assertEquals(o.v, 0)			-- cached
      o.k = 1
      local write = be.write
      function be:write(off, w, v)
	 if off == 2 then error('bus error', 0) end
	 return write(self, off, w, v)
      end
      lu.assertErrorMsgContains('bus error', function() o.v = c[2] end)
      be.write = write
      o.k = 0
      lu.assertEquals(o.v, 0x34)
   end
end

function TestBitLayout:test_nested_switch()
   local function inner() return ms.switch { name = 'w', on = 'k2', [5] = u8 { name = 'x' } } end
   local msg = 'test.lua:%d+: v.w: a switch cannot be a variant, put it in a region'
   for _, k in ipairs({ 0, 'default' }) do
      local ok, err = pcall(function() local _ = ms.switch { name = 'v', on = 'k', [k] = inner() } end)
      lu.assertFalse(ok)
      lu.assertStrMatches(err, '.*' .. msg)
   end
   local o = obj(region { name = 'r', u8 { name = 'k' },
			  ms.switch { name = 'v', on = 'k',
				      [0] = region { name = 'i', u8 { name = 'k2' }, inner() } } }, '\0\5\9')
   lu.assertEquals(o:tolua(), { k = 0, v = { k2 = 5, w = 9 } })
end

function TestBitLayout:test_backend_endian_checked()
   local be = buf(zeros(2))
   be.endian = 'BE'
   lu.assertErrorMsgContains('backend: endian must be le or be', function()
      ms.new(region { name = 'r', bits { name = 'a', width = 4 } }, be) end)
end

function TestBitLayout:test_spec_errors()
   local cases = {
      { 'width and {lo, hi} exclude each other', function() return bits { name = 'a', 0, width = 3 } end },
      { 'width is for bits outside a register', function() return u32 { name = 'r', bits { name = 'a', width = 3 } } end },
      { 'precious and w1c are only for bits inside a register', function() return bits { name = 'a', width = 3, precious = true } end },
      { 'width must be an integer 1..64', function() return bits { name = 'a', width = 65 } end },
      { 'r.b: starts at 0x0:3, registers must start on a byte boundary', function()
	 return region { name = 'r', bits { name = 'a', width = 3 }, u8 { name = 'b' } } end },
      { 'r.s: starts at 0x0:3', function()
	 return region { name = 'r', bits { name = 'a', width = 3 }, region { name = 's', u8 { name = 'b' } } } end },
      { 'count needs a size of whole bytes, got 3 bits', function()
	 return region { name = 's', count = 2, bits { name = 'a', width = 3 } } end },
      { 'size 0x1 < content 0x1:1', function() return region { name = 'r', size = 1, bits { name = 'a', width = 9 } } end },
      { 'charbits is only for str', function() return bytes { name = 'b', 2, charbits = 7 } end },
      { 'records must have a size of whole bytes', function()
	 return ms.tlv { name = 't', tag = 'u8', len = 'u8', size = 4, [1] = region { name = 'r', bits { name = 'a', width = 3 } } } end },
   }
   for _, c in ipairs(cases) do lu.assertErrorMsgContains(c[1], c[2]) end
end

function TestBitLayout:test_pp_fields_cstruct()
   local spec = hdr_spec(region { name = 'tail', bits { name = 'x', width = 20 } },
			 str { name = 'txt', 3, charbits = 7 })
   local pp = ms.pps(spec)
   lu.assertStrContains(pp, 'model                          0x0001:6 bits:15')
   lu.assertStrContains(pp, 'tid                            0x0008:2 bits:8')
   lu.assertStrContains(pp, 'tail                           0x0009:2 {20 bits}')
   lu.assertStrContains(pp, 'txt                            0x000b:6 str[3]   charbits=7')
   local o = obj(spec, zeros(spec.size))
   local f = {}
   for k, a in pairs(o) do f[k] = a end
   lu.assertEquals({ f.model.off, f.model.bit, f.model.width }, { 1, 6, 15 })
   lu.assertEquals({ f.serial.off, f.serial.bit }, { 5, nil })
   lu.assertErrorMsgContains('cstruct: bits outside a register or charbits in id: not implemented', function() ms.cstruct(spec) end)
end

os.exit(lu.LuaUnit.run())
