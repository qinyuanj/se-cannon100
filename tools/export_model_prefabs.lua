-- Eggitor 的「预设编号」只导出了场景界面。用本图 PrefabService 单独导出模型名称与 URI。
local json = require("dkjson")
local editor = require("tools.editor")
local workspace = require("tools.eggy_workspace")
local seam = require("tools.seam")

assert(#arg == 0 or (#arg == 1 and arg[1] == "--apply"), "用法: lua tools/export_model_prefabs.lua [--apply]")
local host = assert(workspace.resolve())
local config = assert(seam.read_file(host .. "/eggy.json"))
local project, _, config_err = json.decode(seam.strip_utf8_bom(config))
assert(project, config_err)
assert(project.isSEMap and project.projectID and project.projectName, "需要绑定世界版地图")
local cli = assert(seam.editor_cli())

local function request(...)
  local code, out, err = seam.capture_split({ argv = { cli, "--editor-instance", project.projectName, "--json", ... } })
  assert(code == 0, "editor-cli 执行失败: " .. err .. out)
  return assert(editor.parse_json(out))
end

local status = request("status")
assert(status.map_id == project.projectID and status.is_se_mode and status.edit_mode
  and not status.in_game_runtime and status.editor_state == "idle", "绑定地图未处于空闲编辑态")

local query = [[
  local ps = editor:GetService('PrefabService')
  local rows = {}
  for _, uri in ipairs(ps:GetAllPrefabIds()) do
    if uri:find('map://preset/', 1, true) == 1 and ps:GetPrefabValue(uri, 'UnitType', '') == 'ModelUnit' then
      local name = ps:GetPrefabValue(uri, 'Name', '')
      assert(name ~= '' and not name:find('|', 1, true), '模型预设名称为空或含分隔符 ' .. uri)
      rows[#rows + 1] = uri .. ' ' .. name
    end
  end
  return table.concat(rows, '|')
]]
local reply = request("exec", "--platform", "editor", "--expect-edit-mode", (query:gsub("\n", " ")))
assert(reply.success and reply.execution_mode == "sync_eval", "编辑器未同步返回模型映射")
assert(type(reply.result) == "string" and reply.result ~= "", "未获取到模型预设")

local rows, seen = {}, {}
for item in reply.result:gmatch("[^|]+") do
  local uri, name = item:match("^(map://preset/[%w_%-]+) (.+)$")
  assert(name and not seen[name], "模型预设记录异常或重名: " .. item)
  seen[name] = true
  rows[#rows + 1] = string.format("  [%q] = %q,", name, uri)
end
table.sort(rows)

local header = "-- 由 tools/export_model_prefabs.lua 从本图 PrefabService 导出。\n"
local body = header .. "return {\n" .. table.concat(rows, "\n") .. "\n}\n"
local path = host .. "/data/ModelPrefab.lua"
local previous = seam.read_file(path)
if previous == body then
  print("data/ModelPrefab.lua 未变")
elseif arg[1] == "--apply" then
  assert(not seam.lexists(path) or (previous and previous:sub(1, #header) == header), "目标文件并非本工具生成")
  assert(seam.write_file(path, body))
  print("已导出 " .. #rows .. " 个模型预设至宿主 data/ModelPrefab.lua")
else
  io.write(body)
end
