{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The ids of transactions by their numbers, and the walk of the inputs
-- of a spender: which numbers share a read of the table of ids, the ids
-- of the settled files, and the outpoints that a transaction spends,
-- read from its bytes.
module Haskoin.Indexer.Settled.TxsSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Serialize (decode, encode)
import Haskoin.Block.Common (Block (..))
import Haskoin.Indexer.Hex (hex, txHash)
import Haskoin.Indexer.RegtestData (loadBlockAt)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Confirmed (settledOnly)
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..), runLookup)
import Haskoin.Indexer.Settled.Txs (idsOf, inputOutpoints, nearRuns)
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
outpointsSpec = describe "inputOutpoints" $ do
  it "gives the 36 bytes of the outpoint of each input of a transaction with a witness, in the order of the inputs" $ do
    -- Tx 1 of block 126, fd2fe552..., spends output 0 of three
    -- transactions: each id with its bytes reversed, then the index
    raw <- txOfBlock 126 1
    inputOutpoints raw
      `shouldBe` Right
        [ hex "b5680b5faa7c17275ec5f9717d9ee99e496317695182b6d50a451d43d5f6cb7600000000",
          hex "b4b5592c9333e8b6b2d339a059bd30967175e99bb30bfa640f0abdad0eb885be00000000",
          hex "08e883da37ab23fceb7f5d7382bbad3a79bc8d852cde0e5e2b2bb8bb055c19a100000000"
        ]
  it "gives the outpoint of the input of a transaction without a witness" $ do
    -- Tx 1 of block 121, 97f612f2..., spends output 0 of a029177c...
    raw <- txOfBlock 121 1
    inputOutpoints raw `shouldBe` Right [hex "a91df09c9aacb4d63723814c2c040360a06c738c5024bedf35cc7de27c1729a000000000"]
  it "refuses the bytes of a transaction cut inside its input" $ do
    -- The version, the count of inputs, the outpoint, and 10 bytes of the
    -- script of the one input of 97f612f2...
    raw <- txOfBlock 121 1
    inputOutpoints (BS.take (4 + 1 + 36 + 10) raw) `shouldSatisfy` isLeft
  it "refuses a marker of BIP 144 followed by a flag that is not 1" $ do
    raw <- txOfBlock 126 1
    -- Byte 4 is the marker 0, byte 5 its flag 1
    inputOutpoints (BS.take 5 raw <> BS.singleton 2 <> BS.drop 6 raw) `shouldSatisfy` isLeft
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
