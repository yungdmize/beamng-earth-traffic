-- 2026-12-06: hwTraffic beside "Traffic driver styles" (yungdmize, extension trafficDriverStyles). Its forceTeleport
-- wrapper holds back any car the player may see, so a parked game car handed back from in view came back where we
-- parked it; its mod cars sit in the game's traffic list, where our takeover took every car. tdscompat.lua.
local tdscompat = require('hwTraffic/tdscompat')

local S = {}

local CAM = { x = 0, y = 0, z = 2, fx = 0, fy = 1, fz = 0, cosHalfFov = 0.5 }

function S.unpark_only_out_of_their_sight()
  T.ok(not tdscompat.unparkHidden(CAM, 0, 50, 0), '50 m ahead: seen')
  T.ok(not tdscompat.unparkHidden(CAM, 0, -60, 0), '60 m behind: their near zone, seen (mirrors)')
  T.ok(not tdscompat.unparkHidden(CAM, 0, 300, 0), '300 m ahead: inside their 350 m cone')
  T.ok(not tdscompat.unparkHidden(CAM, 250, 200, 0), '~51 deg off at 320 m: inside their +-70 deg cone')
  T.ok(tdscompat.unparkHidden(CAM, 0, -200, 0), '200 m behind: out of sight')
  T.ok(tdscompat.unparkHidden(CAM, 200, 0, 0), '200 m to the side (90 deg): out of their cone')
  T.ok(tdscompat.unparkHidden(CAM, 0, 450, 0), '450 m ahead: past their 350 m')
  T.ok(tdscompat.unparkHidden(nil, 0, 10, 0), 'no camera known: nothing to hide from')
end

function S.their_mod_cars_only_when_their_mod_is_there()
  T.ok(not tdscompat.loaded(), 'not loaded in tests')
  T.ok(not tdscompat.isTheirModCar(5), 'without their mod: no mod cars')
  rawset(_G, 'trafficDriverStyles', { getModCars = function() return { ids = { [5] = { model = 'x' } } } end })
  T.ok(tdscompat.isTheirModCar(5), 'listed in their getModCars().ids')
  T.ok(not tdscompat.isTheirModCar(6), 'another car is not')
  T.ok(not tdscompat.isTheirModCar(nil), 'nil id')
  rawset(_G, 'trafficDriverStyles', { getModCars = function() error('boom') end })
  T.ok(not tdscompat.isTheirModCar(5), 'an erroring API counts as none')
  rawset(_G, 'trafficDriverStyles', nil)
end

function S.logs_once_when_loaded()
  local diag = require('hwTraffic/diag')
  local saved = diag.log
  local n = 0
  diag.log = function(_, tag) if tag == 'compat' then n = n + 1 end end
  tdscompat.logged = false
  tdscompat.update()
  T.eq(n, 0, 'nothing without their mod')
  rawset(_G, 'trafficDriverStyles', {})
  tdscompat.update(); tdscompat.update()
  T.eq(n, 1, 'one line while it stays loaded')
  rawset(_G, 'trafficDriverStyles', nil)
  tdscompat.update()
  T.ok(not tdscompat.logged, 'ready to log again after it unloads')
  diag.log = saved
end

-- The takeover leaves their mod cars in the game's list, and every car we take gets their yellow-light flag cleared.
function S.takeover_skips_their_mod_cars_and_clears_the_flag()
  local E = require('engine_stub')
  local real = require('hwTraffic/real')
  local a = E.newVehicle(vec3(0, 100, 0.5), vec3(0, 1, 0), 0)
  local b = E.newVehicle(vec3(0, 200, 0.5), vec3(0, 1, 0), 0)
  local sent = {}
  for _, v in ipairs({ a, b }) do
    local q = v.queueLuaCommand
    v.queueLuaCommand = function(self, cmd) sent[self.id] = (sent[self.id] or '') .. cmd .. '\n'; return q(self, cmd) end
  end
  local list = { a.id, b.id }
  local savedList, savedRemove = gameplay_traffic.getTrafficList, gameplay_traffic.removeTraffic
  gameplay_traffic.getTrafficList = function() return list end
  gameplay_traffic.removeTraffic = function() end
  rawset(_G, 'trafficDriverStyles', { getModCars = function() return { ids = { [b.id] = {} } } end })
  local savedPool, savedBy, savedTr = real.pool, real.byVid, real.byTrailer
  real.pool, real.byVid, real.byTrailer = {}, {}, {}
  real.takeover()
  T.ok(real.byVid[a.id] ~= nil, 'a plain game car is taken')
  T.ok(real.byVid[b.id] == nil, 'their mod car is left to them')
  T.ok(sent[a.id] and sent[a.id]:find('_tdsRunYellow', 1, true), 'the taken car gets the flag cleared')
  rawset(_G, 'trafficDriverStyles', nil)
  real.pool, real.byVid, real.byTrailer = savedPool, savedBy, savedTr
  gameplay_traffic.getTrafficList, gameplay_traffic.removeTraffic = savedList, savedRemove
