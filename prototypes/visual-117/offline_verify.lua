-- 离线语法与全链路逻辑干跑验证（零触碰编辑器与 git 追踪文件）
local function check_syntax(path)
  local chunk, err = loadfile(path)
  assert(chunk, "Lua syntax error in " .. path .. ": " .. tostring(err))
  print("SYNTAX OK: " .. path)
end

check_syntax("tmp/proto-117/editor_ab.lua")
check_syntax("tmp/proto-117/playtest_client_probe.lua")
check_syntax("tmp/proto-117/playtest_server_probe.lua")

-- ==================== 1. 构造 Mock 环境干跑 editor_ab.lua 全分支 ====================
local function vec3_mt()
  local mt = {}
  mt.__add = function(a, b) return setmetatable({ x = a.x + b.x, y = a.y + b.y, z = a.z + b.z }, mt) end
  mt.__sub = function(a, b) return setmetatable({ x = a.x - b.x, y = a.y - b.y, z = a.z - b.z }, mt) end
  mt.__mul = function(a, b)
    if type(b) == "number" then return setmetatable({ x = a.x * b, y = a.y * b, z = a.z * b }, mt) end
    return setmetatable({ x = a * b.x, y = a * b.y, z = a * b.z }, mt)
  end
  return mt
end
local V3MT = vec3_mt()
_G.Vector3 = { New = function(x, y, z) return setmetatable({ x = x or 0, y = y or 0, z = z or 0 }, V3MT) end }
_G.Vector2 = { New = function(x, y) return { x = x or 0, y = y or 0 } end }
_G.Color3 = { FromRGB = function(r, g, b) return { r = r / 255, g = g / 255, b = b / 255 } end }
_G.Color = { New = function(r, g, b, a) return { r = r, g = g, b = b, a = a or 255 } end }
_G.MaterialParam = { New = function() return {} end }
_G.CFrame = {
  New = function(p) return { Position = p } end,
  LookAt = function(eye, target) return { eye = eye, target = target } end,
  LookAlong = function(p, dir) return { Position = p, LookVector = dir } end,
}
local QMT = {
  __mul = function(_, v) return v end,
}
_G.Quaternion = {
  New = function(x, y, z, w) return setmetatable({ x = x, y = y, z = z, w = w }, QMT) end,
}

