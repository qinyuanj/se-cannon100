# 在仓库根运行，缺省只输出离线预检清单。
$ErrorActionPreference = "Stop"
$plan = & lua -e 'print(require("dkjson").encode(require("tools.e2e.m3_verify_probe").plan()))'
if ($LASTEXITCODE -ne 0) { throw "生成 M3 预检清单失败" }
$plan
