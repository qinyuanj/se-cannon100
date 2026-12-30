{
  "type": "test",
  "tags": ["l2"],
  "help": "L2 轻量 E2E 探针离线单测",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | E2EProbes |
| --- | --- | --- | --- |
| inputs | client common server tools/e2e tools/eggy_workspace.lua tools/seam.lua tests/native/probes tests/support tests/native/helper.lua .busted |
| check | exit code of | busted --run=full tests/native/probes | 0 |
