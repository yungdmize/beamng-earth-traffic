-- hwTraffic impostors: everything beyond the puppets, out to 10 km: micro cars without a mesh and the macro cells
-- outside the micro windows, drawn as cheap shapes (day: small boxes near, dots far; night: head and tail lights).
-- v1 draws with the debug drawer under a count cap and a time cap (probe P7 measures what it costs); instanced
-- meshes come later. Macro cells are turned into evenly spread pseudo-cars that move at the cell's speed, so a jam
-- 5 km away reads as a dense, slow string of lights.
local config = require('hwTraffic/config')
local world = require('hwTraffic/world')
local geo = require('hwTraffic/geo')
local micro = require('hwTraffic/micro')
local lanefix = require('hwTraffic/lanefix')
local ground = require('hwTraffic/ground')
local shapes = require('hwTraffic/shapes')
local paints = require('hwTraffic/paints')
local fade = require('hwTraffic/fade')

local M = {}

M.stats = { drawn = 0, cells = 0, ms = 0, capped = false, softCap = nil }
M.TIME_CAP_MS = 0.6
-- View culling (owner 2026-12-03, after the I-405 drive: only a third of the LOD 2 cars drawn were on screen, and
-- the draw-time cap held the count, so the range pulled in to ~600 m). Off-screen LOD 2 cars are not drawn and do
-- not count against the cap: the range reaches out further for the same time. They are drawn afresh every frame,
-- so turning the camera costs nothing. Within VIEW_ALL_M all are drawn (mirrors, a quick glance back).
M.VIEW_ALL_M = 400
M.VIEW_MARGIN = 0.15   -- on the cosine of the half view angle: the screen's edges and a little more
-- The time cap used to cut drawing off part way through each frame, so a different number of impostors was drawn
-- every frame (they flashed). Now it only adjusts a count cap slowly: down after 0.5 s over the time cap, up after
-- 2 s well under it. The same impostors are drawn from frame to frame.
local over, under = 0, 0
-- Pseudo-car phase per macro cell, advanced by the cell's speed each frame. v1 used t x speed, so any change of the
-- cell speed moved every pseudo-car by up to hundreds of metres at once (flashing).
M.phase = setmetatable({}, { __mode = 'k' })

local GOLD = 0.6180339887

-- Day look (config.t.impostorShapes): each impostor is a box in its car's paint colour and size (shapes.lua
-- variant); under impostorCabin_m a second, narrower box on top gives the cabin (a pickup or a sedan reads as such
-- from a few hundred metres). Macro pseudo-cars get a variant and a paint from a hash of their cell and index, so
-- they keep the same look from frame to frame. `cur` is set before each draw() call.
local cur = { vr = nil, col = nil, alpha = 1, prof = nil }
local TRAILER = { 0.82, 0.82, 0.82 }
local BODY_SHARE = { 0.40, 0.30, 0.12, 0.10, 0.08 }   -- sedan-like, SUV, pickup, van, truck (macro pseudo-cars)

