-- hwTraffic micro: car-following (IDM) and lane changing (MOBIL) for every model car inside the micro window of
-- one carriageway, ported from the Freeway Traffic Lab (dashboard/sim.js) with the same parameters. Adds what the
-- game needs: a moving window coupled to the macro cells, on-ramp (acceleration lane) and off-ramp (deceleration
-- lane) zones from the corridor, pinned cars (the player and real cars, moved by physics, seen by everyone),
-- a lateral lane-change profile for drawing, yielding, and a density cap next to the player. Pure Lua.
-- Lanes: 0 is the rightmost lane, -1 is the ramp lane right of lane 0 (only inside a ramp zone).
local config = require('hwTraffic/config')
local corridor = require('hwTraffic/corridor')
local cars = require('hwTraffic/cars')
local geo = require('hwTraffic/geo')
local lanefix = require('hwTraffic/lanefix')
local signals = require('hwTraffic/signals')

local M = {}

local min, max, abs, floor, huge, sqrt = math.min, math.max, math.abs, math.floor, math.huge, math.sqrt
local GOLD = 0.6180339887          -- impostors.lua's per-cell offset (the same cars in LOD 2 and in the window)

function M.new(cw, seed)
  return { cw = cw, cars = {}, by = {}, t = 0, r = cars.rng(seed or 7), blocks = {}, slow = {},
    sA = nil, sB = nil, wa = nil, wb = nil, ghost = {}, eased = {}, decided = {},
    stats = { lc = 0, inserted = 0, rampIn = 0, exited = 0, leftWindow = 0, spawned = 0, returned = 0,
      capped = 0, insertFail = 0, forcedMerge = 0 },
    -- semi share from the road's data (usdata demand), else config.v.truckShare
    truckShare = cw and cw.spec and cw.spec.demand and cw.spec.demand.truckShare or nil }
end

-- ------------------------------------------------------------------ geometry helpers
local function cellOf(cw, s)
  local c = cw.cells
  return max(1, min(c.n, floor(s / c.len) + 1))
end

local function lanesAt(cw, s) return cw.cells.lanes[cellOf(cw, s)] end

-- the stretch of ramp j where lane -1 exists: the game's ramp lane where Earth draws one (lanefix.rampZone), else
-- ours (on-ramps: the acceleration lane after the merge; off-ramps: the deceleration lane up to 40 m past the diverge)
local function zoneOf(cw, r, j)
  local z0, z1 = lanefix.rampZone(cw, j)
  if z0 then return z0, z1 end
  if r.kind == 'on' then return r.s, r.s + r.length end
  return r.s - r.length, r.s + 40
end
M.zoneOf = zoneOf

-- ramp zone holding s for lane -1: returns ramp, index, zone start, zone end
local function rampZone(cw, s)
  for j, r in ipairs(cw.ramps) do
    local z0, z1 = zoneOf(cw, r, j)
    if s >= z0 and s <= z1 then return r, j, z0, z1 end
  end
  return nil
end
M.rampZone = rampZone
M.MERGE_EARLY_M = 20

-- where an exiting car must be off lane 0 by (the diverge), and where it is gone: 30 m past the diverge, or where the
-- game's ramp it rode off on ends (lanefix.rampZone)
local function exitS(cw, j)
  local r = cw.ramps[j]
  local _, z1 = lanefix.rampZone(cw, j)
  return r.s, z1 or r.s + 30
end
M.exitS = exitS

-- Lane count blended over 120 m around a cell boundary where it changes, for lateral positions only: with the
-- integer count every car jumped half a lane sideways at each change of the OSM lanes tag (seen as weaving).
local function lanesSmooth(cw, s)
  local c = cw.cells
  local k = floor(s / c.len + 0.5)
  local L = c.lanesRef or c.lanes                  -- the through lanes stay put past an auxiliary lane (corridor)
  local a, b = L[max(1, min(c.n, k))], L[max(1, min(c.n, k + 1))]
  if a == b then return a end
  local t = max(0, min(1, (s - (k * c.len - 60)) / 120))
  t = t * t * (3 - 2 * t)
  return a + (b - a) * t
end
M.lanesSmooth = lanesSmooth

-- Lateral offset of a lane at s (lane -1 is one lane right of lane 0).
-- The player passing a slow edge lane fast, near its outer side, is beside it on the shoulder even where our line
-- sits a metre or two off the game's road (in-game run 2026-12-03, I-405: the right shoulder was read as lane 0 and
-- the queue he passed was swapped in and out, 19 soft-body crashes). Called after pin for the player only.
M.PASS_MS = 8          -- faster than every car in the edge lane beside him by this much
M.PASS_U = 0.25        -- and within this many lane widths of the outer line (or past it)
function M.passingShoulder(ms, d)
  if d.shoulder or not d.u or (d.v or 0) < M.PASS_MS then return d.shoulder end
  local n = d.nLanes or 1
  local edge
  if d.u <= -0.5 + M.PASS_U then edge = 0 elseif d.u >= n - 0.5 - M.PASS_U then edge = n - 1 else return nil end
  local seen = false
  for _, c in ipairs(ms.cars) do
    if c ~= d and c.lane == edge and not c.shoulder and abs(c.s - d.s) < 30 then
      if c.v > d.v - M.PASS_MS then return nil end
      seen = true
    end
  end
  if seen then d.shoulder, d.lane = true, edge end
  return d.shoulder
end

function M.laneLat(cw, lane, s)
  return corridor.laneOffset(lane, lanesSmooth(cw, s))
end

-- ------------------------------------------------------------------ IDM
local delta = 4
local function idm(d, v, s, vl, v0)
  local acc = d.a * (1 - (v / max(v0, 0.1)) ^ delta)
  if s then
    local ss = d.s0 + max(0, v * d.T + v * (v - vl) / (2 * sqrt(d.a * d.b)))
    acc = acc - d.a * (ss / max(s, 0.1)) ^ 2
  end
  return max(acc, -9)
end
M.idm = idm

