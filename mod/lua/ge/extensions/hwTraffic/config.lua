-- hwTraffic config: every tunable number and every debug toggle in one table, so the debug window can show and
-- change all of them. Values follow the v1 plan (Traffic mod v1: programming plan, 2026-12-01).
local M = {}

M.VERSION = '0.13.0'
-- Test-build label (workflow rules, Aidan 2026-12-06): `tools/make_zip.py --prs 86,87` writes hwTraffic/buildinfo.lua
-- into the zip, e.g. '0.12.1-test+86.87@abc1234', shown on the ESC Traffic page and in the debug window title. A
-- release zip has no buildinfo, so BUILD is the version. Checked with FS first so a release logs no missing-module error.
do
  local has = true
  local fsOk, exists = pcall(function() return FS:fileExists('/lua/ge/extensions/hwTraffic/buildinfo.lua') end)
  if fsOk then has = exists and true or false end
  local ok, bi = false, nil
  if has then ok, bi = pcall(require, 'hwTraffic/buildinfo') end
  M.BUILD = (ok and type(bi) == 'table' and type(bi.label) == 'string' and bi.label) or M.VERSION
end
M.seed = nil          -- fixed traffic seed (test harness); nil = from the clock
M.GIT_SHA = nil       -- set by the test harness (tools/harness) to the installed commit

-- Master switch. false = the mod does nothing at all: no corridor, no model, no swaps, no puppets or impostors, no
-- debug window or overlays, and the game's own traffic is left alone. Saved in config.json, so it stays off across
-- restarts. Change it with main.setEnabled (the "Traffic: On/Off" UI app, the Overview tab, or the console:
-- hwTraffic_main.setEnabled(false/true)), not by writing it directly: turning off has to hand the traffic back.
M.modEnabled = true

