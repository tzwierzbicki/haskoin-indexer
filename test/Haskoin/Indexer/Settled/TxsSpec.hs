{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The ids of transactions by their numbers: which numbers share a read
-- of the table of ids, and the ids of the settled files.
module Haskoin.Indexer.Settled.TxsSpec (spec) where

import Data.Vector.Unboxed qualified as VU
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Confirmed (settledOnly)
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..), runLookup)
import Haskoin.Indexer.Settled.Txs (NearRun (..), idsOf, nearRuns, nearRunsIn)
import Test.Hspec

spec :: Spec
spec = do
  runsSpec
  idsSpec

runsSpec :: Spec
runsSpec = describe "nearRuns" $ do
  it "puts numbers that follow each other in one run" $
    nearRuns [10, 11, 12] `shouldBe` [[10, 11, 12]]
  it "puts two numbers 129 apart, with 128 records between them, in one run" $
    nearRuns [10, 139] `shouldBe` [[10, 139]]
  it "puts two numbers 130 apart in two runs" $
    nearRuns [10, 140] `shouldBe` [[10], [140]]
  it "joins a falling list, as a history newest first, and keeps its order" $
    nearRuns [500, 450, 400] `shouldBe` [[500, 450, 400]]
  it "lets a run span 1,024 records" $
    -- The 11 numbers 0 to 1,000, then 1,023: records 0 to 1,023
    map length (nearRuns ([0, 100 .. 1000] <> [1023])) `shouldBe` [12]
  it "starts another run where one would span more than 1,024 records" $
    -- Records 0 to 1,024 would be 1,025
    nearRuns ([0, 100 .. 1000] <> [1024]) `shouldBe` [[0, 100 .. 1000], [1024]]
  it "keeps a number given twice in its run, twice" $
    nearRuns [7, 7] `shouldBe` [[7, 7]]
  it "gives no run for no number" $
    nearRuns [] `shouldBe` []
  it "gives the same runs of an array, each by its first rank, its count, its lowest and its highest number" $
    -- 650 and 500 are 150 apart, and 500 to 400 near each other
    nearRunsIn (VU.fromList [650, 500, 400, 450, 1, 1])
      `shouldBe` [NearRun {from = 0, size = 1, low = 650, high = 650}, NearRun {from = 1, size = 3, low = 400, high = 500}, NearRun {from = 4, size = 2, low = 1, high = 1}]

idsSpec :: Spec
idsSpec = aroundAll withRegtestIndex . describe "idsOf" $ do
  it "gives the ids of transactions in the order of their numbers, from the table of ids" $ \regtest ->
    -- Transaction 406 is the coinbase of block 132, 122 tx 1 of block 121
    runLookup (idsOf (settledOnly regtest.index) AddressFile [406, 122])
      `shouldReturn` Right [txHash "e34776428adeb3ce0e2f6951dfc34c536bbd070081da7445e7c7ce91f1fa44dd", txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"]
  it "reads the table once for numbers near each other, and nothing else" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- runLookup (idsOf (settledOnly index) AddressFile [406, 410, 408])
    -- Records 406 to 410: 5 × 32 bytes from byte 406 × 32
    (\noted -> (noted.ids, length noted.txs, length noted.blocks)) <$> readsSoFar `shouldReturn` ([(12992, 160)], 0, 0)
  it "reads the table twice for two numbers 284 apart" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- runLookup (idsOf (settledOnly index) AddressFile [406, 122])
    length . (\noted -> noted.ids) <$> readsSoFar `shouldReturn` 2
  it "refuses a number past the 530 transactions of the chain, as a defect of the file that names it" $ \regtest -> do
    found <- runLookup (idsOf (settledOnly regtest.index) SpendersFile [529, 530])
    found `shouldSatisfy` \case
      Left (IndexDefect SpendersFile _) -> True
      _ -> False
