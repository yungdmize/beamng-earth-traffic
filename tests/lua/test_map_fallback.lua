-- Map fallback (2026-12-06, Aidan: no traffic at all on Canadian highways outside Quebec). On BeamNG.Earth, a fast
-- divided road that no data pack knows gets a corridor traced from the road graph with the world model's volume,
-- with or without data installed; a slow road does not; a rebase drops the traced corridor and traces it again.
-- The fake engine's road graph is a divided highway along +y (engine_stub.lua), 29 m/s links.
local json = require('json')
local geo = require('hwTraffic/geo')

local S = {}
local DIR = HW_ROOT .. '/tests/golden/us/'
local LAT0, LON = 47.50, -122.30

local function reader(path)
  local f = io.open(path, 'r')
  if not f then return nil end
  local s = f:read('*a')
  f:close()
  return json.decode(s)
end

-- BeamNG.Earth stand-in: game x, y = metres east, north of (lat0, lon0)
local function earth(E, lat0, lon0)
  rawset(_G, 'beamngEarth_api', {
    version = function() return 1 end, ready = function() return true end,
    toGame = function(lat, lon, h) local x, y = geo.llToLocal(lat, lon, lat0, lon0); return x, y, (h or 0) end,
    pose = function()
      local p = E.player.pos
      return { lat = lat0 + math.deg(p.y / 6378137),
        lon = lon0 + math.deg(p.x / (6378137 * math.cos(math.rad(lat0)))), alt = p.z, heading = 0, camera = false }
    end,
  })
end

local function run(E, main, seconds)
  for _ = 1, math.floor(60 * seconds) do
    E.frame = E.frame + 1
    E.player.pos = E.player.pos + E.player.vel * E.dt
    main.onUpdate(E.dt, E.dt, E.dt)
  end
end

local function noErrors()
  local diag = require('hwTraffic/diag')
  for name, t in pairs(diag.timers) do
    if (t.errors or 0) > 0 then
      local last
      for _, l in ipairs(diag.recentLog(200)) do if l and l.lvl == 'E' then last = l.mod .. ': ' .. l.msg end end
      error(string.format('module %s had %d errors; last: %s', name, t.errors, tostring(last)))
    end
  end
end

local function setSpeed(ms, posted)
  for _, nd in pairs(map.getMap().nodes) do
    for _, l in pairs(nd.links) do l.speedLimit, l.posted = ms, posted end
  end
end

-- the tests of a file share one VM: leave nothing behind
local function cleanup(main)
  if main.S.W then main.unloadCorridor(true) end
  main.S.mapWhyLogged, main.S.usWhy = nil, nil
  require('hwTraffic/config').t.mapFallback = true
  setSpeed(29)
  for _, nd in pairs(map.getMap().nodes) do
    for _, l in pairs(nd.links) do
      if l.wasOneWay ~= nil then l.oneWay, l.wasOneWay = l.wasOneWay, nil end
      l.roadClass = nil
    end
  end
  require('hwTraffic/corridorLoad').classSources = {}
  rawset(_G, 'beamngEarth_api', nil)
  if S.gameMap then rawset(_G, 'map', S.gameMap); S.gameMap = nil end
  package.loaded['beamngEarth/navgraph'] = nil
  require('hwTraffic/earthroads').reset()
  require('hwTraffic/config').t.earthRoads = true
  rawset(_G, 'beamngEarth_navgraph', nil)
end

