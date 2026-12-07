-- hwTraffic corridorLoad: gets a corridor into game coordinates.
--  1) a corridor pack (tools/build_corridor.py output, lat/lon) through BeamNG.Earth's toGame, re-placed at every
--     rebase; elevation from the pack plus an offset calibrated against the ground near the player;
--  2) "build here": a corridor traced from the game's own road graph (map.getMap()) from where the player is, so
--     the mod can be tested on any map (West Coast USA, Italy, ...) with tier-4 default demand.
local corridor = require('hwTraffic/corridor')
local geo = require('hwTraffic/geo')
local config = require('hwTraffic/config')
local diag = require('hwTraffic/diag')
local world = require('hwTraffic/world')
local usdata = require('hwTraffic/usdata')
local worldflow = require('hwTraffic/worldflow')
local earthroads = require('hwTraffic/earthroads')

local M = {}
M.stats = {}

M.PACK_DIRS = { '/hwTraffic/corridors/', '/settings/hwTraffic/corridors/' }

function M.listPacks()
  local out = {}
  for _, d in ipairs(M.PACK_DIRS) do
    for _, f in ipairs(world.findFiles(d, '*.json')) do out[#out + 1] = f end
  end
  table.sort(out)
  return out
end

-- Load a pack in game coordinates (needs BeamNG.Earth ready). Returns corridor or nil, err.
function M.loadPack(path)
  local pack, err = world.readJson(path)
  if not pack then return nil, 'cannot read ' .. path .. ': ' .. tostring(err) end
  if not world.earthReady() then return nil, 'BeamNG.Earth is not ready (load the BeamNG.Earth level first)' end
  local cor, e2 = corridor.fromPack(pack, function(lat, lon, h) return world.toGame(lat, lon, h) end)
  if not cor then return nil, e2 end
  cor.path, cor.pack = path, pack
  cor.zOffset = 0
  return cor
end

-- ------------------------------------------------------------------ all-US highway data (usdata.lua)
local usInit = false
M.readYield = nil   -- set by main.lua's soft load while its coroutine runs
local function us()
  if not usInit then
    usdata.init(function(path)
      local t = world.readJson(path)
      if M.readYield then M.readYield() end   -- a soft load (main.lua) gives the frame back after each file
      return t
    end)
    usInit = true
  end
  return usdata
end
M.us = us

-- forget cached US files (after copying a new build into the user folder)
function M.usReload() usInit = false end

function M.usAvailable() return us().available() end

-- The motorway under the player from the US data, as a corridor: config.v.usBehind_m back, usAhead_m on, both
-- carriageways. Needs BeamNG.Earth (its position and toGame).
function M.loadUS()
  local u = us()
  if not u.available() then return nil, 'no US highway data installed (see docs/US_DATA.md)' end
  if not world.earthReady() then return nil, 'BeamNG.Earth is not ready (load the BeamNG.Earth level first)' end
  local p = world.pose()
  if not p then return nil, 'BeamNG.Earth gave no position' end
  -- a data road found only near the player (usdata.NEAR_M, for on-ramps and the roadside) loses to a fast divided road
  -- the player is on (#107, 2026-12-06: worldwide, a trunk expressway beside or across a motorway in the data must get
  -- its own estimated traffic, not the motorway's)
  local notNear = function(d)
    return config.t.mapFallback and d > M.NEAR_DATA_M and (M.fastRoadHere()) == true
  end
  local pack, err = u.buildPack(p.lat, p.lon, (not p.camera) and p.heading or nil,
    { ahead = config.v.usAhead_m, behind = config.v.usBehind_m, h = p.alt and (p.alt - 1) or 0, grid = config.v.cell_m,
      notNear = notNear })
  if not pack then return nil, err end
  if M.readYield then M.readYield() end   -- soft load: building the pack and placing it in separate frames
  local cor, e2 = corridor.fromPack(pack, function(lat, lon, h) return world.toGame(lat, lon, h) end)
  if not cor then return nil, e2 end
  cor.path, cor.pack, cor.us, cor.zOffset = string.format('US data %s %s', pack.us.state or '?', pack.us.chain or '?'),
    pack, pack.us, 0
  cor.us.h = p.alt and (p.alt - 1) or 0
  return cor
end

-- The window [s0, s1] of the US corridor's own chain (and its opposite), in game coordinates, for stream.lua.
-- Returns a new corridor (not loaded: stream.lua moves its carriageways into the running one) and its pack.
function M.usWindow(cor, s0, s1)
  local u, us0 = us(), cor.us
  local ch = u.chainById(us0.chain, us0.state)
  if not ch then return nil, 'chain ' .. tostring(us0.chain) .. ' not found' end
  local opp = us0.opposite and u.chainById(us0.opposite, us0.state) or nil
  local pack, err = u.packFor(ch, s0, s1, opp, { h = us0.h or 0, grid = config.v.cell_m })
  if not pack then return nil, err end
  local zo = cor.zOffset or 0
  local ncor, e2 = corridor.fromPack(pack, function(lat, lon, h)
    local x, y, z = world.toGame(lat, lon, h)
    return x, y, z and z + zo
  end)
  if not ncor then return nil, e2 end
  pack.us.h = us0.h
  return ncor, pack
end

-- After a rebase: same carriageways, new game coordinates. The model state (cells, cars by s) is kept.
function M.replace(cor)
  if not cor or cor.source ~= 'pack' or not cor.pack then return false end
  for _, c in ipairs(cor.pack.carriageways) do
    local cw = cor.cways[c.id]
    if cw then
      local pts = {}
      for _, p in ipairs(c.points) do
        local x, y, z = world.toGame(p[1], p[2], p[3] or 0)
        if x then pts[#pts + 1] = { x, y, (z or 0) + (cor.zOffset or 0) } end
      end
      local line = geo.polyline(pts)
      if line then cw.line = line end
    end
  end
  diag.log('I', 'corridor', 'rebased: %d carriageways re-placed', #cor.order)
  return true
end

-- Elevation offset: the road height under the player's own wheels minus the line height there, on the nearest
-- carriageway, smoothed over calls and applied to every line. (v1 cast rays from 50 m above every line point near
-- the player; those landed on overpasses, gantries and trees.) Puppets near the player use ground.lua instead; this
-- offset only matters for far impostors and as a fallback.
function M.calibrateZ(cor, x, y, z)
  if not z then return nil end
  local g = world.groundZ(x, y, z - 3)
  if not g or g > z + 0.5 or g < z - 3 then return nil end
  local best, bestLat
  for _, id in ipairs(cor.order) do
    local l = cor.cways[id].line
    local s, lat = geo.project(l, x, y)
    if s and (not bestLat or math.abs(lat) < bestLat) then best, bestLat = { l, s }, math.abs(lat) end
  end
  if not best or bestLat > 25 then return nil end
  local _, _, zl = geo.sample(best[1], best[2], 0)
  -- half the error per call (every 10 s): no jumps; the first call (nothing drawn yet) takes all of it
  local off = (g - zl) * (cor.zCal and 0.5 or 1)
  if math.abs(off) > 0.1 then
    for _, id in ipairs(cor.order) do
      local l = cor.cways[id].line
      for i = 1, l.n do l.zs[i] = l.zs[i] + off end
    end
    cor.zOffset = (cor.zOffset or 0) + off
  end
  return off, 1
end

-- ------------------------------------------------------------------ build from the game's road graph
-- The road graph and the map object it came from (findClosestRoad must ask the same one): BeamNG.Earth's whole graph
-- (earthroads.lua: roads traced 1.1-1.5 km ahead where the game's clipped one gave 0.06-0.7 km), else the game's.
local function mapData()
  local mp = earthroads.map()
  if not (mp and mp.getMap and mp.findClosestRoad) then return nil end
  local ok, m = pcall(mp.getMap)
  if ok and m and m.nodes then return m, mp end
  return nil
end

local function nodePos(m, n)
  local nd = m.nodes[n]
  return nd and nd.pos
end

local function linkLanes(link, fromNode, radius)
  -- newer maps carry a lane string like "--++" relative to inNode; count lanes going our way
  if type(link.lanes) == 'string' and #link.lanes > 0 then
    local fwd, back = 0, 0
    for ch in link.lanes:gmatch('.') do if ch == '+' then fwd = fwd + 1 elseif ch == '-' then back = back + 1 end end
    if link.inNode and link.inNode ~= fromNode then fwd, back = back, fwd end
    -- (our build) never more lanes than the road is wide: BeamNG.Earth's graph has "+++++" on a 12.4 m road (a merge),
    -- and our 3.65 m lanes put the outer ones 1-4 m past its edge: soft bodies set down there hit the barrier and were
    -- wrecks 1.5 s later (15 of 20 wrecks, Moscow 2026-12-08: every one past the road edge, every kept one inside)
    if radius and radius > 0 then
      local fit = math.max(1, math.floor(2 * radius / config.v.laneWidth_m + 0.3))
      if fwd + back > fit then
        if back > 0 then
          local f = math.max(1, math.floor(fit * fwd / (fwd + back) + 0.5))
          fwd, back = math.min(fwd, f), math.min(back, math.max(1, fit - f))
        else
          fwd = math.min(fwd, fit)
        end
        M.stats.narrowed = (M.stats.narrowed or 0) + 1
      end
    end
    if fwd > 0 then return fwd, back end
  end
  local w = 2 * (radius or 4)
  local total = math.max(1, math.floor(w / config.v.laneWidth_m + 0.3))
  if link.oneWay then return total, 0 end
  return math.max(1, math.floor(total / 2)), math.max(1, math.floor(total / 2))
end

M.linkLanes = linkLanes

-- BeamNG's road graph (map.getMap(), West Coast USA 0.40, probe 2026-12-02) stores a one-way link only under its
-- outNode: nodes[out].links[in], never nodes[in].links[out]; traffic runs inNode -> outNode. So a node's own links
-- miss every one-way road leaving it. The reverse index adds those (built once per graph table).
local outIndex = setmetatable({}, { __mode = 'k' })
local function outgoing(m)
  local idx = outIndex[m]
  if idx then return idx end
  idx = {}
  for a, nd in pairs(m.nodes) do
    for b, l in pairs(nd.links or {}) do
      -- l stored at a, leads to b; also reachable from b when b's own list lacks it
      if not (m.nodes[b] and m.nodes[b].links and m.nodes[b].links[a]) then
        idx[b] = idx[b] or {}
        idx[b][a] = l
      end
    end
  end
  outIndex[m] = idx
  return idx
end

-- the link between a and b, whichever node stores it
local function getLink(m, a, b)
  local na = m.nodes[a]
  local l = na and na.links and na.links[b]
  if l then return l end
  local nb = m.nodes[b]
  return nb and nb.links and nb.links[a] or nil
end

-- every neighbour of n with its link (own links plus the ones only the neighbour stores)
local function neighbours(m, n)
  local out = {}
  for nb, l in pairs(m.nodes[n].links or {}) do out[nb] = l end
  for nb, l in pairs(outgoing(m)[n] or {}) do if not out[nb] then out[nb] = l end end
  return out
end

-- Follow the road from edge (a -> b) along direction, choosing the straightest continuation, for `len` metres.
-- reverse: walking against the traffic (the part behind the player), so one-way links are followed backwards.
-- Returns list of { node, pos, lanes, speed, branches } in travel order, and why it stopped short of `len` (nil when
-- it did not): 'against one-way at node X', 'graph edge at node X' (no way on in the graph Earth has loaded), ...
local function walk(m, a, b, len, reverse)
  local out = {}
  local prev, cur = a, b
  local dist = 0
  local pa = nodePos(m, a)
  out[1] = { node = a, pos = pa }
  local guard = 0
  while dist < len and guard < 20000 do
    guard = guard + 1
    local pc = nodePos(m, cur)
    if not pc then return out, 'graph edge at node ' .. tostring(cur) .. ' (not in the graph)' end
    local pp = nodePos(m, prev)
    local dx, dy = pc.x - pp.x, pc.y - pp.y
    local dl = math.sqrt(dx * dx + dy * dy)
    dist = dist + dl
    local link = getLink(m, prev, cur) or {}
    local lanes, back = linkLanes(link, prev, m.nodes[cur].radius)
    local e = { node = cur, pos = pc, lanes = lanes, back = back, oneWay = link.oneWay,
      speed = (link.speedLimit and link.speedLimit > 0) and link.speedLimit * 3.6 or nil, branches = {} }
    out[#out + 1] = e
    -- choose the next node
    local best, bestDot = nil, 0.7
    local seen, against1, bent, rough = 0, 0, 0, 0
    local hx, hy = dx / math.max(dl, 1e-6), dy / math.max(dl, 1e-6)
    for nb, l in pairs(neighbours(m, cur)) do
      -- #123 (AK-2, 2026-12-06): a neighbour missing from m.nodes ("attempt to index local 'pn'"): no way on there
      local pn = nb ~= prev and nodePos(m, nb)
      if pn then
        seen = seen + 1
        local ex, ey = pn.x - pc.x, pn.y - pc.y
        local el = math.sqrt(ex * ex + ey * ey)
        local dot = (ex * hx + ey * hy) / math.max(el, 1e-6)
        -- inbound: a one-way link whose traffic flows into cur. Walking with the traffic it is no way on; walking
        -- backwards (reverse) only inbound one-way links are
        local inbound = l.oneWay and l.inNode and l.inNode ~= cur
        local against = l.oneWay and l.inNode and (reverse and not inbound or not reverse and inbound)
        local cand = { node = nb, dot = dot, oneWay = l.oneWay, inbound = inbound, drivability = l.drivability }
        e.branches[#e.branches + 1] = cand
        if dot <= 0.7 then bent = bent + 1
        elseif against then against1 = against1 + 1
        elseif (l.drivability or 1) < 0.25 then rough = rough + 1 end
        if not against and dot > bestDot and (l.drivability or 1) >= 0.25 then best, bestDot = nb, dot end
      end
    end
    if not best and dist < len then
      local at = ' at node ' .. tostring(cur)
      if seen == 0 then return out, 'graph edge' .. at end
      -- the straight ways on (dot > 0.7) were blocked by a one-way or undrivable; a side road does not count
      if against1 > 0 then return out, 'against one-way' .. at end
      if rough > 0 then return out, 'undrivable link' .. at end
      return out, 'no straight way on' .. at
    end
    if not best then break end
    prev, cur = cur, best
  end
  return out
end

-- (our build) a short stretch with fewer lanes than the road on both sides of it (a junction's own link in the road
-- graph: 1 lane between 3 and 4, Moscow 2026-12-07) is raised to the lesser of the two. On it the player was taken for
-- a ramp-lane driver, the soft bodies behind him did not follow him and rammed him, and lane 0 emptied around him.
M.DIP_M = 120
function M.fillLaneDips(pts, segLanes)
  local n = #segLanes
  local function len(i)
    local a, b = pts[i], pts[i + 1]
    return math.sqrt((b[1] - a[1]) ^ 2 + (b[2] - a[2]) ^ 2)
  end
  local i = 1
  while i <= n do
    local j, run = i, 0
    while j <= n and segLanes[j] == segLanes[i] do run = run + len(j); j = j + 1 end
    local before, after = segLanes[i - 1], segLanes[j]
    if before and after and run < M.DIP_M and segLanes[i] < before and segLanes[i] < after then
      local to = math.min(before, after)
      for k = i, j - 1 do segLanes[k] = to end
      M.stats.dips = (M.stats.dips or 0) + 1
    end
    i = j
  end
end

local function toSpec(id, name, nodes, rampsFromBranches)
  local pts, lanes, speeds, ramps = {}, {}, {}, {}
  local s = 0
  for i, e in ipairs(nodes) do
    if i > 1 then
      local p0 = nodes[i - 1].pos
      s = s + math.sqrt((e.pos.x - p0.x) ^ 2 + (e.pos.y - p0.y) ^ 2)
    end
    pts[#pts + 1] = { e.pos.x, e.pos.y, e.pos.z }
    lanes[#pts] = e.lanes or (nodes[i + 1] and nodes[i + 1].lanes) or 2
    speeds[#pts] = e.speed or (nodes[i + 1] and nodes[i + 1].speed) or 100
    if rampsFromBranches and e.branches then
      for _, b in ipairs(e.branches) do
        local isNext = nodes[i + 1] and b.node == nodes[i + 1].node
        -- an on-ramp joins from behind (one-way link into this node); an off-ramp leaves ahead (one-way out)
        if not isNext and b.inbound and b.dot < 0 then
          ramps[#ramps + 1] = { s_m = s, kind = 'on', lanes = 1, length_m = 250, name = tostring(b.node) }
        elseif not isNext and b.oneWay and not b.inbound and b.dot > 0.3 then
          ramps[#ramps + 1] = { s_m = s, kind = 'off', lanes = 1, length_m = 250, name = tostring(b.node), split = 0.08 }
        end
      end
    end
  end
  -- the walk adds lanes per vertex for the edge ending there; perPoint() in corridor uses segment index
  local segLanes, segSpeed = {}, {}
  for i = 1, #pts - 1 do segLanes[i] = lanes[i + 1]; segSpeed[i] = speeds[i + 1] end
  M.fillLaneDips(pts, segLanes)
  -- lineZ: the points carry the road graph's own heights (ground.lua takes them as the road height)
  return { id = id, name = name, points = pts, lanes = segLanes, speed_kmh = segSpeed, ramps = ramps,
    demand = { tier = 4 }, lineZ = true }
end

-- Volume for a map road with no data: the world fallback model (worldflow.lua) from BeamNG.Earth's position, lanes
-- and whether the road is divided. Off Earth, or without the file, the demand stays tier 4 (flowdefaults).
local wfInit = false
local function worldDemand(spec, divided)
  if not wfInit then
    worldflow.init(function(path) return world.readJson(path) end)
    wfInit = true
  end
  if not world.earthReady() then return end
  local p = world.pose()
  if not p or not p.lat or not p.lon then return end
  local ls = {}
  for i, l in ipairs(spec.lanes) do ls[i] = l end
  table.sort(ls)
  local lanes = ls[math.floor((#ls + 1) / 2)] or 2
  local aadt = worldflow.twoWay(p.lat, p.lon, lanes, divided)
  if not aadt then return end
  spec.demand = { tier = 4, aadt = math.floor(aadt / 100 + 0.5) * 100, roadClass = divided and 'motorway' or 'trunk',
    provenance = string.format('no data: world model from position, %d lanes per direction%s', lanes,
      divided and ', divided' or '') }
end
M.worldDemand = worldDemand

-- Is the player on a fast divided road (a motorway or expressway) the data does not know? For the automatic map
-- fallback (main.mapFallback, 2026-12-06: Aidan saw no traffic at all on Canadian highways outside Quebec, where no
-- pack has the road). BeamNG.Earth's graph has a speed on every link (the posted limit, else its road class's
-- default) and calls a link of FAST_MS or more a fast road (navgraph FAST_HALO_MS: motorways, fast trunk roads); a
-- one-way link that fast with 2+ lanes is a carriageway of a divided highway, not a town street or a ramp.
-- #107 (2026-12-06, "they should work world wide"): 80 km/h, not Earth's 55 mph FAST_HALO_MS: Japan's and Korea's
-- expressways, many European and Asian urban motorways and US 50 mph expressways are posted 80 km/h. The limit read is
-- the posted one (legalSpeed), so bends and junction approaches no longer count.
M.FAST_MS = 22.2          -- m/s (80 km/h, 50 mph)
M.WIDE_MS = 19.4          -- (our build) m/s (70 km/h): a divided road with WIDE_LANES lanes or more counts from here
M.WIDE_LANES = 3
-- Undivided (two-way) highways, Aidan 2026-12-06 ("yes, add them": rural Alaska's 65 mph Parks Hwy, NZ SH1 at
-- 100 km/h): 95 km/h and up. Lower would take in every rural road (Earth's US rural default for a secondary road is
-- 55 mph, France's two-lane roads 80 km/h); 60 mph US highways, 100 km/h roads (NZ, AU, Germany's Bundesstrassen)
-- and US trunks (rural default 65 mph) count.
M.FAST_TWO_WAY_MS = 26.4  -- m/s (95 km/h, 59 mph)
-- A two-way road the map calls a national route (OSM highway=trunk, or motorway) counts from 70 km/h (Aidan
-- 2026-12-06, "a better indicator than speed limit"): the Trans-Canada across northern Ontario (17/11), the Yellowhead
-- through Jasper and the Trans-Canada over Rogers Pass are posted 90 km/h by law (Ontario's and PEI's two-lane cap, the
-- national parks), yet they are the main road. The class says how important a road is; the limit only says where it
-- is. Minor roads (primary and below) still need FAST_TWO_WAY_MS. 70 km/h keeps trunk roads through towns out.
M.MAJOR_TWO_WAY_MS = 19.4 -- m/s (70 km/h)
M.MAJOR_CLASSES = { motorway = true, trunk = true }
local CLASS_KEYS = { 'roadClass', 'class', 'highway' }
local KNOWN_CLASSES = { motorway = true, trunk = true, primary = true, secondary = true, tertiary = true,
  unclassified = true, residential = true, service = true, motorway_link = true, trunk_link = true,
  primary_link = true, secondary_link = true, tertiary_link = true, living_street = true, track = true }
-- Other places the road's class can come from (game x, y, unit heading hx, hy -> class or nil), tried in order when
-- the link itself has none: registered by modules that read BeamNG.Earth's own road data.
M.classSources = {}

-- BeamNG.Earth's own class of the road nearest the player. Earth's game road graph has no class per link (its
-- drivability is 1.0 for motorway, trunk, primary and secondary alike), but the raw graph its server sends keeps one
-- traffic profile for the road nearest the graph's centre, the player: graph().trafficProfile = { roadClass, divided,
-- carriageway } (BeamNG.Earth 1.10/1.11 beamngEarth/navgraph; internal, so every step is guarded). It must agree on
-- divided vs two-way with the link under the player, else it is about another road (a junction) and is not used.
function M.earthProfileClass(l)
  local ng = rawget(_G, 'beamngEarth_navgraph') or package.loaded['beamngEarth/navgraph']
  if type(ng) ~= 'table' or type(ng.graph) ~= 'function' then return nil end
  local ok, g = pcall(ng.graph)
  local tp = ok and type(g) == 'table' and g.trafficProfile
  if type(tp) ~= 'table' or type(tp.roadClass) ~= 'string' then return nil end
  if tp.divided ~= nil and l and (tp.divided and true or false) ~= (l.oneWay and true or false) then return nil end
  return tp.roadClass
end

-- The road class (OSM highway value) of the link (n1 -> n2) under the player, or nil when nothing says.
function M.roadClass(m, l, n1, n2)
  for _, k in ipairs(CLASS_KEYS) do
    local v = l and l[k]
    if type(v) == 'string' and KNOWN_CLASSES[v] then return v end
  end
  local ep = M.earthProfileClass(l)
  if ep and KNOWN_CLASSES[ep] then return ep end
  local a, b = m and m.nodes and m.nodes[n1], m and m.nodes and m.nodes[n2]
  if not (a and b and a.pos and b.pos) then return nil end
  local x, y = (a.pos.x + b.pos.x) / 2, (a.pos.y + b.pos.y) / 2
  local hx, hy = b.pos.x - a.pos.x, b.pos.y - a.pos.y
  local hl = math.sqrt(hx * hx + hy * hy)
  if hl <= 0 then return nil end
  for _, f in ipairs(M.classSources) do
    local ok, c = pcall(f, x, y, hx / hl, hy / hl)
    if ok and type(c) == 'string' and KNOWN_CLASSES[c] then return c end
  end
  return nil
end
M.FAST_NEAR_M = 30        -- the player within this of the road (on the shoulder counts)
M.NEAR_DATA_M = 60        -- a data road farther than this from the player is another road (loadUS notNear)
-- A link's legal limit (m/s). BeamNG.Earth's link.speedLimit is what its AI drives: the posted limit lowered for a
-- bend and on the approach to a junction (navgraph.py, target = min(legal, the curve's)); where that differs from the
-- limit, link.posted holds the limit (negative when it is the road class's default, not mapped). #107 (AK-2 in
-- Fairbanks, 2026-12-06): a 55 mph expressway reads 24.59 m/s on a straight, and any bend or junction approach puts it
-- under FAST_MS, so the fast-road test must read the limit, not the AI's target.
function M.legalSpeed(l)
  local p = tonumber(l and l.posted)
  if p and p ~= 0 then return math.abs(p) end
  return tonumber(l and l.speedLimit) or 0
end

function M.fastRoadHere()
  local m, mp = mapData()
  if not m then return false, 'no road graph' end
  local veh = world.playerVehicle()
  if not veh then return false, 'no player vehicle' end
  local p = world.vehPose(veh)
  local okR, n1, n2, dist = pcall(mp.findClosestRoad, p)
  if not okR or not n1 or not n2 then return false, 'no road near the player' end
  if dist and dist > M.FAST_NEAR_M then return false, 'no road within ' .. M.FAST_NEAR_M .. ' m' end
  local l = getLink(m, n1, n2)
  if not l then return false, 'no link' end
  local sp = M.legalSpeed(l)
  local a = l.inNode or n1
  local b = (a == n1) and n2 or n1
  local lanes, back = linkLanes(l, a, m.nodes[b] and m.nodes[b].radius)
  if not l.oneWay then
    -- an undivided highway (Aidan 2026-12-06: rural Alaska, NZ SH1): faster than FAST_TWO_WAY_MS, a lane each way
    local cls = M.roadClass(m, l, n1, n2)
    local major = cls and M.MAJOR_CLASSES[cls]
    local need = major and M.MAJOR_TWO_WAY_MS or M.FAST_TWO_WAY_MS
    if sp < need then
      return false, string.format('a two-way %s under %.0f km/h (%.0f km/h)', cls or 'road', need * 3.6, sp * 3.6)
    end
    if lanes < 1 or (back or 0) < 1 then return false, 'a two-way road without a lane each way' end
    return true, string.format('two-way %s, %d+%d lanes at %.0f km/h', cls or 'road', lanes, back, sp * 3.6)
  end
  -- (our build) a wide one (WIDE_LANES lanes or more) from WIDE_MS on: the 70 km/h city expressways of Moscow
  -- (Kosinskoe shosse, the player 2026-12-07); their junctions and lights are not modelled
  local wide = lanes >= M.WIDE_LANES and sp >= M.WIDE_MS
  if sp < M.FAST_MS and not wide then return false, string.format('a slow road (%.0f km/h)', sp * 3.6) end
  if lanes < 2 then return false, 'one lane (a ramp?)' end
  return true, string.format('%d lanes at %.0f km/h', lanes, sp * 3.6)
end

-- Build a corridor from the road under the player: `ahead` m forward, `behind` m back, plus the opposite direction
-- (the other side of a two-way road, or a parallel one-way road within 45 m to the left).
function M.buildHere(ahead, behind)
  ahead, behind = ahead or 8000, behind or 3000
  local m, mp = mapData()
  if not m then return nil, 'no road graph (map.getMap() is empty)' end
  local veh = world.playerVehicle()
  if not veh then return nil, 'no player vehicle' end
  local p, _, d = world.vehPose(veh)
  local okR, n1, n2 = pcall(mp.findClosestRoad, p)
  if not okR or not n1 or not n2 then return nil, 'no road near the player' end
  local p1, p2 = nodePos(m, n1), nodePos(m, n2)
  if not p1 or not p2 then return nil, 'the road near the player is not in the graph' end
  -- Earth rebuilds and fills the graph (every 150 m the player moves, over several frames): the reverse index of a
  -- table seen before may be stale, so it is built again for each corridor
  outIndex[m] = nil
  if (p2.x - p1.x) * d.x + (p2.y - p1.y) * d.y < 0 then n1, n2 = n2, n1 end
  -- #123 (AK-2 in Fairbanks, 2026-12-06): Earth set the car down facing 191 deg across an eastbound one-way, the heading
  -- picked westbound and both walks stopped after 60 m against the one-way. On a one-way link the travel direction is
  -- the link's (inNode -> outNode), whatever the heading; a two-way road keeps the heading's.
  local startLink = getLink(m, n1, n2)
  if startLink and startLink.oneWay and startLink.inNode == n2 then n1, n2 = n2, n1 end
  p1, p2 = nodePos(m, n1), nodePos(m, n2)
  -- the direction of travel (the car's heading is not it when the car stands across the road)
  local tl = math.max(1e-6, math.sqrt((p2.x - p1.x) ^ 2 + (p2.y - p1.y) ^ 2))
  local t = vec3((p2.x - p1.x) / tl, (p2.y - p1.y) / tl, 0)
  local fwd, stopA = walk(m, n1, n2, ahead)
  local back, stopB = walk(m, n2, n1, behind, true)
  -- join: reversed back walk (without its first node, n2) then forward walk
  local nodes = {}
  for i = #back, 2, -1 do
    -- branches were seen while walking backwards: flip their direction so ramps read the right way
    for _, b in ipairs(back[i].branches or {}) do b.dot = -b.dot end
    nodes[#nodes + 1] = back[i]
  end
  for i = 1, #fwd do nodes[#nodes + 1] = fwd[i] end
  -- per-edge lanes along the backward part were computed for the reverse direction: recompute from the link
  for i = 2, #nodes do
    local a, b = nodes[i - 1].node, nodes[i].node
    local l = getLink(m, a, b)
    if l then nodes[i].lanes, nodes[i].back = linkLanes(l, a, m.nodes[b].radius); nodes[i].oneWay = l.oneWay end
  end
  if #nodes < 2 then return nil, 'road too short' end
  local cor = corridor.new('here', 'map')
  local oneWay = nodes[#nodes].oneWay
  local specA = toSpec('A', 'this way', nodes, true)
  local specB
  if not oneWay then
    -- two-way road: each direction's reference line is its own half of the road
    local function shifted(spec, sign)
      local line = geo.polyline(spec.points)
      local pts = {}
      for i = 1, line.n do
        local s = line.ss[i]
        local lanes = spec.lanes[math.max(1, math.min(#spec.lanes, i))] or 1
        local x, y, z = geo.sample(line, s, sign * lanes * config.v.laneWidth_m / 2)
        pts[i] = { x, y, z }
      end
      return pts
    end
    local rev = {}
    for i = #nodes, 1, -1 do rev[#rev + 1] = nodes[i] end
    for i = 2, #rev do rev[i].lanes = rev[i].back or rev[i].lanes end
    specB = toSpec('B', 'other way', rev, false)
    specA.points = shifted(specA, 1)
    specB.points = shifted(specB, 1)
  else
    -- divided road: look for a one-way road going the other way within 45 m to the left
    local left = vec3(-t.y, t.x, 0)
    for _, off in ipairs({ 14, 20, 26, 34, 44 }) do
      local q = p + left * off
      local ok2, m1, m2 = pcall(mp.findClosestRoad, q)
      if ok2 and m1 and m2 and m1 ~= n1 and m1 ~= n2 then
        local q1, q2 = nodePos(m, m1), nodePos(m, m2)
        local dot = (q1 and q2) and ((q2.x - q1.x) * t.x + (q2.y - q1.y) * t.y) / math.max(1e-6, (q2 - q1):length()) or 0
        -- (our build) a one-way road there running the player's way (a collector, a parallel carriageway of a wide
        -- motorway: M-12 in Moscow, 2026-12-07) is not the other way: it was flipped and walked against its one-way,
        -- lay beside his lanes, took him over and its traffic came the wrong way. Looked for further left instead.
        local ml = getLink(m, m1, m2)
        if ml and ml.oneWay then
          local i1 = ml.inNode or m1
          local o1 = (i1 == m1) and m2 or m1
          local a1, b1 = nodePos(m, i1), nodePos(m, o1)
          if a1 and b1 then
            dot = ((b1.x - a1.x) * t.x + (b1.y - a1.y) * t.y) / math.max(1e-6, (b1 - a1):length())
            m1, m2 = i1, o1                          -- (m1 -> m2 is its direction of travel now, as dot)
            if dot > 0 then dot = 0 end              -- (its traffic goes his way: not taken, the search goes on)
          end
        end
        if dot < -0.8 or dot > 0.8 then
          if dot > 0 then m1, m2 = m2, m1 end
          local f2 = walk(m, m1, m2, behind + 500)
          local b2 = walk(m, m2, m1, ahead + 500, true)
          local nodes2 = {}
          for i = #b2, 2, -1 do nodes2[#nodes2 + 1] = b2[i] end
          for i = 1, #f2 do nodes2[#nodes2 + 1] = f2[i] end
          for i = 2, #nodes2 do
            local a, b = nodes2[i - 1].node, nodes2[i].node
            local l = getLink(m, a, b)
            if l then nodes2[i].lanes = linkLanes(l, a, m.nodes[b].radius) end
          end
          if #nodes2 >= 2 then specB = toSpec('B', 'other way', nodes2, true) end
          break
        end
      end
    end
  end
  worldDemand(specA, oneWay)
  if specB then worldDemand(specB, oneWay) end
  local cwA, errA = corridor.buildCarriageway(specA)
  if not cwA then return nil, errA end
  if specB then
    cwA.opposite = 'B'
    local cwB = corridor.buildCarriageway(specB)
    if cwB then cwB.opposite = 'A'; corridor.add(cor, cwA); corridor.add(cor, cwB)
    else corridor.add(cor, cwA) end
  else
    corridor.add(cor, cwA)
  end
  -- why each walk stopped short (nil: it went the whole way): main.mapFallback names it when the road is too short
  cor.meta = { built = os.date('%Y-%m-%d %H:%M'), from = 'map graph', nodes = #nodes, stops = { ahead = stopA,
    behind = stopB } }
  diag.log('I', 'corridor', 'built from the road graph: %d carriageways, %.1f km, %d ramps', #cor.order,
    cwA.line.length / 1000, #cwA.ramps)
  return cor
end

return M
