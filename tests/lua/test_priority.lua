-- Hard rule (owner 2026-12-04): the player must NEVER touch a model car. The physics cap is never exceeded; instead
-- every soft body has a priority (how soon the player can reach it) and the one with the lowest priority is reused
-- for the model car the player is about to reach, whatever it is: a car beside or behind him, one only just swapped
-- in, a wreck. In-game contact-i405 on 0.9.3 (5 physics cars): 8 model cars driven into, every one in the bubble,
-- reach 0, all 5 soft bodies held by the "never evict" rules (bubble, young, wreck).
local config = require('hwTraffic/config')
local corridor = require('hwTraffic/corridor')
local model = require('hwTraffic/model')
local micro = require('hwTraffic/micro')
local cars = require('hwTraffic/cars')
local tiers = require('hwTraffic/tiers')

local S = {}

local function world()
  cars.resetIds()
  config.v.cell_m = 200
  local cw = T.straightCorridor(6000, 3, {}, { demand = { aadt = 1000 } })
  local cor = corridor.new('test', 'test')
  corridor.add(cor, cw)
  return model.new(cor, { hour = 3, seed = 5 })
end

local function place(ms, c, s, lane, v)
  local lat = micro.laneLat(ms.cw, lane, s)
  c.s, c.sPrev, c.v, c.lane, c.lat, c.latPrev, c.len, c.width, c.cwId = s, s, v or 0, lane, lat, lat, 4.6, 1.9, 'test'
  c.wx, c.wy = s - 2.3, lat
end

local function frame(Tt, W, player, s, vPlayer, now, freeSlots, slotCap, offRoad, extra)
  local ms = W.mic.test
  micro.pin(ms, player, s, micro.laneLat(ms.cw, 1, s), vPlayer, 0)
  player.offRoad = offRoad
  local ctx = { now = now, cam = { x = s, y = 0, z = 2, fx = 1, fy = 0, fz = 0, cosHalfFov = 0.5 },
    player = { car = player, cw = 'test', x = s - 2.3, y = micro.laneLat(ms.cw, 1, s), dx = 1, dy = 0, onCorridor = true,
      vs = vPlayer, vl = 0, wvx = vPlayer, wvy = 0, z = 0 },
    lists = W.mic, freeSlots = freeSlots or 0, slotCap = slotCap,
    posOf = function(c) return micro.pose(ms, c, 1) end }
  for k, val in pairs(extra or {}) do ctx[k] = val end
  return tiers.update(Tt, ctx)
end