-- data installed (the US fixture) but the player on a highway far from any of it, as in Ontario
function S.unknown_highway_gets_estimated_traffic()
  local E = require('engine_stub')
  cleanup(require('hwTraffic/main'))
  local usdata = require('hwTraffic/usdata')
  usdata.DIRS = { DIR }
  usdata.init(reader)
  jsonReadFile = function(path) return reader(path) end
  local main = require('hwTraffic/main')
  local corridorLoad = require('hwTraffic/corridorLoad')
  corridorLoad.usReload()
  T.ok(corridorLoad.usAvailable(), 'data installed')
  earth(E, LAT0 + 3, LON + 40)     -- 3 degrees north, 40 east: nowhere near the fixture's I 5
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 30)
  run(E, main, 12)
  noErrors()
  local S2 = main.S
  T.ok(S2.usWhy and S2.usWhy:find('no motorway', 1, true), 'the data has no road here: ' .. tostring(S2.usWhy))
  T.ok(S2.cor and S2.cor.auto == 'map', 'estimated corridor from the road graph: ' .. tostring(S2.status))
  T.eq(#S2.cor.order, 2, 'both carriageways')
  local d = S2.cor.cways.A.spec.demand
  T.ok(d and d.tier == 4, 'tier 4 demand')
  T.ok(S2.W and S2.onCorridor, 'model running, player on it')
  -- a rebase: the traced lines are in the old coordinates, so the corridor is dropped and traced again
  local first = S2.cor
  main.onBeamNGEarthRebased({ purpose = 'test' })
  T.ok(not S2.cor, 'dropped at the rebase')
  run(E, main, 5)
  T.ok(S2.cor and S2.cor ~= first and S2.cor.auto == 'map', 'traced again after the rebase: ' .. tostring(S2.status))
  noErrors()
  cleanup(main)
end

-- Aidan's drive 2026-12-06 (a code-only test build, so no US data): the old I-405 pack in settings/hwTraffic/corridors
-- loaded wherever he was, the rebase carried it to I-70 in Colorado and the estimated-traffic fallback never ran.
-- A pack far from the player is not loaded; one left far away (a teleport) gives way to estimated traffic.
function S.far_road_pack_gives_way_to_estimated_traffic()
  local E = require('engine_stub')
  local main = require('hwTraffic/main')
  local corridorLoad = require('hwTraffic/corridorLoad')
  local corridor = require('hwTraffic/corridor')
  cleanup(main)
  local function farPack()
    local c = corridor.new('I-405 far away', 'pack')
    local pts = {}
    for k = 0, 10 do pts[#pts + 1] = { 50000, k * 1000, 0 } end
    local cw = corridor.buildCarriageway({ id = 'A', name = 'A', points = pts, lanes = 3, speed_kmh = 100, ramps = {},
      demand = { aadt = 100000, tier = 1 } })
    corridor.add(c, cw)
    return c
  end
  local saved = { corridorLoad.listPacks, corridorLoad.loadPack, corridorLoad.usAvailable }
  corridorLoad.listPacks = function() return { 'i405.json' } end
  corridorLoad.loadPack = function() return farPack() end
  corridorLoad.usAvailable = function() return false end
  local ok, err = pcall(function()
  earth(E, 64.0, -149.0)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 30)
  run(E, main, 8)
  noErrors()
  T.ok(main.S.cor and main.S.cor.auto == 'map', 'estimated traffic, not the far pack: ' .. tostring(main.S.status))
  -- a far pack loaded anyway (by hand, or carried by a rebase) is dropped for estimated traffic within seconds
  main.unloadCorridor(true)
  main.loadPack('i405.json')
  T.ok(main.S.cor and main.S.cor.name == 'I-405 far away', 'far pack loaded by hand')
  run(E, main, 8)
  noErrors()
  T.ok(main.S.cor and main.S.cor.auto == 'map', 'gave way to estimated traffic: ' .. tostring(main.S.status))
  end)
  corridorLoad.listPacks, corridorLoad.loadPack, corridorLoad.usAvailable = saved[1], saved[2], saved[3]
  cleanup(main)
  if not ok then error(err, 0) end
end

-- Bug report 7e9c8f1f (2026-12-06, Aidan, AK 2 in Fairbanks): teleported from I-405 to a divided highway no pack
-- knows. The rebase placed the I-405 corridor again (in the new game coordinates, far away), so a corridor was still
-- loaded, the fallback only ran with none, and nothing loaded there at all ("no motorway in the US data" for 20 min).
function S.teleport_from_data_road_to_unknown_highway()
  local E = require('engine_stub')
  cleanup(require('hwTraffic/main'))
  local usdata = require('hwTraffic/usdata')
  usdata.DIRS = { DIR }
  usdata.init(reader)
  jsonReadFile = function(path) return reader(path) end
  local main = require('hwTraffic/main')
  local corridorLoad = require('hwTraffic/corridorLoad')
  corridorLoad.usReload()
  earth(E, LAT0, LON)              -- on the fixture's I 5
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 30)
  run(E, main, 12)
  noErrors()
  local S2 = main.S
  T.ok(S2.cor and S2.cor.us, 'data corridor first: ' .. tostring(S2.status) .. ' / ' .. tostring(S2.usWhy))
  -- the teleport: Earth's origin moves far away (the player keeps his game position on the new map's road)
  earth(E, LAT0 + 3, LON + 40)
  main.onBeamNGEarthRebased({ purpose = 'teleport' })
  run(E, main, 12)
  noErrors()
  T.ok(S2.usWhy and S2.usWhy:find('no motorway', 1, true), 'no data road here: ' .. tostring(S2.usWhy))
  T.ok(S2.cor and S2.cor.auto == 'map', 'estimated corridor replaced the far data one: ' .. tostring(S2.status)
    .. ' / ' .. tostring(S2.cor and S2.cor.name))
  T.ok(S2.W and S2.onCorridor, 'model running, player on it')
  cleanup(main)
end

-- the same teleport to a place with no highway at all: the far data corridor is dropped, not kept running
function S.teleport_from_data_road_to_no_highway()
  local E = require('engine_stub')
  cleanup(require('hwTraffic/main'))
  local usdata = require('hwTraffic/usdata')
  usdata.DIRS = { DIR }
  usdata.init(reader)
  jsonReadFile = function(path) return reader(path) end
  local main = require('hwTraffic/main')
  local corridorLoad = require('hwTraffic/corridorLoad')
  corridorLoad.usReload()
  earth(E, LAT0, LON)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 30)
  run(E, main, 12)
  local S2 = main.S
  T.ok(S2.cor and S2.cor.us, 'data corridor first')
  earth(E, LAT0 + 3, LON + 40)
  setSpeed(13)                     -- a town street here
  main.onBeamNGEarthRebased({ purpose = 'teleport' })
  run(E, main, 12)
  noErrors()
  T.ok(not S2.cor, 'far data corridor dropped: ' .. tostring(S2.cor and S2.cor.name))
  cleanup(main)
end

-- off the data road but near it (a side road 600 m away): the data corridor stays, no map corridor, no drop
function S.teleport_near_data_road_keeps_data_corridor()
  local E = require('engine_stub')
  cleanup(require('hwTraffic/main'))
  local usdata = require('hwTraffic/usdata')
  usdata.DIRS = { DIR }
  usdata.init(reader)
  jsonReadFile = function(path) return reader(path) end
  local main = require('hwTraffic/main')
  local corridorLoad = require('hwTraffic/corridorLoad')
  corridorLoad.usReload()
  earth(E, LAT0, LON)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 30)
  run(E, main, 12)
  local S2 = main.S
  local first = S2.cor
  T.ok(first and first.us, 'data corridor first')
  E.player.pos, E.player.vel = vec3(1200, 3000, 0.5), vec3(0, 0, 0)
  main.onBeamNGEarthRebased({ purpose = 'teleport' })
  run(E, main, 15)
  noErrors()
  T.ok(S2.cor == first, 'data corridor kept 1.2 km off it: ' .. tostring(S2.cor and S2.cor.name))
  cleanup(main)
end

-- no data installed at all: the same fallback
function S.no_data_installed_gets_estimated_traffic()
  local E = require('engine_stub')
  cleanup(require('hwTraffic/main'))
  local main = require('hwTraffic/main')
  local corridorLoad = require('hwTraffic/corridorLoad')
  T.ok(not corridorLoad.usAvailable(), 'no data installed')
  earth(E, 45.0, -75.0)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 30)
  run(E, main, 8)
  noErrors()
  T.ok(main.S.cor and main.S.cor.auto == 'map', 'estimated corridor: ' .. tostring(main.S.status))
  cleanup(main)
end

