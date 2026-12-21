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
