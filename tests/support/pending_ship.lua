return function(manifest, key)
  for _, entry in ipairs(manifest.entries) do
    if entry.key == key then
      entry.status = "pending"
      entry.prefabId = nil
      entry.prefabUri = nil
      entry.collisionCleaned = false
      entry.appearanceGaps = {}
      return manifest
    end
  end
  error("测试清单缺少船体 " .. key)
end