-- a town-speed one-way street is not a highway: nothing loads
function S.slow_road_gets_nothing()
  local E = require('engine_stub')
  cleanup(require('hwTraffic/main'))
  setSpeed(13)
  local main = require('hwTraffic/main')
  earth(E, 45.0, -75.0)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 10)
  run(E, main, 8)
  noErrors()
  T.ok(not main.S.cor, 'no corridor on a 47 km/h road')
  T.ok(tostring(main.S.mapWhyLogged):find('slow road', 1, true), 'says why: ' .. tostring(main.S.mapWhyLogged))
  cleanup(main)
end

-- 55 mph (AK 2 in Fairbanks) and 80 km/h divided highways count; 70 km/h with two lanes does not, (our build) with
-- three or more it does (Moscow's 70 km/h city expressways); 60 km/h never
function S.speed_threshold_55mph_and_80kmh()
  local corridorLoad = require('hwTraffic/corridorLoad')
  for _, c in ipairs({ { 55 * 0.44704, true }, { 80 / 3.6, true }, { 50 * 0.44704, true }, { 70 / 3.6, false, '++' },
    { 70 / 3.6, true, '+++' }, { 70 / 3.6, true, '++++' }, { 60 / 3.6, false, '+++' } }) do
    local E = require('engine_stub')
    cleanup(require('hwTraffic/main'))
    setSpeed(c[1])
    for _, nd in pairs(map.getMap().nodes) do
      for _, l in pairs(nd.links) do l.lanes = c[3] end
    end
    earth(E, 45.0, -75.0)
    E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 20)
    local ok, why = corridorLoad.fastRoadHere()
    T.eq(ok, c[2], string.format('%.0f km/h %s: %s', c[1] * 3.6, tostring(c[3]), tostring(why)))
  end
  for _, nd in pairs(map.getMap().nodes) do
    for _, l in pairs(nd.links) do l.lanes = nil end
  end
  cleanup(require('hwTraffic/main'))
end

