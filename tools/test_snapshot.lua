-- 在全新目录执行索引中的测试，独立于当前检出的未暂存内容。
local seam = require("tools.seam")
local exit_code = require("tools.exit_code")

local M = {}

function M.run(root, git, run_tests)
  local base = root .. "/tmp"
  seam.ensure_dir(base)
  local snapshot = seam.unique_dir(base, "test-tracked", "test --tracked-only")
  local ok, code, message = pcall(function()
    local status, output = seam.capture({
      argv = { git, "checkout-index", "--all", "--prefix=" .. snapshot .. "/" },
      cwd = root,
      tmp_dir = base,
    })
    if status ~= 0 then
      return exit_code.FAILURE, "git checkout-index 导出失败（退出码 " .. status .. "）:\n" .. output
    end
    return run_tests(snapshot)
  end)

  local clean, err = seam.remove(snapshot)
  if not ok then
    message = tostring(code)
    code = exit_code.FAILURE
  end
  if not clean then
    local detail = "索引临时目录清理失败: " .. tostring(err)
    return exit_code.FAILURE, message and (message .. "\n" .. detail) or detail
  end
  return code, message
end

return M
