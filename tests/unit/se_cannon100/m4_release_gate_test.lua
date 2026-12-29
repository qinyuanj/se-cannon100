local constants = require("common.core.constants")
local migrated_manifest = require("common.assets.migrated_manifest")
local official_catalog = require("common.assets.official_catalog")
local schema_compat = require("common.domain.schema_compat")
local protocol = require("common.protocol.protocol")
local release_manifest = require("common.domain.release_manifest")
local profile_schema = require("server.rules.profile_schema")

local function kinds_of(versions)
  local kinds = {}
  for kind in pairs(versions) do
    kinds[#kinds + 1] = kind
  end
  table.sort(kinds)
  return kinds
end

describe("common.domain.release_manifest (M4-B1 发布版本唯一真源)", function()
  it("七类版本号完整登记并与既有单一真源一致，返回值是独立拷贝", function()
    assert.are.same({
      "build", "catalog", "design", "map", "preset", "profileSchema", "protocol",
    }, kinds_of(release_manifest.get_versions()))
    assert.are.same({
      "map", "preset", "build", "protocol", "design", "profileSchema", "catalog",
    }, release_manifest.ORDERED_KINDS)

    local versions = release_manifest.get_versions()
    assert.are.equal("6b2a3110ee61587710523611", versions.map)
    assert.are.equal(constants.BUILD_TAG, versions.build)
    assert.are.equal(constants.PROTOCOL_VERSION, versions.protocol)
    assert.are.equal(official_catalog.CATALOG_VERSION, versions.catalog)
    assert.are.equal(schema_compat.CURRENT_SCHEMA_VERSION, versions.profileSchema)
    assert.are.equal("m3-design-baseline-v1", versions.design)
    assert.are.equal("string", type(versions.preset))
    assert.are.equal(tostring(migrated_manifest.SCHEMA_VERSION) .. ":", versions.preset:sub(1, 2))

    versions.build = "tampered"
    versions.map = "tampered"
    local fresh = release_manifest.get_versions()
    assert.are.equal(constants.BUILD_TAG, fresh.build)
    assert.are.equal("6b2a3110ee61587710523611", fresh.map)
  end)

  it("清单指纹确定可复现，任一版本类变化都会改变指纹", function()
    local base = release_manifest.get_versions()
    local baseFingerprint = release_manifest.fingerprint(base)
    assert.are.equal("string", type(baseFingerprint))
    assert.are.equal(#baseFingerprint > 0, true)
    assert.are.equal(baseFingerprint, release_manifest.fingerprint())
    assert.are.equal(baseFingerprint, release_manifest.fingerprint(release_manifest.get_versions()))

    local seen = { [baseFingerprint] = true }
    for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
      local mutated = release_manifest.get_versions()
      local value = mutated[kind]
      if type(value) == "number" then
        mutated[kind] = value + 1
      else
        mutated[kind] = tostring(value) .. "-next"
      end
      local nextFingerprint = release_manifest.fingerprint(mutated)
      assert.is_nil(seen[nextFingerprint], "版本类 " .. kind .. " 变化未反映到指纹")
      seen[nextFingerprint] = true
    end
  end)

  it("双端握手清单一致通过，缺失清单、缺失版本类、任意版本不一致或指纹被篡改均拒绝", function()
    local serverHandshake = release_manifest.build_handshake(constants.SIDES.SERVER)
    local clientHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    assert.are.equal("server", serverHandshake.side)
    assert.are.equal("client", clientHandshake.side)
    assert.are.equal(serverHandshake.fingerprint, clientHandshake.fingerprint)
    assert.are.same(serverHandshake.versions, clientHandshake.versions)
    assert.are.equal(release_manifest.fingerprint(), serverHandshake.fingerprint)

    local ok = release_manifest.verify(serverHandshake, clientHandshake)
    assert.is_true(ok.ok)
    assert.is_nil(ok.reason)
    assert.are.same({}, ok.mismatches)
    assert.are.equal(serverHandshake.fingerprint, ok.fingerprint)

    local missing = release_manifest.verify(serverHandshake, nil)
    assert.is_false(missing.ok)
    assert.are.equal(release_manifest.REASONS.MISSING_RELEASE_HANDSHAKE, missing.reason)
    local legacyBanner = { side = "client", buildTag = constants.BUILD_TAG, protocolVersion = constants.PROTOCOL_VERSION }
    assert.are.equal(
      release_manifest.REASONS.MISSING_RELEASE_HANDSHAKE,
      release_manifest.verify(serverHandshake, legacyBanner).reason
    )

    for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
      local peer = release_manifest.build_handshake(constants.SIDES.CLIENT)
      local value = peer.versions[kind]
      if type(value) == "number" then
        peer.versions[kind] = value + 1
      else
        peer.versions[kind] = tostring(value) .. "-drift"
      end
      local verdict = release_manifest.verify(serverHandshake, peer)
      assert.is_false(verdict.ok, "版本类 " .. kind .. " 不一致应被拒绝")
      assert.are.equal(release_manifest.REASONS.RELEASE_MISMATCH, verdict.reason)
      assert.are.equal(1, #verdict.mismatches)
      assert.are.equal(kind, verdict.mismatches[1].kind)
    end

    local missingKind = release_manifest.build_handshake(constants.SIDES.CLIENT)
    missingKind.versions.catalog = nil
    local missingKindVerdict = release_manifest.verify(serverHandshake, missingKind)
    assert.is_false(missingKindVerdict.ok)
    assert.are.equal(release_manifest.REASONS.RELEASE_MISMATCH, missingKindVerdict.reason)
    assert.are.equal("catalog", missingKindVerdict.mismatches[1].kind)

    local tamperedFingerprint = release_manifest.build_handshake(constants.SIDES.CLIENT)
    tamperedFingerprint.fingerprint = "00000000"
    local fingerprintVerdict = release_manifest.verify(serverHandshake, tamperedFingerprint)
    assert.is_false(fingerprintVerdict.ok)
    assert.are.equal(release_manifest.REASONS.RELEASE_MISMATCH, fingerprintVerdict.reason)
    assert.are.equal("fingerprint", fingerprintVerdict.mismatches[1].kind)
  end)

  it("启动横幅携带七类清单与指纹且不覆盖既有字段，双端横幅字段与清单一致性可独立校验", function()
    local serverBanner = protocol.build_runtime_banner({
      side = constants.SIDES.SERVER,
      playSessionId = "play-001",
      runId = "srv-run-1",
    })
    local originalFormat = protocol.format_runtime_banner(serverBanner)
    local serverHandshake = release_manifest.attach_to_banner(serverBanner, constants.SIDES.SERVER)
    assert.are.equal("se-cannon100", serverBanner.repository)
    assert.are.equal(constants.BUILD_TAG, serverBanner.buildTag)
    assert.are.equal(constants.PROTOCOL_VERSION, serverBanner.protocolVersion)
    assert.are.equal("srv-run-1", serverBanner.runId)
    assert.are.equal(originalFormat, protocol.format_runtime_banner(serverBanner))
    assert.are.equal(serverHandshake, serverBanner.releaseHandshake)
    assert.are.equal(release_manifest.fingerprint(), serverBanner.releaseFingerprint)
    assert.are.same(release_manifest.get_versions(), serverBanner.releaseManifest)

    local clientBanner = protocol.build_runtime_banner({
      side = constants.SIDES.CLIENT,
      playSessionId = "play-001",
      runId = "cli-run-1",
    })
    local clientHandshake = release_manifest.attach_to_banner(clientBanner, constants.SIDES.CLIENT)
    local ok = release_manifest.verify(serverBanner, clientBanner)
    assert.is_true(ok.ok, tostring(ok.reason))
    assert.are.equal(serverHandshake.fingerprint, clientHandshake.fingerprint)

    local bannerCheck = release_manifest.verify_banner_fields(serverBanner)
    assert.is_true(bannerCheck.ok)
    assert.are.same({}, bannerCheck.mismatches)

    local tamperedBanner = protocol.build_runtime_banner({
      side = constants.SIDES.CLIENT,
      playSessionId = "play-001",
      runId = "cli-run-2",
    })
    release_manifest.attach_to_banner(tamperedBanner, constants.SIDES.CLIENT)
    tamperedBanner.buildTag = "legacy-build"
    local tamperedCheck = release_manifest.verify_banner_fields(tamperedBanner)
    assert.is_false(tamperedCheck.ok)
    assert.are.equal("build", tamperedCheck.mismatches[1].kind)
    local verdict = release_manifest.verify(serverBanner, tamperedBanner)
    assert.is_true(verdict.ok)
  end)
end)

describe("server.rules.profile_schema (M4-B1 关测开关与正式存档作用域)", function()
  it("主档格式版本直接引用发布清单，不再维护第二份数值", function()
    assert.are.equal(release_manifest.get_versions().profileSchema, profile_schema.SCHEMA_VERSION)
    assert.are.equal(3, profile_schema.SCHEMA_VERSION)
    assert.are.equal("production", profile_schema.DEFAULT_TEST_GATE_MODE)
  end)

  it("默认、正式发布与未知模式下三类测试入口全部强制关闭", function()
    for _, mode in ipairs({ nil, "production", "release", "unknown_mode" }) do
      for _, isStudio in ipairs({ false, true }) do
        local gates = profile_schema.resolve_test_gates({
          mode = mode,
          isStudio = isStudio,
          environment = "studio_test",
          testScope = "m0_test",
        })
        assert.is_false(gates.testEntriesEnabled, tostring(mode))
        assert.is_false(gates.localBotEnabled, tostring(mode))
        assert.is_false(gates.faultInjectionEnabled, tostring(mode))
        assert.is_false(gates.observerModeEnabled, tostring(mode))
        assert.are.equal(profile_schema.TEST_GATE_REASONS.TEST_MODE_DISABLED, gates.reason)
      end
    end
    local productionMode = profile_schema.resolve_test_gates({ mode = "release", isStudio = true })
    assert.are.equal(profile_schema.TEST_GATE_MODES.RELEASE, productionMode.mode)
    local unknownMode = profile_schema.resolve_test_gates({ mode = "whatever", isStudio = true })
    assert.are.equal(profile_schema.TEST_GATE_MODES.PRODUCTION, unknownMode.mode)
  end)

  it("测试模式仅在 Studio 且非正式存档作用域下开放全部入口", function()
    local open = profile_schema.resolve_test_gates({
      mode = "test",
      isStudio = true,
      environment = "studio_test",
      testScope = "m0_test",
    })
    assert.is_true(open.testEntriesEnabled)
    assert.is_true(open.localBotEnabled)
    assert.is_true(open.faultInjectionEnabled)
    assert.is_true(open.observerModeEnabled)
    assert.is_false(open.productionScope)
    assert.is_nil(open.reason)

    local notStudio = profile_schema.resolve_test_gates({
      mode = "test",
      isStudio = false,
      environment = "server_test",
      testScope = "m0_test",
    })
    assert.is_false(notStudio.testEntriesEnabled)
    assert.are.equal(profile_schema.TEST_GATE_REASONS.NOT_STUDIO, notStudio.reason)

    for _, scope in ipairs({
      { environment = "production", testScope = "m0_test" },
      { environment = "release", testScope = "m0_test" },
      { environment = "studio_test", testScope = "production" },
      { environment = "studio_test", testScope = "global" },
    }) do
      local blocked = profile_schema.resolve_test_gates({
        mode = "test",
        isStudio = true,
        environment = scope.environment,
        testScope = scope.testScope,
      })
      assert.is_false(blocked.testEntriesEnabled, scope.environment .. "/" .. scope.testScope)
      assert.is_false(blocked.localBotEnabled)
      assert.is_false(blocked.faultInjectionEnabled)
      assert.is_false(blocked.observerModeEnabled)
      assert.is_true(blocked.productionScope)
      assert.are.equal(profile_schema.TEST_GATE_REASONS.PRODUCTION_SCOPE, blocked.reason)
    end
  end)

  it("正式服务器使用 production 存档作用域，Studio 试玩始终保持隔离测试作用域", function()
    local formal = profile_schema.resolve_storage_scope({ mode = "production", isStudio = false })
    assert.is_true(formal.production)
    assert.are.equal("production", formal.environment)
    assert.are.equal("production", formal.testScope)
    local defaultScope = profile_schema.resolve_storage_scope({ isStudio = false })
    assert.is_true(defaultScope.production)
    assert.are.equal("production", defaultScope.environment)
    local releaseScope = profile_schema.resolve_storage_scope({ mode = "release", isStudio = false })
    assert.is_true(releaseScope.production)

    local studio = profile_schema.resolve_storage_scope({ mode = "production", isStudio = true })
    assert.is_false(studio.production)
    assert.are.equal(profile_schema.DEFAULT_ENVIRONMENT, studio.environment)
    assert.are.equal(profile_schema.DEFAULT_TEST_SCOPE, studio.testScope)
    local releaseStudio = profile_schema.resolve_storage_scope({ mode = "release", isStudio = true })
    assert.is_false(releaseStudio.production)
    assert.are.equal(profile_schema.DEFAULT_TEST_SCOPE, releaseStudio.testScope)

    local serverTest = profile_schema.resolve_storage_scope({ mode = "test", isStudio = false })
    assert.is_false(serverTest.production)
    assert.are.equal("server_test", serverTest.environment)
    assert.are.equal(profile_schema.DEFAULT_TEST_SCOPE, serverTest.testScope)

    local studioTest = profile_schema.resolve_storage_scope({ mode = "test", isStudio = true })
    assert.is_false(studioTest.production)
    assert.are.equal(profile_schema.DEFAULT_ENVIRONMENT, studioTest.environment)
    assert.are.equal(profile_schema.DEFAULT_TEST_SCOPE, studioTest.testScope)
  end)
end)
