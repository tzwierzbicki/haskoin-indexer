{-# LANGUAGE DuplicateRecordFields #-}

-- | The room on the drive that a first start of the node of the indexer
-- asks for.
module Haskoin.Indexer.Managed.RoomSpec (spec) where

import Haskoin.Indexer.Audience (Audience (..))
import Haskoin.Indexer.Managed.Room
import Haskoin.Network.Constants (bch, bchRegTest, bchTest4, btc, btcRegTest, btcTest4)
import Test.Hspec

spec :: Spec
spec = describe "the room for a node of the indexer" $ do
  it "is 910 GB for the node of mainnet and 265 GB for the first build of its index" $
    needOf btc `shouldBe` Need {node = 910, build = 265}
  it "is enough on one drive with more than both together" $
    -- 910 + 265 = 1,175 GB
    shortOf btc "/d/node" "/d/index" Drives {node = 1175000000000, index = 1175000000000, same = True} `shouldBe` Nothing
  it "is short on one drive that has the room of the node but not of the build too" $
    shortOf btc "/d/node" "/d/index" Drives {node = 1000000000000, index = 1000000000000, same = True}
      `shouldBe` Just "The drive of /d/node has 1000 GB free. The node of btc needs 910 GB there or more, and the first build of the index 265 GB: 1175 GB in all. Free some room, or give folders on other drives with --node-data and --dir."
  it "is enough on two drives that each have the room of their part" $
    shortOf btc "/a/node" "/b/index" Drives {node = 910000000000, index = 265000000000, same = False} `shouldBe` Nothing
  it "is short when the drive of the node is too small" $
    shortOf btc "/a/node" "/b/index" Drives {node = 500000000000, index = 900000000000, same = False}
      `shouldBe` Just "The drive of /a/node has 500 GB free, and the node of btc needs 910 GB there or more. Free some room, or give folders on other drives with --node-data and --dir."
  it "is short when the drive of the index is too small" $
    shortOf btc "/a/node" "/b/index" Drives {node = 2000000000000, index = 100000000000, same = False}
      `shouldBe` Just "The drive of /b/index has 100 GB free, and the first build of the index needs 265 GB there or more. Free some room, or give folders on other drives with --node-data and --dir."
  it "is 15 GB for the node of testnet4 and 3 GB for the first build of its index" $
    needOf btcTest4 `shouldBe` Need {node = 15, build = 3}
  it "is never short for regtest, whose chain is what the user mines" $
    shortOf btcRegTest "/d/node" "/d/index" Drives {node = 0, index = 0, same = True} `shouldBe` Nothing
  it "is 254 GB for the node of mainnet Bitcoin Cash and 76 GB for the first build of its index" $
    needOf bch `shouldBe` Need {node = 254, build = 76}
  it "is 1 GB for the node of testnet4 of Bitcoin Cash and 1 GB for the first build of its index" $
    needOf bchTest4 `shouldBe` Need {node = 1, build = 1}
  it "is never short for the regtest of Bitcoin Cash" $
    shortOf bchRegTest "/d/node" "/d/index" Drives {node = 0, index = 0, same = True} `shouldBe` Nothing
  describe "in wallet mode" $ do
    it "is short on one drive without the room of the pruned node and of the wallet index, 22 and 9 GB on Bitcoin" $
      -- 22 + 9 = 31 GB
      walletShortOf ProgramUser btc "/d/node" "/d/index" Drives {node = 25000000000, index = 25000000000, same = True}
        `shouldBe` Just "The drive of /d/node has 25 GB free. The node of btc needs 22 GB there or more, and the wallet index 9 GB: 31 GB in all. Free some room, or give folders on other drives with --node-data and --dir."
    it "tells a program that embeds the indexer, which chooses the folders, to free room on the drive, and names no option" $
      -- 22 + 9 = 31 GB
      walletShortOf EmbeddingUser btc "/d/node" "/d/index" Drives {node = 25000000000, index = 25000000000, same = True}
        `shouldBe` Just "The drive of /d/node has 25 GB free. The node of btc needs 22 GB there or more, and the wallet index 9 GB: 31 GB in all. Free some room on that drive."
    it "is enough on one drive with the room of both" $
      walletShortOf ProgramUser btc "/d/node" "/d/index" Drives {node = 31000000000, index = 31000000000, same = True} `shouldBe` Nothing
    it "is short with a node of the user's when the drive of the index has less than the wallet index needs" $
      walletIndexShortOf btc "/d/index" 5000000000
        `shouldBe` Just "The drive of /d/index has 5 GB free, and the wallet index needs 9 GB there or more. Free some room, or give a folder on another drive with --dir."
    it "is enough with a node of the user's when the drive of the index has the room of the wallet index" $
      walletIndexShortOf btc "/d/index" 9000000000 `shouldBe` Nothing
    it "counts the key sets of 531 blocks of 32 MB in the wallet index of Bitcoin Cash" $
      -- 1.9 GB of seen set, 0.18 of blocks.dat, 0.75 of the rest and 2.4
      -- of key sets: 5.23 GB, rounded up to 6
      walletIndexShortOf bch "/d/index" 5000000000
        `shouldBe` Just "The drive of /d/index has 5 GB free, and the wallet index needs 6 GB there or more. Free some room, or give a folder on another drive with --dir."
    it "is never short on regtest" $
      (walletShortOf ProgramUser btcRegTest "/d/node" "/d/index" Drives {node = 0, index = 0, same = True}, walletIndexShortOf bchRegTest "/d/index" 0) `shouldBe` (Nothing, Nothing)
