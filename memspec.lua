-- SPDX-License-Identifier: LGPL-2.0+
--
-- memspec: declarative memory region DSL (Lua 5.3+)
--
-- spec:    region / u8..u64 / s8..s64 / f32 / f64 / str / bytes / bits /
--          switch / tlv, each taking one table: ms.u32{ name = "x", ... }
--          layout is in bits internally: bits{ width = n } and str{ charbits
--          = n } in a region pack bit by bit, registers start on a byte
-- object:  ms.new(spec, backend [, base]) -> indexable, writable object
-- backend: :read(off, width) / :write(off, width, val), values in the
--          byte order of backend.endian (default: host)
--          (ms.buffer, ms.file, ms.devmem)

local M = {}
local fmt = string.format

local methods = {}	-- object methods, their names are reserved
local priv = setmetatable({}, { __mode = 'k' })	-- object -> state

local TYPES = {
   u8  = { w = 1 }, u16 = { w = 2 }, u32 = { w = 4 }, u64 = { w = 8 },
   s8  = { w = 1, signed = true }, s16 = { w = 2, signed = true },
   s32 = { w = 4, signed = true }, s64 = { w = 8, signed = true },
   f32 = { w = 4, float = '<f' }, f64 = { w = 8, float = '<d' },
}

local INHERIT = { 'access', 'endian', 'volatile', 'precious', 'reserved' }
local DEFAULT_ENV = { access = 'rw', endian = 'native', volatile = true,
		      precious = false, reserved = false }

local function set(...)
   local s = {}
   for _, k in ipairs({ ... }) do s[k] = true end
   return s
end

local COMMON = { 'access', 'precious', 'reserved', 'doc' }
local ATTRS = {
   region = set('at', 'count', 'stride', 'size', 'volatile', 'endian',
		table.unpack(COMMON)),
   unit = set('at', 'count', 'stride', 'volatile', 'endian', 'enum',
	      'decode', 'encode', 'reset', 'expect', 'w1c', table.unpack(COMMON)),
   bytes = set('at', 'count', 'stride', 'decode', 'encode', 'expect', 'charbits',
	       table.unpack(COMMON)),
   bits = set('width', 'enum', 'decode', 'encode', 'expect', 'w1c', table.unpack(COMMON)),
   switch = set('at', 'size', 'on', 'default', 'volatile', 'endian',
		table.unpack(COMMON)),
   tlv = set('at', 'size', 'tag', 'len', 'stop', 'volatile', 'endian',
	     table.unpack(COMMON)),
}

local function int_or_list(v)
   if math.type(v) == 'integer' then return true end
   if type(v) ~= 'table' or #v == 0 then return false end
   for _, x in pairs(v) do if math.type(x) ~= 'integer' then return false end end
   return true
end

local TLVW = { u8 = 1, u16 = 2, u32 = 4 }

-- attribute value checks
local function is_off(v) return math.type(v) == 'integer' and v >= 0 end
local function is(t) return function(v) return type(v) == t end end
local VCHECK = {
   at = { is_off, 'a non-negative integer' },
   count = { is_off, 'a non-negative integer' },
   stride = { is_off, 'a non-negative integer' },
   size = { is_off, 'a non-negative integer' },
   width = { function(v) return math.type(v) == 'integer' and v >= 1 and v <= 64 end, 'an integer 1..64' },
   charbits = { function(v) return math.type(v) == 'integer' and v >= 1 and v <= 8 end, 'an integer 1..8' },
   reset = { function(v) return math.type(v) == 'integer' end, 'an integer' },
   access = { set('ro', 'rw', 'wo'), 'ro, rw or wo' },
   endian = { set('le', 'be', 'native'), 'le, be or native' },
   volatile = { is('boolean'), 'a boolean' },
   precious = { is('boolean'), 'a boolean' },
   reserved = { is('boolean'), 'a boolean' },
   doc = { is('string'), 'a string' },
   enum = { is('table'), 'a table' },
   decode = { is('function'), 'a function' },
   encode = { is('function'), 'a function' },
   w1c = { is('boolean'), 'a boolean' },
   tag = { TLVW, 'u8, u16 or u32' },
   len = { TLVW, 'u8, u16 or u32' },
   stop = { int_or_list, 'an integer or a list of integers' },
   on = { function(v) return type(v) == 'string' or type(v) == 'function' end,
	  'a path or a function' },
   default = { is('table'), 'a node' },
   expect = { function(v) return set('number', 'string', 'function')[type(v)] end,
	      'a number, string or function' },
}

-- per kind overrides of VCHECK
local VCHECK_KIND = {
   tlv = { size = { function(v) return is_off(v) or type(v) == 'string' or type(v) == 'function' end,
		    'a non-negative integer, a path or a function' } },
}

local function mask(n) return n >= 64 and -1 or (1 << n) - 1 end

