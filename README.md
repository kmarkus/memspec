<div align="center">

# memspec

**[Quickstart](#quickstart) - [Spec](#spec) - [Attributes](#attributes) - [Objects](#objects) - [Backends](#backends) - [Functions](#functions) - [Tests](#tests) - [License](#license)**

</div>

`memspec` is a declarative Lua DSL (5.3+) to describe memory regions, such as
CPU registers or EEPROM contents, and to read and write them:

- **hierarchical** specs of regions, registers and bitfields, also packed bit
  by bit across bytes, with templates as plain Lua functions
- **objects** that can be indexed, written, iterated and dumped
- **safe** access: `precious` registers (e.g. clear on read) are never read
  implicitly, `expect` anchors catch a wrong base address
- **conversion** of the whole tree to and from Lua tables, filtered by access
- **output** as a value dump, structure tree or C struct
- **backends** for `/dev/mem` via [lua-devmem](https://gitlab.com/kmarkus/lua-devmem) and string buffers

**Table of Contents**

- [Quickstart](#quickstart)
- [Spec](#spec)
    - [`region`](#region)
    - [Registers](#registers)
    - [`bits`](#bits)
    - [Bits outside a register](#bits-outside-a-register)
    - [`str` and `bytes`](#str-and-bytes)
    - [Arrays](#arrays)
    - [`switch`](#switch)
    - [`tlv`](#tlv)
    - [Templates](#templates)
- [Attributes](#attributes)
    - [`access`](#access)
    - [`precious`](#precious)
    - [`w1c`](#w1c)
    - [`volatile`](#volatile)
    - [`endian`](#endian)
    - [`expect`](#expect)
    - [`enum`, `decode`, `encode`](#enum-decode-encode)
    - [`reserved`, `doc`](#reserved-doc)
- [Objects](#objects)
    - [Reading and writing](#reading-and-writing)
    - [`tolua` and `fromlua`](#tolua-and-fromlua)
    - [Methods](#methods)
- [Backends](#backends)
- [Functions](#functions)
- [Tests](#tests)
- [License](#license)

## Quickstart

A spec describes the layout, `ms.new` maps it onto a backend:

```lua
local ms = require("memspec")
local region, u32, bits = ms.region, ms.u32, ms.bits

local spec = region {
   name = "soc",
   u32 {
      name = "chipid",
      access = "ro",
      bits { name = "part", 12, 27, expect = 0xb978 },  -- anchor
      bits { name = "rev", 28, 31 },
   },
   u32 {
      name = "irq",
      bits { name = "en", 0, 3 },
      bits { name = "pend", 4, 7, w1c = true },  -- write 1 to clear
   },
   region {
      name = "uart",
      at = 0x1000,
      count = 2,  -- uart[0], uart[1]
      stride = 0x1000,
      u32 { name = "rbr", access = "ro", precious = true },  -- read pops fifo
      u32 {
         name = "ier",
         bits { name = "rx", 0 },
         bits { name = "mode", 5, 4, enum = { [0] = "off", "irq", "dma" } },
      },
   },
}

local soc = ms.new(spec, ms.devmem("/dev/mem", 0x44e00000, spec.size))
```

`ms.new` fails if an anchor does not match, e.g. with a wrong base address:

```
expect mismatch (wrong base or backend?):
  soc.chipid.part: expected 0xb978, got 0x0
```

Index the object to read and assign to write:

```lua
> soc.uart[1].ier.mode
off
> soc.uart[1].ier.mode = "irq"                -- read-modify-write
> soc.uart[0].ier = { rx = 1, mode = "dma" }  -- one write
> soc.uart[1].ier()                           -- raw value
16
> soc.irq.en = 0xf                            -- writes pend as 0, keeps it
> soc.irq.pend = 1                            -- clears pending irq 0
```

Dump everything. Precious registers are skipped:

```
> soc:dump()
soc
  chipid                         = 0x2b978000
    part                         = 0xb978
    rev                          = 2
  irq                            = 0x0000001f
    en                           = 0xf
    pend                         = 1
  uart
    [0]
      rbr                        <precious, not read>
      ier                        = 0x00000021
        rx                       = 1
        mode                     = dma (0x2)
    [1]
      ...
```

Save the writable uart registers and restore them later:

```lua
local saved = soc.uart:tolua{ access = "rw" }
-- { [0] = { ier = { rx = 1, mode = "dma" } }, [1] = { ier = ... } }
soc.uart:fromlua(saved)
```

Show the layout, or generate a C struct with `soc:cstruct()`:

```
> soc:pp()
soc                              0x000000 {0x2008}
  chipid                         0x000000 u32      ro
    part                                  [27:12]  expect=0xb978
    rev                                   [31:28]
  irq                            0x000004 u32
    en                                    [3:0]
    pend                                  [7:4]    w1c
  uart[2]                        0x001000 {0x8}    stride=0x1000
    rbr                          0x001000 u32      ro precious
    ier                          0x001004 u32
      rx                                  [0]
      mode                                [5:4]    enum
```

Data layouts work the same way. This EEPROM has strings and a layout that
depends on the version field. `ms.staged` keeps the writes until `commit`:

```lua
local spec = region {
   name = "board",
   endian = "be",
   ms.str { name = "magic", 4, expect = "BRD1" },
   ms.u16 { name = "version" },
   ms.switch {
      name = "data",
      on = "version",
      [1] = region { name = "v1", ms.str { name = "serial", 8 } },
      [2] = region {
         name = "v2",
         ms.str { name = "serial", 16 },
         ms.bytes { name = "mac", 6 },
      },
   },
}

local st = ms.staged(ms.file("/sys/bus/i2c/devices/0-0050/eeprom", "be"))
local ee = ms.new(spec, st)
ee.data.serial = "SN-0043"  -- pending
st:commit{ verify = true }  -- write and read back
```

More in [examples/](examples/): `regs.lua` (registers), `eeprom.lua` and
`onie.lua` (TLV).

## Spec

A spec is a tree of nodes. Every constructor takes one table with the `name`,
attributes, positional values and child nodes:

```lua
ms.u32 {
   name = "ctrl",
   access = "rw",
   ms.bits { name = "en", 0 },
   ms.bits { name = "div", 15, 8 },
}
```

Names must be Lua identifiers and must not clash with a [method](#methods).

### `region`

A container. It is never read as a whole. Children are laid out one after the
other unless `at` gives an explicit offset; gaps become padding.

```lua
local r = region {
   name = "r",
   u8 { name = "a" },              -- 0x00
   u32 { name = "b", at = 0x10 },  -- 0x10
   u16 { name = "c" },             -- 0x14
}
r.size                             --> 0x16
```

- `at`: offset in the parent region, must not overlap the previous field
- `size`: total size, at least the size of the content

Fields are not aligned automatically.

### Registers

Registers are the unit of access: each is read or written in one access of its
width.

| Constructor               | Width | C type                   |
|---------------------------|-------|--------------------------|
| `u8`, `u16`, `u32`, `u64` | 1-8   | `uint8_t` ... `uint64_t` |
| `s8`, `s16`, `s32`, `s64` | 1-8   | `int8_t` ... `int64_t`   |
| `f32`, `f64`              | 4, 8  | `float`, `double`        |

```lua
ms.s16 { name = "temp" }  -- 0xfff6 reads as -10
ms.f32 { name = "gain" }
```

`u64` values above `2^63` read as negative Lua integers.

### `bits`

A bitfield inside a register: `bits { name = "x", lo [, hi] }`, in either
order, so `15, 8` can be copied from a datasheet `[15:8]`.

```lua
u32 {
   name = "ctrl",
   bits { name = "en", 0 },
   bits { name = "div", 15, 8 },
   bits { name = "id", 16, 23, access = "ro" },
}
```

Bits are numbered from the least significant bit of the register, whatever its
`endian`. RFC diagrams number from the most significant bit: convert the
numbers or use [bits outside a register](#bits-outside-a-register). Bitfields
must not overlap, bits not covered by any field are preserved on writes.

### Bits outside a register

Some data formats pack fields bit by bit across byte boundaries. A `bits` with
a `width` instead of `lo, hi` is a field of its own in a region and starts
right after the previous field:

```lua
local spec = region {
   name = "id",
   endian = "le",
   bits { name = "manufacturer", width = 14 },
   bits { name = "model", width = 15 },
   bits { name = "version", width = 11 },
   bits { name = "serial", width = 24 },
}
```

```
byte  0       1       2       3       4       5       6       7
      [manufacturer][model        ][version  ][serial                ]
bit   0             14             29         40                     63
```

```lua
> o = ms.new(spec, ms.buffer("\x34\x12\x9e\x75\x24\xef\xcd\xab"))
> o.model
22136               -- 0x5678
> o.model = 0x1111  -- read-modify-write of bytes 1 to 3
> o:dump()
id
  manufacturer                   = 0x1234
  model                          = 0x1111
  version                        = 0x123
  serial                         = 0xabcdef
```

With `endian = "be"`, fields are listed as in a protocol header diagram, e.g.
the start of an IPv4 header:

```lua
local ip = region {
   name = "ip",
   endian = "be",
   bits { name = "version", width = 4 },
   bits { name = "ihl", width = 4 },
   bits { name = "dscp", width = 6 },
   bits { name = "ecn", width = 2 },
   ms.u16 { name = "len" },
   ms.u16 { name = "id" },
   bits { name = "flags", width = 3 },
   bits { name = "frag", width = 13 },
}
```

```lua
> o = ms.new(ip, ms.buffer("\x45\xb9\x00\x54\x12\x34\x41\x23"))
> o.version, o.ihl, o.len, o.flags, o.frag
4	5	84	2	291
```

- `width`: 1 to 64 bits, read as an unsigned integer
- `enum`, `decode`, `encode`, `expect`, `access`, `reserved` and `doc` work as
  for other fields
- regions, `switch`, `str` and `bytes` can follow at any bit, their content
  continues the bit layout; e.g. a `switch` on a 1 bit field selects bit fields
- a gap is a field too: `bits { name = "pad", width = 3, reserved = true }`
- `pp` shows bit positions as `0x0001:6` (byte 1, bit 6), `pairs(o)` gives
  `off`, `bit` and `width`; bits count in the order given by `endian`

> **Note**: Registers (`u8` ... `f64`) and `tlv` must start on a byte boundary,
> also inside a region or `switch`. If the format has padding there, add it as
> a field. For a value that starts within a byte, use `bits` with a `width`,
> e.g. 16 instead of `u16`.

> **Note**: `at`, `size` and `stride` are always in bytes, also among bit
> fields. `count` needs a node of whole bytes.

> **Note**: The bit order follows the [`endian`](#endian) of the region. With
> `le`, bit 0 is the least significant bit of the first byte and fields
> continue into the following bytes like the bits of one little-endian integer.
> With `be`, bit 0 is the most significant bit of the first byte and fields
> continue MSB first. Always give `le` or `be`: the default `native` follows
> the backend, so the same spec reads other values on another backend.

> **Note**: `le` and `be` fields cannot share a byte, `ms.new` fails if they do
> (also with `verify = false`). Use one `endian` or add padding up to the byte
> boundary.

> **Note**: Bit fields are read and written byte by byte. A write reads the
> bytes it shares with other fields first. So a `precious` or `wo` field, or a
> region containing one, must start and end on a byte boundary, and a write
> within an inherited `precious` or `wo` is an error. Use bit fields for data,
> not for registers with side effects: they cannot be `precious` or `w1c`
> themselves, and `volatile = false` does not cache them.

### `str` and `bytes`

Byte strings of fixed length, read and written byte by byte:

```lua
ms.str { name = "serial", 16 },  -- NUL padded: reads "SN-42"
ms.bytes { name = "mac", 6 },    -- raw: "\0\17\34\51\68\85"
```

Writes pad with NUL, longer strings are an error.

`charbits` packs characters of fewer than 8 bits, e.g. 7 bit ASCII:

```lua
ms.str { name = "text", 35, charbits = 7 },  -- 35 characters in 245 bits
```

> **Note**: With `charbits`, the length counts characters, not bytes. A
> character 0 ends the string like NUL, characters that do not fit are an error
> on write. `charbits` is only for `str`, `bytes` are always 8 bit.

### Arrays

`count` turns any node into an array, indexed from 0. `stride` is the distance
between elements and defaults to the element size:

```lua
u32 { name = "irq_mask", count = 4 }  -- 0x0, 0x4, 0x8, 0xc
region { name = "dma", count = 8, stride = 0x40, ... }
```

```lua
> #soc.uart
2
> soc.uart[1].ier.mode
dma
```

### `switch`

Variant layouts, selected by the value of an earlier field, e.g. an EEPROM
format version:

```lua
region {
   name = "board",
   endian = "be",
   ms.str { name = "magic", 4, expect = "BRD1" },
   ms.u16 { name = "version" },
   ms.switch {
      name = "data",
      on = "version",
      [1] = region { name = "v1", ms.str { name = "serial", 8 } },
      [2] = region {
         name = "v2",
         ms.str { name = "serial", 16 },
         ms.bytes { name = "mac", 6 },
      },
      default = ms.bytes { name = "raw", 22 },
   },
   ms.u32 { name = "crc" },
}
```

```lua
> o.data.serial  -- reads version, then the v1 or v2 serial
SN-42
> o:tolua()
{ magic = "BRD1", version = 2, data = { serial = "SN-42", mac = ... }, crc = ... }
```

- `on` is the path of an earlier field relative to the region (`"version"`,
  `"hdr.ver"`), or `function(parent)` returning the key; the field must not be
  `precious` or `wo`, also not by inheritance
- keys are the field's decoded values: integers, `enum` names, strings
- a `switch` takes the size of its largest variant, like a union, so later
  fields keep fixed offsets; `size` can make it larger
- a variant cannot be a `switch` itself, only a region that contains one
- `switch` is not allowed in tlv records
- a value without a variant and without `default` is an error on access, a
  mismatch for `ms.new` and `verify`, and `<no variant for version=0x3>` in
  `dump`

### `tlv`

Type-length-value records: a list of records, each a tag (what it is), a
length and the value. Records can be missing, in any order or repeated, so
their offsets are found by scanning. Used e.g. by ONIE TlvInfo EEPROMs:

```lua
region {
   name = "eeprom",
   endian = "be",
   str { name = "magic", 8, expect = "TlvInfo" },
   u8 { name = "version" },
   u16 { name = "total" },                -- bytes of records that follow
   ms.tlv {
      name = "tlvs",
      tag = "u8",
      len = "u8",
      size = "total",
      [0x21] = str { name = "product" },  -- no length: taken from the record
      [0x23] = str { name = "serial" },
      [0x24] = bytes { name = "mac", 6 },
      [0x2a] = u16 { name = "num_macs" },
      [0xfe] = u32 { name = "crc" },
   },
}
```

```
> ee.tlvs:dump()
tlvs
  product                        = "SW-42"
  serial                         = "SN123"
  mac                            = 001122334455
  num_macs                       = 0x0008
  [0x99]                         = 0102
  crc                            = 0xdeadbeef
```

- `tag`, `len`: `u8`, `u16` or `u32`
- `size`: the extent in bytes, an integer, the path of an earlier field or
  `function(parent)`; a runtime size must be the last field of its region
- `stop`: tag or list of tags that end the list early, e.g. `0xff` for erased
  memory
- `str` and `bytes` without a length take it from the record, other records
  must match their size
- a missing record reads as `nil`, unknown tags are raw bytes under their
  number (`ee.tlvs[0x99]`), repeated records are a list in `tolua`
- writes keep the record length, shorter strings are NUL padded; adding,
  removing or resizing records is not supported

### Templates

Templates are plain Lua functions returning a node, parameters are function
arguments:

```lua
local function timer(name, at)
   return region {
      name = name,
      at = at,
      u32 { name = "ctrl", bits { name = "en", 0 }, bits { name = "irq", 1 } },
      u32 { name = "load" },
      u32 { name = "count", access = "ro" },
   }
end

local spec = region {
   name = "soc",
   timer("tim0", 0x2000),
   timer("tim1", 0x3000),
}
```

## Attributes

| Attribute          | Applies to                | Inherited | Default  | Meaning                   |
|--------------------|---------------------------|-----------|----------|---------------------------|
| `access`           | all                       | yes       | `rw`     | `ro`, `rw` or `wo`        |
| `precious`         | all                       | yes       | `false`  | read only when requested  |
| `w1c`              | register, `bits`          | no        | `false`  | write 1 to clear          |
| `volatile`         | all but `bits`, `str`     | yes       | `true`   | `false`: cache reads      |
| `endian`           | all but `bits`, `str`     | yes       | `native` | `native`, `le` or `be`    |
| `reserved`         | all                       | yes       | `false`  | hidden in `tolua`, `dump` |
| `expect`           | register, `bits`, `str`   | no        |          | anchor value or predicate |
| `enum`             | register, `bits`          | no        |          | integer to name mapping   |
| `decode`, `encode` | register, `bits`, `str`   | no        |          | value conversion          |
| `reset`            | register                  | no        | `0`      | initial `wo` shadow value |
| `at`               | all but `bits`            | no        |          | offset in the parent      |
| `count`, `stride`  | `region`, register, `str` | no        |          | array                     |
| `size`             | `region`, `switch`, `tlv` | no        |          | size                      |
| `width`            | `bits` outside a register | no        |          | size in bits              |
| `charbits`         | `str`                     | no        | `8`      | bits per character        |
| `doc`              | all                       | no        |          | shown by `pp`             |

Unknown attributes, wrongly typed values and extra positional values are
errors.

### `access`

```lua
u32 { name = "status", access = "ro" }  -- writes are an error
u32 { name = "txdata", access = "wo" }  -- never read
```

- writing a `ro` register or bitfield is an error, so is reading a `wo` one
- bitfield writes to a `wo` register start from the last written value, or
  `reset`

### `precious`

For registers where reading has a side effect: clear on read, popping a FIFO.
The name follows Linux `regmap`.

```lua
u32 { name = "rbr", access = "ro", precious = true }
u32 {
   name = "lsr",
   bits { name = "dr", 0 },
   bits { name = "oe", 1, precious = true },
}
```

- a `precious` bitfield makes its whole register `precious`
- `tolua` and `dump` skip `precious` registers unless called with
  `{ precious = true }` or on the register itself
- indexing reads it: `soc.uart[0].rbr` is an explicit request
- a bitfield write needs a read-modify-write and is an error, unless all bits
  are written at once

### `w1c`

Write-1-to-clear bits, typical for interrupt status. A read-modify-write of
other fields would write pending 1s back and clear them, so `w1c` bits are
written as 0 unless they are written explicitly:

```lua
u32 {
   name = "irq",
   bits { name = "en", 0 },
   bits { name = "pend", 4, w1c = true },
}
```

```lua
> o.irq.en = 1    -- pend stays pending
> o.irq.pend = 1  -- clears pend
```

`w1c = true` on a register makes all its bits `w1c`. `tolua` leaves `w1c` bits
out, so restoring a snapshot does not clear them. Raw writes and `fromlua` with
a value for the bit write what they are given.

### `volatile`

By default every access reads the hardware. With `volatile = false`, the first
read of a register is cached, and later field reads use the cache until
`refresh()`. Writes update the cache.

```lua
u32 {
   name = "cfg",
   volatile = false,
   bits { name = "en", 0 },
   bits { name = "div", 8, 15 },
}
```

Bits outside a register and strings are always read from the backend.

### `endian`

Each backend has a byte order: devmem uses the host order, a buffer its own
(default: host). A register is byte-swapped only if its `endian` differs from
the backend's. `native`, the default, never swaps, which fits registers. Data
with a fixed layout, such as an EEPROM, should give `le` or `be`:

```lua
region {
   name = "board",
   endian = "be",
   ms.u16 { name = "version" },
   ms.f32 { name = "gain", endian = "le" },
}
```

The bytes of a string are never swapped. For [bits outside a
register](#bits-outside-a-register), and for strings that start within a byte
or use `charbits`, `endian` is the bit order. `bits`, `str` and `bytes` have no
`endian` of their own, set it on the enclosing region.

### `expect`

An anchor: a value that must be found at this place, such as a SoC id or an
EEPROM magic. `ms.new` checks all anchors and fails on a mismatch.

```lua
bits { name = "part", 12, 27, expect = 0xb978 }
ms.str { name = "magic", 4, expect = "BRD1" }
ms.u16 { name = "version", expect = function(v) return v >= 2 end }
```

- a literal matches the decoded value (`enum` name, string) or the raw value
- `ms.new(spec, be, base, { verify = false })` skips the check, e.g. to
  initialize a blank EEPROM; `o:verify()` checks later
- not allowed on `precious` or `wo` fields

### `enum`, `decode`, `encode`

```lua
bits { name = "mode", 5, 4, enum = { [0] = "off", "irq", "dma" } }
ms.u16 {
   name = "mv",
   decode = function(v) return v / 1000 end,
              encode = function(v) return math.floor(v * 1000 + 0.5) end }
```

- `enum` maps integers to names; reads return the name, writes accept the name
  or the number; values without a name read as numbers
- `decode` converts read values, `encode` written ones
- `tolua{ raw = true }` skips both

### `reserved`, `doc`

`reserved` fields are part of the layout but hidden in `tolua` and `dump`
unless `{ reserved = true }`. `doc` is a string shown by `pp`.

## Objects

`ms.new(spec, backend [, base [, opts]])` returns an object for the spec at
`base` (default 0). Containers and registers with bitfields are objects, plain
registers and bitfields are values.

### Reading and writing

| Expression                     | Effect                                   |
|--------------------------------|------------------------------------------|
| `o.uart[1].ier.mode`           | read the register once, return the field |
| `o.uart[1].ier.mode = "irq"`   | read-modify-write                        |
| `o.uart[1].ier()`              | raw register value                       |
| `o.uart[1].ier(0x21)`          | raw write                                |
| `o.uart[1].ier = { rx = 1 }`   | write fields, one access                 |
| `o.uart = { [0] = {...} }`     | write a subtree, in spec order           |
| `o:lookup("uart[1].ier.mode")` | read by path, `lookup(path, v)` writes   |
| `#o.uart`                      | array length                             |
| `pairs(o.uart[1])`             | names and attributes, no memory access   |

Unknown fields, out of range indices and values that do not fit are errors.

### `tolua` and `fromlua`

`o:tolua([opts])` reads a subtree into a Lua table, `o:fromlua(t)` writes one
back:

```lua
local t = soc:tolua()                    -- arrays are indexed from 0
soc:fromlua(soc:tolua{ access = "rw" })  -- save and restore
soc.uart[0].ier:fromlua(0x21)            -- integer: raw register write
```

`ms.diff(a, b)` compares two such tables:

```lua
> before = soc:tolua()
> soc.uart[1].ier.mode = "irq"
> for _, d in ipairs(ms.diff(before, soc:tolua())) do print(d.path, d.old, d.new) end
uart[1].ier.mode	dma	irq
```

| Option            | Effect                                           |
|-------------------|--------------------------------------------------|
| `access = "rw"`   | only fields with this access                     |
| `filter = f`      | only fields where `f(spec, env)` is true         |
| `precious = true` | also read `precious` registers                   |
| `reserved = true` | include `reserved` fields                        |
| `raw = true`      | no `enum` and `decode` conversion                |

`env` holds the inherited attributes. `dump` takes the same options.

- `tolua` leaves out `w1c` bits and returns `nil` if nothing is left,
  `fromlua(nil)` writes nothing
- `fromlua` fails on unknown or `ro` fields: use `tolua{ access = "rw" }` for
  tables to write back

### Methods

| Method                 | Description                                         |
|------------------------|-----------------------------------------------------|
| `o:tolua([opts])`      | read into a Lua table                               |
| `o:fromlua(t)`         | write a Lua table or value                          |
| `o:dump([opts])`       | print values                                        |
| `o:pp()`               | print the structure with offsets                    |
| `o:cstruct()`          | return a C struct                                   |
| `o:fields()`           | iterator over names and attributes, also `pairs(o)` |
| `o:lookup(path [, v])` | read or write by path                               |
| `o:verify()`           | check `expect` anchors, returns `ok, mismatches`    |
| `o:refresh()`          | drop cached values of `volatile = false` registers  |

## Backends

A backend provides the bytes, `ms.new(spec, backend)` maps a spec onto it:

```lua
local soc = ms.new(spec, ms.devmem("/dev/mem", 0x44e00000, spec.size))
local ee  = ms.new(spec, ms.file("/sys/bus/i2c/devices/0-0050/eeprom", "be"))
local t   = ms.new(spec, ms.buffer(string.rep("\0", spec.size)))
```

| Backend                     | Bytes in                                   |
|-----------------------------|--------------------------------------------|
| `ms.devmem(file, off, len)` | physical memory, mapped via lua-devmem     |
| `ms.file(path [, endian])`  | a file: sysfs eeprom, nvmem, image dump    |
| `ms.buffer(str [, endian])` | a Lua string, read back with `:tostring()` |

The spec starts at offset 0 of the backend, `ms.new(spec, be, base)` places it
at `base` instead, e.g. a structure in the middle of a file.

`ms.file` opens read-only if the file is not writable, writes then fail.

EEPROMs behind I2C are available as files via their kernel drivers, e.g.
`/sys/bus/nvmem/devices/<dev>/nvmem` or
`/sys/bus/i2c/devices/<bus>-<addr>/eeprom`.

`ms.staged(be)` wraps a backend and keeps writes in memory until `commit()`,
e.g. to change several EEPROM fields and write them at once:

```lua
local st = ms.staged(ms.file(path, "be"))
local ee = ms.new(spec, st)
ee.data.serial = "SN-0043"  -- pending, reads see the new value
ee.version = 3
st:pending()                --> { {off=6, width=1, value=...}, ... }
st:commit{ verify = true }  -- write and read back, or st:discard()
st:close()                  -- closes the wrapped backend
```

- `commit` writes each address once with its final value, in the order of the
  first write; on failure, the rest stays pending
- a read-only backend fails at the assignment, other write errors (range, bus)
  only at `commit`
- not for registers with side effects: repeated writes collapse into one

A custom backend is a table with `read(self, off, width)`, `write(self, off,
width, value)` and optionally `endian` (`le` or `be`, default: host),
`readonly` and `gen` (a change drops the cached values of non-volatile
registers).

## Functions

| Function                             | Description                                |
|--------------------------------------|--------------------------------------------|
| `ms.new(spec, be [, base [, opts]])` | object, `{ verify = false }` skips anchors |
| `ms.buffer(str [, endian])`          | string buffer backend                      |
| `ms.devmem(file, off, len)`          | devmem backend                             |
| `ms.file(path [, endian])`           | file backend, `be:close()` closes it       |
| `ms.staged(be)`                      | keep writes until `commit()`               |
| `ms.diff(a, b)`                      | `{ {path, old, new}, ... }` of two tables  |
| `ms.pp(x)`, `ms.pps(x)`              | print or return the structure              |
| `ms.dumps(o [, opts])`               | return what `o:dump()` prints              |
| `ms.cstruct(x)`                      | C struct of a spec or object               |
| `ms.host_endian`                     | `"le"` or `"be"`                           |

`cstruct` is not implemented for bits outside a register and `charbits`, it
fails with "not implemented".

`cstruct` bitfield order is that of GCC on a little-endian host. Specs with
misaligned fields get `__attribute__((packed))` structs to keep the offsets.

## Tests

Requires [luaunit](https://github.com/bluebird75/luaunit) (`apt install
lua-unit`). The devmem tests are skipped unless `devmem` can be loaded:

```sh
$ lua test/test.lua
$ LUA_CPATH="<devmem-builddir>/?.so" lua test/test.lua -v
```

## License

LGPL-2.0+, see `COPYING`.
