-- Issue #71 (player: "a fake car stuck behind a slow heavy hauler, no overtaking"). Following a slower car at a steady
-- gap, IDM's acceleration is ~0 in either lane, so a car 20-30 km/h slower than a driver wanted was never passed.
-- micro.mobil now gives a driver held below his desired speed a passing bonus when the lane beside is faster or free.
local corridor = require('hwTraffic/corridor')
local model = require('hwTraffic/model')
local micro = require('hwTraffic/micro')
local cars = require('hwTraffic/cars')

local S = {}

local function run(haulerKmh, otherLaneCar)
  cars.resetIds()
  local cw = T.straightCorridor(8000, 2, {}, { demand = { aadt = 1000 } })
  local cor = corridor.new('ps', 'ps')
  corridor.add(cor, cw)
  local W = model.new(cor, { hour = 3, seed = 5 })
  local ms = W.mic[cw.id]
  ms.cars = {}
  local hauler = micro.spawnSlow(ms, 0, 3000, haulerKmh)
  local d = cars.newCar(ms.r, false)
  -- (our build: desired speed = v0f x posted x overPosted, was v0f x vf / 1.1; 0.91 keeps the driver at the ~95 km/h
  -- he wanted before, 20 km/h over the hauler; the reckless mix-in is off so he is the same driver every run)
  require('hwTraffic/config').v.recklessExtra = 0
  d.s, d.sPrev, d.lane, d.v, d.v0f = 2960, 2960, 0, haulerKmh / 3.6, 0.91
  d.lat = micro.laneLat(cw, 0, d.s); d.latPrev = d.lat; d.cwId = cw.id; d.lcCool = 0
  ms.cars[#ms.cars + 1] = d
  if otherLaneCar then
    local o = micro.spawnSlow(ms, 1, 3020, haulerKmh)
    o.slowV = haulerKmh / 3.6
  end
  local env = { centre = { [cw.id] = 3000 }, playerS = {}, noSpawn = true }
  local passedAt
  for k = 1, 60 * 5 do
    micro.step(ms, ms.st or W.st and W.st[cw.id], 0.2, env)
    if d.lane == 1 and not passedAt then passedAt = k * 0.2 end
  end
  return passedAt, d, hauler
end

function S.passes_a_hauler_well_below_the_posted_speed()
  local t = run(75)
  T.ok(t ~= nil and t < 30, 'changed lane to pass within 30 s: ' .. tostring(t))
end

function S.no_pass_when_the_next_lane_is_as_slow()
  local t = run(75, true)
  T.ok(t == nil, 'both lanes at 75 km/h: stays (' .. tostring(t) .. ')')
end

return S
