-- hwTraffic cars: the one table of model cars shared by every tier. A model car always exists in the micro model;
-- its tier ('micro' = no visual, 'puppet', 'real') only decides how it is shown and who moves it. Pure Lua.
local config = require('hwTraffic/config')
local shapes = require('hwTraffic/shapes')
local pool = require('hwTraffic/driverpool')
local paints = require('hwTraffic/paints')

local M = {}

-- Seeded xorshift RNG (same as the dashboard's sim.js rng), so offline runs and recordings repeat exactly.
function M.rng(seed)
  local bit = require('bit')
  local s = bit.tobit(math.floor(seed or 1))
  if s == 0 then s = 1 end
  local r = {}
  local function u32(x) return x % 4294967296 end
  function r.next()
    s = bit.bxor(s, bit.lshift(s, 13))
    s = bit.bxor(s, bit.arshift(s, 17))   -- JS ">>" is arithmetic
    s = bit.bxor(s, bit.lshift(s, 5))
    return u32(s) / 4294967296
  end
  function r.normal()
    local u = 0
    while u == 0 do u = r.next() end
    local v = r.next()
    return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * v)
  end
  setmetatable(r, { __call = function() return r.next() end })
  return r
end

-- Body types. Each has several mesh variants (shapes.lua, written by tools/make_meshes.py: lookalikes of the game's
-- stock traffic cars); a car's variant sets its length and width, and the puppet and impostor look.
M.BODIES = {
  { name = 'sedan', len = 4.7, width = 1.85, share = 0.42 },
  { name = 'suv', len = 4.8, width = 1.95, share = 0.30 },
  { name = 'pickup', len = 5.6, width = 2.0, share = 0.12 },
  { name = 'van', len = 5.2, width = 2.0, share = 0.08 },
  { name = 'truck', len = 16.5, width = 2.55, share = 0.0 },   -- chosen by truckShare
}

M.COLORS = {
  { 0.92, 0.92, 0.92 }, { 0.08, 0.08, 0.09 }, { 0.55, 0.56, 0.58 }, { 0.75, 0.76, 0.78 },
  { 0.12, 0.18, 0.35 }, { 0.50, 0.06, 0.06 }, { 0.20, 0.22, 0.20 }, { 0.70, 0.62, 0.48 },
  { 0.05, 0.25, 0.12 }, { 0.85, 0.85, 0.80 },
}

-- The mesh variant for a car: fixed by its id (golden-ratio hash), so no draw from the model's RNG.
function M.variantFor(c)
  return shapes.pick(c.body or 1, ((c.id or 0) * 0.6180339887) % 1)
end

local nextId = 0
function M.resetIds() nextId = 0 end

-- function(c) or nil: gives a new car another mod's driver (tdscompat.styleCar: v0f, T, politeness, keepRight, tds)
M.styler = nil