-- bit position as "0x<byte>" or "0x<byte>:<bit>"
local function bpos(b)
   return b % 8 == 0 and fmt('0x%x', b // 8) or fmt('0x%x:%d', b // 8, b % 8)
end
local function ifmt(w, e)
   return (e == 'be' and '>' or '<') .. (w == 8 and 'i8' or 'I' .. w)
end

local HOST = string.pack('=I2', 1):byte() == 1 and 'le' or 'be'
M.host_endian = HOST

local function bswap(v, w)
   local r = 0
   for i = 0, w - 1 do r = (r << 8) | ((v >> (8 * i)) & 0xff) end
   return r
end

--
-- spec construction
--

-- "a.b[2].c" -> { 'a', 'b', 2, 'c' }, or nil, error position
local function parse_path(path)
   local keys, pos = {}, 1
   while pos <= #path do
      local name, np = path:match('^%.?([%a_][%w_]*)()', pos)
      if name then
	 keys[#keys + 1] = name
      else
	 local i
	 i, np = path:match('^%[(%d+)%]()', pos)
	 if not i then return nil, pos end
	 keys[#keys + 1] = math.tointeger(tonumber(i))
      end
      pos = np
   end
   return keys
end

-- constructors take one table, the node name is t.name
local function nameof(t)
   if type(t) ~= 'table' then error("expected a table with a name", 3) end
   if t.name == nil then error("missing name", 3) end
   return t.name
end

local function check_name(name)
   if type(name) ~= 'string' or not name:match('^[%a_][%w_]*$') then
      error(fmt("invalid field name '%s'", tostring(name)), 4)
   end
   if methods[name] then
      error(fmt("field name '%s' clashes with a method", name), 4)
   end
end

-- maxpos: number of positional values allowed (nil: any)
local function init(kind, attrs, typ, name, t, maxpos)
   check_name(name)
   if type(t) ~= 'table' then
      error(fmt("%s: expected attribute table", name), 3)
   end
   local n = { _kind = kind, type = typ, name = name }
   local npos = 0
   for k, v in pairs(t) do
      if type(k) == 'number' then
	 npos = npos + 1
      elseif k == 'name' then	-- taken by nameof()
      elseif not ATTRS[attrs][k] then
	 error(fmt("%s: unknown attribute '%s'", name, tostring(k)), 3)
      else
	 local c = VCHECK_KIND[kind] and VCHECK_KIND[kind][k] or VCHECK[k]
	 local ok = type(c[1]) == 'table' and c[1][v] or type(c[1]) == 'function' and c[1](v)
	 if not ok then
	    error(fmt("%s: %s must be %s, got %s", name, k, c[2], tostring(v)), 3)
	 end
	 n[k] = v
      end
   end
   -- positional values must be a sequence 1..npos
   for i = 1, npos do
      if t[i] == nil then error(fmt("%s: positional values must not have holes", name), 3) end
   end
   if maxpos and npos > maxpos then
      error(fmt("%s: expected at most %d positional values, got %d", name, maxpos, npos), 3)
   end
   if n.enum then
      n._rev = {}
      for k, v in pairs(n.enum) do
	 if math.type(k) ~= 'integer' or type(v) ~= 'string' then
	    error(fmt("%s: enum must map integers to strings", name), 3)
	 end
	 if n._rev[v] then error(fmt("%s: duplicate enum name '%s'", name, v), 3) end
	 n._rev[v] = k
      end
   end
   return n
end

local function node(c)
   if type(c) ~= 'table' or not c._kind then
      error("not a memspec node: " .. tostring(c), 3)
   end
   return c
end

-- n.bspan: extent in bits, n.span: in bytes (rounded up)
local function finish_count(n)
   local bs = n.bspan or n.size * 8
   if n.count and n._dyn then
      error(fmt("%s: array of a variable size", n.name), 3)
   end
   if n.count and bs ~= n.size * 8 then
      error(fmt("%s: count needs a size of whole bytes, got %d bits", n.name, bs), 3)
   end
   if n.count then
      if math.type(n.count) ~= 'integer' or n.count < 1 then
	 error(fmt("%s: count must be a positive integer", n.name), 3)
      end
      n.stride = n.stride or n.size
      if n.stride < n.size then
	 error(fmt("%s: stride 0x%x < size 0x%x", n.name, n.stride, n.size), 3)
      end
   elseif n.stride then
      error(fmt("%s: stride without count", n.name), 3)
   end
   n.span = n.count and (n.count - 1) * n.stride + n.size or n.size
   n.bspan = n.count and n.span * 8 or bs
end

-- whether a node is laid out in bits: not expressible as a C struct
local function bitlaid(c, boff)
   return c._bitlaid or c._run or (c.cb and c.cb ~= 8) or boff % 8 ~= 0 or c.bspan % 8 ~= 0
end

-- resolve path among the fields of region r defined so far, return the
-- leaf spec; it must be a plain, readable register or bitfield, also by
-- the access and precious inherited from r on (not from r's parents)
local function bind_path(r, path, what)
   local keys = parse_path(path)
   if not keys or #keys == 0 then error(fmt("bad %s path '%s'", what, path), 0) end
   local s, unit = r, nil
   local acc, prec = r.access, r.precious
   for i, k in ipairs(keys) do
      if math.type(k) == 'integer' then
	 if not s.count then error(fmt("%s '%s': not an array", what, path), 0) end
	 if k >= s.count then error(fmt("%s '%s': index out of range", what, path), 0) end
      else
	 if s.count and i > 1 and math.type(keys[i - 1]) ~= 'integer' then
	    error(fmt("%s '%s': array needs an index", what, path), 0)
	 end
	 local e = s._kind ~= 'tlv' and s.byname and s.byname[k]
	 if not e then error(fmt("%s '%s': no field '%s'", what, path, k), 0) end
	 if s._kind == 'unit' then unit = s end
	 s = e.spec or e
	 if s.access ~= nil then acc = s.access end
	 if s.precious ~= nil then prec = s.precious end
      end
   end
   if s._kind ~= 'unit' and s._kind ~= 'bits' or (s.bits and #s.bits > 0) or s.count then
      error(fmt("%s '%s' must be a plain register or bitfield", what, path), 0)
   end
   local u = unit or s
   if prec or u.precious or u._bprecious or acc == 'wo' or u.access == 'wo' then
      error(fmt("%s '%s' is precious or write-only", what, path), 0)
   end
   return s
end

-- resolve the selector path of switch sw among the fields of region r
-- defined so far, normalize enum names in case keys to integers
local function switch_bind(r, sw)
   if type(sw.on) == 'function' then return nil, sw.cases end
   local s = bind_path(r, sw.on, 'selector')
   local cases = {}
   for k, v in pairs(sw.cases) do
      local key = k
      if type(k) == 'string' and s._rev then
	 if s._rev[k] == nil then error(fmt("case '%s' is not an enum name of '%s'", k, sw.on), 0) end
	 key = s._rev[k]
      end
      cases[key] = v
   end
   return s, cases
end

function M.region(t)
   local name = nameof(t)
   local n = init('region', 'region', 'region', name, t)
   n.fields, n.byname = {}, {}
   local pos = 0	-- in bits
   local prev		-- name of a precious or wo field ending within a byte
   for _, c in ipairs(t) do
      c = node(c)
      if c._kind == 'bits' and not c._run then
	 error(fmt("%s.%s: bits outside a register need a width", name, c.name), 2)
      end
      if n.byname[c.name] then
	 error(fmt("%s: duplicate field '%s'", name, c.name), 2)
      end
      if c._varlen then
	 error(fmt("%s.%s: needs a length outside of a tlv", name, c.name), 2)
      end
      if n._dyn then
	 error(fmt("%s.%s: follows '%s' whose size is only known at runtime", name, c.name, n._dyn), 2)
      end
      if c._dyn then n._dyn = c.name end
      local off = c.at and c.at * 8 or pos
      if off < pos then
	 error(fmt("%s.%s: at=0x%x overlaps previous field (next free %s)",
		   name, c.name, c.at, bpos(pos)), 2)
      end
      if c._align and off % 8 ~= 0 then
	 error(fmt("%s.%s: starts at %s, registers must start on a byte boundary",
		   name, c.name, bpos(off)), 2)
      end
      if c._align then n._align = true end
      if bitlaid(c, off) then n._bitlaid = true end
      -- a write of a shared byte reads it: not for precious or wo neighbours
      local sens = c.precious or c._bprecious or c.access == 'wo' or c._sens
      if off % 8 ~= 0 and (sens or prev) then
	 error(fmt("%s.%s: precious or write-only field must start and end on a byte boundary",
		   name, sens and c.name or prev), 2)
      end
      if sens then n._sens = true end
      prev = sens and (off + c.bspan) % 8 ~= 0 and c.name or nil
      if c._hasexpect then n._hasexpect = true end
      if c._kind == 'switch' or c._hasswitch then n._hasswitch = true end
      -- off: in bytes, exact only if boff is byte aligned (cstruct)
      local e = { spec = c, boff = off, off = off // 8 }
      if c._kind == 'switch' then
	 local ok, err = pcall(function() e.sel, e.cases = switch_bind(n, c) end)
	 if not ok then error(fmt("%s.%s: %s", name, c.name, err), 2) end
      elseif c._kind == 'tlv' and type(c.size) == 'string' then
	 local ok, err = pcall(bind_path, n, c.size, 'size')
	 if not ok then error(fmt("%s.%s: %s", name, c.name, err), 2) end
      end
      n.fields[#n.fields + 1] = e
      n.byname[c.name] = e
      pos = off + c.bspan
   end
   if #n.fields == 0 and not n.size then
      error(fmt("%s: empty region without size", name), 2)
   end
   if n.size and n.size * 8 < pos then
      error(fmt("%s: size 0x%x < content %s", name, n.size, bpos(pos)), 2)
   end
   n.bspan = n.size and n.size * 8 or pos
   n.size = n.size or (pos + 7) // 8
   finish_count(n)
   return n
end

local function unit(typ)
   local ti = TYPES[typ]
   return function(t)
      local name = nameof(t)
      local n = init('unit', 'unit', typ, name, t)
      n.width, n.size, n.signed, n.float = ti.w, ti.w, ti.signed, ti.float
      n.bits, n.byname = {}, {}
      local used = 0
      for _, c in ipairs(t) do
	 c = node(c)
	 if c._kind ~= 'bits' then
	    error(fmt("%s: only bits allowed inside a register", name), 2)
	 end
	 if c._run then
	    error(fmt("%s.%s: width is for bits outside a register, use {lo, hi}", name, c.name), 2)
	 end
	 if ti.float then error(fmt("%s: bits on a float", name), 2) end
	 if c.hi >= ti.w * 8 then
	    error(fmt("%s.%s: bit %d beyond %s", name, c.name, c.hi, typ), 2)
	 end
	 if n.byname[c.name] then
	    error(fmt("%s: duplicate field '%s'", name, c.name), 2)
	 end
	 local m = mask(c.nbits) << c.lo
	 if used & m ~= 0 then
	    error(fmt("%s.%s: overlaps another bitfield", name, c.name), 2)
	 end
	 used = used | m
	 n.bits[#n.bits + 1] = c
	 n.byname[c.name] = c
	 if c.precious then n._bprecious = true end
	 if c.expect ~= nil then
	    if c.access == 'wo' then
	       error(fmt("%s.%s: expect on a write-only field", name, c.name), 2)
	    end
	    n._hasexpect = true
	 end
      end
      if n.expect ~= nil then n._hasexpect = true end
      -- write-1-to-clear bits, written as 0 unless written explicitly
      n._w1c = 0
      for _, c in ipairs(n.bits) do
	 if c.w1c then n._w1c = n._w1c | (mask(c.nbits) << c.lo) end
      end
      if n.w1c then n._w1c = mask(ti.w * 8) end
      if n._hasexpect and (n.precious or n._bprecious or n.access == 'wo') then
	 error(fmt("%s: expect on a precious or write-only register", name), 2)
      end
      n._align = true
      finish_count(n)
      return n
   end
end

for typ in pairs(TYPES) do M[typ] = unit(typ) end

local function bytes(typ)
   return function(t)
      local name = nameof(t)
      local n = init('unit', 'bytes', typ, name, t, 1)
      local len = t[1]
      if n.charbits and typ ~= 'str' then
	 error(fmt("%s: charbits is only for str", name), 2)
      end
      if len == nil then	-- length taken from the record, tlv only
	 n._varlen, len = true, 0
	 if n.count then error(fmt("%s: count needs a length", name), 2) end
	 if n.charbits then error(fmt("%s: charbits needs a length", name), 2) end
      elseif math.type(len) ~= 'integer' or len < 1 then
	 error(fmt("%s: expected {length}", name), 2)
      end
      -- len: characters of cb bits each
      n.cb = n.charbits or 8
      n.width, n.len, n.bspan = 1, len, len * n.cb
      n.size = (n.bspan + 7) // 8
      if n.expect ~= nil then
	 if n.precious or n.access == 'wo' then
	    error(fmt("%s: expect on a precious or write-only field", name), 2)
	 end
	 n._hasexpect = true
      end
      finish_count(n)
      return n
   end
end

M.str = bytes('str')	-- NUL padded string
M.bytes = bytes('bytes')	-- raw byte string

-- bits{ name = "x", lo [, hi] }, either order, inside a register, or
-- bits{ name = "x", width = n } in a region, after the previous field
function M.bits(t)
   local name = nameof(t)
   local n = init('bits', 'bits', 'bits', name, t, 2)
   if n.width then
      if t[1] ~= nil then error(fmt("%s: width and {lo, hi} exclude each other", name), 2) end
      if n.precious or n.w1c then
	 error(fmt("%s: precious and w1c are only for bits inside a register", name), 2)
      end
      if n.expect ~= nil then
	 if n.access == 'wo' then error(fmt("%s: expect on a write-only field", name), 2) end
	 n._hasexpect = true
      end
      n._run, n.nbits, n.bspan, n.size, n.span = true, n.width, n.width, (n.width + 7) // 8, (n.width + 7) // 8
      return n
   end
   local a, b = t[1], t[2] or t[1]
   if math.type(a) ~= 'integer' or math.type(b) ~= 'integer' or a < 0 or b < 0 then
      error(fmt("%s: expected {lo [, hi]}", name), 2)
   end
   n.lo, n.hi = math.min(a, b), math.max(a, b)
   n.nbits = n.hi - n.lo + 1
   return n
end

-- switch{ name = "x", on = "sibling" | function(parent), [key] = node, ...,
--         default = node }
function M.switch(t)
   local name = nameof(t)
   local a, cases = {}, {}
   for k, v in pairs(t) do
      local isnode = type(v) == 'table' and v._kind
      if k == 'name' or type(k) == 'string' and ATTRS.switch[k] and (k == 'default' or not isnode) then
	 a[k] = v
      elseif isnode then
	 if type(k) ~= 'string' and math.type(k) ~= 'integer' then
	    error(fmt("%s: case keys must be integers or strings", tostring(name)), 2)
	 end
	 cases[k] = v
      else
	 error(fmt("%s: unknown attribute '%s'", tostring(name), tostring(k)), 2)
      end
   end
   local n = init('switch', 'switch', 'switch', name, a, 0)
   if n.on == nil then error(fmt("%s: missing 'on'", name), 2) end
   n.cases, n.order, n._hasexpect = {}, {}, true
   local size, names = 0, {}
   local function add(k, v)
      v = node(v)
      if v._kind == 'bits' and not v._run then
	 error(fmt("%s.%s: bits outside a register need a width", name, v.name), 3)
      end
      if names[v.name] then error(fmt("%s: duplicate variant name '%s'", name, v.name), 3) end
      if v._varlen or v._dyn then error(fmt("%s.%s: variant without fixed size", name, v.name), 3) end
      if v._kind == 'switch' then
	 error(fmt("%s.%s: a switch cannot be a variant, put it in a region", name, v.name), 3)
      end
      names[v.name] = true
      size = math.max(size, v.bspan)
      if v._align then n._align = true end
      if bitlaid(v, 0) then n._bitlaid = true end
      if v.precious or v._bprecious or v.access == 'wo' or v._sens then n._sens = true end
      return v
   end
   for k, v in pairs(cases) do n.cases[k] = add(k, v); n.order[#n.order + 1] = k end
   table.sort(n.order, function(k1, k2)
      local n1, n2 = type(k1) == 'number', type(k2) == 'number'
      if n1 ~= n2 then return n1 end
      return k1 < k2
   end)
   if n.default then n.default = add('default', n.default) end
   if #n.order == 0 and not n.default then error(fmt("%s: no cases", name), 2) end
   if n.size and n.size * 8 < size then
      error(fmt("%s: size 0x%x < largest variant %s", name, n.size, bpos(size)), 2)
   end
   n.bspan = n.size and n.size * 8 or size
   n.size = n.size or (size + 7) // 8
   n.span = n.size
   return n
end

-- tlv{ name = "x", tag = "u8", len = "u8", size = n | "path" | function(parent),
--      [tag] = node, ..., stop = tag | { tags } }
function M.tlv(t)
   local name = nameof(t)
   local a, cases = {}, {}
   for k, v in pairs(t) do
      if k == 'name' or type(k) == 'string' and ATTRS.tlv[k] then
	 a[k] = v
      elseif math.type(k) == 'integer' then
	 cases[k] = v
      else
	 error(fmt("%s: unknown attribute '%s'", tostring(name), tostring(k)), 2)
      end
   end
   local n = init('tlv', 'tlv', 'tlv', name, a, 0)
   for _, k in ipairs({ 'tag', 'len', 'size' }) do
      if n[k] == nil then error(fmt("%s: missing '%s'", name, k), 2) end
   end
   n.cases, n.order, n.tags = {}, {}, {}
   for k, v in pairs(cases) do
      if k < 0 or k > mask(TLVW[n.tag] * 8) then
	 error(fmt("%s: tag 0x%x does not fit %s", name, k, n.tag), 2)
      end
      v = node(v)
      if v._kind == 'bits' or v._kind == 'switch' or v._kind == 'tlv' or v._dyn then
	 error(fmt("%s.%s: records must be registers, strings or regions", name, v.name), 2)
      end
      if v._hasswitch then
	 error(fmt("%s.%s: switch inside a tlv record is not supported", name, v.name), 2)
      end
      if v._hasexpect then error(fmt("%s.%s: expect inside a tlv", name, v.name), 2) end
      if v.bspan ~= v.span * 8 then
	 error(fmt("%s.%s: records must have a size of whole bytes", name, v.name), 2)
      end
      if n.tags[v.name] then error(fmt("%s: duplicate record name '%s'", name, v.name), 2) end
      n.cases[k], n.tags[v.name] = v, k
      n.order[#n.order + 1] = k
   end
   table.sort(n.order)
   if type(n.stop) == 'number' then n.stop = { n.stop } end
   n._stop = {}
   for _, x in ipairs(n.stop or {}) do n._stop[x] = true end
   if math.type(n.size) == 'integer' then
      n.span = n.size
   else
      n._dyn, n.span = name, 0
   end
   n.bspan, n._align = n.span * 8, true
   return n
end

--
-- value conversion
--

local function decode(spec, raw, rawmode)
   local v = raw
   if spec.type == 'str' then
      v = raw:match('^[^%z]*')
   elseif spec.float then
      v = string.unpack(spec.float, string.pack(ifmt(spec.width), raw))
   elseif spec.signed then
      local b = spec.width * 8
      if b < 64 and raw & (1 << (b - 1)) ~= 0 then v = raw - (1 << b) end
   end
   if rawmode then return v end
   if spec.enum and spec.enum[v] ~= nil then return spec.enum[v] end
   if spec.decode then return spec.decode(v) end
   return v
end

local function encode(spec, v, path, rawmode)
   if not rawmode then
      if spec.encode then
	 v = spec.encode(v)
      elseif type(v) == 'string' and spec._rev then
	 local r = spec._rev[v]
	 if r == nil then error(fmt("%s: unknown enum value '%s'", path, v), 0) end
	 v = r
      end
   end
   if spec.type == 'str' or spec.type == 'bytes' then
      if type(v) ~= 'string' or #v > spec.len then
	 error(fmt("%s: expected string of at most %d %s", path, spec.len,
		   spec.cb == 8 and 'bytes' or 'characters'), 0)
      end
      for i = 1, spec.cb < 8 and #v or 0 do
	 if v:byte(i) >> spec.cb ~= 0 then
	    error(fmt("%s: character %q does not fit %d bits", path, v:sub(i, i), spec.cb), 0)
	 end
      end
      return v .. string.rep('\0', spec.len - #v)
   end
   if spec.float and not rawmode then
      if type(v) ~= 'number' then error(fmt("%s: expected number", path), 0) end
      return (string.unpack(ifmt(spec.width), string.pack(spec.float, v)))
   end
   local i = math.tointeger(v)
   if not i then
      error(fmt("%s: expected integer, got %s", path, tostring(v)), 0)
   end
   local nb = spec.nbits or spec.width * 8
   -- accept the signed and the unsigned range
   if nb < 64 and (i < -(1 << (nb - 1)) or i > mask(nb)) then
      error(fmt("%s: value %d does not fit %d bits", path, i, nb), 0)
   end
   return i & mask(nb)
end

local function show(v)
   if math.type(v) == 'integer' then return v < 0 and tostring(v) or fmt('0x%x', v) end
   if type(v) == 'string' then return fmt('%q', v) end
   if type(v) == 'function' then return 'check function' end
   return tostring(v)
end

-- literals match the decoded or the raw value
local function expect_ok(spec, v, raw)
   local e = spec.expect
   if e == nil then return true end
   if type(e) == 'function' then return not not e(v) end
   return v == e or raw == e
end

--
-- memory access
--

local function merge(env, spec)
   local e = {}
   for _, k in ipairs(INHERIT) do
      local v = spec[k]
      if v == nil then v = env[k] end
      e[k] = v
   end
   if spec._bprecious then e.precious = true end
   return e
end

-- a backend that bumps be.gen (ms.staged on discard) drops cached values
local function sync(ctx)
   if ctx.gen ~= ctx.be.gen then ctx.cache, ctx.gen = {}, ctx.be.gen end
end

-- cache entries { w, e, v } by offset; a write drops all entries it overlaps
local function uncache(ctx, off, w)
   for o, c in pairs(ctx.cache) do
      if o < off + w and off < o + c.w then ctx.cache[o] = nil end
   end
end

local function read_unit(ctx, spec, off, env, path)
   if env.access == 'wo' then error(path .. ": write-only", 0) end
   if spec.type == 'str' or spec.type == 'bytes' then
      local b = {}
      for i = 0, spec.len - 1 do
	 b[i + 1] = string.char(ctx.be:read(off + i, 1) & 0xff)
      end
      return table.concat(b)
   end
   sync(ctx)
   local c = not env.volatile and ctx.cache[off]
   if c and c.w == spec.width and c.e == env.endian then return c.v end
   local v = ctx.be:read(off, spec.width) & mask(spec.width * 8)
   if env.endian ~= 'native' and env.endian ~= ctx.endian then
      v = bswap(v, spec.width)
   end
   if not env.volatile then ctx.cache[off] = { w = spec.width, e = env.endian, v = v } end
   return v
end

local function write_unit(ctx, spec, off, env, path, raw)
   if env.access == 'ro' then error(path .. ": read-only", 0) end
   if spec.type == 'str' or spec.type == 'bytes' then
      sync(ctx)
      uncache(ctx, off, #raw)	-- first: a write may fail half way
      for i = 1, #raw do ctx.be:write(off + i - 1, 1, raw:byte(i)) end
      return
   end
   local v = raw
   if env.endian ~= 'native' and env.endian ~= ctx.endian then
      v = bswap(raw, spec.width)
   end
   ctx.be:write(off, spec.width, v)
   sync(ctx)
   uncache(ctx, off, spec.width)
   if env.access == 'wo' then ctx.shadow[off] = raw end
   if not env.volatile then ctx.cache[off] = { w = spec.width, e = env.endian, v = raw } end
end

--
-- bit layout: fields outside registers, read and written byte by byte;
-- bit 0 is the lsb of the first byte (le) or its msb (be), a field
-- continues lsb first (le) or msb first (be) into the next bytes
--

-- part of a field of nbits at bit pos that lies in one byte, from bit got
-- of the field on: number of bits, their shift in the byte and in the value
local function chunk(pos, nbits, got, msb)
   local b = (pos + got) % 8
   local n = math.min(8 - b, nbits - got)
   if msb then return n, 8 - b - n, nbits - got - n end
   return n, b, got
end

-- nbits (<= 64) at bit pos of byte list t
local function getbits(t, pos, nbits, msb)
   local v, got = 0, 0
   while got < nbits do
      local n, bs, vs = chunk(pos, nbits, got, msb)
      v = v | (((t[(pos + got) // 8 + 1] >> bs) & mask(n)) << vs)
      got = got + n
   end
   return v
end

local function setbits(t, pos, nbits, v, msb)
   local got = 0
   while got < nbits do
      local n, bs, vs = chunk(pos, nbits, got, msb)
      local i, m = (pos + got) // 8 + 1, mask(n) << bs
      t[i] = (t[i] & ~m) | (((v >> vs) << bs) & m)
      got = got + n
   end
end

-- a leaf not read as one register: bits outside a register, packed or
-- unaligned strings
local function bitwise(spec, bit)
   return spec._kind == 'bits' or bit ~= 0 or (spec.cb or 8) ~= 8
end

local function leaf_bits(spec)
   return spec._kind == 'bits' and spec.nbits or spec.len * spec.cb
end

-- resolve endian attribute e: le or be, nil inherits parent
local function order(ctx, e, parent)
   if e == 'native' then return ctx.endian end
   return e or parent
end

local function read_leaf(ctx, spec, off, bit, env, path)
   if not bitwise(spec, bit) then return read_unit(ctx, spec, off, env, path) end
   if env.access == 'wo' then error(path .. ": write-only", 0) end
   local msb = order(ctx, env.endian) == 'be'
   local t = {}
   for i = 1, (bit + leaf_bits(spec) + 7) // 8 do t[i] = ctx.be:read(off + i - 1, 1) & 0xff end
   if spec._kind == 'bits' then return getbits(t, bit, spec.nbits, msb) end
   local c = {}
   for i = 0, spec.len - 1 do
      c[i + 1] = string.char(getbits(t, bit + i * spec.cb, spec.cb, msb))
   end
   return table.concat(c)
end

-- bytes shared with other fields are read back first (read-modify-write)
local function write_leaf(ctx, spec, off, bit, env, path, raw)
   if not bitwise(spec, bit) then return write_unit(ctx, spec, off, env, path, raw) end
   if env.access == 'ro' then error(path .. ": read-only", 0) end
   local msb = order(ctx, env.endian) == 'be'
   local nb = leaf_bits(spec)
   local n = (bit + nb + 7) // 8
   local t = {}
   for i = 1, n do t[i] = 0 end
   local head, tail = bit ~= 0, (bit + nb) % 8 ~= 0
   if (head or tail) and (env.precious or env.access == 'wo') then
      error(path .. ": read-modify-write of a precious or write-only field", 0)
   end
   if head then t[1] = ctx.be:read(off, 1) & 0xff end
   if tail and (n > 1 or not head) then t[n] = ctx.be:read(off + n - 1, 1) & 0xff end
   if spec._kind == 'bits' then
      setbits(t, bit, nb, raw, msb)
   else
      for i = 0, spec.len - 1 do
	 setbits(t, bit + i * spec.cb, spec.cb, raw:byte(i + 1), msb)
      end
   end
   sync(ctx)
   uncache(ctx, off, n)		-- first: a write may fail half way
   for i = 1, n do ctx.be:write(off + i - 1, 1, t[i]) end
end

-- le and be fields sharing a byte would overlap: find them. Checked in
-- ms.new, native is only known there. bit: position of spec, open: the byte
-- the fields before it ended in, { byte =, le = path, be = path } or nil;
-- returns open for the fields after it
local function check_order(ctx, spec, endian, bit, path, open)
   if spec._kind == 'unit' or spec._kind == 'bits' then
      local other = endian == 'le' and 'be' or 'le'
      if open and open.byte == bit // 8 and open[other] then
	 error(fmt("%s: endian %s, shares byte 0x%x with %s of endian %s",
		   path, endian, bit // 8, open[other], other), 0)
      end
      local last = bit + spec.bspan
      return last % 8 ~= 0 and { byte = last // 8, [endian] = path } or nil
   end
   endian = order(ctx, spec.endian, endian)
   if spec._kind == 'tlv' then		-- records are whole bytes
      for _, c in pairs(spec.cases) do check_order(ctx, c, endian, 0, path .. '.' .. c.name) end
      return nil
   end
   if spec._kind == 'switch' then	-- variants overlay each other
      local out
      local function variant(c)
	 local o = check_order(ctx, c, endian, bit, path, open)
	 if o and out and o.byte == out.byte then
	    out.le, out.be = out.le or o.le, out.be or o.be
	 elseif o and (not out or o.byte > out.byte) then
	    out = { byte = o.byte, le = o.le, be = o.be }
	 end
      end
      for _, c in pairs(spec.cases) do variant(c) end
      if spec.default then variant(spec.default) end
      return out
   end
   -- elements share bytes only if they start within one, then each
   -- neighbor pair is like the first
   local n, idx = spec.count or 1, { 0 }
   if bit % 8 ~= 0 and n > 1 then idx[2] = 1 end
   if bit % 8 ~= 0 and n > 2 then idx[3] = n - 1 end
   for _, i in ipairs(idx) do
      for _, e in ipairs(spec.fields) do
	 open = check_order(ctx, e.spec, endian, bit + i * (spec.stride or 0) * 8 + e.boff,
			    path .. '.' .. e.spec.name, open)
      end
   end
   return open
end

--
-- objects
--

local OBJ = {}

-- off in bytes, bit 0..7 within the byte at off
local function newobj(ctx, spec, off, env, path, arr, bit)
   local o = setmetatable({}, OBJ)
   priv[o] = { ctx = ctx, spec = spec, off = off, env = env, path = path,
	       arr = arr, bit = bit or 0 }
   return o
end

local function is_scalar(spec)
   return spec._kind == 'bits' or spec._kind == 'unit' and not (spec.bits and #spec.bits > 0)
end

local function elem_get(ctx, spec, off, env, path, bit)
   if is_scalar(spec) then
      return decode(spec, read_leaf(ctx, spec, off, bit or 0, env, path))
   end
   return newobj(ctx, spec, off, env, path, false, bit)
end

local function elem_set(ctx, spec, off, env, path, v, bit)
   if is_scalar(spec) then
      write_leaf(ctx, spec, off, bit or 0, env, path, encode(spec, v, path))
   else
      methods.fromlua(newobj(ctx, spec, off, env, path, false, bit), v)
   end
end

-- byte and bit of field entry e of a region at off, bit
local function fpos(off, bit, e)
   local b = off * 8 + bit + e.boff
   return b // 8, b % 8
end

-- variant of switch entry e in region rspec at roff, or nil, key
local function select_variant(ctx, rspec, roff, renv, rpath, e, rbit)
   local sw = e.spec
   local po = newobj(ctx, rspec, roff, renv, rpath, false, rbit)
   local key
   if type(sw.on) == 'function' then key = sw.on(po) else key = methods.lookup(po, sw.on) end
   local v = e.cases[key]
   if v == nil and type(key) == 'string' and e.sel and e.sel._rev then
      v = e.cases[e.sel._rev[key]]
   end
   return v or sw.default, key
end

local function no_variant(sw, key)
   return fmt("no variant for %s=%s", type(sw.on) == 'string' and sw.on or 'on()', show(key))
end

--
-- tlv: records found by scanning, p.limit is the extent in bytes
--

local HDR = { [1] = { width = 1, size = 1, type = 'u8' }, [2] = { width = 2, size = 2, type = 'u16' },
	      [4] = { width = 4, size = 4, type = 'u32' } }

local function tlv_limit(ctx, s, rspec, roff, renv, rpath)
   local v = s.size
   if type(v) ~= 'number' then
      local po = newobj(ctx, rspec, roff, renv, rpath, false)
      if type(v) == 'string' then v = methods.lookup(po, v) else v = v(po) end
   end
   if not is_off(v) then
      error(fmt("%s.%s: size %s is not a non-negative integer", rpath, s.name, tostring(v)), 0)
   end
   return v
end

local function tlv_obj(ctx, s, off, env, path, limit)
   local o = newobj(ctx, s, off, env, path, false)
   priv[o].limit = limit
   return o
end

-- { {tag, off, len}, ... } of the records in [off, off + limit)
local function tlv_scan(ctx, s, off, env, limit, path)
   local tw, lw = TLVW[s.tag], TLVW[s.len]
   local recs, pos, last = {}, off, off + limit
   while pos + tw <= last do
      local tag = read_unit(ctx, HDR[tw], pos, env, path)
      if s._stop[tag] then break end
      if pos + tw + lw > last then
	 error(fmt("%s: truncated record header at 0x%x", path, pos), 0)
      end
      local len = read_unit(ctx, HDR[lw], pos + tw, env, path)
      local voff = pos + tw + lw
      if voff + len > last then
	 error(fmt("%s: record 0x%x at 0x%x (len %d) overruns the end", path, tag, pos, len), 0)
      end
      recs[#recs + 1] = { tag = tag, off = voff, len = len }
      pos = voff + len
   end
   return recs
end

-- value spec of a record: sized copy for variable length, raw bytes for
-- unknown tags; returns spec, 'fixed' | 'var' | 'raw', or nil, error
local function rec_spec(s, rec)
   local rs = s.cases[rec.tag]
   if not rs then
      return { _kind = 'unit', type = 'bytes', name = fmt('tag_0x%x', rec.tag), width = 1,
	       size = rec.len, len = rec.len, cb = 8, span = rec.len, bspan = rec.len * 8 }, 'raw'
   end
   if rs._varlen then
      return setmetatable({ size = rec.len, len = rec.len, span = rec.len, bspan = rec.len * 8 },
			  { __index = rs }), 'var'
   end
   if rec.len ~= rs.span then
      return nil, fmt("record length %d, expected %d", rec.len, rs.span)
   end
   return rs, 'fixed'
end

local function rec_name(s, tag)
   return s.cases[tag] and s.cases[tag].name or fmt('[0x%x]', tag)
end

-- nth (default first) record for key (name or tag) or nil, tag
local function tlv_find(p, k, nth)
   local s = p.spec
   local tag = math.type(k) == 'integer' and k or s.tags[k]
   if tag == nil then error(fmt("%s: no field '%s'", p.path, tostring(k)), 3) end
   local i = 0
   for _, rec in ipairs(tlv_scan(p.ctx, s, p.off, p.env, p.limit, p.path)) do
      if rec.tag == tag then
	 i = i + 1
	 if i == (nth or 1) then return rec, tag end
      end
   end
   return nil, tag
end

local function tlv_get(p, k)
   local rec, tag = tlv_find(p, k)
   if not rec then return nil end
   local path = p.path .. '.' .. rec_name(p.spec, tag)
   local rs, err = rec_spec(p.spec, rec)
   if not rs then error(path .. ': ' .. err, 0) end
   local env = merge(p.env, rs)
   if rs.count then return newobj(p.ctx, rs, rec.off, env, path, true) end
   return elem_get(p.ctx, rs, rec.off, env, path)
end

local function tlv_set(p, k, v, nth)
   local rec, tag = tlv_find(p, k, nth)
   local path = p.path .. '.' .. rec_name(p.spec, tag)
   if not rec then error(path .. ": no such record, adding records is not supported", 0) end
   local rs, how = rec_spec(p.spec, rec)
   if not rs then error(path .. ': ' .. how, 0) end
   if how ~= 'fixed' then
      local ev = rs.encode and rs.encode(v) or v
      if type(ev) ~= 'string' or #ev > rec.len then
	 error(fmt("%s: expected a string of at most %d bytes, resizing records is not supported", path, rec.len), 0)
      end
   end
   local env = merge(p.env, rs)
   if rs.count then
      methods.fromlua(newobj(p.ctx, rs, rec.off, env, path, true), v)
   else
      elem_set(p.ctx, rs, rec.off, env, path, v)
   end
end

local function resolve(p, k)
   local s = p.spec
   if p.arr then
      local i = math.tointeger(k)
      if not i or i < 0 or i >= s.count then
	 error(fmt("%s: index %s out of range [0, %d)", p.path, tostring(k), s.count), 3)
      end
      return 'elem', s, p.off + i * s.stride, p.env, fmt('%s[%d]', p.path, i), p.bit
   end
   local e = s.byname and s.byname[k]
   if not e then error(fmt("%s: no field '%s'", p.path, tostring(k)), 3) end
   local path = p.path .. '.' .. k
   if s._kind == 'region' then
      local c, env = e.spec, merge(p.env, e.spec)
      if c._kind == 'switch' then
	 local v, key = select_variant(p.ctx, s, p.off, p.env, p.path, e, p.bit)
	 if not v then error(fmt("%s: %s", path, no_variant(c, key)), 3) end
	 c, env = v, merge(env, v)
      end
      local off, bit = fpos(p.off, p.bit, e)
      return 'child', c, off, env, path, bit
   end
   return 'bit', e, p.off, merge(p.env, e), path
end

-- write bitfields of register p in one access, upd = { {bits, raw, env} }
local function rmw(p, upd)
   local s, env = p.spec, p.env
   local cover, new = 0, 0
   for _, x in ipairs(upd) do
      local b, raw, benv = x[1], x[2], x[3]
      if benv.access == 'ro' then error(p.path .. '.' .. b.name .. ": read-only", 0) end
      local m = mask(b.nbits) << b.lo
      cover, new = cover | m, new | ((raw << b.lo) & m)
   end
   local base
   if cover == mask(s.width * 8) then
      base = 0
   elseif env.access == 'wo' then
      base = p.ctx.shadow[p.off] or s.reset or 0
   elseif env.precious then
      error(fmt("%s: read-modify-write of a precious register, write all bits or the raw value", p.path), 0)
   else
      base = read_unit(p.ctx, s, p.off, env, p.path)
   end
   base = base & ~s._w1c
   write_unit(p.ctx, s, p.off, env, p.path, (base & ~cover) | new)
end

function OBJ.__index(o, k)
   local m = methods[k]
   if m then return m end
   local p = priv[o]
   if p.spec._kind == 'tlv' then return tlv_get(p, k) end
   local kind, s, off, env, path, bit = resolve(p, k)
   if kind == 'bit' then
      if env.access == 'wo' then error(path .. ": write-only", 2) end
      local u = read_unit(p.ctx, p.spec, p.off, p.env, p.path)
      return decode(s, (u >> s.lo) & mask(s.nbits))
   elseif kind == 'child' and s.count then
      return newobj(p.ctx, s, off, env, path, true, bit)
   elseif kind == 'child' and s._kind == 'tlv' then
      return tlv_obj(p.ctx, s, off, env, path, tlv_limit(p.ctx, s, p.spec, p.off, p.env, p.path))
   end
   return elem_get(p.ctx, s, off, env, path, bit)
end

function OBJ.__newindex(o, k, v)
   local p = priv[o]
   if p.spec._kind == 'tlv' then return tlv_set(p, k, v) end
   local kind, s, off, env, path, bit = resolve(p, k)
   if kind == 'bit' then
      rmw(p, { { s, encode(s, v, path), env } })
   elseif kind == 'child' and s._kind == 'tlv' then
      local lim = tlv_limit(p.ctx, s, p.spec, p.off, p.env, p.path)
      methods.fromlua(tlv_obj(p.ctx, s, off, env, path, lim), v)
   elseif kind == 'child' and s.count then
      methods.fromlua(newobj(p.ctx, s, off, env, path, true, bit), v)
   else
      elem_set(p.ctx, s, off, env, path, v, bit)
   end
end

-- reg() reads the raw value, reg(v) writes it
function OBJ.__call(o, ...)
   local p = priv[o]
   if p.arr or p.spec._kind ~= 'unit' then error(p.path .. ": not a register", 2) end
   if select('#', ...) == 0 then
      return read_unit(p.ctx, p.spec, p.off, p.env, p.path)
   end
   write_unit(p.ctx, p.spec, p.off, p.env, p.path, encode(p.spec, ..., p.path, true))
end

function OBJ.__len(o)
   local p = priv[o]
   return p.arr and p.spec.count or 0
end

function OBJ.__tostring(o)
   local p = priv[o]
   return fmt("memspec %s %s @%s", p.spec.type, p.path, bpos(p.off * 8 + p.bit))
end

--
-- traversal shared by tolua and dump
--

local function pass(spec, env, opts)
   if env.reserved and not opts.reserved then return false end
   if opts.access and env.access ~= opts.access then return false end
   if opts.filter and not opts.filter(spec, env) then return false end
   return true
end

local collect

local function collect_tlv(ctx, s, off, env, opts, name, root, limit)
   if env.reserved and not opts.reserved then return nil end
   if env.access == 'wo' then return nil end
   local n = { name = name, spec = s, tlv = true, kids = {} }
   if env.precious and not opts.precious and not root then
      n.skipped = 'precious, not read'
      return n
   end
   for _, rec in ipairs(tlv_scan(ctx, s, off, env, limit or s.size, name)) do
      local rs, how = rec_spec(s, rec)
      local cname = rec_name(s, rec.tag)
      local c
      if not rs then
	 c = { name = cname, spec = s.cases[rec.tag], skipped = how }
      else
	 c = collect(ctx, rs, rec.off, merge(env, rs), opts, cname, false, false)
      end
      if c then
	 c.key = s.cases[rec.tag] and s.cases[rec.tag].name or rec.tag
	 n.kids[#n.kids + 1] = c
      end
   end
   return #n.kids > 0 and n or nil
end

-- returns { name, spec, raw, val, kids, arr, skipped } or nil if filtered
function collect(ctx, spec, off, env, opts, name, root, elem, limit, bit)
   bit = bit or 0
   if spec._kind == 'tlv' then
      return collect_tlv(ctx, spec, off, env, opts, name, root, limit)
   end
   if spec.count and not elem then
      local n = { name = name, spec = spec, arr = true, kids = {} }
      for i = 0, spec.count - 1 do
	 local c = collect(ctx, spec, off + i * spec.stride, env, opts,
			   fmt('[%d]', i), root, true, nil, bit)
	 if c then c.idx = i; n.kids[#n.kids + 1] = c end
      end
      return #n.kids > 0 and n or nil
   end
   local n = { name = name, spec = spec }
   if spec._kind == 'region' then
      if env.reserved and not opts.reserved then return nil end
      n.kids = {}
      for _, e in ipairs(spec.fields) do
	 local cs, cenv = e.spec, merge(env, e.spec)
	 local coff, cbit = fpos(off, bit, e)
	 local c
	 if cs._kind == 'switch' then
	    local v, key = select_variant(ctx, spec, off, env, name, e, bit)
	    if v then
	       c = collect(ctx, v, coff, merge(cenv, v), opts, cs.name, false, false, nil, cbit)
	    elseif not (cenv.reserved and not opts.reserved) then
	       c = { name = cs.name, spec = cs, skipped = no_variant(cs, key) }
	    end
	 elseif cs._kind == 'tlv' then
	    local lim = tlv_limit(ctx, cs, spec, off, env, name)
	    c = collect(ctx, cs, coff, cenv, opts, cs.name, false, false, lim)
	 else
	    c = collect(ctx, cs, coff, cenv, opts, cs.name, false, false, nil, cbit)
	 end
	 if c then n.kids[#n.kids + 1] = c end
      end
      return #n.kids > 0 and n or nil
   end
   if env.access == 'wo' or opts.no_w1c and spec.w1c then return nil end
   local bits
   if spec.bits and #spec.bits > 0 then
      bits = {}
      for _, b in ipairs(spec.bits) do
	 local benv = merge(env, b)
	 if benv.access ~= 'wo' and not (opts.no_w1c and b.w1c) and pass(b, benv, opts) then
	    bits[#bits + 1] = b
	 end
      end
      if #bits == 0 then return nil end
   elseif not pass(spec, env, opts) then
      return nil
   end
   -- the object a method is called on counts as explicitly requested
   if env.precious and not opts.precious and not root then
      n.skipped = 'precious, not read'
      return n
   end
   n.raw = read_leaf(ctx, spec, off, bit, env, name)
   n.val = decode(spec, n.raw, opts.raw)
   n.bad = not expect_ok(spec, decode(spec, n.raw), n.raw)
   if bits then
      n.kids = {}
      for _, b in ipairs(bits) do
	 local r = (n.raw >> b.lo) & mask(b.nbits)
	 n.kids[#n.kids + 1] = { name = b.name, spec = b, raw = r,
				 val = decode(b, r, opts.raw),
				 bad = not expect_ok(b, decode(b, r), r) }
      end
   end
   return n
end

local function totable(n)
   if not n.kids then return n.val end
   if n.tlv then	-- repeated records become a list
      local t, cnt = {}, {}
      for _, c in ipairs(n.kids) do
	 if not c.skipped then
	    local k, v = c.key, totable(c)
	    if cnt[k] == 1 then t[k] = { t[k], v }
	    elseif cnt[k] then t[k][#t[k] + 1] = v
	    else t[k] = v end
	    cnt[k] = (cnt[k] or 0) + 1
	 end
      end
      return t
   end
   local t = {}
   for _, c in ipairs(n.kids) do
      if not c.skipped then t[n.arr and c.idx or c.name] = totable(c) end
   end
   return t
end

local function fmtval(n)
   local s = n.spec
   if s.type == 'str' then return fmt('%q', n.val) end
   if s.type == 'bytes' then
      local hex = n.raw:gsub('.', function(c) return fmt('%02x', c:byte()) end)
      return n.val ~= n.raw and fmt('%s (%s)', tostring(n.val), hex) or hex
   end
   local hex = s._kind == 'bits' and fmt('0x%x', n.raw)
      or fmt('0x%0' .. s.width * 2 .. 'x', n.raw)
   if s.float then return fmt('%g (%s)', n.val, hex) end
   if n.val == n.raw then
      return (s._kind == 'bits' and n.raw < 10) and tostring(n.raw) or hex
   end
   return fmt('%s (%s)', tostring(n.val), hex)
end

local function fmtnode(n, depth, out)
   local name = ('  '):rep(depth) .. n.name
   if n.skipped then
      out[#out + 1] = fmt('%-32s <%s>', name, n.skipped)
   elseif n.raw ~= nil then
      local bad = n.bad and fmt(' (expected %s)', show(n.spec.expect)) or ''
      out[#out + 1] = fmt('%-32s = %s%s', name, fmtval(n), bad)
   else
      out[#out + 1] = name
   end
   for _, c in ipairs(n.kids or {}) do fmtnode(c, depth + 1, out) end
end

local OPTS = set('access', 'filter', 'precious', 'reserved', 'raw')

local function collect_obj(o, opts, no_w1c)
   if opts ~= nil then
      if type(opts) ~= 'table' then error("options must be a table", 3) end
      for k in pairs(opts) do
	 if not OPTS[k] then error(fmt("unknown option '%s'", tostring(k)), 3) end
      end
      if opts.access ~= nil and not VCHECK.access[1][opts.access] then
	 error("option access must be ro, rw or wo", 3)
      end
      if opts.filter ~= nil and type(opts.filter) ~= 'function' then
	 error("option filter must be a function", 3)
      end
   end
   local p = priv[o]
   local name = p.path:match('[^.]*$')
   local o2 = { no_w1c = no_w1c }
   for k, v in pairs(opts or {}) do o2[k] = v end
   return collect(p.ctx, p.spec, p.off, p.env, o2, name, true, not p.arr, p.limit, p.bit)
end

--
-- methods
--

-- opts: access='rw', filter=function(spec, env), precious=true,
-- reserved=true, raw=true (no enum/decode conversion)
-- w1c bits are left out: they read a status and writing them clears it
function methods.tolua(o, opts)
   local n = collect_obj(o, opts, true)
   return n and totable(n)
end

function M.dumps(o, opts)
   local n = collect_obj(o, opts)
   if not n then return '' end
   local out = {}
   fmtnode(n, 0, out)
   return table.concat(out, '\n')
end

function methods.dump(o, opts) print(M.dumps(o, opts)) end

-- write a tolua() style value back, fields in spec order
function methods.fromlua(o, v)
   if v == nil then return end	-- e.g. an empty tolua() snapshot
   local p = priv[o]
   local s = p.spec
   if s._kind == 'tlv' then
      if type(v) ~= 'table' then error(fmt("%s: expected a table", p.path), 2) end
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = k end
      table.sort(keys, function(a, b)
	 local ta, tb = s.tags[a] or a, s.tags[b] or b
	 if type(ta) ~= type(tb) then return type(ta) == 'number' end
	 return ta < tb
      end)
      local cnt = {}
      for _, rec in ipairs(tlv_scan(p.ctx, s, p.off, p.env, p.limit, p.path)) do
	 cnt[rec.tag] = (cnt[rec.tag] or 0) + 1
      end
      for _, k in ipairs(keys) do
	 local tag = math.type(k) == 'integer' and k or s.tags[k]
	 local n = tag and cnt[tag] or 0
	 if n > 1 then	-- repeated records, a list as from tolua
	    local l = v[k]
	    if type(l) ~= 'table' or #l ~= n then
	       error(fmt("%s.%s: expected a list of %d values", p.path, rec_name(s, tag), n), 2)
	    end
	    for i = 1, n do tlv_set(p, k, l[i], i) end
	 else
	    o[k] = v[k]
	 end
      end
      return
   end
   if p.arr then
      if type(v) ~= 'table' then
	 error(fmt("%s: expected table indexed 0..%d", p.path, s.count - 1), 2)
      end
      for k in pairs(v) do resolve(p, k) end
      for i = 0, s.count - 1 do if v[i] ~= nil then o[i] = v[i] end end
      return
   end
   if s._kind == 'unit' and type(v) ~= 'table' then
      if is_scalar(s) then
	 write_leaf(p.ctx, s, p.off, p.bit, p.env, p.path, encode(s, v, p.path))
      else
	 o(v)
      end
      return
   end
   if type(v) ~= 'table' or (s._kind == 'unit' and is_scalar(s)) then
      error(fmt("%s: unexpected %s", p.path, type(v)), 2)
   end
   for k in pairs(v) do resolve(p, k) end
   if s._kind == 'unit' then
      local upd = {}
      for _, b in ipairs(s.bits) do
	 if v[b.name] ~= nil then
	    local path = p.path .. '.' .. b.name
	    upd[#upd + 1] = { b, encode(b, v[b.name], path), merge(p.env, b) }
	 end
      end
      if #upd > 0 then rmw(p, upd) end
      return
   end
   for _, e in ipairs(s.fields) do
      local name = e.spec.name
      if v[name] ~= nil then o[name] = v[name] end
   end
end

-- iterate names and attributes without reading memory
function methods.fields(o)
   local p = priv[o]
   local s = p.spec
   if p.arr then
      local i = -1
      return function()
	 i = i + 1
	 if i < s.count then
	    return i, { type = s.type, off = p.off + i * s.stride, bit = p.bit ~= 0 and p.bit or nil,
			access = p.env.access, precious = p.env.precious }
	 end
      end
   end
   if s._kind == 'tlv' then
      local i = 0
      return function()
	 i = i + 1
	 local tag = s.order[i]
	 if not tag then return end
	 local c = s.cases[tag]
	 return c.name, { type = c.type, tag = tag, access = merge(p.env, c).access, doc = c.doc }
      end
   end
   local list = s.fields or s.bits or {}
   local i = 0
   return function()
      i = i + 1
      local e = list[i]
      if not e then return end
      local c = e.spec or e
      local env = merge(p.env, c)
      local off, bit = p.off, p.bit
      if e.boff then off, bit = fpos(p.off, p.bit, e) end
      return c.name, { type = c.type, off = off, bit = bit ~= 0 and bit or nil, lo = c.lo,
		       hi = c.hi, width = c._run and c.nbits or nil, count = c.count, access = env.access,
		       precious = env.precious, reserved = env.reserved,
		       doc = c.doc }
   end
end

OBJ.__pairs = function(o) return methods.fields(o) end

-- lookup("uart[2].ier.mode") reads, lookup(path, v) writes
function methods.lookup(o, path, ...)
   if type(path) ~= 'string' then error("path must be a string", 2) end
   local keys, pos = parse_path(path)
   if not keys then error(fmt("bad path '%s' at %d", path, pos), 2) end
   if #keys == 0 then return o end
   local cur = o
   for i = 1, #keys - 1 do cur = cur[keys[i]] end
   if select('#', ...) > 0 then
      cur[keys[#keys]] = ...
   else
      return cur[keys[#keys]]
   end
end

-- drop cached values of non-volatile registers (whole object tree)
function methods.refresh(o) priv[o].ctx.cache = {} end

-- read all expect anchors below spec, append mismatches to out
local function anchors(ctx, spec, off, env, path, out, elem, bit)
   bit = bit or 0
   if spec.count and not elem then
      for i = 0, spec.count - 1 do
	 anchors(ctx, spec, off + i * spec.stride, env, fmt('%s[%d]', path, i), out, true, bit)
      end
      return
   end
   if spec._kind == 'region' then
      for _, e in ipairs(spec.fields) do
	 local c = e.spec
	 local cpath = path .. '.' .. c.name
	 local coff, cbit = fpos(off, bit, e)
	 if c._kind == 'switch' then
	    local v, key = select_variant(ctx, spec, off, env, path, e, bit)
	    if not v then
	       out[#out + 1] = cpath .. ': ' .. no_variant(c, key)
	    elseif v._hasexpect then
	       anchors(ctx, v, coff, merge(merge(env, c), v), cpath, out, false, cbit)
	    end
	 elseif c._hasexpect then
	    anchors(ctx, c, coff, merge(env, c), cpath, out, false, cbit)
	 end
      end
      return
   end
   -- precious or wo inherited from a region, not visible in the spec
   if env.precious or env.access == 'wo' then
      out[#out + 1] = path .. ": expect on a precious or write-only register"
      return
   end
   local raw = read_leaf(ctx, spec, off, bit, env, path)
   local function cmp(s, r, p)
      local v = decode(s, r)
      if not expect_ok(s, v, r) then
	 out[#out + 1] = fmt('%s: expected %s, got %s', p, show(s.expect), show(v))
      end
   end
   if spec.expect ~= nil then cmp(spec, raw, path) end
   for _, b in ipairs(spec.bits or {}) do
      if b.expect ~= nil then
	 cmp(b, (raw >> b.lo) & mask(b.nbits), path .. '.' .. b.name)
      end
   end
end

-- check expect anchors: returns ok, list of mismatches
function methods.verify(o)
   local p = priv[o]
   local out = {}
   if p.spec._hasexpect then
      anchors(p.ctx, p.spec, p.off, p.env, p.path, out, not p.arr, p.bit)
   end
   return #out == 0, out
end

function methods.pp(o) print(M.pps(o)) end
function methods.cstruct(o) return M.cstruct(o) end

--
-- structure output
--

-- spec and bit position
local function spec_of(x)
   local p = priv[x]
   if p then return p.spec, p.off * 8 + p.bit end
   return x, 0
end

local function attrs(s)
   local a = {}
   if s.access then a[#a + 1] = s.access end
   if s.precious or s._bprecious then a[#a + 1] = 'precious' end
   if s.w1c then a[#a + 1] = 'w1c' end
   if s.reserved then a[#a + 1] = 'reserved' end
   if s.volatile == false then a[#a + 1] = 'nonvolatile' end
   if s.endian and s.endian ~= 'native' then a[#a + 1] = s.endian end
   if s.enum then a[#a + 1] = 'enum' end
   if s.decode then a[#a + 1] = 'decode' end
   if s.cb and s.cb ~= 8 then a[#a + 1] = 'charbits=' .. s.cb end
   if s.count and s.stride ~= s.size then a[#a + 1] = fmt('stride=0x%x', s.stride) end
   if s.expect ~= nil then a[#a + 1] = 'expect=' .. show(s.expect) end
   if s._kind == 'switch' then
      a[#a + 1] = 'on=' .. (type(s.on) == 'string' and s.on or 'function')
   end
   if s._kind == 'tlv' then
      a[#a + 1] = fmt('tag=%s len=%s', s.tag, s.len)
      if type(s.size) ~= 'number' then
	 a[#a + 1] = 'size=' .. (type(s.size) == 'string' and s.size or 'function')
      end
      if s.stop then
	 local st = {}
	 for _, x in ipairs(s.stop) do st[#st + 1] = fmt('0x%x', x) end
	 a[#a + 1] = 'stop=' .. table.concat(st, ',')
      end
   end
   if s.doc then a[#a + 1] = '-- ' .. s.doc end
   return table.concat(a, ' ')
end

-- bp: bit position, shown as 0x<byte> or 0x<byte>:<bit>
local function pplines(s, bp, depth, out, label)
   local name = ('  '):rep(depth) .. (label or '') .. s.name
      .. (s.count and fmt('[%d]', s.count) or '')
   local line
   if s._kind == 'bits' and not s._run then
      local r = s.lo == s.hi and fmt('[%d]', s.lo) or fmt('[%d:%d]', s.hi, s.lo)
      line = fmt('%-32s %8s %-8s %s', name, '', r, attrs(s))
   else
      local ty = s._kind == 'tlv' and type(s.size) ~= 'number' and '{?}'
	 or s._run and fmt('bits:%d', s.nbits)
	 or (s._kind == 'region' or s._kind == 'switch') and s.bspan % 8 ~= 0 and fmt('{%d bits}', s.bspan)
	 or (s._kind == 'region' or s._kind == 'switch' or s._kind == 'tlv') and fmt('{0x%x}', s.size)
	 or (s.len and s.len > 1) and fmt('%s[%d]', s.type, s.len)
	 or s.type
      local pos = not bp and '-' or bp % 8 == 0 and fmt('0x%06x', bp // 8)
	 or fmt('0x%04x:%d', bp // 8, bp % 8)
      line = fmt('%-32s %8s %-8s %s', name, pos, ty, attrs(s))
   end
   out[#out + 1] = line:gsub('%s+$', '')
   for _, e in ipairs(s.fields or s.bits or {}) do
      pplines(e.spec or e, bp and bp + (e.boff or 0), depth + 1, out)
   end
   if s._kind == 'tlv' then	-- record offsets are only known at runtime
      for _, k in ipairs(s.order) do
	 pplines(s.cases[k], nil, depth + 1, out, fmt('tag 0x%x: ', k))
      end
   end
   if s._kind == 'switch' then
      for _, k in ipairs(s.order) do
	 pplines(s.cases[k], bp, depth + 1, out, 'case ' .. show(k) .. ': ')
      end
      if s.default then pplines(s.default, bp, depth + 1, out, 'default: ') end
   end
end

function M.pps(x)
   local s, off = spec_of(x)
   local out = {}
   pplines(s, off, 0, out)
   return table.concat(out, '\n')
end

function M.pp(x) print(M.pps(x)) end

local CT = { u8 = 'uint8_t', u16 = 'uint16_t', u32 = 'uint32_t', u64 = 'uint64_t',
	     s8 = 'int8_t', s16 = 'int16_t', s32 = 'int32_t', s64 = 'int64_t',
	     f32 = 'float', f64 = 'double', str = 'char', bytes = 'uint8_t' }

local function ccomment(s)
   local a = attrs(s)
   return a ~= '' and ('\t/* ' .. a .. ' */') or ''
end

local cdecl

local function cfields(s, ind, out)
   local pos, npad = 0, 0
   local function pad(n)
      out[#out + 1] = fmt('%suint8_t _rsvd%d[0x%x];', ind, npad, n)
      npad = npad + 1
   end
   for _, e in ipairs(s.fields) do
      if e.off < pos then
	 error(fmt("cstruct: %s.%s lies in the stride padding of the previous array",
		   s.name, e.spec.name), 0)
      end
      if e.off > pos then pad(e.off - pos) end
      cdecl(e.spec, ind, out)
      -- a C array also pads its last element to the stride
      local c = e.spec
      pos = e.off + (c.count and c.count * c.stride or c.span)
   end
   if s.size > pos then pad(s.size - pos) end
end

cdecl = function(s, ind, out, elem)
   local suffix = ''
   if s.count and not elem then
      local padn = s.stride - s.size
      if padn > 0 then
	 out[#out + 1] = ind .. 'struct {' .. ccomment(s)
	 if s._kind == 'region' then
	    cfields(s, ind .. '\t', out)
	 else
	    cdecl(s, ind .. '\t', out, true)
	 end
	 out[#out + 1] = fmt('%s\tuint8_t _pad[0x%x];', ind, padn)
	 out[#out + 1] = fmt('%s} %s[%d];', ind, s.name, s.count)
	 return
      end
      suffix = fmt('[%d]', s.count)
   end
   if s._kind == 'region' then
      out[#out + 1] = ind .. 'struct {' .. ccomment(s)
      cfields(s, ind .. '\t', out)
      out[#out + 1] = fmt('%s} %s%s;', ind, s.name, suffix)
   elseif s._kind == 'tlv' then
      local n = type(s.size) == 'number' and fmt('0x%x', s.size) or ''
      out[#out + 1] = fmt('%suint8_t %s[%s];%s', ind, s.name, n, ccomment(s))
   elseif s._kind == 'switch' then
      out[#out + 1] = ind .. 'union {' .. ccomment(s)
      local vs = {}
      for _, k in ipairs(s.order) do vs[#vs + 1] = s.cases[k] end
      vs[#vs + 1] = s.default
      local max = 0
      for _, v in ipairs(vs) do
	 cdecl(v, ind .. '\t', out)
	 max = math.max(max, v.count and v.count * v.stride or v.size)
      end
      if s.size > max then out[#out + 1] = fmt('%s\tuint8_t _size[0x%x];', ind, s.size) end
      out[#out + 1] = fmt('%s} %s;', ind, s.name)
   elseif s.bits and #s.bits > 0 then
      local t = CT[s.type]
      local bt = (t:gsub('^int', 'uint'))	-- bits read unsigned
      local sorted = { table.unpack(s.bits) }
      table.sort(sorted, function(a, b) return a.lo < b.lo end)
      out[#out + 1] = ind .. 'union {' .. ccomment(s)
      out[#out + 1] = fmt('%s\t%s raw;', ind, t)
      out[#out + 1] = ind .. '\tstruct {'
      local pos = 0
      for _, b in ipairs(sorted) do
	 if b.lo > pos then out[#out + 1] = fmt('%s\t\t%s :%d;', ind, bt, b.lo - pos) end
	 out[#out + 1] = fmt('%s\t\t%s %s:%d;%s', ind, bt, b.name, b.nbits, ccomment(b))
	 pos = b.hi + 1
      end
      if pos < s.width * 8 then
	 out[#out + 1] = fmt('%s\t\t%s :%d;', ind, bt, s.width * 8 - pos)
      end
      out[#out + 1] = ind .. '\t};'
      out[#out + 1] = fmt('%s} %s%s;', ind, s.name, suffix)
   elseif s.type == 'str' or s.type == 'bytes' then
      out[#out + 1] = fmt('%s%s %s%s[%d];%s', ind, CT[s.type], s.name, suffix,
			  s.size, ccomment(s))
   else
      out[#out + 1] = fmt('%s%s %s%s;%s', ind, CT[s.type], s.name, suffix, ccomment(s))
   end
end

-- C alignment of s, and whether every field sits at a naturally aligned
-- offset; if not, cstruct emits packed structs to keep the offsets exact
local function calign(s)
   if s._kind == 'unit' then
      local a = (s.type == 'str' or s.type == 'bytes') and 1 or s.width
      return a, not s.count or s.stride % a == 0
   end
   if s._kind == 'tlv' then return 1, true end
   local a, ok = 1, true
   local function child(c, off)
      local ca, cok = calign(c)
      a = math.max(a, ca)
      ok = ok and cok and off % ca == 0
   end
   if s._kind == 'switch' then
      for _, k in ipairs(s.order) do child(s.cases[k], 0) end
      if s.default then child(s.default, 0) end
   else
      for _, e in ipairs(s.fields) do child(e.spec, e.off) end
   end
   return a, ok and s.size % a == 0 and (not s.count or s.stride % a == 0)
end

function M.cstruct(x)
   local s = spec_of(x)
   if s._bitlaid or s._run or (s.cb and s.cb ~= 8) then
      error(fmt("cstruct: bits outside a register or charbits in %s: not implemented", s.name), 2)
   end
   local out = {}
   if s._kind == 'region' then
      out[1] = fmt('struct %s {', s.name)
      cfields(s, '\t', out)
      out[#out + 1] = '};'
   else
      cdecl(s, '', out)
   end
   local c = table.concat(out, '\n') .. '\n'
   if not select(2, calign(s)) then
      c = c:gsub('struct {', 'struct __attribute__((packed)) {')
	 :gsub('union {', 'union __attribute__((packed)) {')
	 :gsub('^struct ([%w_]+) {', 'struct __attribute__((packed)) %1 {')
   end
   if c:find(':%d+;') then
      c = '/* bitfield order: GCC on a little-endian host */\n' .. c
   end
   return c
end

--
-- backends and instantiation
--

-- string buffer in byte order endian (default: host),
-- :tostring() returns the (modified) contents
function M.buffer(s, endian)
   endian = endian or HOST
   if endian ~= 'le' and endian ~= 'be' then
      error("buffer: endian must be le or be", 2)
   end
   if type(s) ~= 'string' then error("buffer: expected a string", 2) end
   local b = { s = s, endian = endian }
   local function check(self, off, w)
      if off < 0 or off + w > #self.s then
	 error(fmt("buffer: access 0x%x+%d out of range (size 0x%x)", off, w, #self.s), 0)
      end
   end
   function b:read(off, w)
      check(self, off, w)
      return (string.unpack(ifmt(w, self.endian), self.s, off + 1))
   end
   function b:write(off, w, v)
      check(self, off, w)
      self.s = self.s:sub(1, off) .. string.pack(ifmt(w, self.endian), v) .. self.s:sub(off + w + 1)
   end
   function b:tostring() return self.s end
   return b
end

local RD = { [1] = 'read_u8', [2] = 'read_u16', [4] = 'read_u32', [8] = 'read_u64' }
local WR = { [1] = 'write_u8', [2] = 'write_u16', [4] = 'write_u32', [8] = 'write_u64' }


-- file backend, e.g. sysfs eeprom or nvmem; read-only if not writable
function M.file(path, endian)
   endian = endian or HOST
   if endian ~= 'le' and endian ~= 'be' then
      error("file: endian must be le or be", 2)
   end
   local f, ro = io.open(path, 'r+b'), false
   if not f then
      local err
      f, err = io.open(path, 'rb')
      if not f then error("file: " .. err, 2) end
      ro = true
   end
   f:setvbuf('no')
   local b = { f = f, path = path, endian = endian, readonly = ro }
   function b:read(off, w)
      self.f:seek('set', off)
      local s = self.f:read(w)
      if not s or #s < w then
	 error(fmt("file %s: short read at 0x%x+%d", self.path, off, w), 0)
      end
      return (string.unpack(ifmt(w, self.endian), s))
   end
   function b:write(off, w, v)
      if self.readonly then error(fmt("file %s: opened read-only", self.path), 0) end
      self.f:seek('set', off)
      assert(self.f:write(string.pack(ifmt(w, self.endian), v)))
      assert(self.f:flush())
   end
   function b:close() self.f:close() end
   return b
end

-- differences between two tolua() tables: { {path, old, new}, ... },
-- sorted by path; keys missing on one side give nil
function M.diff(a, b)
   local out = {}
   local function key(prefix, k)
      if math.type(k) == 'integer' then return fmt('%s[%d]', prefix, k) end
      return prefix == '' and k or prefix .. '.' .. k
   end
   local function walk(x, y, prefix)
      if type(x) == 'table' and type(y) == 'table' then
	 local keys, seen = {}, {}
	 for k in pairs(x) do keys[#keys + 1] = k; seen[k] = true end
	 for k in pairs(y) do if not seen[k] then keys[#keys + 1] = k end end
	 table.sort(keys, function(k1, k2)
	    local n1, n2 = type(k1) == 'number', type(k2) == 'number'
	    if n1 ~= n2 then return n1 end
	    return k1 < k2
	 end)
	 for _, k in ipairs(keys) do walk(x[k], y[k], key(prefix, k)) end
      elseif x ~= y then
	 out[#out + 1] = { path = prefix, old = x, new = y }
      end
   end
   walk(a, b, '')
   return out
end

-- wrapper that keeps writes in memory until commit(): reads see the
-- pending bytes laid over the backend, commit() writes each (off, width)
-- once with its final value, in first-write order. Not for registers with
-- side effects: repeated writes to one address collapse into one.
function M.staged(be)
   if type(be) ~= 'table' or not be.read then error("staged: expected a backend", 2) end
   local st = { be = be, endian = be.endian or HOST }
   local function f(w) return ifmt(w, st.endian) end

   function st:read(off, w)
      local b, n = {}, 0
      for i = 0, w - 1 do
	 b[i + 1] = self.bytes[off + i]
	 if b[i + 1] then n = n + 1 end
      end
      if n == w then return (string.unpack(f(w), string.char(table.unpack(b)))) end
      local v = self.be:read(off, w)
      if n == 0 then return v end
      local s = { string.pack(f(w), v & mask(w * 8)):byte(1, w) }
      for i = 1, w do s[i] = b[i] or s[i] end
      return (string.unpack(f(w), string.char(table.unpack(s))))
   end

   -- errors other than read-only (range, bus) only show at commit()
   function st:write(off, w, v)
      if self.be.readonly then
	 error("staged: backend opened read-only", 0)
      end
      local s = string.pack(f(w), v)
      for i = 0, w - 1 do self.bytes[off + i] = s:byte(i + 1) end
      local key = off .. '/' .. w
      if not self.seen[key] then
	 self.seen[key] = true
	 self.log[#self.log + 1] = { off = off, width = w }
      end
   end

   -- { {off, width, value}, ... } in commit order
   function st:pending()
      local out = {}
      for _, e in ipairs(self.log) do
	 local b = {}
	 for i = 0, e.width - 1 do b[i + 1] = self.bytes[e.off + i] end
	 out[#out + 1] = { off = e.off, width = e.width,
			   value = (string.unpack(f(e.width), string.char(table.unpack(b)))) }
      end
      return out
   end

   function st:discard()
      self.bytes, self.log, self.seen = {}, {}, {}
      self.gen = (self.gen or 0) + 1
   end

   function st:close() if self.be.close then self.be:close() end end

   -- keep entries from index first on, drop the bytes only written ones covered
   local function keep_from(self, first)
      local log, bytes = {}, {}
      for i = first, #self.log do log[#log + 1] = self.log[i] end
      self:discard()
      for _, e in ipairs(log) do
	 self.seen[e.off .. '/' .. e.width] = true
	 for i = 0, e.width - 1 do bytes[e.off + i] = true end
      end
      self.log = log
      return bytes
   end

   -- opts: verify=true reads every write back
   function st:commit(opts)
      if opts ~= nil then
	 if type(opts) ~= 'table' then error("staged: commit options must be a table", 2) end
	 for k in pairs(opts) do
	    if k ~= 'verify' then error(fmt("staged: unknown commit option '%s'", tostring(k)), 2) end
	 end
      end
      local verify = opts and opts.verify
      local p = self:pending()
      for n, d in ipairs(p) do
	 local ok, err = pcall(function()
	    self.be:write(d.off, d.width, d.value)
	    if not verify then return end
	    local m = mask(d.width * 8)
	    local got = self.be:read(d.off, d.width) & m
	    if got ~= d.value & m then
	       error(fmt("0x%x: wrote 0x%x, read back 0x%x", d.off, d.value & m, got), 0)
	    end
	 end)
	 if not ok then
	    local old = self.bytes
	    local cover = keep_from(self, n)
	    for o in pairs(cover) do self.bytes[o] = old[o] end
	    error(fmt("staged: commit failed after %d of %d writes: %s", n - 1, #p, tostring(err)), 2)
	 end
      end
      self:discard()
   end

   st:discard()
   return st
end

-- physical memory via lua-devmem
function M.devmem(file, off, len)
   return {
      m = require('devmem').new(file, off, len),
      endian = HOST,
      read = function(self, o, w) return self.m[RD[w]](self.m, o) end,
      write = function(self, o, w, v) self.m[WR[w]](self.m, o, v) end,
   }
end

-- backend: ms.buffer, ms.file, ms.devmem or a table with read/write
-- opts: verify=false skips the expect anchor check
function M.new(spec, be, base, opts)
   spec = node(spec)
   if spec._kind == 'bits' then error("bits need an enclosing region or register", 2) end
   if spec._kind == 'switch' then error("switch needs an enclosing region", 2) end
   if spec._varlen then error(fmt("%s: needs a length outside of a tlv", spec.name), 2) end
   if spec._dyn and spec._kind == 'tlv' then
      error("tlv with a runtime size needs an enclosing region", 2)
   end
   if type(be) ~= 'table' or not be.read then error("expected a backend", 2) end
   if be.endian ~= nil and be.endian ~= 'le' and be.endian ~= 'be' then
      error("backend: endian must be le or be", 2)
   end
   if base ~= nil and not is_off(base) then
      error("base must be a non-negative integer", 2)
   end
   if opts ~= nil then
      if type(opts) ~= 'table' then error("options must be a table", 2) end
      for k in pairs(opts) do
	 if k ~= 'verify' then error(fmt("unknown option '%s'", tostring(k)), 2) end
      end
   end
   local ctx = { be = be, endian = be.endian or HOST, cache = {}, shadow = {},
		 gen = be.gen }
   local fits, err = pcall(check_order, ctx, spec, ctx.endian, 0, spec.name)
   if not fits then error(err, 2) end
   local o = newobj(ctx, spec, base or 0, merge(DEFAULT_ENV, spec), spec.name,
		    spec.count ~= nil)
   if spec._kind == 'tlv' then priv[o].limit = spec.size end
   if not (opts and opts.verify == false) then
      local ok, errs = methods.verify(o)
      if not ok then
	 error("expect mismatch (wrong base or backend?):\n  " .. table.concat(errs, '\n  '), 2)
      end
   end
   return o
end

return M
