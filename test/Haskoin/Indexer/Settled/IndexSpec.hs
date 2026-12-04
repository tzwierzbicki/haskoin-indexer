{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | An index opened by its manifest on the regtest chain: what it holds,
-- what it refuses to open, its reads at a place, and the failure of a
-- read that the system refuses.
module Haskoin.Indexer.Settled.IndexSpec (spec) where

import Control.Exception (IOException, bracket, try)
import Control.Monad.Trans.Class (lift)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (isInfixOf, isSuffixOf)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.RegtestData (changeByte, cutFile, withFolderOf)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Index
import System.Directory (removeFile)
import System.FilePath ((</>))
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import Test.Hspec

spec :: Spec
spec = do
  openSpec
  positionedSpec
  failureSpec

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
