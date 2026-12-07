-- hwTraffic mapstream: an estimated corridor (main.mapFallback, a road traced on BeamNG.Earth's road graph) grows on
-- ahead with the traffic carried over, the way stream.lua moves a data corridor (reach-ahead plan, Stage 1b; Aidan
-- 2026-12-06: "roads using in game generated data often don't extend far from the player").
--
-- Up to now followMap unloaded the traced corridor near its end and started a new model on a new trace: every car round
-- the player was dropped and eased in again every 7-15 s at 100 km/h. Now, while the player drives the last
-- MAP_GROW_M of the corridor, the road is traced again from where they are (on Earth's whole graph, earthroads.lua),
-- lined up with the running corridor, and the new road ahead is warmed on its own (as stream.prepare does) over a few
-- frames; then stream.apply moves the running model onto the new lines: macro cells, queues, micro cars and real cars
-- keep their state, shifted to the new s.
--
-- A traced road has no chain of its own: its "chain" coordinate is metres along the first trace, carried on by each
-- new trace through where the two lines meet. Every map line is a whole number of cell_m long and every new line starts
-- on a cell boundary of the old one, so a move is a whole number of cells (moveOne needs that).
local config = require('hwTraffic/config')
local corridor = require('hwTraffic/corridor')
local geo = require('hwTraffic/geo')
local model = require('hwTraffic/model')
local stream = require('hwTraffic/stream')

local M = {}

local floor, ceil, max, min, abs = math.floor, math.ceil, math.max, math.min, math.abs

M.MATCH_M = 3         -- the old and the new line of a carriageway must lie within this of each other
M.MIN_M = 400         -- the new line must overlap the old by this much (stream.apply's own check)
M.stats = { grown = 0, failed = 0, lastWhy = nil, lastMs = 0, lastWarmMs = 0 }

local function clamp(x, a, b) if x < a then return a elseif x > b then return b end return x end

-- spec.lineZ (ground.lua: true, or { a, b } the stretch traced from the road graph) of a line of length len whose
-- points moved by off m along it: { a, b } clipped to [0, len], nil when nothing of it is left. true is the whole
-- line (a cut of a wholly traced line stays wholly traced).
function M.zRange(z, off, len)
  if z == true then return true end
  if type(z) ~= 'table' then return nil end
  local a, b = math.max(0, z[1] + off), math.min(len, z[2] + off)
  if b - a < 1 then return nil end
  return { a, b }
end

-- [a, b] (m along its line) of a corridor spec (game-coordinate points, per-segment lanes and speeds, ramps at s_m):
-- a new spec, its ramps shifted to start at 0
function M.cutSpec(spec, a, b)
  local line = geo.polyline(spec.points)
  if not line then return nil end
  a, b = clamp(a, 0, line.length), clamp(b, 0, line.length)
  if b - a < 1 then return nil end
  local pts, ss = {}, {}
  local function add(s)
    local x, y, z = geo.sample(line, s, 0)
    pts[#pts + 1], ss[#ss + 1] = { x, y, z }, s
  end
  add(a)
  for i = 1, line.n do
    if line.ss[i] > a + 0.5 and line.ss[i] < b - 0.5 then pts[#pts + 1], ss[#ss + 1] = { line.xs[i], line.ys[i], line.zs[i] }, line.ss[i] end
  end
  add(b)
  local lanes, speeds = {}, {}
  local L, V = spec.lanes, spec.speed_kmh
  for k = 1, #pts - 1 do
    local i = geo.seg(line, (ss[k] + ss[k + 1]) / 2)
    if type(L) == 'table' then lanes[k] = L[i] or L[#L] end
    if type(V) == 'table' then speeds[k] = V[i] or V[#V] end
  end
  local ramps = {}
  for _, r in ipairs(spec.ramps or {}) do
    if r.s_m and r.s_m > a + 50 and r.s_m < b - 50 then
      local c = {}
      for k, v in pairs(r) do c[k] = v end
      c.s_m = r.s_m - a
      ramps[#ramps + 1] = c
    end
  end
  local out = {}
  for k, v in pairs(spec) do out[k] = v end
  out.points, out.ramps = pts, ramps
  out.lanes = type(L) == 'table' and lanes or L
  out.speed_kmh = type(V) == 'table' and speeds or V
  out.chain = nil
  out.lineZ = M.zRange(spec.lineZ, -a, b - a)
  return out
end

-- A carriageway rebuilt over [a, b] of its line, or nil. as: the running carriageway it takes the place of (its id,
-- name and opposite), when that is not cw itself
local function cutCw(cw, a, b, as)
  local spec = M.cutSpec(cw.spec, a, b)
  if not spec then return nil end
  as = as or cw
  spec.id, spec.name = as.id, as.name
  local ncw = corridor.buildCarriageway(spec)
  if ncw then ncw.opposite = as.opposite end
  return ncw
end

-- Every carriageway of a freshly traced corridor cut to a whole number of cells (its end trimmed), with its chain
-- coordinate starting at 0. In place; false when a line is shorter than two cells.
function M.snap(cor)
  local g = config.v.cell_m
  for _, id in ipairs(cor.order) do
    local cw = cor.cways[id]
    local L = floor(cw.line.length / g) * g
    if L < 2 * g then return false end
    if L < cw.line.length - 0.01 then
      local ncw = cutCw(cw, 0, L)
      if not ncw then return false end
      cor.cways[id] = ncw
      cw = ncw
    end
    cw.spec.chain = { id = 'map:' .. id, s0 = 0, s1 = cw.line.length }
  end
  return true
end

-- The offset (old s = new s + off) where the new line of a carriageway runs on the old one, from the point (px, py)
-- both pass near, checked at a second point; nil, why when they are not the same road.
local function offsetOf(old, new, px, py)
  local sO, latO = geo.project(old, px, py)
  local sN, latN = geo.project(new, px, py)
  if not (sO and sN) then return nil, 'no projection' end
  if abs(latO - latN) > M.MATCH_M then return nil, string.format('lines %.1f m apart', abs(latO - latN)) end
  local off = sO - sN
  -- a second point 300 m along (either way, whichever both lines have)
  for _, d in ipairs({ 300, -300, 150, -150 }) do
    local s2 = sN + d
    if s2 > 0 and s2 < new.length and s2 + off > 0 and s2 + off < old.length then
      local x, y = geo.sample(new, s2, 0)
      local s3, lat3 = geo.project(old, x, y, s2 + off, 400)
      if not s3 or abs(lat3) > M.MATCH_M or abs(s3 - (s2 + off)) > 5 then
        return nil, 'lines part ' .. d .. ' m along'
      end
      return off
    end
  end
  return nil, 'no second point'
end

-- The carriageway of the new trace that runs on old carriageway cw: the same way at the player's place, the nearest
-- line there. A new trace's A is always the player's own direction (corridorLoad.buildHere), so when the player drives
-- the running corridor's B, the new A is the old B (AK-2 game check 2026-12-06: matched A to A, "lines 5.0 m apart",
-- and the corridor was never grown again). Returns the new carriageway, or nil and the nearest gap (m).
local function pairOf(cw, ncor, px, py)
  local sO, latO = geo.project(cw.line, px, py)
  if not sO then return nil end
  local _, _, _, dxO, dyO = geo.sample(cw.line, sO, 0)
  local best, bestD
  for _, nid in ipairs(ncor.order) do
    local nw = ncor.cways[nid]
    local sN, latN = geo.project(nw.line, px, py)
    if sN then
      local _, _, _, dxN, dyN = geo.sample(nw.line, sN, 0)
      local d = abs(latO - latN)
      if dxO * dxN + dyO * dyN > 0.5 and (not bestD or d < bestD) then best, bestD = nw, d end
    end
  end
  if best and bestD <= M.MATCH_M then return best end
  return nil, bestD
end

-- the temp model of new carriageway ncw over [a, b] of its line (stream.lua's tempModel without the data)
local function tempModel(ncw, a, b, cw, W, k)
  local spec = M.cutSpec(ncw.spec, a, b)
  local tcw = spec and corridor.buildCarriageway(spec)
  if not tcw then return nil end
  local tcor = corridor.new('grow', 'map')
  corridor.add(tcor, tcw)
  tcw.capFit = cw.capFit or 1
  if tcw.capFit > 1 then for i = 1, tcw.cells.n do tcw.cells.cap[i] = tcw.cells.cap[i] * tcw.capFit end end
  local tW = model.new(tcor, { hour = model.hour(W), dayType = W.dayType, seed = (W.seed or 7) * 31 + k + M.stats.grown })
  tW.dayFactor = W.dayFactor
  local ch = ncw.spec.chain
  return { W = tW, st = tW.mac[tcw.id], cw = tcw, a = ch.s0 + a, b = ch.s0 + b, id = cw.id }
end

-- Plan growing the running corridor cor (model W) onto the new trace ncor (corridorLoad.buildHere from the player's
-- place px, py): line up every carriageway, cut the new lines to whole cells, start warming the new road.
-- Returns a job (stream.step it, then M.apply), or nil, why, lost (the caller rebuilds as before). lost: the
-- player's own carriageway (playerId) has no line of the new trace near it: the player is on another road now.
M.LOST_M = 10
-- (our build) replace: the id of a carriageway (the other way of the player's) that is not grown on but taken afresh
-- from the new trace: the new trace's carriageway running against the player's, warmed whole; the old one's cars go
-- (stream.apply, job.fresh). The player's own carriageway grows on as ever, its traffic kept. Before, a lost other way
-- rebuilt the whole corridor and the player's side lost its traffic with it (Moscow 2026-12-07, a jam gone in view).
M.FRESH_NEAR_M = 60      -- the new other way must pass this close to the player
function M.prepare(cor, W, ncor, px, py, playerId, replace)
  local g = config.v.cell_m
  local pad = config.v.usPrewarmPad_m
  local job = { temps = {}, t0 = W.t, ms = 0, cways = {}, fresh = {} }
  local taken, ids = {}, {}
  -- the player's carriageway first: whether the player is still on the corridor's road is the question that matters most
  if cor.cways[playerId] then ids[1] = playerId end
  for _, id in ipairs(cor.order) do if id ~= playerId then ids[#ids + 1] = id end end
  -- one carriageway lined up with its new line: ncw, cw, o (old chain), n (new chain), L; or nil, why, lost
  local function plan(id)
    local cw = cor.cways[id]
    local nw, gap = pairOf(cw, ncor, px, py)
    if not nw or taken[nw] then
      local why = gap and string.format('%s: lines %.1f m apart', id, gap) or ('carriageway ' .. id .. ' not traced again')
      return nil, why, id == playerId and (not gap or gap > M.LOST_M)
    end
    taken[nw] = true
    local o = cw.spec and cw.spec.chain
    if not o or abs(cw.cells.len - g) > 0.01 then return nil, 'the running corridor is not on the cell grid' end
    local off, why = offsetOf(cw.line, nw.line, px, py)
    if not off then return nil, id .. ': ' .. why end
    -- start the new line on a cell boundary of the old one: trim t m off its start
    local t = ceil(off / g - 1e-6) * g - off
    local L = floor((nw.line.length - t) / g) * g
    if L < 2 * g then return nil, id .. ': new line too short' end
    local ncw = cutCw(nw, t, t + L, cw)
    if not ncw then return nil, id .. ': could not cut the new line' end
    local s0 = o.s0 + off + t
    ncw.spec.chain = { id = o.id, s0 = s0, s1 = s0 + L }
    local n = ncw.spec.chain
    if min(o.s1, n.s1) - max(o.s0, n.s0) < M.MIN_M then return nil, id .. ': too little overlap' end
    return ncw, cw, o, n, L
  end
  -- the other way taken afresh: the new trace's carriageway not yet taken that runs against the player's, near him
  local function fresh(id)
    local cw = cor.cways[id]
    local pc = cor.cways[playerId]
    local sP = pc and geo.project(pc.line, px, py)
    if not sP then return nil, id .. ': no player line' end
    local _, _, _, pdx, pdy = geo.sample(pc.line, sP, 0)
    local best, bestD
    for _, nid in ipairs(ncor.order) do
      local nw = ncor.cways[nid]
      if not taken[nw] then
        local sN, _, d2 = geo.project(nw.line, px, py)
        if sN then
          local _, _, _, dx, dy = geo.sample(nw.line, sN, 0)
          if pdx * dx + pdy * dy < -0.5 and (not bestD or d2 < bestD) then best, bestD = nw, d2 end
        end
      end
    end
    if not best or bestD > M.FRESH_NEAR_M * M.FRESH_NEAR_M then return nil, id .. ': no other way near the player' end
    local L = floor(best.line.length / g) * g
    if L < 2 * g then return nil, id .. ': new other way too short' end
    local ncw = cutCw(best, 0, L, cw)
    if not ncw then return nil, id .. ': could not cut the new other way' end
    taken[best] = true
    M.stats.fresh = (M.stats.fresh or 0) + 1
    ncw.spec.chain = { id = 'map:' .. id .. '#' .. M.stats.fresh, s0 = 0, s1 = L }
    local tm = tempModel(ncw, 0, L, cw, W, #job.temps)
    if not tm then return nil, id .. ': could not warm the new other way' end
    tm.side, tm.splice = 'fresh', -math.huge
    job.temps[#job.temps + 1] = tm
    return ncw
  end
  for _, id in ipairs(ids) do
    local ncw, cw, o, n, L
    if id == replace and id ~= playerId and job.cways[playerId] then
      ncw, cw = fresh(id)
      if ncw then job.fresh[id], job.freshN = true, (job.freshN or 0) + 1 end
    else
      ncw, cw, o, n, L = plan(id)
    end
    if ncw and job.fresh[id] then
      job.cways[id] = ncw
    elseif not ncw then
      local why, lost = cw, o
      -- another carriageway than the player's that does not line up (the opposite route chain took another branch,
      -- AK-2 autopilot run 2026-12-06: "B: lines part 300 m along", then the whole corridor never grew again): it
      -- stays as it is, the player's own grows on
      if id == playerId or not job.cways[playerId] then return nil, why, lost end
      local old = cor.cways[id]
      local keep = cutCw(old, 0, old.line.length, old)
      if not keep then return nil, why end
      keep.spec.chain = { id = old.spec.chain.id, s0 = old.spec.chain.s0, s1 = old.spec.chain.s1 }
      job.cways[id], job.kept = keep, (job.kept and job.kept .. ', ' or '') .. why
      M.stats.kept = (M.stats.kept or 0) + 1
    else
      job.cways[id] = ncw
      -- the new road downstream (past the old end) and upstream (before the old start), each warmed with pad of the
      -- known road next to it, as stream.prepare does
      if n.s1 > o.s1 + 1 then
        local tm = tempModel(ncw, max(0, o.s1 - pad - n.s0), L, cw, W, #job.temps)
        if tm then
          tm.side, tm.splice = 'down', o.s1
          local h = model.hour(W)
          local i = clamp(floor((tm.a - o.s0) / (o.s1 - o.s0) * cw.cells.n) + 1, 1, cw.cells.n)
          local fT = stream.meanFlowInto(tm.W, tm.cw, 1, h)
          if fT > 1e-6 then tm.W.dayFactor = W.dayFactor * clamp(stream.meanFlowInto(W, cw, i, h) / fT, 0.5, 2) end
          job.temps[#job.temps + 1] = tm
        end
      end
      if n.s0 < o.s0 - 1 then
        local tm = tempModel(ncw, 0, min(L, o.s0 + pad - n.s0), cw, W, #job.temps)
        if tm then tm.side, tm.splice = 'up', o.s0; job.temps[#job.temps + 1] = tm end
      end
    end
  end
  local first = job.cways[cor.order[1]].spec.chain
  job.s0, job.s1, job.oldS0 = first.s0, first.s1, cor.cways[cor.order[1]].spec.chain.s0
  job.co = coroutine.create(function()
    for _, t in ipairs(job.temps) do model.warmStart(t.W, nil, true) end
  end)
  return job
end

M.step = stream.step

-- Move the running corridor onto the job's new lines (stream.apply with no data pack). env as for stream.apply.
function M.apply(cor, W, job, env)
  local ncor = corridor.new(cor.name or 'here', 'map')
  for _, id in ipairs(cor.order) do corridor.add(ncor, job.cways[id]) end
  local ok, info = stream.apply(cor, W, job, ncor, nil, env)
  if ok then
    M.stats.grown, M.stats.lastMs, M.stats.lastWarmMs = M.stats.grown + 1, info.ms, info.warmMs
  else
    M.stats.failed, M.stats.lastWhy = M.stats.failed + 1, info
  end
  return ok, info
end

-- ------------------------------------------------------------------ plan step 3: on along Earth's far routes
-- A freshly traced corridor (corridorLoad.buildHere, before snap) reaches only as far as Earth's road graph, ~1.1 km.
-- Earth's distant-traffic routes (earthroutes.lua chains) go on for kilometres: carriageway A is carried on along the
-- chain from its end, and B (the other way, whose start is ahead) gets the opposite chain put in front of it.
-- The added road keeps the lanes and speed of the traced road's end (the routes carry no lanes; Earth caps their speed
-- at 100 km/h). JOIN_SKIP_M of the chain is left out at the joint (the route line lies up to ~2 m from ours).
-- Returns the metres added ahead on A (0 when no route went on).
M.JOIN_SKIP_M = 20
M.EXTEND_M = 6000

local function lastOf(t) return type(t) == 'table' and t[#t] or t end
local function firstOf(t) return type(t) == 'table' and t[1] or t end

local function rebuilt(cw, spec)
  local ncw = corridor.buildCarriageway(spec)
  if ncw then ncw.opposite = cw.opposite end
  return ncw
end

function M.extendFromRoutes(cor, routes)
  local A = cor.cways[cor.order[1]]
  if not (A and routes and routes.chainFrom) then return 0 end
  local L = A.line
  local ex, ey = geo.sample(L, L.length, 0)
  local bx, by = geo.sample(L, math.max(0, L.length - 40), 0)
  local ch = routes.chainFrom(ex, ey, ex - bx, ey - by, { maxM = M.EXTEND_M + M.JOIN_SKIP_M })
  if not ch or ch.length < M.JOIN_SKIP_M + 200 then return 0 end
  -- A: the chain after JOIN_SKIP_M
  local spec = A.spec
  local pts, lanes, speeds = {}, {}, {}
  for k, p in ipairs(spec.points) do pts[k] = p end
  for k, v in ipairs(type(spec.lanes) == 'table' and spec.lanes or {}) do lanes[k] = v end
  for k, v in ipairs(type(spec.speed_kmh) == 'table' and spec.speed_kmh or {}) do speeds[k] = v end
  local lane, speed = lastOf(spec.lanes) or 2, lastOf(spec.speed_kmh) or 100
  local added = 0
  for k = 1, ch.n do
    if ch.ss[k] >= M.JOIN_SKIP_M then
      pts[#pts + 1] = { ch.xs[k], ch.ys[k], ch.zs[k] }
      if type(spec.lanes) == 'table' then lanes[#pts - 1] = lane end
      if type(spec.speed_kmh) == 'table' then speeds[#pts - 1] = speed end
      added = ch.ss[k]
    end
  end
  if added <= 0 then return 0 end
  local na = {}
  for k, v in pairs(spec) do na[k] = v end
  na.points = pts
  -- (the graph's heights end where the routes take over: ground.lua lineZ)
  na.lineZ = M.zRange(spec.lineZ == true and { 0, L.length } or spec.lineZ, 0, L.length)
  if type(spec.lanes) == 'table' then na.lanes = lanes end
  if type(spec.speed_kmh) == 'table' then na.speed_kmh = speeds end
  local nA = rebuilt(A, na)
  if not nA then return 0 end
  cor.cways[A.id] = nA
  local gained = nA.line.length - L.length
  -- B: the opposite chain in front of it, up to where it meets B's start
  local B = A.opposite and cor.cways[A.opposite]
  local o = B and routes.opposite and routes.opposite(ch)
  if o and o.n >= 2 then
    local ol = geo.polyline((function() local t = {} for k = 1, o.n do t[k] = { o.xs[k], o.ys[k], o.zs[k] } end return t end)())
    local bx0, by0 = geo.sample(B.line, 0, 0)
    local sB, lat
    if ol then sB, lat = geo.project(ol, bx0, by0) end
    if sB and lat and abs(lat) < 40 and sB > M.JOIN_SKIP_M + 200 then
      local bs = B.spec
      local front = {}
      for k = 1, o.n do if o.ss[k] <= sB - M.JOIN_SKIP_M then front[#front + 1] = { o.xs[k], o.ys[k], o.zs[k] } end end
      if #front >= 2 then
        local nb = {}
        for k, v in pairs(bs) do nb[k] = v end
        local p2 = {}
        for _, p in ipairs(front) do p2[#p2 + 1] = p end
        for _, p in ipairs(bs.points) do p2[#p2 + 1] = p end
        nb.points = p2
        local fl = geo.polyline(front)
        local x1, y1 = front[#front][1], front[#front][2]
        local shift = (fl and fl.length or 0) + math.sqrt((bs.points[1][1] - x1) ^ 2 + (bs.points[1][2] - y1) ^ 2)
        -- (the routes in front of it: the graph's heights start shift m on, ground.lua lineZ)
        nb.lineZ = M.zRange(bs.lineZ == true and { 0, B.line.length } or bs.lineZ, shift, shift + B.line.length)
        local function prefixed(t, v)
          if type(t) ~= 'table' then return t end
          local out = {}
          for _ = 1, #front do out[#out + 1] = v end
          for _, x in ipairs(t) do out[#out + 1] = x end
          return out
        end
        nb.lanes = prefixed(bs.lanes, firstOf(bs.lanes) or 2)
        nb.speed_kmh = prefixed(bs.speed_kmh, firstOf(bs.speed_kmh) or 100)
        local ramps = {}
        for _, r in ipairs(bs.ramps or {}) do
          local c = {}
          for k, v in pairs(r) do c[k] = v end
          c.s_m = (r.s_m or 0) + shift
          ramps[#ramps + 1] = c
        end
        nb.ramps = ramps
        local nB = rebuilt(B, nb)
        if nB then cor.cways[B.id] = nB end
      end
    end
  end
  M.stats.extended = (M.stats.extended or 0) + 1
  M.stats.lastExtendM = gained
  return gained
end

return M
