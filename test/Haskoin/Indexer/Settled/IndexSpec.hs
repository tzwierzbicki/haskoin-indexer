{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | An index opened by its manifest on the regtest chain: what it holds,
-- what it refuses to open, the index of another network that it refuses,
-- its reads at a place, the failure of a read that the system refuses,
-- and the lookups that run several at once.
module Haskoin.Indexer.Settled.IndexSpec (spec) where

import Control.Concurrent (myThreadId)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar)
import Control.Exception (IOException, bracket, try)
import Control.Monad.Trans.Class (lift)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, isSuffixOf)
import Haskoin.Indexer.CacheFirst (fromDrive, fromMemory)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.RegtestData (blocksFolder, changeByte, cutFile, withFolderOf)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Index
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (removeFile)
import System.FilePath ((</>))
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = do
  openSpec
  otherNetworkSpec
  positionedSpec
  failureSpec
  severalSpec

openSpec :: Spec
openSpec = aroundAll withRegtestIndex . describe "withIndex" $ do
  it "opens the index of the regtest build at block 240, with its 530 transactions" $ \regtest ->
    (regtest.index.manifest.height, regtest.index.manifest.txCount) `shouldBe` (240, 530)
  it "refuses a folder without a manifest" $ \regtest -> do
    opened <- withChangedCopy regtest.folder (\index -> removeFile (index </> "manifest")) noChange (\_ -> pure ())
    opened `shouldSatisfy` \case
      Left (NoManifest _) -> True
      _ -> False
  it "refuses a manifest that names a recent file of ids that the folder does not have" $ \regtest -> do
    let withRecent index = do
          manifest <- BS.readFile (index </> "manifest")
          -- The line goes before the last line, "end"
          BS.writeFile (index </> "manifest") (BS.take (BS.length manifest - 4) manifest <> "txids-recent recent recent.keys 0\nend\n")
    opened <- withChangedCopy regtest.folder withRecent noChange (\_ -> pure ())
    differs "recent.keys" opened `shouldBe` True
  it "refuses a file of transactions with fewer than the 530 records of the manifest" $ \regtest -> do
    -- 530 × 8 = 4,240 bytes, less one record
    opened <- withChangedCopy regtest.folder (\index -> cutFile (index </> "txs.dat") 4232) noChange (\_ -> pure ())
    differs "txs.dat" opened `shouldBe` True
  it "refuses a table of ids with fewer than the 530 records of the manifest" $ \regtest -> do
    -- 530 × 32 = 16,960 bytes, less one record
    opened <- withChangedCopy regtest.folder (\index -> cutFile (index </> "ids.dat") 16928) noChange (\_ -> pure ())
    differs "ids.dat" opened `shouldBe` True
  it "opens a table of ids with more records than the manifest counts, as a fold that stopped leaves it" $ \regtest -> do
    opened <- withChangedCopy regtest.folder (\index -> BS.appendFile (index </> "ids.dat") (BS.replicate 32 0)) noChange (\index -> pure index.manifest.txCount)
    either describeOpenFailure show opened `shouldBe` "530"
  it "refuses a file of undo groups with fewer than the 37 records of the manifest" $ \regtest -> do
    -- 37 × 8 = 296 bytes, less one record
    opened <- withChangedCopy regtest.folder (\index -> cutFile (index </> "undo-groups.dat") 288) noChange (\_ -> pure ())
    differs "undo-groups.dat" opened `shouldBe` True
  it "refuses a manifest whose count of undo groups is not the one that the table of blocks gives" $ \regtest -> do
    opened <- withChangedCopy regtest.folder (manifestLine "undo-groups undo-groups.dat 16 37" "undo-groups undo-groups.dat 16 36") noChange (\_ -> pure ())
    either describeOpenFailure (const "opened") opened
      `shouldBe` "The manifest of the index is refused: it counts 36 undo groups, and the table of blocks gives 37"
  it "refuses an index of version 2 of the format, which a later indexer built, and asks to build it again" $ \regtest -> do
    opened <- withChangedCopy regtest.folder (manifestLine "haskoin-indexer-manifest 1" "haskoin-indexer-manifest 2") noChange (\_ -> pure ())
    either describeOpenFailure (const "opened") opened
      `shouldBe` "The manifest of the index is refused: the index is in version 2 of the format of its files, and this indexer reads version 1 only. Build the index again."
  it "refuses an address file of another size than the 4,647 bytes of the manifest" $ \regtest -> do
    opened <- withChangedCopy regtest.folder (\index -> cutFile (index </> "addresses") 4646) noChange (\_ -> pure ())
    differs "addresses" opened `shouldBe` True
  it "refuses a table of blocks whose last block is not the block of the manifest" $ \regtest -> do
    -- The header of block 240 starts at byte 240 × 180 = 43,200
    opened <- withChangedCopy regtest.folder (\index -> changeByte (index </> "blocks.dat") 43200) noChange (\_ -> pure ())
    differs "blocks.dat" opened `shouldBe` True
  it "refuses a node whose block file holds another block at the place of block 240" $ \regtest -> do
    -- Block 240 is at byte 3,174 of blk00004.dat: files.json
    opened <- withChangedCopy regtest.folder noChange (\node -> changeByte (node </> "blk00004.dat") 3174) (\_ -> pure ())
    opened `shouldSatisfy` \case
      Left (NodeDiffers _ _) -> True
      _ -> False
  it "refuses a node whose undo record of block 240 has another checksum" $ \regtest -> do
    -- The undo data of block 240 is the byte at 500 of rev00004.dat
    opened <- withChangedCopy regtest.folder noChange (\node -> changeByte (node </> "rev00004.dat") 500) (\_ -> pure ())
    opened `shouldSatisfy` \case
      Left (NodeDiffers _ _) -> True
      _ -> False
  where
    noChange _ = pure ()
    -- Replaces a line of the manifest of a copy
    manifestLine old new index = do
      manifest <- BS.readFile (index </> "manifest")
      BS.writeFile (index </> "manifest") (BC.unlines [if line == old then new else line | line <- BC.lines manifest])
    differs name = \case
      Left (IndexDiffers path _) -> name `isSuffixOf` path
      _ -> False

