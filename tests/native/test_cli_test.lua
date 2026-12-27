local test_tool = require("tools.test")

describe("tools.test 车道驱动", function()
  it("缺省车道是 fast，公开车道名与 .busted 同名", function()
    assert.are.equal("fast", test_tool.DEFAULT_LANE)
    local names = {}
    for _, lane in ipairs(test_tool.LANES) do names[#names + 1] = lane.name; assert.is_string(lane.summary) end
    assert.are.same({ "fast", "game", "tools", "full" }, names)
    local cfg = dofile(".busted")
    for _, lane in ipairs(names) do
      assert.is_table(cfg[lane])
      assert.is_table(cfg[lane].ROOT)
    end
  end)

  it("parse 接受 fast/game/tools/full、--compact 与 -- 之后原样参数", function()
    assert.are.same({ lane = "fast", compact = false, rest = {} }, test_tool.parse({}))
    assert.are.same({ lane = "game", compact = false, rest = {} }, test_tool.parse({ "game" }))
    assert.are.same({ lane = "tools", compact = false, rest = {} }, test_tool.parse({ "tools" }))
    assert.are.same({ lane = "full", compact = true, rest = {} }, test_tool.parse({ "full", "--compact" }))
    assert.are.same({ lane = "fast", compact = false, rest = { "--filter=x", "-v" } },
      test_tool.parse({ "--", "--filter=x", "-v" }))
    assert.is_true(test_tool.parse({ "--help" }).help)
  end)

  it("parse 拒绝未知车道、未知选项与重复车道", function()
    local function check(args, expect)
      local opts, err = test_tool.parse(args)
      assert.is_nil(opts)
      assert.is_truthy(err:find(expect, 1, true), err)
    end
    check({ "bogus" }, "未知车道")
    check({ "--jobs=4" }, "未知参数")
    check({ "fast", "full" }, "只能指定一个车道")
  end)

  it("summary_of 读 busted 汇总行并取最后一条", function()
    local out = "11 successes / 0 failures / 0 errors / 1 pending : 0.4 seconds\n"
    assert.are.same({ successes = 11, failures = 0, errors = 0, pending = 1 }, test_tool.summary_of(out))
    local multi = "1 success / 0 failures / 0 errors / 0 pending : 0.1 seconds\n2 successes / 1 failure / 0 errors / 0 pending : 0.2 seconds\n"
    assert.are.same({ successes = 2, failures = 1, errors = 0, pending = 0 }, test_tool.summary_of(multi))
    assert.is_nil(test_tool.summary_of("no summary here"))
  end)

  it("usage 列出 fast/game/tools/full、--compact、-- 与退出码", function()
    local text = test_tool.usage()
    assert.matches("用法", text)
    assert.is_truthy(text:find("test [fast|game|tools|full] [--compact]", 1, true))
    assert.is_truthy(text:find("缺省车道 fast", 1, true))
    assert.is_truthy(text:find("--compact", 1, true))
    assert.is_truthy(text:find("退出码", 1, true))
  end)
end)
