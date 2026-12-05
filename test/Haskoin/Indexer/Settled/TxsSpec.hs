{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The ids of transactions by their numbers, and the walk of the inputs
-- of a spender: which numbers share a read of the table of ids, the ids
-- of the settled files, and the inputs of a transaction that spend some
-- outpoints, read from its bytes.
module Haskoin.Indexer.Settled.TxsSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Map.Strict qualified as Map
import Data.Serialize (decode, encode)
import Haskoin.Block.Common (Block (..))
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.RegtestData (loadBlockAt)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Confirmed (settledOnly)
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..), runLookup)
import Haskoin.Indexer.Settled.Txs (idsOf, inputsSpending, nearRuns)
import Haskoin.Transaction.Common (OutPoint (..))
import Test.Hspec

spec :: Spec
spec = do
  runsSpec
  outpointsSpec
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

outpointsSpec :: Spec
outpointsSpec = describe "inputsSpending" $ do
  -- Tx 1 of block 126, fd2fe552..., spends output 0 of three
  -- transactions, in its inputs 0, 1 and 2; tx 1 of block 121,
  -- 97f612f2..., output 0 of one
  let first = OutPoint (txHash "76cbf6d5431d450ad5b68251691763499ee99e7d71f9c55e27177caa5f0b68b5") 0
      third = OutPoint (txHash "a1195c05bbb82b2b5e0ede2c858dbc793aadbb82735d7febfc23ab37da83e808") 0
      alone = OutPoint (txHash "a029177ce27dcc35dfbe24508c736ca06003042c4c812337d6b4ac9a9cf01da9") 0
  it "gives the index of the input that spends each outpoint asked, in a transaction with a witness" $ do
    raw <- txOfBlock 126 1
    Map.fromList <$> inputsSpending [third, first] raw `shouldBe` Right (Map.fromList [(first, 0), (third, 2)])
  it "gives the index of every input when each spends an outpoint asked" $ do
    -- The three inputs of fd2fe552..., and output 1 of the first
    -- transaction, which none spends
    raw <- txOfBlock 126 1
    let second = OutPoint (txHash "be85b80eadbd0a0f64fa0bb39be975719630bd59a039d3b2b6e833932c59b5b4") 0
        unspent = OutPoint (txHash "76cbf6d5431d450ad5b68251691763499ee99e7d71f9c55e27177caa5f0b68b5") 1
    Map.fromList <$> inputsSpending [unspent, third, second, first] raw `shouldBe` Right (Map.fromList [(first, 0), (second, 1), (third, 2)])
  it "gives the index of the input of a transaction without a witness" $ do
    raw <- txOfBlock 121 1
    inputsSpending [alone] raw `shouldBe` Right [(alone, 0)]
  it "gives no index for an outpoint that no input spends" $ do
    -- Output 1 of the transaction whose output 0 tx 1 of block 121 spends
    raw <- txOfBlock 121 1
    let other = OutPoint (txHash "a029177ce27dcc35dfbe24508c736ca06003042c4c812337d6b4ac9a9cf01da9") 1
    inputsSpending [other] raw `shouldBe` Right []
  it "stops at the input that spends the last outpoint asked: the bytes after it are not read" $ do
    -- Input 0 of fd2fe552... ends at byte 153: 4 of version, 2 of the
    -- marker and its flag, 1 of the count, then 36 + 1 + 105 + 4
    raw <- txOfBlock 126 1
    inputsSpending [first] (BS.take 153 raw) `shouldBe` Right [(first, 0)]
  it "refuses the bytes of a transaction cut inside an input that it walks" $ do
    -- Cut inside input 1 of fd2fe552..., which ends at byte 194
    raw <- txOfBlock 126 1
    inputsSpending [third] (BS.take 170 raw) `shouldSatisfy` isLeft
  it "refuses the bytes of a transaction cut inside its input" $ do
    -- The version, the count of inputs, the outpoint, and 10 bytes of the
    -- script of the one input of 97f612f2...
    raw <- txOfBlock 121 1
    inputsSpending [alone] (BS.take (4 + 1 + 36 + 10) raw) `shouldSatisfy` isLeft
  it "refuses a marker of BIP 144 followed by a flag that is not 1" $ do
    raw <- txOfBlock 126 1
    -- Byte 4 is the marker 0, byte 5 its flag 1
    inputsSpending [first] (BS.take 5 raw <> BS.singleton 2 <> BS.drop 6 raw) `shouldSatisfy` isLeft
  where
    -- The bytes of a transaction of a block of the main chain, as the
    -- block holds them: haskoin-core writes a decoded transaction back
    -- to the same bytes
    txOfBlock height position = do
      (_, bytes) <- loadBlockAt height
      either fail (\block -> pure (encode (block.txs !! position))) (decode bytes :: Either String Block)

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
