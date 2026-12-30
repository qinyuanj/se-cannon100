{
  "type": "test",
  "tags": ["l2"],
  "help": "L2 防重、旧包拒绝与账本重放的定向变异",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Mutations |
| --- | --- | --- | --- |
| inputs | common :(exclude)common/domain/release_manifest.lua :(exclude)common/assets/official_catalog.lua :(exclude)common/assets/custom_image_manifest.lua :(exclude)common/packages server/rules tests/support/datastore_fixture.lua tests/native/helper.lua tests/unit/se_cannon100/ship_control_test.lua tests/unit/se_cannon100/integration/profile_store_test.lua .busted uml-quality.json tools/check_mutations.ps1 |
| check | exit code of | pwsh -NoProfile -File tools/check_mutations.ps1 | 0 |
