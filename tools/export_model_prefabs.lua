-- editor export-model-prefabs 的内部实现，不作为独立脚本执行。
local json = require("dkjson")
local editor = require("tools.editor")
local workspace = require("tools.eggy_workspace")
local seam = require("tools.seam")
local exit_code = require("tools.exit_code")

local M = {}

local HEADER = "-- 由 tools/export_model_prefabs.lua 从本图 PrefabService 导出。\n"
local TARGET_REL = "data/ModelPrefab.lua"

local STDIO = {
  write = function(text) io.write(text) end,
  print = function(text) io.stdout:write(text .. "\n") end,
  err = function(text) io.stderr:write(text .. "\n") end,
}

local QUERY = [[
  local ps = editor:GetService('PrefabService')
  local rows = {}
  for _, uri in ipairs(ps:GetAllPrefabIds()) do
    if uri:find('map://preset/', 1, true) == 1 and ps:GetPrefabValue(uri, 'UnitType', '') == 'ModelUnit' then
      local name = ps:GetPrefabValue(uri, 'Name', '')
      assert(name ~= '' and not name:find('[|%c]'), '模型预设名称为空或含分隔符/控制字符 ' .. uri)
      rows[#rows + 1] = uri .. ' ' .. name
    end
  end
  return table.concat(rows, '|')
]]

local function fail(out, message, code)
  out.err("editor export-model-prefabs: " .. tostring(message))
  return code or exit_code.FAILURE
end

function M.run(opts, ctx, out)
  opts = opts or {}
  ctx = ctx or {}
  out = out or STDIO
  local host_workspace = ctx.workspace or workspace
  local host_seam = ctx.seam or seam

  local host, workspace_err = host_workspace.resolve()
  if not host then return fail(out, workspace_err, exit_code.USAGE) end

  local config, config_read_err = host_seam.read_file(host .. "/eggy.json")
  if not config then return fail(out, "无法读取宿主 eggy.json：" .. tostring(config_read_err)) end
  local project, _, config_err = json.decode(host_seam.strip_utf8_bom(config))
  if type(project) ~= "table" then return fail(out, "无法解析宿主 eggy.json：" .. tostring(config_err)) end
  if project.isSEMap ~= true or type(project.projectID) ~= "string" or project.projectID == ""
    or type(project.projectName) ~= "string" or project.projectName == "" then
    return fail(out, "需要绑定世界版地图")
  end

  local cli, cli_err = host_seam.editor_cli()
  if not cli then return fail(out, cli_err, exit_code.UNAVAILABLE) end

  local function request(...)
    local code, stdout, stderr = host_seam.capture_split({
      argv = { cli, "--editor-instance", project.projectName, "--json", ... },
    })
    if code ~= 0 then
      return nil, "editor-cli 执行失败（退出码 " .. tostring(code) .. "）："
        .. tostring(stderr) .. tostring(stdout)
    end
    local parsed, json_err = editor.parse_json(stdout)
    if not parsed then return nil, "editor-cli 返回结果无法解析：" .. tostring(json_err) end
    return parsed
  end

  local status, status_err = request("status")
  if not status then return fail(out, status_err) end
  if status.map_id ~= project.projectID or status.is_se_mode ~= true or status.edit_mode ~= true
    or status.in_game_runtime ~= false or status.editor_state ~= "idle" then
    return fail(out, "绑定地图未处于空闲编辑态")
  end

  local reply, reply_err = request("exec", "--platform", "editor", "--expect-edit-mode", (QUERY:gsub("\n", " ")))
  if not reply then return fail(out, reply_err) end
  if reply.success ~= true or reply.execution_mode ~= "sync_eval" then
    return fail(out, "编辑器未同步返回模型映射")
  end
  if reply.result_truncated then return fail(out, "编辑器模型映射结果已截断") end
  if type(reply.result) ~= "string" or reply.result == "" then return fail(out, "未获取到模型预设") end

  local rows, seen = {}, {}
  for item in reply.result:gmatch("[^|]+") do
    local uri, name = item:match("^(map://preset/[%w_%-]+) (.+)$")
    if not name then return fail(out, "模型预设记录异常：" .. item) end
    if name:find("%c") then return fail(out, "模型预设名称含控制字符：" .. uri) end
    if seen[name] then return fail(out, "模型预设重名：" .. name) end
    seen[name] = true
    rows[#rows + 1] = string.format("  [%q] = %q,", name, uri)
  end
  if #rows == 0 then return fail(out, "未获取到模型预设") end
  table.sort(rows)

  local body = HEADER .. "return {\n" .. table.concat(rows, "\n") .. "\n}\n"
  local path = host .. "/" .. TARGET_REL
  local previous = host_seam.read_file(path)
  if previous == body then
    out.print(TARGET_REL .. " 未变")
  elseif opts.apply then
    if host_seam.lexists(path) and (not previous or previous:sub(1, #HEADER) ~= HEADER) then
      return fail(out, "目标文件并非本工具生成")
    end
    local ok, write_err = host_seam.write_file(path, body)
    if not ok then return fail(out, write_err) end
    out.print("已导出 " .. #rows .. " 个模型预设至宿主 " .. TARGET_REL)
  else
    out.write(body)
  end
  return exit_code.OK
end

return M
