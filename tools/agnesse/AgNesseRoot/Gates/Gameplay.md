{
  "type": "test",
  "tags": [],
  "help": "TLA+ 玩法模型与负例自测",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Gameplay |
| --- | --- | --- | --- |
| inputs | common server tests/tla tools/check_gameplay.ps1 |
| check | exit code of | pwsh -NoProfile -File tools/check_gameplay.ps1 -SelfTest | 0 |
