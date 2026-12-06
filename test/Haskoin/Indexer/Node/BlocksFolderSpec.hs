{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The readers on the @blocks@ folder of the regtest node on disk, from
-- end to end, against what the node says of its chain in @chain.json@,
-- @stale.json@ and @files.json@. The same on the folder of the regtest
-- node of Bitcoin Cash Node.
module Haskoin.Indexer.Node.BlocksFolderSpec (spec) where

import Control.Concurrent (myThreadId, threadDelay)
import Control.Monad (forM, forM_)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.ByteString qualified as BS
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust, fromMaybe)
import Haskoin.Block.Common (BlockHeader (..), blockHashToHex)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Node.BlockFiles
import Haskoin.Indexer.Node.BlocksFolder
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.Node.UndoFiles
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestReads
import Haskoin.Network.Constants (bch, bchRegTest, bchTest4, btc, btcRegTest, btcTest4)
import Haskoin.Util (encodeHex)
import System.Directory (removeFile)
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError)
import Test.Hspec

spec :: Spec
spec = do
  describe "openBlocksFolder" $
    it "reads the key of xor.dat" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      Right folder.key `shouldBe` xorKey (hex "856c628b99cedb2e")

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
      described <- loadChainAndStale
      let byHash = Map.fromList [(b.hash, (b.size, b.header)) | b <- described]
      forM_ (zip [0 ..] files.blockFiles) $ \(number, file) ->
        forM_ file.blocks $ \placed -> do
          block <- readBlock folder (Place number placed.offset placed.size)
          (BS.length block, encodeHex (BS.take 80 block)) `shouldBe` byHash Map.! placed.hash
    it "throws when the place passes the end of the file" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      -- blk00001.dat has 49,358 bytes
      readBlock folder (Place 1 49000 359) `shouldThrow` anyIOException

  describe "readUndoPart" $ do
    it "reads the bytes that the node appended to a file after a read of it" $
      withTenBytes $ \folder path -> do
        readUndoPart folder (Place 0 0 4) `shouldReturn` "0123"
        BS.appendFile path "abcdef"
        readUndoPart folder (Place 0 10 6) `shouldReturn` "abcdef"
    it "reads the file that has the name of a file deleted after a read of it" $
      withTenBytes $ \folder path -> do
        readUndoPart folder (Place 0 0 4) `shouldReturn` "0123"
        removeFile path
        BS.writeFile path "ABCDEFGHIJ"
        readUndoPart folder (Place 0 0 4) `shouldReturn` "ABCD"
    it "fails as a file opened by its name does, when the file was deleted after a read of it" $
      withTenBytes $ \folder path -> do
        readUndoPart folder (Place 0 0 4) `shouldReturn` "0123"
        removeFile path
        readUndoPart folder (Place 0 0 4) `shouldThrow` isDoesNotExistError
    it "unmasks the bytes with the key of the folder, from their place in the file" $
      withFolderOf [] $ \path -> do
        -- Key 01 02 03 04 05 06 07 08 from byte 0: bytes 2 to 5 of a file
        -- of zeros are masked with 03 04 05 06
        BS.writeFile (path </> "xor.dat") (hex "0102030405060708")
        BS.writeFile (path </> "rev00000.dat") (BS.replicate 10 0)
        folder <- openBlocksFolder btcRegTest path
        encodeHex <$> readUndoPart folder (Place 0 2 4) `shouldReturn` "03040506"

  describe "readUndo" $
    it "reads the undo data of block 1, the byte 00, and its checksum" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      record <- readUndo folder (Place 0 8 1)
      encodeHex record `shouldBe` "002228d16e17f5c12fb0d6e40fedd17f7ca18001331156329d084b8ee4e86c5806"

  describe "surveyFolder" $ do
    it "finds the 250 blocks and the 246 undo records of the regtest node" $ do
      survey <- surveyOf blocksFolder
      (linkedCount survey.tree, survey.undoCount) `shouldBe` (250, 246)
    it "gives a map with the 241 blocks of chain.json, in height order" $ do
      survey <- surveyOf blocksFolder
      chain <- loadChain
      length chain `shouldBe` 241
      [(fromIntegral b.block.height, blockHashToHex b.block.hash) | b <- chainBlocks (bestChain survey.tree survey.pairing)]
        `shouldBe` [(b.height, b.hash) | b <- chain]
    it "gives a map with the 9 blocks of stale.json as stale" $ do
      survey <- surveyOf blocksFolder
      stale <- loadStale
      length stale `shouldBe` 9
      sort [(fromIntegral b.height, blockHashToHex b.hash) | b <- staleBlocks (bestChain survey.tree survey.pairing)]
        `shouldBe` sort [(b.height, b.hash) | b <- stale]
    it "gives each block of the main chain the place of its block and of its undo record that files.json has" $ do
      survey <- surveyOf blocksFolder
      blocks <- loadPlacedBlocks
      undo <- loadPlacedUndo
      [(b.block.place, b.undo) | b <- chainBlocks (bestChain survey.tree survey.pairing)]
        `shouldBe` [(blocks Map.! hash, undo Map.!? hash) | b <- chainBlocks (bestChain survey.tree survey.pairing), let hash = b.block.hash]
    it "reads whole only the undo files 0 and 3, whose block files hold blocks of two branches" $ do
      survey <- surveyOf blocksFolder
      survey.readWhole `shouldBe` [0, 3]
    it "finds no file that ends with bytes that are neither records nor reserved" $ do
      survey <- surveyOf blocksFolder
      survey.strangeEnds `shouldBe` []
    it "gives every output that every input of every block of the main chain spends, as the node gives it" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      survey <- surveyOf blocksFolder
      chain <- loadChain
      counts <- forM (zip (drop 1 (chainBlocks (bestChain survey.tree survey.pairing))) (drop 1 chain)) $ \(block, described) -> do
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
        (chainLength chainMap, length (aheadBlocks chainMap), survey.undoCount) `shouldBe` (1, 249, 0)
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
    it "refuses the folder of a regtest node as the folder of a mainnet node, and names the networks of its magic bytes" $ do
      result <- surveyFolder 2 =<< openBlocksFolder btc blocksFolder
      fmap (const ()) result `shouldBe` Left (OtherNetworks btc [btcRegTest, bchRegTest])
    it "reads the magic bytes of a masked folder through its key: the regtest files of Bitcoin Core given as testnet4" $ do
      -- The first 4 bytes of blk00000.dat are masked by the first 4 of
      -- the key of xor.dat; unmasked, they are fabfb5da
      result <- surveyFolder 2 =<< openBlocksFolder btcTest4 blocksFolder
      fmap (const ()) result `shouldBe` Left (OtherNetworks btcTest4 [btcRegTest, bchRegTest])
    it "reports a block file that ends with bytes that are not a block, and maps the blocks before them" $
      withFolderOf ["xor.dat", "blk00000.dat", "rev00000.dat"] $ \path -> do
        BS.appendFile (path </> "blk00000.dat") "bytes left by a crash"
        Right survey <- surveyFolder 2 =<< openBlocksFolder btcRegTest path
        -- blk00000.dat has 55,567 bytes and blocks 0 to 127
        survey.strangeEnds `shouldBe` [("blk00000.dat", 55567)]
        chainLength (bestChain survey.tree survey.pairing) `shouldBe` 128

  describe "the folder of Bitcoin Cash Node" $ do
    it "has the key of zeros, which masks nothing, as it has no xor.dat" $ do
      folder <- openBlocksFolder cashRegtest.network (blocksFolderOf cashRegtest)
      (folder.key, masksBytes folder.key) `shouldBe` (noXorKey, False)
    it "reads each block of files.json with the size and the header that the node gives" $ do
      folder <- openBlocksFolder cashRegtest.network (blocksFolderOf cashRegtest)
      files <- loadFilesFrom cashRegtest
      described <- loadChainAndStaleFrom cashRegtest
      let byHash = Map.fromList [(b.hash, (b.size, b.header)) | b <- described]
      forM_ (zip [0 ..] files.blockFiles) $ \(number, file) ->
        forM_ file.blocks $ \placed -> do
          block <- readBlock folder (Place number placed.offset placed.size)
          (BS.length block, encodeHex (BS.take 80 block)) `shouldBe` byHash Map.! placed.hash
    it "finds the 137 blocks and the 133 undo records of the node" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      (linkedCount survey.tree, survey.undoCount) `shouldBe` (137, 133)
    it "gives a map with the 131 blocks of chain.json, in height order, though some came out of it" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      chain <- loadChainFrom cashRegtest
      length chain `shouldBe` 131
      [(fromIntegral b.block.height, blockHashToHex b.block.hash) | b <- chainBlocks (bestChain survey.tree survey.pairing)]
        `shouldBe` [(b.height, b.hash) | b <- chain]
    it "gives a map with the 6 blocks of stale.json as stale" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      stale <- loadStaleFrom cashRegtest
      length stale `shouldBe` 6
      sort [(fromIntegral b.height, blockHashToHex b.hash) | b <- staleBlocks (bestChain survey.tree survey.pairing)]
        `shouldBe` sort [(b.height, b.hash) | b <- stale]
    it "gives each block of the main chain the place of its block and of its undo record that files.json has" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      blocks <- loadPlacedBlocksFrom cashRegtest
      undo <- loadPlacedUndoFrom cashRegtest
      [(b.block.place, b.undo) | b <- chainBlocks (bestChain survey.tree survey.pairing)]
        `shouldBe` [(blocks Map.! hash, undo Map.!? hash) | b <- chainBlocks (bestChain survey.tree survey.pairing), let hash = b.block.hash]
    it "reads its one undo file whole, as its block file holds blocks of two branches" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      survey.readWhole `shouldBe` [0]
    it "finds no file that ends with bytes that are neither records nor reserved" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      survey.strangeEnds `shouldBe` []
    it "gives every output that every input of every block of the main chain spends, as the node gives it: the token prefix, then the locking script" $ do
      folder <- openBlocksFolder cashRegtest.network (blocksFolderOf cashRegtest)
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      chain <- loadChainFrom cashRegtest
      counts <- forM (zip (drop 1 (chainBlocks (bestChain survey.tree survey.pairing))) (drop 1 chain)) $ \(block, described) -> do
        record <- readUndo folder (fromJust block.undo)
        Right spent <- pure (checkUndo block.block.header.prev record >>= decodeUndo)
        [[(fromIntegral o.height, o.coinbase, o.amount, encodeHex o.script) | o <- outputs] | outputs <- spent]
          `shouldBe` [ [(p.height, p.fromCoinbase, p.amount, fromMaybe "" p.tokenPrefix <> p.script) | input <- tx.inputs, Just p <- [input.prevout]]
                     | tx <- drop 1 described.transactions
                     ]
        pure (sum (map length spent))
      -- 130 blocks, and the 544 inputs of the main chain that are not of
      -- a coinbase
      (length counts, sum counts) `shouldBe` (130, 544)
    it "refuses the folder of the regtest node as the folder of a mainnet node of Bitcoin Cash, whose files start with other magic bytes, and names the networks of those of the folder" $ do
      result <- surveyFolder 2 =<< openBlocksFolder bch (blocksFolderOf cashRegtest)
      fmap (const ()) result `shouldBe` Left (OtherNetworks bch [btcRegTest, bchRegTest])
    it "refuses the folder of the regtest node as the folder of a testnet4 node of Bitcoin Cash, and names the networks of its magic bytes" $ do
      result <- surveyFolder 2 =<< openBlocksFolder bchTest4 (blocksFolderOf cashRegtest)
      fmap (const ()) result `shouldBe` Left (OtherNetworks bchTest4 [btcRegTest, bchRegTest])

  describe "describeSurveyError" $ do
    it "names the byte and the number of the file of a record that passes the end of its file" $
      describeSurveyError (Damaged (TruncatedRecord 1 0)) `shouldBe` "A record at byte 0 of the node's block or undo file number 1 passes the end of the file."
    it "names the network whose magic bytes start the files, the network of --net, and the two options that mend it" $
      describeSurveyError (OtherNetworks bchTest4 [btcTest4])
        `shouldBe` "The node's block files start with the magic bytes of btctest4, and --net is bchtest4: the files are those of another network. Give the data folder of a node of bchtest4 with --node, or the network of the files with --net."
    it "names both networks of magic bytes that two networks share" $
      describeSurveyError (OtherNetworks btcTest4 [btc, bch])
        `shouldBe` "The node's block files start with the magic bytes of btc and bch, and --net is btctest4: the files are those of another network. Give the data folder of a node of btctest4 with --node, or the network of the files with --net."

  describe "otherNetworks" $ do
    it "refuses the regtest files of Bitcoin Core given as testnet4, and names the networks of the magic bytes of their first file" $
      (otherNetworks =<< openBlocksFolder btcTest4 blocksFolder) `shouldReturn` Just (OtherNetworks btcTest4 [btcRegTest, bchRegTest])
    it "passes the regtest files of Bitcoin Core given as the regtest of Bitcoin" $
      (otherNetworks =<< openBlocksFolder btcRegTest blocksFolder) `shouldReturn` Nothing

  describe "pooled" $ do
    it "gives the results in the order of the items, though the later items end first" $
      -- Item i waits (41 - i) × 100 µs, and gives i × 10
      pooled 4 [1 .. 40 :: Int] (\item -> threadDelay ((41 - item) * 100) >> pure (item * 10)) `shouldReturn` [10, 20 .. 400]
    it "runs the action once for each item" $ do
      runs <- newIORef (0 :: Int)
      _ <- pooled 8 [1 .. 1000 :: Int] (\_ -> atomicModifyIORef' runs (\count -> (count + 1, ())))
      readIORef runs `shouldReturn` 1000
    it "runs so many items at once at most" $ do
      -- The items running, and the most of them seen at once
      running <- newIORef (0 :: Int, 0 :: Int)
      let enter = atomicModifyIORef' running (\(now, most) -> ((now + 1, max most (now + 1)), ()))
          leave = atomicModifyIORef' running (\(now, most) -> ((now - 1, most), ()))
      _ <- pooled 3 [1 .. 30 :: Int] (\_ -> enter >> threadDelay 200 >> leave)
      snd <$> readIORef running >>= (`shouldSatisfy` (<= 3))
    it "gives no result for no item" $
      pooled 4 ([] :: [Int]) pure `shouldReturn` []
    it "runs the items in the thread of the caller when one is run at once" $ do
      caller <- myThreadId
      pooled 1 [1 .. 3 :: Int] (const myThreadId) `shouldReturn` [caller, caller, caller]
    it "runs a single item in the thread of the caller" $ do
      caller <- myThreadId
      pooled 4 [1 :: Int] (const myThreadId) `shouldReturn` [caller]

  describe "pairAgain" $ do
    it "gives by the checksums the pairing that the order gave for file 2" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      survey <- surveyOf blocksFolder
      Right again <- pairAgain 2 folder survey
      again.pairing.undo `shouldBe` survey.pairing.undo
      again.readWhole `shouldBe` [2, 0, 3]
    it "corrects a wrong pairing of a file, so that the checksum of each record is right again" $ do
      folder <- openBlocksFolder btcRegTest blocksFolder
      survey <- surveyOf blocksFolder
      -- A pairing that gives block 149 the undo record of block 148
      let chain = chainBlocks (bestChain survey.tree survey.pairing)
          (b148, b149) = (chain !! 148, chain !! 149)
          wrong = Pairing (undoPlaces [(b149.block, fromJust b148.undo)] <> survey.pairing.undo) [] []
      record <- readUndo folder (fromJust (undoPlace wrong.undo b149.block))
      checkUndo b149.block.header.prev record `shouldBe` Left "the checksum of the undo record is wrong"
      Right corrected <- pairAgain 2 folder Survey {tree = survey.tree, pairing = wrong, undoCount = 246, readWhole = [], strangeEnds = []}
      corrected.pairing.undo `shouldBe` survey.pairing.undo

-- | A folder of no key whose undo file 0 holds the ten bytes
-- "0123456789", with the readers of the folder and the path of that file.
withTenBytes :: (BlocksFolder -> FilePath -> IO a) -> IO a
withTenBytes action =
  withFolderOf [] $ \path -> do
    let file = path </> "rev00000.dat"
    BS.writeFile file "0123456789"
    folder <- openBlocksFolder btcRegTest path
    action folder file