otherNetworkSpec :: Spec
otherNetworkSpec = aroundAll withCashRegtestIndex . describe "withIndex on the files of another network" $
  it "refuses the index of the regtest node of Bitcoin Cash on the files of the regtest node of Bitcoin, and says to give another folder with --dir" $ \regtest -> do
    node <- openBlocksFolder btcRegTest blocksFolder
    opened <- withIndex (settingsFor (regtest.folder </> "index")) node (\_ -> pure ())
    -- Block 130, the last of the index, is at byte 65,459 of the block
    -- file of Bitcoin Cash Node (files.json). Its header ends at
    -- 65,459 + 80 = 65,539, past the 55,567 bytes of the file of Bitcoin
    -- Core with the same number.
    either describeOpenFailure (const "opened") opened
      `shouldBe` "The node's files do not hold the last settled block at its place, in file 0 at byte 65459: test/data/regtest/blocks/blk00000.dat ends before byte 65539. The index was built from the files of another node or of another network, or the node was reindexed after the build. Give the folder of this node's index with --dir, or a new folder, where the indexer builds one."

positionedSpec :: Spec
positionedSpec = describe "positionedFile" $ do
  it "reads the bytes at a place of a file" $
    withTenBytes $ \file ->
      file.range 3 4 `shouldReturn` "3456"
  it "gives the bytes up to the end of the file, and none past it" $
    withTenBytes $ \file ->
      file.range 8 5 `shouldReturn` "89"
  it "gives no byte for a read at the end of the file" $
    withTenBytes $ \file ->
      file.range 10 1 `shouldReturn` ""
  it "throws an error that names the file when the system refuses the read" $
    withFolderOf [] $ \folder -> do
      BS.writeFile (folder </> "ten") "0123456789"
      fd <- openFd (folder </> "ten") ReadOnly defaultFileFlags
      closeFd fd
      -- A descriptor that is closed: the system refuses the read
      result <- try ((positionedFile (folder </> "ten") 10 fd).range 0 4)
      either (\problem -> "ten" `isInfixOf` show (problem :: IOException)) (const False) result `shouldBe` True
  where
    withTenBytes action =
      withFolderOf [] $ \folder -> do
        BS.writeFile (folder </> "ten") "0123456789"
        bracket (openFd (folder </> "ten") ReadOnly defaultFileFlags) closeFd $ \fd ->
          action (positionedFile (folder </> "ten") 10 fd)

failureSpec :: Spec
failureSpec = describe "runLookup" $ do
  it "ends a lookup with an error of the system as an unreadable file" $ do
    result <- runLookup (lift (ioError (userError "no disk")) :: Lookup ())
    result `shouldSatisfy` \case
      Left (Unreadable _) -> True
      _ -> False
  it "gives the failure of a lookup that finds a defect" $
    runLookup (defect TxsFile "a record is cut" :: Lookup ()) `shouldReturn` Left (IndexDefect TxsFile "a record is cut")