local function make_node(kind, name, parent)
  local n = {
    Name = name,
    _kind = kind,
    _children = {},
    _props = { ModelVisible = true, CastShadow = true, PhysicsActive = false, CanCollide = false, CanQuery = false, IsStaticOptimization = true },
    _attrs = {},
    _pos = Vector3.New(0, 0, 0),
    _scale = Vector3.New(1, 1, 1),
    _rot = Quaternion.New(0, 0, 0, 1),
    Parent = nil,
  }
  function n:GetUnitType() return self._kind end
  function n:GetChildren()
    local copy = {}
    for i, c in ipairs(self._children) do copy[i] = c end
    return copy
  end
  function n:GetDescendants()
    local list = {}
    local function rec(u)
      for _, c in ipairs(u._children) do
        list[#list + 1] = c
        rec(c)
      end
    end
    rec(self)
    return list
  end
  function n:FindFirstChild(cname)
    for _, c in ipairs(self._children) do if c.Name == cname then return c end end
    return nil
  end
  function n:SetParent(p)
    if self.Parent then
      for i, c in ipairs(self.Parent._children) do
        if c == self then table.remove(self.Parent._children, i) break end
      end
    end
    self.Parent = p
    if p then p._children[#p._children + 1] = self end
  end
  function n:RemoveFromParent() self:SetParent(nil) end
  function n:Destroy()
    self._destroyed = true
    self:SetParent(nil)
  end
  function n:GetProperty(k) return self._props[k] end
  function n:SetProperty(k, v) self._props[k] = v end
  function n:AddAttribute(k, v) self._attrs[k] = v end
  function n:GetAttribute(k) return self._attrs[k] end
  function n:GetPosition() return self._pos end
  function n:SetPosition(p) self._pos = p end
  function n:GetScale() return self._scale end
  function n:SetScale(s) self._scale = s end
  function n:GetRotation() return self._rot end
  function n:SetRotation(r) self._rot = r end
  if parent then n:SetParent(parent) end
  return n
end

-- 构建模拟世界树（含 绕岛试航水面/水体材质、sea_environment 22件、海岛2 5岩/40干/8冠/15花草 + AG5 84后代）
local mockWorld = make_node("World", "World")
function mockWorld:CreateUnit(kind, props)
  local u = make_node(kind, props and props.Name or kind, nil)
  if kind == "RenderUnit" or kind == "Folder" then u:SetParent(self) end
  return u
end
function mockWorld:CaptureScreenshot(opts)
  return (opts.DirPath or "tmp") .. "/mock_shot.png"
end

local water = make_node("RenderUnit", "绕岛试航水面", mockWorld)
local su = make_node("SkinUnit", "水体材质", water)
su:SetProperty("MaterialParam", { MaterialRippleDensity = 1.15, MaterialReflectStrength = 0.68 })
local seaEnv = make_node("Folder", "sea_environment", mockWorld)
make_node("RenderUnit", "seabed_deep", seaEnv)
make_node("RenderUnit", "shoal_island_ag5", seaEnv)
for i = 1, 4 do make_node("RenderUnit", "shoal_harbor_" .. i, seaEnv) end

local island2 = make_node("ModelUnit", "海岛2", mockWorld)
local ag5 = make_node("ModelUnit", "AG5", island2)
local trunkF1 = make_node("Folder", "树干碰撞", island2)
local trunkF2 = make_node("Folder", "树干碰撞", ag5)

local treePos = {
  { "01_棕榈树33", 147, 156, island2, trunkF1 },
  { "05_棕榈树34_1", 153, 156, island2, trunkF1 },
  { "10_棕榈树34", 144, 153, island2, trunkF1 },
  { "05_棕榈树3205", 156, 153, ag5, trunkF2 },
  { "10_椰子树77", 144, 147, ag5, trunkF2 },
  { "12_棕榈树3204", 156, 147, ag5, trunkF2 },
  { "06_椰子树76", 147, 144, ag5, trunkF2 }, -- tree 7 (blocks shot3)
  { "09_椰子树78", 153, 144, ag5, trunkF2 },
}
for _, t in ipairs(treePos) do
  local cr = make_node("WorldUnit", t[1], t[4])
  cr:SetPosition(Vector3.New(t[2], 0.28, t[3]))
  cr:SetProperty("Size", Vector3.New(3, 8.5, 3))
  if t[4] == ag5 then make_node("PresetLink", "pl", cr) end
  for seg = 1, 5 do
    local st = make_node("WorldUnit", t[1] .. "_树干_" .. seg, t[5])
    st:SetPosition(Vector3.New(t[2], 0.28 + (seg - 1) * 1.4, t[3]))
    st:SetProperty("PhysicsActive", true)
    st:SetProperty("CanCollide", true)
    st:SetProperty("CanQuery", true)
    st:SetProperty("ModelVisible", false)
    st:SetProperty("Size", Vector3.New(1.1, 1.5, 1.1))
    if t[5] == trunkF2 then make_node("PresetLink", "pl", st) end
  end
end
for i = 1, 4 do
  local r = make_node("WorldUnit", "0" .. i .. "_绿地岩石", island2)
  r:SetPosition(Vector3.New(150, 0, 150))
  r:SetProperty("PhysicsActive", true)
  r:SetProperty("CanCollide", true)
  r:SetProperty("CanQuery", true)
end
local r5 = make_node("WorldUnit", "01_海岛石头", ag5)
r5:SetPosition(Vector3.New(150, 0, 150))
r5:SetProperty("PhysicsActive", true)
r5:SetProperty("CanCollide", true)
r5:SetProperty("CanQuery", true)
make_node("PresetLink", "pl", r5)

-- 5 株海岛2花草 + 10 株 AG5 花草（补足 AG5 正好 84 后代）
local topFlowers = {
  { "02_灌木0", 154.2, 154.5 }, { "06_灌木1", 145.0, 154.7 },
  { "08_玫瑰花丛1", 154.6, 145.6 }, { "11_三叶草0", 145.8, 145.5 }, { "12_玫瑰花丛0", 147.8, 154.7 },
}
for _, f in ipairs(topFlowers) do
  local u = make_node("WorldUnit", f[1], island2)
  u:SetPosition(Vector3.New(f[2], 0.35, f[3]))
end
for i = 1, 10 do
  local u = make_node("WorldUnit", string.format("%02d_草丛%d", i, i), ag5)
  u:SetPosition(Vector3.New(150 + (i - 5), 0.35, 146 + (i % 3)))
  make_node("PresetLink", "pl", u)
end
-- 补齐 AG5 精确 84 后代（trunkF2 1 + 5冠*2 + 25干*2 + 1岩*2 + 10草*2 = 83，再加 1 PresetLink）
make_node("PresetLink", "pl_trunk", trunkF2)
assert(#ag5:GetDescendants() == 84, "mock AG5 desc = " .. #ag5:GetDescendants())

_G.editor = {
  GetService = function(_, svc)
    if svc == "World" then return mockWorld end
    if svc == "DebugService" then
      return { GetUnitCollisionExtent = function() return { 1.1, 1.5, 1.1 } end }
    end
  end,
}

local tplFile = assert(io.open("tmp/proto-117/editor_ab.lua", "rb"))
local tplSrc = tplFile:read("*a")
tplFile:close()

local function run_action(act, var, cl)
  local code = tplSrc
    :gsub("__ACTION__", act)
    :gsub("__VARIANT__", var or "BEAM_0")
    :gsub("__CLUTTER__", cl or "NONE")
    :gsub("__BEAM_MODE__", "combo_cyl_fx")
    :gsub("__RING_MODE__", "mesh_59269")
    :gsub("__CROWN_TOP_Y__", "8.8")
    :gsub("__OUTDIR__", "tmp/proto-117/shots")
  local fn = assert(load(code, "editor_ab:" .. act))
  return fn()
end

print("MOCK INVENTORY:", (run_action("INVENTORY"):match("SUMMARY[^\n]+")))
print("MOCK CALIB:", run_action("PREP_CALIB"))
print("MOCK CHEST B/LIGHT:", run_action("PREP_CHEST", "BEAM_B", "LIGHT"))
print("MOCK CHEST B/FULL:", run_action("PREP_CHEST", "BEAM_B", "FULL"))
print("MOCK SHOTS:", run_action("CHECK_SHOTS", "BEAM_B", "FULL"))
print("MOCK BOTTLE B:", run_action("PREP_BOTTLE", "RING_B"))
print("MOCK BOTTLE C:", run_action("PREP_BOTTLE", "RING_C"))
local restored = run_action("RESTORE")
print("MOCK RESTORE:", restored)
assert(restored:find("RESTORED=true", 1, true) and restored:find("has_visual=false", 1, true)
  and restored:find("vis_flowers=15/15", 1, true), "restore verification failed: " .. restored)

-- ==================== 2. 干跑 playtest_client_probe.lua 对真实 reward_presenter 的包装 ====================
local rpWorld = { _children = {} }
function rpWorld:GetServerTime() return 100 end
function rpWorld:GetChildren() return self._children end
function rpWorld:CreateUnit(kind, props)
  local u = {
    Kind = kind,
    Name = props and props.Name or kind,
    Position = props and props.Position,
    Scale = props and props.Scale,
    Visible = true,
    Parent = nil,
  }
  local function detach_from_world(t)
    for i, c in ipairs(rpWorld._children) do
      if c == t then table.remove(rpWorld._children, i) break end
    end
  end
  local mt = {
    __newindex = function(t, k, v)
      if k == "Parent" then
        detach_from_world(t)
        rawset(t, "Parent", v)
        if v == rpWorld then rpWorld._children[#rpWorld._children + 1] = t end
      else
        rawset(t, k, v)
      end
    end,
  }
  setmetatable(u, mt)
  function u:RemoveFromParent() detach_from_world(self); rawset(self, "Parent", nil) end
  function u:Destroy() self._destroyed = true; detach_from_world(self); rawset(self, "Parent", nil) end
  return u
end

local reward_presenter = require("client.host.reward_presenter")
local pres = reward_presenter.new({ world = rpWorld })
local hbCallbacks = {}
_G.game = {
  GetService = function(_, s)
    if s == "RunService" then
      return {
        IsStudio = function() return true end,
        IsClient = function() return true end,
        Heartbeat = {
          Connect = function(_, cb)
            hbCallbacks[#hbCallbacks + 1] = cb
            return { Disconnect = function() end }
          end,
        },
      }
    elseif s == "World" then return rpWorld
    elseif s == "ProfileService" then
      return { GetSceneProfileData = function() return { prim_num = 1920, dp_num = 4, fx_dp_num = 1, render_rate = 60 } end }
    elseif s == "CameraService" then
      return { LiveCamera = { Yaw = 0, Pitch = -18 } }
    end
  end,
}
package.loaded["client.main"] = { rewardPresenter = pres }

local clientProbeFn = assert(loadfile("tmp/proto-117/playtest_client_probe.lua"))
clientProbeFn()
local cp = package.loaded["client.main"].proto117Client
assert(cp, "proto117Client missing")

-- 模拟宝箱创建 -> 击破熄灭 -> 刷新重亮
pres:on_area_changed(nil, {
  ["c1"] = { kind = "pickup", id = "c1", item = "chest", batch = 1, position = { x = 150, y = 1.2, z = 150 } },
})
assert(cp.inspect():find("chests=1|bottles=0|activeBeacons=1|worldChestFx=1|worldBottleFx=0|orphan=0", 1, true), "chest lit failed")

pres:on_area_changed(nil, {})
assert(cp.inspect():find("chests=0|bottles=0|activeBeacons=0|worldChestFx=0|worldBottleFx=0|orphan=0", 1, true), "chest off failed")

pres:on_area_changed(nil, {
  ["c2"] = { kind = "pickup", id = "c2", item = "chest", batch = 2, position = { x = 150, y = 1.2, z = 150 } },
})
assert(cp.inspect():find("chests=1|bottles=0|activeBeacons=1|worldChestFx=1|worldBottleFx=0|orphan=0", 1, true), "chest relit failed")

-- 模拟 50 只漂流瓶同时在线 -> 性能采样 -> 全量清除零孤儿
local objs50 = {
  ["c2"] = { kind = "pickup", id = "c2", item = "chest", batch = 2, position = { x = 150, y = 1.2, z = 150 } },
}
for i = 1, 50 do
  objs50["b" .. i] = { kind = "pickup", id = "b" .. i, item = "bottle", batch = i, position = { x = 150 + i, y = 0, z = 75 } }
end
pres:on_area_changed(nil, objs50)
assert(cp.inspect():find("chests=1|bottles=50|activeBeacons=51|worldChestFx=1|worldBottleFx=50|orphan=0", 1, true), "50 bottles failed")

cp.start_perf("mock_50")
for _ = 1, 60 do hbCallbacks[1](1 / 60) end
local perfLine = cp.stop_perf()
assert(perfLine:find("avg_fps=60.00", 1, true) and perfLine:find("prim_avg=1920", 1, true), "perf failed: " .. perfLine)

pres:on_area_changed(nil, {})
assert(cp.inspect():find("chests=0|bottles=0|activeBeacons=0|worldChestFx=0|worldBottleFx=0|orphan=0", 1, true), "clear50 orphan failed")

local un = cp.uninstall()
assert(un:find("orphan=0", 1, true) and rawget(pres, "_create_model") == nil, "uninstall failed")
print("ALL OFFLINE CHECKS PASSED")

