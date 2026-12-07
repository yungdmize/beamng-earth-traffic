-- hwTraffic tdscompat: running beside "Traffic driver styles" (yungdmize/Traffic-Improvements-Test, extension
-- trafficDriverStyles), a mod that drives the game's own traffic (2026-12-06, compatibility review step 1).
--
-- Where the two meet:
--   * it wraps gameplay_traffic.forceTeleport and holds back any car the player can "see": within 350 m and +-70 deg
--     of the camera, or always within 80 m of the camera / 60 m of the player's car. worldtraffic.unpark switches a
--     parked game car on and asks the game to move it: held, the car came back where we parked it (on our highway,
--     maybe in view) and was parked again. So a parked car goes back only from a spot their test calls unseen too
--     (M.unparkHidden), and a car that did not move is asked again while its spot stays hidden (worldtraffic).
--   * its "mod cars in traffic" (off by default) puts full mod cars into the game's traffic list. Our takeover takes
--     every listed car: those are left to it (M.isTheirModCar), and over the budget they are the last we park.
--   * reckless drivers get a flag (_tdsRunYellow) in their vehicle Lua that reads yellow lights as green; it stays
--     when the car leaves the game's list, so a car we take gets it cleared (M.CLEAR_CMD, real.lua ensureVE).
-- Everything here does nothing without that mod. Its API (getModCars) is read through pcall.
local diag = require('hwTraffic/diag')
local config = require('hwTraffic/config')

local M = {}

M.UNPARK_FAR_M = 400    -- farther than this from the camera: unseen to them whatever the direction (they use 350)
M.UNPARK_NEAR_M = 100   -- nearer than this: always seen to them (they use 80 m from the camera, 60 m from the car)
M.UNPARK_COS = 0.25     -- off the camera's forward by more than ~75 deg: outside their +-70 deg cone
M.CLEAR_CMD = 'if rawget(_G, "_tdsRunYellow") ~= nil then rawset(_G, "_tdsRunYellow", nil) end'

M.logged = false

local function ext() return rawget(_G, 'trafficDriverStyles') end

function M.loaded() return ext() ~= nil end

-- Their mod cars now: { [vid] = entry } or nil.
function M.modCarIds()
  local e = ext()
  if not (e and type(e.getModCars) == 'function') then return nil end
  local ok, mc = pcall(e.getModCars)
  if ok and type(mc) == 'table' and type(mc.ids) == 'table' then return mc.ids end
  return nil
end

function M.isTheirModCar(id)
  local ids = M.modCarIds()
  return ids ~= nil and id ~= nil and ids[id] ~= nil
end

-- Pure: is a car at (x, y, z) out of sight enough to be handed back to the game's traffic? cam = world.camera().
-- Stricter than their test (no occlusion here, so only distance and direction count).
function M.unparkHidden(cam, x, y, z)
  if not cam then return true end
  local dx, dy, dz = x - cam.x, y - cam.y, z - (cam.z or 0)
  local d = math.sqrt(dx * dx + dy * dy + dz * dz)
  if d > M.UNPARK_FAR_M then return true end
  if d < M.UNPARK_NEAR_M then return false end
  return (dx * cam.fx + dy * cam.fy + dz * (cam.fz or 0)) / d < M.UNPARK_COS
end

