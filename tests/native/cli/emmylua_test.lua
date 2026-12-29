-- EmmyLua 诊断门禁：参数解析、诊断聚合、范围过滤与仓库零基线。
local emmylua = require("tools.emmylua")
local fs = require("tests.support.fs_fixture")

describe("emmylua 诊断门禁", function()
  local roots = {}
  local function temp_root()
    local root = fs.temp_dir()
    roots[#roots + 1] = root
    return root
  end

  after_each(function()
    for _, root in ipairs(roots) do fs.rmrf(root) end
    roots = {}
  end)

  it("parse 只接受 --help 与 --update-baseline", function()
    assert.are.same({ mode = "check" }, emmylua.parse({}))
    assert.are.same({ mode = "update" }, emmylua.parse({ "--update-baseline" }))
    assert.is_true(emmylua.parse({ "--help" }).help)
    local unknown, err = emmylua.parse({ "--unknown" })
    assert.is_nil(unknown)
    assert.is_truthy(err:find("未知参数", 1, true))
    local repeated, repeated_err = emmylua.parse({ "--update-baseline", "--update-baseline" })
    assert.is_nil(repeated)
    assert.is_truthy(repeated_err:find("重复", 1, true))
  end)

  it("in_scope 只收 client/common/server 的业务 Lua", function()
    assert.is_true(emmylua.in_scope("client/views/root.lua"))
    assert.is_true(emmylua.in_scope("common/rules/game_cfg.lua"))
    assert.is_true(emmylua.in_scope("server/gameplay/player.lua"))
    assert.is_false(emmylua.in_scope("common/packages/spoke/api.lua"))
    assert.is_false(emmylua.in_scope("server/_trigger/gen.lua"))
    assert.is_false(emmylua.in_scope("common/test/framework.lua"))
    assert.is_false(emmylua.in_scope("tests/native/helper.lua"))
    assert.is_false(emmylua.in_scope("tools/emmylua.lua"))
    assert.is_false(emmylua.in_scope("data/OfficialAsset.lua"))
    assert.is_false(emmylua.in_scope("docs/readme.md"))
  end)

  it("parse_diagnostics 去掉绝对根前缀、按 路径+行+码 去重并过滤范围外路径", function()
    local sample = table.concat({
      "error: undefined field `foo` [undefined-field]",
      "  --> D:\\repo\\server\\host\\sample.lua:12:5",
      "error: undefined field `foo` [undefined-field]",
      "  --> D:\\repo\\server\\host\\sample.lua:12:9",
      "warning: unused local `x` [unused]",
      "  --> D:/repo/common/packages/spoke/api.lua:8:3",
      "warning: unused local `y` [unused]",
      "  --> D:/repo/common/sample.lua:3:1",
    }, "\n")
    local counts, _, total = emmylua.parse_diagnostics(sample, "D:\\repo")
    assert.are.equal(2, total)
    assert.are.equal(1, counts["server/host/sample.lua:undefined-field"])
    assert.are.equal(1, counts["common/sample.lua:unused"])
    assert.is_nil(counts["common/packages/spoke/api.lua:unused"])
  end)

  it("read_baseline 拒绝坏行、零计数与重复桶", function()
    local root = temp_root()
    fs.mkdirp(root .. "/tools")
    local function check_bad(body)
      fs.write_file(root .. "/" .. emmylua.BASELINE, body)
      local counts, err = emmylua.read_baseline(root)
      assert.is_nil(counts)
      assert.is_truthy(err)
    end
    check_bad("bad_line_without_colon\n")
    check_bad("server/main.lua:unused:0\n")
    check_bad("server/main.lua:unused:1\nserver/main.lua:unused:2\n")
  end)

  it("read_baseline 跳过注释与空行并累计总数", function()
    local root = temp_root()
    fs.mkdirp(root .. "/tools")
    fs.write_file(root .. "/" .. emmylua.BASELINE,
      "-- comment\n\ncommon/a.lua:unused:2\nserver/b.lua:undefined-field:1\n")
    local counts, err, total = emmylua.read_baseline(root)
    assert.is_nil(err)
    assert.are.equal(3, total)
    assert.are.equal(2, counts["common/a.lua:unused"])
    assert.are.equal(1, counts["server/b.lua:undefined-field"])
  end)

  it("write_baseline 与 read_baseline 往返一致且只写正计数", function()
    local root = temp_root()
    fs.mkdirp(root .. "/tools")
    local ok = emmylua.write_baseline(root, { ["common/b.lua:unused"] = 2, ["client/a.lua:unused"] = 1, ["server/c.lua:unused"] = 0 })
    assert.is_true(ok)
    local counts, err, total = emmylua.read_baseline(root)
    assert.is_nil(err)
    assert.are.equal(3, total)
    assert.are.equal(1, counts["client/a.lua:unused"])
    assert.are.equal(2, counts["common/b.lua:unused"])
    assert.is_nil(counts["server/c.lua:unused"])
  end)

  it("仓库 EmmyLua 基线为空：零条存量诊断", function()
    local counts, err, total = emmylua.read_baseline(fs.repo_root())
    assert.is_nil(err)
    assert.are.same({}, counts)
    assert.are.equal(0, total)
  end)
end)
