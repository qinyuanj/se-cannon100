local identity = require("common.identity")

describe("common.identity 仓库身份", function()
  it("repository 为 se-cannon", function()
    assert.are.equal("se-cannon", identity.repository)
  end)
end)
