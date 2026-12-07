-- 0.8 LOD 0: the cars between the soft-body cars and LOD 1 are drawn with the game's simplified traffic models
-- (Aidan, 2026-12-02: "use the 3d models from the cars in the pool, but only the models, these are still on rails and
-- will eventually be swapped with soft body if the player closes in"; "soft body" = the traffic models).
local S = {}

-- ------------------------------------------------------------------ a tiny Collada file like the game's
local function geom(id)
  return string.format('<geometry id="%s-mesh" name="%s"><mesh><source id="%s-pos">'
    .. '<float_array id="%s-arr" count="9">0 0 0 1 0 0 0 1 0</float_array></source>\n'
    .. '<vertices id="%s-v"><input semantic="POSITION" source="#%s-pos"/></vertices>'
    .. '<triangles material="paint" count="1"><input semantic="VERTEX" source="#%s-v" offset="0"/><p>0 1 2</p></triangles>'
    .. '</mesh></geometry>', id, id, id, id, id, id, id)
end
local function node(name, transform)
  return string.format('<node id="%s" name="%s" type="NODE">%s<instance_geometry url="#%s-mesh" name="%s"><bind_material><technique_common>'
    .. '<instance_material symbol="paint" target="#traffic_paint-material"/></technique_common></bind_material></instance_geometry></node>',
    name, name, transform or '<matrix sid="transform">1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1</matrix>', name, name)
end
local CM = '<matrix sid="transform">0.01 0 0 0 0 0.01 0 0 0 0 0.01 0 0 0 0 1</matrix>'
local function dae(nodes)
  local g, n = {}, {}
  for _, x in ipairs(nodes) do g[#g + 1] = geom(x[1]); n[#n + 1] = node(x[1], x[2]) end
  return table.concat({
    '<?xml version="1.0" encoding="utf-8"?><COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">',
    '<asset><unit name="meter" meter="1"/><up_axis>Z_UP</up_axis></asset>',
    '<library_effects><effect id="traffic_paint-effect"><profile_COMMON/></effect></library_effects>',
    '<library_materials><material id="traffic_paint-material" name="traffic_paint">'
      .. '<instance_effect url="#traffic_paint-effect"/></material></library_materials>',
    '<library_geometries>', table.concat(g, '\n'), '</library_geometries>',
    '<library_visual_scenes><visual_scene id="Scene" name="Scene">', table.concat(n, '\n'), '</visual_scene></library_visual_scenes>',
    '<scene><instance_visual_scene url="#Scene"/></scene></COLLADA>' }, '\n')
end
-- every body file holds all optional parts side by side, as the game's do
local function bodyDae(b)
  local p = 'traffic_' .. b .. '_'
  return dae({ { p .. 'body' }, { p .. 'bumper_F' }, { p .. 'bumper_F_alt' }, { p .. 'glass' }, { p .. 'glass_dmg' },
    { p .. 'tires_01a', CM }, { p .. 'wheels_01a' }, { p .. 'wheels_02a' }, { p .. 'hubcaps_01a' } })
end

-- a config's vehicle data, shaped like core_vehicle_manager's vdata (flexbodies, props, nodes)
local function vdataOf(b)
  local p = 'traffic_' .. b .. '_'
  local nodes, fl, props = {}, {}, {}
  local corners = { { 'FL', 0.8, -1.4 }, { 'FR', -0.8, -1.4 }, { 'RL', 0.8, 1.4 }, { 'RR', -0.8, 1.4 } }
  for i, c in ipairs(corners) do
    nodes[i - 1] = { name = 'hub_' .. c[1], pos = { x = c[2], y = c[3], z = 0.3 } }
    fl[#fl + 1] = { mesh = p .. 'tires_01a', pos = { x = c[2], y = c[3], z = 0.3 }, rot = { x = 0, y = 0, z = c[2] < 0 and 180 or 0 },
      scale = { x = 1, y = 1, z = 1 } }
    props[#props + 1] = { mesh = p .. 'wheels_01a', idRef = i - 1 }
    props[#props + 1] = { mesh = 'traffic_common_disc', idRef = i - 1 }
  end
  fl[#fl + 1] = { mesh = p .. 'body' }
  fl[#fl + 1] = { mesh = p .. 'bumper_F' }
  fl[#fl + 1] = { mesh = p .. 'glass' }
  fl[#fl + 1] = { mesh = p .. 'glass_dmg' }
  props[#props + 1] = { mesh = p .. 'headlight_glow', idRef = 0 }
  return { flexbodies = fl, props = props, nodes = nodes }
end

-- ------------------------------------------------------------------ pure parts
function S.flex_matrix_euler_and_scale()
  local d = require('hwTraffic/daetrim')
  local m = d.flexMatrix({ x = 1, y = 2, z = 3 }, { x = 0, y = 0, z = 180 }, { x = 1, y = 1, z = 1 })
  local x, y, z = d.apply(m, 1, 0, 0)
  T.near(x, 0, 1e-9, 'x'); T.near(y, 2, 1e-9, 'y'); T.near(z, 3, 1e-9, 'z: rot z 180 turns +X to -X, then moved')
  m = d.flexMatrix(nil, { x = 90 }, { x = 2, y = 2, z = 2 })
  local _, _, z2 = d.apply(m, 0, 1, 0)
  T.near(z2, 2, 1e-9, 'rot x 90 turns +Y up, scaled 2')
end

function S.trim_keeps_only_the_configs_parts_and_composes_transforms()
  local d = require('hwTraffic/daetrim')
  local ix = d.index(bodyDae('pessima'))
  T.ok(ix.nodes.traffic_pessima_bumper_F_alt, 'the file holds the alternative bumper')
  local tireM = d.flexMatrix({ x = 0.8, y = -1.4, z = 0.3 }, nil, nil)
  local text, st = d.build({ { ix = ix, mesh = 'traffic_pessima_body' }, { ix = ix, mesh = 'traffic_pessima_tires_01a', matrix = tireM },
    { ix = ix, mesh = 'traffic_pessima_nothing' } })
  T.eq(st.meshes, 2, 'two meshes placed')
  T.eq(#st.missing, 1, 'the unknown mesh reported')
  T.ok(not text:find('bumper_F_alt', 1, true), 'other variants left out')
  T.ok(not text:find('glass_dmg', 1, true), 'damage meshes left out')
  T.ok(text:find('name="traffic_paint"', 1, true), 'material name kept for the game to map')
  -- the tire node is in centimetres (0.01) and goes to the front-left corner
  local re = d.index(text)
  local tn
  for _, name in ipairs(re.nodeList) do if name:find('tires_01a', 1, true) then tn = re.nodes[name] end end
  T.ok(tn, 'tire node in the output')
  local x, y, z = d.apply(tn.m, 100, 0, 0)
  T.near(x, 1.8, 1e-6, 'cm scale then moved: x'); T.near(y, -1.4, 1e-6, 'y'); T.near(z, 0.3, 1e-6, 'z')
  -- the copied geometry has prefixed ids, so two files never clash, and its references follow
  T.ok(text:find('id="f1_traffic_pessima_body-mesh"', 1, true) and text:find('url="#f1_traffic_pessima_body-mesh"', 1, true),
    'ids prefixed with references')
  T.ok(text:find('source="#f1_traffic_pessima_body-pos"', 1, true), 'inner references prefixed too')
end

function S.parts_of_a_driving_config_include_wheel_props_on_their_tire()
  local nb = require('hwTraffic/nearbuild')
  local d = require('hwTraffic/daetrim')
  local parts = nb.partsOf(vdataOf('pessima'))
  local by = {}
  for _, p in ipairs(parts) do by[p.mesh] = (by[p.mesh] or 0) + 1 end
  T.eq(by.traffic_pessima_tires_01a, 4, 'four tires')
  T.eq(by.traffic_pessima_wheels_01a, 4, 'four wheels from the props')
  T.eq(by.traffic_common_disc, 4, 'four discs')
  T.eq(by.traffic_pessima_glass_dmg, nil, 'damaged glass left out')
  T.eq(by.traffic_pessima_headlight_glow, nil, 'lamp props left out')
  for _, p in ipairs(parts) do
    if p.mesh == 'traffic_pessima_wheels_01a' then
      local x = d.apply(p.matrix, 0, 0, 0)
      T.ok(math.abs(math.abs(x) - 0.8) < 1e-9, 'a wheel sits on a hub: ' .. x)
    end
  end
  T.eq(nb.guessFile('traffic_pessima_body', { '/v/traffic_common.dae', '/v/traffic_pessima.dae', '/v/traffic_pickup.dae' }),
    '/v/traffic_pessima.dae', 'the body file by name')
  T.eq(nb.guessFile('traffic_tograc_body', { '/v/traffic_pessima.dae' }), nil, 'no guess: searched')
  T.eq(nb.key('a', parts), nb.key('a', nb.partsOf(vdataOf('pessima'))), 'the cache name is stable')
  T.ok(nb.key('a', parts) ~= nb.key('a', nb.partsOf(vdataOf('roamer'))), 'and follows the parts')
end

-- the game's vehicle data names each further use of a mesh with an added 'D' (probe on Earth, 2026-12-03)
function S.parts_use_the_source_mesh_of_the_games_renamed_copies()
  local nb = require('hwTraffic/nearbuild')
  local vd = { nodes = { [9] = { pos = { x = 0.73, y = -1.25, z = 0.3 } }, [11] = { pos = { x = -0.73, y = -1.25, z = 0.3 } } },
    flexbodies = {
      { mesh = 'traffic_covet_tires_01a', pos = { x = -0.725, y = -1.25, z = 0.31 }, rot = { x = 0, y = 0, z = 0 } },
      { mesh = 'traffic_covet_tires_01aD', originalMesh = 'traffic_covet_tires_01a', pos = { x = 0.725, y = -1.25, z = 0.31 },
        rot = { x = 0, y = 0, z = 180 } } },
    props = { { mesh = 'traffic_covet_wheels_01a', idRef = 11 }, { mesh = 'traffic_covet_wheels_01aD', idRef = 9 } } }
  local by = {}
  for _, p in ipairs(nb.partsOf(vd)) do by[p.mesh] = (by[p.mesh] or 0) + 1 end
  T.eq(by.traffic_covet_tires_01a, 2, 'both tires from the one mesh in the body file')
  T.eq(by.traffic_covet_wheels_01a, 2, 'both wheels (a prop has no originalMesh: the D dropped)')
  T.eq(by.traffic_covet_tires_01aD, nil, 'no renamed copy left to look up')
end

-- Rims facing inward (Aidan, 2026-12-04 drive). The game places a wheel prop in its own frame from three nodes (game
-- lua/common/jbeam/sections/meshs.lua, 0.40.6): X from idRef to idX (out, the axle's outer node), Y from idRef to
-- idY (up, a hub node), Z = Y x X, and moves it baseTranslation along those axes (simple_traffic etk800: 0.112 m out).
-- partsOf gave each rim the matrix of the tire of its corner instead: identity on the right, z 180 on the left. A
-- tire is the same both ways; a rim is not, and its face is the prop's +X: so every rim faced the car.
local function etkVdata(withFrame)
  local nodes, fl, props = {}, {}, {}
  -- vehicle data in vehicle space: the right side is -x, the front -y (pool data 2026-12-04, etk800)
  local corners = { { 'FR', -1, -1.39 }, { 'FL', 1, -1.39 }, { 'RR', -1, 1.41 }, { 'RL', 1, 1.41 } }
  for i, c in ipairs(corners) do
    local sx, y = c[2], c[3]
    local ref, out, up = 10 * i, 10 * i + 1, 10 * i + 2
    nodes[ref] = { pos = { x = sx * 0.65, y = y, z = 0.33 } }          -- axf1r / axf1l
    nodes[out] = { pos = { x = sx * 0.87, y = y, z = 0.33 } }          -- axf1rr / axf1ll
    nodes[up] = { pos = { x = sx * 0.70, y = y - 0.01, z = 0.48 } }    -- fh2r / fh2l
    fl[#fl + 1] = { mesh = 'traffic_etk800_tires_01a', pos = { x = sx * 0.76, y = y, z = 0.33 },
      rot = { x = 0, y = 0, z = sx > 0 and 180 or 0 }, scale = { x = 1, y = 1, z = 1 } }
    local pr = { mesh = 'traffic_etk800_wheels_01a', idRef = ref, baseTranslation = { x = 0.112, y = 0, z = 0 },
      baseRotation = { x = 0, y = 0, z = 0 } }
    if withFrame then pr.idX, pr.idY = out, up else pr.baseTranslation = nil end
    props[#props + 1] = pr
  end
  return { flexbodies = fl, props = props, nodes = nodes }
end

local function rimChecks(vd, label)
  local nb = require('hwTraffic/nearbuild')
  local d = require('hwTraffic/daetrim')
  local n = 0
  for _, p in ipairs(nb.partsOf(vd)) do
    if p.mesh == 'traffic_etk800_wheels_01a' then
      n = n + 1
      local m = p.matrix
      local ox, oy, oz = d.apply(m, 0, 0, 0)
      local fx, fy, fz = d.apply(m, 1, 0, 0)
      local ux, uy, uz = d.apply(m, 0, 1, 0)
      fx, fy, fz, ux, uy, uz = fx - ox, fy - oy, fz - oz, ux - ox, uy - oy, uz - oz
      local side = ox < 0 and -1 or 1
      T.ok(fx * side > 0.99, string.format('%s: the rim at x %.2f faces out (its +X goes to %.2f %.2f %.2f)', label, ox,
        fx, fy, fz))
      T.ok(uz > 0.99, label .. ': its +Y is up')
      T.near(math.abs(ox), 0.76, 0.01, label .. ': on the tire (0.65 + 0.112 out)')
      -- (a proper rotation: a mirror would turn the mesh inside out)
      local zx, zy, zz = d.apply(m, 0, 0, 1)
      zx, zy, zz = zx - ox, zy - oy, zz - oz
      local det = fx * (uy * zz - uz * zy) - fy * (ux * zz - uz * zx) + fz * (ux * zy - uy * zx)
      T.near(det, 1, 1e-6, label .. ': no mirror')
    end
  end
  T.eq(n, 4, label .. ': four rims')
end

function S.rims_face_out_in_the_props_own_frame()
  rimChecks(etkVdata(true), 'idX / idY')
  -- (vehicle data without idX / idY: out from the car's centre line, up)
  rimChecks(etkVdata(false), 'idRef only')
end

function S.catalogue_groups_configs_by_body_and_skips_special_ones()
  local fleet = require('hwTraffic/fleet')
  local pcs = {
    pessima_a = 'simple_traffic_pessima', pessima_b = 'simple_traffic_pessima', pessima_a_parked = 'simple_traffic_pessima',
    bastion_police = 'simple_traffic_bastion', bastion_a = 'simple_traffic_bastion', roamer_a = 'simple_traffic_roamer',
    odd = nil,
  }
  local names = {}
  for k in pairs(pcs) do names[#names + 1] = k end
  names[#names + 1] = 'odd'
  table.sort(names)
  local cat = fleet.buildCatalogue(names, function(n) return pcs[n] and { parts = { simple_traffic_model = pcs[n] } } or {} end)
  T.eq(#cat.pessima, 2, 'parked twin skipped')
  T.eq(#cat.bastion, 1, 'police skipped')
  T.eq(cat.roamer[1], 'roamer_a', 'roamer')
  -- the k-th vehicle of a kind takes the bodies in turn, then the next config of each
  local bodies = { 'pessima', 'bastion', 'midsize_body' }
  T.eq(fleet.pickSimple(bodies, 1, cat), 'pessima_a', '1st: first body')
  T.eq(fleet.pickSimple(bodies, 2, cat), 'bastion_a', '2nd: second body (midsize missing)')
  T.eq(fleet.pickSimple(bodies, 3, cat), 'pessima_b', '3rd: first body, next config')
  T.eq(fleet.pickSimple({ 'nothing' }, 1, cat), nil, 'none: full model fallback')
end

-- issue #82: liveried configs keep their livery over the swap's plain paint, so they are left out where the body has a
-- plain config; a body with only liveried ones keeps them
function S.catalogue_leaves_out_liveries()
  local fleet = require('hwTraffic/fleet')
  local pcs = {
    van_a = { simple_traffic_model = 'simple_traffic_van' },
    van_delivery = { simple_traffic_model = 'simple_traffic_van' },
    van_b = { simple_traffic_model = 'simple_traffic_van', simple_traffic_van_skin = 'simple_traffic_van_skin_acme' },
    van_c = { simple_traffic_model = 'simple_traffic_van', simple_traffic_van_skin = '' },
    bus_taxi = { simple_traffic_model = 'simple_traffic_bus' },
  }
  local names = {}
  for k in pairs(pcs) do names[#names + 1] = k end
  table.sort(names)
  local cat = fleet.buildCatalogue(names, function(n) return { parts = pcs[n] } end)
  T.eq(table.concat(cat.van, ','), 'van_a,van_c', 'plain vans only (named delivery and skinned left out)')
  T.eq(table.concat(cat.bus, ','), 'bus_taxi', 'only liveried: kept')
end

-- 0.9.2 (run 20261203_054930_loadi405, I-405 jam): a car 5 m beside the player, off screen, gets a LOD 0 slot ahead of
-- on-screen cars farther away (slots go nearest first), and its camera distance is kept for the LOD 1 choice
function S.near_slots_go_nearest_first_in_a_jam()
  local tiers = require('hwTraffic/tiers')
  local config = require('hwTraffic/config')
  local T0 = tiers.new()
  local all = {}
  local beside = { id = 100, tier = 'puppet', len = 4.6 }
  all[1] = { car = beside, cwId = 'A', x = 5, y = -1, z = 0 }           -- beside and a little behind: off screen
  for i = 1, 40 do
    all[#all + 1] = { car = { id = i, tier = 'near', len = 4.6 }, cwId = 'A', x = 0, y = 8 + i * 6, z = 0 }
  end
  local cam = { x = 0, y = 0, z = 1.2, fx = 0, fy = 1, fz = 0, cosHalfFov = 0.7 }
  tiers.updatePuppets(T0, { all = all, cam = cam, player = { cw = 'A' } })
  local near = tiers.updateNear(T0, nil, 1.0)
  T.ok(near[beside], 'the car beside the player has LOD 0')
  T.eq(T0.nNear, config.v.nearCap, 'cap filled')
  T.near(beside.camD, math.sqrt(26 + 0.16), 0.01, 'camera distance kept for the LOD 1 choice')
  for c in pairs(near) do T.ok(c == beside or c.id < config.v.nearCap, 'nearest first: ' .. c.id) end
end

-- LOD 0 is a subset of the LOD 1 choice: the largest on screen inside the range, at most nearCap; under load the
-- range shrinks, never the count (Aidan: shrink range / draw distance, not near-player counts)
function S.near_set_cap_range_hysteresis()
  local tiers = require('hwTraffic/tiers')
  local config = require('hwTraffic/config')
  local T0 = tiers.new()
  local all = {}
  for i = 1, 40 do
    local c = { id = i, tier = 'micro', len = 4.6 }
    all[#all + 1] = { car = c, cwId = 'A', x = 0, y = i * 5, z = 0 }   -- 5 m apart ahead of the camera
  end
  local cam = { x = 0, y = 0, z = 1.2, fx = 0, fy = 1, fz = 0, cosHalfFov = 0.5 }
  tiers.updatePuppets(T0, { all = all, cam = cam, player = { cw = 'A' } })
  local near = tiers.updateNear(T0, nil, 1.0)
  T.eq(T0.nNear, config.v.nearCap, 'capped at nearCap')
  for c in pairs(near) do T.ok(c.id <= config.v.nearCap, 'nearest first: ' .. c.id) end
  -- a short range takes fewer, nearest first
  local near2 = tiers.updateNear(T0, nil, 48 / config.v.nearRange_m)                        -- 160 x 0.3 = 48 m
  T.eq(T0.nNear, 9, 'range scale shrinks the range: cars at 5..45 m')
  for c in pairs(near2) do T.ok(c.id <= 9, 'within 48 m') end
  -- hysteresis: a near car at 50 m keeps LOD 0 (48 m x 1.15 = 55.2 m), a new one at 55 m does not get it
  for _, e in ipairs(all) do e.car.tier = near2[e.car] and 'near' or 'puppet' end
  all[10].car.tier = 'near'
  tiers.updatePuppets(T0, { all = all, cam = cam, player = { cw = 'A' } })
  local near3 = tiers.updateNear(T0, nil, 48 / config.v.nearRange_m)
  T.ok(near3[all[10].car], 'the car at 50 m keeps its model inside the hysteresis')
  T.ok(not near3[all[11].car], 'the one at 55 m does not get one')
  -- a car the model cannot draw (the semi) stays LOD 1 and leaves the slot to the next
  local near4 = tiers.updateNear(T0, function(c) return c.id ~= 1 end, 1.0)
  T.ok(not near4[all[1].car] and T0.nNear == config.v.nearCap, 'semi skipped, cap still filled')
  -- cars just demoted from soft body keep LOD 0 and count against the cap (0.8.0-test in game: 21 of 20)
  local far = { all[39].car, all[40].car }
  local near5 = tiers.updateNear(T0, nil, 1.0, far)
  T.ok(near5[far[1]] and near5[far[2]], 'kept cars stay LOD 0')
  T.eq(T0.nNear, config.v.nearCap, 'and the cap still holds')
  -- the presets set the count, auto mode never trims it
  config.applyPreset('Low')
  T.eq(config.nearBudget(), 10, 'Low preset')
  config.auto.scale = 0.2
  T.eq(config.nearBudget(), 10, 'auto mode does not trim LOD 0')
  config.auto.scale = 1
  config.applyPreset(config.DEFAULT_PRESET)
end

-- the swap prefers the soft body of exactly the model and config the car is drawn with
function S.match_prefers_the_same_simplified_config()
  local match = require('hwTraffic/match')
  local shapes = require('hwTraffic/shapes')
  local vr
  for _, x in ipairs(shapes.VARIANTS) do if x.name == 'sedan' then vr = x end end
  local car = { id = 1, variant = vr, len = vr.len, body = 1, color = { 0.5, 0.1, 0.1 },
    near = { config = 'pessima_b', model = 'simple_traffic' } }
  local a = { variant = vr, len = vr.len, height = vr.height, state = 'standby', model = 'simple_traffic', config = 'pessima_a',
    color = { 0.5, 0.1, 0.1 } }
  local b = { variant = vr, len = vr.len, height = vr.height, state = 'parked', model = 'simple_traffic', config = 'pessima_b',
    color = { 0.9, 0.9, 0.9 } }
  T.eq(match.best(car, { a, b }), b, 'same config wins over paint and standby')
  car.near = nil
  T.eq(match.best(car, { a, b }), a, 'without LOD 0 the old rules hold')
end

function S.place_puts_the_box_centre_on_the_car()
  local nm = require('hwTraffic/nearmodels')
  local sh = { cx = 0.1, cy = 0.2, minZ = -0.05 }
  for _, h in ipairs({ { 0, 1 }, { 1, 0 }, { 0.6, -0.8 } }) do
    local dx, dy = h[1], h[2]
    local ox, oy, oz, fx, fy = nm.place(sh, 100, 50, 10, dx, dy, 1, false)
    T.near(fx, -dx, 1e-9, 'the model faces -Y: its +Y points back'); T.near(fy, -dy, 1e-9, 'fy')
    -- the model point (cx, cy) through quatFromDir(f): +X -> (fy, -fx), +Y -> f
    local wx = ox + sh.cx * fy + sh.cy * fx
    local wy = oy + sh.cx * -fx + sh.cy * fy
    T.near(wx, 100, 1e-9, 'centre x'); T.near(wy, 50, 1e-9, 'centre y')
    T.near(oz, 10.05, 1e-9, 'bottom on the ground')
  end
end

-- chaos-i405 2026-12-03: the first object of a model file built mid-drive cost 340-490 ms in one frame. A shape not
-- loaded yet is not drawn; it is loaded one at a time when the game is paused or the player has stopped CALM_S.
function S.unloaded_shape_waits_for_a_calm_moment()
  local config = require('hwTraffic/config')
  local nearmodels = require('hwTraffic/nearmodels')
  local was = config.t.loadShapesAnytime
  config.t.loadShapesAnytime = false
  nearmodels.loaded, nearmodels.pending = {}, {}
  local made = {}
  local prewarm = nearmodels.prewarm
  nearmodels.prewarm = function(shape) made[#made + 1] = shape; nearmodels.loaded[shape] = true; return true end
  T.ok(not nearmodels.ready('/a.dae'), 'not loaded: not drawn')
  T.ok(nearmodels.pending['/a.dae'], 'and wanted')
  T.eq(nearmodels.loadPending(false, 30, 10), nil, 'driving: nothing loaded')
  T.eq(nearmodels.loadPending(false, 0.1, 11), nil, 'just stopped: not yet')
  T.eq(nearmodels.loadPending(false, 0.1, 12.6), '/a.dae', 'stopped 1.6 s: loaded')
  T.ok(nearmodels.ready('/a.dae'), 'then drawn')
  nearmodels.ready('/b.dae')
  T.eq(nearmodels.loadPending(false, 20, 13), nil, 'moving again: the calm time starts over')
  T.eq(nearmodels.loadPending(true, 20, 13.1), '/b.dae', 'paused: loaded at once')
  T.eq(#made, 2, 'one load per call')
  nearmodels.prewarm = prewarm
  config.t.loadShapesAnytime = was
end

-- ------------------------------------------------------------------ the whole thing on the fake engine
function S.z_lod0_runs_on_fake_engine()
  local E = require('engine_stub')
  local config = require('hwTraffic/config')
  local diag = require('hwTraffic/diag')
  config.t.autoLoad = false
  config.t.loadShapesAnytime = true     -- the gate has its own test (unloaded_shape_waits_for_a_calm_moment)
  config.t.worldTraffic = false     -- the takeover path (E.spawnTraffic); test_worldtraffic covers the game traffic
  -- the game's simplified traffic vehicle: configs per body, a body .dae each (all variants inside), traffic_common
  local dir = '/vehicles/simple_traffic/'
  local bodies = { pessima = 'Sedan', bastion = 'Sedan', fullsize_body = 'Sedan', covet_body = 'Hatchback', roamer = 'SUV',
    pickup_single = 'Pickup', pickup_crew = 'Pickup', van = 'Van', lansdale = 'Minivan', etk800_wagon = 'Wagon' }
  local half = { Sedan = { 0.92, 2.35, 0.72 }, Hatchback = { 0.84, 2.0, 0.73 }, SUV = { 0.95, 2.4, 0.92 },
    Pickup = { 1.0, 2.8, 0.94 }, Van = { 1.0, 2.68, 1.04 }, Minivan = { 0.96, 2.52, 0.87 }, Wagon = { 0.91, 2.42, 0.73 } }
  local configs = {}
  local cfgBody = {}
  for b, style in pairs(bodies) do
    for _, sfx in ipairs({ '_a', '_b', '_a_parked' }) do
      local name = b .. sfx
      E.files[dir .. name .. '.pc'] = { parts = { simple_traffic_model = 'simple_traffic_' .. b } }
      configs[name] = { style = style, half = half[style] }
      cfgBody[name] = b
    end
    E.files[dir .. 'traffic_' .. b .. '.dae'] = bodyDae(b)
  end
  E.files[dir .. 'traffic_common.dae'] = dae({ { 'traffic_common_disc' }, { 'traffic_common_caliper' } })
  E.models.simple_traffic = { style = 'Sedan', half = { 0.92, 2.35, 0.72 }, configs = configs }
  E.vdataFor = function(v)
    local cfg = v.partConfig and v.partConfig:match('([^/]+)%.pc$')
    return cfg and vdataOf(cfgBody[cfg]) or nil
  end
  local main = require('hwTraffic/main')
  local real = require('hwTraffic/real')
  local fleet = require('hwTraffic/fleet')
  local nearmodels = require('hwTraffic/nearmodels')
  local nearbuild = require('hwTraffic/nearbuild')
  local puppets = require('hwTraffic/puppets')
  for _, m in ipairs({ 'overlays', 'debugui', 'probes', 'scenarios', 'recorder', 'impostors', 'corridorLoad' }) do require('hwTraffic/' .. m) end
  local allowedNil = { beamngEarth_api = true, hwTraffic_main = true, hwTrafficVE = true }
  setmetatable(_G, {
    __newindex = function(t, k, v) error('global write: ' .. tostring(k), 2) end,
    __index = function(t, k) if allowedNil[k] then return nil end; error('undefined global read: ' .. tostring(k), 2) end,
  })
  main.onExtensionLoaded()
  -- (our build: after the saved config is read; the swap count is noisy, the reckless mix-in has test_ours_drivers)
  config.v.recklessExtra = 0
  E.player = E.newVehicle(vec3(1.8, 0, 0.5), vec3(0, 1, 0), 27)
  E.spawnTraffic(12)
  local maxNear, sawNear, sawBoth = 0, 0, false
  local function step(f)
    E.frame = f
    local dt = E.dt
    for _, v in pairs(E.vehicles) do
      if v.active then
        if v ~= E.player and v.ai == 'path' and v.aiSpeed then
          local sp = v.vel:length()
          local ns = sp + math.max(-4 * dt, math.min(2 * dt, math.min(v.aiSpeed, 40) - sp))
          v.vel = v.dir * ns
        end
        v.pos = v.pos + v.vel * dt
      end
      if v.resetAt and f >= v.resetAt then v.resetAt = nil; main.onVehicleResetted(v.id) end
    end
    if f == 30 then T.ok(main.buildHere(8000, 3000), 'corridor built') end
    main.onUpdate(dt, dt, dt)
    local S2 = main.S
    local n = 0
    for _ in pairs(S2.nearSet or {}) do n = n + 1 end
    maxNear = math.max(maxNear, n)
    if n > 0 then sawNear = sawNear + 1 end
    -- a car is drawn by exactly one of LOD 0 / LOD 1
    for c in pairs(S2.nearSet or {}) do
      if puppets.byCar[c] then sawBoth = true end
    end
  end
  for f = 1, 60 * 150 do step(f) end
  for name, t in pairs(diag.timers) do
    if (t.errors or 0) > 0 then
      local lines = {}
      for _, l in ipairs(diag.recentLog(200)) do if l and l.lvl == 'E' then lines[#lines + 1] = l.mod .. ': ' .. l.msg end end
      error(string.format('module %s had %d errors; last: %s', name, t.errors, lines[#lines] or '?'))
    end
  end
  -- the soft-body pool is the simplified traffic models (the semi stays a full model)
  T.eq(fleet.state, 'ready', 'pool spawned')
  local nSimple = 0
  for _, e in ipairs(real.pool) do
    if e.own and e.model == 'simple_traffic' then nSimple = nSimple + 1 end
    if e.own then T.ok(not (e.config and e.config:find('parked')), 'never a parked twin') end
  end
  T.eq(nSimple, config.v.poolSize - (config.t.semis and 1 or 0), 'every pool car but a semi is a simplified traffic model: ' .. nSimple)
  -- one trimmed model file per config, in the user folder, without the other variants
  T.ok(nearbuild.stats.built >= 8, 'LOD 0 models built: ' .. nearbuild.stats.built)
  T.eq(nearbuild.stats.failed, 0, 'none failed: ' .. tostring(next(nearbuild.why)))
  local nFiles = 0
  for path, data in pairs(E.files) do
    if path:find('^/settings/hwTraffic/near/') then
      nFiles = nFiles + 1
      T.ok(not data:find('bumper_F_alt', 1, true) and not data:find('wheels_02a', 1, true) and not data:find('_dmg', 1, true),
        'only the config\'s own parts: ' .. path)
      T.ok(data:find('wheels_01a', 1, true) and data:find('traffic_common_disc', 1, true), 'wheels and discs placed: ' .. path)
    end
    T.ok(not path:find('^/vehicles/') or type(data) ~= 'string' or not data:find('hwTraffic', 1, true), 'game files untouched')
  end
  T.eq(nFiles, nearbuild.stats.built, 'one file per config')
  -- LOD 0 drawn, within its cap, never together with LOD 1 for the same car
  T.ok(sawNear > 100, 'LOD 0 cars on screen in ' .. sawNear .. ' frames')
  T.ok(maxNear <= config.v.nearCap, 'at most nearCap: ' .. maxNear)
  T.ok(not sawBoth, 'a car is never LOD 0 and LOD 1 at once')
  T.ok(nearmodels.stats.objects > 0, 'LOD 0 objects: ' .. nearmodels.stats.objects)
  for shape, p in pairs(nearmodels.pool) do T.ok(#p <= config.v.nearCap + 2, 'objects per model file stay bounded: ' .. shape .. ' ' .. #p) end
  for _, it in ipairs(nearmodels.pool[next(nearmodels.pool)]) do
    local o = scenetree.findObjectById(it.id)
    T.ok(o.fields.shapeName:find('^/settings/hwTraffic/near/'), 'objects use the built files, never the game\'s own path')
  end
  -- swaps out of LOD 0 take the soft body of the same config
  local same, fromNear = 0, 0
  for _, r in ipairs(real.swaps) do
    if r.dir == 'in' and r.tier == 'near' then
      fromNear = fromNear + 1
      if r.nearCfg == r.cfg then same = same + 1 end
    end
  end
  T.ok(fromNear > 0, 'swaps from LOD 0 to the soft body happen: ' .. fromNear)
  T.ok(same >= fromNear * 0.6, string.format('most take the same config: %d of %d', same, fromNear))
  print(string.format('      LOD 0: %d built, max %d on screen, %d objects, swaps from LOD 0 %d (same config %d)',
    nearbuild.stats.built, maxNear, nearmodels.stats.objects, fromNear, same))
  -- the same in heavy use: with the player parked, cars pass close in the next lane and are swapped in view (forced),
  -- the case the game showed (45 % same config at pool 17, 2026-12-02). Pool 24 + load-aware pick: about 85 %.
  local n0, s0 = real.stats.nearSwaps or 0, real.stats.nearSame or 0
  E.player.vel = vec3(0, 0, 0)
  -- 4 min, then a minute at a time up to 8 min until there are enough swaps for the share below to mean something.
  -- (2026-12-06: in 4 min the count swings 6-20 between runs on the same code (pairs() order in the fake engine), and
  -- the slower CI runner fell under the bar on PR 114 and on its base; the bar itself is unchanged)
  local fr = 60 * 150
  for _ = 1, 60 * 240 do fr = fr + 1; step(fr) end
  local nS, sS = (real.stats.nearSwaps or 0) - n0, (real.stats.nearSame or 0) - s0
  local mins = 4
  while nS <= 10 and mins < 8 do
    for _ = 1, 60 * 60 do fr = fr + 1; step(fr) end
    mins = mins + 1
    nS, sS = (real.stats.nearSwaps or 0) - n0, (real.stats.nearSame or 0) - s0
  end
  -- 0.8.2: soft body from 4.5 s (was 7 s), so fewer swaps happen in the same 4 min (36 in the run that set this)
  T.ok(nS > 10, string.format('swaps from LOD 0 with the player parked: %d in %d min', nS, mins))
  -- 2026-12-03: 0.7 -> 0.65. Since the road-graph gap check (navgap) and the 3D stub road lookup more cars are routed
  -- and swapped, and runs land at 68-72 % (19 of 28, 23 of 33): the old bar failed one run in three on noise
  T.ok(sS >= nS * 0.65, string.format('parked: the exact model %d of %d', sS, nS))
  print(string.format('      parked %d min: %d swaps from LOD 0, %d the exact model; %d re-picks out of view', mins, nS,
    sS, nearmodels.stats.relooks))
  -- switch off: no LOD 0 cars after the next selection
  config.t.nearTier = false
  for _ = 1, 30 do fr = fr + 1; step(fr) end
  local n = 0
  for _ in pairs(main.S.nearSet) do n = n + 1 end
  T.eq(n, 0, 'switch off: LOD 1 only')
  T.eq(nearmodels.stats.shown, 0, 'nothing drawn by LOD 0')
end

-- 2026-12-03 chaos-i405: LOD 0 models of 14-16 MB were indexed / assembled in one go (frames of 100-220 ms). Inside
-- the coroutine nearbuild names, daetrim yields once its slice is spent, and the result is the same.
function S.collada_index_and_build_yield_inside_the_build_job_only()
  local d = require('hwTraffic/daetrim')
  local xml = bodyDae('pessima')
  local straight = d.index(xml)
  local co
  local yields = 0
  co = coroutine.create(function()
    local ix = d.index(xml)
    local text = d.build({ { ix = ix, mesh = 'traffic_pessima_body' }, { ix = ix, mesh = 'traffic_pessima_tires_01a' } })
    return ix, text
  end)
  d.sliceCo, d.sliceMs = co, -1          -- every tick yields (the tiny file is parsed within one clock tick)
  local ok, ix, text = coroutine.resume(co)
  while ok and coroutine.status(co) ~= 'dead' do
    yields = yields + 1
    d.sliceStart()
    ok, ix, text = coroutine.resume(co)
  end
  d.sliceCo, d.sliceMs = nil, nil
  T.ok(ok, 'no error: ' .. tostring(ix))
  T.ok(yields > 3, 'it yielded (' .. yields .. ' times)')
  T.eq(#ix.nodeList, #straight.nodeList, 'the same nodes as in one go')
  T.ok(text and text:find('f1_traffic_pessima_body-mesh', 1, true), 'built')
  -- outside the build job (no slice coroutine) it runs straight through
  d.sliceMs = -1
  T.eq(#d.index(xml).nodeList, #straight.nodeList, 'no yield outside the job')
  d.sliceMs = nil
end

-- #68 (player: "LOD van boxy"): a van's LOD 1 gets twice a car's triangles, a car keeps the base budget
function S.lod1_budget_grows_with_the_body()
  local nb = require('hwTraffic/nearbuild')
  local cfgm = require('hwTraffic/config')
  local base = cfgm.v.lod1Tris
  T.eq(nb.lod1Target('van_beamcom'), base * 2, 'van: double')
  T.eq(nb.lod1Target('pickup_d35'), math.floor(base * 1.5 + 0.5), 'pickup: 1.5x')
  T.eq(nb.lod1Target('covet_base'), base, 'small car: the base budget')
  T.eq(nb.lod1Target(nil), base, 'no name: the base budget')
end

return S