end

-- worldtraffic: a parked car in view is not handed back; a hidden one is, and asked again while the game (or
-- their wrapper) leaves it where it was.
function S.unpark_out_of_sight_and_retry_a_held_move()
  local E = require('engine_stub')
  local config = require('hwTraffic/config')
  local worldtraffic = require('hwTraffic/worldtraffic')
  local seen = E.newVehicle(vec3(0, 150, 0.5), vec3(0, 1, 0), 0)      -- 150 m ahead, in view
  local hid = E.newVehicle(vec3(0, -500, 0.5), vec3(0, 1, 0), 0)      -- 500 m behind
  seen.active, hid.active = false, false
  local list, tele, held = {}, {}, 2
  local saved = {}
  for _, k in ipairs({ 'getTrafficList', 'insertTraffic', 'forceTeleport', 'setActiveAmount', 'getState' }) do
    saved[k] = gameplay_traffic[k]
  end
  gameplay_traffic.getState = function() return 'on' end
  gameplay_traffic.getTrafficList = function() return list end
  gameplay_traffic.setActiveAmount = function() end
  gameplay_traffic.insertTraffic = function(id) list[#list + 1] = id end
  gameplay_traffic.forceTeleport = function(id)
    tele[id] = (tele[id] or 0) + 1
    if held > 0 then held = held - 1; return end          -- held back twice (their "seen" guard)
    E.vehicles[id].pos = vec3(3000, 3000, 0.5)
  end
  worldtraffic.state, worldtraffic.parked, worldtraffic.handed, worldtraffic.unparkT = 'on', {}, {}, nil
  worldtraffic.parked[seen.id], worldtraffic.parked[hid.id] = true, true
  local function step()
    worldtraffic.update({ onHighway = false, ourNeed = 0, playerVid = -1, cam = CAM,
      ownVid = function() return false end })
  end
  E.frame = 1000
  step()
  T.ok(worldtraffic.parked[seen.id], 'the car parked in view stays parked')
  T.ok(not worldtraffic.parked[hid.id] and hid.active, 'the hidden one is handed back')
  T.eq(tele[hid.id], 1, 'and the game asked to move it')
  T.ok(worldtraffic.handed[hid.id] ~= nil, 'followed until it moves')
  for _ = 1, 3 do
    E.frame = E.frame + math.ceil(worldtraffic.HANDED_RETRY_S / E.dt) + 1
    worldtraffic.unparkT = E.frame * E.dt          -- (no further unparks in this test)
    step()
  end
  T.eq(tele[hid.id], 3, 'asked again until it moved')
  T.ok(worldtraffic.handed[hid.id] == nil, 'moved away: no longer followed')
  T.ok(not tele[seen.id], 'the car in view was never handed back')
  for k, f in pairs(saved) do gameplay_traffic[k] = f end
  worldtraffic.state, worldtraffic.parked, worldtraffic.handed = 'idle', {}, {}
  T.ok(config.v.worldUnparkCool_s > 0, 'config sane')
end

-- (our build) a car handed back is switched on before it goes back in the game's list (the AI mode queued to a
-- switched-off car was lost) and its AI mode is set again a moment later, once
function S.unparked_car_gets_its_ai_back()
  local E = require('engine_stub')
  local worldtraffic = require('hwTraffic/worldtraffic')
  local car = E.newVehicle(vec3(0, -500, 0.5), vec3(0, 1, 0), 0)
  car.active = false
  local list, activeAtInsert, woken = {}, nil, 0
  local saved = {}
  for _, k in ipairs({ 'getTrafficList', 'insertTraffic', 'forceTeleport', 'setActiveAmount', 'getState',
    'getTrafficData' }) do
    saved[k] = gameplay_traffic[k]
  end
  local tv = { setAiMode = function() woken = woken + 1 end }
  gameplay_traffic.getState = function() return 'on' end
  gameplay_traffic.getTrafficList = function() return list end
  gameplay_traffic.setActiveAmount = function() end
  gameplay_traffic.insertTraffic = function(id) list[#list + 1] = id; activeAtInsert = E.vehicles[id].active end
  gameplay_traffic.forceTeleport = function(id) E.vehicles[id].pos = vec3(3000, 3000, 0.5) end
  gameplay_traffic.getTrafficData = function() return { [car.id] = tv } end
  worldtraffic.state, worldtraffic.parked, worldtraffic.handed, worldtraffic.unparkT = 'on', {}, {}, nil
  worldtraffic.parked[car.id] = true
  local function step()
    worldtraffic.update({ onHighway = false, ourNeed = 0, playerVid = -1, cam = CAM,
      ownVid = function() return false end })
  end
  E.frame = 2000
  step()
  T.eq(activeAtInsert, true, 'switched on before it went back in the list')
  T.eq(woken, 0, 'not at once')
  T.ok(worldtraffic.handed[car.id] ~= nil, 'moved by the game, still followed for its AI')
  E.frame = E.frame + math.ceil(worldtraffic.HANDED_AI_S / E.dt) + 1
  worldtraffic.unparkT = E.frame * E.dt
  step()
  T.eq(woken, 1, 'its AI mode set again')
  T.ok(worldtraffic.handed[car.id] == nil, 'then no longer followed')
  E.frame = E.frame + 200
  step()
  T.eq(woken, 1, 'once')
  for k, f in pairs(saved) do gameplay_traffic[k] = f end
  worldtraffic.state, worldtraffic.parked, worldtraffic.handed = 'idle', {}, {}
end

-- ------------------------------------------------------------------ their drivers in our traffic (their API.md v1)
-- Model cars get their driver on top of ours, soft bodies their in-car helpers; nothing changes without their mod or
-- with it off.
local cars = require('hwTraffic/cars')
local config = require('hwTraffic/config')

-- their mod, mocked: drivers from the caller's RNG, the model's terms, equip / unequip calls recorded
local function fakeTds(on)
  local calls = { equip = {}, unequip = {} }
  local api = { version = 1 }
  function api.enabled() return on.v end
  function api.driver(rnd)
    local u = rnd()
    local style = u < 0.3 and 'calm' or (u < 0.85 and 'normal' or 'reckless')
    return { style = style, aggression = style == 'reckless' and 0.6 or 0.4 }
  end
  function api.model(d)
    if d.style == 'calm' then return { v0f = 0.95, T = 1.25, politeness = 0.5, keepRight = 0.3 } end
    if d.style == 'normal' then return { v0f = 1.1, T = 1.0, politeness = 0.3, keepRight = 0.1 } end
    return { v0f = 1.25, T = 0.7, politeness = 0.05, keepRight = 0 }
  end
  function api.equip(vid, d) calls.equip[#calls.equip + 1] = { vid = vid, d = d } return true end
  function api.unequip(vid) calls.unequip[#calls.unequip + 1] = vid return true end
  rawset(_G, 'trafficDriverStyles', { api = api })
  return calls
end

local function cleanup()
  rawset(_G, 'trafficDriverStyles', nil)
  rawset(_G, 'beamngEarth_trafficstyles', nil)
  cars.styler = nil
end

local function make(n, seed)
  cars.resetIds()
  local r = cars.rng(seed or 5)
  local out = {}
  for i = 1, n do out[i] = cars.newCar(r, i % 10 == 0) end
  return out
end

function S.no_mod_no_change()
  cleanup()
  config.v.recklessExtra = 0          -- (our build: our own reckless mix-in, test_ours_drivers)
  tdscompat.update()
  T.ok(cars.styler == nil, 'no styler without their mod')
  local a = make(20)
  for _, c in ipairs(a) do T.ok(c.tds == nil and c.politeness == nil and c.keepRight == nil, 'no driver of theirs') end
  T.ok(tdscompat.api() == nil, 'no api')
  T.ok(tdscompat.equip(5, a[1]) == false, 'equip: nothing to call')
  T.ok(tdscompat.aggression(a[1]) == nil, 'aggression: ours')
end

function S.their_drivers_on_model_cars()
  config.v.recklessExtra = 0
  local on = { v = true }
  fakeTds(on)
  tdscompat.update()
  T.ok(cars.styler ~= nil, 'styler set while their mod is on')
  local styled = make(40)
  cleanup()
  local plain = make(40)
  local seen = {}
  for i = 1, 40 do
    local c, p = styled[i], plain[i]
    -- the model's own draws untouched: same body, size and paint with or without their driver
    T.eq(c.body, p.body, 'same body')
    T.eq(c.paint, p.paint, 'same paint')
    T.eq(c.len, p.len, 'same length')
    if c.truck then
      T.ok(c.tds == nil, 'trucks keep our drivers')
    else
      T.ok(c.tds and c.tds.style, 'a driver of theirs')
      seen[c.tds.style] = true
      T.ok(c.T >= tdscompat.MIN_T_S, 'time gap floored')
      T.ok(c.politeness ~= nil and c.keepRight ~= nil, 'MOBIL terms per car')
      -- (our build: their share of the limit, over overPosted, which micro.desiredV multiplies back in)
      local want = ({ calm = 0.95, normal = 1.1, reckless = 1.25 })[c.tds.style] / config.v.overPosted * (config.v.v0_ms / 30)
      T.near(c.v0f, want, 1e-9, 'desired speed from their model')
    end
  end
  T.ok(seen.calm and seen.normal, 'several styles')
  -- the same car id gives the same driver (repeatable runs)
  fakeTds(on)
  tdscompat.update()
  local again = make(40)
  for i = 1, 40 do T.eq(again[i].tds and again[i].tds.style, styled[i].tds and styled[i].tds.style, 'repeatable') end
  cleanup()
end

function S.switched_off_means_ours()
  local on = { v = false }
  fakeTds(on)
  tdscompat.update()
  T.ok(cars.styler == nil, 'their mod off: no styler')
  T.ok(tdscompat.api() == nil, 'their mod off: no api')
  on.v = true
  tdscompat.update()
  T.ok(cars.styler ~= nil, 'back on: styler again')
  cleanup()
end

function S.soft_bodies_get_their_helpers()
  local on = { v = true }
  local calls = fakeTds(on)
  tdscompat.update()
  local c = make(1)[1]
  T.ok(tdscompat.equip(77, c), 'equipped')
  T.eq(calls.equip[1].vid, 77, 'their equip called with the vid')
  T.eq(calls.equip[1].d, c.tds.d, 'and its driver')
  T.eq(tdscompat.aggression(c), c.tds.aggression, 'the driver aggression for the game AI')
  T.ok(tdscompat.unequip(77), 'unequipped')
  T.eq(calls.unequip[1], 77, 'their unequip called')
  -- switched off later: helpers still taken out (their unequip does not need the mod on)
  on.v = false
  T.ok(tdscompat.equip(78, c) == false, 'off: no equip')
  T.ok(tdscompat.unequip(77), 'off: unequip still goes through')
  cleanup()
end

function S.old_api_ignored()
  rawset(_G, 'trafficDriverStyles', { api = { version = 0, enabled = function() return true end } })
  T.ok(tdscompat.api() == nil, 'version 0 not used')
  rawset(_G, 'trafficDriverStyles', { getModCars = function() return { ids = {} } end })
  T.ok(tdscompat.api() == nil, 'no api table: not used')
  cleanup()
end

-- The same styles built into BeamNG.Earth (beamngEarth_trafficstyles, Earth's trafficStyles setting) carry the same
-- API: used when the add-on is not there; the add-on wins when both are
function S.earth_built_in_api_used()
  local on = { v = true }
  local calls = fakeTds(on)
  local api = rawget(_G, 'trafficDriverStyles').api
  rawset(_G, 'trafficDriverStyles', nil)
  rawset(_G, 'beamngEarth_trafficstyles', { api = api })
  tdscompat.update()
  T.ok(cars.styler ~= nil, 'built-in styles on: styler set')
  local c = make(1)[1]
  T.ok(c.tds and c.tds.style, 'a driver from the built-in styles')
  T.ok(tdscompat.equip(91, c) and calls.equip[1].vid == 91, 'built-in equip called')
  T.ok(tdscompat.unequip(91) and calls.unequip[1] == 91, 'built-in unequip called')
  local other = { version = 1, enabled = function() return true end }
  rawset(_G, 'trafficDriverStyles', { api = other })
  T.ok(tdscompat.api() == other, 'the add-on wins when both are there')
  rawset(_G, 'beamngEarth_trafficstyles', nil)
  cleanup()
end

return S
