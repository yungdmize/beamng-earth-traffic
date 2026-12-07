-- hwTraffic corridor: the road the traffic model runs on. One or more carriageways (one-way polylines with lanes,
-- ramps and demand), cut into fixed cells for the macro model and fixed links for loading. Built from a corridor
-- pack (tools/build_corridor.py output, lat/lon) or, for testing on any map, from points in game coordinates.
local geo = require('hwTraffic/geo')
local config = require('hwTraffic/config')
local flowdefaults = require('hwTraffic/flowdefaults')

local M = {}

M.DAYTYPES = { 'weekday', 'saturday', 'sunday' }

-- Default hourly shares (fraction of daily volume per hour) for an urban interstate, by day type. These are the
-- tier 4 fallback when a pack gives no profile. Measured: PeMS D8 detectors that never congest (75 stations,
-- Jul-Aug 2016, both directions pooled), see docs/CALIBRATION.md. The old built-in shape had a 7.3% peak hour and a
-- 0.6% night hour; the detectors show 6.0% and 1.1% (a single direction's peak runs ~6.4%, up to 7.3% at the busiest).
M.DEFAULT_PROFILE = {
  weekday = { .0151, .0120, .0113, .0140, .0247, .0399, .0497, .0554, .0532, .0502, .0500, .0514,
              .0530, .0546, .0579, .0608, .0598, .0600, .0534, .0454, .0405, .0362, .0293, .0222 },
  saturday = { .0215, .0165, .0140, .0134, .0152, .0220, .0326, .0418, .0477, .0520, .0557, .0584,
               .0595, .0598, .0591, .0589, .0583, .0564, .0525, .0475, .0443, .0425, .0389, .0315 },
  sunday = { .0257, .0186, .0148, .0122, .0120, .0149, .0210, .0283, .0367, .0469, .0554, .0608,
             .0647, .0655, .0642, .0633, .0623, .0598, .0574, .0545, .0523, .0464, .0366, .0257 },
}
-- Tier 4 AADT per lane for OSM motorway by setting (two-way AADT per one-direction lane; halved per direction).
-- Urban 40000 = 20000 veh/day per lane each way: PeMS D8 detectors carry a median 25000 (p25 20000, p10 17000); the
-- old 22000 (11000 each way) was below every PeMS station but the quietest and could never form a jam.
-- Rural 12500 = 6250 each way (a rural 4-lane interstate at ~25000 AADT).
M.DEFAULT_AADT_PER_LANE = { urban = 40000, rural = 12500 }

-- Daily volume by day type relative to AADT, for day shapes that are shares of one day (sum 1). PeMS D8 weekdays
-- 1.00, Saturday 0.965, Sunday 0.865 of a weekday; normalised so the week averages 1. Profiles built from counts
-- (TMAS, detectors) are already volume / AADT per day type and are used as they are.
M.DAY_FACTOR = { weekday = 1.024, saturday = 0.988, sunday = 0.886 }
local profSum = setmetatable({}, { __mode = 'k' })   -- profile table -> sum of its 24 shares
-- Tier 4 in game now comes from flowdefaults (HPMS medians by lanes and setting) and worldflow on Earth;
-- DEFAULT_AADT_PER_LANE is kept for packs and tools that still name it.

local function clamp(x, a, b) if x < a then return a elseif x > b then return b end return x end

-- Hourly volume (veh/h) from a 24-value profile at a fractional hour (linear between hour centres).
function M.profileAt(profile, hour, daily)
  hour = hour % 24
  local h0 = math.floor(hour - 0.5) % 24
  local t = (hour - 0.5) - math.floor(hour - 0.5)
  local a, b = profile[h0 + 1], profile[(h0 + 1) % 24 + 1]
  local share = a + (b - a) * t
  return share * (daily or 1)
end

function M.dayType(weekday, holiday)
  if holiday then return 'sunday' end
  if weekday == 7 then return 'saturday' end   -- os.date('*t').wday: 1 = Sunday, 7 = Saturday
  if weekday == 1 then return 'sunday' end
  return 'weekday'
end

-- Build one carriageway from game-coordinate points.
-- spec = { id, name, points = {{x,y,z},...}, lanes = {per point} or number, speed_kmh = {per point} or number,
--          ramps = {{s_m, kind='on'|'off', lanes, length_m, name, flow = {weekday={24}...} or nil, split = 0..1}},
--          demand = { aadt, profile = {weekday=..}, tier, tiers = {...}, provenance }, opposite = id }
function M.buildCarriageway(spec)
  local line = geo.polyline(spec.points)
  if not line then return nil, 'fewer than 2 points' end
  local v = config.v
  local cw = { id = spec.id, name = spec.name or spec.id, line = line, opposite = spec.opposite,
    ramps = {}, demand = spec.demand or {}, spec = spec }
  -- per-vertex lanes / speeds to per-cell
  local function perPoint(field, default)
    local f = spec[field]
    if type(f) == 'number' then return function() return f end end
    if type(f) ~= 'table' or #f == 0 then return function() return default end end
    return function(s)
      local i = geo.seg(line, s)
      return f[i] or f[#f] or default
    end
  end
  local lanesAt, speedAt = perPoint('lanes', 3), perPoint('speed_kmh', v.vf_kmh)
  local nCells = math.max(1, math.floor(line.length / v.cell_m + 0.5))
  local cl = line.length / nCells
  cw.cells = { n = nCells, len = cl, lanes = {}, vf = {}, posted = {}, cap = {}, kj = {}, w = {}, s0 = {}, bneck = {} }
  local c = cw.cells
  for i = 1, nCells do
    local s0, s1 = (i - 1) * cl, i * cl
    -- the narrowest lane count over the cell sets its capacity (a lane drop is a bottleneck)
    local lmin = math.huge
    for k = 0, 4 do lmin = math.min(lmin, lanesAt(s0 + (s1 - s0) * k / 4)) end
    c.lanes[i] = math.max(1, lmin)
    c.vf[i] = math.min(speedAt((s0 + s1) / 2) * v.overPosted, v.vf_kmh * 1.15) / 3.6   -- m/s; drivers run over posted
    c.posted[i] = speedAt((s0 + s1) / 2) / 3.6                                      -- (our build) the limit itself, m/s
    c.cap[i] = v.capacity_vhl / 3600                                                -- veh/s/lane
    c.kj[i] = v.jamDensity_vkl / 1000                                               -- veh/m/lane
    c.w[i] = v.waveSpeed_kmh / 3.6
    c.s0[i] = s0
    c.bneck[i] = 1.0
  end
  for _, r in ipairs(spec.ramps or {}) do
    local ramp = { s = clamp(r.s_m or 0, 0, line.length), kind = r.kind, lanes = r.lanes or 1,
      length = r.length_m or 250, name = r.name, flow = r.flow, split = r.split, aadt = r.aadt,
      share = r.share, fromData = r.fromData }
    ramp.cell = clamp(math.floor(ramp.s / cl) + 1, 1, nCells)
    cw.ramps[#cw.ramps + 1] = ramp
  end
  table.sort(cw.ramps, function(a, b) return a.s < b.s end)
  -- weaving / merge capacity adjustment (HCM style, simplified): merge cells lose 5%, a lane drop's cell 10%
  for _, r in ipairs(cw.ramps) do
    if r.kind == 'on' then c.bneck[r.cell] = math.min(c.bneck[r.cell], v.mergeCapFactor) end
  end
  M.anchorLanes(c, v.auxRun_m)
  for i = 2, nCells do
    if c.lanes[i] < c.lanes[i - 1] then c.bneck[i] = math.min(c.bneck[i], v.laneDropCapFactor) end
  end
  for _, b in ipairs(spec.bottlenecks or {}) do
    local i = clamp(math.floor((b.s_m or 0) / cl) + 1, 1, nCells)
    c.bneck[i] = math.min(c.bneck[i], b.factor or 0.9)
  end
  -- links: fixed chunks of link_m for loading and the data tier
  cw.links = {}
  local nl = math.max(1, math.ceil(line.length / v.link_m))
  for k = 1, nl do
    local s0, s1 = (k - 1) * v.link_m, math.min(line.length, k * v.link_m)
    cw.links[k] = { id = string.format('%s:%d', cw.id, k), s0 = s0, s1 = s1,
      c0 = clamp(math.floor(s0 / cl) + 1, 1, nCells), c1 = clamp(math.ceil(s1 / cl), 1, nCells),
      tier = (spec.linkTiers and spec.linkTiers[k]) or cw.demand.tier or 4, loaded = true }
  end
  -- unmatched cells (pack points that could not be placed in game) are flagged by the engine side
  cw.unmatched = {}
  return cw
end

-- Demand: entry flow (veh/s, all lanes) at the carriageway's upstream end at a fractional hour.
function M.entryFlow(cw, hour, dayType, forceTier)
  local d = cw.demand or {}
  local tier = forceTier and forceTier > 0 and forceTier or (d.tier or 4)
  local src = d.tiers and d.tiers[tier] or d.tiers and d.tiers[tostring(tier)] or d
  local prof = (src.profile and (src.profile[dayType] or src.profile.weekday)) or M.DEFAULT_PROFILE[dayType]
  local aadt = src.aadt
  if not aadt then
    local lanes = cw.cells.lanes[1] or 3
    aadt = flowdefaults.twoWay(lanes, d.roadClass, d.setting)
  end
  -- AADT counts both directions on many sources; packs store one-direction AADT (dirAadt) when they know it
  local daily = src.dirAadt or aadt * (src.directionalSplit or 0.5)
  local sum = profSum[prof]
  if not sum then
    sum = 0
    for h = 1, 24 do sum = sum + (prof[h] or 0) end
    profSum[prof] = sum
  end
  if math.abs(sum - 1) < 0.03 then daily = daily * (M.DAY_FACTOR[dayType] or 1) end
  return M.profileAt(prof, hour, daily) / 3600, tier
end

function M.rampFlow(cw, ramp, hour, dayType, mainFlow)
  if ramp.kind == 'on' then
    if ramp.flow then
      local prof = ramp.flow[dayType] or ramp.flow.weekday
      if prof then return M.profileAt(prof, hour, 1) / 3600 end
    end
    -- default: an on-ramp carries ~8% of the mainline's flow
    return (mainFlow or 0) * (ramp.share or 0.08)
  end
  return 0
end

function M.offSplit(ramp) return ramp.split or 0.08 end

-- A corridor: carriageways by id.
function M.new(name, source)
  return { name = name, source = source, cways = {}, order = {}, meta = {} }
end

function M.add(cor, cw)
  cor.cways[cw.id] = cw
  cor.order[#cor.order + 1] = cw.id
end

-- Turn a decoded pack into carriageway specs in game coordinates. toGame(lat, lon, h) -> x, y, z (BeamNG.Earth api).
-- zOf(x, y, packZ) can replace the z (ground snapping); without it the pack's elevation is used.
function M.fromPack(pack, toGame, zOf)
  if type(pack) ~= 'table' or type(pack.carriageways) ~= 'table' then return nil, 'not a corridor pack' end
  local cor = M.new(pack.name or 'pack', 'pack')
  cor.meta = { version = pack.version, created = pack.created, provenance = pack.provenance, sources = pack.sources }
  for _, c in ipairs(pack.carriageways) do
    local pts = {}
    for i, p in ipairs(c.points or {}) do
      local x, y, z = toGame(p[1], p[2], p[3] or 0)
      if x then
        if zOf then z = zOf(x, y, z) or z end
        pts[#pts + 1] = { x, y, z }
      end
    end
    local spec = { id = c.id, name = c.name, points = pts, lanes = c.lanes, speed_kmh = c.speed_kmh,
      ramps = c.ramps, demand = c.demand, opposite = c.opposite, bottlenecks = c.bottlenecks,
      linkTiers = c.linkTiers, ll = c.points, data = c.data, chain = c.chain }
    local cw, err = M.buildCarriageway(spec)
    if cw then M.add(cor, cw) else return nil, 'carriageway ' .. tostring(c.id) .. ': ' .. tostring(err) end
  end
  if #cor.order == 0 then return nil, 'pack has no usable carriageway' end
  return cor
end

-- Lane centre offset (m right of the carriageway's reference line) for lane index (0 = rightmost) of n lanes.
-- The reference line is the OSM way, drawn at the carriageway's centre.
-- Auxiliary lanes out of the lane count. The OSM lanes tag counts an auxiliary lane (an on-ramp's acceleration
-- lane, an exit lane) on a short stretch, but the way's line does not move: centred on the line, every lane jumped
-- half a lane sideways there and back after it (owner 2026-12-03: "Cars often still aren't in their correct lanes",
-- I-40 west of Albuquerque: 2 and 3 lanes every few hundred metres). A wider run of at most auxRun_m between
-- narrower ones keeps the narrower count: the through lanes stay where they are, and the ramp zones (lane -1, right
-- of lane 0) are the acceleration and deceleration lanes. (Lane 0 is the rightmost and the model drops the highest
-- lane, so keeping the extra lane would have put it on the median side.) c.lanesRef keeps the count as laid out.
function M.anchorLanes(c, auxRun_m)
  c.lanesRef = {}
  for i = 1, c.n do c.lanesRef[i] = c.lanes[i] end
  local maxCells = math.floor((auxRun_m or 0) / c.len + 0.5)
  local i = 2
  while i <= c.n do
    local base = c.lanes[i - 1]
    if c.lanes[i] > base then
      local j = i
      while j < c.n and c.lanes[j + 1] > base do j = j + 1 end
      if j < c.n and j - i + 1 <= maxCells then
        local ref = math.max(base, c.lanes[j + 1])
        for k = i, j do
          c.lanesRef[k] = math.min(c.lanes[k], ref)
          c.lanes[k] = c.lanesRef[k]
        end
      end
      i = j + 1
    else
      i = i + 1
    end
  end
end

function M.laneOffset(lane, n)
  return ((n - 1) / 2 - lane) * config.v.laneWidth_m
end

function M.lanesAt(cw, s)
  local c = cw.cells
  local i = clamp(math.floor(s / c.len) + 1, 1, c.n)
  return c.lanes[i], i
end

-- World pose of a model car: x, y, z, dx, dy
function M.pose(cw, s, lane, latShift)
  local _, i = M.lanesAt(cw, s)
  local n = (cw.cells.lanesRef or cw.cells.lanes)[i]
  local off = M.laneOffset(lane, n) + (latShift or 0)
  return geo.sample(cw.line, s, off)
end

-- Pure: true when carriageway `cw` has at least `minRunwayM` of remaining corridor ahead of `s`.
function M.hasRunway(cw, s, minRunwayM)
  minRunwayM = tonumber(minRunwayM) or 0
  if minRunwayM <= 0 then return true end
  if not (cw and cw.line and tonumber(cw.line.length)) then return false end
  return (cw.line.length - (tonumber(s) or 0)) >= minRunwayM
end

return M