-- semis off (config.t.semis, owner 2026-12-04): no far truck either (#91: "semi trucks load in as far away box LOD
-- models still"); the truck share goes to the cars, the other bodies keep their proportions
local function pseudoLook(i, k)
  local nBody = config.t.semis and #BODY_SHARE or #BODY_SHARE - 1
  local total = 0
  for b = 1, nBody do total = total + BODY_SHARE[b] end
  local h = ((i * 0.7548776662 + k * GOLD) % 1) * total
  local acc, body = 0, 1
  for b = 1, nBody do acc = acc + BODY_SHARE[b]; if h < acc then body = b; break end end
  local h2 = ((i * 0.5698402910 + k * 0.7548776662) % 1)
  return shapes.pick(body, h2), paints.rgb(paints.pick((i * 0.4142135624 + k * 0.3247179572) % 1))
end
M.pseudoLook = pseudoLook

-- scratch colours (world.draw* copies them into the engine at once): no table per impostor per frame
local COL, CAB, FAR = { 0, 0, 0, 1 }, { 0, 0, 0, 1 }, { 0, 0, 0, 1 }

-- 0.8.2 (owner: "distant cars black or solid colours and way too obvious", "snap in and out of existence"). The
-- debug drawer draws unlit, unfogged shapes, so a far car was a flat dark block, and past 1.5 km a grey ball that
-- grew with distance (15 m across at 5 km). Now:
--   * the paint fades toward the haze colour with distance (HAZE, HAZE_START_M .. HAZE_FULL_M, at most HAZE_MAX),
--     cabins are only a little darker than the body;
--   * past 1.5 km a car is still a car-sized box in its hazed paint, grown only slowly (FAR_GROW_M) so it stays a
--     few pixels; night lights are about 2 px (NIGHT_SIZE);
--   * a car is scaled in and out instead of popping: over the last EDGE_FADE of the range, at the ends of its
--     macro cell (pseudo-cars wrap round inside their 200 m cell) and as a cell's count goes up or down.
M.HAZE = { 0.66, 0.71, 0.78 }
M.HAZE_START_M, M.HAZE_FULL_M, M.HAZE_MAX = 250, 6000, 0.8
M.FAR_GROW_M = 2500
M.NIGHT_SIZE = 0.0007
M.EDGE_FADE = 0.12
M.CELL_FADE = 0.12
-- 0.9.3 (owner: "the far off block cars need to have more muted colors, they are way too vivid"): the debug drawer
-- is unlit, so a paint drawn as it is looks brighter than any lit car; SAT of its saturation is kept, and the haze
-- starts nearer (HAZE_START_M 250 -> 120)
M.SAT = 0.45
M.HAZE_START_M = 120
local function hazed(dst, p, d, dark)
  local h = math.max(0, math.min(M.HAZE_MAX, (d - M.HAZE_START_M) / (M.HAZE_FULL_M - M.HAZE_START_M) * M.HAZE_MAX))
  local hz = M.HAZE
  local L = (p[1] * 0.3 + p[2] * 0.59 + p[3] * 0.11)
  local k = M.SAT
  dst[1] = (L + (p[1] - L) * k) * dark * (1 - h) + hz[1] * h
  dst[2] = (L + (p[2] - L) * k) * dark * (1 - h) + hz[2] * h
  dst[3] = (L + (p[3] - L) * k) * dark * (1 - h) + hz[3] * h
  dst[4] = 1
  return dst
end
M.hazed = hazed
local NIGHT_TOWARDS, NIGHT_AWAY, DAY_GREY = { 1, 0.96, 0.85, 1 }, { 1, 0.08, 0.04, 1 }, { 0.32, 0.33, 0.36, 1 }

-- a colour at the fade's alpha (LOD 1 <-> LOD 2 cross-fade, fade.lua): the shared constant when fully drawn
local FADED = { 0, 0, 0, 1 }
local function faded(c)
  local a = cur.alpha or 1
  if a >= 1 then return c end
  FADED[1], FADED[2], FADED[3], FADED[4] = c[1], c[2], c[3], (c[4] or 1) * a
  return FADED
end
M.faded = faded

local function dayCar(x, y, z, dx, dy, d, len, width, fallback, sc)
  local vr = cur.vr
  local A = cur.alpha or 1
  if not (config.t.impostorShapes and vr) then
    world.drawBox(x, y, z, dx, dy, len * sc, width * sc, 1.5 * sc, faded(hazed(COL, fallback, d, 1)))
    return 1
  end
  local p = vr.body == 5 and TRAILER or (cur.col or fallback)
  local col = hazed(COL, p, d, 0.95)
  col[4] = A
  -- the outline of the car's own model when LOD 1 was made from it (meshlod.profile): roof height, bonnet line,
  -- cabin length and place; else the lookalike variant's numbers
  local pr = cur.prof
  local hgt = (pr and pr.height or vr.height) * sc
  if d < (config.v.impostorCabin_m or 700) and vr.body ~= 5 and sc > 0.6 then
    len, width = len * sc, width * sc
    local h1 = pr and pr.belt and math.max(0.3 * sc, math.min(pr.belt * sc, hgt - 0.3 * sc))
      or math.min(hgt * 0.62, hgt - 0.35 * sc)
    world.drawBox(x, y, z + 0.15 * sc, dx, dy, len, width, h1 - 0.15 * sc, col)
    local cabLen = (vr.body == 2 or vr.body == 4) and len * 0.72 or len * 0.48
    local shift = vr.body == 3 and len * 0.08 or (vr.body == 2 or vr.body == 4) and -len * 0.08 or -len * 0.04
    if pr and pr.cabLen and pr.len and pr.len > 0 then
      cabLen, shift = len * pr.cabLen / pr.len, len * (pr.cabShift or 0) / pr.len
    end
    local cab = hazed(CAB, p, d, 0.72)
    cab[4] = A
    world.drawBox(x + dx * shift, y + dy * shift, z + h1, dx, dy, cabLen, width * 0.86, hgt - h1, cab)
    return 2
  end
  world.drawBox(x, y, z, dx, dy, len * sc, width * sc, hgt, col)
  return 1
end

local function colorFor(night, towards)
  if night then
    if towards then return NIGHT_TOWARDS end
    return NIGHT_AWAY
  end
  return DAY_GREY
end

-- W = model, cam, playerCw, night, puppetSet
function M.update(W, cam, playerCw, night, puppetSet, t)
  local v = config.v
  -- freeze: the pseudo-cars of the macro cells stop moving (drawing still happens every frame)
  if config.t.freezeImpostors then t = M.frozenT or t else M.frozenT = t end
  local cap = config.impostorBudget()
  if M.stats.softCap then cap = math.min(cap, M.stats.softCap) end
  -- the range adapts to the count (0.6): the slider is the farthest LOD 2 may go; in heavy traffic the cap fills
  -- close by and the range pulls in, in light traffic it reaches out to the max (Aidan: rural 10 km, city a few).
  -- On slow frames the max itself shrinks with config.rangeScale() (the near-player density cap is gone).
  local maxRange = (night and v.impostorRangeNight_m or v.impostorRangeDay_m) * config.rangeScale()
  local range = maxRange
  if config.t.adaptiveRange then range = math.min(maxRange, M.effRange or maxRange) end
  local t0 = world.now()
  local drawn, cells = 0, 0
  local dtPhase = math.max(0, math.min(1, t - (M.lastT or t)))
  M.lastT = t
  local function budgetLeft() return drawn < cap end
  local fadeFrom = range * (1 - M.EDGE_FADE)
  local inView, culled = 0, 0
  -- the view cone in plan view; none when the camera looks steeply up or down (or view culling is off)
  local hf = math.sqrt((cam.fx or 0) ^ 2 + (cam.fy or 0) ^ 2)
  local cull = config.t.viewCull ~= false and hf > 0.3
  local fxh, fyh = cull and cam.fx / hf or 0, cull and cam.fy / hf or 0
  local cosEdge = (cam.cosHalfFov or 0.5) - M.VIEW_MARGIN
  -- pad: half the size of what is tested (a macro cell) in metres
  local function visible(x, y, d, pad)
    if not cull or d < M.VIEW_ALL_M then return true end
    return ((x - cam.x) * fxh + (y - cam.y) * fyh) / d > cosEdge - (pad or 0) / d
  end
  local maxD = 0
  -- (our build) visual mode: the near cut (M.minD) on the player's carriageway only (M.minCw), set per carriageway
  local minOn = false
  local function draw(x, y, z, dx, dy, d, len, width, sc)
    sc = sc or 1
    if d > fadeFrom then sc = sc * math.max(0, (range - d) / (range - fadeFrom)) end
    -- (our build) visual mode (main.visualMinD): nothing nearer than minD, faded in over fadeD past it
    if minOn then
      if d < M.minD then return end
      local fd = M.fadeD or 0
      if fd > 0 and d < M.minD + fd then sc = sc * (d - M.minD) / fd end
    end
    if sc < 0.05 then return end
    if not visible(x, y, d) then culled = culled + 1; return end
    inView = inView + 1
    if d > maxD then maxD = d end                  -- the farthest car drawn (harness: cars past the loaded ground)
    local towards = (dx * (cam.x - x) + dy * (cam.y - y)) > 0
    if night then
      local c = faded(colorFor(true, towards))
      local size = math.max(0.12, d * M.NIGHT_SIZE) * sc
      local rx, ry = dy * 0.75, -dx * 0.75
      world.drawSphere(x + rx, y + ry, z + 0.7, size, c)
      world.drawSphere(x - rx, y - ry, z + 0.7, size, c)
    elseif d < 1500 then
      dayCar(x, y, z, dx, dy, d, len, width, colorFor(false), sc)
    else
      -- far: one car-sized box in the hazed paint, a little larger with distance so it stays a few pixels
      local g = math.max(1, d / M.FAR_GROW_M) * sc
      local vr = cur.vr
      local p = (vr and vr.body == 5) and TRAILER or cur.col or DAY_GREY
      world.drawBox(x, y, z, dx, dy, len * g, width * g, ((vr and vr.height) or 1.5) * g, faded(hazed(FAR, p, d, 0.95)))
    end
    drawn = drawn + 1
  end
  -- 1) micro cars without a puppet (beyond the puppet range or over the puppet budget), and those crossing between
  -- LOD 1 and LOD 2 (fade.lua): fading in for fade_s after leaving LOD 1, out for fade_s after joining it
  local nowR = world.now()
  local fadeT = fade.on() and fade.duration() or 0
  local nearbuild = package.loaded['hwTraffic/nearbuild']
  for _, id in ipairs(W.cor.order) do
    minOn = M.minD ~= nil and (M.minCw == nil or id == M.minCw)
    local ms = W.mic[id]
    for _, c in ipairs(ms.cars) do
      local inSet = puppetSet and puppetSet[c]
      local a = 1
      if inSet then
        a = (fadeT > 0 and c.lod1At) and (1 - (nowR - c.lod1At) / fadeT) or 0
      elseif fadeT > 0 and c.lod2At then
        a = math.min(1, (nowR - c.lod2At) / fadeT)
      end
      -- (our build) visual mode, the player's side: the window's few model cars are not drawn, the macro density is (2)
      if a > 0 and not minOn and not c.pinned and not c.gaveWay and c.tier ~= 'real' and c.tier ~= 'player' and (inSet or c.tier == 'micro') then
        if not budgetLeft() then break end
        local x, y, z, dx, dy = micro.pose(ms, c, W.alpha)
        local d = math.sqrt((x - cam.x) ^ 2 + (y - cam.y) ^ 2)
        -- on a stretch BeamNG.Earth did not build (main.lua, lanefix.unbuilt): far lights only, faded out towards the
        -- camera over unbuiltFade_m and gone inside unbuiltNear_m
        if c.unbuilt then
          a = a * math.max(0, math.min(1, (d - config.v.unbuiltNear_m) / config.v.unbuiltFade_m))
        end
        cur.vr, cur.col, cur.alpha = c.variant, c.color, a
        local l1 = nearbuild and c.near and nearbuild.lod1[c.near.config]
        cur.prof = l1 and l1.prof or nil
        local zg = d > 30 and d < range and ground.zShown(ms.cw, c.s - c.len / 2, z)
        if zg and a > 0 then draw(x, y, zg + (c.zr or 0), dx, dy, d, c.len, c.width or 1.9) end
      end
    end
  end
  cur.alpha, cur.prof = 1, nil
  -- 2) macro cells outside the windows, nearest first would be best; v1 walks outward from the camera's cell
  for _, id in ipairs(W.cor.order) do
    minOn = M.minD ~= nil and (M.minCw == nil or id == M.minCw)
    local cw, st, ms = W.cor.cways[id], W.mac[id], W.mic[id]
    local line, c = cw.line, cw.cells
    local sCam = geo.project(line, cam.x, cam.y)
    if sCam then
      local i0 = math.max(1, math.min(c.n, math.floor(sCam / c.len) + 1))
      for step = 0, c.n do
        if not budgetLeft() then M.stats.capped = true; break end
        local any = false
        for _, i in ipairs({ i0 + step, i0 - step }) do
          -- (our build) visual mode, the player's side: window cells drawn too, at the density of the macro cell just past
          -- the window on that side (the window's own model cars give way to the game's and leave a gap past the edge)
          local inWin = ms.wa and i >= ms.wa and i <= ms.wb
          if i >= 1 and i <= c.n and (step > 0 or i == i0) and (not inWin or minOn) then
            local j = i
            if inWin then j = (i >= i0) and math.min(c.n, ms.wb + 1) or math.max(1, ms.wa - 1) end
            local sMid = (i - 0.5) * c.len
            local cx, cy = geo.sample(line, sMid, 0)
            local dc = math.sqrt((cx - cam.x) ^ 2 + (cy - cam.y) ^ 2)
            if dc < range + c.len and not visible(cx, cy, dc, c.len) then
              any = true                     -- off screen: skipped, the walk outward goes on
            elseif dc < range + c.len then
              any = true
              cells = cells + 1
              local lanes = c.lanes[i]
              -- a fixed per-cell offset instead of rounding: a quiet road (under half a car per cell) still shows
              -- its cars instead of none, and the count stays steady from frame to frame
              local nf = st.k[j] * c.len + (i * GOLD) % 1
              local n = math.floor(nf) + 1     -- the last one is scaled by the fraction: it grows in, not pops
              local vC = st.v[j] or 0
              local ph = M.phase[st]
              if not ph then ph = {}; M.phase[st] = ph end
              ph[i] = ((ph[i] or 0) + dtPhase * vC / c.len) % 1
              for k = 1, n do
                if not budgetLeft() then break end
                local lane = (k - 1) % lanes
                local frac = ((k * GOLD) + ph[i]) % 1
                -- scale: in and out at the cell's ends (a pseudo-car wraps round in its cell), and the count's fraction
                local sc = math.min(1, frac / M.CELL_FADE, (1 - frac) / M.CELL_FADE)
                if k == n then sc = sc * (nf - math.floor(nf)) end
                local s = (i - 1) * c.len + frac * c.len
                local x, y, z, dx, dy = geo.sample(line, s, lanefix.map(cw, s, micro.laneLat(cw, lane, s)))
                local d = math.sqrt((x - cam.x) ^ 2 + (y - cam.y) ^ 2)
                cur.vr, cur.col = pseudoLook(i, k)
                local zg = d < range and d > 30 and ground.zShown(cw, s, z)     -- none past the loaded ground
                if zg then draw(x, y, zg, dx, dy, d, cur.vr.len, cur.vr.width, sc) end
              end
            end
          end
        end
        if not any and step > 2 then
          -- both directions out of range: done with this carriageway
          local sA, sB = (i0 + step - 1) * c.len, (i0 - step) * c.len
          local ax, ay = geo.sample(line, math.min(sA, line.length), 0)
          local bx, by = geo.sample(line, math.max(sB, 0), 0)
          local far = range + c.len
          if math.sqrt((ax - cam.x) ^ 2 + (ay - cam.y) ^ 2) > far and math.sqrt((bx - cam.x) ^ 2 + (by - cam.y) ^ 2) > far then break end
        end
      end
    end
  end
  M.stats.drawn, M.stats.cells, M.stats.ms = drawn, cells, (world.now() - t0) * 1000
  M.stats.inView, M.stats.culled, M.stats.maxD = inView, culled, maxD
  M.stats.capped = drawn >= cap
  if config.t.adaptiveRange then
    if drawn >= cap then M.effRange = math.max(v.impostorNear_m + 200, range * 0.97)
    elseif drawn < cap * 0.85 then M.effRange = math.min(maxRange, range * 1.02 + 10) end
  end
  M.stats.range, M.stats.maxRange = range, maxRange
  -- slow count cap from the time cap (see above)
  local hard = config.impostorBudget()
  if M.stats.ms > M.TIME_CAP_MS then over, under = over + 1, 0 else over = 0 end
  if M.stats.ms < 0.6 * M.TIME_CAP_MS then under = under + 1 end
  if over >= 30 then M.stats.softCap = math.max(100, math.floor(drawn * 0.85)); over = 0 end
  if under >= 120 and M.stats.softCap then
    M.stats.softCap = math.floor(M.stats.softCap * 1.1) + 10
    if M.stats.softCap >= hard then M.stats.softCap = nil end
    under = 0
  end
end

return M
