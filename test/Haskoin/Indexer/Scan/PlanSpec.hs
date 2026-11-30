{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The plan of the scan of a chain: the blocks of each file of the
-- regtest node, the bytes to read and the memory of each file, and the
-- count of workers.
module Haskoin.Indexer.Scan.PlanSpec (spec) where

import Data.Set qualified as Set
import Haskoin.Block.Common (blockHashToHex)
import Haskoin.Indexer.Node.BlocksFolder
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.Scan.Plan
import Haskoin.Network.Constants (btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  describe "filesOfChain" $ do
    it "puts the 241 blocks of the main chain in the five files: 128, 1, 21, 78 and 13" $ do
      -- The table "Which block is in which file" of the README: blocks 0
      -- to 127, block 131, blocks 128 to 130 and 132 to 149, blocks 150 to
      -- 227, blocks 228 to 240
      files <- regtestFiles
      [(f.file, length (fileBlocks f)) | f <- files] `shouldBe` [(0, 128), (1, 1), (2, 21), (3, 78), (4, 13)]
    it "lists the blocks of each file in the order of files.json, which is not the order of the chain" $ do
      files <- regtestFiles
      placed <- loadFiles
      chain <- Set.fromList . map (.hash) <$> loadChain
      [map (blockHashToHex . (.hash)) (fileBlocks f) | f <- files]
        `shouldBe` [[b.hash | b <- file.blocks, Set.member b.hash chain] | file <- placed.blockFiles]

  describe "recordsEnd" $
    it "reads blk00004.dat up to the end of block 240, byte 3,426, and not the zeros that the node reserved after it" $ do
      files <- regtestFiles
      -- files.json: block 240 is 252 bytes at offset 3,174, and the file
      -- has 16,384 bytes. 3,174 + 252 = 3,426
      map recordsEnd files `shouldBe` [55567, 49358, 65451, 65288, 3426]

  describe "filePeak" $ do
    it "holds for blk00004.dat its 3,426 bytes, 52 bytes for each of its 13 transactions and 512 for each of its 13 blocks" $ do
      files <- regtestFiles
      -- 3,426 + 52 × 13 + 512 × 13 = 3,426 + 676 + 6,656 = 10,758
      filePeak (files !! 4) `shouldBe` 10758
    it "holds for blk00001.dat its 49,358 bytes, 52 bytes for each of the 256 transactions of block 131 and 512 for the block" $ do
      files <- regtestFiles
      -- 49,358 + 52 × 256 + 512 = 49,358 + 13,312 + 512 = 63,182
      filePeak (files !! 1) `shouldBe` 63182

  describe "workerCount" $ do
    it "runs 4 workers on 4 processors with 8 GiB for files of 150 MB" $
      workerCount 4 (8 * 1024 ^ (3 :: Int)) 150000000 `shouldBe` 4
    it "runs 7 workers on 64 processors with 1 GiB for files of 150 MB" $
      -- 1,073,741,824 / 150,000,000 = 7.16
      workerCount 64 (1024 ^ (3 :: Int)) 150000000 `shouldBe` 7
    it "runs 1 worker when the budget is below the peak of one file" $
      workerCount 8 100000000 150000000 `shouldBe` 1
    it "runs 1 worker with no budget at all" $
      workerCount 8 0 150000000 `shouldBe` 1

-- | The blocks of the main chain of the regtest folder, by file.
regtestFiles :: IO [FileBlocks]
regtestFiles = do
  survey <- either (fail . show) pure =<< surveyFolder 4 =<< openBlocksFolder btcRegTest blocksFolder
  pure (filesOfChain (bestChain survey.tree survey.pairing))
