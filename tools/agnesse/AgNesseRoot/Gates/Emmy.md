{
  "type": "test",
  "tags": [],
  "help": "EmmyLua 诊断基线",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Emmy |
| --- | --- | --- | --- |
| inputs | client common server tools EggyAPI.lua .emmyrc.json |
| check | exit code of | lua tools/cli.lua emmylua | 0 |