-- A new driver + body. Matches the dashboard's _driver() spread (heterogeneity on T, a, b; v0 as a factor of the
-- cell's free speed so it follows the speed limit).
function M.newCar(r, truck)
  local v = config.v
  local h = v.heterogeneity
  local function f() return math.max(0.6, 1 + h * r.normal()) end
  nextId = nextId + 1
  local c = { id = nextId, tier = 'micro', s = 0, lane = 0, v = 0, acc = 0, lat = 0, latPrev = 0, sPrev = 0,
    lcCool = 0, lcPhase = r(), lcT = nil, lcFrom = 0, courteous = r() < v.courtesy, born = 0 }
  if truck then
    local b = M.BODIES[5]
    c.body, c.len, c.width, c.truck = 5, M.truckLen or b.len, b.width, true
    c.variant = M.variantFor(c)
    c.v0f = math.min(1.0, 25 / v.v0_ms) * math.max(0.85, 1 + 0.05 * r.normal())
    c.T, c.s0, c.a, c.b = v.T_s * 1.3 * f(), v.s0_m + 1, v.a_ms2 * 0.6, v.b_ms2
  else
    local x, body = r(), 1
    local acc = 0
    for i = 1, 4 do acc = acc + M.BODIES[i].share / 0.92; if x <= acc then body = i; break end end
    c.body, c.truck = body, false
    local vr = M.variantFor(c)
    c.variant, c.len, c.width = vr, vr.len + (r() - 0.5) * 0.4, vr.width
    c.v0f = math.max(0.75, 1 + 0.6 * h * r.normal()) * (v.v0_ms / 30)
    c.T, c.s0, c.a, c.b = v.T_s * f(), v.s0_m * (0.8 + 0.4 * r()), v.a_ms2 * f(), v.b_ms2 * f()
    -- a real driver's own settings (NGSIM pool, as traffic-lab's sim.js does), floored so no model car tailgates
    -- the player closer than ~1 m or 0.6 s
    if v.driverPool then
      local q = pool.rows[math.floor(r() * #pool.rows) + 1]
      c.T = math.max(0.6, q[1] * v.T_s / pool.MEAN_T)
      c.s0 = math.max(1.0, q[2])
      c.a = math.max(0.5, q[3])
      c.b = math.max(1.0, math.min(4, q[4]))
    end
  end
  -- the paint: colour family at real-world rarity, a factory paint of the game inside it (paints.lua); the soft
  -- body that stands in later is recoloured to it (real.bind). One draw, as the plain colour pick before.
  c.paint = paints.pick(r())
  c.color = paints.rgb(c.paint)
  -- another mod's driver on top (tdscompat.styleCar, set while Traffic driver styles is on); its own RNG, not r
  if M.styler and not truck then M.styler(c) end
  if not truck then M.mixReckless(c) end
  return c
end

-- (our build) reckless drivers mixed in on top (config.v.recklessExtra of the cars that are not reckless already),
-- with or without Traffic driver styles: its reckless terms (styles.lua S.MODEL.reckless): desired speed 1.15-1.30 x
-- the limit by aggression (micro.desiredV caps it at the limit + overMax_kmh), 0.7 x the time gap, politeness 0.05,
-- no pull to the right (some keep left), and the game AI's aggression 0.55-0.72 for its soft body. Its own RNG.
M.RECKLESS = { aggression = { 0.55, 0.72 }, over = { 1.15, 1.30 }, T = 0.7, politeness = 0.05, keepLeft = 0.3 }
function M.mixReckless(c)
  local share = config.v.recklessExtra or 0
  if share <= 0 or (c.tds and c.tds.style == 'reckless') then return false end
  local r = M.rng((c.id or 0) * 104729 + 31)
  if r() >= share then return false end
  local R = M.RECKLESS
  local u = r()
  local aggr = R.aggression[1] + (R.aggression[2] - R.aggression[1]) * u
  local keepLeft = r() < R.keepLeft
  c.v0f = (R.over[1] + (R.over[2] - R.over[1]) * u) / config.v.overPosted * (config.v.v0_ms / 30)
  if c.T then c.T = math.max(0.6, c.T * R.T) end
  c.politeness, c.keepRight = R.politeness, keepLeft and -0.2 or 0
  c.tds = { style = 'reckless', aggression = aggr, ours = true,
    d = { style = 'reckless', aggression = aggr, keepLeft = keepLeft, lanePref = keepLeft and 1 or 0.5 } }
  M.stats = M.stats or {}
  M.stats.reckless = (M.stats.reckless or 0) + 1
  return true
end

-- The player (or any pinned real vehicle) as a model car: never moved by the model, others react to it.
function M.newPinned(kind, len)
  nextId = nextId + 1
  return { id = nextId, tier = kind or 'player', pinned = true, s = 0, lane = 0, v = 0, acc = 0, lat = 0,
    latPrev = 0, sPrev = 0, len = len or 4.6, width = 1.9, lcCool = 0, lcPhase = 0, v0f = 1, T = 1.2, s0 = 2,
    a = 1.3, b = 1.6 }
end

return M
