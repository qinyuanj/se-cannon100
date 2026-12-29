function Confirm-M1Editor([switch]$AllowDirty) {
  function Read-Editor([string[]]$Arguments) {
    $result = & $CliPath --editor-instance $EditorInstance --timeout 60 --json @Arguments | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw "编辑器调用失败 $Arguments" }
    return $result
  }
  $state = Read-Editor @("status")
  if (-not $state.edit_mode -or $state.in_game_runtime -or $state.editor_state -ne "idle" -or
      (-not $AllowDirty -and (Read-Editor @("map", "dirty")).dirty -ne $false)) {
    throw "部署前需要编辑器空闲且地图已保存"
  }
  $binding = [ordered]@{}
  Confirm-PlaytestWorkspace $state { param($cliArgs) Read-Editor $cliArgs } $binding
  return $state.map_id
}

function Set-M1Stage([string]$Stage, [string]$Scope, [bool]$Join, [switch]$FullTier, [switch]$Persistent) {
  if ($Scope -cnotmatch '^m1_contest_[a-z0-9]+$') { throw "隔离域无效 $Scope" }
  $main = [IO.File]::ReadAllText((Join-Path $repo "server/main.lua"))
  $bridge = @'
local profileBridge = datastore_bridge.new({
  bootContext = bootContext,
  storageScope = storageScope,
})
'@
  $mode = 'local TEST_GATE_MODE = runtime.DEFAULT_TEST_GATE_MODE'
  $scopeAnchor = @'
local storageScope = runtime.resolve_storage_scope({
  mode = TEST_GATE_MODE,
  isStudio = bootContext.isStudio,
  hostIdentity = bootContext.hostIdentity,
})
'@
  $start = 'local instance = runtime.start(composedHooks, bootContext)'
  foreach ($anchor in $bridge, $mode, $scopeAnchor, $start) {
    if (-not $main.Contains($anchor)) { throw "请核对默认入口 $anchor" }
  }
  $isolatedScope = @"
assert(game:GetService("RunService"):IsStudio())
local storageScope = {
  mode = TEST_GATE_MODE,
  production = false,
  environment = "studio_test",
  testScope = "$Scope",
  dataStoreName = "se_cannon100_m0_profiles",
  reason = "m1_stage_isolation",
}
"@
  $main = $main.Replace($scopeAnchor, $isolatedScope)
  if ($Scope -cmatch '^m1_contest_load[a-z0-9]+$') {
    $prepare = [IO.File]::ReadAllText((Join-Path $repo "tools/e2e/m2_load_stage.lua"))
    $main = $main.Replace($bridge, @"
assert(storageScope.testScope:match("^m1_contest_load%w+$"))
$bridge
local prepareLoad = (function()
$prepare
end)()
prepareLoad(game, profileBridge, $($FullTier.ToString().ToLowerInvariant()), $($Persistent.ToString().ToLowerInvariant()))
"@)
  } else {
    $main = $main.Replace($bridge, @"
assert(storageScope.testScope:match("^m1_contest_%w+$"))
$bridge
"@)
  }
  if ($Join) {
    $main = $main.Replace($mode, 'local TEST_GATE_MODE = "test"')
    $beforeJoin = @'
assert(game:GetService("RunService"):IsStudio() and TEST_GATE_MODE == "test")
assert((profileBridge.isolation.testScope or ""):match("^m1_contest_%w+$"))
local registry = require("server.rules.session_registry")
local register, sync = registry.register_player, registry.handle_sync_request
local sender, request
registry.register_player = function(state, params, now)
  if params.actorKind == "player" then return { action = "held" } end
  return register(state, params, now)
end
registry.handle_sync_request = function(state, actor, payload, now)
  if actor.actorKind ~= "player" then return sync(state, actor, payload, now) end
  sender, request = actor, payload
  return { action = "held" }
end
local simulate = composedHooks.onSimulationStep
composedHooks.onSimulationStep = function(rt, dt)
  simulate(rt, dt)
  local bot = rt.registry.sessionsByAccount.bot_auto_1
  local paid = bot and bot.combat and bot.combat.pickup
  local player = sender and rt.playersByAccount[sender.accountKey]
  if not player or not paid or paid.status ~= "confirmed" or not paid.id:find(":chest:") then return end
  local site = rt.pickups.sites[1]
  rt.beforeJoin = { id = paid.id, at = paid.at, batch = site.batch, occupied = rt.registry.occupiedCapacity }
  botRunner:stop_autonomous()
  registry.register_player, registry.handle_sync_request = register, sync
  composedHooks.onSimulationStep = simulate
  rt:relay_client(player)
  rt:admit_verified_connection(player)
  local reply = sync(rt.registry, sender, request, game:GetService("World"):GetServerTime())
  if reply.message then
    reply.message.releaseHandshake = rt.releaseHandshake
  end
  rt:send_message(sender.accountKey, reply.message)
end
'@
    $main = $main.Replace($start, $beforeJoin + [Environment]::NewLine + $start)
  }
  $path = Join-Path $Stage "server/main.lua"
  [IO.File]::WriteAllText($path, $main)
  & luac -p $path
  if ($LASTEXITCODE -ne 0) { throw "验收入口语法错误" }
}

function Install-M1Build([string]$Source, [switch]$Restore) {
  $isRestore = $Restore -or ([IO.Path]::GetFullPath($Source).TrimEnd('\', '/') -ieq [IO.Path]::GetFullPath($repo).TrimEnd('\', '/'))
  $map = Confirm-M1Editor -AllowDirty:$isRestore
  if ($map -cne $suite.map) { throw "地图切换为 $map" }
  Push-Location -LiteralPath $Source
  try {
    $cli = Join-Path $repo "tools/cli.lua"
    $plan = & lua $cli deploy 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $plan -notmatch '([0-9]+ 新增, [0-9]+ 修改, 0 删除, [0-9]+ 未变)') {
      throw "部署预检未通过，请在仓库根运行 lua tools/cli.lua deploy 检查计划"
    }
    $changes = $Matches[1]
    Write-Host "[M1] $changes"
    $result = & lua $cli deploy --apply 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $result -notmatch '(?m)^editor_verified=true\s*$') {
      throw "部署或编辑器复核失败，退出码 $LASTEXITCODE，$result"
    }
  } finally {
    Pop-Location
  }
  if ((Confirm-M1Editor -AllowDirty:(-not $isRestore)) -cne $map) { throw "部署后地图编号变化" }
  return [ordered]@{ map = $map; plan = $changes; editor_verified = $true }
}
