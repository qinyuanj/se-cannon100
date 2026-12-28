{
  "type": "test",
  "tags": [],
  "help": "防重、旧包拒绝与账本重放的定向变异",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Mutations |
| --- | --- | --- | --- |
| inputs | common server tests/support tests/native/helper.lua tests/unit/se_cannon100/ship_control_test.lua tests/unit/se_cannon100/profile_store_test.lua .busted uml-quality.json tools/check_mutations.ps1 |
| check | exit code of | pwsh -NoProfile -File tools/check_mutations.ps1 | 0 |
