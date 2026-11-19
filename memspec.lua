-- memspec: declarative memory region DSL (Lua 5.3+)
--
-- spec:    region / u8..u64 / s8..s64 / f32 / f64 / str / bytes / bits
-- object:  ms.new(spec, backend [, base]) -> indexable, writable object
-- backend: :read(off, width) / :write(off, width, val), values in the
--          byte order of backend.endian (default: host)
--          (ms.buffer, ms.mmap, ms.devmem)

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
   bytes = set('at', 'count', 'stride', 'decode', 'encode', 'expect',
	       table.unpack(COMMON)),
   bits = set('enum', 'decode', 'encode', 'expect', 'w1c', table.unpack(COMMON)),
}

-- attribute value checks
local function is_off(v) return math.type(v) == 'integer' and v >= 0 end
local function is(t) return function(v) return type(v) == t end end
local VCHECK = {
   at = { is_off, 'a non-negative integer' },
   count = { is_off, 'a non-negative integer' },
   stride = { is_off, 'a non-negative integer' },
   size = { is_off, 'a non-negative integer' },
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
   expect = { function(v) return set('number', 'string', 'function')[type(v)] end,
	      'a number, string or function' },
}

local function mask(n) return n >= 64 and -1 or (1 << n) - 1 end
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
      elseif not ATTRS[attrs][k] then
	 error(fmt("%s: unknown attribute '%s'", name, tostring(k)), 3)
      else
	 local c = VCHECK[k]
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

-- `ms.u16 "x"` without a table is a curried function: finish it
local function node(c)
   if type(c) == 'function' then c = c({}) end
   if type(c) ~= 'table' or not c._kind then
      error("not a memspec node: " .. tostring(c), 3)
   end
   return c
end

local function finish_count(n)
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
end

