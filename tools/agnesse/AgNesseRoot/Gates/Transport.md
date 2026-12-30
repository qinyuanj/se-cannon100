{
  "type": "test",
  "tags": ["l3", "slow"],
  "help": "L3 真实 Git、CLI 子进程与传输集成测试",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Transport |
| --- | --- | --- | --- |
| inputs | tools/cli.lua tools/deploy.lua tools/deploy_core.lua tools/sync.lua tools/sync_plan.lua tools/git_hooks.lua tools/test.lua tools/test_snapshot.lua tools/eggy_workspace.lua tools/editor_cli.lua tools/editor_finalize.lua tools/seam.lua tools/exit_code.lua tests/native/slow tests/native/helper.lua tests/support/fs_fixture.lua tests/support/interpreter.lua tests/support/transport_fixture.lua .busted AGENTS.md |
| check | exit code of | busted --run=full tests/native/slow | 0 |
