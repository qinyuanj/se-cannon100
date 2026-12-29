local test_tool = require("tools.test")
local seam = require("tools.seam")

local function capture(fn)
  local out, err = {}, {}
  local real_out, real_err = io.stdout, io.stderr
  local function writer(buffer)
    return { write = function(self, ...)
      for index = 1, select("#", ...) do
        buffer[#buffer + 1] = tostring(select(index, ...))
      end
      return self
    end }
  end
  rawset(io, "stdout", writer(out))
  rawset(io, "stderr", writer(err))
  local ok, result = pcall(fn)
  rawset(io, "stdout", real_out)
  rawset(io, "stderr", real_err)
  if not ok then error(result, 0) end
  return result, table.concat(out), table.concat(err)
end

describe("tools.test tracked-only 命令契约", function()
  it("parse 接受 tracked-only，并保留 fast/full、compact 和 busted 参数", function()
    assert.are.same({
      lane = "full",
      compact = true,
      rest = { "--filter=index", "-v" },
      tracked_only = true,
    }, test_tool.parse({ "full", "--compact", "--tracked-only", "--", "--filter=index", "-v" }))
    assert.are.same({
      lane = "fast",
      compact = false,
      rest = { "--tracked-only" },
    }, test_tool.parse({ "--", "--tracked-only" }))
  end)

  it("usage 说明索引隔离、git 依赖和导出失败退出码", function()
    local text = test_tool.usage()
    assert.is_truthy(text:find("--tracked-only", 1, true))
    assert.is_truthy(text:find("git checkout-index", 1, true))
    assert.is_truthy(text:find("索引导出失败", 1, true))
    assert.is_truthy(text:find("git 不可用", 1, true))
  end)

  it("缺 git 时退出 3，且不读取或改写工作区配置", function()
    local original_which = seam.which
    seam.which = function(name)
      if name == "busted" then return "busted" end
      return nil
    end
    local ok, code, _, err = pcall(capture, function()
      return test_tool.main({ "--tracked-only" }, { repo_root = "D:/does-not-exist" })
    end)
    seam.which = original_which
    assert.is_true(ok, tostring(code))
    assert.are.equal(3, code)
    assert.is_truthy(err:find("需要 git", 1, true), err)
  end)
end)
