-- CPU register dump
-- usage: lua examples/regs.lua                 (simulated memory)
--        lua examples/regs.lua /dev/mem 0x44e09000   (needs lua-devmem)

package.path = (arg[0]:match('(.*/)') or './') .. '../?.lua;' .. package.path
local ms = require('memspec')
local region, u32, bits = ms.region, ms.u32, ms.bits

-- template: parameters are plain function arguments
local function uart_t(name, p)
   return region {
      name = name,
      count = p.count,
      stride = 0x1000,
      u32 { name = 'rbr', access = 'ro', precious = true, doc = 'read pops rx fifo' },
      u32 {
	 name = 'ier',
	 bits { name = 'erbfi', 0 },
	 bits { name = 'etbei', 1 },
	 bits { name = 'mode', 5, 4, enum = { [0] = 'off', 'irq', 'dma' } },
      },
      u32 {
	 name = 'lsr',
	 at = 0x14,
	 access = 'ro',
	 bits { name = 'dr', 0 },
	 bits { name = 'oe', 1, precious = true },	-- clear on read: lsr is precious
      },
   }
end

local spec = region { name = 'soc', uart_t('uart', { count = 2 }) }

local be
if arg[1] then
   be = ms.devmem(arg[1], tonumber(arg[2]), spec.size)
else
   be = ms.buffer(string.rep('\0', spec.size))
   be:write(0x1004, 4, 0x23)
end

local soc = ms.new(spec, be)
soc:pp()
print(soc:cstruct())
soc:dump()			-- rbr and lsr are not read
print(soc.uart[1].ier.mode)	-- one field
soc.uart[1].ier.mode = 'irq'	-- read-modify-write
soc.uart[1].lsr:dump()		-- explicit: read