-- (our build) a one-way road just left of the player running his way (a collector) is not the other way: the search
-- goes on to the southbound carriageway (M-12 in Moscow, 2026-12-07: the collector was flipped and became "B")
function S.collector_his_way_is_not_the_other_way()
  local E = require('engine_stub')
  local corridorLoad = require('hwTraffic/corridorLoad')
  cleanup(require('hwTraffic/main'))
  local nodes = map.getMap().nodes
  local added = {}
  for i = 10, 50 do
    local n = 'col' .. i
    nodes[n] = { pos = vec3(-12, i * 100, 0), radius = 3.5, links = {} }
    added[#added + 1] = n
  end
  for i = 10, 49 do
    local l = { drivability = 1, oneWay = true, inNode = 'col' .. i, speedLimit = 22 }
    nodes['col' .. i].links['col' .. (i + 1)] = l; nodes['col' .. (i + 1)].links['col' .. i] = l
  end
  earth(E, 45.0, -75.0)
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 25)
  local cor = corridorLoad.buildHere(3000, 1000)
  T.ok(cor and cor.cways.B, 'the other way found')
  local B = cor and cor.cways.B
  if B then
    local x = B.spec.points[math.floor(#B.spec.points / 2)]
    local bx = x.x or x[1]
    T.ok(math.abs(bx + 25) < 3, string.format('it is the southbound carriageway (x %.1f), not the collector at -12', bx))
    local p1, p2 = B.spec.points[1], B.spec.points[#B.spec.points]
    T.ok((p2.y or p2[2]) < (p1.y or p1[2]), 'and it runs south')
  end
  for _, n in ipairs(added) do nodes[n] = nil end
  cleanup(require('hwTraffic/main'))
end

-- switched off: nothing loads
function S.off_switch()
  local E = require('engine_stub')
  cleanup(require('hwTraffic/main'))
  local config = require('hwTraffic/config')
  config.t.mapFallback = false
  local main = require('hwTraffic/main')
  earth(E, 45.0, -75.0)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 30)
  run(E, main, 8)
  noErrors()
  T.ok(not main.S.cor, 'no corridor with mapFallback off')
  cleanup(main)
end

-- #107 (AK-2, Fairbanks): Earth's link.speedLimit is its AI's target, lowered on bends and junction approaches; the
-- posted limit (link.posted, negative when it is the class default) is what makes it a highway
function S.posted_limit_counts_not_the_bend()
  local E = require('engine_stub')
  for _, posted in ipairs({ 24.6, -24.6 }) do
    cleanup(require('hwTraffic/main'))
    setSpeed(18, posted)
    local main = require('hwTraffic/main')
    earth(E, 64.82, -147.69)
    main.onExtensionLoaded()
    E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 18)
    run(E, main, 8)
    noErrors()
    T.ok(main.S.cor and main.S.cor.auto == 'map', 'estimated corridor, posted ' .. posted .. ': '
      .. tostring(main.S.mapWhyLogged))
    cleanup(main)
  end
end

-- #107: a corridor loaded earlier stays loaded when the player drives (or teleports) to a highway the data does not
-- have; the fallback must still run there and replace it
function S.left_corridor_is_replaced()
  local E = require('engine_stub')
  cleanup(require('hwTraffic/main'))
  local usdata = require('hwTraffic/usdata')
  usdata.DIRS = { DIR }
  usdata.init(reader)
  jsonReadFile = function(path) return reader(path) end
  local main = require('hwTraffic/main')
  local corridorLoad = require('hwTraffic/corridorLoad')
  corridorLoad.usReload()
  earth(E, LAT0 + 3, LON + 40)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 0)
  T.ok(main.buildHere(500, 100), 'a short corridor loaded at y 2900-3500')
  -- (the stub's road is one straight line: 9 km on, the player is past its end, in line with it)
  local old = main.S.cor
  old.auto = nil
  E.player.pos = vec3(1.8, 9000, 0.5)
  E.player.vel = vec3(0, 30, 0)
  run(E, main, 3)
  T.ok(not main.S.onCorridor, 'player has left it')
  main.loadUSSoft()            -- as followUS does every 8 s off a data corridor
  run(E, main, 3)
  noErrors()
  T.ok(main.S.cor and main.S.cor ~= old and main.S.cor.auto == 'map',
    'estimated corridor replaced the far one: ' .. tostring(main.S.cor and main.S.cor.name))
  cleanup(main)
  usdata.DIRS = { '/hwTraffic/us/', '/settings/hwTraffic/us/' }
  usdata.init(function() return nil end)
  corridorLoad.usReload()
end

-- Aidan 2026-12-06 (rural Alaska, NZ SH1): an undivided highway at 95 km/h or more gets estimated traffic both ways;
-- a slower two-way road does not
function S.fast_two_way_highway()
  local E = require('engine_stub')
  local main = require('hwTraffic/main')
  for _, c in ipairs({ { 100 / 3.6, true }, { 65 * 0.44704, true }, { 55 * 0.44704, false } }) do
    cleanup(main)
    setSpeed(c[1])
    for _, nd in pairs(map.getMap().nodes) do
      for _, l in pairs(nd.links) do if l.wasOneWay == nil then l.wasOneWay, l.oneWay = l.oneWay, false end end
    end
    earth(E, 64.0, -149.0)
    main.onExtensionLoaded()
    E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 25)
    run(E, main, 8)
    noErrors()
    local got = main.S.cor and main.S.cor.auto == 'map' or false
    T.eq(got, c[2], string.format('%.0f km/h two-way: %s', c[1] * 3.6, tostring(main.S.mapWhyLogged)))
    if got then
      T.eq(#main.S.cor.order, 2, 'both directions')
      T.eq(main.S.cor.cways.A.spec.demand.tier, 4, 'estimated volume')
    end
  end
  cleanup(main)
end

-- Reach ahead, Stage 1 (2026-12-06, Aidan: "roads using in game generated data often don't extend far from the
-- player"). On BeamNG.Earth the game's map is Earth's graph clipped to the 1 km terrain block round the player; Earth's
-- own whole graph (beamngEarth/navgraph graph(), +-1100 m and more) is converted by earthroads.lua and the road is
-- traced on that. Here: the game's map is the stub highway clipped to 1 km round the player, Earth's graph the whole of
-- it; the traced corridor must reach past the clipped end.
local function clippedGame(y0, half)
  local full = map.getMap().nodes
  local nodes = {}
  for name, nd in pairs(full) do
    if math.abs(nd.pos.y - y0) <= half then nodes[name] = { pos = nd.pos, radius = nd.radius, links = {} } end
  end
  for name, nd in pairs(nodes) do
    for b, l in pairs(full[name].links) do if nodes[b] then nd.links[b] = l end end
  end
  local full0 = map
  return {
    getMap = function() return { nodes = nodes } end,
    findClosestRoad = function(p)
      local a, b, d = full0.findClosestRoad(p)
      if a and nodes[a] and nodes[b] then return a, b, d end
      return nil
    end,
  }
end

-- the stub's whole graph in Earth's server format ({ a, b, oneWay, out, back, speed, drivability, inRadius })
local function earthGraphOf(m, serial, keep)
  local g = { nodes = {}, edges = {}, serial = serial or 1, anchor = 1 }
  local seen = {}
  for name, nd in pairs(m.nodes) do
    if not keep or keep(nd.pos) then g.nodes[name] = { nd.pos.x, nd.pos.y, nd.pos.z or 0, nd.radius } end
    for b, l in pairs(nd.links) do
      local a = l.inNode or name
      local o = a == name and b or name
      if g.nodes[a] and g.nodes[o] and not seen[a .. '|' .. o] and not seen[o .. '|' .. a] then
        seen[a .. '|' .. o] = true
        local lanes = math.max(1, math.floor(2 * nd.radius / 3.65 + 0.3))
        g.edges[#g.edges + 1] = { a, o, l.oneWay and 1 or 0, l.oneWay and lanes or 1, l.oneWay and 0 or 1,
          l.speedLimit or 29, 1, nd.radius }
      end
    end
  end
  return g
end

function S.estimated_road_reaches_past_the_clipped_map()
  local E = require('engine_stub')
  local main = require('hwTraffic/main')
  local config = require('hwTraffic/config')
  local function ahead()
    local cw = main.S.cor and main.S.playerCw and main.S.cor.cways[main.S.playerCw]
    return cw and (cw.line.length - main.S.player.s) or 0
  end
  for _, on in ipairs({ false, true }) do
    cleanup(main)
    local whole = earthGraphOf(map.getMap())
    S.gameMap = map
    rawset(_G, 'map', clippedGame(3000, 500))
    package.loaded['beamngEarth/navgraph'] = { graph = function() return whole end, rules = { rightHandDrive = false } }
    config.t.earthRoads = on
    earth(E, 64.0, -149.0)
    main.onExtensionLoaded()
    E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 25)
    run(E, main, 4)
    noErrors()
    T.ok(main.S.cor and main.S.cor.auto == 'map', 'estimated corridor (' .. tostring(on) .. '): '
      .. tostring(main.S.mapWhyLogged))
    local er = require('hwTraffic/earthroads').status()
    if on then
      T.eq(er.source, 'earth graph', 'roads from Earth\'s whole graph')
      T.ok(ahead() > 3000, string.format('traced well past the clipped map: %.0f m ahead', ahead()))
      T.eq(#main.S.cor.order, 2, 'the other carriageway found on the same graph')
      T.ok(main.S.cor.cways.B.line.length > 3000, 'and it is long too')
    else
      T.eq(er.source, 'game map', 'switched off: the game\'s map')
      T.ok(ahead() < 600, string.format('the clipped map ends ~500 m ahead: %.0f m', ahead()))
    end
  end
  cleanup(main)
end

-- Stage 1b: Earth's graph only reaches ~1.1 km round a centre that moves with the player, so the estimated corridor
-- must grow on ahead as he drives. Before, followMap unloaded it near its end and started a new model (every car round
-- the player dropped and eased in again); now the same model moves onto the new trace with its cars carried over.
function S.estimated_road_grows_on_with_its_traffic()
  local E = require('engine_stub')
  local main = require('hwTraffic/main')
  local mapstream = require('hwTraffic/mapstream')
  cleanup(main)
  local full = map.getMap()
  local serial, centre, graph = 0, nil, nil
  local function graphNow()
    local y = E.player and E.player.pos.y or 3000
    if not centre or math.abs(y - centre) > 200 then
      centre, serial = y, serial + 1
      local c = centre + 300                       -- Earth's centre leads the car
      graph = earthGraphOf(full, serial, function(p) return math.abs(p.y - c) <= 1100 end)
    end
    return graph
  end
  S.gameMap = map
  rawset(_G, 'map', clippedGame(3000, 500))         -- (the game's own map is not used: Earth's graph is converted)
  package.loaded['beamngEarth/navgraph'] = { graph = graphNow, rules = { rightHandDrive = false } }
  earth(E, 64.0, -149.0)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 30)
  E.player.vel = vec3(0, 30, 0)
  local grown0 = mapstream.stats.grown
  run(E, main, 4)
  noErrors()
  local cor, W = main.S.cor, main.S.W
  T.ok(cor and cor.auto == 'map' and W, 'estimated corridor: ' .. tostring(main.S.mapWhyLogged))
  local cells = cor.cways.A.cells
  T.ok(math.abs(cells.len - require('hwTraffic/config').v.cell_m) < 0.01, 'whole cells: ' .. cells.len)
  local end0 = cor.cways.A.spec.chain.s1
  local maxCars = 0
  for _ = 1, 12 do
    run(E, main, 5)
    noErrors()
    T.ok(main.S.cor == cor and main.S.W == W, string.format('the same corridor and model at y %.0f (not loaded again)',
      E.player.pos.y))
    T.ok(main.S.onCorridor, 'player on it at y ' .. math.floor(E.player.pos.y))
    maxCars = math.max(maxCars, #W.mic.A.cars)
  end
  T.ok(mapstream.stats.grown - grown0 >= 2, 'grown on ' .. (mapstream.stats.grown - grown0) .. ' times; failed '
    .. mapstream.stats.failed .. ' ' .. tostring(mapstream.stats.lastWhy) .. ' / ' .. tostring(main.S.mapGrowWhy))
  T.ok(cor.cways.A.spec.chain.s1 > end0 + 1000, 'the road reaches on ahead')
  local A = cor.cways.A
  T.ok(A.line.length - main.S.player.s > 300, string.format('road ahead of the player: %.0f m', A.line.length - main.S.player.s))
  T.ok(maxCars > 0, 'cars on the road round the player')
  T.ok(cor.cways.B, 'the other carriageway grew on too')
  cleanup(main)
end

-- AK-2 game check (2026-12-06, PR 127): the corridor was traced with A the way the car faced, then the player drove
-- the other way (on B). Every new trace has its A the player's own way, and the old A was matched to the new A by id:
-- "A: lines 5.0 m apart", never grown again, unloaded at its end. Now each old carriageway is paired with the new line
-- running its way at the player's place. And when the player's own road is no longer the corridor's (took the other
-- branch), the corridor is traced again there instead of being kept until it unloads.
function S.estimated_road_grows_on_for_a_player_on_b()
  local E = require('engine_stub')
  local main = require('hwTraffic/main')
  local mapstream = require('hwTraffic/mapstream')
  cleanup(main)
  local full = map.getMap()
  local serial, centre, graph = 0, nil, nil
  local function graphNow()
    local y = E.player and E.player.pos.y or 3000
    if not centre or math.abs(y - centre) > 200 then
      centre, serial = y, serial + 1
      local c = centre - 300                       -- Earth's centre leads the car (south here)
      graph = earthGraphOf(full, serial, function(p) return math.abs(p.y - c) <= 1100 end)
    end
    return graph
  end
  S.gameMap = map
  rawset(_G, 'map', clippedGame(3000, 500))
  package.loaded['beamngEarth/navgraph'] = { graph = graphNow, rules = { rightHandDrive = false } }
  earth(E, 64.0, -149.0)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 0)   -- standing, facing north: A runs north
  run(E, main, 4)
  noErrors()
  local cor, W = main.S.cor, main.S.W
  T.ok(cor and cor.cways.B, 'estimated corridor both ways: ' .. tostring(main.S.mapWhyLogged))
  -- now on B, driving south along it
  local B = cor.cways.B
  local s = geo.project(B.line, 1.8, 3000)
  local x, y, _, dx, dy = geo.sample(B.line, s, 0)
  E.player.pos, E.player.dir, E.player.vel = vec3(x, y, 0.5), vec3(dx, dy, 0), vec3(dx * 30, dy * 30, 0)
  local grown0 = mapstream.stats.grown
  for _ = 1, 10 do
    run(E, main, 5)
    noErrors()
    T.ok(main.S.cor == cor and main.S.W == W, string.format('the same corridor at y %.0f', E.player.pos.y))
    T.eq(main.S.playerCw, 'B', 'on B at y ' .. math.floor(E.player.pos.y))
  end
  T.ok(mapstream.stats.grown - grown0 >= 2, 'grown on ' .. (mapstream.stats.grown - grown0) .. ' times: '
    .. tostring(main.S.mapGrowWhy) .. ' / ' .. tostring(mapstream.stats.lastWhy))
  local Bn = cor.cways.B
  T.ok(Bn.line.length - main.S.player.s > 300, string.format('B ahead of the player: %.0f m', Bn.line.length - main.S.player.s))
  T.eq(Bn.opposite, 'A', 'B still pairs with A')
  T.eq(cor.cways.A.opposite, 'B', 'and A with B')
  cleanup(main)
