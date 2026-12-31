-- 工程机械契约：检查可观察的目录、配置、运行时依赖方向、分层架构与上游镜像。
local json = require("dkjson")
local lfs = require("lfs")
local fs = require("tests.support.fs_fixture")
local sha256 = require("tools.sha256")
local arch_policy = require("tools.arch_policy")
local arch_scan = require("tools.arch_policy.scan")
local release_manifest = require("common.domain.release_manifest")

local ROOT = fs.repo_root()
local REALMS = { "client", "common", "server" }
local SPOKE = "common/packages/spoke"
local BOM = string.char(239, 187, 191)

local function read(path)
  return (assert(fs.slurp(ROOT .. "/" .. path), "缺少文件：" .. path))
end

local function walk(path, files, skip)
  if skip and skip(path) then return end
  local mode = lfs.symlinkattributes(ROOT .. "/" .. path, "mode")
  if mode == "directory" then
    for _, name in ipairs(fs.list_dir(ROOT .. "/" .. path)) do
      walk(path .. "/" .. name, files, skip)
    end
  elseif mode then
    assert(mode == "file", "只允许普通文件：" .. path)
    files[#files + 1] = path
  end
end

local function generated(path)
  return path:match("/packages$") or path:match("/_trigger$") or path == "docs/uml"
end

local function text_violations(path, body, hits)
  if body:sub(1, 3) == BOM then hits[#hits + 1] = path .. "：含 UTF-8 BOM" end
  if body:find("\r", 1, true) then hits[#hits + 1] = path .. "：须使用 LF" end
  if body ~= "" and body:sub(-1) ~= "\n" then hits[#hits + 1] = path .. "：缺少末尾换行" end
end

local SANDBOX_LIBS = { os = true, io = true, package = true, debug = true }
local FORBIDDEN = { client = { server = true }, server = { client = true },
  common = { client = true, server = true, EggyAPI = true, EggyEditorAPI = true } }

-- 复用 tools.arch_policy.scan 唯一词法器，校验静态跨层依赖、pcall/xpcall 与沙箱库调用。
local function dependency_violations(path, src, hits)
  local realm = path:match("^([^/]+)/")
  local runtime = FORBIDDEN[realm]
  if runtime then
    for _, hit in ipairs(arch_scan.scan_sandbox_globals(src)) do
      hits[#hits + 1] = path .. "：禁止调用沙箱裁剪库 " .. hit.name
    end
  end
  local extracted = arch_scan.scan_source(src)
  for _, module in ipairs(extracted.requires) do
    local layer = module:match("^[^.]+")
    if (runtime and (runtime[layer] or SANDBOX_LIBS[module] or layer == "tools"))
      or (module:match("^common%.packages%.spoke%.") and module ~= "common.packages.spoke.api") then
      hits[#hits + 1] = path .. "：禁止 require " .. module
    end
  end
end

-- SE 1.0.43 服务端沙箱裁剪了全局 rawequal（值为 nil），三端源码禁止无守卫的裸全局 rawequal( 调用。
local function bare_rawequal_violations(path, src, hits)
  local toks = arch_scan.tokenize(src)
  for i = 1, #toks do
    local tok = toks[i]
    if tok.kind == "ident" and tok.value == "rawequal" then
      local next_tok = toks[i + 1]
      local prev = toks[i - 1]
      local prev2 = toks[i - 2]
      local is_global_env_field = prev and prev.kind == "punct" and prev.value == "."
        and prev2 and prev2.kind == "ident" and (prev2.value == "_G" or prev2.value == "_ENV")
      local is_member_or_decl = prev and (
        (prev.kind == "punct" and (prev.value == "." or prev.value == ":"))
        or (prev.kind == "ident" and prev.value == "function")
      )
      local is_direct_call = next_tok and next_tok.kind == "punct" and next_tok.value == "("
      if is_direct_call and (is_global_env_field or not is_member_or_decl) then
        hits[#hits + 1] = string.format("%s:%d：禁止无守卫的裸全局 rawequal( 调用", path, tok.line)
      end
    end
  end
end

local LEGACY_HISTORY_RANK_IDENTIFIERS = {
  GetOrderedDataStore = true,
  make_three_ordered_stores = true,
  build_write_metadata = true,
}

-- 历史三榜已迁到 ArchiveService/RankService，三端源码禁止回流旧有序存储实现。
local function legacy_history_rank_violations(path, src, hits)
  local tokens = arch_scan.tokenize(src)
  for index, tok in ipairs(tokens) do
    if tok.kind == "ident" and LEGACY_HISTORY_RANK_IDENTIFIERS[tok.value] then
      hits[#hits + 1] = string.format("%s:%d：历史榜禁止回流旧有序存储接口 %s", path, tok.line, tok.value)
    elseif tok.kind == "string" and LEGACY_HISTORY_RANK_IDENTIFIERS[tok.value] then
      local prev, nextTok = tokens[index - 1], tokens[index + 1]
      if prev and prev.kind == "punct" and prev.value == "["
        and nextTok and nextTok.kind == "punct" and nextTok.value == "]" then
        hits[#hits + 1] = string.format("%s:%d：历史榜禁止回流旧有序存储接口 %s", path, tok.line, tok.value)
      end
    end
  end
end

-- 玩法单测目录（tests/unit/se_cannon100/**）禁止反向耦合 tools/（含 require 与 loadfile/dofile）。
local function strip_comments(src)
  local out = src:gsub("%-%-%[(=*)%[.-%]%1%]", "")
  out = out:gsub("%-%-[^\n]*", "")
  return out
end

local function unit_test_tools_violations(path, src, hits)
  local extracted = arch_scan.scan_source(src)
  for _, module in ipairs(extracted.requires) do
    if module:match("^tools%.") or module == "tools" then
      hits[#hits + 1] = path .. "：玩法测试禁止 require " .. module
    end
  end
  local clean = strip_comments(src)
  for fn, target in clean:gmatch("([%a_][%w_]*)%s*%(?%s*[\"'](tools/[^\"']+)[\"']") do
    if fn == "loadfile" or fn == "dofile" then
      hits[#hits + 1] = path .. "：玩法测试禁止 " .. fn .. " " .. target
    end
  end
end

local function path_in_inputs(file, inputs)
  local included, excluded = false, false
  for input in inputs:gmatch("%S+") do
    local excl = input:match("^:%(exclude%)(.+)$")
    if excl then
      if file == excl or file:sub(1, #excl + 1) == excl .. "/" then excluded = true end
    elseif input == "." or file == input or file:sub(1, #input + 1) == input .. "/" then
      included = true
    end
  end
  return included and not excluded
end

local OFFLINE_TIERS = { "l0", "l1", "l2", "l2.5", "l3" }
local OFFLINE_TIER_SET = {}
for _, tier in ipairs(OFFLINE_TIERS) do OFFLINE_TIER_SET[tier] = true end

local function parse_gate_frontmatter(path, body)
  local start = body:find("%S")
  if not start or body:sub(start, start) ~= "{" then
    return nil, path .. "：缺少开头的 JSON frontmatter"
  end
  local depth, in_str, escaped, finish = 0, false, false, nil
  for i = start, #body do
    local ch = body:sub(i, i)
    if in_str then
      if escaped then
        escaped = false
      elseif ch == "\\" then
        escaped = true
      elseif ch == '"' then
        in_str = false
      end
    else
      if ch == '"' then
        in_str = true
      elseif ch == "{" then
        depth = depth + 1
      elseif ch == "}" then
        depth = depth - 1
        if depth == 0 then
          finish = i
          break
        end
      end
    end
  end
  if not finish then return nil, path .. "：JSON frontmatter 未闭合" end
  local meta, _, err = json.decode(body:sub(start, finish))
  if err or type(meta) ~= "table" then
    return nil, path .. "：JSON frontmatter 解析失败：" .. tostring(err)
  end
  return meta
end

local function parse_workflow(body)
  local section, current_job, in_needs_list = nil, nil, false
  local result = { permissions_contents = nil, jobs = {}, job_ids = {} }
  for line in (body .. "\n"):gmatch("(.-)\n") do
    local top_key = line:match("^([%a_][%w_-]*):%s*$") or line:match("^([%a_][%w_-]*):%s+%S")
    if top_key then
      section = top_key
      current_job = nil
      in_needs_list = false
    elseif section == "permissions" then
      local contents = line:match("^  contents:%s*(%S+)")
      if contents then result.permissions_contents = contents end
    elseif section == "jobs" then
      local job_id = line:match("^  ([%w_-]+):%s*$")
      if job_id then
        assert.is_nil(result.jobs[job_id], "重复定义 CI job：" .. job_id)
        current_job = { needs = {}, uses_setup = false, tier_runs = {} }
        result.jobs[job_id] = current_job
        result.job_ids[#result.job_ids + 1] = job_id
        in_needs_list = false
      elseif current_job then
        if in_needs_list then
          local dep = line:match("^      %-%s*(%S+)")
          if dep then
            current_job.needs[#current_job.needs + 1] = dep
          elseif not (line:match("^%s*$") or line:match("^%s*#")) then
            in_needs_list = false
          end
        end
        if not in_needs_list then
          local bracket = line:match("^    needs:%s*%[([^%]]*)%]")
          local single = not bracket and line:match("^    needs:%s*(%S+)")
          if bracket then
            for item in bracket:gmatch("[^,]+") do
              local dep = item:match("^%s*(.-)%s*$")
              if dep ~= "" then current_job.needs[#current_job.needs + 1] = dep end
            end
          elseif single then
            current_job.needs[#current_job.needs + 1] = single
          elseif line:match("^    needs:%s*$") then
            in_needs_list = true
          end
        end
        local condition = line:match("^    if:%s*(%S+)")
        if condition then current_job.condition = condition end
        local uses = line:match("^%s+uses:%s*(%S+)")
        if uses == "./.github/actions/setup-toolchain" then
          current_job.uses_setup = true
        end
        local tier = line:match("^%s+run:%s*%./tools/check%.ps1%s+%-Tier%s+([%w%.,]+)%s+%-Fresh%s*$")
        if tier then
          current_job.tier_runs[#current_job.tier_runs + 1] = tier
        end
      end
    end
  end
  return result
end

describe("仓库机械契约", function()
  it("地图描述、UML 根与测试车道互相对齐", function()
    assert.are.same({ isSEMap = true }, assert(json.decode(read("eggy.json"))))
    local policy = read("policy.edn")
    for _, realm in ipairs(REALMS) do
      assert.is_truthy(policy:find(':root "' .. realm .. '"', 1, true))
    end
    assert.is_truthy(policy:find(':out "docs/uml/se-cannon100.edn"', 1, true))
    local quality = assert(json.decode(read("uml-quality.json"))).standardTools
    assert.are.same(REALMS, quality.sourceRoots)
    assert.is_truthy(table.concat(quality.mutatorOptions, " "):find("--busted-task mutate", 1, true))
    local cfg = assert(load(read(".busted"), "@.busted", "t", {}))()
    assert.is_false(cfg._all.recursive)
    assert.is_truthy(fs.exists(ROOT .. "/" .. cfg._all.helper))
    local unit = "tests/unit/se_cannon100"
    local integration = unit .. "/integration"
    local slow = unit .. "/slow"
    local native = "tests/native"
    local cli, probes, load_probes, transport = native .. "/cli", native .. "/probes", native .. "/load", native .. "/slow"
    local contracts, lint = native .. "/repo_contracts_test.lua", native .. "/lint_test.lua"
    assert.are.same({ unit, contracts, lint }, cfg.fast.ROOT)
    assert.are.same({ unit, integration, slow, contracts, lint }, cfg.game.ROOT)
    assert.are.same({ native, cli, probes, load_probes, transport }, cfg.tools.ROOT)
    assert.are.same({ native, cli, probes, unit, integration, slow }, cfg.mutate.ROOT)
    assert.are.equal("m2_offline_enumeration_test", cfg.mutate["exclude-pattern"])
    for _, lane in ipairs({ "default", "full" }) do
      assert.are.same({ native, cli, probes, load_probes, transport, unit, integration, slow }, cfg[lane].ROOT)
    end
    local emmy = assert(json.decode(read(".emmyrc.json")))
    assert.are.equal("Lua5.4", emmy.runtime.version)
    for _, ignored in ipairs({ "EggyEditorAPI.lua", "tests/**", "common/packages/**", "**/_trigger/**" }) do
      assert.is_truthy(table.concat(emmy.workspace.ignoreGlobs, "\n"):find(ignored, 1, true), ignored)
    end
  end)

  it("三端分层、单向依赖、投影环、policy.edn 与 spoke 门面零违规", function()
    local files, hits = {}, {}
    for _, realm in ipairs(REALMS) do
      local old_count = #files
      walk(realm, files, generated)
      assert.is_true(#files > old_count, "空分区：" .. realm)
    end
    walk("tools", files, generated)
    for _, path in ipairs(files) do
      if path:match("%.lua$") then dependency_violations(path, read(path), hits) end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))

    local report = arch_policy.check_repo(ROOT)
    local messages = {}
    for _, v in ipairs(report.violations or {}) do
      messages[#messages + 1] = string.format("[%s] %s", tostring(v.kind), tostring(v.message))
    end
    assert.is_true(report.ok, table.concat(messages, "\n"))
    assert.are.same({}, messages)
  end)

  it("每个测试文件恰好由一个 AgNesse 门禁页面运行，inputs 路径有效且不排除被测文件", function()
    local owners, pages, hits = {}, {}, {}
    walk("tools/agnesse/AgNesseRoot/Gates", pages)
    for _, page in ipairs(pages) do
      local body = read(page)
      local inputs = assert(body:match("| inputs | ([^|]+) |"), page .. "：缺少 inputs")
      local command = assert(body:match("| check | exit code of | ([^|]+) | 0 |"), page .. "：缺少命令")
      for input in inputs:gmatch("%S+") do
        local target = input:match("^:%(exclude%)(.+)$") or input
        if not fs.exists(ROOT .. "/" .. target) then
          hits[#hits + 1] = page .. "：inputs 路径不存在 " .. input
        end
      end
      for target in (command:match("^busted %-%-run=full (.+)$") or ""):gmatch("%S+") do
        local files = { target }
        if not target:match("%.lua$") then
          files = {}
          for _, name in ipairs(fs.list_dir(ROOT .. "/" .. target)) do
            if name:match("_test%.lua$") then files[#files + 1] = target .. "/" .. name end
          end
        end
        for _, file in ipairs(files) do
          owners[file] = (owners[file] or 0) + 1
          if not path_in_inputs(file, inputs) then
            hits[#hits + 1] = page .. "：inputs 未包含或排除了 " .. file
          end
        end
      end
    end
    local tests = {}
    walk("tests", tests)
    for _, path in ipairs(tests) do
      if path:match("_test%.lua$") and owners[path] ~= 1 then
        hits[#hits + 1] = path .. "：应归属 1 个门禁页面，实际 " .. (owners[path] or 0)
      end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))
  end)

  it("收窄 inputs 的门禁页面包含入口文件的全部传递 require 闭包", function()
    local function resolve_module_path(mod)
      local direct = mod:gsub("%.", "/") .. ".lua"
      if fs.exists(ROOT .. "/" .. direct) then return direct end
      local init = mod:gsub("%.", "/") .. "/init.lua"
      if fs.exists(ROOT .. "/" .. init) then return init end
      return nil
    end
    local function require_closure(entries)
      local seen, queue = {}, {}
      for _, entry in ipairs(entries) do
        seen[entry] = true
        queue[#queue + 1] = entry
      end
      local idx = 1
      while idx <= #queue do
        local current = queue[idx]
        idx = idx + 1
        local src = read(current)
        for _, mod in ipairs(arch_scan.scan_source(src).requires) do
          local target = resolve_module_path(mod)
          if target and not seen[target] then
            seen[target] = true
            queue[#queue + 1] = target
          end
        end
      end
      table.sort(queue)
      return queue
    end
    local narrowed = {
      {
        page = "tools/agnesse/AgNesseRoot/Gates/Mutations.md",
        entries = {
          "tests/unit/se_cannon100/ship_control_test.lua",
          "tests/unit/se_cannon100/integration/profile_store_test.lua",
        },
      },
      {
        page = "tools/agnesse/AgNesseRoot/Gates/Gameplay.md",
        entries = {
          "tests/tla/entry_rules.lua",
          "tests/tla/gameplay_rules.lua",
        },
      },
      {
        page = "tools/agnesse/AgNesseRoot/Gates/FastMatrices.md",
        entries = {
          "tests/unit/se_cannon100/slow/bot_runner_test.lua",
          "tests/unit/se_cannon100/slow/m1_random_replay_test.lua",
          "tests/unit/se_cannon100/slow/m3_invite_matrix_test.lua",
          "tests/unit/se_cannon100/slow/m3_history_rank_matrix_test.lua",
        },
      },
      {
        page = "tools/agnesse/AgNesseRoot/Gates/Transport.md",
        entries = {
          "tests/native/slow/deploy_transport_test.lua",
          "tests/native/slow/git_hooks_test.lua",
          "tests/native/slow/m3_scene_ps1_test.lua",
          "tests/native/slow/m3_visual_layer_ps1_test.lua",
          "tests/native/slow/sync_transport_test.lua",
          "tests/native/slow/tracked_only_test.lua",
          "tools/e2e/m1_scene.lua",
          "tools/e2e/m3_scene.lua",
          "tools/e2e/m3_visual_layer.lua",
        },
      },
    }
    local hits = {}
    for _, spec in ipairs(narrowed) do
      local inputs = assert(read(spec.page):match("| inputs | ([^|]+) |"), spec.page .. "：缺少 inputs")
      for _, dep in ipairs(require_closure(spec.entries)) do
        if not path_in_inputs(dep, inputs) then
          hits[#hits + 1] = spec.page .. "：inputs 遗漏传递依赖 " .. dep
        end
      end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))
  end)

  it("营销/玩法/资产文档与场景回执摘要冻结与发布清单基线一致", function()
    local function offline_digest(text)
      local normalized = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
      local hash = 2166136261
      for index = 1, #normalized do
        hash = (hash ~ string.byte(normalized, index)) & 0xFFFFFFFF
        hash = (hash * 16777619) & 0xFFFFFFFF
      end
      return string.format("%08x", hash)
    end
    local docs = release_manifest.SOURCE_DOCUMENT_VERSIONS
    local expectedDocs = {
      ["docs/game-spec.md"] = true,
      ["docs/monetization.md"] = true,
      ["docs/assets-and-map.md"] = true,
      ["docs/m3-scene-receipt.json"] = true,
    }
    local docCount = 0
    for rel, expected in pairs(docs) do
      docCount = docCount + 1
      assert.is_true(expectedDocs[rel] == true, rel)
      local body = read(rel)
      assert.are.equal(expected, offline_digest(body), rel)
      assert.are.equal(expected, release_manifest.digest_source_text(body), rel)
    end
    assert.are.equal(4, docCount)

    local receipt = assert(json.decode(read("docs/m3-scene-receipt.json")))
    -- 守卫 #75 历史段与同级重开回执完全自洽，禁止改写历史段。
    assert.are.equal(92, receipt.applied.prefabs)
    assert.are.equal(16, receipt.applied.roots)
    assert.are.equal(2126, receipt.applied.objects)
    assert.are.equal(receipt.applied.prefabs, receipt.reopen.prefabs)
    assert.are.equal(receipt.applied.roots, receipt.reopen.roots)
    assert.are.equal(receipt.applied.objects, receipt.reopen.objects)

    -- 当前发布聚合基线取自最新 #126 visualLayer.reopen 实测回执。
    local baseline = release_manifest.SCENE_RECEIPT_BASELINE
    local latestReopen = assert(receipt.visualLayer and receipt.visualLayer.reopen)
    assert.are.equal("docs/m3-scene-receipt.json", baseline.source)
    assert.are.equal(133, baseline.prefabs)
    assert.are.equal(17, baseline.roots)
    assert.are.equal(2730, baseline.objects)
    assert.are.equal(5, baseline.islands)
    assert.are.equal(4, baseline.harbors)
    assert.are.equal(baseline.prefabs, latestReopen.prefabs)
    assert.are.equal(baseline.roots, latestReopen.roots)
    assert.are.equal(baseline.objects, latestReopen.objects)
    assert.are.equal(baseline.islands, receipt.geometry.islands)
    assert.are.equal(baseline.harbors, receipt.geometry.harbors)
  end)

  it("AgNesse 门禁页面具备合法层级标签且 slow 与 l3 一一对应", function()
    local pages, hits, tier_counts = {}, {}, {}
    walk("tools/agnesse/AgNesseRoot/Gates", pages)
    assert.is_true(#pages > 0)
    for _, page in ipairs(pages) do
      local meta, err = parse_gate_frontmatter(page, read(page))
      if not meta then
        hits[#hits + 1] = err
      elseif type(meta.tags) ~= "table" then
        hits[#hits + 1] = page .. "：frontmatter 缺少 tags 数组"
      else
        local tiers, has_slow, seen = {}, false, {}
        for _, raw_tag in ipairs(meta.tags) do
          if type(raw_tag) ~= "string" then
            hits[#hits + 1] = page .. "：tags 含非字符串元素"
          else
            local tag = raw_tag:lower()
            if seen[tag] then hits[#hits + 1] = page .. "：tags 含重复项 " .. raw_tag end
            seen[tag] = true
            if OFFLINE_TIER_SET[tag] then
              tiers[#tiers + 1] = tag
            elseif tag == "slow" then
              has_slow = true
            else
              hits[#hits + 1] = page .. "：未知标签 " .. raw_tag
            end
          end
        end
        if #tiers ~= 1 then
          hits[#hits + 1] = page .. "：必须恰好声明 1 个合法层级标签，实际 " .. #tiers
        else
          local tier = tiers[1]
          tier_counts[tier] = (tier_counts[tier] or 0) + 1
          if (tier == "l3") ~= has_slow then
            hits[#hits + 1] = page .. "：slow 标签必须当且仅当层级为 l3 时存在"
          end
        end
      end
    end
    for _, tier in ipairs(OFFLINE_TIERS) do
      if (tier_counts[tier] or 0) < 1 then
        hits[#hits + 1] = "缺少层级 " .. tier .. " 的门禁页面"
      end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))
  end)

  it("CI 工作流与五层测试金字塔及工具链动作对齐", function()
    assert.is_true(fs.exists(ROOT .. "/.github/actions/setup-toolchain/action.yml"),
      "缺少共享工具链复合动作 .github/actions/setup-toolchain/action.yml")
    local body = read(".github/workflows/test.yml")
    local wf = parse_workflow(body)
    assert.is_truthy(body:find("workflow_dispatch:", 1, true))
    assert.is_truthy(body:find("types: [opened, synchronize, reopened, labeled]", 1, true))
    assert.is_truthy(body:find("  schedule:\n    - cron:", 1, true))
    assert.is_truthy(body:find("if: &full github.event_name != 'pull_request' || contains(github.event.pull_request.labels.*.name, 'ci-full')", 1, true))
    assert.are.equal("read", wf.permissions_contents)

    assert.is_truthy(body:find("busted --run=full tests/native/probes/m3_scene_test.lua tests/native/probes/m4_fault_and_audit_probe_test.lua", 1, true))
    assert.is_truthy(body:find("        if: github.event_name != 'pull_request' || contains(github.event.pull_request.labels.*.name, 'ci-full')\n        shell: pwsh\n        run: ./tools/check.ps1 -Tier l2 -Fresh", 1, true))
    local expected_jobs = {
      { id = "fast-gate", tier = "l0,l1", tiers = { "l0", "l1" } },
      { id = "l2-integration", tier = "l2", tiers = { "l2" } },
      { id = "l2-5-formal", tier = "l2.5", tiers = { "l2.5" }, condition = "&full" },
      { id = "l3-slow", tier = "l3", tiers = { "l3" }, condition = "*full" },
    }
    local expected_ids = {}
    local covered_tiers = {}
    for _, spec in ipairs(expected_jobs) do
      expected_ids[#expected_ids + 1] = spec.id
      local job = assert(wf.jobs[spec.id], "CI 缺少金字塔作业：" .. spec.id)
      assert.is_true(job.uses_setup, spec.id .. " 必须复用 ./.github/actions/setup-toolchain")
      assert.are.same({}, job.needs, spec.id .. " 必须独立启动")
      assert.are.equal(spec.condition, job.condition, spec.id)
      assert.are.same({ spec.tier }, job.tier_runs,
        spec.id .. " 必须执行 ./tools/check.ps1 -Tier " .. spec.tier .. " -Fresh")
      for _, tier in ipairs(spec.tiers) do
        covered_tiers[tier] = (covered_tiers[tier] or 0) + 1
      end
    end
    assert.are.same(expected_ids, wf.job_ids)
    for _, tier in ipairs(OFFLINE_TIERS) do
      assert.are.equal(1, covered_tiers[tier], "离线层级 " .. tier .. " 在 CI 中必须恰好覆盖 1 次")
    end
  end)

  it("玩法测试目录（tests/unit/se_cannon100/**）禁止反向依赖 tools/", function()
    local unit_files, hits = {}, {}
    walk("tests/unit/se_cannon100", unit_files)
    assert.is_true(#unit_files > 0)
    for _, path in ipairs(unit_files) do
      if path:match("%.lua$") then unit_test_tools_violations(path, read(path), hits) end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))

    local sample_hits = {}
    unit_test_tools_violations("tests/unit/se_cannon100/sample_test.lua", [==[
-- require("tools.ignored")
-- loadfile("tools/e2e/ignored.lua")
local a = require("tools.art_gap_audit")
local b = loadfile("tools/e2e/m2_load_client.lua", "t")
return a, b
]==], sample_hits)
    assert.are.same({
      "tests/unit/se_cannon100/sample_test.lua：玩法测试禁止 require tools.art_gap_audit",
      "tests/unit/se_cannon100/sample_test.lua：玩法测试禁止 loadfile tools/e2e/m2_load_client.lua",
    }, sample_hits)
  end)
  it("静态守卫区分注释、字符串和真正的跨层依赖或沙箱库调用", function()
    local hits = {}
    local sample = [==[
-- require('server.fake')
local text = [=[require 'client.fake' io.open()]=]
--[=[ os.time() ]=]
local ok = pcall(require, 'client.pcall_leak')
return ok, require -- 行注释不改变调用
  ('server/real'), io['open'], require [[debug]]
]==]
    dependency_violations("common/sample.lua", sample, hits)
    assert.are.same({
      "common/sample.lua：禁止调用沙箱裁剪库 io",
      "common/sample.lua：禁止 require client.pcall_leak",
      "common/sample.lua：禁止 require debug",
      "common/sample.lua：禁止 require server.real",
    }, hits)
  end)

  it("三端源码禁止无守卫的裸全局 rawequal( 调用且守卫区分注释、字符串与受控探测", function()
    local files, hits = {}, {}
    for _, realm in ipairs(REALMS) do
      walk(realm, files, generated)
    end
    for _, path in ipairs(files) do
      if path:match("%.lua$") then
        bare_rawequal_violations(path, read(path), hits)
      end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))

    local sample_hits = {}
    local sample = [==[
-- rawequal(a, b)
local literal = "rawequal(a, b)"
local rawEqualFn = rawequal
if type(rawEqualFn) == "function" then
  local _ = rawEqualFn(a, b)
end
local obj = { rawequal = function() return false end }
local ok1 = obj.rawequal(a, b)
local bad1 = rawequal(a, b)
local bad2 = _G.rawequal(a, b)
local bad3 = _ENV.rawequal -- 注释不阻断调用识别
  (a, b)
return literal, ok1, bad1, bad2, bad3
]==]
    bare_rawequal_violations("server/host/sample.lua", sample, sample_hits)
    assert.are.same({
      "server/host/sample.lua:9：禁止无守卫的裸全局 rawequal( 调用",
      "server/host/sample.lua:10：禁止无守卫的裸全局 rawequal( 调用",
      "server/host/sample.lua:11：禁止无守卫的裸全局 rawequal( 调用",
    }, sample_hits)
  end)

  it("三端源码禁止历史榜回流 OrderedDataStore 实现且守卫区分注释、字符串与真实调用", function()
    local files, hits = {}, {}
    for _, realm in ipairs(REALMS) do
      walk(realm, files, generated)
    end
    for _, path in ipairs(files) do
      if path:match("%.lua$") then
        legacy_history_rank_violations(path, read(path), hits)
      end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))

    local sample_hits = {}
    local sample = [==[
-- DataStoreService:GetOrderedDataStore("se_cannon100_hist_max_bounty")
local literal = "GetOrderedDataStore"
local stores = DataStoreService:GetOrderedDataStore("se_cannon100_hist_max_bounty")
local constantStores = DataStoreService["GetOrderedDataStore"](DataStoreService, "se_cannon100_hist_max_bounty")
local helper = make_three_ordered_stores
local metadata = build_write_metadata(old, revision)
return literal, stores, constantStores, helper, metadata
]==]
    legacy_history_rank_violations("server/host/sample.lua", sample, sample_hits)
    assert.are.same({
      "server/host/sample.lua:3：历史榜禁止回流旧有序存储接口 GetOrderedDataStore",
      "server/host/sample.lua:4：历史榜禁止回流旧有序存储接口 GetOrderedDataStore",
      "server/host/sample.lua:5：历史榜禁止回流旧有序存储接口 make_three_ordered_stores",
      "server/host/sample.lua:6：历史榜禁止回流旧有序存储接口 build_write_metadata",
    }, sample_hits)
  end)

  it("受管 Lua、文档、配置使用 LF、无 BOM，非空文件以换行结尾", function()
    local files = { ".busted", ".emmyrc.json", ".gitattributes", ".gitignore", ".luacheckrc",
      "AGENTS.md", "CODING_STANDARD.md", "GLOSSARY.md", "README.md", "eggy.json", "policy.edn", "uml-quality.json" }
    if fs.exists(ROOT .. "/EggyAPI.lua") then files[#files + 1] = "EggyAPI.lua" end
    for _, dir in ipairs({ ".github", "client", "common", "server", "tools", "tests", "data", "docs" }) do
      walk(dir, files, generated)
    end
    local hits = {}
    for _, path in ipairs(files) do
      local ext = path:match("%.([^./]+)$")
      local text = { lua = true, md = true, json = true, yml = true, yaml = true, ps1 = true, txt = true, edn = true, csv = true }
      if text[ext] or path:sub(1, 1) == "." and not path:find("/", 1, true) then
        text_violations(path, read(path), hits)
      end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))
  end)

  it("spoke 镜像的文件集合、字节数与 SHA-256 和清单一致", function()
    local manifest = assert(json.decode(read("docs/spoke_vendor_manifest.json")))
    assert.are.equal(SPOKE, manifest.package_root)
    assert.matches("^[0-9a-f]+$", manifest.upstream_commit)
    assert.are.equal(40, #manifest.upstream_commit)
    assert.are.equal(35, manifest.file_count)
    assert.are.equal(manifest.file_count, #manifest.files)
    local files, expected, hits = {}, {}, {}
    walk(SPOKE, files)
    for _, entry in ipairs(manifest.files) do
      assert.is_nil(expected[entry.path], "重复清单路径：" .. entry.path)
      expected[entry.path] = entry
    end
    assert.are.equal(manifest.file_count, #files)
    for _, path in ipairs(files) do
      local rel = path:sub(#SPOKE + 2)
      local entry = assert(expected[rel], "镜像多出文件：" .. rel)
      local body = read(path)
      text_violations(path, body, hits)
      assert.are.equal(entry.bytes, #body, rel)
      assert.are.equal(entry.sha256, sha256.hex(body), rel)
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))
  end)
end)
