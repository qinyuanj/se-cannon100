-- 百人图样板。坐标均为编辑器世界坐标，+X 向右，+Z 向北，+Y 向上。
local scene_config = {}

function scene_config.get_scene()
  return {
    island = {
      name = "海岛2",
      center = { x = 150, y = 0, z = 150 },
    },
  }
end

return scene_config
