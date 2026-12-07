-- hwTraffic obstacles: vehicles on our lanes that the traffic model does not drive (2026-12-06, player reports).
--   #66 "stopped on the highway, 5 cars piled into him": the player is pinned in ONE lane of the model, so a car stopped
--       across two lanes, at an angle, or half on the shoulder was invisible to the next lane's traffic.
--   #63 "stepped out of the car, a fake car swapped to a soft body inside it": once the player walks, the game's player
--       vehicle is the walker, and the car he left was nothing to the model: model cars drove through it and a stand-in
--       was set down on it.
-- Every steer update: each vehicle that is not ours (not a pool car or its trailer, not a game traffic car we parked)
-- within RANGE_M of the player, active, and slower than SLOW_MS blocks every lane its body covers (micro blocks tagged
-- `obstacle`, the same rule as a wreck: real.footprintLanes): model cars stop or change lane before it, soft bodies get
-- it in their speed cap. The player's own vehicle counts too while he is stopped (his pinned lane is only one of the
-- lanes he may cover). And no stand-in is ever set down on any of them (real.blockedAt asks M.blockedAt).
local world = require('hwTraffic/world')
local config = require('hwTraffic/config')
local geo = require('hwTraffic/geo')

local M = {}
M.SLOW_MS = 3          -- m/s: slower than this is an obstacle (a car moving with traffic is the model's business)
M.RANGE_M = 400        -- only vehicles this near the player (blocks further off do nothing he can see)
M.list = {}            -- this update's foreign vehicles near him: { vid, x, y, dx, dy, len, width, speed, player }
-- (our build) every foreign vehicle this near him, at any speed: no stand-in is set down on one (M.blockedAt). Only the
-- slow ones were looked at, and a soft body was swapped in on top of a moving game car (Moscow 2026-12-07: a Roamer
-- on a crushed car against the barrier)
M.SPAWN_RANGE_M = 120
M.near = {}
M.stats = { scans = 0, blocks = 0, refused = 0 }

-- every vehicle object in the scene (getAllVehicles where the game has it, else the scene list)
function M.allVehicles()
  local out = {}
  local ok = pcall(function()
    local f = rawget(_G, 'getAllVehicles')
    if type(f) == 'function' then
      for _, v in ipairs(f() or {}) do out[#out + 1] = v end
      return
    end
    local n = be:getObjectCount()
    for i = 0, n - 1 do local v = be:getObject(i); if v then out[#out + 1] = v end end
  end)
  if not ok then return {} end
  return out
end

local function active(veh)
  local ok, a = pcall(function() return veh:getActive() end)
  if ok and a ~= nil then return a and true or false end
  return true
end

-- ctx: { px, py (player centre), playerVid, ownVid = function(vid) -> true for ours, skipVid = function(vid) -> true
-- for vehicles to leave out (game cars we parked) }. Pure on the vehicle list (tested offline).
function M.scan(ctx, vehicles)
  local list, near = {}, {}
  M.stats.scans = M.stats.scans + 1
  for _, veh in ipairs(vehicles or M.allVehicles()) do
    local okId, id = pcall(function() return veh:getID() end)
    if okId and id and not (ctx.ownVid and ctx.ownVid(id)) and not (ctx.skipVid and ctx.skipVid(id)) and active(veh) then
      local isPlayer = id == ctx.playerVid
      local okP, c, vel, dir = pcall(function()
        local cc = world.vehCentre(veh)
        local _, vv, dd = world.vehPose(veh)
        return cc, vv, dd
      end)
      if okP and c then
        local rx, ry = c.x - (ctx.px or c.x), c.y - (ctx.py or c.y)
        local sp = math.sqrt(vel.x * vel.x + vel.y * vel.y)
        local d2 = rx * rx + ry * ry
        local slow = d2 < M.RANGE_M * M.RANGE_M and sp < M.SLOW_MS
        local near1 = d2 < M.SPAWN_RANGE_M * M.SPAWN_RANGE_M
        if slow or near1 then
          local o = { vid = id, x = c.x, y = c.y, dx = dir.x, dy = dir.y,
            len = world.vehLength(veh) or 4.6, width = world.vehWidth(veh) or 1.9, speed = sp, player = isPlayer }
          if slow then list[#list + 1] = o end
          if near1 then near[#near + 1] = o end
        end
      end
    end
  end
  M.list, M.near = list, near
  return list
end

local function clearObstacleBlocks(ms)
  local keep = {}
  for _, b in ipairs(ms.blocks) do if not b.obstacle then keep[#keep + 1] = b end end
  ms.blocks = keep
end

-- Rebuild the obstacle blocks on every carriageway of the model W (mic: cwId -> micro state) from M.list.
-- footprint(cw, x, y, dx, dy, len, width) -> lanes, s0, s1 (real.footprintLanes).
function M.applyBlocks(mic, footprint)
  local n = 0
  for _, ms in pairs(mic or {}) do
    clearObstacleBlocks(ms)
    local cw = ms.cw
    for _, o in ipairs(M.list) do
      -- within the loaded stretch, and on this carriageway's lanes (a walker or a car on the other carriageway or a
      -- side road covers none of them)
      local s, lat = geo.project(cw.line, o.x, o.y)
      local nl = s and cw.cells.lanes[math.max(1, math.min(cw.cells.n, math.floor(s / cw.cells.len) + 1))]
      if s and s > 1 and s < cw.line.length - 1 and nl and math.abs(lat) < nl * config.v.laneWidth_m / 2 + 8 then
        local lanes, s0, s1 = footprint(cw, o.x, o.y, o.dx, o.dy, o.len, o.width, s)
        for _, lane in ipairs(lanes or {}) do
          ms.blocks[#ms.blocks + 1] = { lane = lane, s0 = s0 - 1, s1 = s1 + 1, obstacle = o.vid }
          n = n + 1
        end
      end
    end
  end
  M.stats.blocks = n
  return n
end

-- Would a stand-in set down at (x, y, heading dx, dy, len, width) land on one of them (not the player: real.blockedAt
-- checks him with his own rule)? blockedBy(x, y, dx, dy, len, width, spacing, ox, oy, odx, ody, olen, owidth) is
-- real.blockedByPlayer, the same clearance. Returns the vid or nil.
function M.blockedAt(x, y, dx, dy, len, width, spacing, blockedBy)
  for _, set in ipairs({ M.list, M.near }) do
    for _, o in ipairs(set) do
      if not o.player and blockedBy(x, y, dx, dy, len, width, spacing, o.x, o.y, o.dx, o.dy, o.len, o.width) then
        M.stats.refused = M.stats.refused + 1
        return o.vid
      end
    end
  end
  return nil
end

function M.reset() M.list, M.near = {}, {} end

return M
