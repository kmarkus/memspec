# memspec: declarative memory destructuring DSL

memspec is a plain Lua DSL (Lua 5.3+) for describing memory regions
declaratively and accessing them:

- **declarative description** of memory regions of arbitrary size down to bit
  granularity
- **properties**: type (integer, float, string, enum, ...), `ro`, `rw`, `wo`,
  `precious` (e.g. registers that reset when read), `reserved` (hidden),
  `volatile` (re-read on every access, the default)
- **conversion functions** (`decode`, `encode`) per field
- **hierarchical composition**, with templates as plain Lua functions
- **outputs**: structure tree (`pp`), C struct (`cstruct`), value dump
  (`dump`), Lua tables (`tolua` / `fromlua`)
- **backends**: mmap'ed memory via [lua-devmem](../devmem) or string buffers

## Spec

There is one node type, the region. The constructors only set its attributes:

| Constructor                    | Meaning                                         |
|--------------------------------|-------------------------------------------------|
| `region "x" { ... }`           | container, never read as a whole                |
| `u8/u16/u32/u64 "x" { ... }`   | access unit (register), read/written atomically |
| `s8..s64`, `f32`, `f64`        | signed and float access units                   |
| `str "x" { n }`, `bytes "x" { n }` | NUL padded string, raw bytes                |
| `bits "x" { lo [, hi] }`       | bitfield of the enclosing access unit           |

Attributes:

- **layout**: `at=` (offset in the parent), `count=` and `stride=` (array,
  indexed from 0), `size=` (region size)
- **inherited**: `access`, `endian` (`native`/`le`/`be`), `volatile`,
  `precious`, `reserved`; a `precious` bitfield makes its register precious
- **values**: `enum={[0]="off", "on"}`, `decode=f`, `encode=f`, `reset=`
  (initial shadow value of `wo` registers), `expect=` (anchor), `doc=`

```lua
local ms = require("memspec")
local region, u32, bits = ms.region, ms.u32, ms.bits

local function uart_t(name, p)
   return region(name) { count = p.count, stride = 0x1000,
      u32 "rbr" { access = "ro", precious = true },
      u32 "ier" {
         bits "erbfi" { 0 },
         bits "mode"  { 5, 4, enum = { [0] = "off", "irq", "dma" } },
      },
      u32 "lsr" { at = 0x14, access = "ro", bits "oe" { 1, precious = true } },
   }
end

local spec = region "soc" { uart_t("uart", { count = 4 }) }
```

## Objects

```lua
local soc = ms.new(spec, ms.devmem("/dev/mem", 0x44e09000, spec.size))
-- or ms.new(spec, devmem.new(...)), ms.new(spec, ms.buffer(str))

soc.uart[2].ier.mode              --> "dma", reads ier once
soc.uart[2].ier.mode = "irq"      -- read-modify-write
soc.uart[2].ier()                 --> 0x21, raw value
soc.uart[2].ier(0)                -- raw write
soc.uart[2].ier = { mode = "dma", erbfi = 1 }   -- one write
soc:lookup("uart[2].ier.mode")    -- path read, lookup(path, v) writes
for name, info in pairs(soc.uart[2]) do ... end -- names and attributes, no reads
```

Methods (their names are reserved as field names): `tolua`, `fromlua`,
`dump`, `pp`, `cstruct`, `fields`, `lookup`, `refresh`, `verify`.

## Anchors

`expect=` on a register, bitfield, `str` or `bytes` names a value that must be
found there, e.g. a SoC id or an EEPROM magic. `ms.new` checks all anchors (in
every array element) and fails if one does not match, which catches a wrong
base address, device or spec before anything else is read or written.

```lua
u32 "chipid" { access = "ro",
   bits "part" { 12, 27, expect = 0xb978 },  -- anchor the part, any revision
   bits "rev"  { 28, 31 },
}
str "magic" { 4, expect = "BRD1" }
u16 "version" { expect = function(v) return v >= 2 end }
```

- a literal matches the decoded (enum name, string) or the raw value, a
  function is a predicate
- `ms.new(spec, be, base, { verify = false })` skips the check, e.g. to
  initialize a blank EEPROM; `o:verify()` returns `ok, mismatches` later
- `expect` on a precious or write-only field is an error, it cannot be checked
- `dump` marks mismatches with `(expected X)`, `pp` and `cstruct` show anchors

## Reading and writing everything

```lua
local t = soc:tolua()                    -- nested table, arrays keyed 0..n-1
local rw = soc:tolua{ access = "rw" }    -- only rw fields
soc:fromlua(rw)                          -- write back, in spec order
soc:dump()                               -- same traversal, printed
```

`tolua` and `dump` options:

- `access="rw"`: only fields with this access
- `filter=function(spec, env)`: per leaf (bitfield or scalar register), `env`
  holds the effective access, precious, reserved, endian and volatile
- `precious=true`: also read precious registers
- `reserved=true`: include reserved fields
- `raw=true`: skip `enum` and `decode`

## Endianness

Each backend has a byte order: `ms.devmem` and `ms.mmap` use the host order,
`ms.buffer(s [, endian])` uses `endian` (default: host order). A field is
byte-swapped only if its `endian` differs from the backend's. The default
`native` never swaps, which fits registers. Use an explicit `le` or `be` for
data with a fixed layout such as EEPROM contents. A memory dump of a big-endian
target is read with `ms.buffer(img, "be")`.

```
 field endian      backend endian            swap?
 ------------      --------------            -----
 native (default)  devmem/mmap: host         never
 le / be           buffer: le/be (host)      only if they differ
```

Bits are numbered from the least significant bit of the swapped value. Strings
and bytes are never swapped.

## Rules

- **precious**: `tolua` and `dump` skip precious registers (`<precious, not
  read>`) unless `precious=true` is given, or the method is called on the
  register itself. Indexing a field always reads it. A bitfield write to a
  precious register is an error unless all of its bits are written, since the
  read-modify-write would read it.
- **wo**: never read; bitfield writes use the last written value, or `reset`.
- **ro**: writes are an error, so `fromlua(tolua())` fails if ro fields are
  included; use `tolua{ access = "rw" }`.
- **volatile=false**: the first read of a register is cached, field reads use
  the cache until `refresh()`.

## Tests

Needs [luaunit](https://github.com/bluebird75/luaunit) (`apt install
lua-unit`), devmem tests are skipped unless `devmem` can be loaded:

```
lua test/test.lua
LUA_CPATH=<devmem-builddir>/?.so lua test/test.lua -v
```

## Limits

- `cstruct` bitfield order is that of GCC on a little-endian host
- `cstruct` pads arrays with a stride to `count * stride`, so a region ending
  in such an array is larger in C than its memspec size
