-- hwTraffic stream: moves a US-data corridor along with the player in 1 km chunks, with the traffic carried over.
--
-- Up to 0.6.0 the corridor (5 km behind, 15 km ahead) was reloaded whole when the player came within 3 km of its
-- end: a new model, a new warm start, every car round the player respawned. Now, each time the player has driven
-- usChunk_m along the road, the window moves on by that much: the chunk behind is dropped and a chunk ahead is added,
-- and everything on the road that stays (macro cells, queues, ramp queues, the micro window and its cars, real cars,
-- the player) keeps its state, shifted to the new coordinates. Nothing round the player changes.
--
-- The new chunk arrives warm: while the player drives the last usPrewarmLead_m before a move, the new road (plus
-- usPrewarmPad_m of the known road next to it) is warmed up on its own from the last 03:00, as a fresh load would
-- be, in slices of usPrewarmBudget_ms per frame. When it is spliced on, a queue that the new road's bottlenecks
-- push back into the known road is carried over too (the old window ended in a free exit and could not have it).
--
-- Windows are snapped to a 200 m grid along the chain (usdata.snap), so a move is a whole number of macro cells.
-- Pure Lua apart from what main.lua passes in; the offline tests drive it on the synthetic US data.
local config = require('hwTraffic/config')
local corridor = require('hwTraffic/corridor')
local geo = require('hwTraffic/geo')
local macro = require('hwTraffic/macro')
local micro = require('hwTraffic/micro')
local model = require('hwTraffic/model')
local usdata = require('hwTraffic/usdata')

local M = {}

local floor, max, min, abs = math.floor, math.max, math.min, math.abs

-- density of a standing queue, veh/m per lane: the PeMS D8 queue state the macro model is fitted to (30 veh/km/lane,
-- docs/CALIBRATION.md). Used to lay a queue held at a corridor end out onto road that joins the window.
M.QUEUE_VPM = 0.030

M.stats = { moves = 0, reloads = 0, deferred = 0, lastMs = 0, lastWarmMs = 0, lastKm = 0, carried = 0, dropped = 0 }

local function clamp(x, a, b) if x < a then return a elseif x > b then return b end return x end

-- ------------------------------------------------------------------ where the window should be
-- The player's position on the corridor's own chain (cor.us.chain) and the way they drive along it (+1 / -1), from
-- their carriageway id and s on it.
function M.chainPos(cor, cwId, s)
  local cw = cor.cways[cwId]
  local ch = cw and cw.spec and cw.spec.chain
  if not ch then return nil end
  local c = ch.s0 + clamp(s, 0, cw.line.length) / cw.line.length * (ch.s1 - ch.s0)
  if ch.id == cor.us.chain then return c, 1 end
  local opp, main = usdata.chainById(ch.id, ch.state), usdata.chainById(cor.us.chain, cor.us.state)
  if not opp or not main then return nil end
  local p = usdata.pointAt(opp, c)
  local cm = usdata.project(main, p[1], p[2])
  return cm, -1
end

-- The window [s0, s1] on the main chain for the player at chain position cP driving dir: usBehind_m back and
-- usAhead_m on, moved from the current one by whole chunks only. nil when the current window still fits.
function M.target(us, cP, dir)
  local v = config.v
  local chunk = v.usChunk_m
  local want0 = dir >= 0 and cP - v.usBehind_m or cP - v.usAhead_m
  local d = want0 - us.s0
  local steps = d >= 0 and floor(d / chunk) or -floor(-d / chunk)
  if steps == 0 then return nil end
  local a = us.s0 + steps * chunk
  local s0, s1 = usdata.snap(us.length, a, a + v.usAhead_m + v.usBehind_m, v.cell_m)
  if abs(s0 - us.s0) < 1 and abs(s1 - us.s1) < 1 then return nil end
  if s1 - s0 < 2 * v.cell_m then return nil end
  return s0, s1
end

-- ------------------------------------------------------------------ warming the new road
-- Mean flow (veh/s) into cell i of carriageway cw at hour: the entry demand plus the on-ramps, less the off-ramp
-- splits, upstream of the cell (the free-flow flow macro.fillFree lays out).
local function meanFlowInto(W, cw, i, hour)
  local d = model.demand(W, cw, hour)
  local f = d.entry
  for j, r in ipairs(cw.ramps) do
    if r.cell < i then
      if r.kind == 'on' then f = f + (d.ramps[j] or 0) else f = f * (1 - (r.splitNow or r.split or 0.08)) end
    end
  end
  return f
