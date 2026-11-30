{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | A settled block as haskoin-store describes it, from its entry of the
-- table of blocks and its coinbase.
module Haskoin.Indexer.Settled.BlocksSpec (spec) where

import Data.Either (isLeft)
import Haskoin.Indexer.Files.Blocks (BlockEntry, blockAt)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Blocks (settledBlockData)
import Haskoin.Indexer.Settled.Index (Index (..))
import Haskoin.Network.Constants (bch, btcRegTest)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Transaction.Common (Tx (..), TxOut (..))
import Test.Hspec

spec :: Spec
spec = aroundAll withRegtestIndex . describe "settledBlockData" $ do
  it "gives block 132 the weight that the node gives it, 2,826, on a network with SegWit" $ \regtest ->
    withEntry132 regtest $ \entry ->
      (.weight) <$> settledBlockData btcRegTest 132 entry coinbase132 [] `shouldBe` Right 2826
  it "gives a block the weight 0 on a network without SegWit, as haskoin-store does" $ \regtest ->
    withEntry132 regtest $ \entry ->
      (.weight) <$> settledBlockData bch 132 entry coinbase132 [] `shouldBe` Right 0
  it "leaves the outputs of the coinbase out of the sum of the outputs" $ \regtest ->
    withEntry132 regtest $ \entry ->
      -- 11,199,990,000 of all the outputs of block 132, less 5,000,117,345
      (.outputs) <$> settledBlockData btcRegTest 132 entry coinbase132 [] `shouldBe` Right 6199872655
  it "refuses a coinbase whose outputs are more than all the outputs of the block" $ \regtest ->
    withEntry132 regtest $ \entry ->
      settledBlockData btcRegTest 132 entry (coinbasePaying 11199990001) [] `shouldSatisfy` isLeft
  where
    withEntry132 :: Regtest -> (BlockEntry -> IO ()) -> IO ()
    withEntry132 regtest action = maybe (expectationFailure "the table has no block 132") action (blockAt regtest.index.blocks 132)
    -- The coinbase of block 132 claims 5,000,117,345 satoshis: only the
    -- sum of its outputs matters here
    coinbase132 = coinbasePaying 5000117345
    coinbasePaying value = Tx {version = 1, inputs = [], outputs = [TxOut {value, script = ""}], witness = [], locktime = 0}
