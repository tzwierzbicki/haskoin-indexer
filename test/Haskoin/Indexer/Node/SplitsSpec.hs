{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Which chain the block files hold, by the blocks of the splits of
-- Bitcoin Cash, and the sentence that refuses the files of another chain.
-- The hashes of Bitcoin Cash are those of the checkpoints of Bitcoin Cash
-- Node 29.2.0. A hash written @0…0a@ and the like is made up: it stands
-- for the block of another chain at that height.
module Haskoin.Indexer.Node.SplitsSpec (spec) where

import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Node.ChainMap (ChainBlock (..), LinkedBlock (..), chainBlock)
import Haskoin.Indexer.Node.Splits
import Haskoin.Indexer.RegtestData (blocksFolderOf, cashRegtest)
import Haskoin.Indexer.RegtestReads (chainAs)
import Haskoin.Network.Constants (bch, bchRegTest, btc, btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  describe "chainMismatch" $ do
    it "refuses for --net btc a chain whose block 478,559 is the first block of Bitcoin Cash" $
      describeMismatch "/data/blocks" <$> chainMismatch btc (chainWith [(478559, cash478559)])
        `shouldBe` Just "The block files in /data/blocks hold the chain of Bitcoin Cash: their block 478,559 is 000000000000000000651ef99cb9fcbe0dadde1d424bd9f15ff20136191a5eec, the first block of Bitcoin Cash after its split from Bitcoin, and --net btc is Bitcoin. Give the data folder of a node that runs Bitcoin Core."
    it "takes for --net btc a chain with another block at 478,559" $
      chainMismatch btc (chainWith [(478559, other)]) `shouldBe` Nothing
    it "takes for --net btc a chain that does not reach 478,559, whose blocks are those of both chains" $
      chainMismatch btc (chainWith []) `shouldBe` Nothing
    it "takes for --net bch the chain of Bitcoin Cash" $
      chainMismatch bch (chainWith [(478559, cash478559), (556767, cash556767), (661648, cash661648)]) `shouldBe` Nothing
    it "refuses for --net bch a chain with another block at 556,767, the first block after the split of Bitcoin SV, and names the block of Bitcoin Cash" $
      describeMismatch "/data/blocks" <$> chainMismatch bch (chainWith [(478559, cash478559), (556767, other), (661648, other)])
        `shouldBe` Just "The block files in /data/blocks do not hold the chain of Bitcoin Cash, which --net bch names: their block 556,767 is 00000000000000000000000000000000000000000000000000000000000000aa, and the one of Bitcoin Cash is 0000000000000000004626ff6e3b936941d341c5932ece4357eeccac44e6d56c, its first block after its split from Bitcoin SV. Give the data folder of a node that runs Bitcoin Cash Node."
    it "refuses for --net bch first the split that comes first: a chain of Bitcoin fails at 478,559" $
      fmap (\mismatch -> mismatch.found) (chainMismatch bch (chainWith [(478559, other), (556767, other), (661648, other)]))
        `shouldBe` Just (blockHash other)
    it "refuses for --net bch a chain that is right up to the split of eCash, at 661,648, and wrong there" $
      describeMismatch "/data/blocks" <$> chainMismatch bch (chainWith [(478559, cash478559), (556767, cash556767), (661648, other)])
        `shouldBe` Just "The block files in /data/blocks do not hold the chain of Bitcoin Cash, which --net bch names: their block 661,648 is 00000000000000000000000000000000000000000000000000000000000000aa, and the one of Bitcoin Cash is 0000000000000000029e471c41818d24b8b74c911071c4ef0b4a0509f9b5a8ce, its first block after its split from eCash. Give the data folder of a node that runs Bitcoin Cash Node."
    it "takes for --net bch a chain that ends between two splits, right up to its end" $
      chainMismatch bch (chainWith [(478559, cash478559)]) `shouldBe` Nothing
    it "takes any chain on regtest, which has no split: the files of a regtest node of Bitcoin Cash Node pass as those of btcreg, and only the name of the node refuses them" $ do
      chainMap <- chainAs bchRegTest (blocksFolderOf cashRegtest)
      let hashAt height = (\b -> b.block.hash) <$> chainBlock chainMap height
      (chainMismatch btcRegTest hashAt, chainMismatch bchRegTest hashAt) `shouldBe` (Nothing, Nothing)
  where
    cash478559 = "000000000000000000651ef99cb9fcbe0dadde1d424bd9f15ff20136191a5eec"
    cash556767 = "0000000000000000004626ff6e3b936941d341c5932ece4357eeccac44e6d56c"
    cash661648 = "0000000000000000029e471c41818d24b8b74c911071c4ef0b4a0509f9b5a8ce"
    other = "00000000000000000000000000000000000000000000000000000000000000aa"

-- | A chain, as the hash of its block at a height, that holds these blocks
-- at the heights of the splits and reaches the highest of them.
chainWith :: [(BlockHeight, Text)] -> BlockHeight -> Maybe BlockHash
chainWith blocks height = Map.lookup height (Map.fromList [(at, blockHash hash) | (at, hash) <- blocks])
