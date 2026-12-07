-- hwTraffic real: the real (physics) cars. Takes over the game's traffic vehicles, keeps them parked (inactive) or on
-- standby (active, reset, held out of sight), binds them to model cars (the swap: teleport + velocity in one call,
-- primed so they do not spin out) and releases them (park). While bound, the car drives itself with the game AI on
-- a fixed route along our corridor (ai.driveUsingPath, never random traffic mode) and its speed is capped by our
-- model's car-following, so it also respects puppets ahead that the AI cannot see.
-- Engine calls used (from the swap probe; marked UNVERIFIED where the probe pack checks them):
--   veh:setClusterPosRelRot(-1, x,y,z, qx,qy,qz,qw)  veh:applyClusterVelocityScaleAdd(-1, 0, vx,vy,vz)
--   veh:setActive(0|1)  obj:requestReset(RESET_PHYSICS) (vehicle Lua)  gameplay_traffic.removeTraffic / insertTraffic
--   ai.driveUsingPath{wpTargetList=...}, ai.setSpeed, ai.setSpeedMode
local config = require('hwTraffic/config')
local diag = require('hwTraffic/diag')
local world = require('hwTraffic/world')
local micro = require('hwTraffic/micro')
local geo = require('hwTraffic/geo')
local ground = require('hwTraffic/ground')
local match = require('hwTraffic/match')
local paints = require('hwTraffic/paints')
local navgap = require('hwTraffic/navgap')
local lanefix = require('hwTraffic/lanefix')
local tdscompat = require('hwTraffic/tdscompat')
local obstacles = require('hwTraffic/obstacles')

local M = {}

M.pool = {}          -- array of entries
M.byVid = {}         -- vid -> entry
M.byTrailer = {}     -- trailer vid -> entry of its semi
M.taken = false
M.swaps = {}         -- recent swap records for the debug window (ring of 50)
M.onBound = nil      -- function(car, entry): set by main (tiers.onPromoted, puppet release)
M.onBindFailed = nil -- function(car, err)
M.onSwapFailed = nil -- function(car, entry): a swapped-in car kept slewing off the road; main demotes it
M.stats = { binds = 0, slowBinds = 0, releases = 0, failed = 0, routeCalls = 0, speedCalls = 0, lost = 0, blocked = 0,
  reparked = 0, lateTakeovers = 0, poolRemoved = 0, badNodes = 0, noMatch = 0, forcedMismatch = 0, matchCost = 0,
  matched = 0, sameBody = 0, standbySwaps = 0 }

local function now() return world.now() end

local function recordSwap(rec)
  rec.t = rec.t or now()
  -- where it happened, for the debug map (a swap is rare: one position read)
  if not rec.x and rec.vid then
    local veh = world.getObj(rec.vid)
    if veh then local p = veh:getPosition(); rec.x, rec.y = p.x, p.y end
  end
  M.swaps[#M.swaps + 1] = rec
  if #M.swaps > 50 then table.remove(M.swaps, 1) end
  diag.event('swap', rec)
end

-- ------------------------------------------------------------------ takeover
local function ensureVE(veh)
  veh:queueLuaCommand('extensions.load("hwTrafficVE")')
  veh:queueLuaCommand(tdscompat.CLEAR_CMD)     -- Traffic driver styles' yellow-light flag off (tdscompat.lua)
end

-- What the game says about a vehicle: body style and type (model info, UNVERIFIED key names "Body Style" / "Type",
-- per config when the config has its own), size from its spawn box, paint colour. Everything pcall'd.
local function str(x)
  if type(x) == 'table' then local k = next(x); return k ~= nil and tostring(k) or nil end
  return x
end
function M.readInfo(veh)
  local info = {}
  pcall(function()
    local h = veh:getSpawnWorldOOBB():getHalfExtents()
    info.len, info.width, info.height = 2 * math.max(h.x, h.y), 2 * math.min(h.x, h.y), 2 * h.z
  end)
  pcall(function()
    local cv = rawget(_G, 'core_vehicles')
    local jb = veh:getJBeamFilename()
    info.model = jb
    local md = cv and cv.getModel and cv.getModel(jb)
    if not md then return end
    local m = md.model or {}
    info.style, info.type = str(m['Body Style']), str(m.Type)
    local pc = veh.partConfig
    local cfg = type(pc) == 'string' and pc:match('([^/]+)%.pc$')
    info.config = cfg
    local c = cfg and md.configs and md.configs[cfg]
    if c then info.style, info.type = str(c['Body Style']) or info.style, str(c.Type) or info.type end
  end)
  pcall(function()
    local col = veh:getField('color', '0')
    local r, g, b = tostring(col):match('([%d%.]+)%s+([%d%.]+)%s+([%d%.]+)')
    if r then info.color = { tonumber(r), tonumber(g), tonumber(b) } end
  end)
  return info
end

-- the look of a pool entry (match.classify); hint = { variant = name } for vehicles we spawned ourselves: the
-- game's body style still wins when it has one (a model's default config may not be the look we asked for)
local function classify(e, veh, hint)
  local info = M.readInfo(veh)
  if hint and hint.variant and not info.style then info.variant = hint.variant end
  if hint and hint.semi then info.variant = 'truck' end
  local k = match.classify(info)
  e.variant, e.body, e.by = k.variant, k.body, k.by
  e.height, e.width = k.height, k.width
  e.len = e.len or k.len
  e.color, e.style = info.color, info.style
  e.config = info.config or (hint and hint.config) or e.config
end