end

-- spec.lineZ (ground.lua) through cuts and moves: true stays true, a stretch moves and is clipped
function S.line_heights_stretch_follows_cuts()
  local mapstream = require('hwTraffic/mapstream')
  T.eq(mapstream.zRange(true, -100, 500), true, 'a wholly traced line stays so')
  T.eq(mapstream.zRange(nil, 0, 500), nil, 'no heights: none')
  local r = mapstream.zRange({ 0, 1000 }, -400, 1000)
  T.ok(r and r[1] == 0 and r[2] == 600, 'cut at 400: the first 600 m')
  r = mapstream.zRange({ 0, 1000 }, 300, 2000)
  T.ok(r and r[1] == 300 and r[2] == 1300, 'routes in front: moved on')
  T.eq(mapstream.zRange({ 0, 1000 }, -1200, 500), nil, 'cut past the stretch: nothing left')
  local spec = { points = { { 0, 0, 0 }, { 0, 1000, 0 }, { 0, 2000, 0 } }, lanes = 2, speed_kmh = 100, ramps = {},
    lineZ = { 0, 1200 } }
  local c = mapstream.cutSpec(spec, 500, 1800)
  T.ok(c.lineZ and math.abs(c.lineZ[1]) < 1e-6 and math.abs(c.lineZ[2] - 700) < 1e-6, 'cutSpec moves the stretch')
  T.ok(spec.lineZ[1] == 0 and spec.lineZ[2] == 1200, 'the original spec untouched')
