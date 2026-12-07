-- hwTraffic tiers: decides which model cars are real cars (physics), which are puppets (meshes) and which are only
-- drawn as impostors, following the tier-assignment study (2026-12-01):
--   real cars: ranked by reach time (time until the car could touch the player) on the player's own carriageway,
--     promoted 5 s ahead while slots are free and 3 s when busy, at a hidden moment (out of view or > 30 m from the
--     camera) unless forced at 1 s, at most one per frame, 0.3 s incumbent bonus, 0.5 s minimum residency; a car
--     that needs a slot and has none yields; a puppet overlapping the player promotes at once.
--   motion rework (0.5.1): ahead / behind, closing speeds and the bubble follow the player's motion vector (velocity,
--     signed along the carriageway) and a path predicted from it and the steering, never the body heading; reach
--     rises slowly (drops at once) and bubble membership is held briefly, so cars do not flicker.
--   v2 test fixes: a safety bubble round the player (M.inBubble) whose cars must be real and go first; longer
--     horizons; demotions only out of the bubble and at a hidden moment.
--   puppets: ranked by screen size (length / distance), off-screen x0.35, opposing carriageway x0.7, 15% hysteresis,
--     range 400 m in view (scaled by the same weights), count from the preset and auto mode.
-- Pure Lua: the engine passes positions in and executes the promote / demote lists it gets back.
local config = require('hwTraffic/config')
local geo = require('hwTraffic/geo')
local diag = require('hwTraffic/diag')
local lanefix = require('hwTraffic/lanefix')

local M = {}

local min, max, abs, sqrt, huge = math.min, math.max, math.abs, math.sqrt, math.huge

function M.new()
  return { real = {}, nReal = 0, puppets = {}, nPuppets = 0, promote = {}, demote = {}, lastPuppetT = -1,
    stats = { promotions = 0, demotions = 0, forced = 0, overlaps = 0, yields = 0, misses = 0, deferred = 0, bubble = 0,
      bubbleWait = 0, blocked = 0 },
    horizon = config.v.promoteHorizonFree_s, busy = false, candidates = {}, reserved = {} }
end