local function take(id)
  if M.byVid[id] then return end
  local veh = world.getObj(id)
  if not veh then return end
  local gt = rawget(_G, 'gameplay_traffic')
  local mode = config.t.takeoverMode or 'remove'
  local ok, err = pcall(function()
    if mode == 'remove' then
      gt.removeTraffic(id, true)
    else
      gt.protectNonReservedVehicle(id, 'hwTraffic')
      local d = gt.getTrafficData()[id]
      if d then d.enableRespawn, d.enableAutoPooling, d.ignoreForceTeleport = false, false, true end
    end
  end)
  if not ok then diag.log('W', 'real', 'takeover of %d (%s) failed: %s', id, mode, tostring(err)) end
  -- the game's vehicle pooling switches inactive traffic cars back on and respawns them with traffic AI (v1 test:
  -- "unused AI cars spawn with logic and ruin things"): take the car out of any vehicle pool as well
  local okP = pcall(function()
    local pool
    if gt and gt.getTrafficPool then pool = gt.getTrafficPool() end
    local vpm = rawget(_G, 'core_vehiclePoolingManager')
    if not pool and vpm and vpm.getPoolOfVeh then pool = vpm.getPoolOfVeh(id) end
    if pool and pool.removeVeh then pool:removeVeh(id); M.stats.poolRemoved = M.stats.poolRemoved + 1 end
  end)
  if not okP then diag.log('T', 'real', 'no vehicle pool for %d', id) end
  local p = veh:getPosition()
  local g = world.groundZ(p.x, p.y, p.z)
  local e = { vid = id, state = 'new', since = now(), clear = (g and math.max(0.2, math.min(1.2, p.z - g))) or 0.5,
    len = world.vehLength(veh) }
  local okM, mdl = pcall(function() return veh:getJBeamFilename() end)
  e.model = okM and mdl or '?'
  classify(e, veh)
  M.pool[#M.pool + 1] = e
  M.byVid[id] = e
  ensureVE(veh)
  M.park(e)
end

-- Delete one of our own free vehicles (fleet.resize): the semi's trailer too.
function M.remove(e)
  if not e or not e.own or (e.state ~= 'parked' and e.state ~= 'standby') then return false end
  for i, x in ipairs(M.pool) do if x == e then table.remove(M.pool, i); break end end
  M.byVid[e.vid] = nil
  if e.trailer then
    M.byTrailer[e.trailer.vid] = nil
    local tr = world.getObj(e.trailer.vid)
    if tr then pcall(function() tr:delete() end) end
  end
  local veh = world.getObj(e.vid)
  if veh then pcall(function() veh:delete() end) end
  e.state = 'lost'
  M.taken = #M.pool > 0
  return true
end

-- A vehicle we spawned ourselves (fleet.lua) joins the pool. opts: variant (the look asked for), trailer (vid of a
-- semi's trailer), own = true (deleted, not handed back, when the mod turns off).
function M.adopt(id, opts)
  opts = opts or {}
  if M.byVid[id] then return M.byVid[id] end
  local veh = world.getObj(id)
  if not veh then return nil end
  local e = { vid = id, state = 'new', since = now(), clear = 0.5, own = true }
  local okM, mdl = pcall(function() return veh:getJBeamFilename() end)
  e.model = okM and mdl or '?'
  if opts.trailer then
    local tr = world.getObj(opts.trailer)
    local tLen = world.vehLength(veh)
    local rLen = tr and world.vehLength(tr) or 0
    e.trailer = { vid = opts.trailer, len = rLen, clear = 0.5 }
    e.tractorLen = tLen
    e.len = tLen + rLen - config.v.semiOverlap_m
    require('hwTraffic/cars').truckLen = e.len      -- new model semis are as long as the real one
    M.byTrailer[opts.trailer] = e
    pcall(function() tr:queueLuaCommand('extensions.load("hwTrafficVE")') end)
    -- where the fifth wheel and the trailer's kingpin are (hwTrafficVE.couplerInfo -> M.onCouplerInfo); asked again
    -- at each bind until both are known
    M.askCouplers(e, veh, tr)
  else
    e.len = world.vehLength(veh)
  end
  classify(e, veh, { variant = opts.variant, semi = opts.trailer ~= nil, config = opts.config })
  M.pool[#M.pool + 1] = e
  M.byVid[id] = e
  ensureVE(veh)
  M.park(e)
  M.taken = true
  return e
end

-- Take every traffic vehicle the game has spawned (the player's own car is never taken).
function M.takeover()
  local gt = rawget(_G, 'gameplay_traffic')
  if not gt or not gt.getTrafficList then
    diag.log('W', 'real', 'gameplay_traffic is not loaded: start traffic in the game first (it spawns the cars we use)')
    return 0
  end
  local me = be:getPlayerVehicleID(0)
  local list = {}
  for _, id in ipairs(gt.getTrafficList() or {}) do list[#list + 1] = id end
  local n = 0
  for _, id in ipairs(list) do
    -- (Traffic driver styles' mod cars are its own: tdscompat.lua)
    if id ~= me and not M.byVid[id] and not tdscompat.isTheirModCar(id) then take(id); n = n + 1 end
  end
  M.taken = #M.pool > 0
  M.gameTaken = true
  diag.log('I', 'real', 'took over %d traffic vehicles (pool %d, mode %s)', n, #M.pool, config.t.takeoverMode or 'remove')
  diag.event('takeover', { n = n, pool = #M.pool })
  return n
end

-- Give every vehicle back to the game's traffic.
function M.release()
  local gt = rawget(_G, 'gameplay_traffic')
  for _, e in ipairs(M.pool) do
    if e.tdsOn then tdscompat.unequip(e.vid); e.tdsOn = nil end
    local veh = world.getObj(e.vid)
    if e.own then
      -- ours: delete (the semi's trailer too); the pool is spawned again when the mod turns back on
      if e.trailer then local tr = world.getObj(e.trailer.vid); if tr then pcall(function() tr:delete() end) end end
      if veh then pcall(function() veh:delete() end) end
      veh = nil
    end
    if veh then
      pcall(function() veh:setActive(1) end)
      pcall(function()
        if (config.t.takeoverMode or 'remove') == 'remove' then gt.insertTraffic(e.vid)
        else gt.unprotectNonReservedVehicle(e.vid) end
      end)
      veh:queueLuaCommand('ai.setMode("traffic")')
    end
    if e.car then e.car.vid = nil end
  end
  M.pool, M.byVid, M.byTrailer, M.taken, M.gameTaken = {}, {}, {}, false, false
  diag.log('I', 'real', 'released all vehicles to the game traffic')
end

-- ------------------------------------------------------------------ moving vehicles
local function graveyard(e, trailer)
  -- out of sight: 2 km to the side of the player and 600 m up (v1 used 400 m straight above the player, where
  -- standby cars could be seen in the sky), spread so standby cars never touch each other
  local pv = world.playerVehicle()
  local p = pv and pv:getPosition() or vec3(0, 0, 0)
  local i = 0
  for k, x in ipairs(M.pool) do if x == e then i = k end end
  if trailer then return vec3(p.x + 2000 + (i % 5) * 25, p.y + 2300 + math.floor(i / 5) * 25, p.z + 600) end
  return vec3(p.x + 2000 + (i % 5) * 15, p.y + 2000 + math.floor(i / 5) * 15, p.z + 600)
end

-- How high above the road the reference node goes in a teleport: the model's own ride height from its bounding box
-- (measured once per vehicle) plus SWAP_GAP, so the tyres land just on the road. 0.7.0-test: own-pool cars used a
-- fixed 0.5 m and taken-over cars a ground ray measured while they drove, so cars dropped in from above the road.
M.SWAP_GAP = 0.05
M.SWAP_LIFT_MAX_M = 0.15     -- a swap copies the model's drawn height only this far above the road (#64)
M.HITCH_LIFT_M = 0.06
M.RESCUE_SEEN_M = 400
function M.clearOf(r, veh)
  if r.refClear == nil then r.refClear = world.vehRefClear(veh) or false end
  if r.refClear then return r.refClear + M.SWAP_GAP end
  return r.clear or 0.5
end

-- the refnode spot that puts the middle of this vehicle's box at (x, y), heading (dx, dy); measured once per pool car
function M.refCentre(r, veh, x, y, dx, dy)
  if r.refOff == nil then
    local a, sd = world.vehRefOffset(veh)
    r.refOff = a and { a, sd } or false
  end
  if not r.refOff then return x, y end
  local n = math.sqrt(dx * dx + dy * dy)
  if n < 1e-6 then return x, y end
  local fx, fy = dx / n, dy / n
  local a, sd = r.refOff[1], r.refOff[2]
  return x - fx * a - fy * sd, y - fy * a + fx * sd
end

-- teleport keeping the physics state + set the velocity (the swap fast path)
function M.teleVel(veh, pos, dir, speed, clear)
  local up = vec3(0, 0, 1)
  local curRot = quatFromDir(veh:getDirectionVector(), veh:getDirectionVectorUp())
  local tgtRot = quatFromDir(dir, up)
  local d
  if config.t.quatOrder == 2 then d = tgtRot * curRot:inversed() else d = curRot:inversed() * tgtRot end
  veh:setClusterPosRelRot(-1, pos.x, pos.y, pos.z + (clear or 0.5), d.x, d.y, d.z, d.w)
  local v = dir * speed
  veh:applyClusterVelocityScaleAdd(-1, 0, v.x, v.y, v.z)
end

-- a semi's trailer: unhitched and parked beside it, woken with it, held with it (UNVERIFIED: hwTrafficVE.couple)
local function trailerDo(e, what)
  local tr = e.trailer and world.getObj(e.trailer.vid)
  if not tr then return end
  pcall(function()
    if what == 'park' then
      tr:queueLuaCommand('ai.setMode("disabled")')
      M.teleVel(tr, graveyard(e, true), tr:getDirectionVector(), 0, 0)
      tr:setActive(0)
    elseif what == 'arm' then
      tr:setActive(1)
      tr:queueLuaCommand('obj:requestReset(RESET_PHYSICS)')
    elseif what == 'hold' then
      M.teleVel(tr, graveyard(e, true), tr:getDirectionVector(), 0, 0)
    end
  end)
end
-- Headlights (0.8.2, owner: "soft-bodied cars need working headlights"): the AI on a path never switches them on.
-- Low beams at night on every bound car (and its trailer), off by day; set at each bind and when night changes.
-- 0.11.0 (Aidan 2026-12-05: "headlights seem to be unreliable at night", soft bodies): the car keeps the state itself
-- (hwTrafficVE.keepLights checks it every second: a physics reset after the bind, or the game's AI, switched them off),
-- and GE says it again every LIGHTS_RESEND_S in case the car's Lua missed the first word.
M.night = false
M.LIGHTS_RESEND_S = 5
local function lightsCmd(want)
  return string.format('if hwTrafficVE and hwTrafficVE.keepLights then hwTrafficVE.keepLights(%d) else '
    .. 'pcall(function() electrics.setLightsState(%d) end) end', want, want)
end
function M.applyLights(e, veh, force)
  local want = M.night and 1 or 0
  if not force and e.lightsState == want and now() - (e.lightsT or 0) < M.LIGHTS_RESEND_S then return end
  e.lightsState, e.lightsT = want, now()
  local cmd = lightsCmd(want)
  pcall(function() veh:queueLuaCommand(cmd) end)
  local tr = e.trailer and world.getObj(e.trailer.vid)
  if tr then pcall(function() tr:queueLuaCommand(cmd) end) end
end
function M.setNight(night)
  night = night and true or false
  M.night = night
  for _, e in ipairs(M.pool) do
    if e.state == 'bound' then local veh = world.getObj(e.vid); if veh then M.applyLights(e, veh) end end
  end
end

-- the hitch offsets (along the heading, from the vehicle position) of a semi's tractor and trailer
function M.askCouplers(e, veh, tr)
  if e.hitchAsked and now() - e.hitchAsked < 5 then return end
  e.hitchAsked = now()
  pcall(function()
    local cmd = 'extensions.load("hwTrafficVE"); if hwTrafficVE and hwTrafficVE.couplerInfo then hwTrafficVE.couplerInfo() end'
    if veh and not e.fifth then veh:queueLuaCommand(cmd) end
    if tr and not e.trailer.kingpin then tr:queueLuaCommand(cmd) end
  end)
end
function M.onCouplerInfo(vid, along, up, kind, tag)
  if not along then return end
  local e = M.byVid[vid]
  if e and e.trailer then e.fifth = { along = along, up = up, tag = tag }; return end
  local t = M.byTrailer[vid]
  if t and t.trailer then t.trailer.kingpin = { along = along, up = up, tag = tag } end
end

-- on the tractor and on the trailer (0.9.3: the trailer's kingpin is a coupler too, and only a vehicle with an active
-- coupler auto-couples; the tractor alone often did nothing)
local function couple(e, on)
  local veh = world.getObj(e.vid)
  local tr = e.trailer and world.getObj(e.trailer.vid)
  if veh and e.trailer then
    local cmd = string.format('extensions.load("hwTrafficVE"); if hwTrafficVE and hwTrafficVE.couple then hwTrafficVE.couple(%s) end',
      on and 'true' or 'false')
    veh:queueLuaCommand(cmd)
    if tr then tr:queueLuaCommand(cmd) end
  end
end

local function scrubVehicleLua(veh)
  if not veh then return end
  pcall(function()
    if type(veh.onRefresh) == 'function' then veh:onRefresh() end
    veh:queueLuaCommand('extensions.load("hwTrafficVE"); if hwTrafficVE and hwTrafficVE.scrubControls then hwTrafficVE.scrubControls() end')
  end)
end

-- Reset stale post-crash follow/chase roles, call onRefresh(), and clear residual control locks
-- before recycling or binding a pool vehicle.
function M.scrubPoolVehicle(e, veh)
  if not e then return end
  veh = veh or world.getObj(e.vid)
  local gt = rawget(_G, 'gameplay_traffic')
  pcall(function()
    local data = gt and gt.getTrafficData and gt.getTrafficData()
    local td = type(data) == 'table' and data[e.vid] or nil
    if type(td) == 'table' then
      if type(td.role) == 'table' then
        td.role.keepActionOnRefresh = false
        if type(td.role.resetAction) == 'function' then pcall(td.role.resetAction, td.role) end
        td.role.state = 'none'
        td.role.targetId = nil
      end
      if type(td.onRefresh) == 'function' then pcall(td.onRefresh, td) end
      td.respawnSpeed = nil
    end
  end)
  scrubVehicleLua(veh)
  if e.trailer then scrubVehicleLua(world.getObj(e.trailer.vid)) end
  M.stats.scrubbed = (M.stats.scrubbed or 0) + 1
end

function M.park(e)
  if e.tdsOn then tdscompat.unequip(e.vid); e.tdsOn = nil end
  local veh = world.getObj(e.vid)
  if not veh then e.state = 'lost'; return end
  if e.trailer then couple(e, false); trailerDo(e, 'park') end
  M.scrubPoolVehicle(e, veh)
  pcall(function()
    veh:queueLuaCommand('ai.setMode("disabled")')
    local g = graveyard(e)
    M.teleVel(veh, g, veh:getDirectionVector(), 0, 0)
    e.parkPos = nil     -- the watchdog records where the car really is once the teleport has landed
    veh:setActive(0)
  end)
  e.state, e.since, e.car = 'parked', now(), nil
end

-- activate + physics reset; the car becomes 'standby' when the reset arrives (or after a timeout)
function M.arm(e)
  local veh = world.getObj(e.vid)
  if not veh then e.state = 'lost'; return end
  e.state, e.since = 'arming', now()
  veh:setActive(1)
  M.scrubPoolVehicle(e, veh)
  veh:queueLuaCommand('obj:requestReset(RESET_PHYSICS)')
  ensureVE(veh)
  trailerDo(e, 'arm')
end

local function hold(e)
  local veh = world.getObj(e.vid)
  if veh then
    M.teleVel(veh, graveyard(e), veh:getDirectionVector(), 0, 0)
    if not e.aiOff then veh:queueLuaCommand('ai.setMode("disabled")'); e.aiOff = true end
  end
  trailerDo(e, 'hold')
  e.heldAt = now()
end

function M.onVehicleResetted(vid)
  local e = M.byVid[vid]
  if not e then return end
  if e.state == 'arming' then
    e.state, e.since = 'standby', now()
    hold(e)
  elseif e.state == 'binding' and e.pendingCar then
    M.finishBind(e)
  end
end

-- counts for the tier logic
function M.free()
  local standby, parked = 0, 0
  for _, e in ipairs(M.pool) do
    if e.state == 'standby' then standby = standby + 1 elseif e.state == 'parked' then parked = parked + 1 end
  end
  return standby, parked
end

-- Is the spot (centre x, y, heading dx, dy) too close to the player or a bound real car? Returns who, or nil.
-- Clearance in the target's frame: realSpacing_m along the road, realSideGap_m across (cars in the next lane at
-- 3.65 m are fine).
-- spacing: clear road ahead and behind (default realSpacing_m). 2026-12-04 drive: 753 binds "blocked by real" in one
-- evening, the car about to be hit among them: a forced bind (the player about to touch it) needs only
-- forcedSpacing_m, the stand-in still never lands inside another car
-- Pure: would a stand-in set down at (x, y, heading dx, dy, len, width) with `spacing` (nil: the normal one) be too near
-- the player (centre px, py, heading pdx, pdy, plen, pwidth)? The one rule for real.blockedAt and tiers.insideHim (a model
-- car whose bind is refused can only give way: contrarian on the round 8 code #1-#3, the two had drifted apart)
function M.blockedByPlayer(x, y, dx, dy, len, width, spacing, px, py, pdx, pdy, plen, pwidth)
  local v = config.v
  local forced = spacing ~= nil and spacing < v.realSpacing_m
  spacing = spacing or v.realSpacing_m
  -- a forced bind (the player about to touch the car) also has less room beside it: a stand-in in the next lane to a
  -- shoulder driver was refused every frame until he hit the model (contrarian review 2026-12-04)
  local side = forced and v.forcedSideGap_m or v.realSideGap_m
  local rx, ry = px - x, py - y
  if rx * rx + ry * ry > 900 then return false end
  -- the player keeps the full spacing (a stand-in set down 0.5 m from him crashed, UT run 20261204_003442), except for
  -- a forced bind: then the car is about to be touched, and a model car must never be (owner 2026-12-04, hard rule)
  local along = rx * dx + ry * dy
  local across = -rx * dy + ry * dx
  if math.abs(along) < (len + plen) / 2 + spacing and math.abs(across) < (width + math.max(2.0, pwidth or 2.0)) / 2 + side then
    return true
  end
  -- a forced bind beside him: his real oriented box (contrarian review 2 #4: at an angle to the road he reaches
  -- further to the side and ahead than the road-aligned box above, and a stand-in landed inside him)
  if forced and pdx then
    local n = math.sqrt(pdx * pdx + pdy * pdy)
    if n > 0.3 then
      local ux, uy = pdx / n, pdy / n
      local pl, pw = plen / 2, (pwidth or 2.0) / 2
      local ql, qw = len / 2 + spacing, width / 2 + side          -- the stand-in, padded
      for _, ax in ipairs({ { dx, dy }, { -dy, dx }, { ux, uy }, { -uy, ux } }) do
        local ex, ey = ax[1], ax[2]
        local dist = math.abs(rx * ex + ry * ey)
        local rp = pl * math.abs(ux * ex + uy * ey) + pw * math.abs(-uy * ex + ux * ey)
        local rq = ql * math.abs(dx * ex + dy * ey) + qw * math.abs(-dy * ex + dx * ey)
        if dist > rp + rq then return false end
      end
      return true
    end
  end
  return false
end

-- Where a bind sets the car down: its lane centre at its latest s, on the game's lanes (the pose real.bind uses).
-- A forced bind (pl: the player's centre x, y, heading dx, dy, len, width) right ahead of or behind him in his lane is
-- slid away from him along the road, up to FORCED_SLIDE_M, to keep the forced spacing: stopped 0.8-1.0 m behind a model
-- car in a jam it could never be bound, only hidden (contrarian on the round 11 code #1). The slide clears his real
-- (turned) box and every bound real car, or it is not made (contrarian on the round 12 code #1, #2: angled 5 degrees he
-- was still inside the slid spot; a slide into the real car ahead was refused by real.bind while insideHim said
-- "bindable"). Not for a semi (its real combo's length is known only once a stand-in is picked) or a ramp car.
-- Returns x, y, dx, dy, lat, ds (the slide along the road, signed; 0 if none).
M.FORCED_SLIDE_M = 1.0
function M.bindPose(car, cw, pl)
  if not (cw and cw.line) then return nil end
  local sC = car.s - car.len / 2
  local lat = car.lane == -1 and car.lat or micro.laneLat(cw, math.max(0, car.lane or 0), sC)
  local x, y, _, dx, dy = geo.sample(cw.line, sC, lanefix.map(cw, sC, lat))
  if pl and x and car.lane ~= -1 and not car.truck then
    local v = config.v
    local w = car.width or 1.9
    local function blockedHim(bx, by, bdx, bdy)
      return M.blockedByPlayer(bx, by, bdx, bdy, car.len, w, v.forcedSpacing_m, pl.x, pl.y, pl.dx, pl.dy, pl.len,
        pl.width)
    end
    local rx, ry = pl.x - x, pl.y - y
    local along, across = rx * dx + ry * dy, -rx * dy + ry * dx
    local need = (car.len + pl.len) / 2 + v.forcedSpacing_m + 0.05
    local side = (w + math.max(2.0, pl.width or 2.0)) / 2 + v.forcedSideGap_m
    -- (his turned box reaches further along than the road-aligned need: up to 0.6 m more is tried, the bisection
    -- below decides)
    if math.abs(across) < side and math.abs(along) >= need - M.FORCED_SLIDE_M - 0.6 and blockedHim(x, y, dx, dy) then
      local dir = along > 0 and -1 or 1
      local function at(ds)
        local s2 = sC + dir * ds
        local x2, y2, _, dx2, dy2 = geo.sample(cw.line, s2, lanefix.map(cw, s2, lat))
        return x2, y2, dx2, dy2
      end
      local x2, y2, dx2, dy2 = at(M.FORCED_SLIDE_M)
      -- blocking by him only falls as the slide grows: the full slide must clear him, then the least one that does
      -- (bisection, 1.6 cm), plus 10 cm
      if x2 and not blockedHim(x2, y2, dx2, dy2) then
        local lo, hi = 0, M.FORCED_SLIDE_M
        for _ = 1, 6 do
          local mid = (lo + hi) / 2
          local x3, y3, dx3, dy3 = at(mid)
          if x3 and blockedHim(x3, y3, dx3, dy3) then lo = mid else hi = mid end
        end
        -- (+10 cm: room for what is left of the swap offset after the lead, contrarian on the round 13b code #3; 2 cm
        -- where 10 would meet a real car's spacing, round 14 code #5)
        for _, margin in ipairs({ 0.10, 0.02 }) do
          local ds = math.min(M.FORCED_SLIDE_M, hi + margin)
          x2, y2, dx2, dy2 = at(ds)
          if x2 and not blockedHim(x2, y2, dx2, dy2)
            and not M.blockedByReal(x2, y2, dx2, dy2, car.len, w, nil, v.forcedSpacing_m) then
            return x2, y2, dx2, dy2, lat, dir * ds
          end
        end
      end
    end
  end
  return x, y, dx, dy, lat, 0
end

-- How far along the road a soft body is set down from its spot (x its speed: the measured swap offset, corrected)
function M.swapLead(speed, withTrailer)
  if withTrailer then return 0 end
  return (config.v.swapLead_s or 0) * (speed or 0)
end

-- A bound real car (not self) within the spacing of a box at x, y along dx, dy: 'real <vid>', else nil
function M.blockedByReal(x, y, dx, dy, len, width, self, spacing)
  local v = config.v
  local forced = spacing ~= nil and spacing < v.realSpacing_m
  local side = forced and v.forcedSideGap_m or v.realSideGap_m
  spacing = spacing or v.realSpacing_m
  for _, o in ipairs(M.pool) do
    if o ~= self and o.state == 'bound' then
      local veh = world.getObj(o.vid)
      if veh then
        local c = world.vehCentre(veh)
        local rx, ry = c.x - x, c.y - y
        if rx * rx + ry * ry <= 900 then
          local along = rx * dx + ry * dy
          local across = -rx * dy + ry * dx
          if math.abs(along) < (len + (o.len or 4.6)) / 2 + spacing and math.abs(across) < (width + 2.0) / 2 + side then
            return 'real ' .. o.vid
          end
        end
      end
    end
  end
  return nil
end

-- (our build) how far a car of `width` set down at (x, y, z) would reach past the edge of the game's nearest road
-- (map.findClosestRoad, its nodes' radius), when more than EDGE_MARGIN_M; nil when it is on the road or no road graph.
-- Every soft body set down past it hit the barrier and was a wreck 1.5 s later (Moscow 2026-12-08: 15 of 20 wrecks)
M.EDGE_MARGIN_M = 0.3
M.EDGE_FAR_M = 8
function M.offRoad(x, y, z, width)
  local mp = rawget(_G, 'map')
  if not (mp and mp.findClosestRoad and mp.getMap) then return nil end
  local ok, n1, n2, dist = pcall(mp.findClosestRoad, vec3(x, y, z or 0))
  if not (ok and n1 and n2 and dist) then return nil end
  local okM, m = pcall(mp.getMap)
  local a, b = okM and m and m.nodes and m.nodes[n1], okM and m and m.nodes and m.nodes[n2]
  if not (a and b and a.pos and b.pos and a.radius and b.radius) then return nil end
  local ex, ey = b.pos.x - a.pos.x, b.pos.y - a.pos.y
  local l2 = ex * ex + ey * ey
  local t = l2 > 1e-6 and math.max(0, math.min(1, ((x - a.pos.x) * ex + (y - a.pos.y) * ey) / l2)) or 0
  local over = dist + (width or 1.9) / 2 - (a.radius + (b.radius - a.radius) * t)
  -- far past any road (a stretch the game's graph does not cover, BeamNG.Earth's unbuilt roads): not judged here
  if over > M.EDGE_MARGIN_M and over <= M.EDGE_FAR_M then return over end
  return nil
end

function M.blockedAt(x, y, dx, dy, len, width, self, spacing)
  local forced = spacing ~= nil and spacing < config.v.realSpacing_m
  local pv = world.playerVehicle()
  if pv then
    local c = world.vehCentre(pv)
    local _, _, d = world.vehPose(pv)
    if M.blockedByPlayer(x, y, dx, dy, len, width, forced and spacing or nil, c.x, c.y, d and d.x, d and d.y,
      world.vehLength(pv), world.vehWidth(pv)) then return 'player' end
  end
  -- a vehicle that is not ours (the car he stepped out of, a stopped car: obstacles.lua, issue #63)
  if obstacles.blockedAt(x, y, dx, dy, len, width, forced and spacing or nil, M.blockedByPlayer) then return 'vehicle' end
  return M.blockedByReal(x, y, dx, dy, len, width, self, spacing)
end

-- ------------------------------------------------------------------ binding (puppet -> real)
-- poseOf(car) -> x, y, z, dx, dy at the car's render pose (centre); cw for routing
-- car.promoteForced (set by tiers): the player is about to touch it, so any free stand-in will do.
function M.bind(car, cw, poseOf)
  local pick, cost
  if car.tier ~= 'real' then car.tierBefore = car.tier end     -- for the swap record: LOD 0 or LOD 1 before
  -- for the swap record: how many pool cars of the config LOD 0 showed were free at this moment
  car.nearFree, car.nearCfgBefore = nil, car.near and car.near.config
  if car.near then
    local n = 0
    for _, e in ipairs(M.pool) do
      if e.config == car.near.config and (e.state == 'parked' or e.state == 'standby') then n = n + 1 end
    end
    car.nearFree = n
  end
  if config.t.matchCars then
    local why
    pick, cost, why = match.best(car, M.pool, car.promoteForced)
    if not pick then
      M.stats.noMatch = M.stats.noMatch + 1
      car.noMatch = why
      return false, why
    end
  else
    for _, e in ipairs(M.pool) do if e.state == 'standby' then pick = e; break end end
    if not pick then for _, e in ipairs(M.pool) do if e.state == 'parked' then pick = e; break end end end
    if not pick then return false, 'no free vehicle' end
    cost = match.cost(car, pick)
  end
  car.noMatch = nil
  pick.matchCost = cost
  local slow = pick.state ~= 'standby'
  pick.pendingCar, pick.cw, pick.poseOf, pick.t0 = car, cw, poseOf, now()
  if slow then
    -- activate + reset now, teleport when the reset lands (1-3 frames, car stays a puppet meanwhile)
    pick.state, pick.since = 'binding', now()
    local veh = world.getObj(pick.vid)
    if not veh then pick.state = 'lost'; return false, 'vehicle gone' end
    veh:setActive(1)
    veh:queueLuaCommand('obj:requestReset(RESET_PHYSICS)')
    trailerDo(pick, 'arm')
    M.stats.slowBinds = M.stats.slowBinds + 1
    return true, 'pending'
  end
  return M.finishBind(pick)
end

-- parking brake off, a gear that suits the speed (never gear 1 at motorway speed), wheels spun up (hwTrafficVE)
function M.prime(veh, speed)
  local tg = config.t
  veh:queueLuaCommand(string.format('if hwTrafficVE then hwTrafficVE.prime(%.3f, %s, %s, %s, %s) end', speed,
    tg.swapGearMatch and '"match"' or 'nil', tg.swapFlipSpin and 'true' or 'false', tg.swapSpinUp and 'true' or 'false',
    tg.swapBrakeRelease and 'true' or 'false'))
end

-- The road's heading with its pitch at a car of length len centred at (x, y) on height g: the ground (short rays round
-- g) at both ends. Returns the unit direction and the height under the middle from the two ends (nil without both).
function M.roadDir(cw, x, y, g, dx, dy, len)
  local h = (len or 4.6) / 2
  local zf = ground.probe(x + dx * h, y + dy * h, g, 1.5, 1.5)
  local zb = ground.probe(x - dx * h, y - dy * h, g, 1.5, 1.5)
  if zf and zb then
    local k = (zf - zb) / (2 * h)
    if math.abs(k) < 0.15 then return vec3(dx, dy, k):normalized(), (zf + zb) / 2 end
  end
  return vec3(dx, dy, 0):normalized(), nil
end

-- Non-forced ahead/oncoming binds must have enough connected road-graph runway so they do not
-- materialize onto dead-end cut stubs and make U-turns.
function M.hasBindRunway(car, cw)
  if not (car and cw and cw.line) then return true end
  local v = config.v
  local need = (cw.opposite ~= nil) and math.max(v.bindRunway_m or 200, v.oncomingRunway_m or 220) or (v.bindRunway_m or 200)
  local ok = navgap.hasRunwayAt(cw, car.s, need)
  return ok
end

function M.finishBind(e)
  local car, cw = e.pendingCar, e.cw
  e.pendingCar = nil
  local veh = world.getObj(e.vid)
  if not veh or not car or car.removed then
    M.park(e)
    if car and M.onBindFailed then M.onBindFailed(car, 'car or vehicle gone') end
    return false, 'car or vehicle gone'
  end
  if not car.promoteForced and not car.bubble and not M.hasBindRunway(car, cw) then
    M.stats.cutBlocked = (M.stats.cutBlocked or 0) + 1
    local heldAt = e.heldAt
    e.state, e.since = 'standby', now()
    if not heldAt or now() - heldAt > 2 then e.heldAt = nil; hold(e) end
    if M.onBindFailed then M.onBindFailed(car, 'dead-end cut') end
    return false, 'dead-end cut'
  end
  M.scrubPoolVehicle(e, veh)
  local t = hptimer and hptimer()
  local x, y, z, dx, dy = e.poseOf(car)
  -- land on the lane centre, heading along the road (a car caught mid lane change landed diagonally between lanes)
  local ds = 0
  if cw and cw.line then
    local lat
    local pl
    local pv = car.promoteForced and world.playerVehicle()
    if pv then
      local pc = world.vehCentre(pv)
      local _, _, pd = world.vehPose(pv)
      pl = { x = pc.x, y = pc.y, dx = pd and pd.x, dy = pd and pd.y, len = world.vehLength(pv), width = world.vehWidth(pv) }
    end
    x, y, dx, dy, lat, ds = M.bindPose(car, cw, pl)
    ds = ds or 0
    car.lat, car.latPrev, car.lcT = lat, lat, nil
  end
  -- road height from the profile, refined by a short ray (never a long ray that can land on an overpass)
  -- a semi: the model car takes the length of the real tractor + trailer, front where the model car's front is
  local lat0 = car.lat
  -- the trailer comes only for a model semi; a forced stand-in for a car is the tractor alone (no trailer pushed
  -- into the cars behind)
  local withTrailer = e.trailer and cw and cw.line and car.variant and car.variant.body == 5
  e.solo = e.trailer and not withTrailer or nil
  local lenBefore = car.len
  if withTrailer then
    car.len = e.len
    local sT = car.s - e.tractorLen / 2
    x, y, z, dx, dy = geo.sample(cw.line, sT, lanefix.map(cw, sT, lat0))
  end
  local zp = cw and ground.at(cw, car.s - car.len / 2 + ds)
  local g = zp and (ground.probe(x, y, zp, 1.5, 1.5) or zp) or world.groundZ(x, y, z + 2) or z
  -- the height the model car was just drawn at (puppets.lua, ground.carZ), so the swap does not jump
  -- (never lower than the road under it: on a grade an older smoothed height put the axles under the road)
  -- issue #64 (player, 0.10: "soft bodies drop about 1 m at spawn"): the drawn height is rate-limited (ground.limit),
  -- so on a downgrade or after a profile correction it can sit up to a metre above the road; a stand-in set down there
  -- fell. At most SWAP_LIFT_MAX_M above the road now: the body lands on its wheels, the model's float is not copied.
  if car.zSmooth and car.zSmoothT and now() - car.zSmoothT < 0.5 and math.abs(car.zSmooth - g) < 1.5 and not withTrailer
    and car.zSmooth >= g then
    g = math.min(car.zSmooth, g + M.SWAP_LIFT_MAX_M)
  end
  -- clear space: never teleport into another real car or the player
  local blocker = M.blockedAt(x, y, dx, dy, withTrailer and e.tractorLen or car.len, car.width or 1.9, e,
    car.promoteForced and config.v.forcedSpacing_m or nil)
  -- (our build) never past the edge of the game's road (the barrier is there)
  if not blocker and M.offRoad(x, y, g, car.width or 1.9) then
    blocker = 'the road edge'
    M.stats.offRoad = (M.stats.offRoad or 0) + 1
  end
  -- a semi: its trailer's box too (contrarian review 2 #11: a real combo longer than the model landed on a player
  -- right behind it)
  if not blocker and withTrailer and e.trailer.len then
    local sR = car.s - e.len + e.trailer.len / 2
    local tx, ty, _, tdx, tdy = geo.sample(cw.line, sR, lanefix.map(cw, sR, lat0))
    blocker = M.blockedAt(tx, ty, tdx, tdy, e.trailer.len, car.width or 2.5, e,
      car.promoteForced and config.v.forcedSpacing_m or nil)
  end
  if blocker then
    M.stats.blocked = M.stats.blocked + 1
    -- the stand-in has not moved yet (a standby car is still held out of sight, a parked one was woken where it
    -- lay): teleport it back only when its hold is old (the player has moved on; M.update also re-holds standby cars
    -- every 0.5 s). 0.8.1-test re-teleported it every frame while the spot stayed blocked (perf-pool run: 85 blocked
    -- binds a second for minutes)
    local heldAt = e.heldAt
    e.state, e.since = 'standby', now()
    if not heldAt or now() - heldAt > 2 then e.heldAt = nil; hold(e) end
    -- (the model keeps its own length: insideHim measures it, contrarian on the round 13 plan #2)
    car.len = lenBefore
    if M.onBindFailed then M.onBindFailed(car, 'blocked by ' .. blocker) end
    return false, 'blocked'
  end
  e.aiOff = nil
  -- 0.9.3 (owner: "Soft body spawn ins up hill often spawn in the ground", I-40): set down pitched to the road (the
  -- ground at both ends of the car), not level: level on a 6 % grade buried the uphill axle ~15 cm
  local dir, zMid = M.roadDir(cw, x, y, g, dx, dy, withTrailer and e.tractorLen or car.len)
  if zMid then g = math.max(g, zMid) end
  local speed = car.v
  -- the body's middle on the model car's middle, not the refnode (0.9.3: soft-body swap-ins moved 0.5-2 m)
  -- (not a semi with its trailer: the hitch is measured from the tractor's refnode)
  if not withTrailer then x, y = M.refCentre(e, veh, x, y, dx, dy) end
  -- lead (config.v.swapLead_s): measured in game, the body showed up ahead of the model car by its speed x ~0.15 s
  -- (kept after a forced slide: it is a correction, without it the body lands ahead of the checked spot, contrarian on
  -- the round 13 code #1)
  local lead = M.swapLead(speed, withTrailer)
  if lead ~= 0 then
    local n = math.sqrt(dx * dx + dy * dy)
    if n > 1e-6 then x, y = x + dx / n * lead, y + dy / n * lead end
  end
  local ok, err = pcall(M.teleVel, veh, vec3(x, y, g), dir, speed, M.clearOf(e, veh))
  if ok and withTrailer then
    -- the trailer behind it, on the same lane at the same speed, then hitched (UNVERIFIED: hwTrafficVE.couple)
    local tr = world.getObj(e.trailer.vid)
    if tr then
      local sR = car.s - e.len + e.trailer.len / 2
      -- known hitch: the trailer's kingpin right on the tractor's fifth wheel (the tractor's position is at sT)
      local fw, kp = e.fifth, e.trailer.kingpin
      if fw and kp then sR = car.s - e.tractorLen / 2 + fw.along - kp.along
      else M.askCouplers(e, veh, tr) end
      local rx, ry, rz, rdx, rdy = geo.sample(cw.line, sR, lanefix.map(cw, sR, lat0))
      local zrp = ground.at(cw, sR)
      local zr = zrp and (ground.probe(rx, ry, zrp, 1.5, 1.5) or zrp) or world.groundZ(rx, ry, rz + 2) or rz
      local clr = M.clearOf(e.trailer, tr)
      if fw and kp and fw.up and kp.up then
        -- the kingpin HITCH_LIFT_M over the fifth wheel (both measured from each vehicle's position), unless that
        -- puts the trailer far from its own resting height (a bad measurement)
        local zk = g + M.clearOf(e, veh) + fw.up - kp.up + M.HITCH_LIFT_M
        if math.abs(zk - (zr + clr)) < 1.0 then zr, clr = zk, 0 end
      end
      local rdir = M.roadDir(cw, rx, ry, zr, rdx, rdy, e.trailer.len)
      ok, err = pcall(M.teleVel, tr, vec3(rx, ry, zr), rdir, speed, clr)
      couple(e, true)
    end
  end
  if not ok then
    M.stats.failed = M.stats.failed + 1
    diag.log('E', 'real', 'teleport failed: %s', tostring(err))
    M.park(e)
    if M.onBindFailed then M.onBindFailed(car, err) end
    return false, err
  end
  -- prime in the same frame: parking brake off, gear, wheels spun up to rolling speed (hwTrafficVE)
  M.prime(veh, speed)
  M.applyLights(e, veh, true)
  e.state, e.car, e.since, e.routeT, e.lastSpeed, e.wreckAiOff = 'bound', car, now(), -1e9, nil, nil
  e.w, e.trafficOn, e.routeKey = nil, nil, nil
  e.tdsOn = tdscompat.equip(e.vid, car) or nil   -- Traffic driver styles' in-car helpers (tdscompat.lua)
  e.bindMs = t and t:stop() or nil
  car.vid = e.vid
  M.stats.binds = M.stats.binds + 1
  -- the look: the model car becomes what the player now sees, so the puppet that comes back later matches it
  local before = car.variant
  local sameBody = before and e.variant and before.body == e.variant.body
  M.stats.matched = M.stats.matched + 1
  M.stats.matchCost = M.stats.matchCost + (e.matchCost or 0)
  if sameBody then M.stats.sameBody = M.stats.sameBody + 1 end
  if not sameBody and car.promoteForced then M.stats.forcedMismatch = M.stats.forcedMismatch + 1 end
  -- a forced stand-in of another kind keeps the model car's own look and length (a 16 m semi never becomes a
  -- stretched sedan); only a same-kind or near match passes its look on
  if e.variant and (e.matchCost or 0) <= config.v.matchMaxCost then
    car.variant = e.variant
  end
  -- the paint: the soft body is recoloured to the puppet's paint in this same frame (no respawn); when that is off
  -- or fails, the model car takes the soft body's colour instead, so the puppet that comes back later matches
  if not M.repaint(e, veh, car) and e.color and e.variant and (e.matchCost or 0) <= config.v.matchMaxCost then
    car.color = e.color
  end
  e.lastCar = car.id
  e.check = { t0 = now(), v = speed, x = x, y = y, dx = dx, dy = dy, frames = 0 }
  M.route(e, cw, true)
  recordSwap({ dir = 'in', vid = e.vid, car = car.id, v = speed, s = car.s, lane = car.lane, ms = e.bindMs, x = x, y = y, z = g,
    wait = now() - (e.t0 or now()), slow = e.t0 and now() - e.t0 > 0.02 or false,
    from = before and before.name, to = e.variant and e.variant.name, cost = e.matchCost, forced = car.promoteForced,
    tier = car.tierBefore, nearCfg = car.nearCfgBefore, nearFree = car.nearFree, cfg = e.config })
  if car.tierBefore == 'near' and car.nearCfgBefore then
    M.stats.nearSwaps = (M.stats.nearSwaps or 0) + 1
    if car.nearCfgBefore == e.config then M.stats.nearSame = (M.stats.nearSame or 0) + 1 end
  end
  if M.onBound then M.onBound(car, e) end
  return true
end

-- Recolour a real vehicle to the model car's paint, body paint slot 1 only (trim in slots 2-3 stays stock):
-- core_vehicle_manager.liveUpdateVehicleColors(vid, veh, slot, paint) changes paint on a live vehicle without a
-- respawn (BeamMP uses it for paint-only edits; UNVERIFIED on 0.40). Skipped when the vehicle already wears it.
-- Returns true when the vehicle now wears the car's paint.
function M.repaint(e, veh, car)
  local p = car.paint
  if not (config.t.recolourSoftBody and p and veh) then return false end
  if e.paint == p then M.stats.repaintSkipped = (M.stats.repaintSkipped or 0) + 1; return true end
  local vm = rawget(_G, 'core_vehicle_manager')
  if not (vm and vm.liveUpdateVehicleColors) then
    if not M.repaintMissingLogged then
      M.repaintMissingLogged = true
      diag.log('W', 'real', 'core_vehicle_manager.liveUpdateVehicleColors missing: soft bodies keep their own paint')
    end
    return false
  end
  local t = rawget(_G, 'hptimer') and hptimer()
  local ok, err = pcall(vm.liveUpdateVehicleColors, e.vid, veh, 1, paints.forGame(p))
  local ms = t and t:stop() or nil
  if not ok then
    M.stats.repaintFailed = (M.stats.repaintFailed or 0) + 1
    diag.log('W', 'real', 'repaint of %s failed: %s', tostring(e.vid), tostring(err))
    return false
  end
  e.paint = p
  e.color = paints.rgb(p)
  M.stats.repaints = (M.stats.repaints or 0) + 1
  if ms then
    M.stats.repaintMs = (M.stats.repaintMs or 0) + ms
    M.stats.repaintMaxMs = math.max(M.stats.repaintMaxMs or 0, ms)
  end
  return true
end

-- demote: the model car takes over from the vehicle's current state (already pinned), the vehicle parks
M.LEAN_M = 0.6
M.PULL_MS = 2.5
M.STALL_REPLAN_S, M.STALL_GIVEUP_S, M.STALL_WRECK_M = 6, 15, 40
M.REAL_T, M.REAL_S0_M = 1.4, 2.5
M.HARD_A = -3
M.STUCK_DEG = 60
M.STUCK_S = 4
function M.unbind(car)
  local e = car.vid and M.byVid[car.vid]
  if not e then return end
  local veh = world.getObj(e.vid)
  local p = veh and veh:getPosition()
  recordSwap({ dir = 'out', vid = e.vid, car = car.id, v = car.v, s = car.s, lane = car.lane, resident = now() - e.since,
    x = p and p.x, y = p and p.y, z = p and p.z })
  M.park(e)
  M.stats.releases = M.stats.releases + 1
  car.vid, car.wrecked = nil, nil
end

-- ------------------------------------------------------------------ routes and speed
local function mapNodes()
  local ok, m = pcall(function() return map.getMap() end)
  return ok and m and m.nodes and m or nil
end

-- the node of edge (n1, n2) that is farther along our line
local function aheadNode(m, line, n1, n2, sHint)
  local a, b = m.nodes[n1], m.nodes[n2]
  if not a or not b then return n1 or n2 end
  local sa = geo.project(line, a.pos.x, a.pos.y, sHint, 400)
  local sb = geo.project(line, b.pos.x, b.pos.y, sHint, 400)
  if (sa or 0) >= (sb or 0) then return n1 end
  return n2
end

M.ROUTE_LEVEL_M = 4        -- a route node this far above or below the car / the last node taken is another road
M.ROUTE_GRADE = 0.02       -- ... plus this per metre along, for where our height profile's shape is off too,
M.ROUTE_SHAPE_MAX_M = 2    -- ... up to this much (a deck 8-9 m above stays out however far along it is)
M.ROUTE_CARZ_M = 3         -- a car this far above or below our profile is not used as the height reference
M.ROUTE_EXTEND_M = 100      -- a new plan is sent only when it reaches this much farther than the one being driven
function M.route(e, cw, force)
  if config.t.freezeRoutes and not force then return end
  local car = e.car
  local veh = world.getObj(e.vid)
  if not veh or not car then return end
  local t = now()
  -- re-plan only when the path is running out (350 m left of 750 m): every new plan restarts the AI's path logic
  if not force and (t - e.routeT < 3 or (e.wpEnd and car.s < e.wpEnd - 400)) then return end
  local m = mapNodes()
  if not m then e.routeErr = 'no road graph'; return end
  local wps, last = {}, nil
  local firstS, lastS
  local wpPos = {}
  -- waypoints every 150 m on the carriageway centreline. A node is used only if it lies on our carriageway (within
  -- the road width of the line, near the sampled distance): v1 sometimes picked a ramp or the other carriageway,
  -- and the AI then crossed lanes to reach it (seen as weaving).
  local halfW = (micro.lanesSmooth(cw, car.s) * config.v.laneWidth_m) / 2 + 2.5
  -- no waypoint at or past a gap in the game's road graph (navgap.lua): the AI would be sent round by another road.
  -- tiers.lua hands a car to the model before it reaches one.
  local gapS = navgap.first(cw, car.s, car.s + 760)
  e.gapAhead = gapS
  -- (#116 follow-up, Station68 I-40 EB: our height profile there sat 2-6 m off the game's graph, so the 'other level'
  -- test refused same-road nodes, the route kept 150-300 m chords and cars cut the curves off the road.) Heights are
  -- judged against the car itself, then against the last node taken, with room for a grade (ROUTE_GRADE) on the way:
  -- a road above or below ours stays out, a road whose height we have wrong does not.
  -- (A car more than ROUTE_CARZ_M off our profile is not a height to judge by: Station68 had cars falling through the
  -- world right after a bind, and every node was refused against them.)
  local refZ, refS = nil, car.s
  pcall(function() local p = veh:getPosition(); refZ = p and p.z end)
  local zHere = ground.at(cw, car.s) or select(3, geo.sample(cw.line, car.s, 0))
  if refZ and zHere and math.abs(refZ - zHere) > M.ROUTE_CARZ_M then refZ = nil end
  M.badWhy = {}                                     -- the last plan's refusals (the debug window and 'turn' events)
  for _, d in ipairs({ 150, 300, 450, 600, 750 }) do
    local s = math.min(cw.line.length - 5, car.s + d)
    if gapS and s > gapS - 20 then break end
    local x, y, z = geo.sample(cw.line, s, 0)
    local zRoad = ground.at(cw, s) or z
    local ok, n1, n2 = pcall(map.findClosestRoad, vec3(x, y, zRoad + 1))
    if ok and n1 and n2 then
      local n = aheadNode(m, cw.line, n1, n2, s)
      local node = m.nodes[n]
      local good, why = false, 'no node'
      if node and node.pos then
        local ns, nlat = geo.project(cw.line, node.pos.x, node.pos.y, s, 200)
        good = ns and math.abs(nlat) <= halfW and math.abs(ns - s) < 120 and ns > car.s + 30
        why = 'off our road'
        -- a crossing road on an overpass lies right above our line in plan view: v1 took its nodes, and the AI
        -- turned 90 degrees to reach them. Reject nodes at another height and edges not running along our road.
        if good then
          -- expected: the reference height moved by our profile's own rise between the two points (its shape is
          -- right where its level is off), with a little slack per metre for the shape too
          local zRefRoad = ground.at(cw, refS)
          local zExp = refZ and zRefRoad and (refZ + (zRoad - zRefRoad)) or refZ or zRoad
          local allow = M.ROUTE_LEVEL_M + math.min(M.ROUTE_SHAPE_MAX_M, M.ROUTE_GRADE * math.abs(s - refS))
          if math.abs(node.pos.z - zExp) > allow then good, why = false, 'other level' end
        end
        local a, b = m.nodes[n1], m.nodes[n2]
        if good and a and b and a.pos and b.pos then
          local ex, ey = b.pos.x - a.pos.x, b.pos.y - a.pos.y
          local el = math.sqrt(ex * ex + ey * ey)
          local _, _, _, dx, dy = geo.sample(cw.line, s, 0)
          if el > 1 and math.abs((ex * dx + ey * dy) / el) < 0.85 then good, why = false, 'crossing road' end
          if good then
            local edge = (a.links and a.links[n2]) or (b.links and b.links[n1])
            local remain = cw.line.length - s
            if edge and remain > 80 then
              local inNode = edge.inNode and m.nodes[edge.inNode] or a
              local outNode = (edge.outNode and m.nodes[edge.outNode]) or (edge.inNode == n1 and b or a)
              if inNode and outNode and inNode.pos and outNode.pos then
                local alongOut = ((outNode.pos.x - inNode.pos.x) * dx + (outNode.pos.y - inNode.pos.y) * dy) >= 0
                if not navgap.hasConnectedRunway(m.nodes, edge, x, y, alongOut, math.min(120, remain)) then
                  good, why = false, 'dead-end cut'
                end
              end
            end
          end
        end
      end
      if not good then
        M.stats.badNodes = M.stats.badNodes + 1
        M.badWhy[why] = (M.badWhy[why] or 0) + 1
      elseif n ~= last then
        wps[#wps + 1] = n; last = n; firstS = firstS or s; lastS = s
        refZ, refS = m.nodes[n].pos.z, s
        local np = m.nodes[n].pos
        wpPos[#wpPos + 1] = { math.floor(np.x), math.floor(np.y), math.floor(np.z), math.floor(s) }
      end
    end
  end
  if #wps == 0 then e.routeErr = 'no road under the corridor ahead'; return end
  local key = table.concat(wps, '|')
  e.routeT = t
  if key == e.routeKey and not force then return end
  -- (#116 follow-up, owner 2026-12-06: "the pathing seems to work for a second then it loses it, drives straight,
  -- then course corrects"): near the end of the game's road graph (~450 m round the player) the points past it are
  -- refused, so every 3 s the plan came out shorter, 5 -> 3 -> 1 nodes, all toward the same end, and each one was sent:
  -- every new path makes the AI drop its line and plan again. A plan that reaches no farther than the one it is
  -- driving is not sent (a forced one still is: bind, lane change, stall)
  if not force and e.routeKey and e.wpEnd and lastS and lastS <= e.wpEnd + M.ROUTE_EXTEND_M then
    M.stats.routeKept = (M.stats.routeKept or 0) + 1
    return
  end
  e.routeKey, e.wpS, e.wpEnd, e.routeErr = key, firstS, lastS, nil
  e.wpPos = wpPos
  local names = {}
  for i, n in ipairs(wps) do names[i] = string.format('%q', n) end
  local v0 = micro.desiredV(cw, car.s, car.v0f)             -- (our build: the limit + at most overMax_kmh)
  local mode = config.t.realDrive or 'traffic'
  e.driveMode = mode
  local aggr = tdscompat.aggression(car) or config.v.aiAggression   -- (its driver's, with Traffic driver styles on)
  if mode == 'traffic' then
    -- the game's own traffic driving: lane keeping and lane changes; no route of ours
    if e.trafficOn then return end
    e.trafficOn = true
    veh:queueLuaCommand(string.format('ai.setMode("traffic"); ai.driveInLane("on"); ai.setAvoidCars("on"); '
      .. 'ai.setAggression(%.2f); ai.setSpeedMode("limit"); ai.setSpeed(%.2f)', aggr, v0))
  else
    e.trafficOn = nil
    -- through hwTrafficVE.drivePath when it is loaded: it keeps the arguments and sends them again when the game's
    -- road graph reloads (onNavgraphReloaded above)
    veh:queueLuaCommand(string.format(
      'local a = {wpTargetList = {%s}, driveInLane = "on", avoidCars = "%s", routeSpeed = %.2f, '
        .. 'routeSpeedMode = "limit", aggression = %.2f}; '
        .. 'if hwTrafficVE and hwTrafficVE.drivePath then hwTrafficVE.drivePath(a) else ai.driveUsingPath(a) end',
      table.concat(names, ','), mode == 'pathNoAvoid' and 'off' or 'on', v0, aggr))
  end
  M.stats.routeCalls = M.stats.routeCalls + 1
  diag.event('route', { vid = e.vid, wps = wps, v0 = v0 })
end

-- Lane wander meter (real cars weaving, 0.4): distance from the nearest lane centre, lane changes per minute, and
-- "wander" episodes (off centre by more than wanderLimit_m for wanderTime_s). Shown in the Tiers tab, logged as
-- 'wander' events with the drive mode, speed and the AI's route state, so a log shows when and how cars weave.
function M.wander(e, cw, car, s, lat)
  local v = config.v
  local t = now()
  local w = e.w
  if not w then w = { lc = {}, maxErr = 0, episodes = 0, since = t }; e.w = w end
  local lane = math.max(0, car.lane or 0)
  local err = lat - micro.laneLat(cw, lane, s)
  w.err = err
  w.maxErr = math.max(w.maxErr * 0.995, math.abs(err))       -- decaying max (about 3 s at 60 fps)
  if w.lane and car.lane ~= w.lane then
    w.lc[#w.lc + 1] = t
    diag.event('realLane', { vid = e.vid, from = w.lane, to = car.lane, s = s, mode = e.driveMode, v = car.v })
  end
  w.lane = car.lane
  while w.lc[1] and t - w.lc[1] > 60 do table.remove(w.lc, 1) end
  if math.abs(err) > v.wanderLimit_m then
    w.offSince = w.offSince or t
    if not w.inEpisode and t - w.offSince > v.wanderTime_s then
      w.inEpisode = true
      w.episodes = w.episodes + 1
      M.stats.wander = (M.stats.wander or 0) + 1
      diag.event('wander', { vid = e.vid, err = err, lane = car.lane, s = s, v = car.v, mode = e.driveMode,
        sinceBind = t - e.since, route = e.routeErr or 'ok' })
    end
  else
    w.offSince, w.inEpisode = nil, nil
  end
end

-- per frame for bound cars: pin the model car to the vehicle, steer speed, refresh the route
-- ms = micro state of the car's carriageway
-- a point the player's camera sees (within RESCUE_SEEN_M, in front of it or within 8 m)
function M.inView(c)
  local cam = world.camera()
  local ex, ey, ez = c.x - cam.x, c.y - cam.y, c.z - cam.z
  local d = math.sqrt(ex * ex + ey * ey + ez * ez)
  return d < M.RESCUE_SEEN_M and (cam.fx == nil or d < 8 or
    (ex * cam.fx + ey * cam.fy + ez * (cam.fz or 0)) / d > (cam.cosHalfFov or 0.5) - 0.15)
end

-- Camera-cone FOV + 85 m surround bubble + 2.5 s camera-glance grace sight shield for bound cars.
function M.sightShielded(e, c, tNow)
  tNow = tNow or now()
  local v = config.v
  local cam = world.camera()
  local ex, ey, ez = c.x - cam.x, c.y - cam.y, c.z - cam.z
  local d = math.sqrt(ex * ex + ey * ey + ez * ez)
  local inBubble = d <= (v.sightBubble_m or 85)
  local inCone = d <= (v.sightMaxDist_m or 450) and (cam.fx == nil or d < 1e-3 or
    (ex * cam.fx + ey * cam.fy + ez * (cam.fz or 0)) / d > (cam.cosHalfFov or 0.5) - 0.15)
  if inBubble or inCone then
    if e then e.sightAt = tNow end
    return true
  end
  if e and e.sightAt and (tNow - e.sightAt) < (v.sightGrace_s or 2.5) then
    return true
  end
  return false
end

-- a stalled soft body (vehicle centre c): 'show' (hand back), 'keep', or 'hide' (hand back hidden); never hidden while
-- he sees it, it would vanish in front of him (contrarian on the round 5 code #3)
function M.stallMode(car, c, stalledFor)
  local mode = M.canHandBack and M.canHandBack(car, stalledFor) or 'show'
  -- (in view only up to stallSeenForce_s: a car against him is nearly always in view, contrarian on the round 6 code #2)
  if mode == 'hide' and M.inView(c) and stalledFor <= config.v.stallSeenForce_s then return 'keep' end
  return mode
end

function M.updateBound(e, ms, by, steerNow)
  local car = e.car
  local veh = world.getObj(e.vid)
  if not veh then e.state = 'lost'; M.stats.lost = M.stats.lost + 1; return false end
  local cw = ms.cw
  local c = world.vehCentre(veh)
  local vel = veh:getVelocity()
  car.wx, car.wy = c.x, c.y
  -- a wreck's AI goes off once it has slowed down (switched off at speed it would coast on uncontrolled)
  if car.wrecked and not e.wreckAiOff and vel.x * vel.x + vel.y * vel.y < 9 then
    veh:queueLuaCommand('ai.setMode("disabled")')
    e.wreckAiOff = true
  end
  -- a crashed car (owner 2026-12-03: crashed-into cars stay soft bodies until he leaves; tiers.keepWreck): from now
  -- on it is left where it lies, AI off, no rescue teleport, no re-routing
  -- (not in the first 1.5 s after the bind: map.objects may still carry the pool car's old damage)
  if not car.wrecked and now() - (e.since or 0) > 1.5 then
    local o = rawget(_G, 'map') and map.objects and map.objects[e.vid]
    local dmg = o and tonumber(o.damage)
    if dmg and dmg > config.v.wreckDamage then
      car.wrecked = now()
      e.check = nil
      M.stats.wrecks = (M.stats.wrecks or 0) + 1
      diag.log('I', 'real', 'car %d is a wreck (damage %.0f): kept as a soft body until the player leaves', e.vid, dmg)
      -- 2026-12-04 overnight runs: wrecks 17-38 m from the player, cause unknown. What it hit: the nearest physics
      -- vehicle now (another soft body or the player), its gap and closing speed, and this car's lane state
      local hit, hd, hv = nil, 1e9, 0
      local function near(id, veh2)
        if not veh2 then return end
        local c2 = world.vehCentre(veh2)
        local d = math.sqrt((c2.x - c.x) ^ 2 + (c2.y - c.y) ^ 2)
        if d < hd then
          local v2 = veh2:getVelocity()
          hit, hd = id, d
          hv = math.sqrt((v2.x - vel.x) ^ 2 + (v2.y - vel.y) ^ 2)
        end
      end
      for _, o2 in ipairs(M.pool) do
        if o2 ~= e and o2.state == 'bound' then near(o2.vid, world.getObj(o2.vid)) end
      end
      local pv = world.playerVehicle()
      if pv then near('player', pv) end
      local s0, lat0 = geo.project(cw.line, c.x, c.y, car.s - car.len / 2, 120)
      diag.event('wreck', { vid = e.vid, damage = dmg, x = c.x, y = c.y, v = car.v, hit = hit, hitD = hd, hitDv = hv,
        lane = car.lane, lcT = car.lcT, lat = lat0 and (lanefix.unmap(cw, s0, lat0)), laneLat = s0 and car.lane and
        micro.laneLat(cw, math.max(0, car.lane), s0), s = s0, sinceBind = now() - (e.since or 0) })
    end
  end
  local s, lat = geo.project(cw.line, c.x, c.y, car.s - car.len / 2, 120)
  if not s then return true end
  lat = lanefix.unmap(cw, s, lat)
  local _, _, _, dx, dy = geo.sample(cw.line, s, 0)
  local vAlong = vel.x * dx + vel.y * dy
  micro.pin(ms, car, s + car.len / 2, lat, vAlong, 0)
  M.wander(e, cw, car, s, lat)
  -- sharp turn: heading more than turnLimit_deg off the road (Aidan: some cars turn 90 degrees). Log the car, place
  -- and its route nodes, then re-plan the route once a second while it lasts.
  local hd = veh:getDirectionVector()
  local hn = math.sqrt(hd.x * hd.x + hd.y * hd.y)
  if hn > 0.1 and not e.check and car.v > 3 and not car.wrecked then
    local cosA = (hd.x * dx + hd.y * dy) / hn
    local ang = math.deg(math.acos(math.max(-1, math.min(1, cosA))))
    if ang > config.v.turnLimit_deg then
      local t = now()
      if not e.turnFirst or t - (e.turnAt or -1e9) > 3 then e.turnFirst = t end
      if not e.turnAt or t - e.turnAt > 1.0 then
        e.turnAt = t
        e.turns = (e.turns or 0) + 1
        M.stats.turns = (M.stats.turns or 0) + 1
        -- 2026-12-04 drive: 53 warnings in 5 min, a car stuck sideways repeated it every second for 20 s. Logged when
        -- it starts and then every 10 s; the route is still planned again every second
        if t - e.turnFirst < 0.5 or t - (e.turnLogAt or -1e9) > 10 then
          e.turnLogAt = t
          local okN, n1, n2 = pcall(map.findClosestRoad, veh:getPosition())
          diag.log('W', 'real', 'car %d turned %.0f deg off the road at s %.0f (lane %s, %.0f km/h, mode %s, for %.1f s)', e.vid,
            ang, s, tostring(car.lane), car.v * 3.6, tostring(e.driveMode), t - e.turnFirst)
          diag.event('turn', { vid = e.vid, deg = ang, s = s, lat = lat, x = c.x, y = c.y, z = c.z, v = car.v,
            mode = e.driveMode, sinceBind = t - e.since, wps = e.routeKey, wpPos = e.wpPos, dur = t - e.turnFirst,
            nearRoad = okN and { tostring(n1), tostring(n2) } or nil, badWhy = M.badWhy })
        end
        e.routeKey = nil
        M.route(e, cw, true)
        -- across the road for STUCK_S (spun, stuck sideways, I-80 UT car 22292 for 20 s): handled as a wreck, so the
        -- lanes it covers are blocked for the model and it is not handed back to a model car in the middle of the road
        if ang > M.STUCK_DEG and t - e.turnFirst > M.STUCK_S then
          car.wrecked = t
          M.stats.stuckWrecks = (M.stats.stuckWrecks or 0) + 1
          diag.log('I', 'real', 'car %d stuck %.0f deg across the road for %.1f s: handled as a wreck', e.vid, ang, t - e.turnFirst)
          diag.event('wreck', { vid = e.vid, stuck = true, deg = ang, x = c.x, y = c.y, v = car.v })
        end
      end
    end
  end
  -- swap settle check (first 2 s): speed and lateral error vs the intended pose
  local ck = e.check
  if ck then
    ck.frames = ck.frames + 1
    local hdx, hdy = veh:getDirectionVector().x, veh:getDirectionVector().y
    local headErr = math.deg(math.acos(math.max(-1, math.min(1, (hdx * ck.dx + hdy * ck.dy) / math.max(1e-6, math.sqrt(hdx * hdx + hdy * hdy))))))
    ck.maxHeadErr = math.max(ck.maxHeadErr or 0, headErr)
    -- swap yaw guard (0.4.1): a car that slews more than swapYawLimit_deg off the road in its first 2 s (Aidan's
    -- video: cars swung round 90 degrees right after the swap) is put back on its lane centre, heading along the
    -- road at the model speed, and primed again. At most swapYawRetries times; then it goes back to a puppet.
    local roadErr = math.deg(math.acos(math.max(-1, math.min(1, (hdx * dx + hdy * dy) / math.max(1e-6, math.sqrt(hdx * hdx + hdy * hdy))))))
    -- 0.8.2 (owner: cars "randomly teleport back to their path, very jarring"): the rescue teleport is done only
    -- where the player cannot see it. In view (within RESCUE_SEEN_M and inside the camera's field of view) the car
    -- keeps driving and its route is planned again (the AI steers back); one that stays off the road is handed back
    -- to the model by the usual demotion once it is out of view.
    -- 2026-12-03 harness logs: "slewed 178 deg ... 0.04-0.10 s after the swap", the same angle for every car of a run
    -- (149 deg in another): the heading read in the first frames after the teleport is still the parked one, not a
    -- slew. Those cars were teleported a second time for nothing. Judged from 0.15 s on (a real slew takes longer).
    -- i405-reload 2026-12-03: after a level reload the parked heading (149 deg, every car) was still read 0.16-0.60 s
    -- after the teleport. A stale reading stays exactly the parked one; a real slew turns. So it is judged once the
    -- heading has moved from its first reading (more than 2 deg), or after 1 s whatever it reads.
    if not ck.h0x then ck.h0x, ck.h0y = hdx, hdy end
    local hn0 = math.sqrt((hdx * hdx + hdy * hdy) * (ck.h0x * ck.h0x + ck.h0y * ck.h0y))
    local turned = (hdx * ck.h0x + hdy * ck.h0y) / math.max(1e-6, hn0) < math.cos(math.rad(2))
    local settled = ck.frames > 3 and now() - ck.t0 > 0.15 and (turned or now() - ck.t0 > 1.0)
    local seen = false
    if roadErr > config.v.swapYawLimit_deg and settled then
      seen = M.sightShielded(e, c)
      if seen and (not ck.seenT or now() - ck.seenT > 1) then
        ck.seenT = now()
        M.stats.rescueSkipped = (M.stats.rescueSkipped or 0) + 1
        e.routeKey = nil
        M.route(e, cw, true)
      end
    end
    -- never handed back nor teleported while the player touches it or is about to (contrarian on the round 3 code
    -- #1: the rescue teleport ran instead, again and again): judged again a moment later
    -- (kept like that for at most stallForce_s, then handed back hidden: contrarian on the round 4 code #7)
    -- (5 deg under the limit: a car rocking round it, pinned against him, reset it every frame and was kept for good:
    -- contrarian on the round 7 code #4)
    -- (or under the limit for over 1 s: contrarian on the round 8 code #4)
    if roadErr > config.v.swapYawLimit_deg then ck.overT = now() end
    if roadErr <= config.v.swapYawLimit_deg - 5 or ck.overT and now() - ck.overT > 1 then ck.keptSince = nil end
    if roadErr > config.v.swapYawLimit_deg and settled and not seen and M.canHandBack then
      ck.keptSince = ck.keptSince or now()
      local mode = M.canHandBack(car, now() - ck.keptSince)
      if mode ~= 'keep' then ck.keptSince = nil end
      if mode == 'keep' then
        ck.t0 = now()
        return false
      elseif mode == 'hide' then
        e.check = nil
        if M.onSwapFailed then M.onSwapFailed(car, e, 'swap yaw', true) end
        return true
      end
    end
    if roadErr > config.v.swapYawLimit_deg and settled and not seen then
      ck.rescues = (ck.rescues or 0) + 1
      M.stats.swapYaw = (M.stats.swapYaw or 0) + 1
      diag.log('W', 'real', 'car %d slewed %.0f deg off the road %.2f s after the swap (rescue %d)', e.vid, roadErr,
        now() - ck.t0, ck.rescues)
      diag.event('swapYaw', { vid = e.vid, deg = roadErr, t = now() - ck.t0, s = s, lat = lat, v = car.v,
        rescue = ck.rescues })
      if ck.rescues > config.v.swapYawRetries then
        e.check = nil
        if M.onSwapFailed then M.onSwapFailed(car, e) end
        return true
      end
      local laneLat = micro.laneLat(cw, math.max(0, car.lane or 0), s)
      local x, y, _, tdx, tdy = geo.sample(cw.line, s, lanefix.map(cw, s, laneLat))
      local zp = ground.at(cw, s)
      local g = zp and (ground.probe(x, y, zp, 1.5, 1.5) or zp) or c.z
      local okT = pcall(M.teleVel, veh, vec3(x, y, g), vec3(tdx, tdy, 0):normalized(), car.v, M.clearOf(e, veh))
      if okT then
        M.prime(veh, car.v)
        ck.dx, ck.dy, ck.t0, ck.settled, ck.frames = tdx, tdy, now(), nil, 0
        ck.h0x, ck.h0y, ck.keptSince = nil, nil, nil
        e.routeKey = nil
        M.route(e, cw, true)
      end
    end
    if not ck.settled and math.abs(vAlong - ck.v) < 0.7 then ck.settled = now() - ck.t0 end
    if now() - ck.t0 > 2 then
      local rec = M.swaps[#M.swaps]
      if rec and rec.vid == e.vid and rec.dir == 'in' then
        rec.settle_s, rec.maxHeadErrDeg, rec.spun = ck.settled, ck.maxHeadErr, (ck.maxHeadErr or 0) > 30
      end
      e.check = nil
    end
  end
  if steerNow and not car.wrecked then
    -- speed cap from our car-following (the AI does not see puppets): IDM 1 s ahead
    -- the game AI brakes to a lower speed limit more gently than the model's IDM asks: a soft body keeps a longer
    -- gap than its model car would (REAL_T time gap factor, REAL_S0_M more standstill gap), so a sudden stop ahead
    -- is not a bump (overnight runs 2026-12-04: same-lane rear-ends in queues at 1-2 m/s, damage 4000-9000)
    local T0, s00 = car.T, car.s0
    if T0 and s00 then car.T, car.s0 = T0 * M.REAL_T, s00 + M.REAL_S0_M end
    local a = micro.accIn(ms, car, car.lane, car.s, car.v, by)
    -- overnight runs 2026-12-04: soft bodies rear-ended each other in queues (shoulder-jam: 5 wrecks, the car hit
    -- 4 m away at 1 m/s), lane 0 cars 0.4-1 m right of their lane line. A car that far over also brakes for the car
    -- ahead in the lane it leans into (the game AI drives the painted lane, our model counts it in one lane only)
    local lean = car.lane and car.lane >= 0 and (lat - micro.laneLat(cw, car.lane, s)) or 0
    if math.abs(lean) > M.LEAN_M then
      local nl = car.lane + (lean > 0 and -1 or 1)            -- lanes count from the right: lat grows to the right
      if nl >= 0 and by[nl] then a = math.min(a, micro.accIn(ms, car, nl, car.s, car.v, by)) end
    end
    if T0 and s00 then car.T, car.s0 = T0, s00 end
    local v0 = micro.desiredV(cw, car.s, car.v0f)
    -- 2026-12-03 (stall-i405 runs 20261203_132929 / _135242: a car stood at 0 km/h for minutes on an empty road and
    -- the queue behind it with it): from a stop, v + a * 1 s is 0.5-0.8 m/s, a limit the game AI does not pull away
    -- at, and the 0.5 m/s dead-band never sent a higher one. Below 3 m/s the target looks 3 s ahead (IDM a is
    -- already negative when the gap is short), and a stopped car that should go gets its target again every 2 s.
    local horizon = (a > 0 and car.v < 3) and 3.0 or 1.0
    local target = math.max(0, math.min(v0, car.v + a * horizon))
    -- stall-i405 2026-12-04: a queue head asked 0.9 m/s (a = 0.3) and the game AI never pulled away at it. From a
    -- stop with room to go (a > 0.5) the limit is at least PULL_MS; the longer soft-body gap (REAL_S0_M) is the margin
    if a > 0.5 and car.v < M.PULL_MS then target = math.max(target, math.min(v0, M.PULL_MS)) end
    -- long-i405 / stall-i405 2026-12-04: still soft-body rear-ends in queues (closing 1-3 m/s, 5 m apart). The game
    -- AI eases down to a lower limit; when the model brakes hard (a < HARD_A) the limit is 0, the AI's own full stop
    if a < M.HARD_A then target = 0 end
    local t = now()
    local stuck = target > 0.5 and math.abs(vAlong) < 0.3 and t - (e.lastSpeedT or -1e9) > 2
    -- 2026-12-04 drive: soft bodies looked ~14 km/h slower than the drawn cars. Every 5 s per car: the speed asked and
    -- the speed driven, when the car should be cruising (no IDM braking)
    if a > -0.2 and target > 12 and t - (e.speedLogT or -1e9) > 5 then
      e.speedLogT = t
      diag.event('realSpeed', { vid = e.vid, ask = target, v = vAlong, v0 = v0, model = car.v })
    end
    if not e.lastSpeed or math.abs(target - e.lastSpeed) > 0.5 or stuck then
      veh:queueLuaCommand(string.format('ai.setSpeedMode("limit"); ai.setSpeed(%.2f)', target))
      e.lastSpeed, e.lastSpeedT = target, t
      M.stats.speedCalls = M.stats.speedCalls + 1
    end
    -- overnight 2026-12-04 (long-i405, stall-i405): after a crash near the player, soft bodies with a clear lane
    -- ahead (speed asked 3-6 m/s) stood still for 20 minutes, and every car behind them with them; being near the
    -- stopped player, none was ever handed back. A car that should go but has not moved for STALL_REPLAN_S gets its
    -- route planned afresh; still standing after STALL_GIVEUP_S it goes back to the model, which moves it
    -- (not a car held up by a wreck: stall-i405 2026-12-04, a pile-up across all lanes; those wait like the player)
    local wreckAhead = false
    if target > 1 and math.abs(vAlong) < 0.3 then
      for _, o in ipairs(M.pool) do
        if o ~= e and o.state == 'bound' and o.car and o.car.wrecked and o.car.cwId == car.cwId
          and o.car.s > car.s and o.car.s - car.s < M.STALL_WRECK_M then wreckAhead = true; break end
      end
    end
    if target > 1 and math.abs(vAlong) < 0.3 and not wreckAhead then
      e.stallSince = e.stallSince or t
      if t - e.stallSince > M.STALL_REPLAN_S and not e.stallReplanned then
        e.stallReplanned = true
        e.routeKey = nil
        M.route(e, cw, true)
      elseif t - e.stallSince > M.STALL_GIVEUP_S and M.onSwapFailed
        and M.stallMode(car, c, t - e.stallSince) ~= 'keep' then
        local hide = M.stallMode(car, c, t - e.stallSince) == 'hide'
        M.stats.stalls = (M.stats.stalls or 0) + 1
        diag.log('W', 'real', 'car %d stood %.0f s with %.1f m/s asked: handed back to the model', e.vid,
          t - e.stallSince, target)
        diag.event('stall', { vid = e.vid, car = car.id, s = s, lane = car.lane, ask = target, dur = t - e.stallSince })
        e.stallSince, e.stallReplanned = nil, nil
        M.onSwapFailed(car, e, 'stalled', hide)
        return true
      end
    else
      e.stallSince, e.stallReplanned = nil, nil
    end
    if e.reRouteAt and now() >= e.reRouteAt then
      e.reRouteAt = nil
      M.stats.reloadRoutes = (M.stats.reloadRoutes or 0) + 1
      M.route(e, cw, true)
    end
    M.route(e, cw, false)
  end
  return true
end

-- 2026-12-03 (drive-i5-am: a wreck lying across the road was in one lane of the model; cars in the next lanes were
-- swapped in at 22 m/s just behind it and drove into it, 4 more wrecks in 8 s): a wreck blocks every lane its body
-- covers (micro blocks, tagged with its vid): model cars stop or change lane before it, soft bodies get it in their
-- speed cap. Rebuilt every steer update from where the wreck lies now; gone with the wreck.
local WRECK_INTRUDE_M = 0.3      -- a lane counts as blocked when the body reaches this far into it

local function clearWreckBlocks(ms)
  local keep = {}
  for _, b in ipairs(ms.blocks) do if not b.wreck then keep[#keep + 1] = b end end
  ms.blocks = keep
end

-- the lanes (and s range) the vehicle's footprint covers on carriageway cw
function M.footprintLanes(cw, x, y, hx, hy, len, width, hint)
  local hn = math.sqrt(hx * hx + hy * hy)
  if hn < 1e-6 then hx, hy, hn = 1, 0, 1 end
  hx, hy = hx / hn, hy / hn
  local sx, sy = -hy, hx
  local w = config.v.laneWidth_m
  local s0, s1, u0, u1
  for _, k in ipairs({ { 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 } }) do
    local px = x + hx * len / 2 * k[1] + sx * width / 2 * k[2]
    local py = y + hy * len / 2 * k[1] + sy * width / 2 * k[2]
    local s, lat = geo.project(cw.line, px, py, hint, 120)
    if not s then return nil end
    lat = lanefix.unmap(cw, s, lat)                 -- the drawn (game) lanes into ours
    local ns = micro.lanesSmooth(cw, s)
    local u = (ns - 1) / 2 - lat / w
    s0, s1 = math.min(s0 or s, s), math.max(s1 or s, s)
    u0, u1 = math.min(u0 or u, u), math.max(u1 or u, u)
  end
  local n = cw.cells.lanes[math.max(1, math.min(cw.cells.n, math.floor(((s0 + s1) / 2) / cw.cells.len) + 1))]
  local m = WRECK_INTRUDE_M / w
  local lanes = {}
  for k = 0, n - 1 do
    if u1 > k - 0.5 + m and u0 < k + 0.5 - m then lanes[#lanes + 1] = k end
  end
  return lanes, s0, s1
end

function M.wreckBlocks(msOf)
  local touched = {}
  for _, e in ipairs(M.pool) do
    local car = e.car
    if e.state == 'bound' and car and car.wrecked and not car.removed then
      local ms = msOf(car)
      local veh = ms and world.getObj(e.vid)
      if veh then
        if not touched[ms] then touched[ms] = true; clearWreckBlocks(ms) end
        local c = world.vehCentre(veh)
        local hd = veh:getDirectionVector()
        local lanes, s0, s1 = M.footprintLanes(ms.cw, c.x, c.y, hd.x, hd.y, car.len or 4.6, car.width or 1.9, car.s)
        for _, lane in ipairs(lanes or {}) do
          ms.blocks[#ms.blocks + 1] = { lane = lane, s0 = s0 - 1, s1 = s1 + 1, wreck = e.vid }
        end
      end
    end
  end
  for ms in pairs(M.wreckMs or {}) do if not touched[ms] then clearWreckBlocks(ms) end end
  M.wreckMs = touched
end

-- Parked cars must stay parked: if anything (the game's traffic or vehicle pooling) switched one back on or moved
-- it, park it again. Traffic cars the game spawned after the takeover are taken over too. Every 1 s.
local function watchdog(t)
  if t - (M.watchT or -1e9) < 1.0 then return end
  M.watchT = t
  for _, e in ipairs(M.pool) do
    if e.state == 'parked' then
      local veh = world.getObj(e.vid)
      if veh then
        local okA, active = pcall(function() return veh:getActive() end)
        local p = veh:getPosition()
        -- v0.4 compared against the graveyard spot it asked for, but an inactive car may not take that teleport,
        -- so three cars were "moved" and re-parked every second (Aidan's beamng.log). Now the reference is where
        -- the car actually sits half a second after parking.
        if not e.parkPos and t - (e.since or t) > 0.5 then e.parkPos = vec3(p.x, p.y, p.z) end
        local moved = e.parkPos and ((p.x - e.parkPos.x) ^ 2 + (p.y - e.parkPos.y) ^ 2) > 50 * 50
        if (okA and active) or moved then
          M.stats.reparked = M.stats.reparked + 1
          diag.log('W', 'real', 'parked car %d was %s by the game; parked it again', e.vid, moved and 'moved' or 'switched on')
          M.park(e)
        end
      end
    end
  end
  local gt = rawget(_G, 'gameplay_traffic')
  if M.gameTaken and gt and gt.getTrafficList then
    local me = be:getPlayerVehicleID(0)
    for _, id in ipairs(gt.getTrafficList() or {}) do
      if id ~= me and not M.byVid[id] and not tdscompat.isTheirModCar(id) then
        take(id); M.stats.lateTakeovers = M.stats.lateTakeovers + 1
      end
    end
  end
end

-- Which vehicles to keep on standby: the best stand-ins for the next model cars to be promoted (wants, nearest
-- first). Returns a set of entries to keep and the parked entry to wake next (or nil).
local function standbyPlan(wantStandby, wants)
  local keep, wake = {}, nil
  if not (config.t.matchCars and wants) then return nil end
  local n = 0
  for _, c in ipairs(wants) do
    if n >= wantStandby then break end
    if c.tier ~= 'real' and not c.vid then
      n = n + 1
      local best, bc, bestP, bp = nil, math.huge, nil, math.huge
      for _, e in ipairs(M.pool) do
        if not keep[e] then
          local k = match.cost(c, e)
          if (e.state == 'standby' or e.state == 'arming') and k < bc then best, bc = e, k end
          if e.state == 'parked' and k < bp then bestP, bp = e, k end
        end
      end
      if best and bc <= config.v.matchMaxCost then keep[best] = true
      elseif bestP and bp <= config.v.matchMaxCost then
        keep[bestP] = true
        wake = wake or bestP
      end
    end
  end
  return keep, wake
end

-- per frame housekeeping: arming timeouts, standby holds, keep `standby` cars ready (wants: see standbyPlan)
function M.update(wantStandby, wants)
  local t = now()
  watchdog(t)
  local standby = 0
  for _, e in ipairs(M.pool) do
    if e.state == 'arming' and t - e.since > 1.5 then e.state, e.since = 'standby', t; hold(e) end
    if e.state == 'binding' and t - e.since > 1.0 and e.pendingCar then M.finishBind(e) end
    if e.state == 'standby' then
      standby = standby + 1
      if t - (e.heldAt or 0) > 0.5 then hold(e) end
    end
  end
  local arming = 0
  for _, e in ipairs(M.pool) do if e.state == 'arming' then arming = arming + 1 end end
  local keep, wake = standbyPlan(wantStandby, wants)
  if keep and t - (M.planT or -1e9) <= 0.25 then return end
  if keep then
    -- the right kinds on standby: wake the best stand-in for what comes next; send back one nobody needs
    local ready = standby + arming
    if wake and ready < wantStandby then M.arm(wake); M.planT = t; return end
    if ready > wantStandby or (wake and ready >= wantStandby) then
      for _, e in ipairs(M.pool) do
        if e.state == 'standby' and not keep[e] then M.park(e); M.planT = t; return end
      end
    end
    if ready >= wantStandby or wake then return end
  end
  if standby + arming < wantStandby then
    for _, e in ipairs(M.pool) do
      if e.state == 'parked' then M.arm(e); break end
    end
  elseif standby > wantStandby then
    for _, e in ipairs(M.pool) do
      if e.state == 'standby' then M.park(e); break end
    end
  end
end

-- (#116 root cause, Station68 I-40: cars kept a route for a few seconds, drove straight, then turned back.) BeamNG.Earth
-- rebuilds the game's road graph every 150 m the player moves (navgraph.lua RECLIP_M, map.reset + onNavgraphReloaded);
-- the game's ai.lua drops a driveUsingPath route as soon as its map data changes, and the car coasts on its last
-- steering. hwTrafficVE re-sends the route it was given at once (nodes still in the graph); here every bound car gets a
-- fresh plan on the new graph a moment later (the graph is still being filled the frame it reloads), and the
-- reaches-no-farther rule (ROUTE_EXTEND_M) does not hold it back.
M.RELOAD_ROUTE_S = 0.3
function M.onNavgraphReloaded()
  local t = now()
  for _, e in ipairs(M.pool) do
    if e.state == 'bound' and e.driveMode ~= 'traffic' then
      e.routeKey, e.wpEnd, e.reRouteAt = nil, nil, t + M.RELOAD_ROUTE_S
    end
  end
  M.stats.navReloads = (M.stats.navReloads or 0) + 1
end

-- config.t.realDrive changed (ESC > Traffic > Debug): every bound car is driven again in the new mode next update
function M.driveModeChanged()
  local t = now()
  for _, e in ipairs(M.pool) do
    if e.state == 'bound' then e.routeKey, e.wpEnd, e.trafficOn, e.reRouteAt = nil, nil, nil, t end
  end
end

-- the vehicle-side extension reports here (see hwTrafficVE.lua)
function M.onPrimeReport(vid, msg)
  for i = #M.swaps, 1, -1 do
    local r = M.swaps[i]
    if r.vid == vid and r.dir == 'in' then r.prime = msg; break end
  end
end

function M.vehicleDestroyed(vid)
  local te = M.byTrailer[vid]
  if te then
    -- a semi without its trailer is no semi: drop the trailer and let it stand in as a plain truck no more
    M.byTrailer[vid] = nil
    te.trailer = nil
    te.len = te.tractorLen or te.len
    te.variant = match.classify({ len = te.len, height = te.height }).variant
  end
  local e = M.byVid[vid]
  if not e then return end
  if e.trailer then M.byTrailer[e.trailer.vid] = nil end
  e.state = 'lost'
  if e.car then e.car.vid = nil end
  M.byVid[vid] = nil
  for i, x in ipairs(M.pool) do if x == e then table.remove(M.pool, i); break end end
end

return M
