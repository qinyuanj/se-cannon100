local identity = require("common.core.identity")

describe("common.identity 仓库身份", function()
  it("repository 为 se-cannon100", function()
    assert.are.equal("se-cannon100", identity.repository)
  end)
end)