severalSpec :: Spec
severalSpec = aroundAll withRegtestIndex $ do
  describe "inParallel" $ do
    it "gives the result of each item, in the order of the items" $ \regtest ->
      runLookup (inParallel regtest.index (pure . (* 2)) [1 .. 20 :: Int])
        `shouldReturn` Right [2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30, 32, 34, 36, 38, 40]
    it "runs a few items whose bytes are in memory in the thread of the caller" $ \regtest -> do
      caller <- myThreadId
      runLookup (inParallel regtest.index (\_ -> lift myThreadId) [1 .. 3 :: Int]) `shouldReturn` Right [caller, caller, caller]
    it "gives the result of each item that would wait for the drive, in the order of the items" $ \regtest ->
      runLookup (inParallel regtest.index (lift . fromDrive . pure) [5, 6, 7 :: Int]) `shouldReturn` Right [5, 6, 7]
    it "gives the result of each of many items that would wait for the drive, in the order of the items" $ \regtest ->
      runLookup (inParallel regtest.index (lift . fromDrive . pure) [1 .. 20 :: Int])
        `shouldReturn` Right [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
    it "gives the result of each of many items, in the order of the items, when only some would wait for the drive" $ \regtest ->
      runLookup (inParallel regtest.index (\item -> lift (if even item then fromDrive (pure item) else pure item)) [1 .. 20 :: Int])
        `shouldReturn` Right [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
    it "runs each of many items whose bytes are in memory once" $ \regtest -> do
      runs <- newIORef (0 :: Int)
      let item one = lift (atomicModifyIORef' runs (\count -> (count + 1, one)))
      runLookup (inParallel regtest.index item [1 .. 20 :: Int]) `shouldReturn` Right [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
      readIORef runs `shouldReturn` 20
    it "runs the items that would wait for the drive at once" $ \regtest -> do
      meet <- meeting 2
      timeout 10_000_000 (runLookup (inParallel regtest.index (\item -> lift (fromDrive (meet >> pure item))) [1, 2 :: Int]))
        `shouldReturn` Just (Right [1, 2])
    it "gives the failure of the first item that fails, in the order of the items" $ \regtest ->
      runLookup (inParallel regtest.index (\item -> if item >= 2 then defect TxsFile (show item) else pure item) [1, 2, 3 :: Int])
        `shouldReturn` Left (IndexDefect TxsFile "2")
    it "ends the attempt of its caller when an item would wait for the drive" $ \regtest ->
      fromMemory (runLookup (inParallel regtest.index (lift . fromDrive . pure) [1, 2 :: Int])) `shouldReturn` Nothing
    it "runs the items after the first that would wait for the drive once each, with no attempt from memory" $ \regtest -> do
      runs <- newIORef (0 :: Int)
      let item one = lift (atomicModifyIORef' runs (\count -> (count + 1, ())) >> fromDrive (pure one))
      runLookup (inParallel regtest.index item [1, 2, 3 :: Int]) `shouldReturn` Right [1, 2, 3]
      -- the attempt of item 1, then a run of each of the 3 items: 1 + 3 = 4
      readIORef runs `shouldReturn` 4
    it "runs a single item that would wait for the drive once, in the thread of the caller" $ \regtest -> do
      caller <- myThreadId
      runs <- newIORef (0 :: Int)
      let item _ = lift (atomicModifyIORef' runs (\count -> (count + 1, ())) >> fromDrive myThreadId)
      runLookup (inParallel regtest.index item [1 :: Int]) `shouldReturn` Right [caller]
      readIORef runs `shouldReturn` 1
    it "ends the attempt of its caller when a single item would wait for the drive" $ \regtest ->
      fromMemory (runLookup (inParallel regtest.index (lift . fromDrive . pure) [1 :: Int])) `shouldReturn` Nothing
  describe "together" $ do
    it "runs two lookups whose bytes are in memory in the thread of the caller" $ \_ -> do
      caller <- myThreadId
      runLookup (together (lift myThreadId) (lift myThreadId)) `shouldReturn` Right (caller, caller)
    it "gives both results when one of the two would wait for the drive" $ \_ ->
      runLookup (together (pure 'a') (lift (fromDrive (pure 'b')))) `shouldReturn` Right ('a', 'b')
    it "runs the second lookup once, with no attempt from memory, when the first would wait for the drive" $ \_ -> do
      runs <- newIORef (0 :: Int)
      runLookup (together (lift (fromDrive (pure 'a'))) (lift (atomicModifyIORef' runs (\count -> (count + 1, 'b')))))
        `shouldReturn` Right ('a', 'b')
      readIORef runs `shouldReturn` 1
    it "runs two lookups about many transactions on two threads of their own" $ \_ -> do
      caller <- myThreadId
      Right (first', second') <- runLookup (togetherFor 1001 (lift myThreadId) (lift myThreadId))
      (first' == caller, second' == caller, first' == second') `shouldBe` (False, False, False)
    it "runs two lookups about 1,000 transactions in the thread of the caller" $ \_ -> do
      caller <- myThreadId
      runLookup (togetherFor 1000 (lift myThreadId) (lift myThreadId)) `shouldReturn` Right (caller, caller)
    it "runs two lookups that would wait for the drive at once" $ \_ -> do
      meet <- meeting 2
      timeout 10_000_000 (runLookup (together (lift (fromDrive (meet >> pure 'a'))) (lift (fromDrive (meet >> pure 'b')))))
        `shouldReturn` Just (Right ('a', 'b'))
  where
    -- An action that returns once as many threads as the count run it:
    -- threads that run it one after the other never all return
    meeting :: Int -> IO (IO ())
    meeting count = do
      arrived <- newTVarIO 0
      pure $ do
        atomically (modifyTVar' arrived (+ 1))
        atomically (readTVar arrived >>= check . (>= count))
