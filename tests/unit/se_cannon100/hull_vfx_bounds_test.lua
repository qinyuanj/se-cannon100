local manifest = require("common.assets.migrated_manifest")
local ship_stats = require("common.domain.ship_stats")

describe("船体 VFX 几何元数据", function()
  it("固化为 17 艘船的单位倍率几何，并返回独立副本", function()
    local keys = {}
    for index = 1, 7 do keys[#keys + 1] = "ship_lv" .. index end
    for index = 1, 10 do keys[#keys + 1] = string.format("skin_%02d", index) end
    for _, key in ipairs(keys) do
      local entry = manifest.get_entry(key)
      assert.is_truthy(entry.vfxBounds, key)
      assert.are.equal(1, entry.vfxBounds.scaleMultiplier)
      local bounds = manifest.get_vfx_bounds(key, 1)
      assert.is_truthy(bounds)
      assert.is_true(bounds.bowZ > bounds.sternZ)
    end
    local longest = manifest.get_vfx_bounds("skin_07", 1)
    assert.are.equal(10.379425049, longest.waterlineSize.z)
    assert.are.equal(6.886749268, longest.bowZ)
    longest.waterlineSize.z = 999
    assert.are.equal(10.379425049, manifest.get_vfx_bounds("skin_07", 1).waterlineSize.z)
    local ok = manifest.validate_manifest(manifest.get_manifest())
    assert.is_true(ok)
  end)

  it("按表现倍率缩放，简化船回退到权威船壳尺寸", function()
    local scaled = manifest.get_vfx_bounds("skin_07", 1.5)
    assert.is_near(15.5691375735, scaled.waterlineSize.z, 1e-6)
    assert.is_near(10.330123902, scaled.bowZ, 1e-6)
    local hullSize = ship_stats.hull(7, 0).size
    local fallback = manifest.resolve_vfx_bounds("missing_skin", {
      scaleMultiplier = 1.5,
      hullSize = hullSize,
    })
    assert.is_true(fallback.simplified)
    assert.are.equal(0, fallback.waterlineCenter.x)
    assert.are.equal(hullSize.z * 1.5, fallback.waterlineSize.z)
    assert.are.equal(-hullSize.z * 0.75, fallback.sternZ)
    assert.are.equal(hullSize.z * 0.75, fallback.bowZ)
    local normalPlan = manifest.resolve_ship_appearance("ship_lv7")
    local tenKillPlan = manifest.resolve_ship_appearance("ship_lv7", { tenKillScaled = true })
    assert.is_truthy(normalPlan.vfxBounds)
    assert.is_truthy(tenKillPlan.vfxBounds)
    assert.is_true(tenKillPlan.vfxBounds.waterlineSize.z > normalPlan.vfxBounds.waterlineSize.z)
    assert.are.equal(tenKillPlan.scaleMultiplier, tenKillPlan.vfxBounds.scaleMultiplier)
    local simplified = manifest.resolve_simplified_ship_appearance("ship_lv7", { tenKillScaled = true })
    assert.is_true(simplified.vfxBounds.simplified)
    assert.is_true(simplified.vfxBounds.waterlineSize.z > 5.6)
  end)
end)
