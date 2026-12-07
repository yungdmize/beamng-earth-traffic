-- hwTraffic signals (our build): the game's traffic lights (core_trafficSignals, which BeamNG.Earth places on its road
-- graph) for our model cars. Each signal's stop line is matched to the carriageways it stands on (projected onto the
-- line, within the road's width, its road running our way); a model car facing a red light, or a yellow one it can stop
-- for in comfort, follows a standing car at the stop line (micro.accIn). One that could not stop short of the line
-- without hard braking (the dilemma zone) drives on and keeps that decision for that light.
-- With the 70 km/h city expressways taken on (corridorLoad.WIDE_MS) our cars met lights they drove straight through
-- (the player, Moscow 2026-12-07).
local geo = require('hwTraffic/geo')

local M = {}

M.MATCH_S = 2          -- the signals matched to the carriageways again this often (and when the corridor changes)
M.SIDE_M = 4           -- a stop line this far past the edge of the lanes still belongs to the carriageway
M.DIR_COS = 0.7        -- its road within ~45 deg of the carriageway's direction
M.LOOK_M = 300         -- lights farther ahead than this are not looked at
M.LINE_M = 1.5         -- a car stops this far short of the stop line
M.STOP_B = 3.0         -- yellow: stopped for when that braking (m/s^2) is enough
M.STOP_B_RED = 6.0     -- red: stopped for unless it would take more than this
M.ACT_ALERT, M.ACT_STOP = 1, 2   -- core_trafficSignals signalActions (alert: yellow, stop: red)
M.stats = { matched = 0, signals = 0, stops = 0, passes = 0 }

local function api() return rawget(_G, 'core_trafficSignals') end

-- the signals of the game, as a list of { pos, dirX, dirY, ref } (ref: the game's own entry, whose action it updates)
function M.gameSignals()
  local ts = api()
  local ok, mns = pcall(function() return ts and ts.getMapNodeSignals and ts.getMapNodeSignals() end)
  if not ok or type(mns) ~= 'table' then return {} end
  local m = rawget(_G, 'map') and map.getMap and map.getMap()
  local nodes = m and m.nodes or {}
  local out = {}
  for n1, t in pairs(mns) do
    for n2, list in pairs(t) do
      local a, b = nodes[n1], nodes[n2]
      local dx, dy = 0, 0
      if a and b and a.pos and b.pos then
        dx, dy = b.pos.x - a.pos.x, b.pos.y - a.pos.y
        local l = math.sqrt(dx * dx + dy * dy)
        if l > 1e-6 then dx, dy = dx / l, dy / l else dx, dy = 0, 0 end
      end
      for _, sg in ipairs(list) do
        if type(sg) == 'table' and sg.pos then out[#out + 1] = { pos = sg.pos, dirX = dx, dirY = dy, ref = sg } end
      end
    end
  end
  return out
end

-- cw.signals = { { s, ref }, ... } sorted by s, for every carriageway of the corridor
function M.match(cor, list, laneWidth)
  if not cor then return 0 end
  local n = 0
  for _, id in ipairs(cor.order) do
    local cw = cor.cways[id]
    local found = {}
    for _, sg in ipairs(list) do
      local s, lat = geo.project(cw.line, sg.pos.x, sg.pos.y)
      if s and s > 0.01 and s < cw.line.length - 0.01 then
        local c = cw.cells
        local lanes = c.lanes[math.max(1, math.min(c.n, math.floor(s / c.len) + 1))] or 1
        local _, _, _, tx, ty = geo.sample(cw.line, s, 0)
        local along = (sg.dirX == 0 and sg.dirY == 0) and 1 or (tx * sg.dirX + ty * sg.dirY)
        if math.abs(lat) <= lanes * laneWidth / 2 + M.SIDE_M and along >= M.DIR_COS then
          found[#found + 1] = { s = s, ref = sg.ref }
        end
      end
    end
    table.sort(found, function(x, y) return x.s < y.s end)
    cw.signals = found
    n = n + #found
  end
  return n
end

-- called from main's update: matched again every MATCH_S and when the corridor changes
function M.update(cor, now, laneWidth)
  if not cor then return end
  if cor == M.cor and now - (M.t or -math.huge) < M.MATCH_S then return end
  M.cor, M.t = cor, now
  local list = M.gameSignals()
  M.stats.signals = #list
  M.stats.matched = M.match(cor, list, laneWidth or 3.65)
end

-- The stop line car d (front at s, speed v) on carriageway cw must stop at, or nil. Red: unless it is too close to stop
-- under STOP_B_RED; yellow: when STOP_B does it. Driving on is remembered for that light (d.sigPass) so a car that
-- slows in the junction does not brake for it after all.
function M.stopFor(cw, d, s, v)
  local list = cw and cw.signals
  if not list or #list == 0 then return nil end
  if d.sigPass and s > d.sigPass + 1 then d.sigPass = nil end
  for _, sg in ipairs(list) do
    local line = sg.s - M.LINE_M
    if sg.s > s - 0.5 then
      if line - s > M.LOOK_M then return nil end
      local a = sg.ref.action
      if a == M.ACT_STOP or a == M.ACT_ALERT then
        if d.sigPass == sg.s then return nil end
        local gap = line - s
        local b = a == M.ACT_STOP and M.STOP_B_RED or M.STOP_B
        if gap > 0 and v * v / (2 * gap) <= b then return line end
        -- too close to stop: drives on, and goes on driving for this light
        d.sigPass = sg.s
        M.stats.passes = M.stats.passes + 1
        return nil
      end
      return nil                       -- green (or none): the nearest light ahead decides
    end
  end
  return nil
end

return M
