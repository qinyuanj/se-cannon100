-- #76 仅登记本图编辑器草稿双表复读的身份。正式 ProductId 待分配。
-- 24 项均为单件，商店管理器的永久周期回读为 0，Visible 和 ShowInMall 均开启。
local function single(rawId, commodityId)
  return {
    rawId = rawId,
    commodityId = commodityId,
    commodityInfos = { { commodityId = commodityId, commodityNum = 1 } },
    purchaseLimitType = 0,
    visible = true,
  }
end

return {
  studio_test = {
    berry_50 = single("azNWClBQdp6UY/ww", 1021164589),
    berry_200 = single("azNYF1BQdp6UY/wy", 1433697766),
    berry_600 = single("azNYGFBQdp6UY/wz", 1427950458),
    berry_2000 = single("azNYG1BQdp6UY/w0", 1509051498),
    diamond_100 = single("azNXklBQdp6UY/wx", 1609026946),
    diamond_200 = single("azNYHVBQdp6UY/w1", 1889868153),
    diamond_500 = single("azNYH1BQdp6UY/w2", 1317096931),
    diamond_1500 = single("azNYIVBQdp6UY/w3", 1867793770),
    diamond_3000 = single("azNYJFBQdp6UY/w4", 1169372247),
    starter_pack = single("azNYJVBQdp6UY/w5", 1659195944),
    ship_pack = single("azNYJ1BQdp6UY/w6", 1291401935),
    auto_aim = single("azNYKlBQdp6UY/w7", 2051809358),
    revive_now = single("azNYLFBQdp6UY/w8", 1569176689),
    revive_safe = single("azNYLlBQdp6UY/w9", 1016808910),
    skin_01 = single("azNYL1BQdp6UY/w+", 1276000998),
    skin_02 = single("azNYMVBQdp6UY/w/", 1265332796),
    skin_03 = single("azNYMlBQdp6UY/xA", 1943533808),
    skin_04 = single("azNYNFBQdp6UY/xB", 1675875265),
    skin_05 = single("azNYNVBQdp6UY/xC", 1055180799),
    skin_06 = single("azNYN1BQdp6UY/xD", 1715825005),
    skin_07 = single("azNYOFBQdp6UY/xE", 1497040303),
    skin_08 = single("azNYOlBQdp6UY/xF", 1111829645),
    skin_09 = single("azNYO1BQdp6UY/xG", 2099998799),
    skin_10 = single("azNYPVBQdp6UY/xH", 1391779634),
  },
  server_test = {},
  production = {},
}