local function setup(vPlayer)
  local saved = config.v.realSlots
  config.v.realSlots = 5
  local W = world()
  local ms = W.mic.test
  ms.cars = {}
  local player = cars.newPinned('player')
  micro.addPinned(ms, player)
  local Tt = tiers.new()
  local now = 100
  -- five soft bodies: a wreck just behind in the player's lane, two cars beside / just behind him swapped in a
  -- second ago (bubble, young), two stopped cars a little further back: all five in the bubble behind him
  local real = {}
  local spots = { { 1985, 1, 0, 'wreck' }, { 1992, 0, 0 }, { 1990, 2, 0 }, { 1983, 0, 0 }, { 1982, 2, 0 } }
  for k, sp in ipairs(spots) do
    local c = cars.newPinned('real')
    place(ms, c, sp[1], sp[2], sp[3])
    micro.addPinned(ms, c)
    tiers.onPromoted(Tt, c, now - (k <= 3 and 1 or 30))
    if sp[4] == 'wreck' then c.wrecked = 1 end
    real[k] = c
  end
  -- the model car he is about to hit: stopped in his lane 30 m ahead
  local x = cars.newCar(ms.r, false)
  place(ms, x, 2030, 1, 0)
  x.tier = 'near'
  ms.cars[#ms.cars + 1] = x
  return W, Tt, player, real, x, now, function() config.v.realSlots = saved end
end

function S.lowest_priority_soft_body_is_reused_for_the_car_about_to_be_hit()
  local W, Tt, player, real, x, now, restore = setup(20)
  -- first frame: no free slot. The car ahead must be real; a soft body has to go
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  T.ok(x.bubble, 'the car ahead is in the bubble')
  T.ok(#Tt.demote >= 1, 'a soft body is given up for it (0.9.3: none, all held)')
  local gone = Tt.demote[1]
  -- it is the one with the lowest priority: the largest world reach (time to box contact) of the five
  local ms = W.mic.test
  local wctx0 = { now = now + 1e-6, player = { car = player, x = 2000 - 2.3, y = micro.laneLat(ms.cw, 1, 2000), dx = 1,
    dy = 0, wvx = 20, wvy = 0 }, posOf = function(c) return micro.pose(ms, c, 1) end }
  if gone then
    local rg = tiers.worldReach(gone, wctx0)
    for _, c in ipairs(real) do
      if c ~= gone then
        local rc = tiers.worldReach(c, wctx0)
        T.ok(rg >= rc - 1e-9, string.format('lowest priority given up: %.2f vs kept %.2f', rg, rc))
      end
    end
    tiers.onDemoted(Tt, gone, now)
  end
  -- next frame the slot is free and the car ahead takes it; the cap is never exceeded
  frame(Tt, W, player, 2000.5, 20, now + 0.02, 1, 5)
  local promoted = false
  for _, c in ipairs(Tt.promote) do if c == x then promoted = true end end
  T.ok(promoted, 'the car about to be hit is promoted')
  T.ok(#Tt.promote <= 1, 'no more promotions than free slots: ' .. #Tt.promote)
  restore()
end

-- the cap: with no free slot, nothing is promoted in the same frame (the slot comes free only when the demotion lands)
-- (a guard: also true on 0.9.3)
function S.cap_is_never_exceeded()
  local W, Tt, player, _, _, now, restore = setup(20)
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  T.eq(#Tt.promote, 0, 'no promotion without a free slot')
  restore()
end

-- a soft body the player is closer to reaching than the new car keeps its slot: priority, not age or flags
function S.soft_body_nearer_to_the_player_is_kept()
  local W, Tt, player, real, x, now, restore = setup(20)
  -- move every soft body ahead of the car, all in the player's lane or the next, nearer than it
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 2008 + k * 3, (k % 3), 0) end
  place(ms, x, 2060, 1, 0)
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  for _, c in ipairs(Tt.demote) do
    T.ok(c.reachT >= x.reachT, string.format('only a soft body farther in reach than the car goes (%.2f < %.2f)',
      c.reachT or -1, x.reachT or -1))
  end
  restore()
end

-- world-space reach: touching = 0, closing = distance / closing speed, moving apart = never
function S.world_reach()
  local W, _, player, real, x, _, restore = setup(20)
  local ms = W.mic.test
  micro.pin(ms, player, 2000, micro.laneLat(ms.cw, 1, 2000), 20, 0)
  local ctx = { player = { car = player, x = 2000 - 2.3, y = micro.laneLat(ms.cw, 1, 2000), wvx = 20, wvy = 0 },
    posOf = function(c) return micro.pose(ms, c, 1) end }
  place(ms, real[1], 2000, 0, 20)
  local rb = tiers.worldReach(real[1], ctx)
  T.ok(rb > 0.5 and rb < 1.5, 'beside him in the next lane: about a second of steering, got ' .. rb)
  place(ms, real[3], 2004, 1, 20)
  T.eq(tiers.worldReach(real[3], ctx), 0, 'bumper to bumper in his lane: touching')
  local r = tiers.worldReach(x, ctx)
  T.ok(r > 0.5 and r < 2, 'stopped car 30 m ahead at 20 m/s: about 1 s, got ' .. r)
  place(ms, real[2], 1950, 1, 0)
  T.eq(tiers.worldReach(real[2], ctx), math.huge, 'a car behind that he moves away from: never')
  restore()
end

-- Off the lanes (shoulder / beside the road) the lane reach is 'huge' for every car (contrarian review 2026-12-04):
-- the guard still makes the car ahead a must car, a soft body still goes for it, and never the one beside him
function S.off_lanes_must_car_still_gets_a_slot_and_the_touching_car_is_kept()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  place(ms, real[1], 2000, 0, 18)          -- a soft body right beside him
  frame(Tt, W, player, 2000, 20, now, 0, 5, true)
  T.ok(x.bubble, 'the guard makes the car ahead a must car')
  T.ok(#Tt.demote >= 1, 'a soft body is given up for it')
  for _, c in ipairs(Tt.demote) do T.ok(c ~= real[1], 'never the soft body beside him') end
  restore()
end

-- the margin: a soft body he reaches only a little later than the must car keeps its slot (no ping-pong)
function S.margin_keeps_a_soft_body_reached_about_as_soon()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  -- every soft body stopped in lanes 0 / 2 just past the car ahead: reached about as soon as it (within the margin)
  for k, c in ipairs(real) do place(ms, c, 2031 + k * 0.5, k % 2 == 0 and 0 or 2, 0) end
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  for _, c in ipairs(Tt.demote) do
    T.ok(false, string.format('a soft body within the margin was given up (%.2f vs %.2f)', c.reachT or -1, x.reachT or -1))
  end
  restore()
end

-- Contrarian review 2 (2026-12-04) and the contact runs of 0.9.3-test+drive2: the world reach was a 5.6 m circle, so
-- a soft body one lane over beside the player was 'touching' (never given up) while the car he was about to hit in his
-- own lane got no slot; and a car passing metres to the side counted as about to be hit. Now a box test.
local function wctx(px, py, pvx, pvy, pose)
  return { player = { car = { len = 4.6, width = 1.9 }, x = px, y = py, dx = 1, dy = 0, wvx = pvx, wvy = pvy },
    posOf = function() return pose.x, pose.y, 0, pose.dx or 1, pose.dy or 0 end }
end

function S.world_reach_box_next_lane_beside_is_not_touching()
  -- a car beside him, one lane over (3.65 m), same speed, neither steering: not touching
  local c = { len = 4.6, width = 1.9, v = 20 }
  local r = tiers.worldReach(c, wctx(0, 0, 20, 0, { x = 0, y = 3.65 }))
  T.ok(r > 0.5, 'beside in the next lane is not touching (0.9.3+drive2: 0), got ' .. tostring(r))
  T.ok(r < 3, 'but he can steer into it within a few seconds: ' .. tostring(r))
end

function S.world_reach_box_oncoming_passing_to_the_side_is_never()
  -- an oncoming car 7 m to the side (the other carriageway), closing fast: it passes, never meets him
  local c = { len = 4.6, width = 1.9, v = 30 }
  local r = tiers.worldReach(c, wctx(0, 0, 30, 0, { x = 60, y = 7.5, dx = -1, dy = 0 }))
  T.ok(r > 10, 'an oncoming car passing 7.5 m to the side is never reached (0.9.3+drive2: ~1 s), got ' .. tostring(r))
end

function S.world_reach_box_dead_ahead()
  local c = { len = 4.6, width = 1.9, v = 0 }
  local r = tiers.worldReach(c, wctx(0, 0, 20, 0, { x = 30, y = 0 }))
  T.ok(r > 1.0 and r < 1.6, 'stopped 30 m ahead (centres) at 20 m/s: about 1.3 s, got ' .. tostring(r))
  T.eq(tiers.worldReach(c, wctx(0, 0, 20, 0, { x = 4, y = 0.5 })), 0, 'overlapping: 0')
end

-- Contrarian review 2 #1: a bubble car next to a road-graph gap was promoted (gap override) and demoted again at once
-- for the gap (no override there): a promote / demote loop
function S.gap_override_also_keeps_a_soft_body()
  local W, Tt, player, real, _, now, restore = setup(20)
  local ms = W.mic.test
  place(ms, real[2], 2012, 1, 5)            -- a soft body 12 m ahead in his lane, he closes at 15 m/s
  local gapAll = function() return true end
  frame(Tt, W, player, 2000, 20, now, 0, 5, nil, { gapNear = gapAll })
  for _, c in ipairs(Tt.demote) do
    T.ok(c ~= real[2], 'the car he is about to reach is not demoted for a road-graph gap (why: ' .. tostring(c.demWhy) .. ')')
  end
  restore()
end

-- Contrarian review 2 #3: the cooling bypass (lane reach < 3 s) undid the displaced / blocked cooldowns: a must car
-- 2 s away retried every frame and gave up a soft body each time
function S.cooling_holds_for_a_must_car_two_seconds_out()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1900 - k * 10, k % 3, 0) end   -- soft bodies far behind: easy to give up
  place(ms, x, 2045, 1, 0)                   -- stopped 45 m ahead: about 2 s
  x.retryAt = now + 5                         -- its last bind failed a moment ago
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  T.eq(#Tt.demote, 0, 'a cooling must car 2 s out gives up no soft body yet (0.9.3+drive2: it did)')
  restore()
end

-- Last resort (plan A4): every slot is held by a soft body touching the player and the model car he is about to hit
-- cannot get one: it gives way (hidden, no collision) instead of being driven into; it comes back once he is clear
function S.give_way_when_no_slot_can_be_freed()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  -- five soft bodies around him, all touching (a pile-up)
  local lat1 = micro.laneLat(ms.cw, 1, 2000)
  -- (every one touching him: with one he is not touching, that one is given up instead, owner 2026-12-04)
  local spots = { { 2000.5, 0 }, { 2004.9, 0 }, { 1995, 0 }, { 2000, 2.0 }, { 2000, -2.0 } }
  for k, c in ipairs(real) do
    place(ms, c, spots[k][1], 1, 20)
    c.lat, c.latPrev = lat1 + spots[k][2], lat1 + spots[k][2]     -- squeezed against him (a pile-up)
  end
  place(ms, x, 2013, 1, 0)                    -- stopped right ahead of the car in front of him, 0.2 s
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  T.eq(#Tt.demote, 0, 'no touching soft body is given up')
  T.ok(x.gaveWay, 'the model car he cannot avoid gives way')
  -- he is pushed on into its place; it stays hidden while he is in it
  frame(Tt, W, player, 2011, 2, now + 0.1, 0, 5)
  T.ok(x.gaveWay, 'still hidden while he is right there')
  -- he is long gone
  for _, c in ipairs(real) do place(ms, c, 2600, 1, 30) end
  frame(Tt, W, player, 2300, 30, now + 10, 0, 5)
  T.ok(not x.gaveWay, 'shown again once he is clear of it')
  restore()
end

-- Contrarian on the round 2 code #1: a must car inside the player with a free slot was promoted every frame, its bind
-- failed ("blocked by player") and it was promoted again: never hidden, drawn inside him. After a failed bind a car
-- about to be driven through gives way.
function S.give_way_after_a_failed_bind()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1800 - k * 10, 1, 20) end
  place(ms, x, 2006, 1, 0)                     -- right on his bumper, stopped: about to be driven through
  frame(Tt, W, player, 2000, 20, now, 1, 6)
  T.ok(x.promoting, 'promoted into the free slot')
  tiers.onPromoteFailed(Tt, x, 'blocked', now + 0.02)
  x.lastBindFail = 'blocked by player'
  frame(Tt, W, player, 2000.4, 20, now + 0.02, 1, 6)
  T.ok(x.gaveWay, 'its bind failed with him on top of it: it gives way')
  for _, c in ipairs(Tt.promote) do T.ok(c ~= x, 'and is not promoted again this frame (contrarian round 3 #7)') end
  restore()
end

-- #2: a car that gave way and then runs beside him in the next lane came back only past 1.0 s of reach, and the
-- steering margin keeps a next-lane car at ~0.9 s: hidden for good. Clearing ignores the steering margin.
function S.gave_way_car_beside_him_comes_back()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1800 - k * 10, 1, 20) end
  place(ms, x, 2000, 0, 20)                    -- beside him in the next lane, same speed
  x.gaveWay, x.gaveWayAt = true, now - 1
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  T.ok(not x.gaveWay, 'beside him in the next lane, not closing: shown again')
  restore()
end

-- #3: the pull-away term jumped at +-2 m/s closing (0.9 s inside, 1.5 s outside), right at mustReach_s: must flipped
-- frame to frame. Continuous now; and a car stopped behind a stopped player is not reached by "pulling away".
function S.world_reach_is_continuous_in_closing_speed()
  local c = { len = 4.6, width = 1.9 }
  local prev
  for k = 0, 60 do
    local vRel = -4 + k * 0.1                   -- closing speed -4 .. 2 m/s across both old band edges
    c.v = 0
    local r = tiers.worldReach(c, wctx(0, 0, vRel, 0, { x = 4.6 + 0.5 + 3, y = 0 }))
    T.ok(r < 1e6, string.format('he can always speed up toward a car 3 m ahead (%.1f m/s)', vRel))
    if prev and r < 1e6 and prev < 1e6 then
      T.ok(math.abs(r - prev) < 0.1, string.format('no jump at %.2f m/s: %.2f -> %.2f', vRel, prev, r))
    end
    prev = r
  end
  c.v = 0
  local rb = tiers.worldReach(c, wctx(0, 0, 0, 0, { x = -(4.6 + 0.5 + 3), y = 0 }))
  T.ok(rb > 5, 'a car stopped 3 m behind a stopped player is not about to be hit: ' .. tostring(rb))
end

-- #7: a soft body's lateral rate came from one frame's change x microHz (pinned every frame): a car swerving at
-- 3 m/s read as 0.25 m/s at 60 fps
function S.soft_body_lateral_rate_uses_real_time()
  local c = { len = 4.6, width = 1.9, v = 20, pinned = true, lat = 0.05, latPrev = 0, latDt = 1 / 60 }   -- moving right, toward him
  local r = tiers.worldReach(c, wctx(0, -3.65, 20, 0, { x = 0, y = 0 }))
  -- it is 3.65 m to his left closing at 3 m/s + steering 1.5: (3.65 - 2.2) / 4.5 = 0.32 s
  T.ok(r < 0.5, 'a soft body swerving toward him at 3 m/s: ' .. tostring(r))
end

-- contact-noon round 2 (2026-12-04): a soft body stopped against the stopped player was handed back to the model for
-- "stalled" and swapped in again 0.08 s later: 6 frames of a model inside him. A soft body he touches or is about to
-- is never handed back (stall, swap yaw); it waits.
function S.no_hand_back_while_touching()
  local W, Tt, player, real, _, now, restore = setup(0)
  local ms = W.mic.test
  place(ms, real[2], 2004.8, 1, 0)                -- against his front bumper
  place(ms, real[3], 2200, 1, 0)                  -- far ahead
  frame(Tt, W, player, 2000, 0, now, 0, 5)
  T.ok(not tiers.handBackOk(Tt, real[2]), 'touching him: not handed back')
  T.ok(tiers.handBackOk(Tt, real[3]), 'far away: handed back')
  restore()
end

-- Contrarian on the round 3 code #2: give way was decided with the steering margin, the clearing without: a car
-- pacing him 0.6 m clear in the next lane gave way and came back every frame. Both without the margin now.
function S.pacing_car_beside_him_does_not_blink()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  local lat1 = micro.laneLat(ms.cw, 1, 2000)
  local spots = { { 2000.5, 0 }, { 2005.5, 0 }, { 1995, 0 }, { 2000, -2.0 }, { 1994, -2.0 } }
  for k, c in ipairs(real) do
    place(ms, c, spots[k][1], 1, 20)
    c.lat, c.latPrev = lat1 + spots[k][2], lat1 + spots[k][2]
  end
  place(ms, x, 2002, 1, 20)
  x.lat, x.latPrev = lat1 + 2.8, lat1 + 2.8          -- squeezed beside him, same speed
  -- (its lane the one on that side: a bind sets it down on its lane's centre, real.bindPose)
  x.lane = micro.laneLat(ms.cw, 0, 2000) > lat1 and 0 or 2
  for f = 0, 3 do frame(Tt, W, player, 2000 + f * 0.33, 20, now + f / 60, 0, 5) end
  T.ok(not x.gaveWay and (Tt.stats.gaveWay or 0) == 0, 'a car pacing beside him does not give way (gave way ' ..
    tostring(Tt.stats.gaveWay) .. ' times)')
  restore()
end

-- Contrarian on the round 3 code #4: a stalled soft body against a stopped player was kept forever (the 20-minute
-- long-i405 stall). Kept a while; then handed back hidden (it gives way) so nothing is driven through.
function S.stalled_soft_body_against_him_is_handed_back_hidden_in_the_end()
  local W, Tt, player, real, _, now, restore = setup(0)
  local ms = W.mic.test
  place(ms, real[2], 2004.8, 1, 0)
  frame(Tt, W, player, 2000, 0, now, 0, 5)
  T.eq(tiers.handBackMode(Tt, real[2], 1), 'keep', 'stalled a little: kept')
  T.eq(tiers.handBackMode(Tt, real[2], 1000), 'hide', 'stalled for good: handed back, hidden')
  place(ms, real[3], 2200, 1, 0)
  T.eq(tiers.handBackMode(Tt, real[3], 1), 'show', 'far from him: handed back as usual')
  restore()
end

-- Owner 2026-12-04 (on the give-way): "I want it to swap a physics model in. If you're crashing into a model car,
-- there are clearly more physics cars available that you haven't hit." A model car about to be hit (within giveWay_s)
-- takes the slot of ANY soft body he is not touching, the one he reaches last, even one he reaches about as soon.
function S.car_about_to_be_hit_takes_any_soft_body_not_touching_him()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  place(ms, x, 2009.5, 1, 0)                          -- stopped right ahead: about 0.2 s
  -- soft bodies just past it in the next lanes: he reaches them about as soon (inside the margin), none touching
  for k, c in ipairs(real) do place(ms, c, 2011 + k * 0.4, k % 2 == 0 and 0 or 2, 0) end
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  T.ok(#Tt.demote >= 1, 'a soft body he is not touching is given up for it')
  T.ok(not x.gaveWay, 'it does not vanish')
  restore()
end

-- Contrarian on the round 4 code #1: the no-margin eviction could give up a soft body he reaches SOONER than the car
-- (a model drawn 0.1 s from him), which then took the slot back next frame. Only a soft body he reaches later.
function S.no_margin_eviction_never_takes_a_nearer_soft_body()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  place(ms, x, 2012, 1, 0)                           -- about 0.35 s
  for k, c in ipairs(real) do place(ms, c, 2008 + k * 0.3, k % 2 == 0 and 0 or 2, 0) end   -- all nearer, beside
  local lat1 = micro.laneLat(ms.cw, 1, 2000)
  for _, c in ipairs(real) do c.lat, c.latPrev = lat1 + (c.lane == 0 and 2.45 or -2.45), lat1 + (c.lane == 0 and 2.45 or -2.45) end
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  local wc = { now = now + 1e-6, player = { car = player, x = 2000 - 2.3, y = lat1, dx = 1, dy = 0, wvx = 20, wvy = 0 },
    posOf = function(c) return micro.pose(ms, c, 1) end }
  local ck = tiers.worldReach(x, wc)
  for _, c in ipairs(Tt.demote) do
    T.ok(tiers.worldReach(c, wc) > ck, 'only a soft body he reaches later than the car is given up')
  end
  restore()
end

-- ... and the car it displaced does not take the slot straight back (ping-pong)
function S.displaced_car_does_not_take_its_slot_back()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1800 - k * 10, 1, 20) end
  place(ms, x, 2012, 1, 0)
  local y = real[1]
  place(ms, y, 2013, 2, 0)
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  local gone
  for _, c in ipairs(Tt.demote) do gone = c end
  T.ok(gone ~= nil, 'one given up')
  if gone then
    tiers.onDemoted(Tt, gone, now)
    frame(Tt, W, player, 2000.3, 20, now + 0.016, 1, 5)
    tiers.onPromoted(Tt, x, now + 0.016)
    frame(Tt, W, player, 2000.6, 20, now + 0.032, 0, 5)
    for _, c in ipairs(Tt.demote) do T.ok(c ~= x, 'the car that took its slot is not displaced back by it') end
  end
  restore()
end

-- #4: the per-frame caps let a third car about to be hit give way while soft bodies he is not touching were there
function S.no_per_frame_cap_for_cars_about_to_be_hit()
  local W, Tt, player, real, x, now, restore = setup(30)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1700 - k * 10, 1, 20) end
  local xs = { x }
  for k = 1, 4 do local c = cars.newCar(ms.r, false); xs[#xs + 1] = c; c.tier = 'near'; ms.cars[#ms.cars + 1] = c end
  local lat1 = micro.laneLat(ms.cw, 1, 2000)
  place(ms, xs[1], 2012, 1, 0); place(ms, xs[2], 2011, 1, 0); place(ms, xs[3], 2010, 1, 0)
  place(ms, xs[4], 2011.5, 1, 0); place(ms, xs[5], 2010.5, 1, 0)
  -- a pile of five stopped right across his path (offset a little each), all about 0.2 s away
  for k, c in ipairs(xs) do c.lat, c.latPrev = lat1 + (k - 3) * 0.4, lat1 + (k - 3) * 0.4 end
  frame(Tt, W, player, 2000, 30, now, 0, 5)
  for _, c in ipairs(xs) do T.ok(not c.gaveWay, 'no car about to be hit gives way while soft bodies are free to go') end
  T.ok(#Tt.demote >= 5, 'a soft body for each of them: ' .. #Tt.demote)
  restore()
end

-- #5: the slot freed for a car about to be hit goes to that car, not to another candidate that sorts first
function S.freed_slot_goes_to_the_car_it_was_freed_for()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1800 - k * 10, 1, 20) end
  place(ms, x, 2012, 1, 0)
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  local gone = Tt.demote[1]
  T.ok(gone, 'one given up')
  if gone then tiers.onDemoted(Tt, gone, now) end
  -- another bubble car turns up, ranked first, one free slot
  local y = cars.newCar(ms.r, false)
  y.tier = 'near'; ms.cars[#ms.cars + 1] = y
  place(ms, y, 2025, 0, 18)
  y.pref = 0.01
  frame(Tt, W, player, 2000.3, 20, now + 0.016, 1, 5)
  local got = false
  for _, c in ipairs(Tt.promote) do if c == x then got = true end; T.ok(c ~= y or got, 'not the other one first') end
  T.ok(got, 'the slot goes to the car it was freed for')
  restore()
end

-- #3: a soft body handed back hidden against him is not promoted again at once (it was, every frame)
function S.hidden_hand_back_is_not_promoted_while_he_is_there()
  local W, Tt, player, real, x, now, restore = setup(0)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1800 - k * 10, 1, 20) end
  place(ms, x, 2004.8, 1, 0)
  x.gaveWay, x.gaveWayAt, x.handedBackHidden = true, now, true
  frame(Tt, W, player, 2000, 0, now + 0.016, 1, 5)
  for _, c in ipairs(Tt.promote) do T.ok(c ~= x, 'not promoted against him') end
  restore()
end

-- Contrarian on the round 5 code #1: "never the car that displaced this one" was a 6 s never-evict exemption: a soft
-- body that displaced the car, now far behind, kept its slot while the car about to be hit gave way
function S.displacer_far_behind_is_still_reused()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  local r = real[1]
  r.wrecked = nil
  place(ms, r, 1700, 1, 0)
  -- the other four on top of him (touching: not evictable)
  for k = 2, 5 do place(ms, real[k], 2000, 1, 20) end
  place(ms, x, 2012, 1, 0)
  x.displacedBy, x.displacedAt = r, now - 1
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  local gone
  for _, c in ipairs(Tt.demote) do if c == r then gone = true end end
  T.ok(gone, 'the displacer 300 m behind is given up for the car 0.3 s ahead')
  T.ok(not x.gaveWay, 'the car about to be hit does not give way while a soft body he is not touching is there')
  restore()
end

-- Contrarian on the round 6 code #1 (reverting round 5 #2): a car overlapping him can never be bound (its spot is
-- inside him: real.blockedAt), and queued for a free slot it stayed drawn inside him until the bind was refused (1+
-- frames, up to 1 s for a parked stand-in). It gives way in the same frame and is not queued while it overlaps him.
function S.overlapping_car_gives_way_at_once_and_is_not_bound_into_him()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1700 - k * 10, 1, 20) end
  place(ms, x, 2001, 1, 0)                  -- overlapping his box
  frame(Tt, W, player, 2000, 20, now, 1, 5)
  T.ok(x.gaveWay, 'hidden in the same frame')
  for _, c in ipairs(Tt.promote) do T.ok(c ~= x, 'not queued') end
  frame(Tt, W, player, 2000.3, 20, now + 0.016, 1, 5)
  for _, c in ipairs(Tt.promote) do T.ok(c ~= x, 'not queued the next frame while it overlaps him') end
  restore()
end

-- Contrarian on the round 7 code #1: the overlap pad (0.4 m round each box) is wider across than a forced bind needs
-- (0.3 m side gap): a car pacing him 0.6 m off his side was hidden, then cleared, then hidden again every frame
function S.car_pacing_close_beside_him_does_not_vanish()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1700 - k * 10, 1, 20) end
  place(ms, x, 2000, 1, 20)
  local lat = micro.laneLat(ms.cw, 1, 2000) + 2.5          -- centre 2.5 m across: side gap 0.6 m
  x.lat, x.latPrev = lat, lat
  x.lane = micro.laneLat(ms.cw, 0, 2000) > lat - 2.5 and 0 or 2   -- in the lane on that side (real.bindPose)
  local g0 = Tt.stats.gaveWay or 0
  for f = 0, 2 do frame(Tt, W, player, 2000 + f * 0.33, 20, now + f * 0.016, 0, 5); x.s = x.s + 0.33; x.sPrev = x.s end
  T.ok(not x.gaveWay, 'not hidden: a soft body can be set down beside him there')
  T.ok((Tt.stats.gaveWay or 0) - g0 == 0, 'no give-way at all: ' .. ((Tt.stats.gaveWay or 0) - g0))
  restore()
