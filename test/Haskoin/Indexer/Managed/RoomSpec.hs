{-# LANGUAGE DuplicateRecordFields #-}

-- | The room on the drive that a first start of the node of the indexer
-- asks for.
module Haskoin.Indexer.Managed.RoomSpec (spec) where

import Haskoin.Indexer.Managed.Room
import Haskoin.Network.Constants (bch, bchRegTest, bchTest4, btc, btcRegTest, btcTest4)
import Test.Hspec

spec :: Spec
spec = describe "the room for a node of the indexer" $ do
  it "is 910 GB for the node of mainnet and 338 GB for the first build of its index" $
    needOf btc `shouldBe` Need {node = 910, build = 338}
  it "is enough on one drive with more than both together" $
    -- 910 + 338 = 1,248 GB
    shortOf btc "/d/node" "/d/index" Drives {node = 1248000000000, index = 1248000000000, same = True} `shouldBe` Nothing
  it "is short on one drive that has the room of the node but not of the build too" $
    shortOf btc "/d/node" "/d/index" Drives {node = 1000000000000, index = 1000000000000, same = True}
      `shouldBe` Just "The drive of /d/node has 1000 GB free. The node of btc needs 910 GB there or more, and the first build of the index 338 GB: 1248 GB in all. Free some room, or give folders on other drives with --node-data and --dir."
  it "is enough on two drives that each have the room of their part" $
    shortOf btc "/a/node" "/b/index" Drives {node = 910000000000, index = 338000000000, same = False} `shouldBe` Nothing
  it "is short when the drive of the node is too small" $
    shortOf btc "/a/node" "/b/index" Drives {node = 500000000000, index = 900000000000, same = False}
      `shouldBe` Just "The drive of /a/node has 500 GB free, and the node of btc needs 910 GB there or more. Free some room, or give folders on other drives with --node-data and --dir."
  it "is short when the drive of the index is too small" $
    shortOf btc "/a/node" "/b/index" Drives {node = 2000000000000, index = 100000000000, same = False}
      `shouldBe` Just "The drive of /b/index has 100 GB free, and the first build of the index needs 338 GB there or more. Free some room, or give folders on other drives with --node-data and --dir."
  it "is 15 GB for the node of testnet4 and 4 GB for the first build of its index" $
    needOf btcTest4 `shouldBe` Need {node = 15, build = 4}
  it "is never short for regtest, whose chain is what the user mines" $
    shortOf btcRegTest "/d/node" "/d/index" Drives {node = 0, index = 0, same = True} `shouldBe` Nothing
  it "is 254 GB for the node of mainnet Bitcoin Cash and 113 GB for the first build of its index" $
    needOf bch `shouldBe` Need {node = 254, build = 113}
  it "is 1 GB for the node of testnet4 of Bitcoin Cash and 1 GB for the first build of its index" $
    needOf bchTest4 `shouldBe` Need {node = 1, build = 1}
  it "is never short for the regtest of Bitcoin Cash" $
    shortOf bchRegTest "/d/node" "/d/index" Drives {node = 0, index = 0, same = True} `shouldBe` Nothing
