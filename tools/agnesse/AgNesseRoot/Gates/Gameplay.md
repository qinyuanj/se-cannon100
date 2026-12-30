{
  "type": "test",
  "tags": ["l2.5"],
  "help": "L2.5 TLA+ 玩法模型与负例自测（TLC 导出表未变时命中二级缓存）",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Gameplay |
| --- | --- | --- | --- |
| inputs | common :(exclude)common/domain/release_manifest.lua :(exclude)common/assets/official_catalog.lua :(exclude)common/assets/custom_image_manifest.lua :(exclude)common/packages server/rules tests/tla tools/check_gameplay.ps1 |
| check | exit code of | pwsh -NoProfile -File tools/check_gameplay.ps1 -SelfTest | 0 |
