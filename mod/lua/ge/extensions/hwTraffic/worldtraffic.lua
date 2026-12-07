-- hwTraffic worldtraffic: the game's own traffic (gameplay_traffic) on every road that is not one of our highways
-- (Aidan 2026-12-03: "add standard beam traffic outside of the highways when enabled ... more seamless").
--
-- Who owns what:
--   * our highways (the loaded corridor's carriageways) belong to the mod: model cars, puppets, our soft bodies.
--   * every other road belongs to the game's traffic, which spawns, drives and respawns its own cars.
--   * a vehicle is either ours (real.byVid / real.byTrailer) or the game's, never both: if the game's traffic ever
--     lists one of ours, it is taken out of its list again; the game's cars are never taken over while this is on.
--
-- The physics budget (Aidan: physics cars always capped at 10): our bound soft bodies + the game's ACTIVE traffic
-- cars <= config.v.physicsCap. On or beside a highway the mod comes first: the game's traffic gets what our wanted
-- soft bodies leave, and at most worldNearHighway; away from highways it gets worldMax. Extra game cars are parked
-- by the mod (farthest hidden first: out of the game's list, switched off), not deleted, and handed back one at a
-- time once the player is away from our highways. Our soft-body slots are what the game's active cars leave
-- (M.ourCap), so the two never add up past the cap.
--
-- Keeping the game's cars off our highways: a game car that drives onto one of our carriageways (an on-ramp, a
-- respawn onto a motorway) is parked at a hidden moment (the game's own forceTeleport brought them straight back
-- near the player, in-game run 20261203_130722). Until then (in view and close) it is pinned into our model like
-- the player, so model cars and puppets follow it and never drive through it.
--
-- Engine calls (UNVERIFIED, all pcall'd, the names from lua/ge/extensions/gameplay/traffic.lua):
--   gameplay_traffic.getState() -> 'off'|'loading'|'spawning'|'on'   getTrafficList()   getTrafficData()
--   setupTraffic(amount, policeRatio, options)   setActiveAmount(n)   forceTeleport(id)   removeTraffic(id, stopAi)
--   insertTraffic(id)   getTrafficPool():removeVeh(id)   deactivate(stopAi)   deleteVehicles()   veh:getActive()
-- In game (run 20261203_130722): setupTraffic, setActiveAmount, forceTeleport, getActive exist and run without error.
local config = require('hwTraffic/config')
local diag = require('hwTraffic/diag')
local world = require('hwTraffic/world')
local geo = require('hwTraffic/geo')
local lanefix = require('hwTraffic/lanefix')
local micro = require('hwTraffic/micro')
local cars = require('hwTraffic/cars')
local tdscompat = require('hwTraffic/tdscompat')

local M = {}

M.state = 'idle'        -- 'idle' | 'starting' | 'on' | 'failed'
M.ours = false          -- true when this module started the game's traffic (stop() then removes it again)
M.target = nil          -- the game's share of the physics cars now
M.asked = nil           -- the active amount last passed to setActiveAmount
M.active = 0            -- the game's active traffic cars (not ours, not the player), measured
M.total = 0
M.guests = {}           -- vid -> { car = pinned model car, cwId, ms }
M.watch = {}            -- vid -> { since = first seen on a highway, tried = last respawn try }
M.parked = {}           -- vid -> true: switched off and out of the game's list by us (park / unpark)
M.handed = {}           -- vid -> { x, y, t, tries }: handed back, not yet seen to move away from where it was parked
M.stats = { started = 0, respawned = 0, pinned = 0, unlisted = 0, setAmount = 0, apiMissing = 0 }
M.lastErr = nil

local function gt() return rawget(_G, 'gameplay_traffic') end
local function now() return world.now() end

local function call(name, ...)
  local g = gt()
  local f = g and g[name]
  if type(f) ~= 'function' then M.stats.apiMissing = M.stats.apiMissing + 1; return false, 'missing' end
  local ok, r = pcall(f, ...)
  if not ok then M.lastErr = name .. ': ' .. tostring(r); diag.log('W', 'world', '%s', M.lastErr) end
  return ok, r
end

-- ------------------------------------------------------------------ the budget (pure, tested)
-- How many of the game's traffic cars may be active. ourNeed = our soft bodies bound or wanted now.
function M.worldTarget(v, onHighway, ourNeed)
  local cap = v.physicsCap or 10
  local most = onHighway and math.min(v.worldMax, v.worldNearHighway) or v.worldMax
  return math.max(0, math.min(most, cap - (ourNeed or 0)))
end

-- (our build) how many game cars the budget may park now: one per worldParkCool_s (all when it is 0 or unset)
function M.parkAllowed(v, t, lastT)
  local cool = v.worldParkCool_s or 0
  if cool <= 0 then return math.huge end
  return (t - (lastT or -math.huge) >= cool) and 1 or 0
end

-- How many soft bodies the mod may have bound: what the game's active cars leave of the cap, at most realSlots.
function M.ourCap(v, worldActive)
  return math.max(0, math.min(v.realSlots, (v.physicsCap or 10) - (worldActive or 0)))
end

-- ------------------------------------------------------------------ is a car on our highway (pure, tested)
-- cor: the loaded corridor. Returns cwId, s, lat when (x, y) is inside a carriageway's lanes (+ margin) and the
-- heading (hx, hy, unit) runs along it; nil otherwise (side roads, frontage roads, bridges across).
function M.onHighway(cor, x, y, hx, hy, hint)
  if not cor then return nil end
  local v = config.v
  local best, bs, blat
  for _, id in ipairs(cor.order) do
    local cw = cor.cways[id]
    local s, lat = geo.project(cw.line, x, y, hint and hint[id], 300)
    if s then lat = lanefix.unmap(cw, s, lat) end      -- the drawn (game) lanes into ours
    if s and s > 1 and s < cw.line.length - 1 then           -- past either end: not on the loaded stretch
      local n = cw.cells.lanes[math.max(1, math.min(cw.cells.n, math.floor(s / cw.cells.len) + 1))]
      local half = n * v.laneWidth_m / 2 + v.worldLaneMargin_m
      if math.abs(lat) < half then
        local _, _, _, dx, dy = geo.sample(cw.line, s, 0)
        if math.abs(dx * hx + dy * hy) > v.worldAlongCos and (not blat or math.abs(lat) < math.abs(blat)) then
          best, bs, blat = id, s, lat
        end
      end
    end
  end
  return best, bs, blat
end

local function inView(cam, x, y, z)
  local dx, dy, dz = x - cam.x, y - cam.y, z - cam.z
  local d = math.sqrt(dx * dx + dy * dy + dz * dz)
  if d < 1e-3 then return true, d end
  return (dx * cam.fx + dy * cam.fy + dz * cam.fz) / d > (cam.cosHalfFov or 0.5), d
end

local function vehActive(veh, id)
  local ok, a = pcall(function() return veh:getActive() end)
  if ok and a ~= nil then return a and true or false end
  ok, a = pcall(function() return be:getObjectActive(id) end)
  if ok and a ~= nil then return a and true or false end
  return true
end

-- ------------------------------------------------------------------ guests: game cars pinned into our model
local function unpin(vid)
  local g = M.guests[vid]
  if not g then return end
  if g.ms then micro.removeCar(g.ms, g.car) end
  M.guests[vid] = nil
end

local function pin(W, vid, veh, cwId, s, lat, vAlong)
  local ms = W.mic[cwId]
  if not ms then return end
  local g = M.guests[vid]
  if g and g.ms ~= ms then unpin(vid); g = nil end
  if not g then
    -- tier 'player': never drawn, never promoted, followed and yielded to like the player
    local car = cars.newPinned('player', world.vehLength(veh))
    car.guest = vid
    car.s, car.sPrev, car.lat, car.latPrev = s + car.len / 2, s + car.len / 2, lat, lat; car.kPrev = nil
    g = { car = car, cwId = cwId, ms = ms }
    M.guests[vid] = g
    micro.addPinned(ms, car)
    M.stats.pinned = M.stats.pinned + 1
  end
  micro.pin(ms, g.car, s + g.car.len / 2, lat, vAlong, 0)
end

-- a new model (corridor loaded, moved, reloaded): guests carried into it by stream.lua are dropped from every
-- carriageway, they are pinned again from scratch
local function scrub(W)
  for vid in pairs(M.guests) do M.guests[vid] = nil end
  if not W then return end
  for _, id in ipairs(W.cor.order) do
    local ms = W.mic[id]
    local keep = {}
    for _, c in ipairs(ms.cars) do if not c.guest then keep[#keep + 1] = c end end
    ms.cars = keep
  end
end

-- ------------------------------------------------------------------ start / stop
function M.start()
  local g = gt()
  if not g then M.state, M.failT, M.lastErr = 'failed', now(), 'gameplay_traffic is not loaded'; return false end
  local okS, st = pcall(function() return g.getState and g.getState() end)
  st = okS and st or nil
  if st == 'on' or st == 'spawning' or st == 'loading' then
    -- the player started the game's traffic himself: use it as it is (stop() leaves it running)
    M.state, M.ours = 'on', false
    diag.log('I', 'world', 'game traffic already running (%s): sharing roads with it', tostring(st))
    return true
  end
  local v = config.v
  local ok = call('setupTraffic', v.worldMax, 0, { simpleVehs = true })
  if not ok then M.state, M.failT = 'failed', now(); return false end
  M.state, M.ours, M.target = 'starting', true, nil
  M.stats.started = M.stats.started + 1
  diag.log('I', 'world', 'started the game traffic off the highways (%d cars)', v.worldMax)
  diag.event('worldTraffic', { on = true, n = v.worldMax })
  return true
end

-- Off (switch off, mod off, level unloaded): unpin every guest; the game's traffic we started is removed.
function M.stop(W)
  for vid in pairs(M.guests) do unpin(vid) end
  if W then scrub(W) end
  M.watch = {}
  M.handed = {}
  for id in pairs(M.parked) do
    local veh = world.getObj(id)
    if veh then
      if M.ours then pcall(function() veh:delete() end)     -- out of the game's list: deleteVehicles misses it
      else call('insertTraffic', id); pcall(function() veh:setActive(1) end) end
    end
  end
  M.parked = {}
  if M.ours then
    call('deactivate', true)
    call('deleteVehicles')
    diag.log('I', 'world', 'removed the game traffic we started')
    diag.event('worldTraffic', { on = false })
  elseif M.state == 'on' and M.asked then
    call('setActiveAmount', config.v.worldMax)    -- the player's own traffic: give back what we held off
  end
  M.state, M.ours, M.target, M.asked, M.active, M.total, M.W = 'idle', false, nil, nil, 0, 0, nil
end

-- ------------------------------------------------------------------ parking game cars ourselves
-- In-game run 20261203_130722_worldtraffic (I-405 at 17:00): setActiveAmount(2) did not switch active cars off (8
-- stayed active, physics 8-11 > 10, our soft bodies starved at 0-3), and forceTeleport put cars right back near the
-- player, onto the motorway too (208 respawns in 10 min, 2-7 game cars on our lanes at all times). So the mod parks
-- them itself: out of the game's traffic list and vehicle pool (the game neither respawns nor re-activates them),
-- switched off. A parked car goes back to the game only away from our highways (unpark), one at a time.
local function park(id, veh, why)
  call('removeTraffic', id, true)
  pcall(function()
    local g = gt()
    local pool = g and g.getTrafficPool and g.getTrafficPool()
    if pool and pool.removeVeh then pool:removeVeh(id) end
  end)
  pcall(function() veh:setActive(0) end)
  unpin(id)
  M.watch[id] = nil
  M.parked[id] = true
  M.stats.parked = (M.stats.parked or 0) + 1
  diag.event('worldPark', { vid = id, why = why })
end

-- Only a car parked out of sight goes back (tdscompat.unparkHidden): if the game's move is held back (Traffic driver
-- styles holds any car the player may see) or fails, it comes back on where it stood, and that must not be in view.
local function unpark(id, cam)
  local veh = world.getObj(id)
  if not veh then M.parked[id] = nil; return false end
  local c = world.vehCentre(veh)
  if not tdscompat.unparkHidden(cam, c.x, c.y, c.z) then return false end
  M.parked[id] = nil
  -- (our build) switched on first, then back in the game's list: insertTraffic queues ai.setMode("traffic") to the car,
  -- and queued to a switched-off car it was lost while the "stop" queued at park (removeTraffic(id, true)) was not; a
  -- stopped "stop" turns itself "disabled": the taxi handed back in front of the player stood there with its brake on,
  -- a queue behind it, till the end of the session (in game 2026-12-07, 4 cars handed back that way)
  pcall(function() veh:setActive(1) end)
  call('insertTraffic', id)
  call('forceTeleport', id)       -- the game puts it on a road of its choosing (away from the player: we are off-highway)
  M.handed[id] = { x = c.x, y = c.y, t = now(), tries = 1, at = now() }
  M.stats.unparked = (M.stats.unparked or 0) + 1
  diag.event('worldUnpark', { vid = id })
  return true
end

M.QUEUE_MS = 8           -- (our build) a game car on our highway slower than this is part of a queue: kept
M.HANDED_MOVED_M = 20     -- farther than this from where it was parked: the game moved it
M.HANDED_RETRY_S = 2      -- not moved after this long: asked again (while its spot is still out of sight)
M.HANDED_TRIES = 3
M.HANDED_AI_S = 0.5       -- (our build) this long after it was handed back its AI mode is set again, once

-- (our build) the game's traffic AI mode for a car again (its own setAiMode: "traffic" unless the player chose another)
function M.wakeAi(id)
  local g = gt()
  local ok, tv = pcall(function()
    local d = g and g.getTrafficData and g.getTrafficData()
    return d and d[id]
  end)
  if not ok or type(tv) ~= 'table' or type(tv.setAiMode) ~= 'function' then return false end
  if pcall(tv.setAiMode, tv) then
    M.stats.aiWoken = (M.stats.aiWoken or 0) + 1
    return true
  end
  return false
end

-- Cars handed back that are still where we parked them: ask the game again, at most HANDED_TRIES times.
local function followHanded(cam)
  local t = now()
  for id, h in pairs(M.handed) do
    local veh = world.getObj(id)
    if not veh or M.parked[id] then M.handed[id] = nil
    else
      if h.at and t - h.at >= M.HANDED_AI_S then h.at = nil; M.wakeAi(id) end
      local c = world.vehCentre(veh)
      local dx, dy = c.x - h.x, c.y - h.y
      if dx * dx + dy * dy > M.HANDED_MOVED_M * M.HANDED_MOVED_M and not h.at then M.handed[id] = nil
      elseif t - h.t >= M.HANDED_RETRY_S then
        if h.tries >= M.HANDED_TRIES then
          M.handed[id] = nil
          M.stats.handStuck = (M.stats.handStuck or 0) + 1
          diag.event('worldUnparkStuck', { vid = id })
        elseif tdscompat.unparkHidden(cam, c.x, c.y, c.z) then
          call('forceTeleport', id)
          h.t, h.tries = t, h.tries + 1
          M.stats.handRetry = (M.stats.handRetry or 0) + 1
        end
      end
    end
  end
end

-- ------------------------------------------------------------------ per update (5 Hz from main)
-- ctx = { W (model or nil), cor, onHighway, ourNeed, ownVid = function(vid) -> true if ours, playerVid, cam }
function M.update(ctx)
  local g = gt()
  if not g then return end
  if M.state == 'idle' then
    if not ctx.canStart then return end
    if not M.start() then return end
  end
  if M.state == 'failed' then
    -- the game's traffic may load later (or a level change fixed it): try again every 10 s
    if now() - (M.failT or 0) > 10 then M.state = 'idle' end
    return
  end
  if M.state == 'starting' then
    local okS, st = pcall(function() return g.getState and g.getState() end)
    if okS and st ~= 'on' then return end
    M.state = 'on'
  end
  if ctx.W ~= M.W then scrub(ctx.W); M.W = ctx.W end
  local v = config.v
  local t = now()
  local okL, list = pcall(function() return g.getTrafficList() end)
  if not okL or type(list) ~= 'table' then return end
  local ids = {}
  for _, id in ipairs(list) do ids[#ids + 1] = id end
  local seen = {}
  local cam = ctx.cam
  local actives = {}       -- { id, veh, d, hidden } of the game's active cars (not parked this update)
  for _, id in ipairs(ids) do
    if ctx.ownVid and ctx.ownVid(id) then
      -- one of ours ended up in the game's list (its spawner, its pooling): out again, AI left as it is
      call('removeTraffic', id, false)
      M.stats.unlisted = M.stats.unlisted + 1
    elseif id ~= ctx.playerVid and not M.parked[id] then
      local veh = world.getObj(id)
      if veh and vehActive(veh, id) then
        local c = world.vehCentre(veh)
        local vis, d = true, 0
        if cam then vis, d = inView(cam, c.x, c.y, c.z) end
        -- (our build) far counts as hidden only out of their sight too (tdscompat.unparkHidden, the check a car handed
        -- back passes): a queue 150-350 m ahead of the player, in plain view, was parked in one go and the whole jam
        -- vanished in front of him (Moscow 2026-12-07)
        local hidden = (not vis and d > v.hiddenDist_m)
          or (d > v.worldRespawnDist_m and tdscompat.unparkHidden(cam, c.x, c.y, c.z))
        local cwId, s, lat, vel
        if ctx.cor then
          local _, vl, dir = world.vehPose(veh)
          vel = vl
          cwId, s, lat = M.onHighway(ctx.cor, c.x, c.y, dir.x, dir.y)
        end
        -- (our build) a game car crawling or standing (a queue: a crash, lights, the game's own jam) is never parked: our
        -- model has no such jam, and parking it wiped the whole queue in front of the player (twice, Moscow 2026-12-07);
        -- it stays the game's, pinned into our model when near so our cars queue behind it
        local slow = false
        if cwId then
          local vv = vel or select(2, world.vehPose(veh))
          slow = vv and math.sqrt(vv.x * vv.x + vv.y * vv.y) < M.QUEUE_MS or false
          if slow then hidden = false; M.stats.queueKept = (M.stats.queueKept or 0) + 1 end
        end
        local parked = false
        if cwId then
          seen[id] = true
          local w = M.watch[id]
          if not w then w = { since = t }; M.watch[id] = w end
          if not ctx.noPark and t - w.since >= v.worldOnHighway_s and hidden then
            park(id, veh, 'highway')                -- on our highway and nobody sees it: gone for good while here
            M.stats.respawned = M.stats.respawned + 1
            parked = true
          elseif ctx.W and d < v.worldPinRange_m then
            local _, _, _, dx, dy = geo.sample(ctx.cor.cways[cwId].line, s, 0)
            pin(ctx.W, id, veh, cwId, s, lat, vel.x * dx + vel.y * dy)
          else
            unpin(id)
          end
        end
        if not parked then actives[#actives + 1] = { id = id, veh = veh, d = d, hidden = hidden } end
      end
    end
  end
  for id in pairs(M.watch) do if not seen[id] then M.watch[id] = nil; unpin(id) end end
  for id in pairs(M.guests) do if not seen[id] then unpin(id) end end
  -- parked cars the game or the player deleted
  for id in pairs(M.parked) do if not world.getObj(id) then M.parked[id] = nil end end
  -- the budget: tell the game its share (its pooling may use it), and hold it ourselves
  local want = M.worldTarget(v, ctx.onHighway, ctx.ourNeed)
  M.target = want
  if want ~= M.asked and type(g.setActiveAmount) == 'function' then
    if call('setActiveAmount', want) then
      M.asked = want
      M.stats.setAmount = M.stats.setAmount + 1
      diag.event('worldBudget', { target = want, onHighway = ctx.onHighway and true or false, ours = ctx.ourNeed })
    end
  end
  if #actives > want then
    -- the farthest hidden ones first, as many as it takes this update (a car in view is never switched off);
    -- Traffic driver styles' mod cars last (tdscompat)
    for _, x in ipairs(actives) do x.theirs = tdscompat.isTheirModCar(x.id) end
    table.sort(actives, function(x, y)
      if x.theirs ~= y.theirs then return not x.theirs end
      return x.d > y.d
    end)
    -- (our build) one at a time, worldParkCool_s apart: the road round the player is not emptied in one update while
    -- our soft bodies are still on their way (10 game cars parked at once, hw active 0 of 6, 2026-12-07)
    local over = math.min(#actives - want, M.parkAllowed(v, t, M.parkT))
    local keep = {}
    for _, x in ipairs(actives) do
      if over > 0 and x.hidden then park(x.id, x.veh, 'budget'); over = over - 1; M.parkT = t else keep[#keep + 1] = x end
    end
    actives = keep
  elseif #actives < want and not ctx.onHighway and t - (M.unparkT or -math.huge) >= v.worldUnparkCool_s then
    -- away from our highways only (on one, a car handed back would be respawned near the player, onto it too);
    -- (our build) every one that fits the budget and stands out of sight, not one per 3 s
    local room = want - #actives
    for id in pairs(M.parked) do
      if room <= 0 then break end
      if unpark(id, cam) then M.unparkT = t; room = room - 1 end
    end
  end
  followHanded(cam)
  -- retest 20261203_133701: 2 parked cars still reported active late in the run (setActive(0) did not stick, or
  -- the game switched them back on). Switch them off again, and count them in the budget while they are on.
  local n, stuck = 0, 0
  for id in pairs(M.parked) do
    n = n + 1
    local veh = world.getObj(id)
    if veh and vehActive(veh, id) then
      stuck = stuck + 1
      pcall(function() veh:setActive(0) end)
      M.stats.reparked = (M.stats.reparked or 0) + 1
    end
  end
  M.active, M.total = #actives + stuck, #actives + n
  for _, id in ipairs(ids) do
    if not M.parked[id] and id ~= ctx.playerVid and not (ctx.ownVid and ctx.ownVid(id)) then
      local veh = world.getObj(id)
      if veh and not vehActive(veh, id) then M.total = M.total + 1 end
    end
  end
end

function M.summary()
  local n = 0
  for _ in pairs(M.guests) do n = n + 1 end
  return { state = M.state, ours = M.ours, active = M.active, total = M.total, target = M.target, guests = n,
    respawned = M.stats.respawned, parked = M.stats.parked or 0, err = M.lastErr }
end

return M