-- ------------------------------------------------------------------ their drivers in our traffic (their API.md, v1)
-- With their mod on, our model cars get their drivers (calm / normal / reckless): desired speed, time gap, MOBIL
-- politeness and keep-right from their api.model, on top of our own spread; our soft bodies get their in-car helpers
-- (stop line and yellow, no backing up into the car behind or turning round on a fast road, turn lanes) and the
-- driver's aggression. They never drive our cars: speed, route, lane changes and respawns stay ours.
-- Without their mod, or with it switched off, nothing changes (and the model's own RNG draws are never touched: their
-- driver comes from an RNG of its own, seeded by the car's id).
M.API_VERSION = 1
M.MIN_T_S = 0.6           -- (cars.lua's floor: no model car tailgates closer than this)
M.stats = { styled = 0, equipped = 0, unequipped = 0 }

-- Where the API lives: the add-on (trafficDriverStyles), else the same styles built into BeamNG.Earth
-- (beamngEarth_trafficstyles, Earth's trafficStyles setting; its equip has the stop line and yellow only)
local function apiHost()
  local e = ext()
  if e and type(e.api) == 'table' then return e end
  local b = rawget(_G, 'beamngEarth_trafficstyles')
  if type(b) == 'table' and type(b.api) == 'table' then return b end
  return nil
end
M.apiHost = apiHost

-- Their API when their mod is on (nil otherwise)
function M.api()
  local e = apiHost()
  local a = e and e.api
  if type(a) ~= 'table' or (tonumber(a.version) or 0) < M.API_VERSION then return nil end
  if type(a.enabled) == 'function' then
    local ok, on = pcall(a.enabled)
    if not (ok and on) then return nil end
  end
  return a
end

-- A new (non-truck) model car c gets one of their drivers (cars.styler). -> true when it did
function M.styleCar(c)
  local a = M.api()
  if not (a and type(a.driver) == 'function' and type(a.model) == 'function') or c.truck then return false end
  local cars = require('hwTraffic/cars')
  local okD, d = pcall(a.driver, cars.rng((c.id or 0) * 7919 + 17), nil)
  if not (okD and type(d) == 'table') then return false end
  local okM, m = pcall(a.model, d)
  if not (okM and type(m) == 'table') then return false end
  local v = config.v
  -- (our build) their v0f is a share of the limit; micro.desiredV multiplies by overPosted, so it comes off here
  if tonumber(m.v0f) then c.v0f = m.v0f / v.overPosted * (v.v0_ms / 30) end
  if tonumber(m.T) and c.T then c.T = math.max(M.MIN_T_S, c.T * m.T) end
  c.politeness, c.keepRight = tonumber(m.politeness), tonumber(m.keepRight)
  c.tds = { style = d.style, aggression = tonumber(d.aggression), d = d }
  M.stats.styled = M.stats.styled + 1
  return true
end

-- The game AI's aggression for a car's soft body: its driver's, else nil (config.v.aiAggression then)
function M.aggression(car)
  return car and car.tds and car.tds.aggression or nil
end

-- Their helpers into a soft body bound to model car `car` (real.bind), and out again (real.park / release)
function M.equip(vid, car)
  local a = M.api()
  if not (a and type(a.equip) == 'function' and vid) then return false end
  local ok, done = pcall(a.equip, vid, car and car.tds and car.tds.d or nil)
  if ok and done then M.stats.equipped = M.stats.equipped + 1 return true end
  return false
end

function M.unequip(vid)
  local e = apiHost()
  local a = e and e.api
  if not (type(a) == 'table' and type(a.unequip) == 'function' and vid) then return false end
  local ok, done = pcall(a.unequip, vid)
  if ok and done then M.stats.unequipped = M.stats.unequipped + 1 return true end
  return false
end

-- Called every frame (main.lua): a log line once when their mod is there.
function M.update()
  local cars = require('hwTraffic/cars')
  cars.styler = M.api() and M.styleCar or nil
  local on = M.loaded()
  if on and not M.logged then
    M.logged = true
    diag.log('I', 'compat', 'Traffic driver styles is loaded: its mod cars are left to it, parked game cars go back '
      .. 'only out of sight')
    diag.event('otherMod', { name = 'trafficDriverStyles' })
  elseif not on then
    M.logged = false
  end
end

-- (our build) their "Labels over the cars" on: our model cars and soft bodies get the same kind of label (their colours),
-- "style  wanted / limit  (speed)  hw", within LABEL_M of the camera, so our drivers can be told apart from theirs
M.LABEL_M = 180
M.COLORS = { calm = { 0.45, 0.85, 1 }, normal = { 0.6, 1, 0.5 }, reckless = { 1, 0.4, 0.3 } }
function M.labelsOn()
  local e = ext()
  if not (e and type(e.getSettings) == 'function') then return false end
  local ok, st = pcall(e.getSettings)
  return ok and type(st) == 'table' and st.on ~= false and st.labels == true
end
function M.labelText(car, wantKmh, limitKmh, vKmh)
  return string.format('%s  %d / %d  (%d km/h)  hw', car.tds and car.tds.style or 'hw', math.floor(wantKmh + 0.5),
    math.floor(limitKmh + 0.5), math.floor(vKmh + 0.5))
end
function M.drawLabels(S, cam)
  local dd = rawget(_G, 'debugDrawer')
  if not (dd and S and S.W and cam and cam.x) or not M.labelsOn() then return 0 end
  local micro = require('hwTraffic/micro')
  local world = require('hwTraffic/world')
  local r2, n = M.LABEL_M * M.LABEL_M, 0
  for _, id in ipairs(S.W.cor.order) do
    local ms = S.W.mic[id]
    for _, c in ipairs(ms.cars) do
      if not c.pinned and (c.tier == 'real' or (S.puppetSet and S.puppetSet[c])) then
        local x, y, z, v = nil, nil, nil, c.v or 0
        if c.tier == 'real' and c.vid then
          local o = world.getObj(c.vid)
          if o then
            local p, vel = o:getPosition(), o:getVelocity()
            x, y, z, v = p.x, p.y, p.z, math.sqrt(vel.x * vel.x + vel.y * vel.y)
          end
        else
          x, y, z = micro.pose(ms, c, S.W.alpha)
          z = c.zDraw or z
        end
        if x and (x - cam.x) ^ 2 + (y - cam.y) ^ 2 < r2 then
          local col = M.COLORS[c.tds and c.tds.style] or { 0.85, 0.85, 0.85 }
          local text = M.labelText(c, micro.desiredV(ms.cw, c.s, c.v0f) * 3.6, micro.postedAt(ms.cw, c.s) * 3.6, v * 3.6)
          pcall(dd.drawTextAdvanced, dd, vec3(x, y, z + 2.2), String(text), ColorF(col[1], col[2], col[3], 1), true, false,
            ColorI(0, 0, 0, 170))
          n = n + 1
        end
      end
    end
  end
  return n
end

return M
