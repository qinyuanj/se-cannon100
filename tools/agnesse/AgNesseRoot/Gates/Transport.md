{
  "type": "test",
  "tags": [],
  "help": "真实 Git、CLI 子进程与传输",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Transport |
| --- | --- | --- | --- |
| inputs | tools tests/native tests/support .busted AGENTS.md |
| check | exit code of | busted --run=full tests/native/slow | 0 |