-- the lane a car changing lane is still partly in (#103), or nil
function M.leavingLane(ms, c)
  local pl = c.lcT and c.lcPrevLane
  if pl and pl ~= c.lane and pl >= 0 and ms.cw and c.lat
    and abs(c.lat - M.laneLat(ms.cw, pl, c.s)) < (config.v.laneWidth_m + (c.width or 1.9)) / 2 then return pl end
  return nil
end

-- lane lists sorted by s
function M.sortLanes(ms)
  local by = ms.by
  for k in pairs(by) do by[k] = nil end
  for _, c in ipairs(ms.cars) do
    if not c.shoulder then                         -- a car on the shoulder is in no lane (M.pin)
      local l = by[c.lane]
      if not l then l = {}; by[c.lane] = l end
      l[#l + 1] = c
      -- (#103 owner 2026-12-06, stop and go: "some models can pass through each other"): a car changing lane is still
      -- partly in the lane it left until the change is done, so it stays in that lane's list too: the car behind it
      -- there keeps following it (with the lateral speed tied to forward speed, #100, a change at a crawl takes long)
      -- (only while its body still reaches into that lane: a ghost to the end of the change put it in the old lane's
      -- list 3.4 m clear of it, test_shoulder_probe)
      local pl = M.leavingLane(ms, c)
      if pl then
        local o = by[pl]
        if not o then o = {}; by[pl] = o end
        o[#o + 1] = c
      end
    end
  end
  for _, l in pairs(by) do table.sort(l, function(a, b) return a.s < b.s end) end
  return by
end

-- leader and follower of position s in a sorted lane list, excluding self
local function neigh(arr, s, self)
  if not arr then return nil, nil end
  local lo, hi = 1, #arr + 1
  while lo < hi do
    local m = floor((lo + hi) / 2)
    if arr[m].s <= s then lo = m + 1 else hi = m end
  end
  local lead = arr[lo]
  if lead == self then lead = arr[lo + 1] end
  local fi = lo - 1
  if arr[fi] == self then fi = fi - 1 end
  return lead, arr[fi]
end
M.neigh = neigh

local function blockAhead(ms, lane, s, range)
  local best
  for _, b in ipairs(ms.blocks) do
    if b.lane == lane and b.s1 > s and b.s0 - s < range and (not best or b.s0 < best.s0) then best = b end
  end
  return best
end

-- where lane `lane` ends ahead of s (a lane drop), within range; nil if it continues
local function laneEndAhead(ms, lane, s, range)
  if lane < 0 then return nil end
  local cw = ms.cw
  local c = cw.cells
  local i0 = cellOf(cw, s)
  local i1 = cellOf(cw, s + range)
  for i = i0, i1 do
    if c.lanes[i] <= lane then return (i - 1) * c.len end
  end
  return nil
end

-- (our build) a driver's desired speed at s: v0f x the posted limit x overPosted (free flow runs a little over the
-- limit), never more than overMax_kmh over the limit. Was v0f x vf / 1.1, a leftover from when vf was posted x 1.1:
-- with vf at posted x 1.04 (and capped at vf_kmh x 1.15 = 124 km/h) a v0f 1 driver ran 104 on a 110 road and 113 on
-- a 130 one, while Traffic driver styles' normal ones (v0f 1.19) ran +25 km/h where the limit was low.
function M.postedAt(cw, s)
  local c = cw.cells
  local i = cellOf(cw, s)
  local p = c.posted and c.posted[i]
  return p or (c.vf[i] or c.vf[1]) / config.v.overPosted
end
function M.desiredV(cw, s, v0f)
  local v = config.v
  local posted = M.postedAt(cw, s)
  local v0 = (v0f or 1) * posted * v.overPosted
  local over = v.overMax_kmh
  if over and over >= 0 then v0 = min(v0, posted + over / 3.6) end
  return v0
end

local function v0At(ms, d)
  if d.slowV then return d.slowV end
  local v0 = M.desiredV(ms.cw, d.s, d.v0f)
  for _, b in ipairs(ms.blocks) do
    if d.lane ~= b.lane and d.s > b.s0 - 150 and d.s < b.s1 + 50 then return v0 * 0.7 end   -- rubbernecking
  end
  return v0
end

local function laneOK(ms, lane, s)
  if lane == -1 then return rampZone(ms.cw, s) ~= nil end
  if lane < 0 or lane >= lanesAt(ms.cw, s) then return false end
  for _, b in ipairs(ms.blocks) do
    if b.lane == lane and s > b.s0 - 6 and s < b.s1 + 6 then return false end
  end
  return true
end
M.laneOK = laneOK

-- acceleration of driver d placed in lane at s with speed v
local function accIn(ms, d, lane, s, v, by, anticipate)
  local v0 = v0At(ms, d)
  local lead = neigh(by[lane], s, d)
  local gap, vl
  if lead then gap, vl = lead.s - lead.len - s, lead.v
  elseif ms.edgeV and ms.sB and lane >= 0 then
    -- past the window's downstream end the road is macro cells: when they are slow (a queue the window runs into),
    -- the first car of each lane follows a stand-in car that keeps their speed, at the gap a driver keeps at it
    gap, vl = ms.sB - s + d.s0 + ms.edgeV * d.T, ms.edgeV
  end
  -- obstacles: blocks, the end of a dropped lane, the end of an on-ramp acceleration lane
  local b = blockAhead(ms, lane, s, 1e9)
  if b then local so = max(b.s0, s + 0.5) - s; if not gap or so < gap then gap, vl = so, 0 end end
  local le = laneEndAhead(ms, lane, s, 400)
  if le then local so = max(le, s + 0.5) - s; if not gap or so < gap then gap, vl = so, 0 end end
  -- (our build) a red light (or a yellow it can stop for): a standing car at the stop line (signals.lua)
  if lane >= 0 then
    local sl = signals.stopFor(ms.cw, d, s, v)
    if sl then local so = max(sl - s, 0.5); if not gap or so < gap then gap, vl = so, 0 end end
  end
  if lane == -1 then
    local r, _, _, z1 = rampZone(ms.cw, s)
    if r and r.kind == 'on' and s > z1 - 120 then
      local so = z1 - s
      if not gap or so < gap then gap, vl = max(so, 0.5), 0 end
    end
  end
  if anticipate and gap then
    -- reaction delay, made up for by looking ahead (Human Driver Model; traffic-lab sim.js): the driver acts on the
    -- gap and own speed it expects one delay from now
    local tau = config.v.reaction_s * config.v.anticipation
    if tau > 0 then
      gap = max(0.1, gap - (v - (vl or 0)) * tau)
      v = max(0, v + (d.acc or 0) * tau)
    end
  end
  -- (our build) moving off (from a light, a queue): under launchV_ms with the car ahead pulling away (or nothing ahead)
  -- a driver accelerates up to launchA_f harder and closes up to launchT_f of his time gap, fading out with speed. The
  -- highway IDM (1.3 m/s^2, 1.2 s) let a queue go on green one car after another, slowly (the player, 2026-12-07)
  -- Only on roads with traffic lights: on a motorway it made stop-and-go waves run upstream at 36 km/h, where
  -- NGSIM has 14-32 (test_waves)
  local dm = d
  local cv = config.v
  local lit = ms.cw and ms.cw.signals and #ms.cw.signals > 0
  if lit and cv.launchV_ms and v < cv.launchV_ms and (not gap or (vl or 0) >= v - 0.3) then
    local k = 1 - v / cv.launchV_ms
    dm = { a = d.a * (1 + (cv.launchA_f - 1) * k), b = d.b, T = d.T * (1 - (1 - cv.launchT_f) * k), s0 = d.s0 }
  end
  local acc = idm(dm, v, gap, vl or 0, v0)
  -- zipper: lane-0 drivers in an on-ramp zone ease off (max 1.5 m/s^2) for a ramp car just ahead of them
  -- that is still moving (> 5 m/s). Easing off for a ramp car stopped in the queue jammed lane 0 for good: lane 0
  -- stopped behind the queue, the queue never found a gap, lanes 1-2 ran on (capture feedback: "the right two
  -- lanes always fill up"; near capacity L0/L1/L2 37/22/13 cars per 400 m before, 14/13/11 after).
  if lane == 0 and by[-1] then
    local rl = neigh(by[-1], s, d)
    if rl then
      local g = rl.s - rl.len - s
      local r = rampZone(ms.cw, rl.s)
      if r and r.kind == 'on' and g > 0 and g < 60 and (not gap or g < gap) and rl.wantsIn and rl.v > 5
        and rl.s >= r.s - M.MERGE_EARLY_M then                -- (not one still on the game's ramp, ramp code 2 #1)
        local c = idm({ a = d.a, b = d.b, T = d.T * 0.5, s0 = d.s0 * 0.5 }, v, g, rl.v, v0)
        acc = min(acc, max(c, -1.5))
      end
    end
  end
  -- courtesy: a courteous driver eases off for a car just ahead in the next lane that must get out of its lane
  if d.courteous and lane >= 0 then
    for _, al in ipairs({ lane - 1, lane + 1 }) do
      local arr = by[al]
      if arr then
        local m = neigh(arr, s, d)
        if m and m.wantsMerge and m.wantsMerge > 0 and not m.pinned then
          local g = m.s - m.len - s
          if g > d.s0 + 1.5 and g < 45 then
            local c = idm({ a = d.a, b = d.b, T = d.T * 0.4, s0 = d.s0 * 0.5 }, v, g, m.v, v0)
            acc = min(acc, max(c, -2.5))
          end
        end
      end
    end
  end
  -- yield: a car that should be real but has no slot keeps clear of the player
  -- #97 (owner, I-405 Bellevue: stopped in a through lane, "cars aren't driving around me"): the yield held a car in
  -- the NEXT lane behind the stopped player as if he were in its own lane. One that could not be swapped (a gap in the
  -- game's road graph) stood there for good, and its whole lane queued behind it. A player standing still (under
  -- YIELD_STILL_MS) holds back only a car whose path his body covers; the others drive past him.
  local yp = d.yieldTo
  if yp and (yp.v or 0) < M.YIELD_STILL_MS and yp.lat and d.lat
    and math.abs((d.lat or 0) - yp.lat) > ((d.width or 1.9) + (yp.width or 1.9)) / 2 + M.YIELD_SIDE_M then
    yp = nil
  end
  if yp then
    local p = yp
    if p.s > s then
      local g = p.s - p.len - s - config.v.contactGap_m * 0.5
      acc = min(acc, idm(d, v, max(g, 0.5), p.v, v0))
    end
  end
  return acc
end
M.accIn = accIn

-- ------------------------------------------------------------------ lane changes (MOBIL)
local function exitRamp(ms, d)
  if not d.exitJ then return nil end
  return ms.cw.ramps[d.exitJ]
end

-- (our build, Traffic driver styles' passing rule) a car with someone much faster closing on it in its own lane
-- (holdFaster_kmh or more, within holdGap_m + holdLead_s of closing) does not pull out to pass: that one is about to
-- pass himself, and both pulling out at once is the crash (the player at 183 km/h, in game 2026-11-30 16:48)
function M.fasterBehind(ms, d, lane, by)
  local v = config.v
  local _, f = neigh(by[lane], d.s, d)
  if not f then return false end
  local closing = (f.v or 0) - (d.v or 0)
  if closing < (v.holdFaster_kmh or 15) / 3.6 then return false end
  local gap = d.s - d.len - f.s
  return gap < (v.holdGap_m or 30) + closing * (v.holdLead_s or 6)
end

-- (our build) gap acceptance on top of MOBIL's braking test: a driver moves over only with time to spare behind him
-- (the new follower's speed x lcRearT_s, and lcTTC_s for every m/s it closes), and ahead (his speed x lcFrontT_s);
-- in front of the player (and the game's cars pinned in) lcPlayerT_s and at least lcPlayerMin_m. MOBIL alone let a
-- car in with 1 m to spare as long as the one behind could brake at 4 m/s^2, and in front of the player at 8 m
-- whatever the speed: cars threw themselves under each other and under the player (the player, 2026-12-07).
-- A forced change (merge, lane end, exit) takes half; a reckless driver 0.7 of it.
function M.gapsOk(d, nfoll, nlead, gapF, gapL, forced)
  local v = config.v
  if not v.lcRearT_s then return true end
  local f = forced and 0.5 or 1
  if d.tds and d.tds.style == 'reckless' then f = f * 0.7 end
  local s0 = d.s0 or 2
  if nfoll then
    local fv = nfoll.v or 0
    local closing = max(0, fv - (d.v or 0))
    local need
    if nfoll.pinned or nfoll.tier == 'player' then
      need = max(v.lcPlayerMin_m * (forced and 0.6 or 1), fv * v.lcPlayerT_s * f) + closing * v.lcTTC_s
    else
      need = s0 + (fv * v.lcRearT_s + closing * v.lcTTC_s) * f
    end
    if gapF < need then return false end
  end
  if nlead then
    local lv = nlead.v or 0
    local closing = max(0, (d.v or 0) - lv)
    local need = s0 + ((d.v or 0) * v.lcFrontT_s + closing * v.lcTTC_s * 0.5) * f
    if (nlead.pinned or nlead.tier == 'player') then need = max(need, v.lcPlayerMin_m * 0.6) end
    if gapL < need then return false end
  end
  return true
end

local function mobil(ms, d, by)
  local v = config.v
  if d.slowV or d.pinned or d.lcT then return end
  local exS0 = d.exitJ and ms.cw.ramps[d.exitJ] and exitS(ms.cw, d.exitJ)
  local urgent0 = (d.wantsMerge or 0) > 0 or d.lane == -1 or (exS0 and exS0 - d.s < 1500 and exS0 > d.s)
  if d.lcCool > 0 and not urgent0 then return end
  local cur = d.lane
  local aCur = accIn(ms, d, cur, d.s, d.v, by)
  local ex = exitRamp(ms, d)
  local best, bestGain = nil, 0
  local opts = cur == -1 and { 0 } or { cur - 1, cur + 1 }
  local exS = ex and exitS(ms.cw, d.exitJ)
  local urgent = (d.wantsMerge or 0) > 0 or cur == -1 or (exS and exS - d.s < 1500 and exS > d.s)
  for _, nl in ipairs(opts) do
    local ok = laneOK(ms, nl, d.s)
    -- no going back to the lane just left (discretionary changes only): stops the left-right-left weave
    if ok and not urgent and d.lcPrevLane == nl and ms.t - (d.lcAt or -1e9) < v.lcNoReturn_s then ok = false end
    if ok and not urgent and cur >= 0 and nl > cur and M.fasterBehind(ms, d, cur, by) then ok = false end
    local rz = nl == -1 and rampZone(ms.cw, d.s)
    if nl == -1 and (not rz or rz.kind ~= 'off' or not ex or rz ~= ex) then ok = false end
    -- (not past our own zone's end, 40 m past the diverge: where a zone grew onto the game's ramp, that runs off over
    -- the gore, contrarian on the ramp code 2 #2)
    if nl == -1 and ok and d.s > rz.s + 40 then ok = false end
    if cur == -1 and nl == 0 then
      local r = rampZone(ms.cw, d.s)
      if r and r.kind == 'off' then ok = false end      -- an exiting car stays out
      -- (an on-ramp car on the game's ramp before our merge node is on a road of its own: no merge across the grass,
      -- contrarian on the ramp code 2 #1)
      if r and r.kind == 'on' and d.s < r.s - M.MERGE_EARLY_M then ok = false end
    end
    if ok then
      local nlead, nfoll = neigh(by[nl], d.s, d)
      local gapF = nfoll and (d.s - d.len - nfoll.s) or 1e9
      local gapL = nlead and (nlead.s - nlead.len - d.s) or 1e9
      local urg = d.wantsMerge or 0
      -- (our build) a discretionary change asks the new follower for no more than bSafeDisc_ms2
      local bSafe = (urgent or not v.bSafeDisc_ms2) and (v.bSafe_ms2 + 4 * urg) or v.bSafeDisc_ms2
      if gapF >= 1 - 0.5 * urg and gapL >= 1 - 0.5 * urg and (nl == -1 or cur == -1
        or M.gapsOk(d, nfoll, nlead, gapF, gapL, urgent)) then
        local aNew = accIn(ms, d, nl, d.s, d.v, by)
        local aNF, aNFnew = 0, 0
        local safe = aNew >= -bSafe
        if nfoll and safe then
          aNF = accIn(ms, nfoll, nl, nfoll.s, nfoll.v, by)
          aNFnew = idm(nfoll, nfoll.v, gapF, d.v, v0At(ms, nfoll))
          if aNFnew < -bSafe then safe = false end
          if nfoll.pinned and gapF < 8 then safe = false end      -- never cut in tight in front of the player
        end
        if safe then
          local _, ofoll = neigh(by[cur], d.s, d)
          local dOF = 0
          if ofoll then
            local aOF = accIn(ms, ofoll, cur, ofoll.s, ofoll.v, by)
            local olead = neigh(by[cur], d.s + 0.01, d)
            local sOF = olead and (olead.s - olead.len - ofoll.s) or nil
            dOF = idm(ofoll, ofoll.v, sOF, olead and olead.v or 0, v0At(ms, ofoll)) - aOF
          end
          local bias
          local blk = blockAhead(ms, cur, d.s, 400)
          local le = laneEndAhead(ms, cur, d.s, 600)
          if cur == -1 then
            local r, _, z0, z1 = rampZone(ms.cw, d.s)
            if r then
              local m0 = max(z0, r.s)                                           -- (our merge node, ramp code 2 #1)
              bias = 2 + 4 * max(0, (d.s - m0) / max(1, z1 - m0))             -- must merge
            else
              -- no ramp lane here any more (an estimated road traced again with other ramps, mapstream.lua): merge
              -- now; the move step forces it in if it cannot
              bias = 6
            end
          elseif nl == -1 then
            bias = 5                                                            -- take the exit
          elseif blk then
            bias = 3 + 3 * max(0, 1 - (blk.s0 - d.s) / 400)                     -- leave a blocked lane
          elseif le then
            bias = (nl < cur) and (3 + 3 * max(0, 1 - (le - d.s) / 600)) or -5  -- leave a dropped lane
          elseif blockAhead(ms, nl, d.s, 400) or laneEndAhead(ms, nl, d.s, 600) then
            bias = -5
          elseif exS and exS - d.s < 1500 and exS > d.s then
            bias = nl < cur and (1.5 + 3 * (1 - (exS - d.s) / 1500)) or -3      -- get right for the exit
          else
            local rz0 = rampZone(ms.cw, d.s + 100)
            if rz0 and rz0.kind == 'on' and cur == 0 and nl == 1 and by[-1] and #by[-1] > 0 then
              bias = v.courtesy                                                 -- make room for merging cars
            elseif rz0 and rz0.kind == 'on' and nl == 0 then
              bias = -v.courtesy
            else
              local kr = d.keepRight or v.keepRight                            -- (a driver's own: tdscompat)
              bias = nl < cur and kr or -kr
            end
          end
          -- issue #71 (player: "stuck behind a slow heavy hauler, no overtaking"): following a slower car at a steady
          -- gap, IDM's acceleration is ~0 in either lane until the desired speed is far off, so a car 15-25 km/h
          -- slower than a driver wanted was never passed (gain under lcThreshold + passThreshold). A driver held
          -- below his desired speed by the car ahead, with a faster (or empty) lane beside, gets a passing bonus
          -- that grows with how much speed he is losing; full to the left (nl > cur), half to the right.
          if cur >= 0 and nl >= 0 and not blk and not le then
            local clead = neigh(by[cur], d.s, d)
            local gapC = clead and (clead.s - clead.len - d.s)
            -- (held: following it, at about its speed; a car closing on it still brakes the IDM way first)
            if clead and gapC < v.passLook_m and abs(d.v - clead.v) < 2.5 then
              local want = v0At(ms, d)
              local deficit = want > 1 and (want - clead.v) / want or 0
              if deficit > v.passDeficit and (not nlead or gapL > v.passLook_m or nlead.v > clead.v + 4) then
                bias = bias + v.passStuck * min(1, (deficit - v.passDeficit) / 0.15) * (nl > cur and 1 or 0.5)
              end
            end
          end
          local gain = aNew - aCur + (d.politeness or v.politeness) * (aNFnew - aNF + dOF) + bias - v.lcThreshold
            - ((d.v > 18 and cur ~= -1) and v.passThreshold or 0)
          if gain > bestGain then bestGain, best = gain, nl end
        end
      end
    end
  end
  if best then
    d.lcFrom = d.lat
    d.lcT = 0
    d.lcDir = best < cur and 1 or -1        -- +1 = moving right
    d.lcPrevLane, d.lcAt = cur, ms.t
    d.lane = best
    -- the next discretionary change only after this one is done plus a pause (randomised per driver)
    d.lcCool = v.laneChangeDur_s + v.lcCooldown_s * (0.7 + 0.6 * (d.lcPhase or 0.5))
    if cur ~= -1 then ms.stats.lc = ms.stats.lc + 1 end
    return true
  end
end

-- ------------------------------------------------------------------ spawning
-- Driver decides at spawn which downstream off-ramp (if any) it takes within the window's look-ahead.
local function decideExit(ms, d)
  local r = ms.r
  for j, ramp in ipairs(ms.cw.ramps) do
    if ramp.kind == 'off' and ramp.s > d.s + 150 and ramp.s < d.s + 3000 then
      local split = ramp.splitNow or ramp.split or 0.08
      if r() < split then d.exitJ = j end
      return
    end
  end
end

-- place a new car at s in lane if the equilibrium gap allows; returns the car or nil
local function tryInsert(ms, lane, s, vIns, bunched, by, car)
  -- the roll is always drawn (same random sequence with semis on or off); config.t.semis off: no semis (owner 2026-12-04)
  local semi = ms.r() < (ms.truckShare or config.v.truckShare)
  local d = car or cars.newCar(ms.r, semi and config.t.semis)
  vIns = min(vIns or 25, v0At(ms, { s = s, v0f = d.v0f, lane = lane }) * 0.95)
  local arr = by[lane]
  local lead, foll = neigh(arr, s, nil)
  if lead then
    local gap = lead.s - lead.len - s
    vIns = min(vIns, lead.v)
    if gap < d.s0 + vIns * d.T * (bunched and 0.9 or 1.05) then return nil end
  end
  if foll then
    local gap = s - d.len - foll.s
    if gap < foll.s0 + foll.v * foll.T * 0.6 then return nil end
  end
  d.s, d.sPrev, d.lane, d.v = s, s, lane, max(0, vIns); d.kPrev = nil
  d.lat = M.laneLat(ms.cw, lane, s)
  d.latPrev = d.lat
  d.born = ms.t
  -- (a car just put on the road holds its lane a moment: one that changed lane in its first step was drawn with no
  -- lateral rate to start from, a kink, test_smooth; urgent merges are not held, see mobil)
  d.lcCool = max(d.lcCool or 0, 1.0)
  d.cwId = ms.cw.id
  ms.cars[#ms.cars + 1] = d
  if arr then
    table.insert(arr, d)
    table.sort(arr, function(a, b) return a.s < b.s end)
  else by[lane] = { d } end
  decideExit(ms, d)
  return d
end
M.tryInsert = tryInsert

-- cars entering the window at its upstream edge (from macro) and from on-ramps inside the window
local function insertArrivals(ms, st, by, env)
  local v = config.v
  local cw = ms.cw
  local sA = ms.sA or 0
  local vIn = st and st.v[max(1, (ms.wa or 1) - 1)] or 25
  local tries = 0
  while st and st.pendingIn >= 1 and tries < 3 do
    tries = tries + 1
    -- the lane with the most space at the entry
    local bestL, bestS = 0, -1
    for l = 0, lanesAt(cw, sA + 1) - 1 do
      local lead = neigh(by[l], sA, nil)
      local sp = lead and (lead.s - lead.len - sA) or 1e9
      if sp > bestS then bestS, bestL = sp, l end
    end
    local d = tryInsert(ms, bestL, sA + 0.5, vIn, ms.r() < 0.3, by)
    if not d then ms.stats.insertFail = ms.stats.insertFail + 1; break end
    st.pendingIn = st.pendingIn - 1
    st.inflowToWindow = (st.inflowToWindow or 0) + 1
    ms.stats.inserted = ms.stats.inserted + 1
  end
  -- on-ramps inside the window: whole cars from the macro ramp queue
  if st then
    for j, r in ipairs(cw.ramps) do
      -- (the ramp's node in the window, as the macro leaves it to us; the car comes in where the zone starts, on the
      -- game's ramp where the zone grew onto it, or at the window's back edge: contrarian on the ramp code #3)
      if r.kind == 'on' and ms.sA and r.s >= ms.sA and r.s < ms.sB and (st.rampQ[j] or 0) >= 1 then
        local z0 = max(zoneOf(cw, r, j), ms.sA)
        if not env or not env.canSpawnAt or env.canSpawnAt(cw, z0 + 1, -1) then
          local d = tryInsert(ms, -1, z0 + 1, 0.75 * v.v0_ms, false, by)
          if d then
            d.wantsIn = true
            st.rampQ[j] = st.rampQ[j] - 1
            st.served.ramps = st.served.ramps + 1
            ms.stats.rampIn = ms.stats.rampIn + 1
          end
        end
      end
    end
  end
end

-- ------------------------------------------------------------------ window (coupling with the macro cells)
local function countCells(ms)
  local cnt = ms._cnt or {}
  ms._cnt = cnt
  for i = ms.wa or 1, ms.wb or 0 do cnt[i] = ms.ghost[i] or 0 end
  local cw = ms.cw
  for _, c in ipairs(ms.cars) do
    if not c.pinned or c.tier == 'real' then
      local i = cellOf(cw, c.s)
      if cnt[i] then cnt[i] = cnt[i] + 1 end
    end
  end
  return cnt
end

-- The macro cells inside the window take their density from the micro cars (+ ghosts).
local function macroSetWindow(ms, st)
  local cnt = countCells(ms)
  local c = ms.cw.cells
  st.windowA, st.windowB = ms.wa, ms.wb
  for i = ms.wa, ms.wb do st.k[i] = max(0, cnt[i] or 0) / c.len end   -- (a ghost can be < 0: spawnCell's offset)
end
M.macroSetWindow = macroSetWindow

-- Spawn the cars of macro cell i into the micro window (cell just entered the window).
local function spawnCell(ms, st, i, by, env, fresh)
  local cw = ms.cw
  local c = cw.cells
  local n = st.k[i] * c.len
  -- (owner 2026-12-06, 200 mph: "I see far distance cars, but they go away before I get near them"): LOD 2 draws a
  -- quiet cell's cars with a fixed per-cell offset (impostors.lua: floor(n + (i x GOLD) mod 1) whole cars), but a
  -- cell entering the window rounded to the nearest whole car: under half a car per cell (a quiet road) every cell
  -- came in empty, and at 90 m/s the player only ever met cells that entered ahead of him. The same offset now, so
  -- the window gets the cars LOD 2 showed, and, at its moving edge, on the same spots (impostors' phase).
  local u = (i * GOLD) % 1
  local whole = floor(n + u)
  local lanes = c.lanes[i]
  local s0 = (i - 1) * c.len
  local vCell = st.v[i] or 25
  -- density cap next to the player: cars over the cap stay as invisible ghosts in the cell
  local capN = huge
  if config.t.densityCap and env and env.playerS and abs(s0 + c.len / 2 - env.playerS) < config.v.densityCapZone_m + c.len then
    capN = floor(config.v.densityCap_vkl * c.len / 1000 * lanes)
  end
  local spawnN = min(whole, capN)
  if whole > spawnN then ms.stats.capped = ms.stats.capped + whole - spawnN end
  local perLane = spawnN / lanes
  local placed = 0
  local imp = package.loaded['hwTraffic/impostors']
  local ph = not fresh and imp and imp.phase and imp.phase[st] and imp.phase[st][i]
  if ph and spawnN > 0 then
    -- where LOD 2 drew them (impostors.lua: car k in lane (k - 1) mod lanes at ((k x GOLD) + phase) mod 1 of the cell)
    for k = 1, spawnN do
      local s = s0 + (((k * GOLD) + ph) % 1) * c.len
      if tryInsert(ms, (k - 1) % lanes, s, vCell, true, by) then placed = placed + 1 end
    end
    -- (in game 2026-12-07, E115 at 170 km/h: 2-5 invisible ghosts in every cell round the player): car k and car
    -- k + lanes share a lane (lanes x GOLD) mod 1 of a cell apart, 18 m on 5 lanes of a 206 m cell, under the gap a
    -- car needs at speed, so from the (lanes + 1)th car on a cell's cars stayed ghosts for as long as it was in the
    -- window. The cars LOD 2 drew that do not fit on their spot go anywhere in the cell there is room.
    local tries = 0
    while placed < spawnN and tries < 4 * spawnN do
      tries = tries + 1
      if tryInsert(ms, floor(ms.r() * lanes), s0 + ms.r() * c.len, vCell, true, by) then placed = placed + 1 end
    end
    spawnN, perLane = 0, 0
  end
  for l = 0, lanes - 1 do
    local nl = floor(perLane + (l < spawnN - floor(perLane) * lanes and 1 or 0))
    for k = 1, nl do
      local s = s0 + (k - 0.5 + (ms.r() - 0.5) * 0.6) * c.len / max(nl, 1)
      -- after the first load (main.lua, env.noSpawnNear): nothing appears near the camera; the car stays a ghost
      -- in its cell and the traffic around drives into the gap (owner 2026-12-03: "it should ease in")
      -- only in a window that opens (fresh): cells entering at the edge of a moving window spawn as before
      if fresh and env and env.noSpawnNear and env.noSpawnNear(cw, s) then
        ms.stats.eased = (ms.stats.eased or 0) + 1
        ms.eased[i] = (ms.eased[i] or 0) + 1
      else
        local d = tryInsert(ms, l, s, vCell, true, by)
        if d then placed = placed + 1 end
      end
    end
  end
  -- cars over the cap, cars that did not fit and the fractional rest stay as ghosts (conservation)
  ms.ghost[i] = n - placed
  ms.stats.spawned = ms.stats.spawned + placed
end

-- Cars that crossed the window edges since the last macro step are booked into the neighbour cells now (before
-- the window moves, since the macro step would otherwise apply them to the wrong cells).
function M.settleFlux(ms, st)
  local c = ms.cw.cells
  if ms.wa and ms.wa > 1 and (st.inflowToWindow or 0) ~= 0 then
    st.k[ms.wa - 1] = max(0, st.k[ms.wa - 1] - st.inflowToWindow / c.len)
  end
  if ms.wb and ms.wb < c.n and (st.outflowFromWindow or 0) ~= 0 then
    st.k[ms.wb + 1] = st.k[ms.wb + 1] + st.outflowFromWindow / c.len
  end
  st.inflowToWindow, st.outflowFromWindow = 0, 0
end

-- Move the window so it covers [sCenter - behind, sCenter + ahead], snapped to whole macro cells.
function M.setWindow(ms, st, sCenter, ahead, behind, _by, env)
  local cw = ms.cw
  local c = cw.cells
  local L = cw.line.length
  local wa = max(1, floor(max(0, sCenter - behind) / c.len) + 1)
  local wb = min(c.n, floor(min(L, sCenter + ahead) / c.len) + 1)
  if wa == ms.wa and wb == ms.wb then return false end
  local oa, ob = ms.wa, ms.wb
  -- leaving cells: their cars become macro density (k already equals the micro count, see setWindowDensity)
  if oa then
    local keep = {}
    for _, car in ipairs(ms.cars) do
      local i = cellOf(cw, car.s)
      if car.pinned or (i >= wa and i <= wb) then keep[#keep + 1] = car
      else
        ms.stats.returned = ms.stats.returned + 1
        if env and env.onRemove then env.onRemove(car, 'window') end
      end
    end
    ms.cars = keep
    for i = oa, ob do if i < wa or i > wb then ms.ghost[i], ms.eased[i] = nil, nil end end
  end
  -- the entry queue: a window at the corridor start holds real queued cars in pendingIn
  if st then
    M.settleFlux(ms, st)
    if oa and oa <= 1 and wa > 1 then st.upQ = st.upQ + st.pendingIn; st.pendingIn = 0
    elseif (not oa or oa > 1) and wa <= 1 then st.pendingIn = 0 end
  end
  ms.wa, ms.wb = wa, wb
  ms.sA, ms.sB = (wa - 1) * c.len, wb * c.len
  local by = M.sortLanes(ms)
  if st then
    for i = wa, wb do
      if not oa or i < oa or i > ob then spawnCell(ms, st, i, by, env, not oa) end
    end
    macroSetWindow(ms, st)
  end
  return true
end


-- ------------------------------------------------------------------ step
-- env: { playerS, player (pinned car or nil), canSpawnAt(cw, s, lane), onRemove(car, why) }
function M.step(ms, st, dt, env)
  local v = config.v
  local cw = ms.cw
  ms.t = ms.t + dt
  local by = M.sortLanes(ms)
  insertArrivals(ms, st, by, env)
  -- eased cars (spawnCell) come back twice a second each where their spot is no longer near or in view
  if next(ms.eased) and ((ms.t % 0.5) < dt) then
    for i, n in pairs(ms.eased) do
      if n >= 1 and (ms.ghost[i] or 0) >= 1 then
        local c = cw.cells
        local s = (i - 1 + ms.r()) * c.len
        local lane = floor(ms.r() * c.lanes[i])
        if not (env and env.noSpawnNear and env.noSpawnNear(cw, s)) and tryInsert(ms, lane, s, st and st.v[i] or 25, true, by) then
          ms.eased[i], ms.ghost[i] = n - 1, ms.ghost[i] - 1
          ms.stats.spawned = ms.stats.spawned + 1
        end
      else
        ms.eased[i] = nil
      end
    end
  end
  by = M.sortLanes(ms)
  -- lane-change decisions (each driver about once per second; urgent ones every step)
  for _, d in ipairs(ms.cars) do
    d.lcCool = d.lcCool - dt
    if not d.pinned then
      d.wantsMerge = 0
      if d.lane >= 0 then
        local b = blockAhead(ms, d.lane, d.s, v.zipperRange_m)
        local le = laneEndAhead(ms, d.lane, d.s, v.zipperRange_m)
        local x0 = b and b.s0 or le
        if x0 then d.wantsMerge = max(0.05, min(1, 1 - (x0 - d.s) / v.zipperRange_m)) end
      end
      local exS = d.exitJ and cw.ramps[d.exitJ] and exitS(cw, d.exitJ)
      local urgentExit = exS and d.lane >= 0 and exS - d.s < 600 and exS > d.s
      if d.lane == -1 or d.wantsMerge > 0 or urgentExit or ((ms.t + d.lcPhase) % 1) < dt then
        if mobil(ms, d, by) then by = M.sortLanes(ms) end
      end
    end
  end
  -- accelerations
  -- the macro road past the window's end: its speed when it is slow (the queue the window runs into)
  ms.edgeV = nil
  if st and ms.wb and ms.wb < cw.cells.n then
    local j = ms.wb + 1
    if st.v[j] < v.edgeSlow * cw.cells.vf[j] then ms.edgeV = st.v[j] end
  end
  -- accelerations, applied after the reaction delay (traffic-lab sim.js: a queue of commands per driver). A hard
  -- brake (< -3 m/s^2) goes through at once: humans brake by reflex, and the delay must not cause a crash.
  local noise = v.noise_ms2
  local nDelay = floor(v.reaction_s / dt + 0.5)
  for _, d in ipairs(ms.cars) do
    if not d.pinned then
      local a = accIn(ms, d, d.lane, d.s, d.v, by, true)
      -- (#103: still partly in the lane it is leaving, it keeps clear of the car ahead there too)
      -- Only a no-touch limit there (bumper gap lcOldGap_m, braking at 4 m/s^2), not the full following distance: a car
      -- stopped behind a block or a queue must still be able to creep forward while it turns out of the lane.
      local pl = d.lcT and M.leavingLane(ms, d)
      d.lcStuck = nil
      if pl then
        local lead = neigh(by[pl], d.s, d)
        if lead then
          local g = lead.s - lead.len - d.s - (v.lcOldGap_m or 0.5)
          local cv = max(0, d.v - (lead.v or 0))              -- (closing speed: a leader driving on is no threat)
          if g < cv * cv / 8 + 0.2 then a = min(a, g <= 0 and -9 or max(-9, -(cv * cv) / (2 * max(g, 0.1)))) end
          if g < 0.6 and d.v < 0.5 then d.lcStuck = true end
        end
      end
      a = a + noise * ms.r.normal() * sqrt(0.2 / dt)
      local cmd = a
      if nDelay > 0 then
        local q = d.accQ
        if not q then q = {}; d.accQ = q end
        q[#q + 1] = a
        if #q > nDelay then cmd = table.remove(q, 1) end
        if a < -3 and cmd > a then cmd = a end
      end
      d.accCmd = cmd
    end
  end
  -- integrate
  local keep = {}
  local lcDur = v.laneChangeDur_s
  for _, d in ipairs(ms.cars) do
    local remove
    if not d.pinned then
      M.advance(d)
      local vn = max(0, d.v + d.accCmd * dt)
      d.s = d.s + (d.v + vn) / 2 * dt
      d.acc, d.v = d.accCmd, vn
      -- lateral: lane-change profile (smoothstep over lcDur), otherwise ease to the lane centre (lane drops)
      -- latV: the lateral rate at the end of the step (micro.pose draws a smooth curve through the steps with it)
      local target = M.laneLat(cw, d.lane, d.s)
      if d.lcT then
        -- (owner 2026-12-06: "cars should only be able to merge when they have enough forward speed, they awkwardly
        -- slide sideways"): the sideways speed never exceeds lcMaxSlope x the forward speed, so a car turns into the
        -- lane. One that decided to change while stopped (queued behind a stopped car) pulls out as it moves off:
        -- the smoothstep's peak rate is 1.5 x width / lcDur, slowed in proportion below that
        local span = abs(target - (d.lcFrom or d.lat))
        local peak = 1.5 * span / lcDur
        -- (a crawl turns tighter: up to lcSlopeCrawl at a standstill; one boxed in at the front of its old lane
        -- (lcStuck) still edges out at lcCreep_ms, or a blocked lane would never empty)
        -- (judged on a speed eased over lcEase_s: a hard brake for the car ahead must not step the drawn sideways
        -- rate, test_smooth)
        local ek = min(1, dt / (v.lcEase_s or 0.6))
        d.lcVs = (d.lcVs or d.v) + (d.v - (d.lcVs or d.v)) * ek
        d.lcCk = (d.lcCk or 0) + ((d.lcStuck and 1 or 0) - (d.lcCk or 0)) * ek
        local vs = d.lcVs
        local slope = (v.lcMaxSlope or 1e9) + max(0, (v.lcSlopeCrawl or 0) - (v.lcMaxSlope or 0)) * max(0, 1 - vs / 8)
        local lk = peak > 1e-6 and min(1, (vs * slope + d.lcCk * (v.lcCreep_ms or 0)) / peak) or 1
        d.lcT = d.lcT + dt / lcDur * lk
        if d.lcT >= 1 then d.lcT = nil; d.lat = target; d.latV = 0; d.lcVs, d.lcCk = nil, nil
        else
          local u = d.lcT
          local w = u * u * (3 - 2 * u)
          d.lat = d.lcFrom + (target - d.lcFrom) * w
          d.latV = (target - d.lcFrom) * 6 * u * (1 - u) / lcDur * lk
        end
      else
        local dl = (target - d.lat) * min(1, dt / 1.5)
        local capV = d.v * (v.lcMaxSlope or 1e9) + 0.1       -- (the same limit; 0.1 m/s lets a stopped car settle)
        local cap = capV * dt
        d.lat = d.lat + max(-cap, min(cap, dl))
        d.latV = dt < 1.5 and max(-capV, min(capV, (target - d.lat) / 1.5)) or 0
      end
      -- leaving: off-ramp done, past the window end, or past the corridor end
      if d.lane == -1 then
        local r = rampZone(cw, d.s)
        local gone
        if d.exitJ and cw.ramps[d.exitJ] then gone = select(2, exitS(cw, d.exitJ)) end
        if gone and d.s > gone then remove = 'exit' end
        if not r and not remove then
          -- an on-ramp car that ran out of lane: force it in (it waited at the end; conservation first)
          d.lane = 0; d.lcFrom = d.lat; d.lcT = 0; d.wantsIn = nil
          ms.stats.forcedMerge = ms.stats.forcedMerge + 1
        end
      elseif d.wantsIn then d.wantsIn = nil end
      -- (an exiting car on the game's ramp past the window's end, its diverge inside the window, has left by the
      -- exit: the macro serves only ramps outside the window, contrarian on the ramp code #10)
      if not remove and ms.sB and d.s >= ms.sB then
        local ex = d.lane == -1 and d.exitJ and cw.ramps[d.exitJ]
        remove = (ex and ex.s < ms.sB) and 'exit' or 'window'
      end
    end
    -- pinned cars: the engine wrote s, v, lat this frame (micro.pin). A real car that ran ahead of the window
    -- stays tracked; the tier logic demotes it.
    if remove then
      if remove == 'exit' then
        ms.stats.exited = ms.stats.exited + 1
        if st then st.served.offs = st.served.offs + 1; st.totalOut = st.totalOut + 1 end
      else
        ms.stats.leftWindow = ms.stats.leftWindow + 1
        if st then
          if ms.wb and ms.wb < cw.cells.n then st.outflowFromWindow = (st.outflowFromWindow or 0) + 1
          else st.totalOut = st.totalOut + 1 end
        end
      end
      if env and env.onRemove then env.onRemove(d, remove) end
    else
      keep[#keep + 1] = d
    end
  end
  ms.cars = keep
  M.separate(ms)
  if st and ms.wa then macroSetWindow(ms, st) end
end

-- A model car must never sit inside a pinned car (the player or a real car): real cars choose their own lane, and
-- one that moved over could end up on top of a model car. That car then could not be promoted without a crash, and
-- the player could drive into it. Push the model car out along the lane to the nearer free side.
function M.separate(ms)
  local by = M.sortLanes(ms)
  local n = 0
  for lane, arr in pairs(by) do
    for i, d in ipairs(arr) do
      if d.pinned then
        local front, back = d.s, d.s - d.len
        for j = i - 1, 1, -1 do                         -- neighbours behind in the lane
          local o = arr[j]
          if o.pinned then break end
          if o.s - o.len < front + 1 and o.s > back - 1 then
            if o.s - o.len / 2 >= d.s - d.len / 2 then o.s = front + o.len + 1.5 else o.s = back - 1.5 end
            o.sPrev, o.kPrev = o.s, nil; n = n + 1
          else break end
        end
        for j = i + 1, #arr do                          -- neighbours ahead
          local o = arr[j]
          if o.pinned then break end
          if o.s - o.len < front + 1 and o.s > back - 1 then
            if o.s - o.len / 2 >= d.s - d.len / 2 then o.s = front + o.len + 1.5 else o.s = back - 1.5 end
            o.sPrev, o.kPrev = o.s, nil; n = n + 1
          else break end
        end
      end
    end
  end
  ms.stats.separated = (ms.stats.separated or 0) + n
  return n
end

-- Pinned car update from the engine (player / real car): world position projected onto the carriageway.
function M.pin(ms, d, s, lat, vAlong, acc)
  -- a soft body blown apart by physics (2026-12-03 I-5 drive) gave NaN: s NaN then broke the model and the ground
  -- lookups ("table index is NaN"). Keep the last good values instead.
  if s ~= s or lat ~= lat or vAlong ~= vAlong or math.abs(vAlong) > 200 then return end
  -- the real time between pins (tiers.worldReach: a soft body's lateral rate); a second pin in the same frame keeps
  -- the previous ones (contrarian on the round 3 code #8)
  local wm = package.loaded['hwTraffic/world']
  local t = wm and wm.now and wm.now()
  if not (t and d.pinT and t == d.pinT) then
    d.sPrev, d.latPrev = d.s, d.lat
    d.vPrev, d.latV, d.latVPrev = nil, nil, nil      -- a pinned car is drawn straight between pins (pose)
    if t and d.pinT and t > d.pinT then d.latDt = t - d.pinT end
    d.pinT = t
  end
  d.s, d.lat, d.v, d.acc = s, lat, max(0, vAlong), acc or 0
  -- nearest lane from the lateral offset
  local n = lanesAt(ms.cw, s)
  local ns = lanesSmooth(ms.cw, s)
  local w = config.v.laneWidth_m
  local u = (ns - 1) / 2 - lat / w                 -- lane position in lane widths
  local lane = floor(u + 0.5)
  -- hysteresis: keep the current lane until the car is 0.35 lane widths past the boundary (a car on a lane line
  -- flipped lanes every frame, and the cars around it re-planned each time)
  if d.lane and d.lane >= 0 and d.lane < n and lane ~= d.lane and math.abs(u - d.lane) < 0.85 then lane = d.lane end
  -- 0.9.3 (owner: stutter driving fast on the shoulder beside stop-and-go traffic): a car past the outer line by more
  -- than SHOULDER_U lane widths is on the shoulder, not in a lane. It was clamped into the edge lane as a car there:
  -- the queue braked behind it, separate() pushed every car it passed along the lane, and the bubble took two lanes
  -- of it (about 10 soft-body swaps a second). A shoulder car is now kept out of the lanes (sortLanes): nobody follows
  -- it, nothing is pushed, and the bubble takes only cars it really comes near (tiers.inBubble).
  local off = lane < 0 and not rampZone(ms.cw, s)
  d.shoulder = d.offRoad or (off and u < -0.5 - M.SHOULDER_U) or (lane >= n and u > n - 0.5 + M.SHOULDER_U) or nil
  d.u, d.nLanes = u, n
  if lane < 0 then lane = off and 0 or -1 end
  if lane >= n then lane = n - 1 end
  d.lane = lane
end
M.SHOULDER_U = 0.3
M.YIELD_STILL_MS = 1.0       -- a player slower than this is standing: only the cars he is in the way of yield (#97)
M.YIELD_SIDE_M = 0.6         -- side clearance (m) past both half widths at which a car's path misses his body

-- add / remove a pinned car (player or real) to this carriageway's model
function M.addPinned(ms, d)
  d.cwId = ms.cw.id
  for _, c in ipairs(ms.cars) do if c == d then return end end
  ms.cars[#ms.cars + 1] = d
end
function M.removeCar(ms, d)
  for i, c in ipairs(ms.cars) do if c == d then table.remove(ms.cars, i); return true end end
  return false
end

-- render pose at interpolation alpha (0 = last step, 1 = now): x, y, z, dx, dy (heading includes lane-change yaw)
-- of the car's CENTRE (model s is the front bumper).
-- A model step begins: this step's end becomes the previous one, and the lateral rate of the step just done is kept
-- (pose blends from it, so the heading has no step every 0.2 s: contrarian review 2, 2026-12-04)
function M.advance(d)
  local ds = d.s - d.sPrev
  -- (standing still: no lateral rate to carry on, contrarian on the round 2 code #6)
  -- (#103: a car stopped half way through a lane change keeps its angle instead of snapping straight)
  d.kPrev = ds > 0.05 and (d.lat - d.latPrev) / ds or (d.lcT and d.kPrev) or 0
  d.sPrev, d.latPrev = d.s, d.lat
  -- the speeds the step starts with (pose: the drawn motion between steps)
  d.vPrev, d.latVPrev = d.v, d.latV
end

-- 0.11.x smooth motion (owner 2026-12-06: "the LOD models still move in a choppy way, they arent butter smooth").
-- Between two model steps (5 Hz) the drawn car went in a straight line at the step's mean speed, so its speed and its
-- sideways rate changed in a jump every 0.2 s. Now:
--   along: the step's own motion, constant acceleration from the speed it started with to the one it ended with
--          (exactly what step() integrated), so speed is continuous from step to step. A car moved by anything else
--          (separate(), a spawn) has no step speed or a zero step and goes straight, never backwards.
--   across: a cubic through the two lateral positions with the lateral rates at both ends (latV), continuous too.
--   heading: the direction the drawn car really moves (its lateral rate over its speed), on the rounded line
--          (geo.sampleSmooth), so it neither snaps at a corner of the line nor crabs.
-- config.t.smoothMotion = false draws as 0.11.0 did.
M.YAW_V_MIN = 2.0      -- m/s: below this the sideways rate turns the car less (a car at a standstill does not yaw)
M.YAW_K_MAX = 0.35     -- the most the lane-change yaw turns a car (about 19 degrees)
function M.pose(ms, d, alpha)
  alpha = alpha or 1
  if not config.t.smoothMotion then return M.poseLinear(ms, d, math.max(0, math.min(1, alpha))) end
  local a = alpha
  local mdt = 1 / config.v.microHz
  local ds = d.s - d.sPrev
  -- outside the step (main.drawClock: this frame's physics time can fall past this step's end): carried on from the
  -- step's start or end at the speed it had there, so the motion stays continuous
  local ext = 0
  if a < 0 then ext, a = a, 0 elseif a > 1 then ext, a = a - 1, 1 end
  -- along
  local c = 0
  if d.vPrev and not d.pinned and ds > 0 then
    c = (d.vPrev - d.v) * mdt / 2
    if c > ds then c = ds elseif c < -ds then c = -ds end      -- monotone: never drawn going backwards
  end
  local sOff = ds * a + c * a * (1 - a)
  local sRate = ds + c * (1 - 2 * a)                               -- d s / d alpha
  if ext ~= 0 then sOff = sOff + max(0, sRate) * ext end
  local s = d.sPrev + sOff - d.len / 2
  -- across
  local l0, l1 = d.latPrev, d.lat
  local dl = l1 - l0
  local lat, latRate
  if ext ~= 0 and d.latVPrev and d.latV and not d.pinned then
    -- (the same cubic's rate at the end it carries on from)
    local m = (ext < 0 and d.latVPrev or d.latV) * mdt
    local cap = max(3 * math.abs(dl), 0.02)
    m = max(-cap, min(cap, m))
    lat, latRate = (ext < 0 and l0 or l1) + m * ext, m
  elseif d.latVPrev and d.latV and not d.pinned then
    local cap = max(3 * math.abs(dl), 0.02)
    local m0 = max(-cap, min(cap, d.latVPrev * mdt))
    local m1 = max(-cap, min(cap, d.latV * mdt))
    local a2, a3 = a * a, a * a * a
    lat = (2 * a3 - 3 * a2 + 1) * l0 + (a3 - 2 * a2 + a) * m0 + (-2 * a3 + 3 * a2) * l1 + (a3 - a2) * m1
    latRate = (6 * a2 - 6 * a) * l0 + (3 * a2 - 4 * a + 1) * m0 + (-6 * a2 + 6 * a) * l1 + (3 * a2 - 2 * a) * m1
  else
    lat = l0 + dl * a
    if ext ~= 0 then lat = lat + dl * ext end
  end
  local cw = ms.cw
  local gl, kl = lanefix.mapK(cw, s, lat)
  local x, y, z, dx, dy = geo.sampleSmooth(cw.line, s, gl)
  local k = 0
  if latRate then
    k = latRate / max(sRate, M.YAW_V_MIN * mdt)
    if k > M.YAW_K_MAX then k = M.YAW_K_MAX elseif k < -M.YAW_K_MAX then k = -M.YAW_K_MAX end
  elseif ds > 0.05 then
    -- no step rates (a pinned car, a car placed by hand): the step's lateral slope blended from the last one's
    local kNow = dl / ds
    local kPrev = d.kPrev or kNow
    k = kPrev + (kNow - kPrev) * a
  end
  -- (right of lane 0 in a game ramp zone the map is steeper, lanefix.mapK)
  k = kl * k + (lanefix.map(cw, s + 1, lat) - lanefix.map(cw, s - 1, lat)) / 2
  if k ~= 0 then
    -- rotate (dx, dy) toward the right (dy, -dx) by atan(k)
    local cs, sn = 1 / sqrt(1 + k * k), k / sqrt(1 + k * k)
    dx, dy = dx * cs + dy * sn, dy * cs - dx * sn
  end
  return x, y, z, dx, dy, s, lat
end

-- 0.11.0's pose: straight lines between steps on the sharp-cornered line
function M.poseLinear(ms, d, alpha)
  alpha = alpha or 1
  local s = d.sPrev + (d.s - d.sPrev) * alpha - d.len / 2
  local lat = d.latPrev + (d.lat - d.latPrev) * alpha
  local cw = ms.cw
  local gl, kl = lanefix.mapK(cw, s, lat)
  local x, y, z, dx, dy = geo.sample(cw.line, s, gl)
  -- yaw from the drawn lateral slope: the model's lateral rate d(lat)/ds, blended from the last step's to this one's
  -- by alpha, scaled by the lane map, plus the lane map's own slope where it changes along the road (contrarian
  -- review 2 #6: the 5 Hz rate alone snapped every step, and cars crabbed where the map moves)
  local ds = d.s - d.sPrev
  local k = 0
  if ds > 0.05 then
    local kNow = (d.lat - d.latPrev) / ds
    local kPrev = d.kPrev or kNow
    k = kPrev + (kNow - kPrev) * alpha
  elseif d.lcT then k = d.kPrev or 0 end
  k = kl * k + (lanefix.map(cw, s + 1, lat) - lanefix.map(cw, s - 1, lat)) / 2
  if k ~= 0 then
    local cs, sn = 1 / sqrt(1 + k * k), k / sqrt(1 + k * k)
    dx, dy = dx * cs + dy * sn, dy * cs - dx * sn
  end
  return x, y, z, dx, dy, s, lat
end

-- scenario helpers
function M.addBlock(ms, lane, s0, s1) ms.blocks[#ms.blocks + 1] = { lane = lane, s0 = s0, s1 = s1 } end
function M.clearBlocks(ms) ms.blocks = {} end

-- a slow car (scenario): placed at s in lane, holding speedKmh
function M.spawnSlow(ms, lane, s, speedKmh)
  local by = M.sortLanes(ms)
  local d = cars.newCar(ms.r, false)
  d.slowV = speedKmh / 3.6
  local lead, foll = neigh(by[lane], s, nil)
  if lead and lead.s - lead.len - s < 4 then s = lead.s - lead.len - 4 end
  if foll and s - d.len - foll.s < 4 then s = foll.s + d.len + 4 end
  d.s, d.sPrev, d.lane, d.v = s, s, lane, d.slowV; d.kPrev = nil
  d.lat = M.laneLat(ms.cw, lane, s); d.latPrev = d.lat
  d.cwId = ms.cw.id
  ms.cars[#ms.cars + 1] = d
  return d
end

-- conservation: cars in the window (not counting pinned non-real cars) + ghosts
function M.count(ms)
  local n = 0
  for _, c in ipairs(ms.cars) do if not c.pinned or c.tier == 'real' then n = n + 1 end end
  for _, g in pairs(ms.ghost) do n = n + g end
  return n
end

return M
