{
  "type": "test",
  "tags": ["l1"],
  "help": "L1 纯规则与视图快速单测（零 tools 依赖）",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | UnitRules |
| --- | --- | --- | --- |
| inputs | client common server data tests/unit/se_cannon100 :(exclude)tests/unit/se_cannon100/integration :(exclude)tests/unit/se_cannon100/slow tests/support tests/fixtures tests/native/helper.lua .busted docs/game-spec.md docs/monetization.md docs/assets-and-map.md docs/m3-scene-receipt.json |
| check | exit code of | busted --run=full tests/unit/se_cannon100 | 0 |
