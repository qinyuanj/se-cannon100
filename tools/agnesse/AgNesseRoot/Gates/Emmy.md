{
  "type": "test",
  "tags": ["l0"],
  "help": "L0 EmmyLua 诊断基线（仅依赖三端源码与诊断器入口）",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Emmy |
| --- | --- | --- | --- |
| inputs | client common server EggyAPI.lua .emmyrc.json tools/cli.lua tools/emmylua.lua tools/emmylua_baseline.txt tools/seam.lua tools/exit_code.lua |
| check | exit code of | lua tools/cli.lua emmylua | 0 |
