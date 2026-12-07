-- (our build) hw drivers: desired speed from the posted limit, never more than overMax_kmh over it; reckless drivers
-- mixed in (recklessExtra); no pulling out to pass with a much faster car closing in the same lane.
local config = require('hwTraffic/config')
local micro = require('hwTraffic/micro')
local cars = require('hwTraffic/cars')

local S = {}

function S.desired_speed_is_the_limit_plus_at_most_20()
  local v = config.v
  local cw = T.straightCorridor(4000, 2, {}, { speed_kmh = 110 })
  T.near(micro.postedAt(cw, 1000) * 3.6, 110, 0.01, 'posted kept per cell')
  T.near(micro.desiredV(cw, 1000, 1) * 3.6, 110 * v.overPosted, 0.01, 'v0f 1: a little over the limit')
  T.near(micro.desiredV(cw, 1000, 1.3) * 3.6, 130, 0.01, 'v0f 1.3: capped at +20 km/h')
  T.near(micro.desiredV(cw, 1000, 0.9) * 3.6, 110 * 0.9 * v.overPosted, 0.01, 'a slow one under it')
  local fast = T.straightCorridor(4000, 3, {}, { speed_kmh = 130 })
  T.near(micro.desiredV(fast, 1000, 1) * 3.6, 130 * v.overPosted, 0.01, '130 road: not held at the 124 km/h vf cap')
  T.near(micro.desiredV(fast, 1000, 2) * 3.6, 150, 0.01, '130 road: at most 150')
  local over0 = v.overMax_kmh
  v.overMax_kmh = -1
  T.near(micro.desiredV(cw, 1000, 1.3) * 3.6, 110 * 1.3 * v.overPosted, 0.01, 'cap off')
  v.overMax_kmh = over0
  cw.cells.posted = nil
  T.ok(math.abs(micro.desiredV(cw, 1000, 1) * 3.6 - 110 * v.overPosted) < 0.5, 'older cells: back from vf')
end

function S.reckless_drivers_mixed_in()
  local v = config.v
  local r = cars.rng(5)
  local share0 = v.recklessExtra
  v.recklessExtra = 0.15
  local n, rk, trucksReckless = 3000, 0, 0
  for _ = 1, n do
    local c = cars.newCar(r, false)
    if c.tds and c.tds.style == 'reckless' then
      rk = rk + 1
      T.ok(c.politeness == 0.05 and c.T >= 0.6, 'reckless terms')
      T.ok(c.tds.aggression >= 0.55 and c.tds.aggression <= 0.72, 'reckless aggression')
    end
    local t = cars.newCar(r, true)
    if t.tds then trucksReckless = trucksReckless + 1 end
  end
  T.ok(rk / n > 0.12 and rk / n < 0.18, 'about 15 % reckless: ' .. rk / n)
  T.eq(trucksReckless, 0, 'no reckless trucks')
  v.recklessExtra = 0
  local c = cars.newCar(r, false)
  T.ok(not c.tds, 'share 0: none')
  v.recklessExtra = 1
  c = { id = 7, T = 1.2, v0f = 1, tds = { style = 'reckless', aggression = 0.6 } }
  T.ok(not cars.mixReckless(c) and c.tds.aggression == 0.6, 'already reckless: left as it is')
  v.recklessExtra = share0
end

function S.no_pulling_out_with_a_faster_car_closing_behind()
  local d = { s = 100, len = 4.6, v = 25 }
  local function by(f) return { [0] = f and { f, d } or { d } } end
  local f = { s = 80, len = 4.6, v = 25 + 18 / 3.6 }
  T.ok(micro.fasterBehind({}, d, 0, by(f)), '18 km/h faster 15 m behind: hold')
  T.ok(not micro.fasterBehind({}, d, 0, by({ s = 80, len = 4.6, v = 26 })), 'about as fast: go')
  T.ok(not micro.fasterBehind({}, d, 0, by({ s = -200, len = 4.6, v = 35 })), 'faster but far back: go')
  T.ok(not micro.fasterBehind({}, d, 0, by(nil)), 'nobody behind: go')
end

function S.labels_with_their_labels_on()
  local tdscompat = require('hwTraffic/tdscompat')
  T.ok(not tdscompat.labelsOn(), 'no add-on: no labels')
  local st = { on = true, labels = false }
  rawset(_G, 'trafficDriverStyles', { getSettings = function() return st end })
  T.ok(not tdscompat.labelsOn(), 'their labels off: none')
  st.labels = true
  T.ok(tdscompat.labelsOn(), 'their labels on: ours too')
  st.on = false
  T.ok(not tdscompat.labelsOn(), 'their mod off: none')
  rawset(_G, 'trafficDriverStyles', nil)
  T.eq(tdscompat.labelText({ tds = { style = 'reckless' } }, 120.4, 100, 95.6), 'reckless  120 / 100  (96 km/h)  hw', 'text')
  T.eq(tdscompat.labelText({}, 104, 100, 90), 'hw  104 / 100  (90 km/h)  hw', 'our own driver')
end

return S