end

-- Contrarian on the round 7 code #2: a soft body was given up for a car inside him that then gave way in the same
-- frame (the slot freed for nothing)
function S.no_soft_body_given_up_for_a_car_that_gives_way()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1700 - k * 10, 1, 20) end
  place(ms, x, 2001, 1, 0)                  -- inside him
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  T.ok(x.gaveWay, 'hidden')
  T.eq(#Tt.demote, 0, 'no soft body given up for it')
  restore()
end

-- Contrarian on the round 8 code #1: a car 0.9 m ahead of his bumper was refused a forced bind (1.0 m spacing) and a
-- soft body was given up for nothing. Since round 12 the stand-in is slid clear of him (real.bindPose): the bind
-- works, the soft body given up is reused for it
function S.car_just_ahead_of_his_bumper_is_swapped_in()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  for k, c in ipairs(real) do place(ms, c, 1700 - k * 10, 1, 20) end
  place(ms, x, 2000 + 0.9 + 4.6, 1, 18)
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  T.ok(not tiers.insideHim(x, Tt.ctx), 'its bind is not refused (the stand-in slides 0.15 m on)')
  T.eq(#Tt.demote, 1, 'a soft body given up for it')
  restore()
end

-- #2: a wide player (2.5 m, a semi tractor): the same rule as the bind, with his real width
function S.wide_player_uses_his_width()
  local W, Tt, player, real, x, now, restore = setup(20)
  local ms = W.mic.test
  player.width = 2.5
  for k, c in ipairs(real) do place(ms, c, 1700 - k * 10, 1, 20) end
  local lat1 = micro.laneLat(ms.cw, 1, 2000)
  local side = micro.laneLat(ms.cw, 0, 2000) > lat1 and 0 or 2
  place(ms, x, 2000, side, 20)
  local lat = lat1 + (micro.laneLat(ms.cw, side, 2000) > lat1 and 2.4 or -2.4)
  x.lat, x.latPrev = lat, lat
  -- its lane centre 2.4 m from his (lanes 2.4 m apart here would be a squeeze: move the lane centre with it)
  local real_ = require('hwTraffic/real')
  local bp = real_.bindPose
  real_.bindPose = function(c, cw)
    local px, py, dx, dy, l = bp(c, cw)
    if c == x then return px, lat, dx, dy, lat end
    return px, py, dx, dy, l
  end
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  real_.bindPose = bp
  T.ok(x.gaveWay or #Tt.demote == 0, 'not a soft body given up for a bind his 2.5 m refuses')
  player.width = nil
  restore()
end

-- Contrarian on the round 10 code #4: a soft body pushed 1.2 m off its lane toward the next one, beside him 0.1 m
-- clear, was handed back: its model eases back to the lane centre (toward him) and was hidden 0.2 s later (a blink).
-- Judged with the lateral speed the model is about to take.
function S.hand_back_beside_him_judges_the_drift_back_to_its_lane()
  local W, Tt, player, real, _, now, restore = setup(20)
  local ms = W.mic.test
  local r = real[3]
  local l1, l2 = micro.laneLat(ms.cw, 1, 2000), micro.laneLat(ms.cw, 2, 2000)
  local sgn = l2 > l1 and 1 or -1
  -- in his lane (1), pushed beside him 0.1 m clear: its model would ease back to lane 1's centre, onto him
  place(ms, r, 2000, 1, 20)
  local lat = l1 + sgn * ((1.9 + 1.9) / 2 + 0.1)
  r.lat, r.latPrev = lat, lat
  frame(Tt, W, player, 2000, 20, now, 0, 5)
  T.ok(not tiers.handBackOk(Tt, r), 'its model would ease back into his lane, onto him: not handed back')
  restore()
end

-- ours 2026-12-08 jam: an oncoming car on the other carriageway, in the next lane over (no median), passed the guard's
-- closest-approach test and displaced soft bodies round the stopped player one after another. Another carriageway is a
-- hit only when the bodies come within half widths + guardMissOther_m; a car coming at him wrong way is still guarded
local function oncoming(side)
  local W, Tt, player, real, x, now, restore = setup(0)
  local ms = W.mic.test
  place(ms, x, 5000, 1, 0)                           -- the model car ahead out of the way
  local oc = cars.newCar(ms.r, false)
  oc.s, oc.v, oc.lane, oc.len, oc.width, oc.cwId, oc.tier = 100, 25, 0, 4.6, 1.9, 'opp', 'near'
  local px, py = 2000 - 2.3, micro.laneLat(ms.cw, 1, 2000)
  local lists = { test = ms, opp = { cars = { oc } } }
  local posOf = function(c)
    if c == oc then return px + 60, py + side, 0, -1, 0 end
    return micro.pose(ms, c, 1)
  end
  frame(Tt, W, player, 2000, 0, now, 0, 5, nil, { lists = lists, posOf = posOf })
  return oc, Tt, real, restore
end

function S.oncoming_car_in_the_next_lane_is_not_guarded()
  local oc, Tt, _, restore = oncoming(3.5)
  T.ok(not oc.bubble, 'an oncoming car passing 3.5 m to the side is not a must car')
  for _, c in ipairs(Tt.demote) do T.ok(c.displacedBy ~= oc, 'no soft body given up for it') end
  restore()
end

function S.wrong_way_car_coming_at_him_is_still_guarded()
  local oc, _, _, restore = oncoming(1.0)
  T.ok(oc.bubble, 'a car on the other carriageway coming at him 1 m off is guarded')
  restore()
end

-- ours 2026-12-08 jam: a soft body bound 3 ms earlier was displaced again at once (two visible swaps for nothing).
-- One younger than minResidency_s keeps its slot unless the car is about to be hit (within giveWay_s)
function S.fresh_soft_body_is_kept_unless_a_car_is_about_to_be_hit()
  local W, Tt, player, real, _, now, restore = setup(20)
  for _, c in ipairs(real) do c.wrecked = nil; tiers.onPromoted(Tt, c, now - 0.01) end
  frame(Tt, W, player, 2000, 20, now, 0, 5)                   -- the car ahead about 1 s away
  T.eq(#Tt.demote, 0, 'no soft body swapped in 10 ms ago is given up for a car a second away')
  restore()
  local W2, Tt2, player2, real2, x2, now2, restore2 = setup(20)
  for _, c in ipairs(real2) do c.wrecked = nil; tiers.onPromoted(Tt2, c, now2 - 0.01) end
  place(W2.mic.test, x2, 2009.5, 1, 0)                         -- about 0.2 s: about to be hit
  for k, c in ipairs(real2) do place(W2.mic.test, c, 1960 - k * 6, k % 3, 0) end   -- well behind, never reached
  frame(Tt2, W2, player2, 2000, 20, now2, 0, 5)
  T.ok(#Tt2.demote >= 1, 'a fresh soft body still goes for a car about to be hit')
  restore2()
end

return S
