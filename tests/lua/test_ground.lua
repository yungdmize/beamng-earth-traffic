-- Road height profile (ground.lua): puppets must sit on the road, never on an overpass or a gantry above it, even
-- when the corridor line's own heights are far off (a pack built without --elev). v1 test feedback: "puppets in the
-- sky".
local geo = require('hwTraffic/geo')
local ground = require('hwTraffic/ground')

local S = {}

-- a road climbing 4 % northwards, an overpass deck 7 m above it at y 600..620 and a sign gantry 6 m up at y 1200
local function roadZ(y) return 0.04 * y end
local function surfaceBelow(p)
  local hits = { roadZ(p.y) }
  if p.y >= 600 and p.y <= 620 then hits[#hits + 1] = roadZ(p.y) + 7 end
  if p.y >= 1200 and p.y <= 1201 then hits[#hits + 1] = roadZ(p.y) + 6 end
  local best = -1e10
  for _, h in ipairs(hits) do if h <= p.z and h > best then best = h end end
  return best
end

function S.profile_follows_the_road_not_the_overpass()
  local saved = rawget(_G, 'be')
  local savedVec = rawget(_G, 'vec3')
  be = { getSurfaceHeightBelow = function(_, p) return surfaceBelow(p) end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  -- the line's heights are 30 m too low (no elevations in the pack)
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, -30 } end
  local cw = { id = 'NB', line = geo.polyline(pts) }
  ground.reset()
  local now = 0
  local i0 = ground.seed(cw, 100, roadZ(100) + 0.5, now)       -- player's car at s 100
  for _ = 1, 20 do ground.update(cw, i0, 1800, 200, now, 40) end
  local worst, at = 0, 0
  for s = 0, 1800, 5 do
    local z = ground.at(cw, s)
    T.ok(z, 'profile covers s ' .. s)
    local e = math.abs(z - roadZ(s))
    if e > worst then worst, at = e, s end
  end
  T.ok(worst < 0.5, string.format('profile on the road everywhere: worst %.2f m at s %d', worst, at))
  -- a car under the overpass: the per-car ray must not climb onto the deck
  local car = { s = 612, len = 4.6 }
  local z = ground.carZ(cw, car, 0, 610, -30, true)
  T.ok(math.abs(z - roadZ(610)) < 0.5, string.format('car under the overpass on the road: %.2f vs %.2f', z, roadZ(610)))
  print(string.format('      ground: %d rays, %d estimated, worst error %.2f m', ground.stats.rays, ground.stats.estimated, worst))
  be = saved
  if not savedVec then vec3 = nil end
end

-- v1 test feedback: "cars jumping up and down, in and out of the ground". The per-car ray alternates between the
-- road mesh and the terrain 0.5 m under it, and some rays miss: the drawn height must stay steady. Past the end

-- structures run 2026-12-03 (I-90 floating bridge): the car set down on the ground under a bridge deck 10 m up, and
-- the profile followed it there. The game's road graph runs on the deck: the profile is measured at its height.
function S.profile_takes_the_deck_the_road_graph_is_on()
  local saved, savedVec, savedMap = rawget(_G, 'be'), rawget(_G, 'vec3'), rawget(_G, 'map')
  local function deck(y) return (y >= 400 and y <= 1600) and 10 or nil end
  be = { getSurfaceHeightBelow = function(_, p)
    local d = deck(p.y)
    if d and d <= p.z then return d end
    return 0
  end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local nodes = {}
  for y = 0, 2000, 50 do nodes[y] = { pos = { x = 0, y = y, z = deck(y) or 0 } } end
  map = { getMap = function() return { nodes = nodes } end,
    findClosestRoad = function(p)
      local a = math.max(0, math.min(1950, math.floor(p.y / 50) * 50))
      return a, a + 50, 0
    end }
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, 0 } end
  local cw = { id = 'EB', line = geo.polyline(pts) }
  ground.reset()
  local i0 = ground.seed(cw, 800, 0.5, 0)        -- on the ground under the deck
  for _ = 1, 20 do ground.update(cw, i0, 700, 700, 0, 40) end
  T.near(ground.at(cw, 1000), 10, 0.5, 'on the deck, not the ground under it')
  T.near(ground.at(cw, 300), 0, 0.5, 'before the bridge: the ground road')
  ground.GRAPH = false
  ground.reset()
  i0 = ground.seed(cw, 800, 0.5, 0)
  for _ = 1, 20 do ground.update(cw, i0, 700, 700, 0, 40) end
  T.near(ground.at(cw, 1000), 0, 0.5, 'without the graph: the old behaviour (under the deck)')
  ground.GRAPH = true
  be, map = saved, savedMap
  if not savedVec then vec3 = nil end
end

-- (our build, M-12 2026-12-07) past a grown line's graph stretch the profile carried a height 1-4 m off the road and
-- the usual band let a ray on the median barrier (1.8 m up) "confirm" it. Where the game graph runs along the line,
-- its height is the road's: the profile measures within the narrow band round it.
function S.profile_follows_the_graph_height_within_a_few_metres()
  local saved, savedVec, savedMap = rawget(_G, 'be'), rawget(_G, 'vec3'), rawget(_G, 'map')
  be = { getSurfaceHeightBelow = function(_, p) if p.z >= 1.8 then return 1.8 end return 0 end }   -- barrier top / road
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local nodes = {}
  for y = 0, 2000, 50 do nodes[y] = { pos = { x = 0, y = y, z = 0 } } end
  map = { getMap = function() return { nodes = nodes } end,
    findClosestRoad = function(p)
      local a = math.max(0, math.min(1950, math.floor(p.y / 50) * 50))
      return a, a + 50, 0
    end }
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, 2 } end          -- the line's guessed heights: 2 m up
  local cw = { id = 'B', line = geo.polyline(pts) }
  ground.reset()
  local i0 = ground.seed(cw, 1000, 2, 0)                           -- seeded on the guess
  for _ = 1, 20 do ground.update(cw, i0, 600, 600, 0, 40) end
  T.near(ground.at(cw, 1300), 0, 0.3, 'on the road the graph runs on, not on the barrier')
  T.near(ground.at(cw, 700), 0, 0.3, 'behind too')
  ground.GRAPH = false
  ground.reset()
  i0 = ground.seed(cw, 1000, 2, 0)
  for _ = 1, 20 do ground.update(cw, i0, 600, 600, 0, 40) end
  T.near(ground.at(cw, 1300), 1.8, 0.3, 'without the graph: the old behaviour (on the barrier)')
  ground.GRAPH = true
  be, map = saved, savedMap
  if not savedVec then vec3 = nil end
end

-- 2026-12-04 drive (I-5 WA s 5400): a crossing road on an overpass is the closest graph edge under it; its height
-- must not be taken (the profile jumped to the deck every remeasure and the cars with it)
function S.profile_ignores_a_crossing_overpass_in_the_graph()
  local saved, savedVec, savedMap = rawget(_G, 'be'), rawget(_G, 'vec3'), rawget(_G, 'map')
  local function deck(y) return (y >= 990 and y <= 1010) and 7 or nil end
  be = { getSurfaceHeightBelow = function(_, p)
    local d = deck(p.y)
    if d and d <= p.z then return d end
    return 0
  end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  -- our road along y on the ground (nodes every 50 m); the crossing road runs along x at y 1000, 7 m up
  local nodes = { cA = { pos = { x = -100, y = 1000, z = 7 } }, cB = { pos = { x = 100, y = 1000, z = 7 } } }
  for y = 0, 2000, 50 do nodes[y] = { pos = { x = 0, y = y, z = 0 } } end
  map = { getMap = function() return { nodes = nodes } end,
    findClosestRoad = function(p)
      if math.abs(p.y - 1000) < 12 then return 'cA', 'cB', 0 end    -- our edge is farther (offset, missing)
      local a = math.max(0, math.min(1950, math.floor(p.y / 50) * 50))
      return a, a + 50, 0
    end }
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, 0 } end
  local cw = { id = 'NB', line = geo.polyline(pts) }
  ground.reset()
  ground.seed(cw, 500, 0, 0)
  local i0 = 50
  for t = 1, 20 do ground.update(cw, i0, 700, 700, t * 3, 200) end
  T.near(ground.at(cw, 1000), 0, 0.6, 'under the overpass: our road, not the crossing deck')
  be, map = saved, savedMap
  if not savedVec then vec3 = nil end
end

-- of the profile a car keeps the nearest profile height instead of dropping to the line height 30 m below.
function S.car_height_is_steady()
  local saved = rawget(_G, 'be')
  local savedVec = rawget(_G, 'vec3')
  local n = 0
  be = { getSurfaceHeightBelow = function(_, p)
    n = n + 1
    if n % 3 == 0 then return -1e10 end
    return roadZ(p.y) - ((n % 2 == 0) and 0.5 or 0)
  end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for k = 0, 40 do pts[#pts + 1] = { 0, k * 50, 0.04 * k * 50 - 30 } end
  local cw = { id = 'NB', line = geo.polyline(pts) }
  ground.reset()
  local i0 = ground.seed(cw, 500, roadZ(500), 0)
  ground.update(cw, i0, 400, 400, 0, 1000)
  local car = { s = 700, len = 4.6 }
  local last, worst = nil, 0
  for f = 1, 200 do
    car.s = 700 + f * 0.5
    local x, y = geo.sample(cw.line, car.s, 0)
    local z = ground.carZ(cw, car, x, y, 0, f % 5 == 0) - roadZ(y)
    if last then worst = math.max(worst, math.abs(z - last)) end
    last = z
  end
  T.ok(worst < 0.25, string.format('height above the road changes at most %.2f m between frames', worst))
  -- past the profile's far end (it reaches s 900): the profile goes on at its grade (0.7.1; it used to be held
  -- flat), not the line height (30 m low)
  car.s = 1000
  local zEnd = ground.rawCarZ(cw, car, 0, 1000, roadZ(1000) - 30, false)
  T.ok(math.abs(zEnd - roadZ(1000 - 2.3)) < 1.5, string.format('past the end: %.1f (road there %.1f)', zEnd, roadZ(997.7)))
  be = saved
  if not savedVec then vec3 = nil end
end

-- 0.7.0-test: "LOD 1 cars bouncing way up and down". Whatever the height source does (here it flips 3 m up and
-- down every other frame), the drawn height moves no faster than a car can climb.
function S.drawn_height_is_rate_limited()
  local car = { v = 30 }
  local t, last, worst = 0, nil, 0
  for f = 1, 120 do
    t = t + 1 / 60
    local z = ground.limit(car, 10 + ((f % 2 == 0) and 3 or 0), t)
    if last then worst = math.max(worst, math.abs(z - last)) end
    last = z
  end
  local maxStep = (30 * ground.RATE_GRADE + ground.RATE_BASE) / 60
  T.ok(worst <= maxStep + 1e-9, string.format('at most %.3f m per frame, saw %.3f', maxStep, worst))
  -- a car shown again after a pause, or a jump past SNAP_M, is put there at once
  T.eq(ground.limit(car, 50, t + 5), 50, 'shown again: no glide')
  T.eq(ground.limit(car, 10, t + 5 + 1 / 60), 10, 'jump past SNAP_M: no glide')
end

-- 0.7.0-test: "soft-body cars spawn above the ground and fall down". The teleport height comes from the model's own
-- ride height (reference node above the bottom of its bounding box), not a fixed 0.5 m.
function S.swap_uses_the_model_ride_height()
  require('engine_stub')
  local real = require('hwTraffic/real')
  local world = require('hwTraffic/world')
  local E = require('engine_stub')
  local veh = E.newVehicle(vec3(0, 0, 100.9), vec3(0, 1, 0), 0)
  veh.half = { 1.2, 6, 1.9 }
  veh.getSpawnWorldOOBB = function()
    return { getCenter = function() return vec3(0, 0, 101.9) end, getHalfExtents = function() return vec3(1.2, 6, 1.9) end }
  end
  T.near(world.vehRefClear(veh), 0.9, 1e-6, 'ref node 0.9 m above the tyres')
  local e = { clear = 0.5 }
  T.near(real.clearOf(e, veh), 0.9 + real.SWAP_GAP, 1e-6, 'teleport puts the tyres just on the road')
  local e2 = { clear = 0.5 }
  T.near(real.clearOf(e2, { getSpawnWorldOOBB = function() error('no box') end, getPosition = function() return vec3(0, 0, 0) end }),
    0.5, 1e-6, 'no box: the old clearance')
end

-- 0.9.3 (owner: soft-body swap-ins jump; LOD-cycle trace L0>R moved 0.5-2 m in about half the swaps): the swap puts the
-- middle of the car's box on the model car's middle, not its reference node (here 1.3 m ahead of the middle, 0.2 m left)
function S.swap_puts_the_box_middle_on_the_model_car()
  require('engine_stub')
  local real = require('hwTraffic/real')
  local world = require('hwTraffic/world')
  local E = require('engine_stub')
  -- facing +y: refnode at (0, 0), box middle 1.3 m behind it and 0.2 m to its right (+x)
  local veh = E.newVehicle(vec3(0, 0, 100), vec3(0, 1, 0), 0)
  veh.getSpawnWorldOOBB = function()
    return { getCenter = function() return vec3(0.2, -1.3, 100.5) end, getHalfExtents = function() return vec3(1, 2.4, 0.7) end }
  end
  local a, sd = world.vehRefOffset(veh)
  T.near(a, -1.3, 1e-6, 'box middle 1.3 m behind the refnode')
  T.near(sd, 0.2, 1e-6, 'and 0.2 m to its right')
  -- placed heading east (+x) with the middle at (500, 40): refnode 1.3 m ahead (east), 0.2 m left of the middle (north)
  local e = {}
  local x, y = real.refCentre(e, veh, 500, 40, 1, 0)
  T.near(x, 501.3, 1e-6, 'refnode ahead of the middle')
  T.near(y, 40.2, 1e-6, 'refnode left of the middle')
  local e2 = {}
  local x2, y2 = real.refCentre(e2, { getSpawnWorldOOBB = function() error('no box') end }, 500, 40, 1, 0)
  T.eq(x2, 500, 'no box: unchanged'); T.eq(y2, 40, 'no box: unchanged y')
end

-- BeamNG.Earth, I-405 harness run 2026-12-02: every puppet drawn at height 0, 47 m under the road. The player was
-- set down before the terrain streamed in, so the first profile was measured on the flat placeholder at z 0 (every
-- ray hits it). Measured samples were never measured again, so after the terrain loaded (and the player was put on
-- the road at 47 m) the profile stayed at 0 next to a fresh 47 m seed. A seed far off the profile now starts it
-- over, and measured samples are re-measured every REMEASURE_S.
local function earthGround(loaded)
  return function(_, p)
    if not loaded.on then return p.z >= 0 and 0 or -1e10 end      -- not streamed in yet: a flat plane at 0
    local z = 47 - 0.016 * math.max(0, math.min(p.y, 300)) + 0.01 * math.max(0, p.y - 300)
    return z <= p.z and z or -1e10
  end
end
local function roadOf(y) return 47 - 0.016 * math.max(0, math.min(y, 300)) + 0.01 * math.max(0, y - 300) end

local function runFrames(cw, zRoad, t0, secs)
  local now, i0 = t0, nil
  for f = 1, math.floor(secs * 60) do
    now = t0 + f / 60
    if f == 1 or f % 120 == 0 then i0 = ground.seed(cw, 10, zRoad, now) end
    ground.update(cw, i0, 900, 600, now, 40)
  end
  return now
end

function S.profile_measured_before_terrain_loaded_is_replaced()
  local saved, savedVec = rawget(_G, 'be'), rawget(_G, 'vec3')
  local loaded = { on = false }
  be = { getSurfaceHeightBelow = earthGround(loaded) }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, 26 } end          -- a pack with no heights: line flat at 26 m
  local cw = { id = 'NB', line = geo.polyline(pts) }
  ground.reset()
  -- the player stands on the placeholder (z 0.5) while the place loads: the profile is built at 0
  local now = runFrames(cw, 0.0, 0, 3)
  T.ok(math.abs(ground.at(cw, 200)) < 0.1, 'first profile on the placeholder')
  -- the terrain is in, the player is put on the road at 47 m
  loaded.on = true
  runFrames(cw, roadOf(10), now, 2)
  local worst, at = 0, 0
  for s = 0, 880, 10 do
    local e = math.abs(ground.at(cw, s) - roadOf(s))
    if e > worst then worst, at = e, s end
  end
  T.ok(worst < 0.5, string.format('profile on the road after the terrain loaded: worst %.2f m at s %d', worst, at))
  be = saved
  if not savedVec then vec3 = nil end
end

-- the same with no teleport: the terrain under already measured samples changes (streamed in later, a higher LOD);
-- re-measured within REMEASURE_S
function S.measured_samples_are_measured_again()
  local saved, savedVec = rawget(_G, 'be'), rawget(_G, 'vec3')
  local bump = { on = false }
  be = { getSurfaceHeightBelow = function(_, p)
    local z = 10 + ((bump.on and p.y > 200) and 1.5 or 0)
    return z <= p.z and z or -1e10
  end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, 10 } end
  local cw = { id = 'NB', line = geo.polyline(pts) }
  ground.reset()
  local now = runFrames(cw, 10, 0, 2)
  bump.on = true
  runFrames(cw, 10, now, ground.REMEASURE_S + 3)
  T.near(ground.at(cw, 500), 11.5, 0.05, 'sample measured again after the ground changed')
  be = saved
  if not savedVec then vec3 = nil end
end

-- West Coast USA harness runs 2026-12-02: lod1_no_ground about 3 %, every miss on carriageway B near its end. The
-- player was on A; B runs on a viaduct 6.4 m higher there. Both carriageways were seeded at the player's road height,
-- so B's seed ray started under its deck and the profile took the ground under the viaduct (then ran on downhill at
-- the capped grade, 14 m under the road). The seed now follows the difference of the line heights.
function S.other_carriageway_on_a_viaduct_is_seeded_at_its_own_height()
  local saved, savedVec = rawget(_G, 'be'), rawget(_G, 'vec3')
  -- A at x 0, ground 100 everywhere; B at x 30 on a deck 6.4 m up from y 0 to 1000
  be = { getSurfaceHeightBelow = function(_, p)
    local best = 100 <= p.z and 100 or -1e10
    if math.abs(p.x - 30) < 8 and p.y >= 0 and p.y <= 1000 and 106.4 <= p.z then best = 106.4 end
    return best
  end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pa, pb = {}, {}
  for y = 0, 1000, 50 do pa[#pa + 1] = { 0, y, 100.2 }; pb[#pb + 1] = { 30, y, 106.5 } end
  local A = { id = 'A', line = geo.polyline(pa) }
  local B = { id = 'B', line = geo.polyline(pb) }
  ground.reset()
  for f = 1, 300 do
    local now = f / 60
    local zB = ground.seedZ(B, 400, 100, A, 400)
    local iB = ground.seed(B, 400, zB, now)
    ground.update(B, iB, 500, 300, now, 40)
  end
  T.near(ground.seedZ(B, 400, 100, A, 400), 106.3, 0.01, 'seed height follows the line difference')
  T.near(ground.seedZ(A, 400, 100, A, 400), 100, 0.01, 'own carriageway: the wheel height')
  T.near(ground.seedZ(B, 400, 100, nil, nil), 100, 0.01, 'no player carriageway: the wheel height')
  local worst, at = 0, 0
  for s = 100, 900, 10 do
    local e = math.abs((ground.at(B, s) or -1e9) - 106.4)
    if e > worst then worst, at = e, s end
  end
  T.ok(worst < 0.5, string.format('B profile on the deck: worst %.2f m at s %d', worst, at))
  be = saved
  if not savedVec then vec3 = nil end
end

-- 0.8.2 (owner on Earth: "floating cars in the sky"): the road drops 5 % to a 400 m bridge the ground mesh does not
-- have (rays hit the river 40 m down), then runs on flat. The profile used to go on down at 5 % across the bridge
-- and stay there: the far side 20 m under the road, everything after it a guess. It must land on the road again.
function S.profile_lands_on_the_road_after_a_gap()
  local saved = rawget(_G, 'be')
  local savedVec = rawget(_G, 'vec3')
  local function road(y)
    if y < 500 then return 50 - 0.05 * math.max(0, y - 300) end   -- 50 m, then down 5 % from y 300
    return 40                                                     -- the bridge (y 500..900) and on, flat
  end
  be = { getSurfaceHeightBelow = function(_, p)
    local h = (p.y > 500 and p.y < 900) and 0 or road(p.y)          -- no deck: the river at 0
    return h <= p.z and h or -1e10
  end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, 0 } end
  local cw = { id = 'EB', line = geo.polyline(pts) }
  ground.reset()
  local i0 = ground.seed(cw, 100, road(100), 0)
  for _ = 1, 30 do ground.update(cw, i0, 1800, 0, 0, 60) end
  local worst, at = 0, 0
  for s = 950, 1800, 10 do
    local e = math.abs(ground.at(cw, s) - road(s))
    if e > worst then worst, at = e, s end
  end
  T.ok(worst < 0.5, string.format('road after the bridge: worst %.2f m at s %d', worst, at))
  local mid = ground.at(cw, 700)
  T.ok(math.abs(mid - 40) < 6, string.format('over the bridge the guess stays near the deck: %.1f m (deck 40)', mid))
  be = saved
  if not savedVec then vec3 = nil end
end

-- 0.8.2: the US data lines are flat (no heights). Past the profile, LOD 2 cars stand on the far profile (one ray
-- every 200 m from high above), not on the flat line: a road falling 250 m to a river 3 km away.
function S.far_cars_follow_the_terrain_not_the_flat_line()
  local saved = rawget(_G, 'be')
  local savedVec = rawget(_G, 'vec3')
  local function road(y) return 300 - 0.05 * math.max(0, y - 1000) end
  be = { getSurfaceHeightBelow = function(_, p) local h = road(p.y); return h <= p.z and h or -1e10 end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for y = 0, 8000, 100 do pts[#pts + 1] = { 0, y, 299 } end   -- flat at the player's height
  local cw = { id = 'EB', line = geo.polyline(pts) }
  ground.reset()
  for _ = 1, 40 do ground.updateFar(cw, 500, 6000, 0, 10) end
  local worst = 0
  for s = 1000, 6000, 50 do worst = math.max(worst, math.abs(ground.zAt(cw, s, 299) - road(s))) end
  T.ok(worst < 0.5, string.format('far heights on the road: worst %.2f m (the flat line is up to 300 m off)', worst))
  -- BeamNG.Earth: past some 600 m from the player every ray hits a placeholder at 0 (I-90 probe 2026-12-03)
  be = { getSurfaceHeightBelow = function(_, p) local h = math.abs(p.y - 1500) < 600 and road(p.y) or 0; return h <= p.z and h or -1e10 end }
  pts = {}
  for y = 0, 8000, 100 do pts[#pts + 1] = { 0, y, road(1500) - 1 } end   -- flat at this player's height
  cw = { id = 'EB', line = geo.polyline(pts) }
  ground.reset()
  for _ = 1, 40 do ground.updateFar(cw, 1500, 6000, 0, 10) end
  T.eq(ground.farAt(cw, 3000), nil, 'the placeholder is no far height')
  local zg = ground.zAt(cw, 3000, road(1500) - 1)
  T.ok(math.abs(zg - road(3000)) < 0.25 * math.abs(road(1500) - road(3000)),
    string.format('past the ground the road goes on at its grade: %.0f (road %.0f)', zg, road(3000)))
  -- owner 2026-12-03: cars "visible past the map load distance". A LOD 2 car is drawn only on loaded ground
  -- (zShown): on the far samples hit, not on the guess kilometres past them
  T.ok(ground.zShown(cw, 1500) ~= nil, 'a car on the loaded ground is drawn')
  T.eq(ground.zShown(cw, 3000), nil, 'no car drawn 1.5 km past the loaded ground')
  -- the player drives on and the ground behind unloads: the far heights there go, and the cars on them
  be = { getSurfaceHeightBelow = function(_, p) return 0 <= p.z and 0 or -1e10 end }
  for _ = 1, 40 do ground.updateFar(cw, 4000, 6000, 100, 10) end
  T.eq(ground.farAt(cw, 1500), nil, 'a far height is dropped once its ground is unloaded')
  T.eq(ground.zShown(cw, 1500), nil, 'no car drawn on unloaded ground')
  be = saved
  if not savedVec then vec3 = nil end
end

-- Jitter (owner 2026-12-04: "LOD models jitter frame to frame"). In-game trace (jitter-i405 on 0.9.3): the drawn
-- height of a LOD car was looked up at the model's step position (5 Hz), so on a grade it stood still for 0.2 s
-- and then jumped 5 cm over 3 frames, every step. The height must follow the drawn (interpolated) position.
function S.drawn_height_follows_the_interpolated_position()
  local saved = rawget(_G, 'be')
  local savedVec = rawget(_G, 'vec3')
  be = { getSurfaceHeightBelow = function(_, p) return surfaceBelow(p) end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, roadZ(y) } end
  local cw = { id = 'NB', line = geo.polyline(pts) }
  ground.reset()
  local i0 = ground.seed(cw, 300, roadZ(300), 0)
  for _ = 1, 20 do ground.update(cw, i0, 400, 400, 0, 1000) end
  -- a car between two model steps: sPrev 300, s 304 (20 m/s at 5 Hz), drawn at alpha 0.1 .. 0.9
  local car = { id = 7, s = 304 + 2.3, sPrev = 300 + 2.3, len = 4.6, v = 20 }
  local last
  for k = 1, 9 do
    local a = k / 10
    local sC = car.sPrev + (car.s - car.sPrev) * a - car.len / 2
    local z = ground.carZ(cw, car, 0, sC, roadZ(sC), false, k * 0.017, sC)
    if last then
      T.near(z - last, 0.04 * 0.4, 0.004, 'height moves with the drawn car every frame (step ' .. k .. ')')
    end
    last = z
  end
  be = saved
  if not savedVec then vec3 = nil end
end

-- Contrarian review 2 (2026-12-04) #10: the height correction under a car (zr, a short ray every 20 frames) moved in
-- one step at each refresh (up to 0.21 m), a bob on the near models. It eases toward the measurement every frame now.
function S.height_correction_eases_every_frame()
  local saved = rawget(_G, 'be')
  local savedVec = rawget(_G, 'vec3')
  local bump = 0
  be = { getSurfaceHeightBelow = function(_, p) return surfaceBelow(p) + bump end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, roadZ(y) } end
  local cw = { id = 'NB', line = geo.polyline(pts) }
  ground.reset()
  local i0 = ground.seed(cw, 300, roadZ(300), 0)
  for _ = 1, 20 do ground.update(cw, i0, 400, 400, 0, 1000) end
  local car = { id = 8, s = 302.3, sPrev = 302.3, len = 4.6, v = 0 }
  ground.rawCarZ(cw, car, 0, 300, roadZ(300), true, 300, 0)
  bump = 0.35                                  -- the surface under the car reads 0.35 m higher (a deck seam, a kerb)
  local last, worst = ground.rawCarZ(cw, car, 0, 300, roadZ(300), false, 300, 0), 0
  local z
  for f = 1, 120 do
    z = ground.rawCarZ(cw, car, 0, 300, roadZ(300), f % 20 == 0, 300, f / 60)
    worst = math.max(worst, math.abs(z - last))
    last = z
  end
  T.ok(worst <= 0.011, string.format('at most 1 cm per frame, saw %.3f m', worst))
  T.ok(z - roadZ(300) > 0.15, 'and it follows the measurement')
  be = saved
  if not savedVec then vec3 = nil end
end

-- Contrarian on the round 2 code #5: the easing was per call: faster at a higher frame rate, twice as fast for a car
-- drawn twice in a frame. Per second now, once per frame.
function S.height_correction_eases_per_second()
  local saved = rawget(_G, 'be')
  local savedVec = rawget(_G, 'vec3')
  local bump = 0
  be = { getSurfaceHeightBelow = function(_, p) return surfaceBelow(p) + bump end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, roadZ(y) } end
  local cw = { id = 'NB', line = geo.polyline(pts) }
  ground.reset()
  local i0 = ground.seed(cw, 300, roadZ(300), 0)
  for _ = 1, 20 do ground.update(cw, i0, 400, 400, 0, 1000) end
  local function run(fps, calls)
    local car = { id = 9, s = 302.3, sPrev = 302.3, len = 4.6, v = 0 }
    bump = 0
    ground.rawCarZ(cw, car, 0, 300, roadZ(300), true, 300, 0)
    bump = 0.35
    local z
    for f = 1, math.floor(fps / 2) do                   -- half a second
      for k = 1, calls do z = ground.rawCarZ(cw, car, 0, 300, roadZ(300), f == 1 and k == 1, 300, f / fps) end
    end
    return z - roadZ(300)
  end
  local a, b, c = run(30, 1), run(144, 1), run(60, 2)
  T.near(a, b, 0.02, 'the same after half a second at 30 and 144 fps')
  T.near(a, c, 0.02, 'drawn twice a frame: the same')
  be = saved
  if not savedVec then vec3 = nil end
end

-- In game 2026-12-07 (owner: "simplified models spawn in the air and come down onto the road"): a car drawn where the
-- profile does not reach yet stands on an estimate; when the profile gets there the car is put on the road at once,
-- not glided down at the climb rate. Measured to measured stays rate limited.
function S.estimate_to_measured_snaps_once()
  local pts = {}
  for y = 0, 2000, 50 do pts[#pts + 1] = { 0, y, 5 } end      -- the line's heights 5 m over the road (at 0)
  local cw = { id = 'EST', line = geo.polyline(pts) }
  ground.reset()
  local car = { v = 25, s = 1004.6, len = 4.6, zr = 0, zrT = 0 }
  local t = 0
  local z
  for _ = 1, 30 do t = t + 1 / 60; z = ground.carZ(cw, car, 0, 1000, 5, false, t, 1000) end
  T.near(z, 5, 1e-6, 'no profile: the line height')
  -- the profile arrives: the road at 0 round s 1000
  local p = { line = cw.line, z = {}, est = {}, t = {} }
  for i = 90, 110 do p.z[i] = 0 end
  ground.prof[cw.id] = p
  t = t + 1 / 60
  z = ground.carZ(cw, car, 0, 1000, 5, false, t, 1000)
  T.near(z, 0, 1e-6, 'first measured height taken at once')
  -- measured from now on: a later jump of the profile glides
  for i = 90, 110 do p.z[i] = 2 end
  t = t + 1 / 60
  z = ground.carZ(cw, car, 0, 1000, 5, false, t, 1000)
  T.ok(z > 0 and z < 0.2, string.format('measured to measured: rate limited (%.3f)', z))
end

-- In game 2026-12-07 (E115, owner: "the far cars jump at the moment of spawn"): a line traced from the game's road
-- graph carries the road's heights (spec.lineZ). The profile takes a ray only near the line's height (not a deck,
-- not a coarse ground tile 5 m off, not the median barrier 1.6 m up), keeps the line's height where rays miss, and past the profile the cars (model
-- and impostor) stand on the line, not on far rays from 800 m up or a carried grade.
function S.graph_line_heights_are_the_road()
  local saved, savedVec = rawget(_G, 'be'), rawget(_G, 'vec3')
  local function road(y) return 0.04 * y end
  be = { getSurfaceHeightBelow = function(_, q)
    if q.y >= 1300 and q.y <= 1400 then return -1e10 end                      -- nothing loaded: every ray misses
    local hits = { road(q.y) }
    if q.y >= 900 and q.y <= 1000 then hits = { road(q.y) + 5 } end            -- a coarse tile 5 m over the road
    if q.y >= 600 and q.y <= 620 then hits[#hits + 1] = road(q.y) + 6 end      -- a deck 6 m up
    if q.y >= 1500 and q.y <= 1600 then hits[#hits + 1] = road(q.y) + 1.6 end  -- the median barrier and its snow
    local best = -1e10
    for _, h in ipairs(hits) do if h <= q.z and h > best then best = h end end
    return best
  end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for y = 0, 2400, 50 do pts[#pts + 1] = { 0, y, road(y) } end
  local cw = { id = 'MAP', line = geo.polyline(pts), spec = { lineZ = true } }
  ground.reset()
  local i0 = ground.seed(cw, 100, road(100) + 0.3, 0)
  for _ = 1, 20 do ground.update(cw, i0, 1700, 100, 0, 40) end
  local worst, at = 0, 0
  for s = 0, 1700, 5 do
    local z = ground.at(cw, s)
    T.ok(z, 'profile covers s ' .. s)
    local e = math.abs(z - road(s))
    if e > worst then worst, at = e, s end
  end
  T.ok(worst < 0.5, string.format('profile on the road everywhere: worst %.2f m at s %d', worst, at))
  T.ok(ground.prof[cw.id].est[135], 'a missed ray is marked estimated')
  -- past the profile: the line height, whatever the far samples say
  ground.far[cw.id] = { line = cw.line, z = { [10] = 400, [11] = 400 }, t = {} }
  T.near(ground.zShown(cw, 2100, road(2100)), road(2100), 1e-6, 'impostor past the profile on the line')
  local car = { v = 25, s = 2104.6, len = 4.6, zr = 0, zrT = 0 }
  local z = ground.carZ(cw, car, 0, 2100, road(2100), false, 1, 2100)
  T.near(z, road(2100), 1e-6, 'model car past the profile on the line')
  be = saved
  if not savedVec then vec3 = nil end
end

-- In game 2026-12-07 (E115 in a cutting under an overpass, owner: "they spawn on top, because of the bridge"): past
-- the road graph the line went on along Earth's distant routes, whose heights there were 8 m over the road (the deck's
-- height). Only the graph's stretch (spec.lineZ = { a, b }) is the road; past it the profile measures the road as on
-- any other line: not the line's height, not the deck over the road.
function S.route_heights_past_the_graph_are_not_the_road()
  local saved, savedVec = rawget(_G, 'be'), rawget(_G, 'vec3')
  local function road(y) return 0.02 * y end
  be = { getSurfaceHeightBelow = function(_, q)
    local hits = { road(q.y) }
    if q.y >= 1300 and q.y <= 1330 then hits[#hits + 1] = road(q.y) + 8 end   -- the overpass deck
    local best = -1e10
    for _, h in ipairs(hits) do if h <= q.z and h > best then best = h end end
    return best
  end }
  if not savedVec then vec3 = function(x, y, z) return { x = x, y = y, z = z } end end
  local pts = {}
  for y = 0, 2400, 50 do pts[#pts + 1] = { 0, y, road(y) + (y > 1000 and 8 or 0) } end   -- routes past 1000 m: 8 m up
  local cw = { id = 'MIX', line = geo.polyline(pts), spec = { lineZ = { 0, 1000 } } }
  T.ok(ground.lineZ(cw, 500) and not ground.lineZ(cw, 1200) and not ground.lineZ(cw), 'the graph stretch only')
  ground.reset()
  local i0 = ground.seed(cw, 100, road(100) + 0.3, 0)
  for _ = 1, 20 do ground.update(cw, i0, 1700, 100, 0, 40) end
  local worst, at = 0, 0
  for s = 0, 1700, 5 do
    local z = ground.at(cw, s)
    if z then
      local e = math.abs(z - road(s))
      if e > worst then worst, at = e, s end
    end
  end
  T.ok(worst < 0.6, string.format('profile on the road past the graph too, under the deck: worst %.2f m at s %d', worst, at))
  local zs = ground.zShown(cw, 2100, road(2100) + 8)
  T.ok(zs == nil or math.abs(zs - (road(2100) + 8)) > 1, 'impostor past the profile: not the route height')
  be = saved
  if not savedVec then vec3 = nil end
end

return S