end

-- mapstream.prepare: lines paired by direction, not by id; the player's own line far from every new one is "lost"
function S.grow_pairs_lines_by_direction()
  local mapstream = require('hwTraffic/mapstream')
  local corridor = require('hwTraffic/corridor')
  local model = require('hwTraffic/model')
  local function spec(id, x, y0, y1)
    return { id = id, name = id, points = { { x, y0, 0 }, { x, (y0 + y1) / 2, 0 }, { x, y1, 0 } }, lanes = 2,
      speed_kmh = 100, ramps = {}, demand = { aadt = 20000, tier = 4 } }
  end
  local function cor2(xA, xB, a0, a1)
    local c = corridor.new('t', 'map')
    local A, B = corridor.buildCarriageway(spec('A', xA, a0, a1)), corridor.buildCarriageway(spec('B', xB, a1, a0))
    A.opposite, B.opposite = 'B', 'A'
    corridor.add(c, A); corridor.add(c, B)
    return c
  end
  local old = cor2(2, -2, 0, 2000)
  T.ok(mapstream.snap(old), 'snapped')
  local W = model.new(old, { hour = 12, dayType = 'weekday', seed = 3 })
  -- the new trace from a player driving south: its A is the old B
  local new = cor2(-2, 2, 2400, -400)
  local job, why = mapstream.prepare(old, W, new, -2, 1000, 'B')
  T.ok(job, 'paired: ' .. tostring(why))
  if job then
    T.eq(job.cways.A.id, 'A', 'old A keeps its id'); T.eq(job.cways.B.id, 'B', 'old B keeps its id')
    T.ok(math.abs(job.cways.B.line.xs[1] + 2) < 0.01, 'old B on the line that runs its way')
    T.eq(job.cways.B.opposite, 'A', 'B opposite A')
  end
  -- the player's line has nothing near it in the new trace: lost
  local far = cor2(60, 56, 2400, -400)
  local j2, why2, lost = mapstream.prepare(old, W, far, -2, 1000, 'B')
  T.ok(not j2 and lost, 'lost: ' .. tostring(why2))
  -- 5 m off is not lost (just not lined up)
  local near = cor2(-7, 3, 2400, -400)
  local j3, _, lost3 = mapstream.prepare(old, W, near, -2, 1000, 'B')
  T.ok(not j3 and not lost3, 'a near line is not lost')
  -- the player's line pairs, the other does not (its new line went another way): the player's grows on, the other
  -- stays as it was (AK-2 autopilot run 2026-12-06: "B: lines part 300 m along", nothing grew for 110 s)
  local split = cor2(2, -40, -400, 2400)
  local j4, why4 = mapstream.prepare(old, W, split, 2, 1000, 'A')
  T.ok(j4 and j4.kept, 'grows with B kept: ' .. tostring(why4))
  if j4 then
    T.ok(j4.cways.A.spec.chain.s1 > old.cways.A.spec.chain.s1, 'A reaches further')
    T.eq(j4.cways.B.spec.chain.s1, old.cways.B.spec.chain.s1, 'B as it was')
    T.eq(j4.cways.B.line.length, old.cways.B.line.length, 'same line')
  end
  -- but never the player's own
  local j5 = mapstream.prepare(old, W, split, -2, 1000, 'B')
  T.ok(not j5, 'the player\'s carriageway must line up')
end

-- (our build) a lane string wider than the road (BeamNG.Earth: "+++++" on a 12.4 m merge) gives the lanes that fit
function S.lane_strings_fit_the_road_width()
  local corridorLoad = require('hwTraffic/corridorLoad')
  T.eq(corridorLoad.linkLanes({ lanes = '+++++', oneWay = true, inNode = 'a' }, 'a', 6.2), 3, '5 on 12.4 m: 3')
  T.eq(corridorLoad.linkLanes({ lanes = '+++', oneWay = true, inNode = 'a' }, 'a', 5.7), 3, '3 on 11.4 m: 3')
  T.eq(corridorLoad.linkLanes({ lanes = '++', oneWay = true, inNode = 'a' }, 'a', 6.0), 2, 'never more than the string')
  local f, b = corridorLoad.linkLanes({ lanes = '---+++', inNode = 'a' }, 'a', 8)
  T.ok(f == 2 and b == 2, string.format('two-way 3+3 on 16 m: 2+2 (%d+%d)', f, b))
  T.eq(corridorLoad.linkLanes({ lanes = '+++++', oneWay = true, inNode = 'a' }, 'a', nil), 5, 'no radius: the string')
end

