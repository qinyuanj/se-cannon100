std = "lua54"

include_files = {
  ".busted",
  "common/**/*.lua",
  "server/**/*.lua",
  "client/**/*.lua",
  "tools/**/*.lua",
  "tests/**/*.lua",
}

exclude_files = {
  "**/packages/**",
  "server/_trigger/**",
  "EggyAPI.lua",
  "EggyEditorAPI.lua",
  "data/**",
  "docs/**",
  "tmp/**",
  "target/**",
  ".toolcache/**",
  ".metrics/**",
}

read_globals = {
  math = {
    fields = { "atan2" },
  },
}

ignore = {
  "212/self",
  "212/_.*",
  "213/_.*",
  "611",
  "612",
  "613",
  "614",
  "621",
  "631",
}

files["tests"] = {
  std = "+busted",
}

local se_engine_globals = {
  "game",
  "Vector2",
  "Vector3",
  "Vector4",
  "CFrame",
  "Quaternion",
  "Color",
  "Color3",
  "MaterialParam",
  "Enums",
  "RemoteEvent",
  "DataStoreGetOptions",
  "DataStoreSetOptions",
  "DataStoreOptions",
  "RaycastParams",
  "OverlapParams",
}

files["server/host"] = {
  read_globals = se_engine_globals,
}

files["server/main.lua"] = {
  read_globals = se_engine_globals,
}

files["client/host"] = {
  read_globals = se_engine_globals,
}

files["client/main.lua"] = {
  read_globals = se_engine_globals,
}

files["tools/e2e"] = {
  read_globals = { "game", "Vector2", "Vector3", "CFrame", "RaycastParams", "Enums" },
}
