function Start-C3Helm([string]$Bottles = "") {
  $report.c3.sailing = @()
  foreach ($platform in "server", "client") {
    Read-DuelProbe $platform m1_helm_probe | Out-Null
  }
  if ($Bottles -and $Bottles -cnotmatch '^-?\d+,-?\d+(;-?\d+,-?\d+)*$') { throw "瓶位需用 x,z 分号分隔" }
  Invoke-DuelCode server "return require('server.main').m1Helm.bottles('$Bottles')" | Out-Null
}

function Stop-C3Helm {
  if (-not $report.c3.Contains("sailing")) { return }
  foreach ($platform in "client", "server") {
    Invoke-DuelCode $platform "local h=require('$platform.main').m1Helm if h then h.stop() end return 'ok'" | Out-Null
  }
}

function Move-C3Ship([ValidateSet("A","B")][string]$Side, [double]$X, [double]$Z,
    [Nullable[double]]$Heading, [string]$Bottle) {
  $platform = if ($Side -eq "A") { "client" } else { "server" }
  $handle = "require('$platform.main').m1Helm"
  $angle = if ($null -eq $Heading) { "nil" } else { "$Heading" }
  Invoke-DuelCode $platform "return $handle.course($X,$Z,$angle,'$Bottle')" | Out-Null
  $last = Wait-Duel {
    $line = Invoke-DuelCode $platform "return $handle.read()"
    $route = Read-ProbeFields $line M1_HELM
    if ($route.error -ne "nil") { throw "$Side 航向 ($X,$Z) 失败 $line" }
    if ($route.done -eq "true") { return $route }
  } "$Side 未驶到 ($X,$Z)" 60
  $report.c3.sailing += [ordered]@{
    side = $Side; target = "$X,$Z"; heading = $Heading; x = [double]$last.x; z = [double]$last.z
  }
}

function Collect-C3Bottle([ValidateSet("A","B")][string]$Side, [int]$Roll, [int]$X, [int]$Z,
    [Nullable[double]]$Heading) {
  $handle = "require('server.main').m1Helm"
  $bottle = Wait-Duel {
    $id = Invoke-DuelCode server "return $handle.bottle($X,$Z,$Roll)"
    if ($id -match ':bottle:\d+$') { return $id }
  } "未在 ($X,$Z) 刷出预定漂流瓶" 55
  Move-C3Ship $Side $X $Z $Heading $bottle
  $claim = Wait-Duel {
    $receipt = Invoke-DuelCode server "return $handle.received('$Side','$bottle')"
    if ($receipt -like "row=*") { return $receipt }
  } "$Side 驶过 ($X,$Z) 未领到 $bottle" 15
  $report.c3.sailing[-1].pickup = "$bottle $claim"
}