function M.region(name)
   return function(t)
      local n = init('region', 'region', 'region', name, t)
      n.fields, n.byname = {}, {}
      local pos = 0
      for _, c in ipairs(t) do
	 c = node(c)
	 if c._kind == 'bits' then
	    error(fmt("%s.%s: bits must be inside a register", name, c.name), 2)
	 end
	 if n.byname[c.name] then
	    error(fmt("%s: duplicate field '%s'", name, c.name), 2)
	 end
	 local off = c.at or pos
	 if off < pos then
	    error(fmt("%s.%s: at=0x%x overlaps previous field (next free 0x%x)",
		      name, c.name, off, pos), 2)
	 end
	 if c._hasexpect then n._hasexpect = true end
	 local e = { spec = c, off = off }
	 n.fields[#n.fields + 1] = e
	 n.byname[c.name] = e
	 pos = off + c.span
      end
      if #n.fields == 0 and not n.size then
	 error(fmt("%s: empty region without size", name), 2)
      end
      if n.size and n.size < pos then
	 error(fmt("%s: size 0x%x < content 0x%x", name, n.size, pos), 2)
      end
      n.size = n.size or pos
      finish_count(n)
      return n
   end
end

local function unit(typ)
   local ti = TYPES[typ]
   return function(name)
      return function(t)
	 local n = init('unit', 'unit', typ, name, t)
	 n.width, n.size, n.signed, n.float = ti.w, ti.w, ti.signed, ti.float
	 n.bits, n.byname = {}, {}
	 local used = 0
	 for _, c in ipairs(t) do
	    c = node(c)
	    if c._kind ~= 'bits' then
	       error(fmt("%s: only bits allowed inside a register", name), 2)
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
	 finish_count(n)
	 return n
      end
   end
end

for typ in pairs(TYPES) do M[typ] = unit(typ) end

local function bytes(typ)
   return function(name)
      return function(t)
	 local n = init('unit', 'bytes', typ, name, t, 1)
	 local len = t[1]
	 if math.type(len) ~= 'integer' or len < 1 then
	    error(fmt("%s: expected {length}", name), 2)
	 end
	 n.width, n.size = 1, len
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
end

M.str = bytes('str')	-- NUL padded string
M.bytes = bytes('bytes')	-- raw byte string

-- bits "x" {lo [, hi]}, either order
function M.bits(name)
   return function(t)
      local n = init('bits', 'bits', 'bits', name, t, 2)
      local a, b = t[1], t[2] or t[1]
      if math.type(a) ~= 'integer' or math.type(b) ~= 'integer' or a < 0 or b < 0 then
	 error(fmt("%s: expected {lo [, hi]}", name), 2)
      end
      n.lo, n.hi = math.min(a, b), math.max(a, b)
      n.nbits = n.hi - n.lo + 1
      return n
   end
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
      if type(v) ~= 'string' or #v > spec.size then
	 error(fmt("%s: expected string of at most %d bytes", path, spec.size), 0)
      end
      return v .. string.rep('\0', spec.size - #v)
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

local function read_unit(ctx, spec, off, env, path)
   if env.access == 'wo' then error(path .. ": write-only", 0) end
   if spec.type == 'str' or spec.type == 'bytes' then
      local b = {}
      for i = 0, spec.size - 1 do
	 b[i + 1] = string.char(ctx.be:read(off + i, 1) & 0xff)
      end
      return table.concat(b)
   end
   if not env.volatile and ctx.cache[off] then return ctx.cache[off] end
   local v = ctx.be:read(off, spec.width) & mask(spec.width * 8)
   if env.endian ~= 'native' and env.endian ~= ctx.endian then
      v = bswap(v, spec.width)
   end
   if not env.volatile then ctx.cache[off] = v end
   return v
end

local function write_unit(ctx, spec, off, env, path, raw)
   if env.access == 'ro' then error(path .. ": read-only", 0) end
   if spec.type == 'str' or spec.type == 'bytes' then
      for i = 1, #raw do ctx.be:write(off + i - 1, 1, raw:byte(i)) end
      return
   end
   local v = raw
   if env.endian ~= 'native' and env.endian ~= ctx.endian then
      v = bswap(raw, spec.width)
   end
   ctx.be:write(off, spec.width, v)
   if env.access == 'wo' then ctx.shadow[off] = raw end
   if not env.volatile then ctx.cache[off] = raw end
end

--
-- objects
--

local OBJ = {}

local function newobj(ctx, spec, off, env, path, arr)
   local o = setmetatable({}, OBJ)
   priv[o] = { ctx = ctx, spec = spec, off = off, env = env, path = path,
	       arr = arr }
   return o
end

local function is_scalar(spec)
   return spec._kind == 'unit' and not (spec.bits and #spec.bits > 0)
end

local function elem_get(ctx, spec, off, env, path)
   if is_scalar(spec) then
      return decode(spec, read_unit(ctx, spec, off, env, path))
   end
   return newobj(ctx, spec, off, env, path, false)
end

local function elem_set(ctx, spec, off, env, path, v)
   if is_scalar(spec) then
      write_unit(ctx, spec, off, env, path, encode(spec, v, path))
   else
      methods.fromlua(newobj(ctx, spec, off, env, path, false), v)
   end
end

local function resolve(p, k)
   local s = p.spec
   if p.arr then
      local i = math.tointeger(k)
      if not i or i < 0 or i >= s.count then
	 error(fmt("%s: index %s out of range [0, %d)", p.path, tostring(k), s.count), 3)
      end
      return 'elem', s, p.off + i * s.stride, p.env, fmt('%s[%d]', p.path, i)
   end
   local e = s.byname and s.byname[k]
   if not e then error(fmt("%s: no field '%s'", p.path, tostring(k)), 3) end
   local path = p.path .. '.' .. k
   if s._kind == 'region' then
      return 'child', e.spec, p.off + e.off, merge(p.env, e.spec), path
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
   local kind, s, off, env, path = resolve(p, k)
   if kind == 'bit' then
      if env.access == 'wo' then error(path .. ": write-only", 2) end
      local u = read_unit(p.ctx, p.spec, p.off, p.env, p.path)
      return decode(s, (u >> s.lo) & mask(s.nbits))
   elseif kind == 'child' and s.count then
      return newobj(p.ctx, s, off, env, path, true)
   end
   return elem_get(p.ctx, s, off, env, path)
end

function OBJ.__newindex(o, k, v)
   local p = priv[o]
   local kind, s, off, env, path = resolve(p, k)
   if kind == 'bit' then
      rmw(p, { { s, encode(s, v, path), env } })
   elseif kind == 'child' and s.count then
      methods.fromlua(newobj(p.ctx, s, off, env, path, true), v)
   else
      elem_set(p.ctx, s, off, env, path, v)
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
   return fmt("memspec %s %s @0x%x", p.spec.type, p.path, p.off)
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

-- returns { name, spec, raw, val, kids, arr, skipped } or nil if filtered
local function collect(ctx, spec, off, env, opts, name, root, elem)
   if spec.count and not elem then
      local n = { name = name, spec = spec, arr = true, kids = {} }
      for i = 0, spec.count - 1 do
	 local c = collect(ctx, spec, off + i * spec.stride, env, opts,
			   fmt('[%d]', i), root, true)
	 if c then c.idx = i; n.kids[#n.kids + 1] = c end
      end
      return #n.kids > 0 and n or nil
   end
   local n = { name = name, spec = spec }
   if spec._kind == 'region' then
      if env.reserved and not opts.reserved then return nil end
      n.kids = {}
      for _, e in ipairs(spec.fields) do
	 local c = collect(ctx, e.spec, off + e.off, merge(env, e.spec), opts,
			   e.spec.name, false, false)
	 if c then n.kids[#n.kids + 1] = c end
      end
      return #n.kids > 0 and n or nil
   end
   if env.access == 'wo' then return nil end
   local bits
   if spec.bits and #spec.bits > 0 then
      bits = {}
      for _, b in ipairs(spec.bits) do
	 local benv = merge(env, b)
	 if benv.access ~= 'wo' and pass(b, benv, opts) then bits[#bits + 1] = b end
      end
      if #bits == 0 then return nil end
   elseif not pass(spec, env, opts) then
      return nil
   end
   -- the object a method is called on counts as explicitly requested
   if env.precious and not opts.precious and not root then
      n.skipped = 'precious'
      return n
   end
   n.raw = read_unit(ctx, spec, off, env, name)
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
      out[#out + 1] = fmt('%-32s <%s, not read>', name, n.skipped)
   elseif n.raw ~= nil then
      local bad = n.bad and fmt(' (expected %s)', show(n.spec.expect)) or ''
      out[#out + 1] = fmt('%-32s = %s%s', name, fmtval(n), bad)
   else
      out[#out + 1] = name
   end
   for _, c in ipairs(n.kids or {}) do fmtnode(c, depth + 1, out) end
end

local OPTS = set('access', 'filter', 'precious', 'reserved', 'raw')

local function collect_obj(o, opts)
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
   return collect(p.ctx, p.spec, p.off, p.env, opts or {}, name, true, not p.arr)
end

--
-- methods
--

-- opts: access='rw', filter=function(spec, env), precious=true,
-- reserved=true, raw=true (no enum/decode conversion)
function methods.tolua(o, opts)
   local n = collect_obj(o, opts)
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
   local p = priv[o]
   local s = p.spec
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
	 write_unit(p.ctx, s, p.off, p.env, p.path, encode(s, v, p.path))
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
	    return i, { type = s.type, off = p.off + i * s.stride,
			access = p.env.access, precious = p.env.precious }
	 end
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
      return c.name, { type = c.type, off = p.off + (e.off or 0), lo = c.lo,
		       hi = c.hi, count = c.count, access = env.access,
		       precious = env.precious, reserved = env.reserved,
		       doc = c.doc }
   end
end

OBJ.__pairs = function(o) return methods.fields(o) end

-- lookup("uart[2].ier.mode") reads, lookup(path, v) writes
function methods.lookup(o, path, ...)
   if type(path) ~= 'string' then error("path must be a string", 2) end
   local keys, pos = {}, 1
   while pos <= #path do
      local name, np = path:match('^%.?([%a_][%w_]*)()', pos)
      if name then
	 keys[#keys + 1] = name
      else
	 local i
	 i, np = path:match('^%[(%d+)%]()', pos)
	 if not i then error(fmt("bad path '%s' at %d", path, pos), 2) end
	 keys[#keys + 1] = math.tointeger(tonumber(i))
      end
      pos = np
   end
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
local function anchors(ctx, spec, off, env, path, out, elem)
   if spec.count and not elem then
      for i = 0, spec.count - 1 do
	 anchors(ctx, spec, off + i * spec.stride, env, fmt('%s[%d]', path, i), out, true)
      end
      return
   end
   if spec._kind == 'region' then
      for _, e in ipairs(spec.fields) do
	 local c = e.spec
	 if c._hasexpect then
	    anchors(ctx, c, off + e.off, merge(env, c), path .. '.' .. c.name, out)
	 end
      end
      return
   end
   -- precious or wo inherited from a region, not visible in the spec
   if env.precious or env.access == 'wo' then
      out[#out + 1] = path .. ": expect on a precious or write-only register"
      return
   end
   local raw = read_unit(ctx, spec, off, env, path)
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
      anchors(p.ctx, p.spec, p.off, p.env, p.path, out, not p.arr)
   end
   return #out == 0, out
end

function methods.pp(o) print(M.pps(o)) end
function methods.cstruct(o) return M.cstruct(o) end

--
-- structure output
--

local function spec_of(x)
   local p = priv[x]
   if p then return p.spec, p.off end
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
   if s.count and s.stride ~= s.size then a[#a + 1] = fmt('stride=0x%x', s.stride) end
   if s.expect ~= nil then a[#a + 1] = 'expect=' .. show(s.expect) end
   if s.doc then a[#a + 1] = '-- ' .. s.doc end
   return table.concat(a, ' ')
end

local function pplines(s, off, depth, out)
   local name = ('  '):rep(depth) .. s.name .. (s.count and fmt('[%d]', s.count) or '')
   local line
   if s._kind == 'bits' then
      local r = s.lo == s.hi and fmt('[%d]', s.lo) or fmt('[%d:%d]', s.hi, s.lo)
      line = fmt('%-32s %8s %-8s %s', name, '', r, attrs(s))
   else
      local ty = s._kind == 'region' and fmt('{0x%x}', s.size)
	 or (s.width == 1 and s.size > 1) and fmt('%s[%d]', s.type, s.size)
	 or s.type
      line = fmt('%-32s 0x%06x %-8s %s', name, off, ty, attrs(s))
   end
   out[#out + 1] = line:gsub('%s+$', '')
   for _, e in ipairs(s.fields or s.bits or {}) do
      pplines(e.spec or e, off + (e.off or 0), depth + 1, out)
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
      pos = e.off + (c.count and c.count * c.stride or c.size)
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
   elseif s.bits and #s.bits > 0 then
      local t = CT[s.type]
      local sorted = { table.unpack(s.bits) }
      table.sort(sorted, function(a, b) return a.lo < b.lo end)
      out[#out + 1] = ind .. 'union {' .. ccomment(s)
      out[#out + 1] = fmt('%s\t%s raw;', ind, t)
      out[#out + 1] = ind .. '\tstruct {'
      local pos = 0
      for _, b in ipairs(sorted) do
	 if b.lo > pos then out[#out + 1] = fmt('%s\t\t%s :%d;', ind, t, b.lo - pos) end
	 out[#out + 1] = fmt('%s\t\t%s %s:%d;%s', ind, t, b.name, b.nbits, ccomment(b))
	 pos = b.hi + 1
      end
      if pos < s.width * 8 then
	 out[#out + 1] = fmt('%s\t\t%s :%d;', ind, t, s.width * 8 - pos)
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

function M.cstruct(x)
   local s = spec_of(x)
   local out = {}
   if s._kind == 'region' then
      out[1] = fmt('struct %s {', s.name)
      cfields(s, '\t', out)
      out[#out + 1] = '};'
   else
      cdecl(s, '', out)
   end
   local c = table.concat(out, '\n') .. '\n'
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

-- wrap a lua-devmem mapping
function M.mmap(m)
   return {
      m = m,
      endian = HOST,
      read = function(self, off, w) return self.m[RD[w]](self.m, off) end,
      write = function(self, off, w, v) self.m[WR[w]](self.m, off, v) end,
   }
end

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
   local b = { f = f, path = path, endian = endian }
   function b:read(off, w)
      self.f:seek('set', off)
      local s = self.f:read(w)
      if not s or #s < w then
	 error(fmt("file %s: short read at 0x%x+%d", self.path, off, w), 0)
      end
      return (string.unpack(ifmt(w, self.endian), s))
   end
   function b:write(off, w, v)
      if ro then error(fmt("file %s: opened read-only", self.path), 0) end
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

function M.devmem(file, off, len)
   return M.mmap(require('devmem').new(file, off, len))
end

-- backend: buffer/mmap table, or a devmem mapping (wrapped)
-- opts: verify=false skips the expect anchor check
function M.new(spec, be, base, opts)
   spec = node(spec)
   if spec._kind == 'bits' then error("bits need an enclosing register", 2) end
   if type(be) == 'userdata' then be = M.mmap(be) end
   if type(be) ~= 'table' or not be.read then error("expected a backend", 2) end
   if base ~= nil and not is_off(base) then
      error("base must be a non-negative integer", 2)
   end
   if opts ~= nil then
      if type(opts) ~= 'table' then error("options must be a table", 2) end
      for k in pairs(opts) do
	 if k ~= 'verify' then error(fmt("unknown option '%s'", tostring(k)), 2) end
      end
   end
   local ctx = { be = be, endian = be.endian or HOST, cache = {}, shadow = {} }
   local o = newobj(ctx, spec, base or 0, merge(DEFAULT_ENV, spec), spec.name,
		    spec.count ~= nil)
   if not (opts and opts.verify == false) then
      local ok, errs = methods.verify(o)
      if not ok then
	 error("expect mismatch (wrong base or backend?):\n  " .. table.concat(errs, '\n  '), 2)
      end
   end
   return o
end

return M