-- (our build) a junction's own 1-lane link between 3 and 4 lanes is not a lane drop; a long narrowing and the road's
-- ends stay as they are
function S.short_lane_dip_is_filled()
  local corridorLoad = require('hwTraffic/corridorLoad')
  local pts = {}
  for i = 0, 8 do pts[#pts + 1] = { 0, i * 50, 0 } end        -- 8 segments of 50 m
  local l = { 3, 3, 1, 4, 4, 2, 2, 2 }
  corridorLoad.fillLaneDips(pts, l)
  T.eq(l[3], 3, 'the 50 m dip to 1 lane between 3 and 4: 3')
  T.eq(l[6], 2, 'a 150 m narrowing to 2 at the end stays')
  local l2 = { 3, 1, 1, 1, 3, 3, 3, 3 }
  corridorLoad.fillLaneDips(pts, l2)
  T.eq(l2[3], 1, 'a 150 m stretch of 1 lane stays')
  local l3 = { 1, 3, 3, 3, 3, 3, 3, 1 }
  corridorLoad.fillLaneDips(pts, l3)
  T.ok(l3[1] == 1 and l3[8] == 1, 'the ends stay')
end

-- (our build) the other way left behind (300 m off): only it is taken afresh from the new trace, the player's side grows
-- on with its cars (a whole rebuild took the player's jam with it, Moscow 2026-12-07)
function S.lost_other_way_is_replaced_alone()
  local mapstream = require('hwTraffic/mapstream')
  local corridor = require('hwTraffic/corridor')
  local model = require('hwTraffic/model')
  local function spec(id, x, y0, y1)
    return { id = id, name = id, points = { { x, y0, 0 }, { x, (y0 + y1) / 2, 0 }, { x, y1, 0 } }, lanes = 2,
      speed_kmh = 100, ramps = {}, demand = { aadt = 20000, tier = 4 } }
  end
  local function cor2(xA, xB, a0, a1, b0, b1)
    local c = corridor.new('t', 'map')
    local A = corridor.buildCarriageway(spec('A', xA, a0, a1))
    local B = corridor.buildCarriageway(spec('B', xB, b0 or a1, b1 or a0))
    A.opposite, B.opposite = 'B', 'A'
    corridor.add(c, A); corridor.add(c, B)
    return c
  end
  local old = cor2(2, -300, 0, 2000)
  T.ok(mapstream.snap(old), 'snapped')
  local W = model.new(old, { hour = 12, dayType = 'weekday', seed = 3 })
  local function car(id, s) return { id = id, s = s, len = 4.5, v = 5, lane = 0, lat = 0, tier = 'micro' } end
  W.mic.A.cars = { car(1, 900), car(2, 950), car(3, 1000) }
  W.mic.B.cars = { car(4, 500) }
  W.mic.B.blocks = { { lane = 0, s0 = 400, s1 = 410 } }
  local new = cor2(2, -2, -400, 2400)
  -- without replace the far B is kept as it was
  local j0 = mapstream.prepare(old, W, new, 2, 1000, 'A')
  T.ok(j0 and j0.kept and not j0.fresh.B, 'B not lined up: kept (' .. tostring(j0 and j0.kept) .. ')')
  local job, why = mapstream.prepare(old, W, new, 2, 1000, 'A', 'B')
  T.ok(job and job.fresh.B, 'B taken afresh: ' .. tostring(why))
  if not job then return end
  T.ok(job.cways.A.spec.chain.s1 > old.cways.A.spec.chain.s1, 'A grows on as ever')
  while not job.done do mapstream.step(job, nil) end
  local removed = {}
  local ok, info = mapstream.apply(old, W, job, { onRemove = function(c) removed[#removed + 1] = c.id end })
  T.ok(ok, 'applied: ' .. tostring(info))
  T.eq(#W.mic.A.cars, 3, 'the player side keeps its cars')
  local sA = geo.project(old.cways.A.line, 2, 900)
  T.ok(math.abs(W.mic.A.cars[1].s - sA) < 1, 'at the same place on the grown line')
  local B = old.cways.B
  T.ok(math.abs(B.line.xs[1] + 2) < 0.01, 'B on the new line beside the player')
  T.eq(B.opposite, 'A', 'B still pairs with A')
  T.eq(#W.mic.B.cars, 0, 'the old B cars gone'); T.eq(removed[1], 4, '... through onRemove')
  T.eq(#W.mic.B.blocks, 0, 'and its wrecks')
  local veh = 0
  for i = 1, W.mac.B.n do veh = veh + W.mac.B.k[i] end
  T.ok(veh > 0, 'the new B has traffic from its warm-up')
  T.eq(W.mac.B.n, B.cells.n, 'its macro state on its own cells')
  T.ok(info.fresh == 1, 'one carriageway fresh')
  -- no other way near the player in the new trace: B kept, A still grows
  local none = cor2(2, -300, -400, 2400, 2400, -400)
  local j2 = mapstream.prepare(old, W, none, 2, 1000, 'A', 'B')
  T.ok(j2 and not j2.fresh.B and j2.kept, 'no new other way near: kept')
end

-- Aidan 2026-12-06 ("a better indicator than speed limit"): a two-way trunk road (the Trans-Canada across northern
-- Ontario, the Yellowhead through Jasper: posted 90 km/h) gets traffic from 70 km/h; a primary road still needs 95,
-- and a trunk road through town (60 km/h) gets nothing. The class comes from the link, else a registered source.
function S.trunk_two_way_by_class()
  local E = require('engine_stub')
  local main = require('hwTraffic/main')
  local corridorLoad = require('hwTraffic/corridorLoad')
  local cases = {
    { 90, 'trunk', 'link', true }, { 90, 'trunk', 'source', true }, { 75, 'motorway', 'link', true },
    { 90, 'primary', 'link', false }, { 90, nil, nil, false }, { 60, 'trunk', 'link', false },
    { 100, 'primary', 'link', true }, { 90, 'bogus', 'link', false },
    { 90, 'trunk', 'earth', true }, { 90, 'primary', 'earth', false }, { 90, 'trunk', 'earth-divided', false },
  }
  for _, c in ipairs(cases) do
    cleanup(main)
    setSpeed(c[1] / 3.6)
    for _, nd in pairs(map.getMap().nodes) do
      for _, l in pairs(nd.links) do
        if l.wasOneWay == nil then l.wasOneWay, l.oneWay = l.oneWay, false end
        if c[3] == 'link' then l.roadClass = c[2] end
      end
    end
    if c[3] == 'source' then corridorLoad.classSources = { function() return c[2] end } end
    if c[3] == 'earth' or c[3] == 'earth-divided' then
      -- BeamNG.Earth's raw graph: one traffic profile for the road nearest the player (a divided one is another road)
      local tp = { roadClass = c[2], divided = c[3] == 'earth-divided', carriageway = 'both' }
      rawset(_G, 'beamngEarth_navgraph', { graph = function() return { trafficProfile = tp } end })
    end
    earth(E, 49.8, -93.3)
    E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 25)
    local ok, why = corridorLoad.fastRoadHere()
    T.eq(ok, c[4], string.format('%d km/h %s (%s): %s', c[1], tostring(c[2]), tostring(c[3]), tostring(why)))
  end
  -- and it loads end to end
  cleanup(main)
  setSpeed(90 / 3.6)
  for _, nd in pairs(map.getMap().nodes) do
    for _, l in pairs(nd.links) do l.wasOneWay, l.oneWay, l.roadClass = l.oneWay, false, 'trunk' end
  end
  earth(E, 49.8, -93.3)
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 25)
  run(E, main, 8)
  noErrors()
  T.ok(main.S.cor and main.S.cor.auto == 'map', '90 km/h trunk loads: ' .. tostring(main.S.mapWhyLogged))
  cleanup(main)
end

-- Plan step 3 (Aidan 2026-12-06, "go for step 3"): with Earth's distant routes on, an estimated corridor goes on along
-- them kilometres past Earth's road graph (here: the graph reaches 1.1 km round a centre near the player; the routes
-- carry the whole highway, in 1 km pieces whose ids never continue, as Earth sends them).
function S.estimated_road_runs_on_along_earths_routes()
  local E = require('engine_stub')
  local main = require('hwTraffic/main')
  local config = require('hwTraffic/config')
  local routes = require('hwTraffic/earthroutes')
  local geodesy = require('beamngEarth/geodesy')
  cleanup(main)
  routes._reset()
  local LAT, LONG = 64.0, -149.0
  local game = geodesy.newAnchor(LAT, LONG)
  local full = map.getMap()
  local serial, centre, graph = 0, nil, nil
  local function graphNow()
    local y = E.player and E.player.pos.y or 3000
    if not centre or math.abs(y - centre) > 200 then
      centre, serial = y, serial + 1
      local c = centre + 300
      graph = earthGraphOf(full, serial, function(p) return math.abs(p.y - c) <= 1100 end)
    end
    return graph
  end
  S.gameMap = map
  rawset(_G, 'map', clippedGame(3000, 500))
  package.loaded['beamngEarth/navgraph'] = { graph = graphNow, rules = { rightHandDrive = false } }
  package.loaded['beamngEarth/geodesy'] = geodesy
  local tv = { onMessage = function() end, status = function() return { capable = true, requested = false } end }
  package.loaded['beamngEarth/trafficvisuals'] = tv
  rawset(_G, 'beamngEarth_api', {
    version = function() return 1 end, ready = function() return true end,
    toGame = function(lat, lon, h) return game:geodeticToWorld(lat, lon, h) end,
    pose = function()
      local p = E.player and E.player.pos or { x = 0, y = 3000, z = 0 }
      local lat, lon = game:worldToGeodetic(p.x, p.y, 0)
      return { lat = lat, lon = lon, alt = p.z, heading = 0, camera = false, anchorLat = LAT, anchorLon = LONG }
    end,
  })
  local routesWas = config.t.earthRoutes
  config.t.earthRoutes = true
  main.onExtensionLoaded()
  -- Earth's tiles: northbound at x = 0 and southbound at x = -25 (their direction lines), y -5 to +25 km, 1 km pieces
  local paths = {}
  for k = -5, 24 do
    local nb, sb = {}, {}
    for j = 0, 10 do nb[#nb + 1] = { 1.2, k * 1000 + j * 100, 0 } end
    for j = 10, 0, -1 do sb[#sb + 1] = { -26.2, k * 1000 + j * 100, 0 } end
    paths[#paths + 1] = { id = 'nb' .. k .. ':g0c0:1', roadClass = 'motorway', speed = 28, points = nb }
    paths[#paths + 1] = { id = 'sb' .. k .. ':g0c0:1', roadClass = 'motorway', speed = 28, points = sb }
  end
  E.player = E.newVehicle(vec3(1.8, 3000, 0.5), vec3(0, 1, 0), 30)
  run(E, main, 1.5)                     -- (the tap is installed within a second)
  tv.onMessage({ type = 'traffic_tile', key = 't', data = { key = 't', frame = { LAT, LONG }, pivot = 0, paths = paths } })
  run(E, main, 4)
  noErrors()
  local S2 = main.S
  T.ok(S2.cor and S2.cor.auto == 'map', 'estimated corridor: ' .. tostring(S2.mapWhyLogged))
  local rs = routes.summary()
  T.ok(rs.pieces == #paths, 'route pieces kept: ' .. rs.pieces)
  local A = S2.cor.cways.A
  local ahead = A.line.length - S2.player.s
  T.ok(ahead > 4500, string.format('runs on along the routes: %.0f m ahead (Earth\'s graph gives ~1.4 km)', ahead))
  local B = S2.cor.cways.B
  T.ok(B and B.line.length > 4500, string.format('the other way too: %.0f m', B and B.line.length or 0))
  local bx, by = geo.sample(B.line, 0, 0)
  T.ok(by > 4500 and math.abs(bx + 25) < 3, string.format('B starts far ahead on the southbound line (%.0f, %.0f)', bx, by))
  -- the graph's heights only where the graph traced it (ground.lua lineZ: the routes' heights are a guess)
  local zA, zB = A.spec.lineZ, B.spec.lineZ
  T.ok(type(zA) == 'table' and zA[2] < A.line.length - 2000, string.format('A: graph heights end before the routes (%s of %.0f m)',
    type(zA) == 'table' and math.floor(zA[2]) or tostring(zA), A.line.length))
  T.ok(type(zB) == 'table' and zB[1] > 2000, string.format('B: graph heights start after the routes in front (%s)',
    type(zB) == 'table' and math.floor(zB[1]) or tostring(zB)))
  -- driving on: never reloaded
  local cor = S2.cor
  for _ = 1, 4 do
    run(E, main, 5)
    noErrors()
    T.ok(S2.cor == cor, 'the same corridor at y ' .. math.floor(E.player.pos.y))
  end
  cleanup(main)
  routes._reset()
  config.t.earthRoutes = routesWas
  package.loaded['beamngEarth/trafficvisuals'] = nil
end

return S
