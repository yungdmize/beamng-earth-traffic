-- 2026-12-06 player reports: #66 "stopped on the highway, 5 cars piled into him" (the player is pinned in one lane of
-- the model; his body can cover two), #63 "stepped out of the car, a fake car swapped to a soft body inside it" (the
-- car he left was nothing to the model). obstacles.lua: a stopped vehicle that is not ours blocks every lane its body
-- covers, and no stand-in is set down on it.
local S = {}

local function setup()
  local E = require('engine_stub')
  local model = require('hwTraffic/model')
  local corridor = require('hwTraffic/corridor')
  local micro = require('hwTraffic/micro')
  local real = require('hwTraffic/real')
  local obstacles = require('hwTraffic/obstacles')
  local cw = T.straightCorridor(8000, 3, {})
  local cor = corridor.new('ob', 'ob')
  corridor.add(cor, cw)
  local W = model.new(cor, { hour = 3, seed = 1 })
  for id in pairs(E.vehicles) do E.vehicles[id] = nil end
  E.player = nil
  return E, real, micro, obstacles, cw, W
end

local function blocksOf(ms, vid)
  local n = 0
  for _, b in ipairs(ms.blocks) do if b.obstacle == vid then n = n + 1 end end
  return n
end

function S.left_car_blocks_its_lanes_and_traffic_brakes()
  local E, real, micro, obstacles, cw, W = setup()
  local ms = W.mic[cw.id]
  local cars = require('hwTraffic/cars')
  local lat0 = micro.laneLat(cw, 0, 2000)
  local lat1 = micro.laneLat(cw, 1, 2000)
  -- the car he left, at an angle across lanes 0 and 1; he stands on the verge beside it (the walker is the player vehicle now)
  local left = E.newVehicle(vec3(2000, -(lat0 + lat1) / 2, 0.5), vec3(0.5, 1, 0), 0)
  local walker = E.newVehicle(vec3(2000, 14, 0.5), vec3(0, 1, 0), 0)
  walker.half = { 0.3, 0.3, 0.9 }
  E.player = walker
  obstacles.scan({ px = 2000, py = 14, playerVid = walker.id, ownVid = function() return false end })
  obstacles.applyBlocks(W.mic, real.footprintLanes)
  T.ok(blocksOf(ms, left.id) >= 2, 'the left car blocks the lanes it covers (' .. blocksOf(ms, left.id) .. ')')
  local d = cars.newPinned('real', 4.6)
  d.a, d.b, d.T, d.s0, d.v0f, d.pinned = 1.3, 1.6, 1.2, 2.9, 1, nil
  local a = micro.accIn(ms, d, 0, 1960, 25, micro.sortLanes(ms))
  T.ok(a < -3, string.format('a model car at 25 m/s 40 m before it brakes hard (%.1f)', a))
  -- no stand-in on it: a bind spot on the left car is refused, one 60 m on is not
  T.eq(real.blockedAt(2000, -lat0, 1, 0, 4.6, 1.9, nil, nil), 'vehicle', 'a stand-in on the left car is refused')
  T.eq(real.blockedAt(2060, -lat0, 1, 0, 4.6, 1.9, nil, nil), nil, '60 m on is free')
  -- it drives off: the blocks go with it
  left.vel = vec3(25, 0, 0)
  obstacles.scan({ px = 2000, py = 14, playerVid = walker.id, ownVid = function() return false end })
  obstacles.applyBlocks(W.mic, real.footprintLanes)
  T.eq(blocksOf(ms, left.id), 0, 'moving: no blocks')
  -- (our build) ... but still no stand-in set down on it while it is near (a Roamer landed on a moving game car)
  T.eq(real.blockedAt(2000, -lat0, 1, 0, 4.6, 1.9, nil, nil), 'vehicle', 'moving near him: a stand-in on it refused')
  obstacles.reset()
end

function S.our_cars_and_far_cars_are_left_out()
  local E, real, _, obstacles, cw, W = setup()
  local ms = W.mic[cw.id]
  local ours = E.newVehicle(vec3(2000, 0, 0.5), vec3(1, 0, 0), 0)
  local far = E.newVehicle(vec3(2900, 0, 0.5), vec3(1, 0, 0), 0)
  local pl = E.newVehicle(vec3(2400, 0, 0.5), vec3(1, 0, 0), 30)
  E.player = pl
  obstacles.scan({ px = 2400, py = 0, playerVid = pl.id, ownVid = function(id) return id == ours.id end })
  obstacles.applyBlocks(W.mic, real.footprintLanes)
  T.eq(#obstacles.list, 0, 'ours, far and the moving player: none')
  T.eq(blocksOf(ms, ours.id) + blocksOf(ms, far.id) + blocksOf(ms, pl.id), 0, 'no blocks')
  obstacles.reset()
end

function S.stopped_player_across_two_lanes_blocks_both()
  local E, real, micro, obstacles, cw, W = setup()
  local ms = W.mic[cw.id]
  local lat1 = micro.laneLat(cw, 1, 2000)
  local lat2 = micro.laneLat(cw, 2, 2000)
  local pl = E.newVehicle(vec3(2000, -(lat1 + lat2) / 2, 0.5), vec3(1, 0, 0), 0)
  E.player = pl
  obstacles.scan({ px = 2000, py = 0, playerVid = pl.id, ownVid = function() return false end })
  obstacles.applyBlocks(W.mic, real.footprintLanes)
  T.eq(blocksOf(ms, pl.id), 2, 'his body covers lanes 1 and 2')
  -- his own clearance rule stays the player's (blockedAt does not refuse a spot for him twice as a 'vehicle')
  T.ok(real.blockedAt(2000, -lat1, 1, 0, 4.6, 1.9, nil, nil) == 'player', 'refused as the player')
  obstacles.reset()
end

-- (our build) a stand-in is never set down past the edge of the game's road (engine_stub: northbound line at x = 0,
-- 5.5 m each side): every one set down there hit the barrier (Moscow 2026-12-08)
function S.no_stand_in_past_the_road_edge()
  local real = require('hwTraffic/real')
  T.eq(real.offRoad(3.65, 2000, 0, 1.9), nil, 'the outer lane of three: on the road')
  T.ok((real.offRoad(7.3, 2000, 0, 1.9) or 0) > 2, 'a fifth lane out: past the edge')
  T.eq(real.offRoad(-3.65, 2000, 0, 1.9), nil, 'the inner lane: on the road')
end

return S
