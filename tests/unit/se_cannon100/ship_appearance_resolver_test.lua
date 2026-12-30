local migrated_manifest = require("common.assets.migrated_manifest")
local ship_appearance_resolver = require("client.rules.ship_appearance_resolver")

local make_pending = require("tests.support.pending_ship")

describe("client.rules.ship_appearance_resolver", function()
  it("默认加载水线已校准的战舰Lv1，使用船舵后站位和右舷中炮口", function()
    local plan = ship_appearance_resolver.resolve()
    local visual = migrated_manifest.SHIP_VISUAL_SCALE
    assert.are.equal("preset", plan.mode)
    assert.are.equal("ship_preset:ship_lv1", plan.adapterId)
    assert.are.equal(require("data.ModelPrefab")["战舰Lv1"], plan.presetUri)
    assert.is_near(visual, plan.scale, 1e-12)
    assert.are.equal(0, plan.localYawDeg)
    assert.are.same({ x = 0, y = 0, z = 0 }, plan.localOffset)
    assert.is_near(0, plan.deckOffset.x, 1e-12)
    assert.is_near(0.60 * visual, plan.deckOffset.y, 1e-12)
    assert.is_near(-1.57 * visual, plan.deckOffset.z, 1e-12)
    assert.is_near(1.10 * visual, plan.muzzleOffset.x, 1e-12)
    assert.is_near(0.32 * visual, plan.muzzleOffset.y, 1e-12)
    assert.is_near(0, plan.muzzleOffset.z, 1e-12)
  end)

  it("装配前拒绝非法标定，十杀缩放也能回退到默认甲板", function()
    local entry = migrated_manifest.get_entry("ship_lv1")
    entry.calibration.deckOffset.y = "bad"
    local plan = ship_appearance_resolver.resolve({ manifest = { entry }, tenKillScaled = true })
    assert.are.equal("simplified_hull", plan.adapterKind)
    assert.are.equal("invalid_calibration", plan.fallbackReason)
    assert.is_nil(plan.presetUri)
    assert.is_near(1.6 * 1.5 ^ (1 / 3), plan.deckOffset.y, 1e-9)

    entry.calibration = nil
    assert.are.equal("simplified_hull", ship_appearance_resolver.resolve({ manifest = { entry } }).adapterKind)
  end)

  it("未迁入的船只回退到简化船体与默认甲板站位", function()
    local pendingManifest = make_pending(migrated_manifest.get_manifest(), "ship_lv2")
    local plan = ship_appearance_resolver.resolve({ shipKey = "ship_lv2", manifest = pendingManifest })
    assert.are.equal("fallback_simplified", plan.mode)
    assert.are.equal("simplified_hull", plan.adapterKind)
    assert.are.equal("m0_simplified_hull", plan.adapterId)
    assert.are.equal("ship_lv2", plan.requestedKey)
    assert.is_nil(plan.resolvedKey)
    assert.are.equal("not_migrated", plan.fallbackReason)
    assert.is_nil(plan.presetUri)
    assert.is_near(1, plan.scale, 1e-12)
    assert.are.equal(0, plan.localYawDeg)
    assert.are.same({ x = 0, y = 0, z = 0 }, plan.localOffset)
    assert.is_near(0, plan.deckOffset.x, 1e-12)
    assert.is_near(1.6, plan.deckOffset.y, 1e-12)
    assert.is_near(0, plan.deckOffset.z, 1e-12)
  end)

  it("含样条的 migrated_with_gaps 船体仍解析为 preset 装配计划", function()
    local entry = migrated_manifest.get_entry("skin_07")
    local plan = ship_appearance_resolver.resolve({ shipKey = "skin_07" })
    assert.are.equal("preset", plan.mode)
    assert.are.equal("preset", plan.adapterKind)
    assert.are.equal("ship_preset:skin_07", plan.adapterId)
    assert.are.equal("skin_07", plan.resolvedKey)
    assert.are.equal(entry.prefabUri, plan.presetUri)
  end)

  it("未迁入皮肤只能选基础舰兜底", function()
    local manifest = make_pending(migrated_manifest.get_manifest(), "skin_04")
    local plan = ship_appearance_resolver.resolve({
      shipKey = "skin_04",
      fallbackShipKey = "skin_07",
      manifest = manifest,
    })
    assert.are.equal("simplified_hull", plan.adapterKind)
    assert.is_nil(plan.presetUri)
  end)

  it("已迁入战舰解析为 preset 装配计划，合并水线偏移至 localOffset.y 并透传偏航、缩放、甲板与炮口偏移", function()
    local visual = migrated_manifest.SHIP_VISUAL_SCALE
    local custom = migrated_manifest.get_manifest()
    local lv1, lv3
    for _, entry in ipairs(custom.entries) do
      if entry.key == "ship_lv1" then
        lv1 = entry
      elseif entry.key == "ship_lv3" then
        lv3 = entry
      end
    end

    lv1.status = "migrated"
    lv1.prefabId = 3001
    lv1.prefabUri = "map://preset/ship_lv1"
    lv1.collisionCleaned = true
    lv1.calibration = {
      waterlineOffsetY = -0.4,
      localOffset = { x = 0.1, y = 0.5, z = -0.2 },
      forwardYawDeg = -90,
      uniformScale = 0.25,
      deckOffset = { x = 1.0, y = 0.7, z = 0.3 },
      muzzleOffset = { x = 0.9, y = 0.5, z = 1.5 },
    }
    lv3.status = "migrated"
    lv3.prefabId = 3003
    lv3.prefabUri = "map://preset/ship_lv3"
    lv3.collisionCleaned = true

    local plan = ship_appearance_resolver.resolve({
      shipKey = "ship_lv1",
      manifest = custom,
    })
    assert.are.equal("preset", plan.mode)
    assert.are.equal("preset", plan.adapterKind)
    assert.are.equal("ship_preset:ship_lv1", plan.adapterId)
    assert.are.equal("ship_lv1", plan.resolvedKey)
    assert.are.equal("map://preset/ship_lv1", plan.presetUri)
    assert.are.equal(3001, plan.prefabId)
    assert.is_true(math.abs(plan.localOffset.x - 0.1 * visual) < 1e-12)
    assert.is_true(math.abs(plan.localOffset.y - 0.1 * visual) < 1e-12)
    assert.is_true(math.abs(plan.localOffset.z - (-0.2 * visual)) < 1e-12)
    assert.are.equal(-90, plan.localYawDeg)
    assert.is_near(0.25 * visual, plan.scale, 1e-12)
    assert.is_near(1.0 * visual, plan.deckOffset.x, 1e-12)
    assert.is_near(0.7 * visual, plan.deckOffset.y, 1e-12)
    assert.is_near(0.3 * visual, plan.deckOffset.z, 1e-12)
    assert.is_near(0.9 * visual, plan.muzzleOffset.x, 1e-12)
    assert.is_near(0.5 * visual, plan.muzzleOffset.y, 1e-12)
    assert.is_near(1.5 * visual, plan.muzzleOffset.z, 1e-12)

    make_pending(custom, "skin_07")
    local skinPlan = ship_appearance_resolver.resolve({
      shipKey = "skin_07",
      fallbackShipKey = "ship_lv3",
      manifest = custom,
    })
    assert.are.equal("preset", skinPlan.adapterKind)
    assert.are.equal("ship_lv3", skinPlan.resolvedKey)
    assert.are.equal("skin_07", skinPlan.fallbackFrom)
    assert.are.equal("skin_not_migrated", skinPlan.fallbackReason)
    assert.are.equal("map://preset/ship_lv3", skinPlan.presetUri)

    local scaledPlan = ship_appearance_resolver.resolve({
      shipKey = "ship_lv1",
      tenKillScaled = true,
      manifest = custom,
    })
    local k = migrated_manifest.TEN_KILL_LINEAR_SCALE
    local scaledFactor = visual * k
    assert.is_true(scaledPlan.tenKillScaled)
    assert.is_true(math.abs(scaledPlan.scale - 0.25 * scaledFactor) < 1e-12)
    assert.is_true(math.abs(scaledPlan.localOffset.y - 0.1 * scaledFactor) < 1e-12)
    assert.is_true(math.abs(scaledPlan.deckOffset.x - 1.0 * scaledFactor) < 1e-12)
    assert.is_true(math.abs(scaledPlan.muzzleOffset.z - 1.5 * scaledFactor) < 1e-12)
  end)

  it("resolve_deck_offset 合法时返回深拷贝，缺失或含非法数值时安全回退默认甲板高度", function()
    local valid = ship_appearance_resolver.resolve_deck_offset({
      deckOffset = { x = 1.2, y = 0.8, z = -0.5 },
    })
    assert.are.same({ x = 1.2, y = 0.8, z = -0.5 }, valid)

    local fallbackMissing = ship_appearance_resolver.resolve_deck_offset({})
    assert.are.same({ x = 0, y = 1.6, z = 0 }, fallbackMissing)

    local fallbackNaN = ship_appearance_resolver.resolve_deck_offset({
      deckOffset = { x = 0 / 0, y = 2.0, z = 0 },
    })
    assert.are.same({ x = 0, y = 1.6, z = 0 }, fallbackNaN)

    local fallbackInf = ship_appearance_resolver.resolve_deck_offset({
      deckOffset = { x = 0, y = math.huge, z = 0 },
    })
    assert.are.same({ x = 0, y = 1.6, z = 0 }, fallbackInf)
  end)

  describe("client.host.ship_presentation 消费清单装配计划", function()
    local hostGlobals = { "game", "CFrame", "Vector3", "Enums" }
    local savedGlobals

    before_each(function()
      savedGlobals = {}
      for _, key in ipairs(hostGlobals) do
        savedGlobals[key] = _G[key]
      end
    end)

    after_each(function()
      for _, key in ipairs(hostGlobals) do
        _G[key] = savedGlobals[key]
      end
    end)

    local function make_cframe(x, y, z, yawRad)
      local cf = {
        x = x or 0,
        y = y or 0,
        z = z or 0,
        yawRad = yawRad or 0,
      }
      cf.Position = { x = cf.x, y = cf.y, z = cf.z }
      cf.FuzzyEq = function(self, other, epsilon)
        if type(other) ~= "table" then return false end
        local limit = tonumber(epsilon) or 0
        return math.abs(self.x - (other.x or 0)) <= limit
          and math.abs(self.y - (other.y or 0)) <= limit
          and math.abs(self.z - (other.z or 0)) <= limit
          and math.abs(self.yawRad - (other.yawRad or 0)) <= limit
      end
      return setmetatable(cf, {
        __mul = function(lhs, rhs)
          local c = math.cos(lhs.yawRad)
          local s = math.sin(lhs.yawRad)
          -- 按 +Y 偏航角旋转局部偏移：+Z 为船头，右旋 +90° 指向 +X
          local rx = rhs.x * c + rhs.z * s
          local rz = -rhs.x * s + rhs.z * c
          return make_cframe(
            lhs.x + rx,
            lhs.y + rhs.y,
            lhs.z + rz,
            lhs.yawRad + (rhs.yawRad or 0)
          )
        end,
      })
    end

    local function install_host_stub(opts)
      local loadedUnits = opts and opts.loadedUnits or {}
      local shipUnit = opts and opts.shipUnit or nil
      local ships = opts and opts.ships

      _G.Vector3 = {
        New = function(x, y, z)
          return { x = x, y = y, z = z, _isVector3 = true }
        end,
      }
      _G.CFrame = {
        New = function(x, y, z)
          return make_cframe(x, y, z, 0)
        end,
        FromEulerAnglesYXZ = function(_pitch, yaw, _roll)
          return make_cframe(0, 0, 0, yaw)
        end,
      }
      _G.Enums = {
        CameraMode = { FOLLOW = 1 },
      }
      _G.game = {
        GetService = function(_self, name)
          if name == "World" then
            return {
              FindFirstChild = function(_w, targetName)
                if shipUnit and shipUnit.Name == targetName then
                  return shipUnit
                end
                if ships and ships[targetName] then
                  return ships[targetName]
                end
                return nil
              end,
            }
          elseif name == "AssetService" then
            return {
              LoadUnitAssetByData = function(_svc, uri, overrides)
                assert.are.same(_G.Vector3.New(0, 0, 0), overrides.Position)
                if type(loadedUnits[uri]) == "function" then
                  return loadedUnits[uri]()
                end
                return loadedUnits[uri]
              end,
            }
          elseif name == "CameraService" then
            return {}
          elseif name == "UserInputService" then
            return {}
          end
          return nil
        end,
      }
    end

    local function make_hull_unit(voyageId)
      local hull = {
        Name = "m0_ship_" .. voyageId,
        ModelVisible = true,
      }
      function hull:GetPivot()
        return make_cframe(0, 0, 0, 0)
      end
      return hull
    end

    local function make_root_factory(roots)
      return function()
        local root = {
          ModelVisible = true,
        }
        function root:GetDescendants()
          return {}
        end
        function root:PivotTo(cf)
          self.lastPivot = cf
        end
        function root:Destroy()
          self.destroyed = true
        end
        roots[#roots + 1] = root
        return { root }
      end
    end

    it("同船第十杀放大甲板，十一杀不重挂，复活回到原尺寸", function()
      local presentation = require("client.host.ship_presentation")
      local first, nextShip = make_hull_unit("v1"), make_hull_unit("v2")
      local roots = {}
      local uri = migrated_manifest.get_entry("skin_01").prefabUri
      install_host_stub({
        ships = { [first.Name] = first, [nextShip.Name] = nextShip },
        loadedUnits = { [uri] = make_root_factory(roots) },
      })
      local pres = presentation.create()
      local runtime = { elapsedSeconds = 0 }
      local function sync(voyage, streak)
        local snap = { entryId = "e", voyageId = voyage, combat = { hullTier = 7, skin = "skin_01", streak = streak } }
        pres.hooks.onSnapshotApplied(runtime, snap)
        pres.hooks.onBindPresentation(runtime, snap, {})
        return pres:get_appearance_adapter().deckOffset.y
      end
      local normal = sync("v1", 9)
      assert.is_near(1.5, (sync("v1", 10) / normal) ^ 3, 1e-6)
      assert.is_true(roots[1].destroyed)
      assert.is_near(1.5, (sync("v1", 11) / normal) ^ 3, 1e-6)
      assert.are.equal(2, #roots)
      assert.are.equal(normal, sync("v2", 0))
      assert.is_true(roots[2].destroyed)
    end)

    it("本人重进与升阶换肤按快照切换预设，并清理旧航次外观", function()
      local presentation = require("client.host.ship_presentation")
      local manifest = migrated_manifest.get_manifest()
      local function uriOf(key)
        return migrated_manifest.get_entry(key, manifest).prefabUri
      end

      local ship1 = make_hull_unit("v1")
      local ship2 = make_hull_unit("v2")
      local ships = { [ship1.Name] = ship1 }
      local rootsLv4, rootsSkin03, rootsLv7 = {}, {}, {}
      install_host_stub({
        ships = ships,
        loadedUnits = {
          [uriOf("ship_lv4")] = make_root_factory(rootsLv4),
          [uriOf("skin_03")] = make_root_factory(rootsSkin03),
          [uriOf("ship_lv7")] = make_root_factory(rootsLv7),
        },
      })

      local pres = presentation.create({ manifest = manifest })
      local runtime = { elapsedSeconds = 0 }
      local snap1 = {
        entryId = "e1", voyageId = "v1", connectionEpoch = 1, controllable = false,
        combat = { hullTier = 4, skin = "skin_03" },
      }
      pres.hooks.onSnapshotApplied(runtime, snap1)
      pres.hooks.onBindPresentation(runtime, snap1, {})
      pres.hooks.onHeartbeat(runtime, 0.016, 1)

      assert.are.equal("ship_preset:skin_03", pres:get_appearance_adapter().id)
      assert.are.equal(1, #rootsSkin03)
      assert.is_false(ship1.ModelVisible)

      local snap2 = {
        entryId = "e1", voyageId = "v1", connectionEpoch = 1, controllable = false,
        combat = { hullTier = 4 },
      }
      pres.hooks.onSnapshotApplied(runtime, snap2)

      assert.are.equal("ship_preset:ship_lv4", pres:get_appearance_adapter().id)
      assert.is_true(rootsSkin03[1].destroyed)
      assert.are.equal(1, #rootsLv4)
      assert.is_false(ship1.ModelVisible)

      local snap3 = {
        entryId = "e2", voyageId = "v2", connectionEpoch = 2, controllable = false,
        combat = { hullTier = 7 },
      }
      pres.hooks.onSnapshotApplied(runtime, snap3)

      assert.is_true(rootsLv4[1].destroyed)
      assert.is_true(ship1.ModelVisible)
      assert.are.equal(0, #rootsLv7)

      ships[ship2.Name] = ship2
      pres.hooks.onBindPresentation(runtime, snap3, {})
      pres.hooks.onHeartbeat(runtime, 0.016, 2)

      assert.are.equal("ship_preset:ship_lv7", pres:get_appearance_adapter().id)
      assert.are.equal(1, #rootsLv7)
      assert.is_false(ship2.ModelVisible)
      assert.is_true(ship1.ModelVisible)
      assert.are.equal(1, #rootsLv4)
    end)

    it("同外观跨航次先解绑旧船，新船晚到时只挂一次", function()
      local presentation = require("client.host.ship_presentation")
      local ship1, ship2 = make_hull_unit("v1"), make_hull_unit("v2")
      local ships, roots = { [ship1.Name] = ship1 }, {}
      local uri = migrated_manifest.get_entry("ship_lv1").prefabUri
      install_host_stub({ ships = ships, loadedUnits = { [uri] = make_root_factory(roots) } })
      local pres = presentation.create()
      local runtime = { elapsedSeconds = 0 }
      local first = { entryId = "e1", voyageId = "v1", combat = { hullTier = 1 } }
      local second = { entryId = "e1", voyageId = "v2", combat = { hullTier = 1 } }
      pres.hooks.onSnapshotApplied(runtime, first)
      pres.hooks.onBindPresentation(runtime, first, {})
      pres.hooks.onSnapshotApplied(runtime, second)
      assert.is_true(roots[1].destroyed)
      assert.is_true(ship1.ModelVisible)
      assert.is_nil(pres:get_bound_ship_unit())
      pres.hooks.onHeartbeat(runtime, 0.016, 1)
      assert.are.equal(1, #roots)
      ships[ship2.Name] = ship2
      pres.hooks.onHeartbeat(runtime, 0.016, 2)
      pres.hooks.onSnapshotApplied(runtime, second)
      assert.are.equal(ship2, pres:get_bound_ship_unit())
      assert.is_false(ship2.ModelVisible)
      assert.are.equal(2, #roots)
    end)

    it("同船重复快照不反复挂载，无皮肤或未迁入皮肤回退同阶且缺字段保持原外观", function()
      local presentation = require("client.host.ship_presentation")
      local manifest = make_pending(migrated_manifest.get_manifest(), "skin_04")
      local function uriOf(key)
        return migrated_manifest.get_entry(key, manifest).prefabUri
      end

      local ship1 = make_hull_unit("v1")
      local rootsLv2, rootsLv5, rootsSkin03 = {}, {}, {}
      install_host_stub({
        shipUnit = ship1,
        loadedUnits = {
          [uriOf("ship_lv2")] = make_root_factory(rootsLv2),
          [uriOf("ship_lv5")] = make_root_factory(rootsLv5),
          [uriOf("skin_03")] = make_root_factory(rootsSkin03),
        },
      })

      local pres = presentation.create({ manifest = manifest })
      local runtime = { elapsedSeconds = 0 }
      local function apply(combat)
        local snapshot = {
          entryId = "e1", voyageId = "v1", connectionEpoch = 1, controllable = false,
          combat = combat,
        }
        pres.hooks.onSnapshotApplied(runtime, snapshot)
        pres.hooks.onHeartbeat(runtime, 0.016, 1)
      end

      local first = { entryId = "e1", voyageId = "v1", connectionEpoch = 1, controllable = false, combat = { hullTier = 2 } }
      pres.hooks.onSnapshotApplied(runtime, first)
      pres.hooks.onBindPresentation(runtime, first, {})
      apply({ hullTier = 2 })
      assert.are.equal("ship_preset:ship_lv2", pres:get_appearance_adapter().id)
      assert.are.equal(1, #rootsLv2)

      apply({ hullTier = 2 })
      apply({ hullTier = 2, skin = "" })
      apply({ hp = 500 })
      apply(nil)
      assert.are.equal("ship_preset:ship_lv2", pres:get_appearance_adapter().id)
      assert.are.equal(1, #rootsLv2)
      assert.is_falsy(rootsLv2[1].destroyed)

      apply({ hullTier = 2, skin = "skin_03" })
      apply({ hullTier = 2, skin = "skin_03" })
      assert.are.equal(1, #rootsSkin03)
      assert.is_true(rootsLv2[1].destroyed)

      apply({ hullTier = 2, skin = "skin_04" })
      assert.are.equal("ship_preset:ship_lv2", pres:get_appearance_adapter().id)
      assert.are.equal(uriOf("ship_lv2"), pres:get_appearance_adapter().presetUri)
      assert.is_true(rootsSkin03[1].destroyed)
      assert.are.equal(2, #rootsLv2)

      apply({ hullTier = 2, skin = "skin_04" })
      apply({ hullTier = 2, skin = "skin_99" })
      assert.are.equal(2, #rootsLv2)

      apply({ hullTier = 5, skin = "skin_99" })
      assert.are.equal("ship_preset:ship_lv5", pres:get_appearance_adapter().id)
      assert.is_true(rootsLv2[2].destroyed)
      assert.are.equal(1, #rootsLv5)
    end)

    it("显式 appearanceAdapter 与 set_appearance_adapter 不被快照覆盖", function()
      local presentation = require("client.host.ship_presentation")
      local ship1 = make_hull_unit("v1")
      install_host_stub({ shipUnit = ship1 })
      local snapshot = {
        entryId = "e1", voyageId = "v1", connectionEpoch = 1, controllable = false,
        combat = { hullTier = 7, skin = "skin_03" },
      }

      local explicitAdapter = presentation.create_simplified_hull_adapter({ id = "explicit_simplified" })
      local pres = presentation.create({ appearanceAdapter = explicitAdapter })
      pres.hooks.onSnapshotApplied({ elapsedSeconds = 0 }, snapshot)
      pres.hooks.onBindPresentation(nil, snapshot, {})
      pres.hooks.onHeartbeat({ elapsedSeconds = 0 }, 0.016, 1)
      assert.are.equal(explicitAdapter, pres:get_appearance_adapter())
      assert.are.equal("explicit_simplified", pres.state.appearanceHandle.adapterId)

      local pres2 = presentation.create()
      pres2:set_appearance_adapter(explicitAdapter)
      pres2.hooks.onSnapshotApplied({ elapsedSeconds = 0 }, snapshot)
      pres2.hooks.onBindPresentation(nil, snapshot, {})
      pres2.hooks.onHeartbeat({ elapsedSeconds = 0 }, 0.016, 1)
      assert.are.equal(explicitAdapter, pres2:get_appearance_adapter())
      assert.are.equal("explicit_simplified", pres2.state.appearanceHandle.adapterId)
    end)

    it("预设挂载失败回退简化船体，蛋仔回到默认甲板且换肤重试预设", function()
      local presentation = require("client.host.ship_presentation")
      local ship = make_hull_unit("v1")
      local uriLv1 = migrated_manifest.get_entry("ship_lv1").prefabUri
      local uriSkin01 = migrated_manifest.get_entry("skin_01").prefabUri
      local roots, loadCalls = {}, 0
      local skinFactory = make_root_factory(roots)
      install_host_stub({
        shipUnit = ship,
        loadedUnits = {
          [uriLv1] = function() loadCalls = loadCalls + 1; return nil end,
          [uriSkin01] = function() loadCalls = loadCalls + 1; return skinFactory() end,
        },
      })
      local pres = presentation.create()
      local runtime = { elapsedSeconds = 0 }
      local character = {
        PivotTo = function(self, cf) self.appliedPivot = cf end,
      }
      local snap = {
        entryId = "e1", voyageId = "v1", connectionEpoch = 1, controllable = false,
        combat = { hullTier = 1 },
      }
      pres.hooks.onSnapshotApplied(runtime, snap)
      pres.hooks.onBindPresentation(runtime, snap, character)
      pres.hooks.onHeartbeat(runtime, 0.016, 1)

      local visible = pres:get_visible_appearance()
      assert.are.equal("simplified_hull", visible.adapterKind)
      assert.is_true(visible.fallback)
      assert.is_near(1, visible.scaleMultiplier, 1e-12)
      assert.are.equal("m0_simplified_hull", pres:get_appearance_adapter().id)
      assert.are.equal(1, loadCalls)
      assert.is_true(ship.ModelVisible)
      assert.is_near(1.6, character.appliedPivot.Position.y, 1e-9)

      -- 同一快照不反复重试失败的预设挂载
      pres.hooks.onSnapshotApplied(runtime, snap)
      pres.hooks.onHeartbeat(runtime, 0.016, 1)
      assert.are.equal(1, loadCalls)
      assert.are.equal("m0_simplified_hull", pres:get_appearance_adapter().id)

      local k = migrated_manifest.TEN_KILL_LINEAR_SCALE
      local snapScaled = {
        entryId = "e1", voyageId = "v1", connectionEpoch = 1, controllable = false,
        combat = { hullTier = 1, streak = 10 },
      }
      pres.hooks.onSnapshotApplied(runtime, snapScaled)
      pres.hooks.onHeartbeat(runtime, 0.016, 2)
      visible = pres:get_visible_appearance()
      assert.are.equal("simplified_hull", visible.adapterKind)
      assert.is_true(visible.fallback)
      assert.is_near(k, visible.scaleMultiplier, 1e-12)
      assert.are.equal(2, loadCalls)
      assert.is_near(1.6 * k, pres:get_appearance_adapter().deckOffset.y, 1e-9)
      assert.is_near(1.6 * k, character.appliedPivot.Position.y, 1e-9)

      local expectedDeck = ship_appearance_resolver.resolve({
        shipKey = "skin_01", fallbackShipKey = "ship_lv1", tenKillScaled = true,
      }).deckOffset
      local snapSkin = {
        entryId = "e1", voyageId = "v1", connectionEpoch = 1, controllable = false,
        combat = { hullTier = 1, skin = "skin_01", streak = 10 },
      }
      pres.hooks.onSnapshotApplied(runtime, snapSkin)
      pres.hooks.onHeartbeat(runtime, 0.016, 3)
      visible = pres:get_visible_appearance()
      assert.are.equal("preset", visible.adapterKind)
      assert.is_false(visible.fallback)
      assert.is_near(migrated_manifest.SHIP_VISUAL_SCALE * k, visible.scaleMultiplier, 1e-12)
      assert.are.equal("ship_preset:skin_01", pres:get_appearance_adapter().id)
      assert.are.equal(1, #roots)
      assert.is_false(ship.ModelVisible)
      assert.are.equal(3, loadCalls)
      assert.is_near(expectedDeck.y, character.appliedPivot.Position.y, 1e-9)
    end)

    it("预设根无法移动时回收实例并保留简化船体", function()
      local presentation = require("client.host.ship_presentation")
      local uri = "map://preset/bad_root"
      local root = { Destroy = function(self) self.destroyed = true end }
      local hull = { ModelVisible = true, GetPivot = function() return make_cframe() end }
      install_host_stub({ loadedUnits = { [uri] = { root } } })
      local adapter = presentation.create_preset_appearance_adapter(uri)
      local handle = adapter.attach(hull)
      assert.is_nil(handle)
      assert.is_true(root.destroyed)
      assert.is_true(hull.ModelVisible)
      adapter.detach(handle)
    end)

    it("未迁入的船只使用简化船体", function()
      local ship_presentation = require("client.host.ship_presentation")

      install_host_stub()
      local pendingManifest = make_pending(migrated_manifest.get_manifest(), "ship_lv2")
      local fallbackPres = ship_presentation.create({ shipKey = "ship_lv2", manifest = pendingManifest })
      local fallbackAdapter = fallbackPres:get_appearance_adapter()
      assert.are.equal("m0_simplified_hull", fallbackAdapter.id)
      assert.is_near(0, fallbackAdapter.deckOffset.x, 1e-12)
      assert.is_near(1.6, fallbackAdapter.deckOffset.y, 1e-12)
      assert.is_near(0, fallbackAdapter.deckOffset.z, 1e-12)
    end)

    it("已迁入的预设和自定义甲板站位随船旋转", function()
      local ship_presentation = require("client.host.ship_presentation")
      local visual = migrated_manifest.SHIP_VISUAL_SCALE
      local custom = migrated_manifest.get_manifest()
      custom.entries[1].status = "migrated"
      custom.entries[1].prefabId = 4001
      custom.entries[1].prefabUri = "map://preset/ship_lv1"
      custom.entries[1].collisionCleaned = true
      custom.entries[1].calibration = {
        waterlineOffsetY = -0.25,
        localOffset = { x = 0, y = 0.5, z = 0 },
        forwardYawDeg = -90,
        uniformScale = 0.25,
        deckOffset = { x = 1.0, y = 0.7, z = 2.0 },
        muzzleOffset = { x = 0.5, y = 0.4, z = 1.0 },
      }

      local childVisual = { CanCollide = true, CanQuery = true, CanTouch = true, PhysicsActive = true }
      local presetRoot = {
        CanCollide = true,
        CanQuery = true,
        CanTouch = true,
        PhysicsActive = true,
        GetDescendants = function()
          return { childVisual }
        end,
        SetScale = function(self, vec)
          self.appliedScale = vec
        end,
        PivotTo = function(self, cf)
          self.appliedPivot = cf
        end,
      }
      local shipPivot = make_cframe(10, 0, 20, math.rad(90))
      local shipUnit = {
        Name = "m0_ship_v1",
        ModelVisible = true,
        GetPivot = function()
          return shipPivot
        end,
      }
      local character = setmetatable({
        SetScale = function()
          error("甲板蛋仔必须保持原尺寸，不得缩放")
        end,
        PivotTo = function(self, cf)
          self.appliedPivot = cf
        end,
      }, {
        __newindex = function(self, key, value)
          if key == "Scale" or key == "Size" then
            error("甲板蛋仔必须保持原尺寸，不得缩放")
          end
          rawset(self, key, value)
        end,
      })

      install_host_stub({
        shipUnit = shipUnit,
        loadedUnits = {
          ["map://preset/ship_lv1"] = { presetRoot },
        },
      })

      local pres = ship_presentation.create({
        shipKey = "ship_lv1",
        manifest = custom,
      })
      local adapter = pres:get_appearance_adapter()
      assert.are.equal("ship_preset:ship_lv1", adapter.id)
      assert.are.equal("map://preset/ship_lv1", adapter.presetUri)
      assert.is_near(1.0 * visual, adapter.deckOffset.x, 1e-12)
      assert.is_near(0.7 * visual, adapter.deckOffset.y, 1e-12)
      assert.is_near(2.0 * visual, adapter.deckOffset.z, 1e-12)

      pres.hooks.onBindPresentation(nil, { entryId = "e1", voyageId = "v1" }, character)

      assert.is_false(presetRoot.CanCollide)
      assert.is_false(presetRoot.CanQuery)
      assert.is_false(childVisual.CanCollide)
      assert.is_false(childVisual.CanQuery)
      assert.is_true(presetRoot.appliedScale._isVector3)
      assert.is_near(0.25 * visual, presetRoot.appliedScale.x, 1e-12)
      assert.is_true(math.abs(presetRoot.appliedPivot.y - 0.25 * visual) < 1e-9)

      assert.is_true(math.abs(character.appliedPivot.x - (10 + 2.0 * visual)) < 1e-9)
      assert.is_true(math.abs(character.appliedPivot.y - 0.7 * visual) < 1e-9)
      assert.is_true(math.abs(character.appliedPivot.z - (20 - 1.0 * visual)) < 1e-9)

      -- ModelUnit 不继承父物体运动，下一帧船体转向时预设和甲板都应跟随。
      assert.is_false(shipUnit.ModelVisible)
      shipPivot = make_cframe(4, 0, -6, math.pi)
      pres.hooks.onHeartbeat(nil, 0.016, 1)
      assert.are.equal(4, presetRoot.appliedPivot.x)
      assert.are.equal(-6, presetRoot.appliedPivot.z)
      assert.is_true(math.abs(presetRoot.appliedPivot.yawRad - math.pi / 2) < 1e-9)
      assert.is_true(math.abs(character.appliedPivot.x - (4 - 1.0 * visual)) < 1e-9)
      assert.is_true(math.abs(character.appliedPivot.z - (-6 - 2.0 * visual)) < 1e-9)
      pres:set_appearance_adapter(ship_presentation.create_simplified_hull_adapter())
      assert.is_true(shipUnit.ModelVisible)
    end)

    it("十杀放大保留炮身的镜像、独立轴长、染色与相对位姿", function()
      local presentation = require("client.host.ship_presentation")
      local uri = "map://preset/test_ship"
      local pivot = make_cframe(0.8, 0.3, 0, 0)
      local cannon = {
        Name = "右炮",
        RenderMeshId = "official://mesh/58637",
        SkinId = "official://skin/58637_0",
        ModelColor1 = { r = 0.45 },
        PhysicsActive = false,
        Scale = { x = 0.08, y = 0.10, z = -0.12 },
        GetPivot = function() return pivot end,
        GetChildren = function()
          return { { IsA = function(_, name) return name == "PresetLink" end } }
        end,
        Destroy = function(self) self.destroyed = true end,
      }
      local root = {
        GetDescendants = function() return { cannon } end,
        PivotTo = function() end,
        ScaleTo = function(_, factor)
          cannon.Scale = { x = 0.08 * factor, y = 0.10 * factor, z = 0.08 * factor }
        end,
      }
      cannon.Parent = root
      install_host_stub({ loadedUnits = { [uri] = { root } } })
      local visual
      function _G.game:CreateUnit(kind, props)
        assert.are.equal("RenderUnit", kind)
        visual = props
        return props
      end

      local k = migrated_manifest.TEN_KILL_LINEAR_SCALE
      local adapter = presentation.create_preset_appearance_adapter(uri, { scale = k })
      adapter.attach({ GetPivot = function() return make_cframe() end })
      assert.is_true(cannon.destroyed)
      assert.are.equal(root, visual.Parent)
      assert.are.equal(cannon.Name, visual.Name)
      assert.are.equal(cannon.RenderMeshId, visual.RenderMeshId)
      assert.are.equal(cannon.SkinId, visual.SkinId)
      assert.are.equal(cannon.ModelColor1, visual.ModelColor1)
      assert.are.equal(pivot, visual.CFrame)
      assert.are.same(_G.Vector3.New(0.08 * k, 0.10 * k, -0.12 * k), visual.Scale)
    end)

    it("无 IsDescendantOf 的实体移入另一棵树后换绑当前世界船体", function()
      local presentation = require("client.host.ship_presentation")
      local name = require("common.core.constants").SHIP_UNIT_NAME_PREFIX .. "v1"
      local world, other = {}, {}
      local folder = { Parent = world }
      local bound = { Name = name, Parent = folder }
      local replacement = { Name = name, Parent = world }
      local lookups = 0
      function world:FindFirstChild()
        lookups = lookups + 1
        return replacement
      end
      assert.are.equal(bound, presentation.find_authoritative_ship(world, "v1", bound))
      assert.are.equal(0, lookups)
      folder.Parent = other
      assert.are.equal(replacement, presentation.find_authoritative_ship(world, "v1", bound))
      assert.are.equal(1, lookups)
    end)

    it("权威船体查找复用仍挂在世界内的已绑定实体，名称或层级失效才重查", function()
      local presentation = require("client.host.ship_presentation")
      local constants = require("common.core.constants")
      local lookups, found = 0, nil
      local world = {
        FindFirstChild = function()
          lookups = lookups + 1
          return found
        end,
      }
      local function unit(name, parent)
        return {
          Name = name,
          Parent = parent,
          IsDescendantOf = function(self, ancestor)
            return self.Parent ~= nil and self.Parent == ancestor
          end,
        }
      end
      local bound = unit(constants.SHIP_UNIT_NAME_PREFIX .. "v1", world)
      assert.are.equal(bound, presentation.find_authoritative_ship(world, "v1", bound))
      assert.are.equal(0, lookups)

      bound.Parent = nil
      found = unit(constants.SHIP_UNIT_NAME_PREFIX .. "v1", world)
      assert.are.equal(found, presentation.find_authoritative_ship(world, "v1", bound))
      assert.are.equal(1, lookups)

      local replacement = unit(constants.SHIP_UNIT_NAME_PREFIX .. "v1", world)
      found = replacement
      assert.are.equal(replacement, presentation.find_authoritative_ship(world, "v1", replacement))
      assert.are.equal(1, lookups)

      local renamed = unit(constants.SHIP_UNIT_NAME_PREFIX .. "v2", world)
      found = replacement
      assert.are.equal(replacement, presentation.find_authoritative_ship(world, "v1", renamed))
      assert.are.equal(2, lookups)
    end)

    it("预设模型跟随在枢轴引用或数值相等时跳过重复 PivotTo，且兼容无 FuzzyEq 的替身", function()
      local ship_presentation = require("client.host.ship_presentation")
      local uri = "map://preset/follow"
      local pivotCalls = 0
      local root = {
        PivotTo = function()
          pivotCalls = pivotCalls + 1
        end,
        GetDescendants = function() return {} end,
      }
      install_host_stub({ loadedUnits = { [uri] = { root } } })
      local shipUnit = { ModelVisible = true, GetPivot = function() return make_cframe(1, 0, 2, 0) end }
      local adapter = ship_presentation.create_preset_appearance_adapter(uri, {})
      local handle = adapter.attach(shipUnit, { voyageId = "v1" })
      assert.is_not_nil(handle)
      assert.are.equal(1, pivotCalls)

      local first = make_cframe(3, 0, 4, 0)
      adapter.follow(handle, first)
      assert.are.equal(2, pivotCalls)
      adapter.follow(handle, first)
      assert.are.equal(2, pivotCalls)
      adapter.follow(handle, make_cframe(3, 0, 4, 0))
      assert.are.equal(2, pivotCalls)
      adapter.follow(handle, make_cframe(3.5, 0, 4, 0))
      assert.are.equal(3, pivotCalls)

      local plainCalls = 0
      local plainHandle = {
        rootUnit = {
          PivotTo = function()
            plainCalls = plainCalls + 1
          end,
        },
        localPivot = make_cframe(0, 0, 0, 0),
      }
      local plain = { x = 5, y = 0, z = 6, yawRad = 0 }
      adapter.follow(plainHandle, plain)
      assert.are.equal(1, plainCalls)
      adapter.follow(plainHandle, { x = 5, y = 0, z = 6, yawRad = 0 })
      assert.are.equal(2, plainCalls)
    end)
  end)
end)
