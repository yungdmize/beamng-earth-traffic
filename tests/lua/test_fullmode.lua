-- (our build) the full mod only on wide roads: at least fullMinLanes lanes on the player's side (main.wideAt);
-- narrower corridors are visual (no soft bodies, the game's traffic keeps the road, model cars only far off).
-- Also: unloading the corridor leaves the player on no highway (a stale onCorridor held every game car parked).
local config = require('hwTraffic/config')
local worldtraffic = require('hwTraffic/worldtraffic')

local S = {}

function S.wide_only_with_enough_lanes_round_the_player()
  local main = require('hwTraffic/main')
  local v = config.v
  local need0 = v.fullMinLanes
  v.fullMinLanes = 3
  T.ok(main.wideAt(T.straightCorridor(4000, 3, {}), 1000), 'three lanes a side: full')
  T.ok(main.wideAt(T.straightCorridor(4000, 4, {}), 1000), 'four lanes a side: full')
  T.ok(not main.wideAt(T.straightCorridor(4000, 2, {}), 1000), 'two lanes a side: visual')
  -- a short added lane (on-ramp) on a two-lane road does not make it wide
  local cw = T.straightCorridor(4000, 2, {})
  local cells = cw.cells
  local k = math.floor(1100 / cells.len) + 1
  cells.lanes[k] = 3
  T.ok(not main.wideAt(cw, 1000), 'one three-lane cell on a two-lane road: still visual')
  -- a three-lane road with a short two-lane pinch stays full
  cw = T.straightCorridor(4000, 3, {})
  cw.cells.lanes[math.floor(1100 / cw.cells.len) + 1] = 2
  T.ok(main.wideAt(cw, 1000), 'one two-lane cell on a three-lane road: still full')
  v.fullMinLanes = 0
  T.ok(main.wideAt(T.straightCorridor(4000, 1, {}), 1000), 'fullMinLanes 0: always full')
  v.fullMinLanes = need0
end

function S.full_mode_holds_before_it_flips()
  local main = require('hwTraffic/main')
  local S2 = main.S
  local cw2, cw3 = T.straightCorridor(4000, 2, {}), T.straightCorridor(4000, 3, {})
  local need0 = config.v.fullMinLanes
  config.v.fullMinLanes, config.v.fullHold_s = 3, 4
  S2.cor = { cways = { a = cw3 } }
  S2.onCorridor, S2.playerCw, S2.player, S2.full, S2.fullCw = true, 'a', { s = 1000 }, nil, nil
  T.eq(main.updateFull(0), true, 'a new carriageway decides at once')
  S2.cor.cways.a = cw2
  T.eq(main.updateFull(1), true, 'narrow for 0 s: still full')
  T.eq(main.updateFull(4), true, 'narrow for 3 s: still full')
  T.eq(main.updateFull(5.1), false, 'narrow for 4 s: visual')
  T.eq(main.visualMinD(), config.v.visualMinDist_m, 'visual: model cars only from visualMinDist_m')
  S2.cor.cways.b = cw3
  S2.playerCw = 'b'
  T.eq(main.updateFull(5.2), true, 'onto another, wide carriageway: full at once')
  T.eq(main.visualMinD(), nil, 'full: drawn from the player on')
  S2.cor, S2.onCorridor, S2.playerCw, S2.player, S2.full, S2.fullCw = nil, false, nil, nil, false, nil
  config.v.fullMinLanes = need0
end

-- the near edge on the player's side follows the farthest game car ahead of him, inside the floor and the max
function S.visual_edge_follows_the_game_cars_ahead()
  local main = require('hwTraffic/main')
  local S2, v = main.S, config.v
  S2.player, S2.playerCw, S2.onCorridor, S2.full = { s = 1000 }, 'a', true, false
  worldtraffic.guests = {}
  T.eq(main.visualMinTarget(), v.visualMinFloor_m, 'no game car ahead: the floor')
  worldtraffic.guests[1] = { cwId = 'a', car = { s = 1300 } }
  worldtraffic.guests[2] = { cwId = 'a', car = { s = 900 } }          -- behind him
  worldtraffic.guests[3] = { cwId = 'b', car = { s = 1450 } }         -- the oncoming side
  T.eq(main.visualMinTarget(), 300 + v.visualAfterGame_m, 'just past the farthest game car ahead on his side')
  worldtraffic.guests[4] = { cwId = 'a', car = { s = 1900 } }
  T.eq(main.visualMinTarget(), v.visualMinDist_m, 'never past the max')
  S2.visMinD = nil
  main.updateVisualMin(0.1)
  T.eq(S2.visMinD, v.visualMinDist_m, 'starts at the target')
  worldtraffic.guests[4] = nil
  main.updateVisualMin(1)
  T.eq(S2.visMinD, v.visualMinDist_m - v.visualMinRate_ms, 'moves in at the rate, not at once')
  T.eq(main.visualMinD(), S2.visMinD, 'drawn from there')
  -- (our build) out again only at visualMinOutRate_ms: a game car showing up far ahead does not wipe the model cars
  -- between in a moment
  local was = S2.visMinD
  worldtraffic.guests[4] = { cwId = 'a', car = { s = 1900 } }
  main.updateVisualMin(1)
  T.eq(S2.visMinD, was + v.visualMinOutRate_ms, 'moves out slower, at the out rate')
  worldtraffic.guests[4] = nil
  S2.full = true
  main.updateVisualMin(1)
  T.eq(main.visualMinD(), nil, 'full mode: no edge')
  worldtraffic.guests = {}
  S2.player, S2.playerCw, S2.onCorridor, S2.full, S2.visMinD = nil, nil, false, false, nil
end

-- the other way left far behind the player (an estimated road grown on without it): traced again after OPP_LOST_S,
-- then not again for OPP_GAP_S, twice as long while it stays lost; near again, nothing
function S.other_way_left_behind_is_traced_again()
  local main = require('hwTraffic/main')
  local geo = require('hwTraffic/geo')
  local S2 = main.S
  local A, B = T.straightCorridor(4000, 3, {}), T.straightCorridor(4000, 3, {})
  A.opposite, B.opposite = 'B', 'A'
  local farB = 2000
  local proj0 = geo.project
  geo.project = function(line, x, y, ...)
    if line == B.line then return 0, 0, farB * farB end
    return proj0(line, x, y, ...)
  end
  S2.cor = { order = { 'A', 'B' }, cways = { A = A, B = B } }
  S2.playerCw, S2.onCorridor, S2.lastPos = 'A', true, { x = 0, y = 100 }
  S2.oppLostT, S2.oppRebuildT, S2.oppGap = nil, nil, nil
  T.eq(main.oppositeLost(100), false, 'just lost: not yet')
  T.eq(main.oppositeLost(100 + main.OPP_LOST_S - 0.1), false, 'under OPP_LOST_S: not yet')
  local lost, far = main.oppositeLost(100 + main.OPP_LOST_S)
  T.eq(lost, true, 'lost for OPP_LOST_S: traced again')
  T.ok(math.abs(far - farB) < 1, 'how far it is')
  T.eq(main.oppositeLost(110), false, 'just traced: still lost, waits')
  T.eq(main.oppositeLost(104 + main.OPP_GAP_S + main.OPP_LOST_S), true, 'after OPP_GAP_S: again')
  T.eq(main.oppositeLost(108 + main.OPP_GAP_S * 2 + main.OPP_LOST_S), false, 'then twice as long')
  farB = 20
  T.eq(main.oppositeLost(500), false, 'near again: nothing')
  T.eq(S2.oppGap, nil, 'and the wait is back to OPP_GAP_S')
  S2.cor.cways.A.opposite = nil
  farB = 2000
  T.eq(main.oppositeLost(600), false, 'no other way at all (a one-way road): never')
  geo.project = proj0
  S2.cor, S2.playerCw, S2.onCorridor, S2.lastPos, S2.oppLostT, S2.oppRebuildT, S2.oppGap = nil, nil, false, nil, nil, nil, nil
end

function S.budget_parks_one_at_a_time()
  local v = { worldParkCool_s = 0.5 }
  T.eq(worldtraffic.parkAllowed(v, 10, nil), 1, 'nothing parked yet: one')
  T.eq(worldtraffic.parkAllowed(v, 10.2, 10), 0, '0.2 s after the last: none')
  T.eq(worldtraffic.parkAllowed(v, 10.5, 10), 1, '0.5 s after: one again')
  T.eq(worldtraffic.parkAllowed({ worldParkCool_s = 0 }, 10.1, 10), math.huge, 'cool 0: no limit')
end

-- the fake engine (engine_stub: a divided highway along +y): one game car on our northbound lanes far behind the
-- player (hidden). Wide: it is parked. Narrowed to two lanes (visual): no soft body is bound, the game car is handed
-- back, and the player's state goes with the corridor when it is unloaded.
function S.visual_corridor_leaves_the_road_to_the_game_on_fake_engine()
  local E = require('engine_stub')
  config.t.autoLoad = false
  config.t.worldTraffic = true
  local main = require('hwTraffic/main')
  local real = require('hwTraffic/real')
  local list, state, inserted = {}, 'off', 0
  local behind, crawl
  gameplay_traffic.getState = function() return state end
  gameplay_traffic.getTrafficList = function() return list end
  gameplay_traffic.setupTraffic = function()
    behind = E.newVehicle(vec3(1.8, -2500, 0.5), vec3(0, 1, 0), 27)
    list[#list + 1] = behind.id
    crawl = E.newVehicle(vec3(1.8, -2200, 0.5), vec3(0, 1, 0), 3)       -- (our build) a queue: 11 km/h
    list[#list + 1] = crawl.id
    state = 'on'
  end
  gameplay_traffic.setActiveAmount = function() end
  gameplay_traffic.insertTraffic = function(id) list[#list + 1] = id; inserted = inserted + 1 end
  gameplay_traffic.forceTeleport = function(id) E.vehicles[id].pos = vec3(600, 3000, 0.5) end
  gameplay_traffic.removeTraffic = function(id)
    for i, x in ipairs(list) do if x == id then table.remove(list, i); break end end
  end
  gameplay_traffic.deactivate = function() state = 'off' end
  gameplay_traffic.deleteVehicles = function() list = {} end
  config.v.fullMinLanes = 0                -- wide first, whatever the stub's lane count
  main.onExtensionLoaded()
  E.player = E.newVehicle(vec3(1.8, 0, 0.5), vec3(0, 1, 0), 27)
  local function run(from, to, each)
    for f = from, to do
      E.frame = f
      for _, veh in pairs(E.vehicles) do
        if veh.active then
          if veh ~= E.player and veh.ai == 'path' and veh.aiSpeed then veh.vel = veh.dir * math.min(veh.aiSpeed, 40) end
          veh.pos = veh.pos + veh.vel * E.dt
        end
      end
      if f == 30 then T.ok(main.buildHere(8000, 3000), 'corridor built: ' .. tostring(main.S.status)) end
      main.onUpdate(E.dt, E.dt, E.dt)
      if each then each(f) end
    end
  end
  run(1, 60 * 20)
  T.ok(main.S.onCorridor and main.S.full, 'on the corridor, full mode')
  T.ok(worldtraffic.parked[behind.id], 'full: the hidden game car on our lanes is parked')
  T.ok(not worldtraffic.parked[crawl.id], '(our build) a crawling one, part of a queue, is kept')
  -- every cell of the player's carriageway down to two lanes: visual after fullHold_s
  config.v.fullMinLanes = 3
  for _, id in ipairs(main.S.cor.order) do
    local cells = main.S.cor.cways[id].cells
    for i = 1, cells.n do cells.lanes[i] = math.min(cells.lanes[i], 2) end
  end
  local boundLate = 0
  run(60 * 20 + 1, 60 * 40, function(f)
    if f > 60 * 30 then
      local n = 0
      for _ in pairs(main.S.T.real) do n = n + 1 end
      boundLate = math.max(boundLate, n)
    end
  end)
  T.ok(main.S.onCorridor and not main.S.full, 'still on the corridor, visual now')
  T.eq(boundLate, 0, 'visual: no soft body bound')
  T.ok(not worldtraffic.parked[behind.id] and inserted >= 1, 'visual: the parked game car went back to the game')
  T.eq(main.uiState().full, false, 'the Traffic tab shows visual')
  -- back onto our lanes, hidden far behind: visual mode never parks it (pinned into the model when near)
  behind.pos, behind.dir, behind.vel = vec3(1.8, -1500, 0.5), vec3(0, 1, 0), vec3(0, 27, 0)
  run(60 * 40 + 1, 60 * 43)
  T.ok(not worldtraffic.parked[behind.id], 'visual: a game car on our lanes is not parked')
  main.unloadCorridor(true)
  T.eq(main.S.onCorridor, false, 'unloaded: the player is on no highway')
  T.eq(main.S.playerCw, nil, '... and on no carriageway')
  run(60 * 43 + 1, 60 * 44)
  T.eq(worldtraffic.target, worldtraffic.worldTarget(config.v, false, 0), 'unloaded: the game gets its off-highway share')
  for name, t in pairs(require('hwTraffic/diag').timers) do T.eq(t.errors or 0, 0, 'no errors in ' .. name) end
  T.ok(real ~= nil)
end

return S
