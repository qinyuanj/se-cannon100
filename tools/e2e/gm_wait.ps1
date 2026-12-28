# 调试和验收共用。只有收到服务端的目标时刻才能推进客户端表现时钟。
function Invoke-GmWait([ValidateSet("chest","revival")][string]$Kind) {
  function Invoke-Clock([string]$Side, [string]$Code) {
    $params = @("exec", "--platform", $Side, "--exec-timeout", "15")
    if ($Code) { $params += $Code }
    else { $params += @("--file", (Join-Path $PSScriptRoot "gm_wait_probe.lua")) }
    $reply = (Invoke-CliJson $params).Data
    if (-not $reply.success -or $reply.execution_mode -ne "sync_eval" -or $reply.result_truncated) {
      throw "时钟 $Side 调用失败 $($reply.error.message)"
    }
    return ([string]$reply.result).Trim()
  }
  foreach ($side in "server", "client") {
    if ((Invoke-Clock $side) -cne "ready") { throw "$side 时钟启动失败" }
  }
  $deadline = [DateTime]::UtcNow.AddSeconds(50)
  do {
    $reply = Invoke-Clock server "return require('server.main').gmClock.advance('$Kind')"
    if ($reply -like "BUSY *") {
      Start-Sleep -Milliseconds 200
      continue
    }
    if ($reply -cnotmatch '^GM_(STEP|WAIT) .*offset=([0-9]+\.[0-9]+)$') { throw "快进失败 $reply" }
    $offset = $Matches[2]
    if ((Invoke-Clock client "return require('client.main').gmClock.sync($offset)") -cne "synced") {
      throw "双端时钟同步失败"
    }
    if ($reply -like "GM_WAIT *") { return $reply }
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "等候 $Kind 到期超时 $reply"
}
