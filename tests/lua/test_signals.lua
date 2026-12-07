-- (our build) the game's traffic lights for our model cars (signals.lua): matched to the carriageway they stand on and
-- facing its way, a red stops a car short of the line, a yellow only when it can stop in comfort, a car too close to
-- stop drives on (and keeps driving for that light), green lets it by.
require('engine_stub')
local signals = require('hwTraffic/signals')
local micro = require('hwTraffic/micro')

local S = {}

local function withSignals(entries, nodesAdd, f)
  local nodes = map.getMap().nodes
  for name, p in pairs(nodesAdd) do nodes[name] = { pos = vec3(p[1], p[2], 0), radius = 5, links = {} } end
  local saved = rawget(_G, 'core_trafficSignals')
  rawset(_G, 'core_trafficSignals', { getMapNodeSignals = function() return entries end })
  local ok, err = pcall(f)
  rawset(_G, 'core_trafficSignals', saved)
  for name in pairs(nodesAdd) do nodes[name] = nil end
  if not ok then error(err, 0) end
end

function S.lights_on_our_way_are_matched()
  local cw = T.straightCorridor(4000, 3, {})        -- along +x
  local red = { pos = vec3(2000, 1, 0), action = 2 }
  local theirs = { pos = vec3(2500, 2, 0), action = 2 }     -- on a road running the other way
  local beside = { pos = vec3(3000, 40, 0), action = 2 }    -- a street 40 m off
  withSignals({
    sgA = { sgB = { red } }, sgD = { sgC = { theirs } }, sgE = { sgF = { beside } },
  }, { sgA = { 1980, 0 }, sgB = { 2020, 0 }, sgC = { 2480, 0 }, sgD = { 2520, 0 }, sgE = { 2980, 40 }, sgF = { 3020, 40 } },
  function()
    local cor = { order = { 'A' }, cways = { A = cw } }
    signals.update(cor, 1, 3.65)
    T.eq(#cw.signals, 1, 'only the light on our lanes facing our way')
    T.ok(math.abs(cw.signals[1].s - 2000) < 1, 'at its stop line')
    T.ok(cw.signals[1].ref == red, 'the game\'s own entry (its action changes in place)')
  end)
end

local function driver() return { a = 1.5, b = 2.0, T = 1.2, s0 = 2, v0f = 1 } end

-- drive one car at 25 m/s towards a light at s 1000 with the IDM and the light's stand-in car
local function approach(cw, d, s, v, steps)
  for _ = 1, steps do
    local sl = signals.stopFor(cw, d, s, v)
    local gap = sl and math.max(sl - s, 0.5) or nil
    local acc = micro.idm(d, v, gap, 0, 25)
    v = math.max(0, v + acc * 0.1)
    s = s + v * 0.1
  end
  return s, v
end

function S.red_stops_short_of_the_line()
  local cw = T.straightCorridor(4000, 3, {})
  local ref = { action = 2 }
  cw.signals = { { s = 1000, ref = ref } }
  local s, v = approach(cw, driver(), 600, 25, 600)
  T.ok(v < 0.2, string.format('stopped (%.1f m/s)', v))
  T.ok(s < 1000 and s > 990, string.format('just short of the line (%.1f)', s))
  ref.action = 0                                      -- green
  s, v = approach(cw, driver(), s, v, 300)
  T.ok(s > 1050, string.format('green: gone on (%.0f)', s))
end

function S.yellow_only_when_it_can_stop()
  local cw = T.straightCorridor(4000, 3, {})
  local ref = { action = 1 }
  cw.signals = { { s = 1000, ref = ref } }
  local d = driver()
  T.ok(signals.stopFor(cw, d, 800, 25) ~= nil, 'yellow 200 m off at 90 km/h: stops')
  T.eq(signals.stopFor(cw, d, 960, 25), nil, 'yellow 40 m off: too close, drives on')
  ref.action = 2
  T.eq(signals.stopFor(cw, d, 970, 25), nil, '... and keeps going when it turns red')
  T.eq(d.sigPass, 1000, 'remembered for that light')
  T.eq(signals.stopFor(cw, d, 1003, 20), nil, 'past it')
  T.eq(d.sigPass, nil, 'and forgotten past it')
  T.ok(signals.stopFor(cw, driver(), 940, 25) ~= nil, 'red 60 m off at 90 km/h: stops (5.3 m/s^2)')
  T.eq(signals.stopFor(cw, driver(), 960, 25), nil, 'red 40 m off: it would take 8 m/s^2, drives on')
end

function S.nothing_without_lights()
  local cw = T.straightCorridor(4000, 3, {})
  T.eq(signals.stopFor(cw, driver(), 100, 25), nil, 'no lights matched: nothing')
  cw.signals = { { s = 1000, ref = { action = 2 } } }
  T.eq(signals.stopFor(cw, driver(), 100, 25), nil, 'a red 900 m off: not looked at yet')
  withSignals({}, {}, function()
    signals.update({ order = { 'A' }, cways = { A = cw } }, 100, 3.65)
    T.eq(#cw.signals, 0, 'the game has none: none')
  end)
end

-- (our build) a queue moving off on green: with the launch boost (micro.accIn) more of it gets over the line in 20 s
-- than with the highway IDM alone, and none closer than 1 m to the car ahead
local function discharge(launch)
  local config = require('hwTraffic/config')
  local saved = config.v.launchV_ms
  if not launch then config.v.launchV_ms = nil end
  local cw = T.straightCorridor(4000, 3, {})
  local ms = micro.new(cw, 1)
  local ref = { action = 2 }
  cw.signals = { { s = 1000, ref = ref } }
  ms.cars = {}
  local s = 1000 - signals.LINE_M - 0.5
  for i = 1, 12 do
    ms.cars[i] = { id = i, s = s, len = 4.5, v = 0, lane = 0, lat = 0, a = 1.3, b = 1.6, T = 1.2, s0 = 2.9, v0f = 1,
      tier = 'micro', lcCool = 99 }
    s = s - 4.5 - 2.9
  end
  ref.action = 0
  local minGap = math.huge
  for _ = 1, 200 do
    local by = micro.sortLanes(ms)
    local acc = {}
    for i, c in ipairs(ms.cars) do acc[i] = micro.accIn(ms, c, 0, c.s, c.v, by) end
    for i, c in ipairs(ms.cars) do
      local vn = math.max(0, c.v + acc[i] * 0.1)
      c.s, c.v = c.s + (c.v + vn) / 2 * 0.1, vn
    end
    for i = 2, #ms.cars do minGap = math.min(minGap, ms.cars[i - 1].s - ms.cars[i - 1].len - ms.cars[i].s) end
  end
  local over = 0
  for _, c in ipairs(ms.cars) do if c.s > 1000 then over = over + 1 end end
  config.v.launchV_ms = saved
  return over, minGap
end

function S.queue_moves_off_briskly_on_green()
  local base = discharge(false)
  local over, minGap = discharge(true)
  T.ok(over > base, string.format('over the line in 20 s: %d with the boost, %d without', over, base))
  T.ok(over >= 7, string.format('at least 7 of 12 (%d)', over))
  T.ok(minGap > 1, string.format('never closer than 1 m (%.1f)', minGap))
end

return S
