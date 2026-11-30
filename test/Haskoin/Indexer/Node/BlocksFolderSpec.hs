{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The readers on the @blocks@ folder of the regtest node on disk, from
-- end to end, against what the node says of its chain in @chain.json@,
-- @stale.json@ and @files.json@.
module Haskoin.Indexer.Node.BlocksFolderSpec (spec) where

import Control.Exception (bracket)
import Control.Monad (forM, forM_)
import Data.ByteString qualified as BS
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust)
import Haskoin.Block.Common (BlockHeader (..), blockHashToHex)
import Haskoin.Indexer.Node.BlockFiles
import Haskoin.Indexer.Node.BlocksFolder
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.Node.UndoFiles
import Haskoin.Indexer.RegtestData
import Haskoin.Network.Constants (btc, btcRegTest)
import Haskoin.Util (decodeHex, encodeHex)
import System.Directory (copyFile, getTemporaryDirectory, removeDirectoryRecursive)
import System.FilePath ((</>))
import System.Posix.Temp (mkdtemp)
import Test.Hspec

spec :: Spec
spec = do
  describe "openBlocksFolder" $
    it "reads the key of xor.dat" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      Right folder.key `shouldBe` xorKey (fromJust (decodeHex "856c628b99cedb2e"))

  describe "readXorKey" $ do
    it "gives the key of zeros for a folder without xor.dat" $
      withFolderOf [] $ \path ->
        readXorKey path `shouldReturn` noXorKey
    it "refuses a xor.dat that is not 8 bytes" $
      withFolderOf [] $ \path -> do
        BS.writeFile (path </> "xor.dat") "seven !"
        readXorKey path `shouldThrow` anyIOException

  describe "fileName" $ do
    it "names block file 12 blk00012.dat and its undo file rev00012.dat" $
      (fileName BlockFile 12, fileName UndoFile 12) `shouldBe` ("blk00012.dat", "rev00012.dat")
    it "names block file 123456 blk123456.dat" $
      fileName BlockFile 123456 `shouldBe` "blk123456.dat"

  describe "fileNumbers" $ do
    it "gives the numbers 0 to 4 of the five block files, and of the five undo files" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      fileNumbers folder BlockFile `shouldReturn` [0, 1, 2, 3, 4]
      fileNumbers folder UndoFile `shouldReturn` [0, 1, 2, 3, 4]
    it "gives only the number of the one undo file of a folder that also has two block files and xor.dat" $
      withFolderOf ["xor.dat", "blk00000.dat", "blk00001.dat", "rev00001.dat"] $ \path -> do
        folder <- openBlocksFolder btcRegTest path
        fileNumbers folder UndoFile `shouldReturn` [1]

  describe "readBlock" $ do
    it "reads the 285 bytes of the first block, which start with its header" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      block <- readBlock folder (Place 0 8 285)
      BS.length block `shouldBe` 285
      encodeHex (BS.take 80 block)
        `shouldBe` "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4adae5494dffff7f2002000000"
    it "reads each block of files.json with the size and the header that the node gives" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      files <- loadFiles
      described <- (<>) <$> loadChain <*> loadStale
      let byHash = Map.fromList [(b.hash, (b.size, b.header)) | b <- described]
      forM_ (zip [0 ..] files.blockFiles) $ \(number, file) ->
        forM_ file.blocks $ \placed -> do
          block <- readBlock folder (Place number placed.offset placed.size)
          (BS.length block, encodeHex (BS.take 80 block)) `shouldBe` byHash Map.! placed.hash
    it "throws when the place passes the end of the file" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      -- blk00001.dat has 49,358 bytes
      readBlock folder (Place 1 49000 359) `shouldThrow` anyIOException

  describe "readUndo" $
    it "reads the undo data of block 1, the byte 00, and its checksum" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      record <- readUndo folder (Place 0 8 1)
      encodeHex record `shouldBe` "002228d16e17f5c12fb0d6e40fedd17f7ca18001331156329d084b8ee4e86c5806"

  describe "surveyFolder" $ do
    it "finds the 250 blocks and the 246 undo records of the regtest node" $ do
      survey <- surveyRegtest
      (Map.size survey.tree.blocks, survey.undoCount) `shouldBe` (250, 246)
    it "gives a map with the 241 blocks of chain.json, in height order" $ do
      survey <- surveyRegtest
      chain <- loadChain
      length chain `shouldBe` 241
      [(fromIntegral b.block.height, blockHashToHex b.block.hash) | b <- (bestChain survey.tree survey.pairing).chain]
        `shouldBe` [(b.height, b.hash) | b <- chain]
    it "gives a map with the 9 blocks of stale.json as stale" $ do
      survey <- surveyRegtest
      stale <- loadStale
      length stale `shouldBe` 9
      sort [(fromIntegral b.height, blockHashToHex b.hash) | b <- (bestChain survey.tree survey.pairing).stale]
        `shouldBe` sort [(b.height, b.hash) | b <- stale]
    it "gives each block of the main chain the place of its block and of its undo record that files.json has" $ do
      survey <- surveyRegtest
      files <- loadFiles
      let blocks = Map.fromList [(b.hash, Place number b.offset b.size) | (number, file) <- zip [0 ..] files.blockFiles, b <- file.blocks]
          undo = Map.fromList [(r.block, Place number r.offset r.size) | (number, file) <- zip [0 ..] files.undoFiles, r <- file.records]
      [(b.block.place, b.undo) | b <- (bestChain survey.tree survey.pairing).chain]
        `shouldBe` [(blocks Map.! hash, undo Map.!? hash) | b <- (bestChain survey.tree survey.pairing).chain, let hash = blockHashToHex b.block.hash]
    it "reads whole only the undo files 0 and 3, whose block files hold blocks of two branches" $ do
      survey <- surveyRegtest
      survey.readWhole `shouldBe` [0, 3]
    it "finds no file that ends with bytes that are neither records nor reserved" $ do
      survey <- surveyRegtest
      survey.strangeEnds `shouldBe` []
    it "gives every output that every input of every block of the main chain spends, as the node gives it" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      survey <- surveyRegtest
      chain <- loadChain
      counts <- forM (zip (drop 1 (bestChain survey.tree survey.pairing).chain) (drop 1 chain)) $ \(block, described) -> do
        record <- readUndo folder (fromJust block.undo)
        Right spent <- pure (checkUndo block.block.header.prev record >>= decodeUndo)
        [[(fromIntegral o.height, o.coinbase, o.amount, encodeHex o.script) | o <- outputs] | outputs <- spent]
          `shouldBe` [ [(p.height, p.fromCoinbase, p.amount, p.script) | input <- tx.inputs, Just p <- [input.prevout]]
                     | tx <- drop 1 described.transactions
                     ]
        pure (sum (map length spent))
      -- 240 blocks, and the 836 inputs of the main chain that are not of
      -- a coinbase
      (length counts, sum counts) `shouldBe` (240, 836)
    it "gives the same map with one file read at a time as with eight" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      Right one <- surveyFolder 1 folder
      Right eight <- surveyFolder 8 folder
      bestChain one.tree one.pairing `shouldBe` bestChain eight.tree eight.pairing
    it "gives a map that ends at the first block for a node with no undo file, and the 249 other blocks ahead" $
      withFolderOf ["xor.dat", "blk00000.dat", "blk00001.dat", "blk00002.dat", "blk00003.dat", "blk00004.dat"] $ \path -> do
        Right survey <- surveyFolder 2 =<< openBlocksFolder btcRegTest path
        let chainMap = bestChain survey.tree survey.pairing
        (length chainMap.chain, length chainMap.ahead, survey.undoCount) `shouldBe` (1, 249, 0)
    it "refuses a folder whose last block file ends inside a block" $
      withFolderOf ["xor.dat", "blk00000.dat"] $ \path -> do
        whole <- loadBlockFile 1
        BS.writeFile (path </> "blk00001.dat") (BS.take 40000 whole)
        result <- surveyFolder 2 =<< openBlocksFolder btcRegTest path
        fmap (const ()) result `shouldBe` Left (Damaged (TruncatedRecord 1 0))
    it "refuses a folder without the first block of the network" $
      withFolderOf ["xor.dat", "blk00001.dat"] $ \path -> do
        result <- surveyFolder 2 =<< openBlocksFolder btcRegTest path
        fmap (const ()) result `shouldBe` Left (Unmapped NoFirstBlock)
    it "refuses the folder of a regtest node as the folder of a mainnet node" $ do
      result <- surveyFolder 2 =<< openBlocksFolder btc blocksFolder
      fmap (const ()) result `shouldBe` Left (Unmapped NoFirstBlock)
    it "reports a block file that ends with bytes that are not a block, and maps the blocks before them" $
      withFolderOf ["xor.dat", "blk00000.dat", "rev00000.dat"] $ \path -> do
        BS.appendFile (path </> "blk00000.dat") "bytes left by a crash"
        Right survey <- surveyFolder 2 =<< openBlocksFolder btcRegTest path
        -- blk00000.dat has 55,567 bytes and blocks 0 to 127
        survey.strangeEnds `shouldBe` [("blk00000.dat", 55567)]
        length (bestChain survey.tree survey.pairing).chain `shouldBe` 128

  describe "pairAgain" $ do
    it "gives by the checksums the pairing that the order gave for file 2" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      survey <- surveyRegtest
      Right again <- pairAgain 2 folder survey
      again.pairing.undo `shouldBe` survey.pairing.undo
      again.readWhole `shouldBe` [2, 0, 3]
    it "corrects a wrong pairing of a file, so that the checksum of each record is right again" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      survey <- surveyRegtest
      -- A pairing that gives block 149 the undo record of block 148
      let chain = (bestChain survey.tree survey.pairing).chain
          (b148, b149) = (chain !! 148, chain !! 149)
          wrong = Pairing (Map.insert b149.block.hash (fromJust b148.undo) survey.pairing.undo) [] []
      record <- readUndo folder (wrong.undo Map.! b149.block.hash)
      checkUndo b149.block.header.prev record `shouldBe` Left "the checksum of the undo record is wrong"
      Right corrected <- pairAgain 2 folder Survey {tree = survey.tree, pairing = wrong, undoCount = 246, readWhole = [], strangeEnds = []}
      corrected.pairing.undo `shouldBe` survey.pairing.undo

-- | The survey of the regtest folder, four files at a time.
surveyRegtest :: IO Survey
surveyRegtest = either (fail . show) pure =<< surveyFolder 4 =<< openBlocksFolder btcRegTest blocksFolder

-- | Runs an action on a new folder that holds copies of these files of
-- the regtest folder, then removes it.
withFolderOf :: [FilePath] -> (FilePath -> IO a) -> IO a
withFolderOf names action =
  bracket (getTemporaryDirectory >>= \tmp -> mkdtemp (tmp </> "haskoin-indexer-blocks")) removeDirectoryRecursive $ \path -> do
    forM_ names (\name -> copyFile (blocksFolder </> name) (path </> name))
    action path
