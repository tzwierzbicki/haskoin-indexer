{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}

-- | A settled block as haskoin-store describes it, from its entry of the
-- table of blocks, and its subsidy from the height at which its chain switched to the one-minute blocks of Bitcoin Cash.
--
-- The subsidies are those of the test vectors of CHIP-2025-03 \"Faster
-- Blocks\" 1.3.1 (@tests\/subsidy\/subsidy.json@, @blockSpotChecks@ and
-- @halvingsActivation@), each worked again by hand with the rule of the
-- specification: a ten-minute block adds 600 ticks to its chain and a
-- one-minute block 60; the chunk of a block is (tick + 599) \/ 600; its
-- halvings are chunk \/ 210,000 (150 on regtest); its subsidy is
-- 5,000,000,000 halved so many times, then times 60 \/ 600 for a
-- one-minute block.
module Haskoin.Indexer.Settled.BlocksSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), blockAt)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Blocks (ChainBlock (..), settledBlock, storeBlock)
import Haskoin.Indexer.Settled.Index (Index (..))
import Haskoin.Network.Constants (KnownNetwork, bch, bchRegTest, btc, btcRegTest)
import Haskoin.Network.Data (Net (..), Network)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Transaction.Common (Satoshi (..))
import Test.Hspec

spec :: Spec
spec = aroundAll withRegtestIndex . describe "settledBlock" $ do
  it "gives block 132 the weight that the node gives it, 2,826, on a network with SegWit" $ \regtest ->
    withEntry132 regtest $ \entry ->
      (.weight) <$> described btcRegTest entry `shouldBe` Right 2826
  it "gives a block the weight 0 on a network without SegWit, as haskoin-store does" $ \regtest ->
    withEntry132 regtest $ \entry ->
      (.weight) <$> described bch entry `shouldBe` Right 0
  it "leaves the outputs of the coinbase out of the sum of the outputs" $ \regtest ->
    withEntry132 regtest $ \entry ->
      -- 11,199,990,000 of all the outputs of block 132, less 5,000,117,345
      (.outputs.get) <$> described btcRegTest entry `shouldBe` Right 6199872655
  it "refuses a coinbase whose outputs are more than all the outputs of the block" $ \regtest ->
    withEntry132 regtest $ \entry ->
      -- one satoshi more than the 11,199,990,000 of all the outputs
      settledBlock btcRegTest Nothing 132 hash132 (paidByCoinbase 11199990001 entry) BS.empty `shouldSatisfy` isLeft
  describe "the subsidy on Bitcoin Cash, on a chain that switched to one-minute blocks at block 1,000,000" $ do
    it "pays block 1,000,000, the last ten-minute block, 312,500,000 satoshis" $ \regtest ->
      -- tick 600 × 1,000,000 = 600,000,000; chunk 1,000,000; 1,000,000 / 210,000 = 4 halvings;
      -- 5,000,000,000 / 2^4 = 312,500,000
      subsidyOn regtest bch (Just 1000000) 1000000 `shouldBe` Right 312500000
    it "pays block 1,000,001, the first one-minute block, a tenth of that: 31,250,000 satoshis" $ \regtest ->
      -- tick 600,000,000 + 60 = 600,000,060; chunk 600,000,659 / 600 = 1,000,001; 4 halvings;
      -- 312,500,000 × 60 / 600 = 31,250,000
      subsidyOn regtest bch (Just 1000000) 1000001 `shouldBe` Right 31250000
    it "pays block 1,499,990, the last block before the next halving, 31,250,000 satoshis" $ \regtest ->
      -- tick 600,000,000 + 60 × 499,990 = 629,999,400; chunk 629,999,999 / 600 = 1,049,999;
      -- 1,049,999 / 210,000 = 4 halvings; 312,500,000 × 60 / 600 = 31,250,000
      subsidyOn regtest bch (Just 1000000) 1499990 `shouldBe` Right 31250000
    it "halves at block 1,499,991, not at block 1,050,000: 15,625,000 satoshis" $ \regtest ->
      -- tick 629,999,460; chunk 630,000,059 / 600 = 1,050,000; 1,050,000 / 210,000 = 5 halvings;
      -- 5,000,000,000 / 2^5 = 156,250,000; 156,250,000 × 60 / 600 = 15,625,000
      subsidyOn regtest bch (Just 1000000) 1499991 `shouldBe` Right 15625000
    it "pays the ten blocks of one chunk of ten minutes the same: block 1,500,000 pays 15,625,000 satoshis" $ \regtest ->
      -- tick 600,000,000 + 60 × 500,000 = 630,000,000; chunk 630,000,599 / 600 = 1,050,000; 5 halvings
      subsidyOn regtest bch (Just 1000000) 1500000 `shouldBe` Right 15625000
  describe "the subsidy on Bitcoin Cash, on a chain that has not switched" $ do
    it "pays block 1,000,001 what its height gives: 312,500,000 satoshis" $ \regtest ->
      -- 1,000,001 / 210,000 = 4 halvings; 5,000,000,000 / 2^4 = 312,500,000
      subsidyOn regtest bch Nothing 1000001 `shouldBe` Right 312500000
    it "halves at block 1,050,000: 156,250,000 satoshis" $ \regtest ->
      -- 1,050,000 / 210,000 = 5 halvings; 5,000,000,000 / 2^5 = 156,250,000
      subsidyOn regtest bch Nothing 1050000 `shouldBe` Right 156250000
  describe "the subsidy on the regtest of Bitcoin Cash, whose halvings are 150 chunks apart, with one-minute blocks from block 1" $ do
    it "pays block 1,490 a tenth of 50 coins: 500,000,000 satoshis" $ \regtest ->
      -- tick 60 × 1,490 = 89,400; chunk 89,999 / 600 = 149; 149 / 150 = 0 halvings;
      -- 5,000,000,000 × 60 / 600 = 500,000,000
      subsidyOn regtest bchRegTest (Just 0) 1490 `shouldBe` Right 500000000
    it "halves at block 1,491: 250,000,000 satoshis" $ \regtest ->
      -- tick 89,460; chunk 90,059 / 600 = 150; 150 / 150 = 1 halving;
      -- 2,500,000,000 × 60 / 600 = 250,000,000
      subsidyOn regtest bchRegTest (Just 0) 1491 `shouldBe` Right 250000000
  describe "the subsidy on Bitcoin, which never switches" $ do
    it "pays block 839,999 of mainnet 625,000,000 satoshis and block 840,000 half of that" $ \regtest -> do
      -- 839,999 / 210,000 = 3 halvings: 5,000,000,000 / 2^3 = 625,000,000;
      -- 840,000 / 210,000 = 4 halvings: 5,000,000,000 / 2^4 = 312,500,000
      subsidyOn regtest btc Nothing 839999 `shouldBe` Right 625000000
      subsidyOn regtest btc Nothing 840000 `shouldBe` Right 312500000
    it "pays block 1,499,991 of mainnet what its height gives: 39,062,500 satoshis" $ \regtest ->
      -- 1,499,991 / 210,000 = 7 halvings; 5,000,000,000 / 2^7 = 39,062,500
      subsidyOn regtest btc Nothing 1499991 `shouldBe` Right 39062500
  where
    -- The subsidy of a block at a height of a network, on a chain that
    -- switched at a height or did not: the entry, which the subsidy does
    -- not depend on, is the one of block 132
    subsidyOn ::
      (KnownNetwork n) => Regtest 'BtcRegTest -> Network n -> Maybe BlockHeight -> BlockHeight -> Either String Word64
    subsidyOn regtest network switched height = case blockAt regtest.index.blocks 132 of
      Nothing -> Left "the table has no block 132"
      Just entry -> (.subsidy) <$> settledBlock network switched height hash132 entry BS.empty
    withEntry132 :: Regtest 'BtcRegTest -> (BlockEntry -> IO ()) -> IO ()
    withEntry132 regtest action = maybe (expectationFailure "the table has no block 132") action (blockAt regtest.index.blocks 132)
    -- Block 132 on a network, in the type of haskoin-core
    described :: (KnownNetwork n) => Network n -> BlockEntry -> Either String (BlockData n)
    described network entry = storeBlock network <$> settledBlock network Nothing 132 hash132 entry BS.empty
    -- No answer of these depends on the hash
    hash132 = blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0"
    paidByCoinbase :: Word64 -> BlockEntry -> BlockEntry
    paidByCoinbase minted BlockEntry {minted = _, ..} = BlockEntry {minted, ..}