-- The player's motion on its carriageway (pm), rebuilt every frame from ctx.player:
--   s, lat     centre along the line and lateral offset (m right of travel, micro's lat frame)
--   vs, vl     velocity along the line (SIGNED: negative = driving against this carriageway) and to the right
--   omega(T)   turn rate of the travel direction relative to the road, now and where it is heading (motion.lua)
--   sign       which way along s the player is travelling: the velocity's sign; the body only when nearly stopped
--   path       predicted path offsets (motion.path), when main passes the motion (vs); offline tests without it
--              use the straight-line estimate alone
-- Ahead / behind, closing speeds and the bubble all come from the motion, never from where the body points.
local motion = require('hwTraffic/motion')

function M.playerMotion(p, pc, pm)
  local v = config.v
  pm = pm or {}
  pm.s = pc.s - pc.len / 2
  pm.len, pm.width, pm.lane = pc.len, pc.width or 1.9, pc.lane or 0
  pm.shoulder, pm.offRoad = pc.shoulder, pc.offRoad
  pm.lat = p.lat or pc.lat or 0
  pm.vs = p.vs or pc.v or 0
  pm.vl = p.vl or 0
  pm.omega, pm.omegaT = p.omega or 0, p.omegaT or 0
  if abs(pm.vs) > v.motionMinSpeed_ms then pm.sign = pm.vs > 0 and 1 or -1 else pm.sign = p.headSign or 1 end
  if p.vs then
    pm.path = motion.path(pm.vs, pm.vl, pm.omega, pm.omegaT, v.predictHorizon_s, v.predictStep_s, pm.path)
    local P, k = pm.path, math.floor(1 / v.predictStep_s + 0.5) + 1
    pm.lat1 = P.ls[min(k, P.n)]
  else
    pm.path, pm.lat1 = nil, nil
  end
  return pm
end

-- First time (s) the predicted player box meets car c (c keeps its lane and speed), or nil within the horizon.
-- Swept: a pass between two samples counts (60 m/s closing moves 12 m per 0.2 s step).
local function predictContact(c, pm)
  local v = config.v
  local P = pm.path
  local halfS = (c.len + pm.len) / 2 + v.predictPadS_m
  local halfL = ((c.width or 1.9) + pm.width) / 2 + v.predictPadL_m
  local cs0 = (c.s - c.len / 2) - pm.s
  local cl = (c.lat or 0) - pm.lat
  local cv = c.v or 0
  local prevD, prevOk
  for i = 1, P.n do
    local t = P.ts[i]
    local grow = v.predictGrow_ms * t
    local d = cs0 + cv * t - P.ss[i]
    local ok = abs(cl - P.ls[i]) < halfL + grow
    if ok and abs(d) < halfS + grow then return t end
    if ok and prevOk and (d > 0) ~= (prevD > 0) then return t end
    prevD, prevOk = d, ok
  end
  return nil
end
M.predictContact = predictContact

-- Reach time (s) of car c to the player (pm) on the same carriageway; 0 = within contact distance. The smaller of
--   straight-line: gap / closing speed (+ lane-change time for lanes beyond the next), x2 for cars on the side the
--     player is moving away from;
--   predicted: first contact on the path the motion vector and steering predict (catches slides and spins across
--     lanes, and cars the player is about to steer into).
function M.reach(c, pm)
  local v = config.v
  -- beside the road (main.locatePlayer): nothing is about to reach him. On the shoulder (in no lane): only a car on
  -- the path he is steering (the stopped queue beside him is not "ahead" of him, contractor review 2026-12-03)
  if pm.offRoad then return huge, huge end
  if pm.shoulder then
    local ds = (c.s - c.len / 2) - pm.s
    local gap = abs(ds) - (c.len + pm.len) / 2 - v.contactGap_m
    -- predictContact pads the side generously (a car in the next lane); beside a queue that is every car ahead,
    -- 4.5 s out, swapped in and out as he passes (O1 probe 2026-12-03, 2.4 swaps/s): only within the shoulder side gap
    local clear = (c.width or 1.9) / 2 + pm.width / 2 + v.shoulderClear_m
    local side = c.lat and (abs(c.lat - pm.lat) < clear or (pm.lat1 and abs(c.lat - (pm.lat + pm.lat1)) < clear))
    local tp = side and pm.path and predictContact(c, pm)
    return tp or huge, gap
  end
  local laneDiff = abs((c.lane or 0) - (pm.lane or 0))
  local extra = max(0, laneDiff - 1) * v.laneChange_s
  local ds = (c.s - c.len / 2) - pm.s
  local gap = abs(ds) - (c.len + pm.len) / 2 - v.contactGap_m
  local r
  if gap <= 0 then
    r = extra * 0.5
  else
    local closing = (ds >= 0 and (pm.vs - c.v) or (c.v - pm.vs)) + v.vMargin_ms
    r = gap / max(closing, 0.5)
    if (ds >= 0) ~= (pm.sign >= 0) then r = r / v.behindWeight end
    r = r + extra
  end
  if pm.path and r > 0 then
    local tp = predictContact(c, pm)
    if tp and tp < r then r = tp end
  end
  return r, gap
end

-- camera visibility: is world point (x, y, z) inside the view cone, and its distance
local function view(cam, x, y, z)
  local dx, dy, dz = x - cam.x, y - cam.y, z - cam.z
  local d = sqrt(dx * dx + dy * dy + dz * dz)
  if d < 1e-3 then return true, d end
  local dot = (dx * cam.fx + dy * cam.fy + dz * cam.fz) / d
  return dot > (cam.cosHalfFov or 0.5), d
end
M.view = view

-- Camera-cone FOV + 85 m surround bubble + 2.5 s camera-glance grace sight shield
-- guarding bound real cars from mid-view demotion or fadeout.
function M.sightShielded(c, cam, x, y, z, now, maxDistM, bubbleM, graceS)
  if not (cam and x) then return false end
  local v = config.v
  bubbleM = bubbleM or v.sightBubble_m or 85
  maxDistM = maxDistM or v.sightMaxDist_m or 450
  graceS = graceS or v.sightGrace_s or 2.5
  local inView, d = view(cam, x, y, z)
  if inView and d <= maxDistM and c and now then
    c.sightAt = now
  end
  if d <= bubbleM or (inView and d <= maxDistM) then
    return true
  end
  if c and c.sightAt and now and (now - c.sightAt) < graceS then
    return true
  end
  return false
end

-- Oriented boxes overlap (2D, padded): car a {x,y,dx,dy,len,width}, b same. Separating axis test.
function M.overlap(a, b, pad, padSide)
  pad = pad or 0
  padSide = padSide or pad
  local function axes(o) return { { o.dx, o.dy }, { -o.dy, o.dx } } end
  local function proj(o, ax)
    local c = o.x * ax[1] + o.y * ax[2]            -- x, y is the car's centre
    local r = abs(o.dx * ax[1] + o.dy * ax[2]) * (o.len / 2 + pad) + abs(-o.dy * ax[1] + o.dx * ax[2]) * (o.width / 2 + padSide)
    return c - r, c + r
  end
  for _, o in ipairs({ a, b }) do
    for _, ax in ipairs(axes(o)) do
      local a0, a1 = proj(a, ax)
      local b0, b1 = proj(b, ax)
      if a1 < b0 or b1 < a0 then return false end
    end
  end
  return true
end

-- A model car whose forced bind real.bind would refuse for the player (the same rule, real.blockedByPlayer, at the
-- same pose, real.bindPose): it cannot become a soft body while he is there and can only give way (not the wider
-- overlap pad, which hid cars pacing him 0.35-0.8 m off his side: contrarian on the round 7 code #1; nor a copy of the
-- rule, which drifted from it: contrarian on the round 8 code #1-#3)
function M.insideHim(c, ctx)
  local p = ctx.player
  local pc = p and p.car
  if not (pc and p.x) or c.tier == 'real' then return false end
  local okR, real = pcall(require, 'hwTraffic/real')
  if not okR then return false end
  local ms = ctx.lists and ctx.lists[c.cwId]
  if not (real and real.bindPose and ms and ms.cw) then return false end
  local x, y, dx, dy = real.bindPose(c, ms.cw, { x = p.x, y = p.y, dx = p.dx, dy = p.dy, len = pc.len, width = pc.width })
  if not x then return false end
  return real.blockedByPlayer(x, y, dx, dy, c.len, c.width or 1.9, config.v.forcedSpacing_m, p.x, p.y, p.dx, p.dy,
    pc.len, pc.width) and true or false
end

-- A model car drawn through him: its drawn box meets his (no pad). Hidden at once, whatever happens to its slot
function M.touchingHim(c, ctx)
  local p = ctx.player
  local pc = p and p.car
  if not (pc and p.x and ctx.posOf) or c.tier == 'real' then return false end
  -- the draw-side guard (contactguard.lua) hid it in the last 0.2 s: its drawn mesh met him (a mesh wider than the
  -- model car, a curved path): touching, so it is bound to a soft body or gives way rather than staying invisible
  if c.guardedAt and ctx.now and ctx.now - c.guardedAt < 0.2 then return true end
  local x, y, _, dx, dy = ctx.posOf(c, p.cw)
  if not x then return false end
  return M.overlap({ x = p.x, y = p.y, dx = p.dx, dy = p.dy, len = pc.len, width = pc.width or 1.9 },
    { x = x, y = y, dx = dx, dy = dy, len = c.len, width = c.width or 1.9 }, 0)
end

-- ctx = {
--   now, cam = {x,y,z,fx,fy,fz,cosHalfFov},
--   player = { car = pinned model car (s, v, lane, len), cw = carriageway id, x, y, dx, dy, onCorridor },
--   lists = { [cwId] = { cars = {...} } },         -- micro states
--   posOf = function(car, cwId) -> x, y, z, dx, dy  -- render pose
--   freeSlots = number of real vehicles the engine can bind now (incl. standby)
--   slotCap = at most this many real cars (the physics budget shared with the game's traffic; nil = realSlots)
-- }
-- The safety bubble: a model car in the player's lane or the next one, within bubbleAhead_m / bubbleBehind_m plus
-- the closing speed x bubbleTime_s (bumper to bumper). Such a car must be real, or the player can hit a puppet.
function M.inBubble(c, pm)
  local v = config.v
  local near = abs((c.lane or 0) - (pm.lane or 0)) <= 1
  -- on the shoulder (micro.pin): only a car the player is about to touch sideways, now or within a second
  if pm.offRoad then return false end      -- beside the road or crossing over it (main.locatePlayer): no soft bodies
  if pm.shoulder then
    local clear = (c.width or 1.9) / 2 + pm.width / 2 + v.shoulderClear_m
    near = c.lat and (abs(c.lat - pm.lat) < clear or (pm.lat1 and abs(c.lat - (pm.lat + pm.lat1)) < clear)) or false
  end
  -- sliding or steering across lanes: the lanes the player will be in within a second count too
  if not near and not pm.shoulder and pm.lat1 and c.lat then near = abs(c.lat - (pm.lat + pm.lat1)) < 1.5 * v.laneWidth_m end
  if not near then return false end
  local ds = (c.s - c.len / 2) - pm.s
  local gap = abs(ds) - (c.len + pm.len) / 2
  local closing = ds >= 0 and (pm.vs - c.v) or (c.v - pm.vs)
  local ahead = (ds >= 0) == (pm.sign >= 0)
  return gap < (ahead and v.bubbleAhead_m or v.bubbleBehind_m) + max(0, closing) * v.bubbleTime_s
end

-- Preference for cars the player can see or is right next to (0.5.2): a multiplier on the reach time used for
-- RANKING (the bubble, forcing and misses still use the true reach). A car in the camera's view gets up to losBonus
-- off, most near the centre of the view and close; any car within closeRange_m gets up to closeBonus off. So the
-- cars in front of the player's eyes take the soft-body slots first, swapped while still far enough away to hide it.
function M.preference(c, ctx, cwId)
  local v = config.v
  if not (ctx.cam and ctx.posOf) then return 1 end
  local x, y, z = ctx.posOf(c, cwId)
  if not x then return 1 end
  local cam = ctx.cam
  local dx, dy, dz = x - cam.x, y - cam.y, z + 0.8 - cam.z
  local d = sqrt(dx * dx + dy * dy + dz * dz)
  local f = 1
  if d < v.closeRange_m then f = f * (1 - v.closeBonus * (1 - d / v.closeRange_m)) end
  if d > 1e-3 and d < v.losRange_m then
    local cosA = (dx * cam.fx + dy * cam.fy + dz * cam.fz) / d
    local edge = cam.cosHalfFov or 0.5
    if cosA > edge then
      local central = (cosA - edge) / (1 - edge)
      f = f * (1 - v.losBonus * central * (1 - d / v.losRange_m))
    end
  end
  return f
end

-- #67: the camera's own claim on the soft-body slots. With the camera more than camApart_m from the player (an orbit,
-- cinematic or free camera), a car near the camera ranks as if its reach time were (distance / camNear_m) x
-- camNearKey_s: so the cars the camera is right next to are soft bodies too, not only the ones near the player's car.
-- nil when the camera is with the player (the ordinary chase camera: preference already covers it).
function M.cameraKey(c, ctx, cwId)
  local v = config.v
  local cam, p = ctx.cam, ctx.player
  if not (cam and ctx.posOf and p and p.x) then return nil end
  local ax, ay = cam.x - p.x, cam.y - p.y
  if ax * ax + ay * ay < v.camApart_m * v.camApart_m then return nil end
  local x, y, z = ctx.posOf(c, cwId)
  if not x then return nil end
  -- (owner 2026-12-06, top-down screenshot: "a radius of invisibility where the models fade out near the camera when
  -- it's far away from the player car"): BeamNG.Earth builds terrain and roads only round the player's car (~450 m
  -- road graph, 1 km terrain block), so a soft body near a far camera had nothing to stand on. Past camPhysMax_m from
  -- the player the cars by the camera stay LOD 0 models (tiers.updateNear ranks those by camera distance already).
  local px, py = x - p.x, y - p.y
  if px * px + py * py > v.camPhysMax_m * v.camPhysMax_m then return nil end
  local dx, dy, dz = x - cam.x, y - cam.y, z + 0.8 - cam.z
  local d = sqrt(dx * dx + dy * dy + dz * dz)
  if d >= v.camNear_m * 2 then return nil end
  return d / v.camNear_m * v.camNearKey_s
end

-- The time a car ranks by for the slots: its reach time x preference, or the camera's key when that is smaller.
function M.rankTime(c)
  local r = (c.reachT or huge) * (c.pref or 1)
  if c.camKey and c.camKey < r then return c.camKey end
  return r
end

-- Owner 2026-12-03: crashed-into cars "should only be swapped out as a last ditch cause or once the player has left
-- the area". A wreck (real.updateBound) stays a soft body while the player is within wreckKeep_m: no 'far', 'gone'
-- or road-graph-gap demotion, and only a car about to touch the player may take its slot.
local function keepWreck(c, p)
  if not c.wrecked or c.removed or not p or not p.x or not c.wx then return false end
  local dx, dy = c.wx - p.x, c.wy - p.y
  return dx * dx + dy * dy < config.v.wreckKeep_m * config.v.wreckKeep_m
end
M.keepWreck = keepWreck

-- World-space time (s) until car c (drawn at posOf) and the player meet: the priority of a soft body and the urgency
-- of a model car. Round 2 (2026-12-04, contrarian review 2): a box test, not a circle round the player (a 5.6 m circle
-- made a car one lane over "touching", never given up, and an oncoming car passing metres to the side "about to hit").
-- In the player's frame (along / across his heading): the padded half extents of the two boxes (the car's widened by its
-- yaw to him), the relative velocity per axis (the car's lane-change rate included), and per axis the time its gap
-- closes; contact only where the along and across intervals overlap (slab test). He can steer toward a car beside him
-- (steerMargin_ms) and pull away toward / brake back onto one at a standstill (pullAway_ms2). 0 = touching.
local function axis(q, w, H, extra, acc)
  -- q: gap centre to centre on this axis, w: its rate, H: padded half extents; -> entry, exit (huge = never)
  if abs(q) <= H then
    if extra > 0 or w == 0 then return 0, huge end
    return 0, (w > 0 and (H - q) or (-H - q)) / w
  end
  local d = abs(q) - H
  local toward = (q > 0 and -w or w) + extra
  -- he can also speed up toward it (or brake back onto it) at acc: the entry is continuous in the closing speed
  -- (contrarian on the round 2 code #3: a band at +-2 m/s jumped from 0.9 to 1.5 s, right at mustReach_s)
  -- (one formula for every closing speed, contrarian on the round 3 code #3: a band edge at -2 m/s jumped to huge)
  if acc > 0 then
    local t = (-toward + sqrt(toward * toward + 2 * acc * d)) / acc
    return t, toward >= 2 and (abs(q) + H) / toward or huge
  end
  if toward <= 1e-3 then return huge, huge end
  if extra > 0 then return d / toward, huge end
  return d / toward, (abs(q) + H) / toward
end

function M.worldReach(c, ctx, cwId, noSteer)
  local p = ctx.player
  if not (p and p.x and ctx.posOf) then return huge end
  cwId = cwId or c.cwId
  local now = ctx.now
  local wc = c.wrC
  if not noSteer and now and wc and wc.now == now and wc.cw == cwId then return wc.r end
  local v = config.v
  local x, y, _, dx, dy = ctx.posOf(c, cwId)
  local r = huge
  if x then
    local ux, uy = p.dx or 0, p.dy or 0
    local un = sqrt(ux * ux + uy * uy)
    if un < 1e-6 then
      ux, uy = p.wvx or 1, p.wvy or 0
      un = sqrt(ux * ux + uy * uy)
      if un < 1e-6 then ux, uy, un = 1, 0, 1 end
    end
    ux, uy = ux / un, uy / un
    local nx, ny = -uy, ux                                -- left of the player
    local cn = sqrt((dx or 0) ^ 2 + (dy or 0) ^ 2)
    local cx, cy = 1, 0
    if cn > 1e-6 then cx, cy = dx / cn, dy / cn end
    -- the car's velocity: along its heading, plus its lane-change rate (micro lat is m right of travel)
    -- (a soft body is pinned every frame: its rate over the real time between pins, contrarian on the round 2 code #7)
    local vl = 0
    if c.lat and c.latPrev then
      local dtl = c.pinned and c.latDt and c.latDt > 1e-3 and c.latDt or 1 / (v.microHz or 5)
      vl = max(-6, min(6, (c.lat - c.latPrev) / dtl))
    end
    local cvx, cvy = cx * (c.v or 0) + cy * vl, cy * (c.v or 0) - cx * vl
    local rx, ry = x - p.x, y - p.y
    local qa, qb = rx * ux + ry * uy, rx * nx + ry * ny
    local wx, wy = cvx - (p.wvx or 0), cvy - (p.wvy or 0)
    local wa, wb = wx * ux + wy * uy, wx * nx + wy * ny
    local ca, sa = abs(cx * ux + cy * uy), abs(cx * nx + cy * ny)
    local pc = p.car
    local plen, pw = pc and pc.len or 4.6, pc and pc.width or 1.9
    local cl, cw = c.len or 4.6, c.width or 1.9
    -- (without steering: the bodies themselves along too; a stopped car 0.5 m ahead of him stopped is not about to be
    -- driven through: contrarian on the round 11 code #1)
    local giveWayMode = noSteer == true                 -- 'handBack': no steering margin, the pads along kept
    local HA = plen / 2 + cl / 2 * ca + cw / 2 * sa + (giveWayMode and 0 or v.contactPad_m)
    -- (without steering, the give-way / hand-back reach: the bodies themselves across, no pad: a car pacing him 0.28 m
    -- clear in the next lane is not about to be driven through, contrarian on the round 9 code #1)
    local HB = pw / 2 + cl / 2 * sa + cw / 2 * ca + (noSteer and 0 or v.contactPadSide_m)
    -- behind him he can only brake back onto a car while he is moving forward and it is moving on (onto a stopped one,
    -- or from a standstill, he would have to reverse: contrarian on the round 4 code #6)
    local pf = (p.wvx or 0) * ux + (p.wvy or 0) * uy
    -- (without steering, a car ahead: he pulls away onto it only once he is moving)
    local ea, xa = axis(qa, wa, HA, 0, ((qa >= 0 and (not giveWayMode or pf > 0.5)) or (c.v or 0) > 1 and pf > 1)
      and v.pullAway_ms2 or 0)
    local eb, xb = axis(qb, wb, HB, noSteer and 0 or v.steerMargin_ms, 0)
    local e = max(ea, eb)
    if e < huge and e <= min(xa, xb) then r = e end
  end
  if noSteer then return r end
  c.wrC = c.wrC or {}
  c.wrC.now, c.wrC.cw, c.wrC.r = now, cwId, r
  return r
end

-- A soft body's priority with hysteresis (#99 jam flicker): the smallest reach it had in the last holdReach_s. In a
-- jam the reach of a car creeping beside a stopped player swings between ~1 s and never with every 0.1 m/s of crawl,
-- so two cars traded the slot every 1-3 s (a swap and a model each time). A car he was about to reach a moment ago
-- keeps its slot until it has stayed out of reach that long.
-- Only while he is crawling (jamSlow_ms, contrarian on the #99 code #1-2: at speed a held 0 s kept the only slot from
-- the next car he closed on), and never below forceRetry_s or to 0 (0 = touching him: never given up).
function M.jamCrawl(ctx)
  local p = ctx.player
  local w = p and sqrt((p.wvx or 0) ^ 2 + (p.wvy or 0) ^ 2) or huge
  return w < (config.v.jamSlow_ms or 0)
end
function M.heldReach(r, ctx, now)
  local rk = M.worldReach(r, ctx, r.cwId)
  local v = config.v
  local hold = v.holdReach_s or 0
  if hold <= 0 or not now or rk <= 0 or not M.jamCrawl(ctx) then r.wrLow = nil; return rk end
  if not r.wrLow or rk <= r.wrLow or now - (r.wrLowAt or -huge) > hold then r.wrLow, r.wrLowAt = rk, now end
  return min(rk, max(r.wrLow, v.forceRetry_s))
end

-- May soft body c be handed back to the model for a fault of its own (stalled, slewed off the road)? Not while the
-- player touches it or is about to (contact-noon 2026-12-04: a stalled soft body against the stopped player went back
-- and came in again 0.08 s later, 6 frames of a model inside him). Uses the last update's context.
function M.handBackOk(T, c)
  local ctx = T.ctx
  if not (ctx and ctx.player and ctx.player.x) then return true end
  -- judged with the lateral speed its model is about to take, easing back to its lane centre (micro.step: 1/1.5 s of
  -- the offset per s): handed back beside him, it drifted into him and was hidden 0.2 s later (contrarian on the round
  -- 10 code #4)
  local ms = ctx.lists and ctx.lists[c.cwId]
  local saved = { c.latPrev, c.pinned, c.latDt }
  if ms and ms.cw and c.lat and c.lane and c.lane >= 0 then
    local micro = package.loaded['hwTraffic/micro'] or require('hwTraffic/micro')
    local okL, target = pcall(micro.laneLat, ms.cw, c.lane, c.s - (c.len or 4.6) / 2)
    if okL and target then
      local dtl = 1 / (config.v.microHz or 5)
      c.latPrev, c.pinned, c.latDt = c.lat - (target - c.lat) / 1.5 * dtl, nil, nil
    end
  end
  -- (handed back only when he could not reach it soon even pulling away: no hand-back / promotion ping-pong with a car
  -- against him in a jam)
  local r = M.worldReach(c, ctx, c.cwId, 'handBack')
  c.latPrev, c.pinned, c.latDt = saved[1], saved[2], saved[3]
  return r > config.v.giveWayClear_s
end

-- 'show' (hand back as usual), 'keep' (wait), or 'hide': stalled for stallForce_s against him, it goes back to the
-- model hidden (it gives way) so the traffic behind it moves again (contrarian on the round 3 code #4: kept forever,
-- the 20-minute long-i405 stall)
function M.handBackMode(T, c, stalledFor)
  if M.handBackOk(T, c) then return 'show' end
  if stalledFor and stalledFor > config.v.stallForce_s then return 'hide' end
  return 'keep'
end

function M.update(T, ctx)
  local v, tg = config.v, config.t
  local now = ctx.now
  T.ctx = ctx
  T.reserved = T.reserved or {}
  T.promote, T.demote = {}, {}
  local p = ctx.player
  local pc = p and p.car
  local cands = {}
  T.candidates = cands
  local st = T.stats
  -- cars that gave way (hidden, see below) come back once the player is clear of them, or they are real / gone.
  -- Held: one within the forced spacing of his nose or tail (bodies, no side pad) stays hidden while he moves, and
  -- (one ahead of him in his lane) while he stops too, up to giveWayHoldAhead_s: in stop-go 0.3 m behind a car that
  -- cannot bind it was hidden at every creep
  -- and shown at every stop (contrarian on the round 12 code #3, round 13 code #3: 3-5 s stops). One behind him comes
  -- back giveWayHold_s into a stop (a red light, his mirror: contrarian on the round 13 plan #3).
  -- (moving: over 0.1 m/s, a creep into a car shown after a long stop hides it again, contrarian on the round 14 code
  -- #4)
  if p and math.abs(p.vs or 0) > 0.1 then T.heMovedAt = now end
  local function held(c)
    if not (pc and p.x and ctx.posOf) then return false end
    local x, y, _, dx, dy = ctx.posOf(c, p.cw)
    if not x then return false end
    -- ahead of him in his lane: held giveWayHoldAhead_s into a stop (a car that cannot be bound is shown in the end,
    -- contrarian on the round 13b code #1); diagonally ahead in the next lane like one behind (#2)
    local rx, ry = x - p.x, y - p.y
    -- (his lane: the model's lane, or centre to centre under 1 m; contrarian on the round 14 code #3: 1.3 m off his
    -- lane centre the car ahead in his lane got the short hold)
    local ahead = rx * (p.dx or 0) + ry * (p.dy or 0) > 0
      and ((pc.lane ~= nil and c.lane == pc.lane) or abs(-rx * (p.dy or 0) + ry * (p.dx or 0)) < 1.0)
    if now - (T.heMovedAt or -huge) > (ahead and v.giveWayHoldAhead_s or v.giveWayHold_s) then return false end
    return M.overlap({ x = p.x, y = p.y, dx = p.dx, dy = p.dy, len = pc.len, width = pc.width or 1.9 },
      { x = x, y = y, dx = dx, dy = dy, len = c.len, width = c.width or 1.9 }, v.forcedSpacing_m / 2, 0)
  end
  for _, ms in pairs(ctx.lists or {}) do
    for _, c in ipairs(ms.cars or {}) do
      -- (without the steering margin: a car pacing him in the next lane is not about to be driven through, contrarian
      -- on the round 2 code #2)
      if c.gaveWay and (c.tier == 'real' or c.removed or not p
        or M.worldReach(c, ctx, c.cwId, c.handedBackHidden and 'handBack' or true) > v.giveWayClear_s
        and not M.touchingHim(c, ctx) and not held(c)) then
        c.gaveWay, c.handedBackHidden = nil, nil
      end
    end
  end
  st.bubble = st.bubble or 0
  st.bubbleWait = st.bubbleWait or 0
  -- 1) reach times and the bubble on the player's carriageway
  local own = p and p.onCorridor and ctx.lists[p.cw]
  local nClose, nBubble = 0, 0
  local pm
  if own then
    pm = M.playerMotion(p, pc, T.pm)
    T.pm = pm
    for _, c in ipairs(own.cars) do
      if c ~= pc and (not c.pinned or c.tier == 'real') then
        local r, gap = M.reach(c, pm)
        -- hysteresis: reach drops at once (danger is never delayed) but rises at most reachRise per second, so a
        -- wobble in the motion vector (a spin, a twitch of the wheel) does not swap a car out and straight back in
        if c.reachAt and c.reachT and now > c.reachAt and now - c.reachAt < 1 then
          r = min(r, c.reachT + v.reachRise * (now - c.reachAt))
        end
        c.reachT, c.gap, c.reachAt = r, gap, now
        c.pref = M.preference(c, ctx, p.cw)
        c.camKey = M.cameraKey(c, ctx, p.cw)
        if M.inBubble(c, pm) then
          c.bubble, c.bubbleUntil = true, now + v.bubbleHold_s
        else
          c.bubble = (c.bubbleUntil or -huge) > now
        end
        if c.bubble then nBubble = nBubble + 1 end
        if r < v.promoteHorizonFree_s then nClose = nClose + 1 end
        if c.bubble or (r < v.candidateRange_m / 10 and abs(c.s - pc.s) < v.candidateRange_m)
          or (c.camKey and c.camKey < v.camNearKey_s) then cands[#cands + 1] = c end
      else
        c.bubble, c.camKey = nil, nil
      end
    end
  end
  -- 1b) the contact guard (config guard_s): world space, every carriageway, whatever the lane logic says
  -- a player speed over guardMaxV_ms is a teleport or a physics blow-up, not driving (I-5 run 2026-12-04: 25 cars up to
  -- 195 m away guarded in one frame at the autopilot launch)
  if p and p.x and p.wvx and ctx.posOf and ctx.lists and p.wvx * p.wvx + p.wvy * p.wvy < v.guardMaxV_ms ^ 2 then
    local inCands = {}
    for _, c in ipairs(cands) do inCands[c] = true end
    local pvx, pvy = p.wvx, p.wvy
    local plen = pc and pc.len or 4.6
    local R2 = v.guardRange_m * v.guardRange_m
    for cwId, ms in pairs(ctx.lists) do
      for _, c in ipairs(ms.cars or {}) do
        -- off the player's carriageway the bubble flag is the guard's alone: it lapses with its hold
        if cwId ~= p.cw then c.bubble = (c.bubbleUntil or -huge) > now or nil end
        if c ~= pc and not c.removed and (not c.pinned or c.tier == 'real') then
          local x, y, cz, dx, dy = ctx.posOf(c, cwId)
          -- 2026-12-04 I-5 run: the express lanes run under the mainline; the guard (plan view) swapped cars in on
          -- the other level under the player, into the stopped queue there (21 soft-body crashes). Another level
          -- (more than guardDz_m off the player's height) is not guarded
          if x and p.z and cz and math.abs(cz - p.z) > v.guardDz_m then x = nil end
          if x then
            local rx, ry = x - p.x, y - p.y
            local d2 = rx * rx + ry * ry
            if d2 < R2 then
              local n = sqrt((dx or 0) ^ 2 + (dy or 0) ^ 2)
              local cvx, cvy = 0, 0
              if n > 1e-6 then cvx, cvy = dx / n * (c.v or 0), dy / n * (c.v or 0) end
              local vx, vy = cvx - pvx, cvy - pvy
              local vv = vx * vx + vy * vy
              local tca = vv > 1e-6 and max(0, -(rx * vx + ry * vy) / vv) or 0
              local hit = false
              local size = (c.len + plen) / 4
              -- another carriageway: 'near' only when about to touch (guardNearOther_m). I-5 run 2026-12-04: the
              -- oncoming express lanes 8 m beside the player were all 'near' at 7 m + size; swapped in at 80 km/h
              -- beside the barrier, they crashed (18 soft-body crashes in 4 min)
              local nearM = cwId == p.cw and v.guardNear_m or v.guardNearOther_m
              -- I-5 jam run 2026-12-04 (batch 5): 'near' at 7 m + size took in every car two lanes over in a stopped
              -- queue; forced into the queue as soft bodies they crashed (25 in 6 min). A car more than guardLat_m to
              -- the side (two lanes over) is near only by the closest-approach test below
              local side = n > 1e-6 and abs(rx * dy - ry * dx) / n or 0
              -- I-5 run 20261204_013448: on-ramp cars (lane -1) running past the player stopped in lane 0 were 'near'
              -- at 3 m; forced in one after another they crashed 40 m on (5 in 10 s). A ramp car beside a player who is
              -- not on the ramp is guarded by the closest-approach test only
              local rampBy = c.lane == -1 and cwId == p.cw and not (pc and pc.lane == -1)
              if sqrt(d2) < nearM + size and side < v.guardLat_m and not rampBy then hit = true
              elseif tca <= v.guard_s then
                local mx, my = rx + vx * tca, ry + vy * tca
                local miss = cwId == p.cw and v.guardMiss_m + size * 0.5
                  or ((pc and pc.width or 1.9) + (c.width or 1.9)) / 2 + (v.guardMissOther_m or v.guardMiss_m)
                hit = sqrt(mx * mx + my * my) < miss
              end
              if hit then
                -- 2026-12-04 drive: the guard's actions were not logged. An event when a car first comes under it
                if (c.guardUntil or -huge) <= now then
                  st.guardNew = (st.guardNew or 0) + 1
                  diag.event('guard', { car = c.id, cw = cwId, own = cwId == p.cw, tier = c.tier, d = sqrt(d2), tca = tca,
                    v = c.v, near = sqrt(d2) < nearM + size or nil })
                end
                c.bubble, c.bubbleUntil, c.guardUntil = true, now + v.bubbleHold_s, now + v.bubbleHold_s + 1
                -- a car moving apart has tca 0 (max(0, ...)): its reach is the world estimate, not 0
                local tg2 = (vx * rx + vy * ry < 0) and tca or M.worldReach(c, ctx, cwId)
                if c.reachAt ~= now or not c.reachT then c.reachT, c.pref = tg2, 1
                else c.reachT = min(c.reachT, tg2) end
                c.reachAt = now
                if not inCands[c] then cands[#cands + 1] = c; inCands[c] = true; nBubble = nBubble + 1 end
                st.guard = (st.guard or 0) + 1
                -- off the player's carriageway the model has no player to brake for: a stand-in obstacle where he
                -- is on this carriageway (used as yieldTo below), so a car that cannot swap yet stops instead of
                -- driving through him
                if cwId ~= p.cw and ms.cw and ms.cw.line then
                  local sp, lp = geo.project(ms.cw.line, p.x, p.y, c.s, 200)
                  if sp and lp then lp = lanefix.unmap(ms.cw, sp, lp) end      -- our lane frame, as c.lat
                  if sp and lp and c.lat and abs(lp - c.lat) < 2.6 then
                    local g = c.guardProxy or {}
                    local _, _, _, ldx, ldy = geo.sample(ms.cw.line, sp, 0)
                    g.s, g.len, g.v = sp + plen / 2, plen, max(0, (pvx * (ldx or 0) + pvy * (ldy or 0)))
                    g.at = now
                    c.guardProxy = g
                  else
                    c.guardProxy = nil
                  end
                end
              end
            end
          end
        end
      end
    end
  end
  T.nBubble = nBubble
  T.busy = nClose > v.busyCount
  T.horizon = T.busy and v.promoteHorizonBusy_s or v.promoteHorizonFree_s
  -- rank: bubble cars first, then reach time; incumbents get the bonus
  local function key(c) return M.rankTime(c) - (c.tier == 'real' and v.incumbentBonus_s or 0) - (c.bubble and 1000 or 0) end
  table.sort(cands, function(a, b) return key(a) < key(b) end)
  local want = {}
  local nWant = 0
  -- ctx.slotCap: the soft bodies the physics budget leaves us (the game's traffic shares it, worldtraffic.lua)
  local slotCap = math.min(v.realSlots, ctx.slotCap or v.realSlots)
  -- a gap in the game's road graph just ahead (navgap.lua): the game AI cannot drive there, the model can
  local gapNear = ctx.gapNear or function() return nil end
  local cutNear = ctx.cutNear or function() return false end
  -- 2026-12-04 drive (I-80 UT, "is the blue car a model?"): a car 1.5 m from the player stayed a model because of a
  -- gap ahead of it. A car that must be real (bubble, guard) is held back only by a gap right in front of it
  -- (gapMust_m); others by any gap within gapAhead_m
  local blocked = {}
  for _, c in ipairs(cands) do
    local isUrgent = c.bubble and M.worldReach(c, ctx, c.cwId) < v.gapOverride_s
    if gapNear(c, c.bubble and v.gapMust_m or v.gapAhead_m) then
      -- the hard rule wins over a road-graph gap: a car the player reaches within gapOverride_s is swapped anyway
      if not isUrgent then blocked[c] = true end
    elseif not isUrgent and not c.bubble and cutNear(c, v.bindRunway_m or 200) then
      blocked[c] = true
    end
  end
  for _, c in ipairs(cands) do
    if (c.bubble or key(c) < T.horizon) and nWant < slotCap and not blocked[c] then nWant = nWant + 1; want[c] = nWant end
  end
  T.nWant = nWant
  -- spare slots (owner 2026-12-04: "light traffic: keep cars soft body further behind"): no car that wants a slot is
  -- waiting for one, so a real car near the player is not sent back to the model for being far in reach time
  local waiting = 0
  for c in pairs(want) do if c.tier ~= 'real' then waiting = waiting + 1 end end
  local spare = waiting < (ctx.freeSlots or 0) + 1 and slotCap - (T.nReal or 0) >= 1
  T.spare = spare
  -- 2) demotions: real cars no longer wanted (min residency, out of the bubble, and outside the sight shield
  -- unless far in reach time), or cars that left the carriageway
  local nReal = 0
  for c in pairs(T.real) do
    nReal = nReal + 1
    c.yieldTo = nil
    local shielded = false
    if ctx.cam and ctx.posOf then
      local sx, sy, sz = ctx.posOf(c, p and p.cw or c.cwId)
      if sx then shielded = M.sightShielded(c, ctx.cam, sx, sy, sz + 0.8, now) end
    end
    c.sightShielded = shielded or nil
    if not tg.noDemotions and not tg.freezeTiers and not keepWreck(c, p) then
      local resident = now - (c.realSince or now) >= v.minResidency_s
      local guarded = (c.guardUntil or -huge) > now and not c.removed
      local gone = not guarded and (not own or c.cwId ~= p.cw or c.removed)
      if gone then
        T.demote[#T.demote + 1] = c
        st.demGone = (st.demGone or 0) + 1; c.demWhy = 'gone'
      elseif gapNear(c, (c.bubble or guarded or (c.gap or huge) < v.gapKeepNear_m) and v.gapMust_m or v.gapDemote_m)
        -- the same override as the promotion (contrarian review 2, #1): a car the player is about to reach keeps its
        -- slot next to a gap, else it was promoted and demoted again every bind cycle
        and not ((c.bubble or guarded) and M.worldReach(c, ctx, c.cwId) < v.gapOverride_s) then
        -- seen or not: its route ends before the gap, and the LOD 0 model it becomes looks the same
        T.demote[#T.demote + 1] = c
        st.demGap = (st.demGap or 0) + 1; c.demWhy = 'road graph gap'
      elseif resident and not want[c] and not c.bubble and M.rankTime(c) > v.demoteAt_s
        and not (spare and pc and abs(c.s - pc.s) < ((c.s - pc.s) * (pm and pm.sign or 1) >= 0 and v.spareKeepAhead_m
          or v.spareKeepBehind_m)) then
        local hidden = not shielded
        -- 2026-12-04 jam runs: reach wobbles in a queue (11.7 s, then 3.5 s two seconds later): a car is sent back for
        -- 'far' only once it has stayed far for farHold_s
        c.farSince = c.farSince or now
        if hidden and now - c.farSince >= v.farHold_s then
          T.demote[#T.demote + 1] = c; st.demFar = (st.demFar or 0) + 1; c.demWhy = 'far'
        end
      else
        c.farSince = nil
      end
    end
  end
  local freeSlots = ctx.freeSlots or 0
  local demoting = {}
  for _, c in ipairs(T.demote) do demoting[c] = true end
  -- 3) promotions: bubble cars first and forced (several per frame); others one per frame at a hidden moment
  local promoted, promotedBubble, evicted = 0, 0, 0
  local overlapForced, inside, touching, plainRefused = {}, {}, {}, {}
  if pc and own and not tg.freezeTiers then
    local pb = { x = p.x, y = p.y, dx = p.dx, dy = p.dy, len = pc.len, width = pc.width or 1.9 }
    for _, c in ipairs(cands) do
      if c.tier ~= 'real' and (c.gap or huge) < 3 and ctx.posOf then
        local x, y, _, dx, dy = ctx.posOf(c, p.cw)
        -- (inside: every car this near, not only the padded overlaps, contrarian on the round 8 code #1)
        inside[c] = M.insideHim(c, ctx) or nil
        touching[c] = M.touchingHim(c, ctx) or nil
        if x and M.overlap(pb, { x = x, y = y, dx = dx, dy = dy, len = c.len, width = c.width }, v.overlapPad_m)
          or inside[c] or touching[c] then
          overlapForced[c] = true
        end
        -- a plain bind (full spacing) would be refused for him: such a car is bound forced, the way insideHim measures
        -- it (contrarian on the round 13 plan #1; not every car with gap < 3, which took in cars two lanes over:
        -- round 13 code #2)
        if x and M.overlap(pb, { x = x, y = y, dx = dx, dy = dy, len = c.len, width = c.width },
          v.realSpacing_m / 2, v.realSideGap_m / 2) then
          plainRefused[c] = true
        end
      end
    end
  end
  for _, c in ipairs(cands) do
    -- urgent (bubble, guard, overlapping): first for a free slot, swapped even in view. Must (round 2, contrarian on
    -- the plan #5): urgent and reached within mustReach_s (box reach) or overlapping: may take ANY soft body's slot.
    -- In a jam the bubble held 6-10 cars against 5 slots, every slot full of bubble cars, so the car about to be hit
    -- got none
    local urgent = (c.bubble or overlapForced[c]) and not blocked[c]
    local wr = urgent and M.worldReach(c, ctx, c.cwId) or huge
    local must = urgent and (overlapForced[c] or wr < v.mustReach_s)
    local wanted = want[c] or urgent
    -- (a soft body handed back hidden against him is not promoted again while it is hidden: contrarian on the round 4
    -- code #3, it came straight back stalled against him)
    -- (not on a stretch BeamNG.Earth did not build: no road for a soft body there, lanefix.unbuilt)
    if wanted and c.tier ~= 'real' and not c.promoting and not c.unbuilt and not (c.gaveWay and (c.handedBackHidden or inside[c]
      or c.bindFailAt and now - c.bindFailAt < 1.0)) then
      -- a bind that failed because its spot was taken waits a moment before the next try (and takes no slot from
      -- another real car meanwhile): 0.8.1-test tried again every frame. A must car about to be reached tries again
      -- at once (forceRetry_s, box reach: contrarian review 2 #3, the lane reach < 3 s undid every cooldown)
      -- (a car whose bind is refused for him is never queued: it took the free slot every frame from the car he was
      -- closing on, contrarian on the round 10 code #1)
      local cooling = inside[c] or c.retryAt and now < c.retryAt and not overlapForced[c]
        and not (must and wr <= v.forceRetry_s)
      local x, y, z = 0, 0, 0
      if ctx.posOf then x, y, z = ctx.posOf(c, p.cw) end
      local inView, dist = true, 0
      if ctx.cam and x then inView, dist = view(ctx.cam, x, y, z + 0.8) end
      local hidden = (not inView) or dist > v.hiddenDist_m
      -- (a car this near is always a forced bind: insideHim measures it that way, and a plain bind checked the wider
      -- spacing and was refused for him, contrarian on the round 13 plan #1)
      local forced = urgent or (c.reachT or huge) <= v.forceAt_s or plainRefused[c]
      -- about to be hit (within giveWay_s): no per-frame cap on evictions or promotions (contrarian on the round 4
      -- code #4: the third car in a frame gave way while soft bodies he was not touching were there)
      local imminent = must and (overlapForced[c] or wr < v.giveWay_s)
      -- a slot freed for another car about to be hit is kept for it (round 4 #5)
      local reservedOthers = 0
      for rc, untilT in pairs(T.reserved) do
        if rc ~= c and untilT > now and rc.tier ~= 'real' and not rc.removed then reservedOthers = reservedOthers + 1
        elseif untilT <= now or rc.tier == 'real' or rc.removed then T.reserved[rc] = nil end
      end
      local slot = freeSlots > reservedOthers
      c.promoteForced = forced and true or false    -- real.bind: any stand-in that is not 'never' will do
      -- (no soft body given up for a car inside him: it gives way below, the slot would be freed for nothing:
      -- contrarian on the round 7 code #2)
      if not slot and not tg.noDemotions and not cooling and not inside[c]
        and (not must or imminent or evicted < v.bubblePromotionsPerFrame) then
        -- free one. Hard rule (owner 2026-12-04): the player never touches a model car, and the physics cap is never
        -- exceeded. Every soft body has a priority: how soon the player can reach it (the smaller of the lane reach
        -- and the world-space time to contact, this frame). A car that must be real takes the slot of the soft body
        -- with the LOWEST priority, whatever it is: in the bubble, just swapped in, a wreck (0.9.3 held those, and
        -- with every slot held the player drove into 8 model cars in the contact-i405 run). A soft body touching the
        -- player, or one he reaches about as soon (evictMargin_s), keeps its slot.
        -- Any other car only takes the slot of an unwanted incumbent, or one whose reach is clearly larger.
        -- Priorities are the box reach alone (contrarian on the round 2 plan #1: the lane reach is 0 for every car
        -- beside him in the next lane, so a min with it kept them all). A soft body swapped in less than
        -- minResidency_s ago goes only for a car reached clearly sooner (2 x the margin: no churn).
        local worst, wk, wShield = nil, -huge, true
        local ck = wr
        for r in pairs(T.real) do
          if not demoting[r] and r ~= c then
            local k
            local sh = false
            if must then
              local rk = M.heldReach(r, ctx, now)
              local young = now - (r.realSince or -huge) < v.minResidency_s
              -- about to be hit (owner 2026-12-04: "I want it to swap a physics model in ... there are clearly more
              -- physics cars available that you haven't hit"): any soft body he is not touching, no margin
              -- (only one he reaches LATER than this car, and never the car that displaced this one a moment ago:
              -- contrarian on the round 4 code #1, a nearer one was given up and took the slot straight back; only while
              -- it is still about as near as this car: contrarian on the round 5 code #1, a 6 s never-evict otherwise)
              local back = c.displacedBy == r and now - (c.displacedAt or -huge) < v.displacedCool_s
                and rk <= ck + v.evictMargin_s
              -- (#99 jam flicker: a car not yet within forceRetry_s takes no soft body sitting right by him: in a jam
              -- the cars ahead (reach ~1.5 s from a standstill) and the ones creeping up behind (never, then ~1 s)
              -- took each other's slot every few seconds; it gets one once it is that close, or a free one)
              local nearKeep = false
              if ck >= v.forceRetry_s and (v.holdNear_m or 0) > 0 and ctx.posOf and p and p.x and M.jamCrawl(ctx) then
                local rx, ry = ctx.posOf(r, r.cwId)
                nearKeep = rx and (rx - p.x) ^ 2 + (ry - p.y) ^ 2 < v.holdNear_m ^ 2 or false
              end
              -- (ours 2026-12-08 jam: a soft body bound 3 ms earlier was displaced again at once, two visible swaps for
              -- nothing: one younger than minResidency_s goes only for a car about to be hit)
              local fresh = young and ck >= v.giveWay_s
              if rk > 0 and not back and not nearKeep and not fresh
                and (ck < v.giveWay_s and rk > ck or rk > ck + v.evictMargin_s * (young and 2 or 1)) then
                k = rk
              end
            elseif not r.bubble and not keepWreck(r, p) and now - (r.realSince or now) >= v.displaceResidency_s then
              local rInView = false
              if r.sightShielded and ctx.cam and ctx.posOf then
                local rx, ry, rz = ctx.posOf(r, p and p.cw or r.cwId)
                if rx then rInView = view(ctx.cam, rx, ry, rz + 0.8) end
              end
              if not rInView then
                sh = r.sightShielded and true or false
                k = want[r] and (key(r) > key(c) + 1 and key(r) or -huge) or (key(r) + 100)
              end
            end
            if k and k > -huge and ((must and k > wk)
              or (not must and ((not sh and wShield) or (sh == wShield and k > wk)))) then
              worst, wk, wShield = r, k, sh
            end
          end
        end
        if worst and wk > -huge then
          T.demote[#T.demote + 1] = worst
          demoting[worst] = true
          worst.demWhy = string.format('displaced by %s%s (reach %.1f s > %.1f s)', tostring(c.id), must and ' (must)' or '',
            must and wk or (worst.reachAt == now and worst.reachT or 99), must and ck or (c.reachT or 99))
          worst.retryAt = now + v.displacedCool_s        -- and it does not come straight back
          worst.displacedBy, worst.displacedAt = c, now
          st.demDisplaced = (st.demDisplaced or 0) + 1
          if must then evicted = evicted + 1 end
          c.evictedFor = now               -- its slot comes free next frame: it does not give way meanwhile
          if imminent then T.reserved[c] = now + 0.3 end
        end
      end
      if urgent and not slot then st.bubbleWait = st.bubbleWait + 1 end
      local promotedNow = c.evictedFor == now
      local queued = false
      if tg.noPromotions then
        st.deferred = st.deferred + 0         -- promotions switched off: keep the reach information only
      elseif cooling then
        st.deferred = st.deferred + 1
      elseif slot and urgent and (imminent or promotedBubble < v.bubblePromotionsPerFrame) then
        T.promote[#T.promote + 1] = c
        c.promoting = true
        promotedNow = true
        queued = true
        T.reserved[c] = nil
        promotedBubble = promotedBubble + 1
        freeSlots = freeSlots - 1
        st.bubble = st.bubble + 1
        if not hidden then st.forced = st.forced + 1 end
        if overlapForced[c] then st.overlaps = st.overlaps + 1 end
      -- #67: a car right next to a far camera is swapped even in its view: a model that close looks worse than a swap
      elseif slot and not urgent and (forced or hidden or (c.camKey and c.camKey <= v.camForceKey_s))
        and promoted < v.maxPromotionsPerFrame then
        T.promote[#T.promote + 1] = c
        c.promoting = true
        promotedNow = true
        queued = true
        promoted = promoted + 1
        freeSlots = freeSlots - 1
        if forced and not hidden then st.forced = st.forced + 1 end
      elseif slot then
        st.deferred = st.deferred + 1
      end
      -- not real yet and close: keep clear of the player (cars behind hold back) until it is
      if (urgent or (c.reachT or huge) < v.yieldAt_s + v.forceAt_s) and not c.promoting then
        if not c.yieldTo then st.yields = st.yields + 1 end
        c.yieldTo = pc
      else
        c.yieldTo = nil
      end
      -- Last resort (round 2): the cap and the priorities left this must car no slot (or its bind keeps failing) and
      -- the player is about to drive through it (model cars have no collision): it gives way, hidden at once (no
      -- fade inside him), until he is clear of it. Counted and logged: a give-way is a visible blink, not a pass
      -- (also when it was promoted again right after a failed bind: its spot overlaps him and the bind fails every
      -- time, contrarian on the round 2 code #1)
      -- Decided on the reach without the steering margin, the same as the clearing above (contrarian on the round 3
      -- code #2: a car pacing him in the next lane gave way and came back every frame)
      local failing = c.bindFailAt and now - c.bindFailAt < 1.0
      -- A car overlapping him gives way at once even with a slot: its spot is inside him, the bind is always refused
      -- (real.blockedAt) and until then it was drawn inside him (contrarian on the round 6 code #1); it is not queued
      -- again while it overlaps him (below, the candidates)
      -- Hidden only when he drives through it (touching) or is about to (reach without steering): a car whose bind is
      -- refused ("inside", e.g. pacing him in the next lane while he drives near the line) stays drawn while nothing
      -- touches it (contrarian on the round 9 code #1: hidden in plain sight)
      if must and (not promotedNow or failing or inside[c] or touching[c]) and not c.gaveWay
        and (touching[c] or wr < v.giveWay_s and M.worldReach(c, ctx, c.cwId, true) < v.giveWay_s) then
        c.gaveWay, c.gaveWayAt = true, now
        -- a bind failing with him on its spot: not tried again while it is hidden (round 3 #7); only a car really
        -- queued this frame gives its slot back (round 4 #2: one that only evicted never took one: the cap); one drawn
        -- through him whose bind spot is clear stays queued: hidden now, a soft body there a moment later
        if queued and (inside[c] or failing or not touching[c]) then
          for k = #T.promote, 1, -1 do if T.promote[k] == c then table.remove(T.promote, k) end end
          c.promoting = nil
          freeSlots = freeSlots + 1
        end
        st.gaveWay = (st.gaveWay or 0) + 1
        diag.event('giveWay', { car = c.id, cw = c.cwId, reach = wr, nReal = T.nReal, slot = slot or nil,
          retry = cooling or nil })
      end
      -- a miss: the car is within contact distance and still not real
      if (c.gap or 1) <= 0 and c.tier ~= 'real' and not c.missCounted then
        c.missCounted = true
        st.misses = st.misses + 1
      end
    elseif c.yieldTo and not wanted then
      c.yieldTo = nil
    end
    -- a car whose bind is pending (a parked stand-in: up to 1 s) is still drawn: hidden all the same if he drives
    -- into it meanwhile (contrarian on the round 10 code #2: 45 frames drawn through him); the bind goes on
    if c.promoting and c.tier ~= 'real' and not c.gaveWay and p and (touching[c] or M.touchingHim(c, ctx)
      or M.worldReach(c, ctx, c.cwId) < v.giveWay_s and M.worldReach(c, ctx, c.cwId, true) < v.giveWay_s) then
      c.gaveWay, c.gaveWayAt = true, now
      st.gaveWay = (st.gaveWay or 0) + 1
      diag.event('giveWay', { car = c.id, cw = c.cwId, nReal = T.nReal, binding = true })
    end
  end
  -- guard cars on another carriageway yield to the player's stand-in there, not to his model car (other s)
  if p then
    for _, c in ipairs(cands) do
      local g = c.guardProxy
      if g and g.at == now and c.cwId ~= p.cw and c.tier ~= 'real' then c.yieldTo = g
      elseif c.yieldTo and c.yieldTo == pc and c.cwId ~= p.cw then c.yieldTo = nil end
    end
  end
  T.nReal = nReal
  return T
end

-- Engine callbacks: keep T.real in sync with what actually happened.
function M.onPromoted(T, c, now)
  c.promoting = nil
  c.tier, c.pinned, c.realSince, c.yieldTo, c.retryAt = 'real', true, now, nil, nil
  T.real[c] = true
  T.stats.promotions = T.stats.promotions + 1
end
M.RETRY_BLOCKED_S = 0.3
function M.onPromoteFailed(T, c, why, now)
  c.promoting = nil
  c.bindFailAt = now
  local sWhy = why and tostring(why) or ''
  if (sWhy:find('blocked', 1, true) or sWhy:find('dead-end', 1, true)) and now then
    c.retryAt = now + M.RETRY_BLOCKED_S
  end
end
function M.onDemoted(T, c, now)
  c.wrLow, c.wrLowAt = nil, nil                -- a held priority is not carried into its next stint (#99)
  T.real[c] = nil
  c.pinned, c.realSince, c.vid, c.sightAt, c.sightShielded = false, nil, nil, nil, nil
  c.tier = 'micro'
  c.demotedAt = now
  T.stats.demotions = T.stats.demotions + 1
end

-- Puppets: every model car (any carriageway) not real is scored by screen size; the top K get meshes.
-- ctx.all = array of { car, cwId, x, y, z } with render positions; returns the set of puppet cars.
function M.updatePuppets(T, ctx)
  local v = config.v
  local K = config.puppetBudget()
  local cam = ctx.cam
  local scored = T._scored or {}
  T._scored = scored
  local n = 0
  local pcw = ctx.player and ctx.player.cw
  for _, e in ipairs(ctx.all) do
    local c = e.car
    if c.tier ~= 'real' and c.tier ~= 'player' then
      local inView, d = true, 0
      if cam then inView, d = view(cam, e.x, e.y, e.z + 0.8) end
      local w = inView and 1 or v.offscreenWeight
      if pcw and e.cwId ~= pcw then w = w * v.opposingWeight end
      if d <= v.puppetRange_m * w then
        local score = w * c.len / max(d, 1)
        if c.tier == 'puppet' or c.tier == 'near' then score = score * (1 + v.puppetHysteresis) end
        n = n + 1
        local sc = scored[n]
        if not sc then sc = {}; scored[n] = sc end
        sc.c, sc.score, sc.d, sc.w = c, score, d, w
      end
      c.camD = d
    end
  end
  for i = n + 1, #scored do scored[i] = nil end
  table.sort(scored, function(a, b) return a.score > b.score end)
  local set = {}
  local np = 0
  for i = 1, min(K, n) do set[scored[i].c] = true; np = np + 1 end
  T.puppets, T.nPuppets = set, np
  T.puppetFarthest = 0
  for i = 1, min(K, n) do T.puppetFarthest = max(T.puppetFarthest, scored[i].d) end
  return set
end

-- LOD 0 (0.8): of the puppets just chosen, the nearCap with the largest screen size inside nearRange_m (x the same
-- weights, x rangeScale under load) are drawn with the game's simplified traffic model instead of our lookalike.
-- A near car keeps its model until nearHysteresis past the range. canDraw(car) says whether a model is ready for the
-- car (not for a semi: the game has no simplified one). keep = cars that must stay LOD 0 (just demoted from soft
-- body): they go first and count against the cap. Run right after updatePuppets. Returns the set.
-- 0.9.2 (run 20261203_054930_loadi405, a jam): the slots go NEAREST FIRST, by camera distance (a near car's distance
-- counts nearHysteresis less, so two cars at about the same distance do not trade the model every frame). By screen
-- size alone, a car right beside the player, partly off screen (offscreenWeight), lost its slot to cars farther ahead
-- and was drawn as LOD 1 five metres away.
function M.updateNear(T, canDraw, rangeScale, keep)
  local v = config.v
  local set, n = {}, 0
  T.near, T.nNear, T.nearFarthest = set, 0, 0
  local cap = config.nearBudget()
  if cap <= 0 then return set end
  local range = v.nearRange_m * (rangeScale or config.rangeScale())
  T.nearRange = range
  local puppets = T.puppets or {}
  for _, c in ipairs(keep or {}) do
    if n < cap and not set[c] and (not canDraw or canDraw(c)) then set[c] = true; n = n + 1 end
  end
  local cand = T._nearCand or {}
  T._nearCand = cand
  local m = 0
  for _, sc in ipairs(T._scored or {}) do
    local c = sc.c
    if puppets[c] and not set[c] then
      local hy = c.tier == 'near' and (1 + v.nearHysteresis) or 1
      if sc.d <= range * (sc.w or 1) * hy or sc.d <= range * 0.5 then
        m = m + 1
        local e = cand[m]
        if not e then e = {}; cand[m] = e end
        e.c, e.d, e.k = c, sc.d, sc.d / hy
      end
    end
  end
  for i = m + 1, #cand do cand[i] = nil end
  table.sort(cand, function(a, b) return a.k < b.k end)
  for i = 1, m do
    if n >= cap then break end
    local e = cand[i]
    if not canDraw or canDraw(e.c) then
      set[e.c] = true
      n = n + 1
      T.nearFarthest = max(T.nearFarthest, e.d)
    end
  end
  T.nNear = n
  return set
end

return M
