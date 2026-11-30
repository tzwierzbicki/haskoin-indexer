{-# LANGUAGE OverloadedRecordDot #-}

-- | The table of block records and the groups of its rows, on the block
-- files of the regtest node and on a few made-up records.
module Haskoin.Indexer.Node.BlockTableSpec (spec) where

import Control.Monad (forM)
import Data.ByteString qualified as BS
import Data.Functor.Identity (Identity (..))
import Data.Vector.Unboxed qualified as VU
import Haskoin.Indexer.Node.BlockFiles
import Haskoin.Indexer.Node.BlockTable
import Haskoin.Indexer.RegtestData
import Haskoin.Network.Constants (btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  describe "blockTable" $ do
    it "holds the 132 records of blk00000.dat, each at its row" $ do
      records <- loadRecords 0
      let table = blockTable records
      rowCount table `shouldBe` 132
      map (recordAt table) [0 .. 131] `shouldBe` records
    it "gives the place, the count of transactions and the header of row 131 of blk00000.dat as its record has them" $ do
      records <- loadRecords 0
      let table = blockTable records
          record = records !! 131
      (placeAt table 131, txCountAt table 131, headerAt table 131) `shouldBe` (record.place, record.txCount, record.header)
    it "leaves out a record whose header has not 80 bytes" $
      map (.place) (rowsOfTable (blockTable [madeUp 0 8, BlockRecord (Place 0 300 100) (BS.replicate 79 7) 1, madeUp 0 600]))
        `shouldBe` [Place 0 8 100, Place 0 600 100]

  describe "mconcat" $
    it "puts the tables of the five block files one after the other: 250 rows, and the one block of blk00001.dat at row 132" $ do
      tables <- map blockTable <$> forM [0 .. 4] loadRecords
      let table = mconcat tables
      (rowCount table, placeAt table 132) `shouldBe` (250, Place 1 8 49350)

  describe "inFileOrder" $ do
    it "puts the records by file, then by offset, whatever their order was" $
      map (.place) (rowsOfTable (inFileOrder (blockTable [madeUp 1 8, madeUp 0 300, madeUp 0 8])))
        `shouldBe` [Place 0 8 100, Place 0 300 100, Place 1 8 100]
    it "changes nothing in a table that is by place already" $ do
      table <- blockTable <$> loadRecords 3
      inFileOrder table `shouldBe` table

  describe "groupRows" $ do
    it "gives the rows of each key, rising" $ do
      let groups = groupRows (VU.fromList [2, 0, 2, 0, 1])
      map (VU.toList . rowsOf groups) [0, 1, 2] `shouldBe` [[1, 3], [4], [0, 2]]
    it "lists every row that has a key, by key" $
      VU.toList (groupedRows (groupRows (VU.fromList [2, 0, 2, 0, 1]))) `shouldBe` [1, 3, 4, 0, 2]
    it "puts a row with a key below 0 in no group" $ do
      let groups = groupRows (VU.fromList [0, -1, 0])
      (VU.toList (rowsOf groups 0), VU.toList (groupedRows groups)) `shouldBe` ([0, 2], [0, 2])
    it "gives no row for a key that no row has" $ do
      let groups = groupRows (VU.fromList [0, 2])
      map (VU.toList . rowsOf groups) [-1, 1, 3] `shouldBe` [[], [], []]
    it "gives no group for no row" $
      VU.toList (rowsOf (groupRows VU.empty) 0) `shouldBe` []

-- | The records of a table, by row.
rowsOfTable :: BlockTable -> [BlockRecord]
rowsOfTable table = map (recordAt table) [0 .. rowCount table - 1]

-- | A made-up record of 100 bytes at this offset of the block file with
-- this number, with a header of 80 zero bytes and one transaction.
madeUp :: Int -> Int -> BlockRecord
madeUp file offset = BlockRecord (Place file offset 100) (BS.replicate 80 0) 1

-- | The blocks of the regtest block file with this number, as its walk
-- gives them.
loadRecords :: Int -> IO [BlockRecord]
loadRecords number = do
  regtestKey <- either fail pure . xorKey =<< loadXorKey
  Right walk <- runIdentity . blockRecords id btcRegTest regtestKey number . bytesFile <$> loadBlockFile number
  pure walk.records