end
M.meanFlowInto = meanFlowInto

-- A stand-alone model of chain ch between a and b (chain metres) for carriageway cw: same capacity scale, same
-- day, same demand level as the running model W.
local function tempModel(ch, a, b, cw, W, k)
  local spec = usdata.cut(ch, a, b, cw.id, 0)
  if not spec then return nil end
  local lat0, lon0 = spec.points[1][1], spec.points[1][2]
  local tcor = corridor.fromPack({ carriageways = { spec } }, function(lat, lon, h)
    local x, y = geo.llToLocal(lat, lon, lat0, lon0)
    return x, y, h
  end)
  if not tcor then return nil end
  local tcw = tcor.cways[cw.id]
  tcw.capFit = cw.capFit or 1
  if tcw.capFit > 1 then for i = 1, tcw.cells.n do tcw.cells.cap[i] = tcw.cells.cap[i] * tcw.capFit end end
  local tW = model.new(tcor, { hour = model.hour(W), dayType = W.dayType, seed = (W.seed or 7) * 17 + k + M.stats.moves })
  tW.dayFactor = W.dayFactor
  return { W = tW, st = tW.mac[cw.id], cw = tcw, a = spec.chain.s0, b = spec.chain.s1, id = cw.id }
end

-- Plan a move of the window to [s0, s1] on the main chain: cut the new windows and start warming the new road.
-- Returns a job (step it with M.step, then M.apply), or nil, why (the caller then reloads the corridor).
function M.prepare(cor, W, s0, s1)
  local v = config.v
  local u = cor.us
  local ch = usdata.chainById(u.chain, u.state)
  if not ch then return nil, 'chain not found' end
  local opp = u.opposite and usdata.chainById(u.opposite, u.state) or nil
  local pack, err = usdata.packFor(ch, s0, s1, opp, { h = u.h or 0, grid = v.cell_m })
  if not pack then return nil, err end
  if #pack.carriageways ~= #cor.order then return nil, 'carriageways changed' end
  local job = { s0 = s0, s1 = s1, oldS0 = u.s0, pack = pack, t0 = W.t, temps = {}, ms = 0 }
  local pad = v.usPrewarmPad_m
  for k, c in ipairs(pack.carriageways) do
    local cw = cor.cways[c.id]
    local old = cw and cw.spec and cw.spec.chain
    if not old or old.id ~= c.chain.id then return nil, 'carriageways changed' end
    if c.chain.s1 < old.s0 + 1 or c.chain.s0 > old.s1 - 1 then return nil, 'no overlap' end
    local src = c.chain.id == ch.id and ch or opp
    -- new road downstream: warmed with pad of the known road upstream of it (its inflow)
    if c.chain.s1 > old.s1 + 1 then
      local t = tempModel(src, max(c.chain.s0, old.s1 - pad), c.chain.s1, cw, W, k * 2)
      if t then
        t.side, t.splice = 'down', old.s1
        -- its inflow is what the running model sends down the road, not the data's count at its start (the two
        -- differ by the ramp volumes the model assumes): scale its demand to match at this hour
        local h = model.hour(W)
        local i = clamp(floor((t.a - old.s0) / (old.s1 - old.s0) * cw.cells.n) + 1, 1, cw.cells.n)
        local fT = meanFlowInto(t.W, t.cw, 1, h)
        if fT > 1e-6 then t.W.dayFactor = W.dayFactor * clamp(meanFlowInto(W, cw, i, h) / fT, 0.5, 2) end
        job.temps[#job.temps + 1] = t
      end
    end
    -- new road upstream: warmed with pad of the known road downstream of it
    if c.chain.s0 < old.s0 - 1 then
      local t = tempModel(src, c.chain.s0, min(c.chain.s1, old.s0 + pad), cw, W, k * 2 + 1)
      if t then t.side, t.splice = 'up', old.s0; job.temps[#job.temps + 1] = t end
    end
  end
  job.co = coroutine.create(function()
    for _, t in ipairs(job.temps) do model.warmStart(t.W, nil, true) end
  end)
  return job
end

-- Warm for at most budgetMs; true when done.
function M.step(job, budgetMs)
  if job.done then return true end
  local t0 = os.clock()
  job.deadline = t0 + (budgetMs or 1e9) / 1000
  local function yieldIfLate() if os.clock() > job.deadline then coroutine.yield() end end
  for _, t in ipairs(job.temps) do t.W.warmYield = yieldIfLate end
  local ok, err = coroutine.resume(job.co)
  job.ms = job.ms + (os.clock() - t0) * 1000
  if not ok then job.err, job.done = tostring(err), true
  elseif coroutine.status(job.co) == 'dead' then job.done = true end
  return job.done
end

-- ------------------------------------------------------------------ the move
-- lay n queued vehicles onto cells i, i + dir, ... (within lo..hi): each cell is raised to the queue density.
-- Returns what did not fit.
local function layQueue(k, cong, c, i, dir, n, lo, hi)
  while n > 1e-6 and i >= lo and i <= hi do
    local want = M.QUEUE_VPM * c.lanes[i] - k[i]
    if want > 0 then
      local add = min(want, n / c.len)
      k[i] = k[i] + add
      n = n - add * c.len
    end
    cong[i] = true
    i = i + dir
  end
  return n
end

-- the temp model cell at chain position cm, or nil
local function tempAt(temps, id, cm)
  for _, t in ipairs(temps) do
    if t.id == id and cm >= t.a and cm < t.b then
      local c = t.cw.cells
      return t, clamp(floor((cm - t.a) / (t.b - t.a) * c.n) + 1, 1, c.n)
    end
  end
  return nil
end

-- matching ramp in the new list: same kind, same place (new s = old s - off)
local function rampMap(oldRamps, newRamps, off)
  local map = {}
  for j, r in ipairs(oldRamps) do
    for jn, rn in ipairs(newRamps) do
      if rn.kind == r.kind and abs(rn.s - (r.s - off)) < 40 then map[j] = jn; break end
    end
  end
  return map
end

-- Move one carriageway (cw, its macro state st and micro state ms) onto the new carriageway ncw (built from the new
-- window). off: old s = new s + off. Mutates cw, st, ms in place, so every reference to them stays good.
-- fresh (our build, mapstream.prepare replace): ncw is another road taken in cw's place; nothing of the old one is
-- carried (cars, wrecks, queues), all of it comes from the warmed model (off: FRESH_OFF, past any overlap)
M.FRESH_OFF = -1e7
local function moveOne(W, cw, ncw, off, temps, env, out, fresh)
  local id = cw.id
  local st, ms = W.mac[id], W.mic[id]
  if fresh then
    model.clearWindow(W, id, env)
    local keep = {}
    for _, c in ipairs(ms.cars) do                      -- pinned game cars are pinned again (worldtraffic)
      if c.guest then out.dropped = out.dropped + 1 else c.s = min(c.s, ncw.line.length); keep[#keep + 1] = c end
    end
    ms.cars, ms.blocks = keep, {}
    off = M.FRESH_OFF
  end
  local oc, nc = cw.cells, ncw.cells
  local oldL, newL = cw.line.length, ncw.line.length
  local nch = ncw.spec.chain
  local dc = floor(off / oc.len + 0.5)              -- whole cells (the grid makes off a whole number of cells)
  -- the micro window: shifted by dc cells; if it would leave the new road, it is cleared first (cars to density)
  if ms.wa and (ms.wa - dc < 1 or ms.wb - dc > nc.n) then model.clearWindow(W, id, env) end
  if ms.wa then micro.settleFlux(ms, st) end
  local before = macro.vehicles(st)
  -- macro cells
  local k, q, vv, dayCap, block, cong = {}, {}, {}, {}, {}, {}
  local fromTemp = {}
  local function chainOf(sNew) return nch.s0 + sNew / newL * (nch.s1 - nch.s0) end
  for i = 1, nc.n do
    local a, b = (i - 1) * nc.len + off, i * nc.len + off        -- the new cell in old s
    local mid = (a + b) / 2
    if mid >= 0 and mid < oldL then
      local veh, cov = 0, 0
      local j0, j1 = max(1, floor(max(a, 0) / oc.len) + 1), min(oc.n, floor(min(b, oldL) / oc.len) + 1)
      for j = j0, j1 do
        local o = min(b, j * oc.len) - max(a, (j - 1) * oc.len)
        if o > 0 then veh, cov = veh + st.k[j] * o, cov + o end
      end
      local jm = clamp(floor(mid / oc.len) + 1, 1, oc.n)
      k[i] = cov > 0 and veh / cov or st.k[jm]
      q[i], vv[i], dayCap[i], block[i], cong[i] = st.q[jm], st.v[jm], st.dayCap[jm], st.block[jm], st.cong[jm]
    else
      local t, tj = tempAt(temps, id, chainOf((i - 0.5) * nc.len))
      if t then
        local ts = t.st
        k[i], q[i], vv[i], dayCap[i], block[i], cong[i] = ts.k[tj], ts.q[tj], ts.v[tj], ts.dayCap[tj], 0, ts.cong[tj]
      else
        -- no warmed state (should not happen): free flow at the cell's capacity share of the entry demand
        k[i], q[i], vv[i], dayCap[i], block[i], cong[i] = 0, 0, nc.vf[i], 1, 0, false
      end
      fromTemp[i] = true
    end
  end
  local wa, wb = ms.wa and ms.wa - dc, ms.wb and ms.wb - dc
  local function inWin(i) return wa and i >= wa and i <= wb end
  local upQ = st.upQ
  for _, t in ipairs(temps) do
    if t.id == id then
      local ts = t.st
      if t.side == 'down' then
        -- a queue from the new road's bottlenecks reaching back into the known road
        local first
        for i = 1, nc.n do
          local cm = chainOf((i - 0.5) * nc.len)
          if not fromTemp[i] and cm >= t.a and cm < t.splice then
            first = first or i
            local _, tj = tempAt(temps, id, cm)
            if tj and ts.cong[tj] and not cong[i] and not inWin(i) then
              k[i], cong[i], vv[i], q[i] = max(k[i], ts.k[tj]), true, ts.v[tj], ts.q[tj]
            end
          end
        end
        -- ... and further back than the pad (held in the temp model's entry queue)
        -- (stopping short of the micro window, whose cells take their density from its cars)
        if first and ts.upQ > 0.5 then
          local lo = (wb and wb < first) and wb + 1 or 1
          layQueue(k, cong, nc, first - 1, -1, ts.upQ, lo, nc.n)
        end
      elseif t.side == 'fresh' then
        upQ = ts.upQ
      else
        -- new road upstream: the old entry queue stands on it now, from the splice back; the rest of the new road
        -- and the new entry queue come from the warmed model
        local last
        for i = 1, nc.n do if fromTemp[i] and chainOf((i - 0.5) * nc.len) < t.splice then last = i end end
        if last then
          if ms.wa and ms.wa <= 1 then upQ = upQ + st.pendingIn; st.pendingIn = 0 end
          upQ = layQueue(k, cong, nc, last, -1, upQ, 1, nc.n) + ts.upQ
        end
      end
    end
  end
  -- ramps: queues carried over by place; new ramps from the warmed model
  local map = rampMap(cw.ramps, ncw.ramps, off)
  local rampQ, offQ = {}, {}
  for jn = 1, #ncw.ramps do rampQ[jn], offQ[jn] = 0, 0 end
  for j, jn in pairs(map) do rampQ[jn] = st.rampQ[j] or 0 end
  for jn, r in ipairs(ncw.ramps) do
    local carried = false
    for _, x in pairs(map) do if x == jn then carried = true end end
    if not carried then
      local t = tempAt(temps, id, chainOf(r.s))
      if t then
        for tj, tr in ipairs(t.cw.ramps) do
          local trc = t.a + tr.s / t.cw.line.length * (t.b - t.a)
          if tr.kind == r.kind and abs(trc - chainOf(r.s)) < 40 then rampQ[jn] = t.st.rampQ[tj] or 0 end
        end
      end
    end
  end
  -- demand noise keyed by ramp index
  local nz = W.noise and W.noise[id]
  if nz then
    local n2 = { block = nz.block, e = nz.e }
    for j, jn in pairs(map) do n2[jn] = nz[j] end
    W.noise[id] = n2
  end
  -- micro cars
  local keep = {}
  local rmap = map
  for _, car in ipairs(ms.cars) do
    local ns = car.s - off
    if fresh and car.pinned then
      keep[#keep + 1] = car
    elseif car.pinned or (ns - (car.len or 4.6) >= 0 and ns <= newL) then
      car.s, car.sPrev = ns, (car.sPrev or car.s + off) - off
      if car.exitJ then car.exitJ = rmap[car.exitJ] end
      keep[#keep + 1] = car
    else
      out.dropped = out.dropped + 1
      if env and env.onRemove then env.onRemove(car, 'stream') end
    end
  end
  ms.cars = keep
  out.carried = out.carried + #keep
  for _, b in ipairs(ms.blocks or {}) do b.s0, b.s1 = b.s0 - off, b.s1 - off end
  local ghost = {}
  for i, g in pairs(ms.ghost) do if i - dc >= 1 and i - dc <= nc.n then ghost[i - dc] = g end end
  local eased = {}
  for i, g in pairs(ms.eased or {}) do if i - dc >= 1 and i - dc <= nc.n then eased[i - dc] = g end end
  ms.ghost, ms.eased, ms._cnt = ghost, eased, nil
  -- the carriageway itself: the new line, cells, ramps, links and data (same table)
  for key, val in pairs(ncw) do
    if key ~= 'id' and key ~= 'opposite' and key ~= 'capFit' then cw[key] = val end
  end
  if (cw.capFit or 1) > 1 then for i = 1, nc.n do nc.cap[i] = nc.cap[i] * cw.capFit end end
  st.n, st.k, st.q, st.v, st.dayCap, st.block, st.cong = nc.n, k, q, vv, dayCap, block, cong
  st.rampQ, st.offQ, st.upQ = rampQ, offQ, upQ
  st._onAt, st._offAt, st._fl, st._offOut = nil, nil, nil, nil
  if ms.wa then
    ms.wa, ms.wb = wa, wb
    ms.sA, ms.sB = (wa - 1) * nc.len, wb * nc.len
    st.windowA, st.windowB = wa, wb
    micro.macroSetWindow(ms, st)
  end
  -- bookkeeping: road dropped behind and road added ahead change what the model holds (booked as in / out, so the
  -- conservation check keeps balancing)
  local net = macro.vehicles(st) - before
  if net > 0 then st.totalIn = st.totalIn + net else st.totalOut = st.totalOut - net end
  st.streamNet = (st.streamNet or 0) + net
  return dc
end

-- Apply a job: ncor is the new window in game coordinates (corridorLoad.usWindow), npack its pack (nil: a traced
-- road, mapstream.lua).
-- env = { onRemove(car, why), onMoved(id, off, cw, oldLine) }. Returns true, info or nil, why.
function M.apply(cor, W, job, ncor, npack, env)
  local t0 = os.clock()
  if not job.done then M.step(job, nil) end
  if job.err then return nil, 'warm-up failed: ' .. job.err end
  -- catch the warmed road up with the time that went by while it warmed
  local dt = config.v.macroStep_s
  local steps = min(300, floor((W.t - job.t0) / dt))
  for _, t in ipairs(job.temps) do
    local h = model.hour(t.W)
    for _ = 1, steps do
      h = h + dt / 3600
      macro.step(t.st, dt, model.stepDemand(t.W, t.cw, h % 24))
    end
  end
  -- offsets first (all or nothing)
  local offs = {}
  local fresh = job.fresh or {}
  for _, id in ipairs(cor.order) do
    local cw, ncw = cor.cways[id], ncor.cways[id]
    if not ncw then return nil, 'carriageway ' .. id .. ' missing' end
    if not fresh[id] then
      local o, n = cw.spec.chain, ncw.spec.chain
      local a, b = max(o.s0, n.s0), min(o.s1, n.s1)
      if b - a < 400 then return nil, 'no overlap on ' .. id end
      local cm = (a + b) / 2
      local sNew = (cm - n.s0) / (n.s1 - n.s0) * ncw.line.length
      local x, y = geo.sample(ncw.line, sNew, 0)
      local sOld, lat = geo.project(cw.line, x, y, (cm - o.s0) / (o.s1 - o.s0) * cw.line.length, 500)
      if not sOld or abs(lat) > 3 then return nil, 'lines do not match on ' .. id end
      offs[id] = sOld - sNew
    end
  end
  local out = { carried = 0, dropped = 0, cells = {} }
  for _, id in ipairs(cor.order) do
    local cw = cor.cways[id]
    local oldLine = cw.line
    out.cells[id] = moveOne(W, cw, ncor.cways[id], offs[id] or M.FRESH_OFF, job.temps, env, out, fresh[id])
    if fresh[id] then offs[id] = M.FRESH_OFF; out.fresh = (out.fresh or 0) + 1 end
    if env and env.onMoved then env.onMoved(id, offs[id], cw, oldLine, fresh[id]) end
  end
  if npack then       -- (none for a traced road growing on: mapstream.lua)
    npack.us.h = cor.us.h
    cor.pack, cor.us = npack, npack.us
    cor.name = npack.name
  end
  local s = M.stats
  s.moves, s.lastMs, s.lastWarmMs = s.moves + 1, (os.clock() - t0) * 1000, job.ms
  s.lastKm = (job.s0 - (job.oldS0 or job.s0)) / 1000
  s.carried, s.dropped = out.carried, out.dropped
  out.offs, out.ms, out.warmMs = offs, s.lastMs, job.ms
  return true, out
end

return M
