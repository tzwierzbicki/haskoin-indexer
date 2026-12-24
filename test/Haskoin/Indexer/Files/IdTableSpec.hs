{-# LANGUAGE OverloadedStrings #-}

-- | The table of ids: the place of a record, a record read back as the id
-- that the node prints, and the one read of a lookup.
module Haskoin.Indexer.Files.IdTableSpec (spec) where

import Data.Either (isLeft)
import Haskoin.Indexer.CountedFile (countedFile)
import Haskoin.Indexer.Files.IdTable
import Haskoin.Indexer.Hex (hex, txHash)
import Test.Hspec

spec :: Spec
spec = do
  describe "idRecordOffset" $ do
    it "puts the record of transaction 3 at byte 96" $
      -- 3 × 32
      idRecordOffset 3 `shouldBe` 96
    it "puts the record of transaction 1,490,000,000 past the 4 GB that 4 bytes count" $
      -- 1,490,000,000 × 32
      idRecordOffset 1490000000 `shouldBe` 47680000000

  describe "decodeIdRecord" $ do
    it "reads the id of the coinbase of the first block of regtest, which the node prints with its bytes reversed" $
      decodeIdRecord (hex "3ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a")
        `shouldBe` Right (txHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b")
    it "refuses 31 bytes" $
      decodeIdRecord (hex "3ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e") `shouldSatisfy` isLeft

  describe "readIds" $ do
    it "reads the ids of two transactions that follow each other with one read of their 64 bytes" $ do
      (file, asked) <- countedFile threeRecords
      readIds file 3 [1, 2] `shouldReturn` Right [secondId, thirdId]
      -- Record 1 starts at byte 32
      asked `shouldReturn` [(32, 64)]
    it "gives the ids in the order of the numbers, with one read from the lowest number to the highest" $ do
      (file, asked) <- countedFile threeRecords
      readIds file 3 [2, 0] `shouldReturn` Right [thirdId, firstId]
      -- Records 0 to 2: 3 × 32 bytes
      asked `shouldReturn` [(0, 96)]
    it "refuses a number at the count of settled transactions, whose record a fold that stopped can have left, and reads nothing" $ do
      -- The file has three records, and the manifest counts two
      (file, asked) <- countedFile threeRecords
      readIds file 2 [1, 2] >>= (`shouldSatisfy` isLeft)
      asked `shouldReturn` []
    it "has no id, and reads nothing, for no number" $ do
      (file, asked) <- countedFile threeRecords
      readIds file 3 [] `shouldReturn` Right []
      asked `shouldReturn` []
    it "refuses a file that ends before the record of a settled transaction" $ do
      (file, _) <- countedFile threeRecords
      readIds file 4 [3] >>= (`shouldSatisfy` isLeft)

  describe "readIdBytes" $ do
    it "reads the records of two transactions that follow each other as they are, with one read" $ do
      (file, asked) <- countedFile threeRecords
      readIdBytes file 3 1 2
        `shouldReturn` Right (hex "e2338321079e23a5786c4827c153114c16b795510650d807d996d13a97dac57a" <> hex "81ddd31c3061f5ff5b8e9a80eb698a2515aa1fbbfbeca155606a1bbef212f697")
      asked `shouldReturn` [(32, 64)]
    it "refuses records past the count of settled transactions, and reads nothing" $ do
      (file, asked) <- countedFile threeRecords
      readIdBytes file 2 1 2 >>= (`shouldSatisfy` isLeft)
      asked `shouldReturn` []
    it "refuses a file that ends before the last record" $ do
      (file, _) <- countedFile threeRecords
      readIdBytes file 4 2 2 >>= (`shouldSatisfy` isLeft)
  where
    -- The coinbase of block 0 of regtest, and the two transactions of
    -- block 121, as the node prints their ids (chain.json), each record
    -- the reverse of its hex
    threeRecords =
      foldMap
        hex
        [ "3ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a",
          "e2338321079e23a5786c4827c153114c16b795510650d807d996d13a97dac57a",
          "81ddd31c3061f5ff5b8e9a80eb698a2515aa1fbbfbeca155606a1bbef212f697"
        ]
    firstId = txHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b"
    secondId = txHash "7ac5da973ad196d907d850065195b7164c1153c127486c78a5239e07218333e2"
    thirdId = txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"