-- Tunables. Units in the names: _s seconds, _m metres, _ms m/s (speeds) unless noted, _kmh, _vkl (veh/km/lane).
M.v = {
  -- real cars (tier 1)
  realSlots = 5,                  -- set by the preset
  -- the game's own traffic off the highways (worldtraffic.lua, config.t.worldTraffic). Aidan: physics cars are always
  -- capped at 10, so our soft bodies and the game's active traffic cars share physicsCap (the mod first on highways)
  physicsCap = 10,
  worldMax = 2,                   -- (preset) the game's traffic cars active away from our highways
  worldNearHighway = 2,           -- (preset) ... at most this many while the player is on or beside one of our highways
  worldLaneMargin_m = 1.5,        -- a game car within the lanes + this of one of our carriageways is on our highway
  worldAlongCos = 0.85,           -- ... when it heads along it (|cos| above this: not a bridge or a crossing road)
  worldOnHighway_s = 1.0,         -- ... for this long: then it is parked (out of the game's traffic) at a hidden moment
  worldRespawnDist_m = 150,       -- farther than this from the camera counts as hidden even in view
  worldUnparkCool_s = 0.4,        -- away from our highways, parked game cars go back to the game this often (all that fit)
  worldParkCool_s = 0.5,          -- the budget parks one game car this often at most (no road emptied in one go)
  -- (our build) the full mod (soft bodies, game cars kept off our lanes) only where the player's side has at least
  -- fullMinLanes lanes over most of [s - fullBack_m, s + fullAhead_m]; elsewhere the corridor is visual: the game's
  -- traffic keeps the road and model cars are drawn only from visualMinDist_m on (0 = always full)
  fullMinLanes = 3,
  fullBack_m = 150,
  fullAhead_m = 450,
  fullShare = 0.6,
  -- (our build, Moscow 2026-12-08 seam samples: 5 full / visual changes in 200 s, each one swapping every car near him)
  fullHold_s = 8,                 -- the other mode must hold this long before it is taken (same carriageway)
  visualMinDist_m = 500,          -- visual mode, the player's side: model cars nearer than this are never drawn ...
  -- (our build, the same samples: the game's cars reached 60-150 m ahead, the edge sat at its 200 m floor, faded in
  -- to 260 m: an empty stretch of 100-200 m between the two)
  visualMinFloor_m = 110,         -- ... from here on they may be (no game car ahead on his side)
  visualAfterGame_m = 25,         -- ... else from the farthest game car ahead on his side + this
  visualMinRate_ms = 40,          -- ... the edge comes in at most this fast (cars fade in as it does)
  -- ... and goes out at most this fast: a game car appearing far ahead pushed it out 150 m in 4 s and every model car
  -- in between went (the "blink" before ours appear further on, the same samples)
  visualMinOutRate_ms = 8,
  visualFade_m = 40,              -- faded in over this past the edge
  worldPinRange_m = 400,          -- a game car on our highway this close is pinned into our model (model cars follow it)
  -- 0.8.2 (owner: "be more picky about what cars are loaded near the player"): LOD 0 is the soft body's own
  -- look now, so a car goes soft body later (7 -> 4.5 s, busy 4 -> 3 s) and back sooner (9 -> 6 s): fewer
  -- soft bodies running physics at once (~0.2 ms each), the pool stays 24 for the variety
  promoteHorizonFree_s = 4.5,     -- promote this early while slots are free (v1: 5, 0.8.1: 7)
  promoteHorizonBusy_s = 3.0,     -- ... and this early when more than busyCount cars are close (v1: 3, 0.8.1: 4)
  busyCount = 7,
  forceAt_s = 3.0,                -- swap anyway (even in view) at this reach time (v1: 1, 0.9.2: 2; 2026-12-04 drive:
                                  -- "bind failed ... blocked by player" 8x, the player already inside the model car)
  -- safety bubble round the player: a model car in the player's lane or the next one, closer than
  -- bubbleBase_m + closing speed x bubbleTime_s, MUST be real. It goes first, ignores the hidden-moment rule, may
  -- take the slot of any real car outside the bubble at once, and up to bubblePromotionsPerFrame swap per frame.
  bubbleAhead_m = 35, bubbleBehind_m = 20, bubbleTime_s = 3.0, bubblePromotionsPerFrame = 3,   -- (time 2.5 until 0.9.3)
  -- contact guard (0.9.3, owner: "if I fly into oncoming at high speed i phase through cars", "the swap to softbody HAS
  -- to happen if a player is directly in bound"): any model car on ANY carriageway (oncoming too, the player beside the
  -- road or on the shoulder too) whose closest approach to the player, from both world velocities, comes within
  -- guardMiss_m inside guard_s, or that is within guardNear_m now, MUST be real (like the bubble)
  guardNearOther_m = 3.0,         -- ... 'near' on another carriageway (oncoming lanes beside the player are not a hit)
  guardMaxV_ms = 90,              -- ... no guard while the player moves faster than this (a teleport)
  guardLat_m = 5.5,               -- ... 'near' only within this to the side (adjacent lane), else by closest approach
  guardDz_m = 3.5,                -- ... cars more than this above or below the player (another level) are not guarded
  guard_s = 4.0, guardMiss_m = 2.5, guardNear_m = 7.0, guardRange_m = 260,      -- (guard_s 3 until 0.9.3)
  -- ... on another carriageway the closest approach must bring the bodies within this of each other (half widths + this):
  -- ours 2026-12-08 jam: oncoming cars in the next lane over (3.7 m centre to centre, no median) passed the
  -- guardMiss_m test one after another, each displaced a soft body round the stopped player, and those came straight
  -- back as parked stand-ins teleported in front of him (832 must displacements in one drive)
  guardMissOther_m = 0.6,
  realSpacing_m = 2.0,            -- a swap-in needs this much clear road ahead and behind (other vehicles, player)
  realSideGap_m = 0.6,            -- ... and this much beside it
  forcedSideGap_m = 0.3,          -- ... a forced swap this much beside it (the player included)
  forcedSpacing_m = 1.0,          -- ... a forced swap (the player about to touch the car) only this much (0.9.3; 0.5 until the I-5 jam run)
  hiddenDist_m = 30,              -- a swap-in farther than this counts as hidden
  sightBubble_m = 85,             -- 85 m surround bubble guarding bound cars from mid-view demotion
  sightGrace_s = 2.5,             -- 2.5 s camera-glance grace before demoting a bound car that left sight
  sightMaxDist_m = 450,           -- camera-cone guard distance for bound cars
  bindRunway_m = 200,             -- connected forward road-graph runway required for ahead binds
  oncomingRunway_m = 220,         -- connected runway required for opposing / undivided binds
  incumbentBonus_s = 0.3,
  -- priority of a soft body / urgency of a model car (tiers.worldReach, round 2 2026-12-04): the time until the padded
  -- boxes of the player and the car meet, from both velocities, the player able to steer toward it and to pull away
  contactPad_m = 0.5,             -- ... pad along (beyond both half lengths); inside = touching: never given up
  contactPadSide_m = 0.3,         -- ... pad across (beside him in the next lane is not touching)
  steerMargin_ms = 1.5,           -- ... he can steer toward a car beside him this fast
  pullAway_ms2 = 3.0,             -- ... and pull away / brake toward one at a standstill this hard
  mustReach_s = 1.5,              -- a bubble car reached within this may take any soft body's slot (the rest wait for a free one)
  forceRetry_s = 1.0,             -- a must car reached within this tries again at once after a failed bind / a displacement
  giveWay_s = 0.5,                -- last resort: a must car with no slot reached within this is hidden (it has no collision)
  giveWayClear_s = 1.0,           -- ... shown again once the player is this far from reaching it
  -- ... but one within the forced spacing of him stays hidden (one behind him: while he moves and this long after he stops)
  giveWayHold_s = 2.0,
  giveWayHoldAhead_s = 10.0,     -- ... one ahead of him in his lane this long into a stop (it is shown in the end if it cannot be bound)
  stallForce_s = 30,              -- a stalled soft body against the player is handed back (hidden) after this long
  stallSeenForce_s = 120,         -- ... and also while he looks at it, after this long
  gapOverride_s = 2.0,            -- a must car the player reaches within this is swapped in even next to a road-graph gap
  evictMargin_s = 0.5,            -- a must car takes a soft body's slot only if the player reaches that one this much later
  besideRange_m = 500,            -- off the lanes but this near a carriageway: still traffic round the player (main)
  shoulderClear_m = 0.8,          -- a player on the shoulder: bubble only cars within this side gap (tiers.inBubble)
  auxRun_m = 1600,                -- a wider stretch this short is auxiliary lanes on the right (corridor.anchorLanes)
  besideMax_s = 30,               -- ... for at most this long at a time (main.locatePlayer)
  easeNear_m = 120,               -- after the first load, no car is spawned this close to the camera (micro.spawnCell)
  easeView_m = 300,               -- ... nor this close inside the camera's view: traffic drives in instead
  wreckDamage = 4000,             -- a soft body with more damage than this is a wreck (map.objects damage, real.updateBound)
  wreckKeep_m = 300,              -- a wreck stays a soft body until the player is this far away (tiers.update)
  farHold_s = 3.0,                -- ... and only after it has been that far this long (0.9.3: jam churn; 1.5 came back 1-3 s later)
  displacedCool_s = 6.0,          -- (2.0 until 0.9.3: displaced cars came back 2.4 s later in jams; 4.0: back 4.0 s later)
           -- a displaced one waits this long before it may come back
  minResidency_s = 0.5,
  jamSlow_ms = 3.0,               -- the two holds below apply only while the player is slower than this (#99)
  holdNear_m = 15,                -- ... and a must car not yet within forceRetry_s leaves soft bodies this near him alone (#99)
  holdReach_s = 4.0,              -- a soft body's priority is the smallest reach it had this long (tiers.heldReach, #99)
  displaceResidency_s = 3.0,      -- a soft body is displaced by a car that is not in the bubble only after this long (2026-12-04
                                  -- drive: two pickups beside the player traded the slot 5 times in 16 s, a snap each time)
  spareKeepAhead_m = 150,         -- with slots to spare (nobody waiting), a real car this near ahead ...
  spareKeepBehind_m = 120,        -- ... or behind stays a soft body (owner 2026-12-04: keep cars soft longer in light traffic)
  demoteAt_s = 6.0,               -- a real car may be demoted once its reach time passes this (v1: 6, 0.8.1: 9)
  gapAhead_m = 300,               -- no promotion of a car this close before a gap in the game's road graph (navgap)
  gapDemote_m = 120,              -- a real car this close before one goes back to the model, seen or not
  gapMust_m = 40,                 -- ... a car that must be real (bubble, guard) or is near the player: only this close
  gapKeepNear_m = 40,             -- ... "near the player": a bumper gap under this (tiers c.gap)
  behindWeight = 0.5,             -- reach-time weight for cars behind (plan: x2 on reach time)
  vMargin_ms = 4.0,
  contactGap_m = 12.0,
  laneChange_s = 3.0,
  candidateRange_m = 600,
  maxPromotionsPerFrame = 1,
  standby = 1,                    -- (preset) real vehicles kept active + reset out of sight, ready for an instant swap
                                  -- (0.8.2: with 1 the exact LOD 0 model fell from 92 % to 61 % of swaps; Medium takes 1
                                  -- anyway, one fewer physics car, as RyanT77 ran it; High and Ultra keep 2)
  -- which real vehicle stands in for which model car (match.lua, 0.6). Cost = body (0 same variant, 1 same type,
  -- 3 near, 4-8 other types, never for a semi and anything else) + size + paint; above matchMaxCost the swap waits
  matchMaxCost = 4.0,
  matchLenWeight = 1.0,           -- per metre of length difference
  matchHeightWeight = 2.0,        -- per metre of height difference (what reads first)
  matchColourWeight = 0.8,        -- per unit of RGB distance (0..1.7); only used with t.recolourSoftBody off
  matchRepeatBonus = 1.0,         -- the vehicle that stood in for this car last time
  matchParkedPenalty = 0.5,       -- a parked vehicle needs 2-3 frames to wake (standby is instant)
  -- our own pool of real vehicles (fleet.lua): spawned when the mod turns on, deleted when it turns off
  poolSize = 24,                  -- vehicles in our pool (POOL shares; each kind keeps at least one); 11..40. 0.8: 24 (was
                                  -- 17): a swap out of LOD 0 finds a free pool car of the exact model 85 % of the time
                                  -- (17: 58 %, 32: 92 %; offline, parked player, 10 min). Parked cars cost no physics
  matchSemiMismatch = 20,         -- cost of a semi for a car or a car for a semi: only ever taken when forced
  poolSpawnGap_s = 0.5,           -- one spawn at a time (a spawn stalls the game 0.2-1 s)
  coverBuildMs = 40,              -- LOD 1 model building per frame while the pool's loading screen is up (main.lua)
  newObjectsPerFrame = 4,         -- new LOD 0 / LOD 1 static objects made a frame (each module); the first corridor wanted ~60 at once
  semiOverlap_m = 2.4,            -- how far the trailer's front sits over the tractor (hitch geometry, tune in game)
  -- the player's motion (motion.lua) and how tiers use it: everything follows the motion vector, not the heading
  motionMinSpeed_ms = 1.5,        -- below this the body heading stands in for the direction of travel
  motionSmooth_s = 0.15,          -- smoothing of the measured turn rates
  motionTau_s = 0.6,              -- the turn rate eases from the measured one to the steering's over this time
  maxTurn_rad = 1.2,              -- predicted path turns at most this much in total
  steerCurvMax = 0.12,            -- full steering = this curvature (1/m) at low speed ...
  latAccMax_ms2 = 8.0,            -- ... limited by this lateral grip at speed
  steerCalib = 0.05,              -- learned steering sign is trusted past this much evidence
  gripSlip_rad = 0.10,            -- slip angle under which steering fully predicts the turn ...
  gripFade_rad = 0.25,            -- ... fading to nothing this much further (sliding: measured rate only)
  predictHorizon_s = 6.0,         -- predicted-path contact search
  predictStep_s = 0.2,
  predictPadS_m = 1.0, predictPadL_m = 0.3,
  predictGrow_ms = 0.35,          -- the contact box grows this much per second ahead (prediction uncertainty)
  reachRise = 3.0,                -- a car's reach time may rise at most this many seconds per second
  -- preference (ranking only): cars in view, near the view centre and close, or right next to the player, take the
  -- soft-body slots first. Multiplier on reach time: in view up to x(1 - losBonus), within closeRange_m x(1 - closeBonus)
  losRange_m = 150, losBonus = 0.5,
  closeRange_m = 40, closeBonus = 0.4,
  -- #67 (player: "the soft-body zone is centred on the car, not the camera"): a camera more than camApart_m from the
  -- player (orbit, cinematic, free or a far chase camera) also ranks the cars near IT: a car camNear_m from the camera
  -- ranks like a reach time of camNearKey_s, closer ones lower. The nearer of the two (player or camera) wins.
  -- A car under camForceKey_s (about 20 m from such a camera) is swapped even in its view.
  camApart_m = 12, camNear_m = 60, camNearKey_s = 3.0, camForceKey_s = 1.0,
  camPhysMax_m = 350,             -- the camera claim holds only for cars this near the player: Earth builds ground only round him (#67)
  bubbleHold_s = 0.75,            -- a car stays in the safety bubble this long after leaving it
  offCorridorGrace_s = 2.0,       -- the player keeps its carriageway this long after leaving its width (spins)
  stickLat_m = 2.0,               -- the current carriageway wins unless another line is this much closer
  yieldAt_s = 0.6,                -- a puppet with no slot under this reach time yields
  urgentDist_m = 15,
  aiAggression = 0.3,             -- ai aggression for real cars (lower = calmer)
  wanderLimit_m = 0.9,            -- a real car this far from its lane centre for wanderTime_s counts as wandering
  wanderTime_s = 1.0,
  turnLimit_deg = 35,             -- a real car heading this far off the road is logged as a sharp turn
  swapYawLimit_deg = 25,          -- a just-swapped car slewing this far off the road is put back on its lane
  swapYawRetries = 2,             -- rescues per swap before the car goes back to a puppet
  overlapPad_m = 0.4,             -- ghost-overlap box padding

  -- near tier (0.8, 'LOD 0'): the game's own simplified traffic models (the simple_traffic vehicle's meshes, the
  -- same look as the soft-body cars) drawn as static meshes on rails, between the soft-body cars and LOD 1. The
  -- nearest nearCap cars by screen size within nearRange_m (x the puppet weights) get one. Under load the RANGE
  -- shrinks with config.rangeScale(), never the count (Aidan: shrink range, not near-player counts).
  nearCap = 20,                   -- set by the preset (0.9.3, owner: "the lod zero cars need to be more active near the
                                  -- player": Low 8 -> 10, Medium 14 -> 20, High 20 -> 28, range 160 -> 220 m)
  nearRange_m = 220,              -- in view; scaled by offscreenWeight / opposingWeight like the puppets
  nearHysteresis = 0.15,          -- a near car keeps its model until 15 % past the range
  swapLead_s = -0.11,             -- a soft body swapped in is placed this far along (x its speed; - = back). LOD-cycle
                                  -- trace, landing ahead of the model car by speed x: lead +0.13 -> +0.30 s, 0 -> +0.15 s,
                                  -- -0.07 -> +0.10 s, -0.15 -> -0.12 s; -0.11 sits between the last two (not yet run)
  nearHold_s = 1.0,               -- a car stays in LOD 0 (and LOD 1) this long once there, and does not come back sooner
                                  -- after leaving (lod-cycle flaps)
  matchNearBonus = 2.0,           -- swap cost bonus for the soft-body car of exactly the near car's model and config
  -- LOD 1 from LOD 0 (0.9): each LOD 0 model simplified on the player's PC (meshlod.lua) to this many triangles,
  -- this many ms of each frame while it works (once per config: the files are kept)
  lod1Tris = 2500,
  unbuiltNear_m = 150,            -- on a stretch BeamNG.Earth did not build: no car drawn nearer the camera than this
  unbuiltFade_m = 100,            -- (far lights fade in over this much farther out; lanefix.unbuilt, impostors.lua)
  lod1MinDist_m = 40,             -- LOD 1 made from LOD 0 only this far from the camera or more; nearer (a LOD 0 slot
                                  -- missing in a jam) the hand-built lookalike holds up better (run 20261203_054930)
  lod1BuildMs = 3,
  -- fades (0.9): every LOD change cross-fades over this time (fade.lua); 0 = instant
  fade_s = 0.5,

  -- puppets (tier 2)
  puppetCap = 150,                -- set by the preset
  puppetRange_m = 400,            -- in view; scaled by the weights below
  offscreenWeight = 0.35,
  opposingWeight = 0.7,
  puppetHysteresis = 0.15,
  puppetPixelSkip = 0.35,         -- skip a pose push while screen motion stays under this many pixels
  screenPxPerRad = 1663,          -- 1080p, 60 degree FOV (1 m at d metres ~ 1663/d px)
  laneChangeDur_s = 4.0,          -- 3 to 5 s lateral profile
  lcMaxSlope = 0.18,              -- sideways speed at most this x forward speed (~10 deg) while changing lane (owner 2026-12-06: cars slid sideways)
  lcSlopeCrawl = 0.5,             -- ... rising to this (~27 deg) at a standstill: a crawl turns tighter
  lcCreep_ms = 0.3,               -- ... a car boxed in at the front of the lane it is leaving edges out this fast
  lcOldGap_m = 0.5,               -- a car changing lane keeps this bumper gap to the car ahead in the lane it leaves (#103)
  lcCooldown_s = 10,              -- pause after a lane change before the next discretionary one (x0.7..1.3)
  lcNoReturn_s = 30,              -- no discretionary change back to the lane just left within this time

  -- impostors (tier 3)
  impostorCap = 3000,
  impostorRangeDay_m = 10000,
  impostorRangeNight_m = 10000,
  impostorNear_m = 350,           -- impostors start where puppets end, at least this far
  impostorCabin_m = 700,          -- day impostors nearer than this get a cabin box on top (impostorShapes)

  -- micro model (IDM + MOBIL), defaults from the Freeway Traffic Lab calibration
  microHz = 5,
  window_m = 700,                 -- micro window half-length along the player's carriageway
  windowBehind_m = 450,
  opposingWindow_m = 450,
  v0_ms = 30, T_s = 1.2, s0_m = 2.9, a_ms2 = 1.3, b_ms2 = 1.6, delta = 4,
  heterogeneity = 0.15,
  driverPool = true,              -- each car drives like one real NGSIM driver (driverpool.lua), as traffic-lab does
  reaction_s = 0.7,               -- reaction delay on acceleration (traffic-lab fit to the NGSIM wave speed: -22.7 km/h)
  edgeSlow = 0.8,                 -- the micro window's first cars follow the macro road ahead when it is under this x vf
  anticipation = 1.0,             -- 0..1: drivers make up for the delay by looking ahead (Human Driver Model)
  politeness = 0.3, lcThreshold = 0.25, passThreshold = 0.6, bSafe_ms2 = 4.0, keepRight = 0.1,
  -- (our build) lane-change gap acceptance (micro.gapsOk) and the braking a discretionary change may ask of the car behind
  launchV_ms = 12, launchA_f = 1.8, launchT_f = 0.6,     -- (our build) moving off: micro.accIn
  bSafeDisc_ms2 = 2.0, lcRearT_s = 0.8, lcFrontT_s = 0.5, lcTTC_s = 3.0, lcPlayerT_s = 1.5, lcPlayerMin_m = 15,
  passStuck = 1.2, passLook_m = 120, passDeficit = 0.15,  -- held 15 %+ below the desired speed: a bonus to pass (#71)
  courtesy = 0.6,                 -- share of drivers who open a gap for a merging car
  zipperRange_m = 250,            -- forced merges start this far before a blockage
  noise_ms2 = 0.15,
  truckShare = 0.08,
  laneWidth_m = 3.65,
  densityCap_vkl = 60,            -- jam density cap next to the player
  densityCapZone_m = 150,
  m3BunchK = 2.0, m3MinHeadway_s = 1.5,

  -- macro model (CTM)
  cell_m = 200,
  link_m = 10000,
  loadRadius_m = 100000,
  macroStep_s = 2.0,              -- model seconds per macro step (CFL: 200 m / 30 m/s = 6.7 s max)
  entryQueueMax_m = 2000,         -- the hidden queue before the corridor start holds at most this much road (2 km)
  capFitTarget = 0.95,            -- a road whose data peak exceeds its merge capacity gets capacity up to peak / this
  capFitMax = 1.3,                -- ... raised by at most this factor
  capFitSpread = 0.08,            -- ... with a per-road headroom spread (sd)
  mergeCapFactor = 0.83,          -- an on-ramp merge cell keeps this share of the capacity (fit to PeMS, was 0.95)
  laneDropCapFactor = 0.90,       -- ... and a lane drop's cell this share
  vf_kmh = 108, capacity_vhl = 2160, jamDensity_vkl = 133, capacityDrop = 0.09,
  waveSpeed_kmh = 20,             -- was 15: with 2160 veh/h/lane that put jam density at 164 veh/km/lane, not 133
  congestedBranch = 'measured',   -- 'measured': two-regime diagram fitted to PeMS queues; 'triangle': closed triangle
  congestedAt = 1.05,             -- a cell breaks down above this x critical density ...
  recoverAt = 0.90,               -- ... and recovers below this (hysteresis band; = congestedAt: none)
  queueWave_kmh = 15,             -- measured branch: q = w (kj - k) inside queues (PeMS D8 fit: w 15, kj 133)
  overMax_kmh = 20,               -- (our build) no model car or soft body wants more than the limit + this (-1: no cap)
  recklessExtra = 0.15,
  holdFaster_kmh = 15, holdGap_m = 30, holdLead_s = 6,   -- (our build) no pulling out with a faster car closing behind           -- (our build) this share of new non-truck cars more get a reckless driver (cars.lua)
  overPosted = 1.04,              -- free-flow speed / posted limit (PeMS D8: 108 km/h on 65 mph roads; was 1.10)
  macroSliceCells = 400,          -- cells updated per frame at most (time slicing)
  warmStart_h = 0,                -- > 0: fast-forward exactly this much model time on load; 0 = auto (below)
  warmFrom_h = 3.0,               -- auto: warm from the last 03:00 (quietest hour) up to now ...
  warmMin_h = 0.75,               -- ... at least this long (fills the corridor) ...
  warmMax_h = 16,                 -- ... at most this long (after 19:00 it starts 16 h back: still before the AM peak)
  warmStep_s = 5.0,               -- macro step for the older part of a warm start (CFL-limited per corridor)
  warmCoarseAfter_h = 1.0,        -- the last hour runs at the live macroStep_s
  demandDaySd = 0.05,             -- day-to-day spread of the demand level (PeMS D8 weekdays: 4-6% per hour)
  demandPoisson = true,           -- entry and on-ramp flows scatter like Poisson arrivals (PeMS D8: 5-min CV 6%)
  usAhead_m = 15000,              -- US data: corridor length ahead of the player ...
  usBehind_m = 5000,              -- ... and behind
  usDeferMin_m = 4000,            -- a move whose warm-up is not done waits for it while this much window is left ahead
  usFollowMargin_m = 3000,       -- reload the corridor when the player is this close to its end (only if a move failed)
  usChunk_m = 1000,               -- the corridor moves on in chunks this long (stream.lua): one added ahead, one dropped
  usStreamMax_m = 4000,           -- a jump further than this (a teleport) reloads the corridor instead
  usPrewarmLead_m = 900,          -- start warming the next chunk this far before the move ... (0.8.1: 400; at
                                  -- 105 km/h the warm-up was not done in time and finished in one 100 ms frame)
  usPrewarmPad_m = 2000,          -- ... together with this much known road next to it (its inflow / queue spill-back)
  usPrewarmBudget_ms = 1.0,       -- ... at most this much time per frame
  usLoadBudget_ms = 3.0,          -- a new road (on-ramp onto another motorway, first load): read and warmed over frames,
                                  -- at most this much a frame (owner 2026-12-03: the game stalled for seconds going up
                                  -- an on-ramp while the traffic data loaded); the old road runs on meanwhile
  timeScale = 1.0,                -- model time per game time (debug)

  -- budgets (ms per frame of our GE Lua)
  budgetTotal_ms = 1.0,
  autoTargetFrame_ms = 16.7,
  autoEnabled = true,
}

-- Our pool of real vehicles (fleet.lua): every look the model draws has a stand-in, the semi included (the game's
-- own traffic never spawns semis). n per kind at the default poolSize (24 vehicles; at most realSlots drive at once, the rest
-- stay parked and cost no physics). models: stock vehicles tried in order (the first the game has is used);
-- trailer: coupled behind a semi. The variant is the intended look; the game's own body style wins when it has one.
-- 0.8: the soft-body cars are the game's simplified TRAFFIC models (Aidan, 2026-12-02: "soft body" means the traffic
-- models, not the full-quality player models): each kind spawns a config of SIMPLE_MODEL whose body slot
-- (simple_traffic_model = 'simple_traffic_' .. one of `bodies`) fits it, the very model LOD 0 draws (nearmodels.lua).
-- `models` (full vehicles) only when the game has none of the kind's bodies, and for the semi (no simplified semi).
M.SIMPLE_MODEL = 'simple_traffic'
M.POOL = {
  { variant = 'sedan', n = 3, models = { 'bastion', 'midsize', 'pessima', 'legran' },
    bodies = { 'pessima', 'bastion', 'midsize_body', 'legran_body_sedan', 'etk800_sedan' } },
  { variant = 'sedan_full', n = 2, models = { 'fullsize', 'wendover', 'bluebuck' }, bodies = { 'fullsize_body', 'wendover' } },
  { variant = 'sedan_hatch', n = 2, models = { 'covet', 'vivace', 'sunburst' }, bodies = { 'covet_body', 'vivace', 'sunburst2' } },
  { variant = 'sedan_wagon', n = 1, models = { 'etk800', 'legran' },
    bodies = { 'etk800_wagon', 'legran_body_wagon', 'sunburst2_wagon' } },
  { variant = 'suv', n = 2, models = { 'roamer' }, bodies = { 'roamer', 'roamer_ext' } },
  { variant = 'suv_cross', n = 2, models = { 'hopper', 'roamer' }, bodies = { 'roamer', 'etki_body' } },
  { variant = 'pickup', n = 1, models = { 'pickup' }, bodies = { 'pickup_single', 'pickup_ext', 'pickup_short' } },
  { variant = 'pickup_crew', n = 1, models = { 'pickup' }, bodies = { 'pickup_crew' } },
  { variant = 'van', n = 1, models = { 'van' }, bodies = { 'van' } },
  { variant = 'van_mini', n = 1, models = { 'lansdale' }, bodies = { 'lansdale' } },
  { variant = 'truck', n = 1, models = { 'us_semi' }, trailer = { 'dryvan' } },
}
-- simplified configs never used for highway traffic (emergency and special vehicles), by name
M.SIMPLE_SKIP = { '_parked', 'police', 'ambulance', 'fire', 'interceptor', 'sheriff', 'patrol', 'boxtruck', 'robotvan',
  'lightbar', 'tograc' }

-- Presets: the counts that scale per PC, physics cars included. 0.12 (Aidan, 2026-12-06): Medium is the default and
-- is built on the settings a player (RyanT77, Discord) posted as running well: 5 soft bodies, 1 standby, 2 game
-- traffic cars on other roads and 2 while on a highway. Low and High scale around it; Ultra is the 0.11 default (High
-- with 10 soft bodies and 8 game cars). Every preset stays inside physicsCap (10): realSlots and the game's cars share
-- it. Under load auto mode shrinks LOD 1/LOD 2 and the ranges, never these counts (Aidan: shrink range, not near-player
-- counts), so a preset is the only thing that sets how many cars are near the player.
-- Low keeps 5 soft bodies too: with 3 or 4 the never-touch-a-model stress (tools/stress_contact.py hitch_swerve,
-- frame hitches while swerving) let the player reach a model car; 5 ran 183/183 clean. Low saves on the game's
-- traffic and on LOD 0-2 instead. M.MIN_SLOTS is that floor.
M.MIN_SLOTS = 5
M.PRESET_ORDER = { 'Low', 'Medium', 'High', 'Ultra' }
M.DEFAULT_PRESET = 'Medium'
M.PRESETS = {
  Low = { realSlots = 5, standby = 1, worldMax = 1, worldNearHighway = 1,
    nearCap = 10, puppetCap = 50, impostorCap = 1000, impostorRangeDay_m = 3000, impostorRangeNight_m = 6000 },
  Medium = { realSlots = 5, standby = 1, worldMax = 2, worldNearHighway = 2,
    nearCap = 20, puppetCap = 100, impostorCap = 2000, impostorRangeDay_m = 6000, impostorRangeNight_m = 10000 },
  High = { realSlots = 7, standby = 2, worldMax = 4, worldNearHighway = 2,
    nearCap = 28, puppetCap = 150, impostorCap = 3000, impostorRangeDay_m = 10000, impostorRangeNight_m = 10000 },
  Ultra = { realSlots = 10, standby = 2, worldMax = 8, worldNearHighway = 2,
    nearCap = 28, puppetCap = 150, impostorCap = 3000, impostorRangeDay_m = 10000, impostorRangeNight_m = 10000 },
}
M.preset = M.DEFAULT_PRESET

-- Debug toggles: freeze, isolate, force.
M.t = {
  enabled = true,
  -- Debug mode (0.8.2): the master switch for the debug window and the world overlays. Off by default: together they
  -- cost 0.3-0.9 ms a frame and ~1 MB/s of Lua garbage. A config.json saved before 0.8.2 has no debugMode, so a
  -- player who had the window on gets it off once; ESC > Traffic > Debug turns it back on.
  debugMode = false,
  showUI = true,                 -- the debug window, when debugMode is on (console: hwTraffic_main.toggleUI())
  showMap = false,               -- the traffic map in a window of its own, when debugMode is on (debugmap.lua)
  autoLoad = true,               -- load the first corridor pack when BeamNG.Earth is ready
  autoTakeover = true,           -- take over the game's traffic cars once the player is on the corridor (never while
                                 -- worldTraffic runs with our own pool: those cars are the game's traffic off highways)
  worldTraffic = true,           -- the game's own traffic on every road that is not one of our highways (worldtraffic.lua)
  earthLights = 'ours',          -- BeamNG.Earth's "Distant traffic lights" (earthlights.lua): 'ours' = off on our highways
                                 -- only, built in and not in the menu (Aidan 2026-12-06: "it should be built in with off
                                 -- on highways"); 'leave' / 'all' are for tests and the console only. Never read from
                                 -- config.json, so an old saved 'leave' becomes 'ours'.
  adaptiveRange = true,          -- LOD 2 range shrinks while its count cap is full (nearest first), up to the max
  viewCull = true,               -- LOD 2 cars off screen (beyond 400 m) are not drawn: more range for the same time
  ownPool = true,                -- spawn our own pool (fleet.lua) when the mod turns on; off = only the game's traffic
  poolCover = true,              -- spawn the pool behind the loading screen (level start, mod on, respawn): no spawn stalls while driving
  earthHidePool = true,          -- parked pool cars count as props for BeamNG.Earth (earthcompat.lua): not deleted as far player cars
  recolourSoftBody = true,       -- the stand-in soft body takes the puppet's paint at the swap (real.repaint)
  matchCars = true,              -- pick the stand-in by look (match.lua); off = the first free vehicle (0.5 behaviour)
  -- how the game AI drives a real car (A/B for lane weaving, debug window > Config > Switches):
  --   'path'        ai.driveUsingPath on our route (the default up to 0.12.0)
  --   'pathNoAvoid' the same with avoidCars off (the AI does not swerve round other cars)
  --   'traffic'     the game's traffic mode (its own lane keeping and lane changes; may take an exit). Default since
  --                 0.12.1 (Aidan's drive 2026-12-06). ESC > Traffic > Debug switches traffic / path (kept across
  --                 updates; 0.12.0 never saved its 'path' default, so older players get 'traffic').
  realDrive = 'traffic',
  takeoverMode = 'remove',       -- 'remove' (out of gameplay_traffic) | 'protect' (claim flags, stays listed)
  quatOrder = 1,                 -- swap rotation: 1 = inv(cur) * target, 2 = target * inv(cur) (probe P2 decides)
  puppetFlip = false,            -- puppet meshes face the other way (probe P9 / visual check)
  puppetLights = true,
  lampGlow = true,               -- model-car lamps glow (lampglow.lua, BeamNG.Earth's glow plane); off = the old spheres
  semis = false,                 -- semi trucks in the traffic and the pool (owner 2026-12-04: none for now, they broke
                                 -- apart, swapped in late and were driven through); true = as 0.9.2
  simplePool = true,             -- our pool spawns simplified traffic configs (config.POOL[*].bodies); off = full models
  nearTier = true,               -- LOD 0: the game's simplified traffic models on rails (nearmodels.lua); off = LOD 1 only
  loadShapesAnytime = false,     -- true: a LOD 0 / LOD 1 model file loads the frame a car needs it (a 100-500 ms hitch
                                  -- the first time mid-drive); false: behind the loading screen or at a calm moment
  nearFlip = false,              -- near models face the other way (the game's vehicles face -Y; probe P11 checks)
  smoothMotion = true,           -- model cars move on smooth curves between model steps, round the line's corners
                                 -- (micro.pose); off = 0.11.0's straight lines and sharp corners
  drawPreRender = true,          -- model cars are placed in onPreRender (after the frame's physics); off = in onUpdate
  playerClock = true,            -- ... at this frame's physics time, the player's (main.drawClock); off = the model's own time
  modelTilt = true,              -- model cars pitch and roll with the ground under their wheels (ground.carTilt);
                                 -- off = drawn level as in 0.11.0
  lod1FromNear = true,           -- LOD 1 = the car's LOD 0 model simplified (meshlod.lua); off = the hand-built lookalikes
  fadeMode = 'auto',             -- 'auto' = cross-fade every LOD change (fade.lua), 'off' = instant changes
  fadeStatic = 'off',            -- how LOD 0 / LOD 1 objects fade: 'off' (overlap, never doubled), 'distance' (ignored
                                 -- by the engine, run 20261203), 'instance' (instanceColor alpha, unverified)
  freezeMacro = false, freezeMicro = false, freezeTiers = false,
  noPromotions = false, noDemotions = false, freezeRoutes = false, freezeImpostors = false,
  isolate = 'none',              -- 'none' | 'real' | 'near' | 'puppets' | 'impostors' | 'macro'
  forceDataTier = 0,             -- 0 = as built, 1..4 = force every link to that fallback tier
  densityCap = false,             -- off (Aidan): queues next to the player keep every car; slow PCs shrink range instead
  swapSpinUp = true, swapBrakeRelease = true, swapGearMatch = true, swapFlipSpin = false,
  stepOnce = false,
  showOverlays = true,           -- the world overlays, when debugMode is on
  -- car looks (tools/make_meshes.py lookalike meshes, debug window > Models)
  puppetLodShapes = false,       -- puppets use <name>_lod.dae (near + far detail level) instead of <name>.dae
  impostorShapes = true,         -- day impostors in their car's paint and size, with a cabin when near
  -- all-US highway data (us/ folder, tools/build_us.py): load the road under the player when BeamNG.Earth is ready,
  -- and move the corridor along with the player in 1 km chunks (stream.lua: the traffic is carried over)
  autoLoadUS = true,
  usFollow = true,
  -- on BeamNG.Earth, a fast divided road with no data (2026-12-06: Canada outside Quebec got no traffic at all) gets
  -- a corridor traced from Earth's road graph with the world model's volume (main.mapFallback)
  mapFallback = true,
  -- roads read from BeamNG.Earth's whole road graph (earthroads.lua: traced 1.1-1.5 km ahead, where the game's clipped
  -- map gives a few hundred metres) for the estimated corridors, lane fitting and road heights; off: the game's map
  earthRoads = true,
  -- an estimated corridor grows on ahead with the traffic carried over (mapstream.lua), instead of being traced and
  -- loaded again near its end (every car round the player eased in again)
  mapGrow = true,
  -- BeamNG.Earth's distant-traffic route tiles kept and chained into long roads (earthroutes.lua, plan Stage 2); it
  -- asks Earth's server for the tiles by day on roads with no data. On from 0.13.0 (AK-2 game checks 2026-12-06:
  -- 3-6.6 km ahead, no errors, frame time as with it off)
  earthRoutes = true,
}

-- What players and the menus call each tier, nearest to farthest (Aidan, 2026-12-01). Internal names (car.tier,
-- module names, config keys) stay as they are; only what is shown uses these.
M.LOD = {
  real = 'LOD Soft Body',       -- the game's own physics car (its simplified traffic model)
  near = 'LOD 0',               -- the same simplified traffic model, no physics, on rails (nearmodels.lua)
  puppet = 'LOD 1',             -- our moving low-poly model (puppets.lua)
  impostor = 'LOD 2',           -- far cars: a box by day, lights at night (impostors.lua)
  micro = 'LOD 3',              -- simulated car by car, not drawn
  macro = 'LOD 4',              -- traffic flow numbers only (macro.lua)
}
M.LOD_INFO = {
  real = 'physics car', near = 'traffic model on rails', puppet = 'moving model', impostor = 'far cars, lights at night',
  micro = 'simulated, not drawn',
  macro = 'traffic flow only',
}
function M.lodName(tier) return M.LOD[tier] or tostring(tier) end

-- Overlays shown in the world.
M.o = {
  tiers = true, reach = false, swaps = true, macro = false, flow = false, routes = false,
  micro = false, overlap = true, minimap = true,
  quality = false,               -- the corridor coloured by data-quality grade, with source labels near the camera
}

-- 'Custom' (a preset value changed in the ESC menu) keeps the values as they are.
function M.applyPreset(name)
  if name == 'Custom' then M.preset = 'Custom'; return true end
  local p = M.PRESETS[name]
  if not p then return false end
  for k, v in pairs(p) do M.v[k] = v end
  M.preset = name
  return true
end

-- The preset a saved config.json asks for. 0.12: presets set the physics-car counts too and Medium is the default.
-- Every file saved before held preset 'High', the old default, whether the player chose it or not: such a file
-- (no presetsV) moves to the new default once. The old counts are the Ultra preset.
M.PRESETS_V = 2
function M.savedPreset(saved)
  local p = type(saved) == 'table' and saved.preset or nil
  if p == 'High' and saved.presetsV == nil then return M.DEFAULT_PRESET end
  return p
end

-- Auto mode: trims or restores the puppet and impostor caps from the frame time. Holds a 10 s minimum between
-- direction changes so it cannot oscillate faster than that (acceptance: at most one reversal per 10 s).
M.auto = { scale = 1.0, lastChange = -1e9, lastDir = 0, over = 0, under = 0, reason = 'start' }

function M.autoUpdate(now, frameMs, dt)
  local a, v = M.auto, M.v
  if not v.autoEnabled then a.scale = 1.0; return a.scale end
  local target = v.autoTargetFrame_ms
  if frameMs > target * 1.1 then a.over, a.under = a.over + dt, 0
  elseif frameMs < target * 0.85 then a.under, a.over = a.under + dt, 0
  else a.over, a.under = 0, 0 end
  local function change(dir, why)
    if a.lastDir ~= 0 and dir ~= a.lastDir and now - a.lastChange < 10 then return end
    if now - a.lastChange < 1.0 then return end
    a.scale = math.max(0.2, math.min(1.0, a.scale + dir * 0.1))
    a.lastChange, a.lastDir, a.reason = now, dir, why
  end
  if a.over >= 1.0 and a.scale > 0.2 then change(-1, string.format('frame %.1f ms > %.1f', frameMs, target)); a.over = 0 end
  if a.under >= 5.0 and a.scale < 1.0 then change(1, string.format('frame %.1f ms < %.1f', frameMs, target)); a.under = 0 end
  return a.scale
end

function M.nearBudget() return M.v.nearCap end   -- never trimmed by auto mode: the range shrinks instead
-- 0.9.3 (owner 2026-12-04: "far box LOD shows way too close"): on a PC under 60 fps auto mode ran the scale down
-- to 0.2, so 100 LOD 1 cars became 20 and every other car, 60 m away too, was drawn as a LOD 2 box. LOD 1 keeps at
-- least PUPPET_FLOOR of its cap (the frame time is mostly the game's, not ours: a cut there bought little)
M.PUPPET_FLOOR = 0.7
function M.puppetBudget() return math.floor(M.v.puppetCap * math.max(M.PUPPET_FLOOR, M.auto.scale) + 0.5) end
function M.impostorBudget() return math.floor(M.v.impostorCap * M.auto.scale + 0.5) end
-- Range scale for slow frames: the micro window (the full car-following sim) and the impostor drawing range shrink
-- with the adaptive scale, down to 40 %, instead of capping how many cars stand next to the player.
function M.rangeScale() return math.max(0.4, M.auto.scale) end

M.applyPreset(M.DEFAULT_PRESET)

return M
