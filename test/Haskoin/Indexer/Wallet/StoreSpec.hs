{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The files of a generation of wallet mode: what each holds, that
-- each reads back as it was written, the check of a step of a merge
-- of the seen set written apart before its commit, and the checksums: a
-- fold, an undo and a merge throw for a damaged file that they read, and
-- the check of the whole store names it.
module Haskoin.Indexer.Wallet.StoreSpec (spec) where

import Control.Concurrent.Async (forConcurrently)
import Control.Exception (IOException, bracket, throwIO, try)
import Control.Monad (filterM, foldM, forM, forM_, when)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Foldable (toList)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust)
import Data.Set qualified as Set
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (headerHash)
import Haskoin.Indexer.CheckDatabase (checkFiles, reportOf)
import Haskoin.Indexer.Files.Address.Fold (Changes (..))
import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Files.Damage (DamagedFile (..))
import Haskoin.Indexer.Files.Manifest (fileName, fileNameText)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.OpenedFiles (filesOpenIn)
import Haskoin.Indexer.RegtestAddresses (NodeAddress (..), nodeAddresses, scriptAs)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), NodeInput (..), NodeTx (..), bitcoinRegtest, changeByte, cutFile, withFolderOf)
import Haskoin.Indexer.RegtestIndex (Regtest (..), withRegtestIndex)
import Haskoin.Indexer.RestNode (RestChain (..), loadRestChain)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.Journal (JournalEntry (..), decodeJournal, encodeJournal)
import Haskoin.Indexer.Wallet.KeyTable (packKeys)
import Haskoin.Indexer.Wallet.MadeChain (Made (..), coinbaseOf, genesisPrev, keyOfName, madeChain, spending)
import Haskoin.Indexer.Wallet.Mode.File (firstGeneration, generationFolder, newModeFile)
import Haskoin.Indexer.Wallet.Mode.File qualified as ModeFile (defaultWidth)
import Haskoin.Indexer.Wallet.Mode.Folder (writeModeFile)
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..), decodeRecord, encodeRecord)
import Haskoin.Indexer.Wallet.Rest.Block (checkBlock)
import Haskoin.Indexer.Wallet.Seen.Coder (defaultWidth)
import Haskoin.Indexer.Wallet.Seen.Snapshot (seenAmong)
import Haskoin.Indexer.Wallet.Seen.State (Policy (..), Run (..), RunFile (..), SeenState (..), Tier (..), defaultPolicy, wholeRange)
import Haskoin.Indexer.Wallet.Seen.Writer (SeenPoint (..))
import Haskoin.Indexer.Wallet.Store (FoldBlock (..), PlannedStep, StorePoint (..), WrittenStep, allRecords, checkStore, discardStep, entryAt, filesToSync, foldBlocks, storeFolder, storeHeight, undoLastBlock, writeSeenStep)
import Haskoin.Indexer.Wallet.Store.Manifest (Numbered (..), StoreManifest (..), checkedManifest, decodeStoreManifest, emptyManifest, encodeStoreManifest, manifestOfSeen, numberedSums, seenSums, storeManifestPath, writtenBeforeChecksums)
import Haskoin.Indexer.Wallet.Store.Small
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.WalletRun
import Haskoin.Indexer.Wallet.Window (WindowSettings (..))
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Transaction.Common (OutPoint (..), TxHash, hexToTxHash, txHash)
import Sediment.Checksum (Checksum (..), checksumBytes, checksumFile)
import Sediment.Verify (Damaged (..), Verified (..), VerifyFailure (..))
import System.Directory (copyFile, createDirectory, doesFileExist, listDirectory, removeFile, renameFile)
import System.Exit (ExitCode (..))
import System.FilePath (makeRelative, (</>))
import System.IO.Error (ioeGetFileName, isDoesNotExistError)
import Test.Hspec

spec :: Spec
spec = do
  describe "the manifest" $ do
    it "of a store that folded no block names the files of commit 0, then the seen set" $
      BC.lines (encodeStoreManifest (emptyManifest defaultWidth)) `shouldStartWith` ["haskoin-indexer-wallet-store 1", "commit 0", "blocks 0", "records 0 0 0", "txids 0 0 ef46db3751d8e999", "spenders 0 0 ef46db3751d8e999", "addresses 0 0 ef46db3751d8e999", "journal 0 0 ef46db3751d8e999", "seen", "haskoin-indexer-seen 1"]
    it "gives the files of commit 0, which hold nothing, the checksum of no bytes" $ do
      let nothing = checksumBytes BS.empty
      toList (emptyManifest defaultWidth).checksums `shouldBe` replicate 4 nothing
    it "reads back as it was written" $
      let m = (emptyManifest defaultWidth) {commit = 12, blocks = 241, recordsEnd = 18215, keysEnd = 30, lastBlock = 17980, txidsFile = 12, txidsCount = 26} :: StoreManifest
       in decodeStoreManifest (encodeStoreManifest m) `shouldBe` Right m
    it "refuses a manifest whose field of records has two counts" $
      decodeStoreManifest (BC.unlines ["haskoin-indexer-wallet-store 1", "commit 0", "blocks 0", "records 0 0", "txids 0 0 ef46db3751d8e999", "spenders 0 0 ef46db3751d8e999", "addresses 0 0 ef46db3751d8e999", "journal 0 0 ef46db3751d8e999", "seen"])
        `shouldBe` Left "the field records of the manifest of the wallet store is not 3 counts"
    it "refuses a manifest whose files have no checksum, and tells it from every other as one that an indexer from before the checksums wrote" $ do
      let old = BC.unlines ["haskoin-indexer-wallet-store 1", "commit 0", "blocks 0", "records 0 0 0", "txids 0 0", "spenders 0 0", "addresses 0 0", "journal 0 0", "seen"]
          oneWithout = BC.unlines ["haskoin-indexer-wallet-store 1", "commit 0", "blocks 0", "records 0 0 0", "txids 0 0", "spenders 0 0 ef46db3751d8e999", "addresses 0 0 ef46db3751d8e999", "journal 0 0 ef46db3751d8e999", "seen"]
      map decodeStoreManifest [old, oneWithout]
        `shouldBe` [Left "the manifest of the wallet store has no checksums: an indexer from before them wrote it", Left (noChecksum "txids")]
      map writtenBeforeChecksums [old, oneWithout, encodeStoreManifest (emptyManifest defaultWidth), ""] `shouldBe` [True, False, False, False]
    it "refuses a field of a file whose checksum is not 16 hexadecimal digits" $ do
      let withJournal digits = BC.unlines ["haskoin-indexer-wallet-store 1", "commit 0", "blocks 0", "records 0 0 0", "txids 0 0 ef46db3751d8e999", "spenders 0 0 ef46db3751d8e999", "addresses 0 0 ef46db3751d8e999", "journal 0 0 " <> digits, "seen"]
      map (decodeStoreManifest . withJournal) ["ef46db3751d8e99", "ef46db3751d8e99g"] `shouldBe` replicate 2 (Left (noChecksum "journal"))
    it "to commit is refused when its seen set gives run 4 twice, as a start refuses it" $
      checkedManifest (manifestOfSeen (seenOf [oneFileRun 4 (Fresh 1) "seen-0-4" 12, oneFileRun 4 (Fresh 0) "seen-0-6" 3]))
        `shouldBe` Left "the wallet store would commit a seen set that a start refuses: the manifest of the seen set gives a number of a run twice, or one not below next-run"
    it "to commit is taken with a gap in the counters of its seen set: a step that never committed took run 5 and seen-0-5" $
      checkedManifest (manifestOfSeen (seenOf [oneFileRun 4 (Fresh 1) "seen-0-4" 12, oneFileRun 6 (Fresh 0) "seen-0-6" 3]))
        `shouldBe` Right
          ( BC.unlines
              [ "haskoin-indexer-wallet-store 1",
                "commit 0",
                "blocks 0",
                "records 0 0 0",
                "txids 0 0 ef46db3751d8e999",
                "spenders 0 0 ef46db3751d8e999",
                "addresses 0 0 ef46db3751d8e999",
                "journal 0 0 ef46db3751d8e999",
                "seen",
                "haskoin-indexer-seen 1",
                "width 64",
                "lineage 0",
                "next-run 7",
                "next-file 7",
                "run 4 fresh 1",
                "file seen-0-4 0 0 12 1 0123456789abcdef",
                "run 6 fresh 0",
                "file seen-0-6 0 0 3 1 0123456789abcdef",
                "end"
              ]
          )

  -- A store at commit 5 with records, whose seen set holds runs 0 to 3 of
  -- tier 0 (seen-0-0 to seen-0-3), and a fold of 3 blocks after it, at
  -- commit 6, whose run takes seen-0-5
  describe "the files that a commit syncs before its rename" $ do
    it "are blocks.dat, the files of records, the four files of the commit and the run of a fold with a record" $
      sort (filesToSync (atCommit5 fourRuns) (foldedAt6 1100 24 (fourRuns <> [freshRun 5])))
        `shouldBe` ["addresses-6.dat", "blocks.dat", "journal-6.dat", "records-keys.dat", "records.dat", "seen-0-5", "spenders-6.dat", "txids-6.dat"]
    it "leave out the files of records after a fold with no record" $
      sort (filesToSync (atCommit5 fourRuns) (foldedAt6 900 16 (fourRuns <> [freshRun 5])))
        `shouldBe` ["addresses-6.dat", "blocks.dat", "journal-6.dat", "seen-0-5", "spenders-6.dat", "txids-6.dat"]
    it "leave out the table of records after a fold whose records stay in the last block of the table" $
      sort (filesToSync (atCommit5 fourRuns) (foldedAt6 1100 16 (fourRuns <> [freshRun 5])))
        `shouldBe` ["addresses-6.dat", "blocks.dat", "journal-6.dat", "records.dat", "seen-0-5", "spenders-6.dat", "txids-6.dat"]
    it "hold both runs of a fold with two" $
      sort (filesToSync (atCommit5 fourRuns) (foldedAt6 900 16 (fourRuns <> [freshRun 5, freshRun 6])))
        `shouldBe` ["addresses-6.dat", "blocks.dat", "journal-6.dat", "seen-0-5", "seen-0-6", "spenders-6.dat", "txids-6.dat"]
    it "leave out the run that a step of a merge committed before the fold, seen-0-4, which the manifest on the drive names" $
      sort (filesToSync (atCommit5 [mergedRun]) (foldedAt6 900 16 [mergedRun, freshRun 5]))
        `shouldBe` ["addresses-6.dat", "blocks.dat", "journal-6.dat", "seen-0-5", "spenders-6.dat", "txids-6.dat"]
    it "leave out the file of a step in flight beside the fold, seen-0-5, which no manifest names" $
      -- After the step of seen-0-4, a step reserved run 5 and seen-0-5 in
      -- the writer alone, so the run of the fold took seen-0-6; the step
      -- syncs its file itself
      sort (filesToSync (atCommit5 [mergedRun]) (foldedAt6 900 16 [mergedRun, freshRun 6]))
        `shouldBe` ["addresses-6.dat", "blocks.dat", "journal-6.dat", "seen-0-6", "spenders-6.dat", "txids-6.dat"]

  -- Folds of 2 blocks that leave none in the tip layer: the fold of
  -- blocks 0 and 1 is commit 1, and its run seen-0-0
  describe "a fold of block 0, which pays w0, and block 1, which spends its coin" $ beforeAll (withFolderOf [] (syncPointOf spentW0)) $ do
    it "tells, between its syncs and its commit, that it synced blocks.dat, the files of records, the four files of commit 1, its run and manifest.new" $ \point ->
      sort point.told `shouldBe` ["addresses-1.dat", "blocks.dat", "journal-1.dat", "manifest.new", "records-keys.dat", "records.dat", "seen-0-0", "spenders-1.dat", "txids-1.dat"]
    it "has, between its syncs and its commit, the four files of commit 1, its run and manifest.new as the only new names of its folder" $ \point ->
      sort point.added `shouldBe` ["addresses-1.dat", "journal-1.dat", "manifest.new", "seen-0-0", "spenders-1.dat", "txids-1.dat"]
  describe "a fold of blocks 0 and 1, which pay no watched address" $
    it "tells, between its syncs and its commit, that it synced no file of records" $ do
      point <- withFolderOf [] (syncPointOf (take 2 madeBlocks))
      sort point.told `shouldBe` ["addresses-1.dat", "blocks.dat", "journal-1.dat", "manifest.new", "seen-0-0", "spenders-1.dat", "txids-1.dat"]

  describe "a fold over a longer file of its commit, which a fold that did not commit left" $
    it "leaves the file with the bytes of the fold alone: txids-1.dat holds no byte after a fold of no record" $
      withFolderOf [] $ \folder -> do
        connected <- connectedTo twoBlockFolds folder (take 2 madeBlocks)
        BS.writeFile (folder </> "txids-1.dat") (BS.replicate 100 0xff)
        (folded, _) <- foldTip quietHooks 1 connected >>= orFail
        closeWallet folded
        -- 41 bytes for each record: no record, no byte
        BS.readFile (folder </> "txids-1.dat") `shouldReturn` BS.empty

  describe "a fold that its seen set refuses, the last step that can refuse it" $
    it "leaves no manifest.new in the folder" $
      withFolderOf [] $ \folder -> do
        connected <- connectedTo twoBlockFolds folder (take 1 madeBlocks)
        -- Block 0 with keys of 13 bytes, which are not whole keys of 12
        let block0 = [FoldBlock {height = b.height, entry = b.entry, records = [], changes = [], spendings = [], outputKeys = BS.replicate 13 0} | b <- toList (walletTip connected)]
        refused <- foldBlocks (walletStore connected) Set.empty (-1) block0 (\_ -> pure ())
        closeWallet connected
        there <- doesFileExist (folder </> "manifest.new")
        (either id (const "folded") refused, there) `shouldBe` ("the address keys of a fold are not whole keys", False)

  -- The fold of blocks 0 and 1 commits; the fold of blocks 2 and 3 stops
  -- once its files are synced, before its rename
  describe "a start after a stop between the syncs of a fold and its commit" $ beforeAll (withFolderOf [] stoppedAfterSyncs) $ do
    it "opens the store of before the fold: blocks 0 and 1, height 1" $ \start ->
      start.height `shouldBe` 1
    it "leaves no manifest.new in the folder" $ \start ->
      start.newManifest `shouldBe` False

  -- The fold of blocks 0 and 1 writes its run seen-0-0, which is gone
  -- when the fold syncs it
  describe "a fold whose sync of a file fails" $ beforeAll (withFolderOf [] lostRunAtFold) $ do
    it "throws that seen-0-0 does not exist" $ \lost ->
      lost.failure `shouldBe` Just (True, Just "seen-0-0")
    it "commits nothing: a start opens the store of no block, height -1" $ \lost ->
      lost.started.height `shouldBe` -1
    it "leaves no manifest.new to a start" $ \lost ->
      lost.started.newManifest `shouldBe` False

  -- 22 keys, one run each: x0, x1 and y0 to y19, with blocks.dat, the
  -- four files of the commit, manifest.new and the folder: 29 syncs
  describe "a fold of more runs of the seen set than a group of 16 syncs" $ beforeAll (withFolderOf [] foldOfManyRuns) $ do
    it "commits: a start finds each of its 22 keys in the seen set" $ \many ->
      fmap sort many.found `shouldBe` Right (sort many.asked)
    it "leaves no file of the folder open once the wallet is closed" $ \many ->
      many.openAfter `shouldBe` []
    it "writes a run for each of its 22 keys: the manifest that a start reads names 22 runs" $ \many ->
      many.runs `shouldBe` Right 22

  -- Blocks 0 and 1 fold as commit 1, whose four files all hold bytes, then
  -- blocks 2 and 3 as commit 2
  describe "the checksums of a manifest on the drive" $ do
    it "are those of the four files of the commit and of the runs of the seen set, after a fold, after the next and after an undo" $ withFolderOf [] $ \folder -> do
      one <- foldedOnce folder
      afterOne <- summedFiles folder
      two <- nextTwo one >>= foldNow
      afterTwo <- summedFiles folder
      undone <- disconnectBlock quietHooks two >>= orFail
      afterUndo <- summedFiles folder
      closeWallet undone
      let ofCommit n runs = [kind <> "-" <> show (n :: Int) <> ".dat" | kind <- numberedKinds] <> runs
      [afterOne, afterTwo, afterUndo]
        `shouldBe` [(names, names) | names <- [ofCommit 1 ["seen-0-0"], ofCommit 2 ["seen-0-0", "seen-0-1"], ofCommit 3 ["seen-0-0", "seen-0-1"]]]
    it "are those of the four files of the fold before and of the merged run, after a merge of the seen set" $ withFolderOf [] $ \folder -> do
      merged <- fourRunsIn folder >>= mergeSeenStep quietHooks >>= orFail >>= maybe (fail "no step of a merge is due") pure
      names <- summedFiles folder
      closeWallet merged
      let expected = [kind <> "-4.dat" | kind <- numberedKinds] <> ["seen-0-4"]
      names `shouldBe` (expected, expected)

  forM_ (zip numberedKinds [0, 0, 0, journalByte]) $ \(kind, at) -> describe ("a store with one bit of " <> kind <> "-1.dat changed") $ do
    let name = kind <> "-1.dat"
    it "refuses the next fold with DamagedFile, which names the file and its two checksums, and no file of the folder changes" $ withFolderOf [] $ \folder -> do
      connected <- damagedWallet folder name at nextTwo
      old <- contentsOf folder
      damage <- damageOf (foldTip quietHooks (newestHeight connected) connected)
      new <- contentsOf folder
      closeWallet connected
      expected <- expectedDamage folder name
      (damage, new == old) `shouldBe` (Just expected, True)
    it "refuses an undo in the same way" $ withFolderOf [] $ \folder -> do
      folded <- damagedWallet folder name at pure
      old <- contentsOf folder
      damage <- damageOf (undoLastBlock (walletStore folded) (\_ -> pure ()))
      new <- contentsOf folder
      closeWallet folded
      expected <- expectedDamage folder name
      (damage, new == old) `shouldBe` (Just expected, True)

  forM_ (take 3 numberedKinds) $ \kind -> describe ("a store whose open " <> kind <> "-1.dat is damaged, and whose name a sound copy took since") $
    it "refuses the next fold: the check reads the open file, which the fold reads, and not the copy" $
      withFolderOf [] $ \folder -> do
        let path = folder </> kind <> "-1.dat"
        connected <- foldedOnce folder >>= nextTwo
        wanted <- checksumFile path
        copyFile path (path <> ".copy")
        changeByte path 0
        found <- checksumFile path
        renameFile (path <> ".copy") path
        damage <- damageOf (foldTip quietHooks (newestHeight connected) connected)
        closeWallet connected
        damage `shouldBe` Just Damaged {file = path, wanted, found}

  describe "a store with one bit of a file of the seen set changed" $
    it "refuses the merge that reads it with DamagedFile, and no file of the folder changes" $
      withFolderOf [] $ \folder -> do
        wallet <- fourRunsIn folder
        wanted <- checksumFile (folder </> "seen-0-2")
        changeByte (folder </> "seen-0-2") 0
        found <- checksumFile (folder </> "seen-0-2")
        old <- contentsOf folder
        damage <- damageOf (mergeSeenStep quietHooks wallet)
        new <- contentsOf folder
        closeWallet wallet
        (damage, new == old) `shouldBe` (Just Damaged {file = folder </> "seen-0-2", wanted, found}, True)

  describe "a start" $
    it "compares no checksum: it opens a store whose spenders-1.dat is damaged" $
      withFolderOf [] $ \folder -> do
        foldedOnce folder >>= closeWallet
        size <- BS.length <$> BS.readFile (folder </> "spenders-1.dat")
        changeByte (folder </> "spenders-1.dat") (size - 1)
        reopened <- openedWallet twoBlockFolds folder [namedChain kinds "w"] quietHooks
        closeWallet reopened
        storeHeight (walletStore reopened) `shouldBe` 1

  describe "checkStore" $ do
    it "gives the count and the bytes of the files with a checksum of a whole store: the four files of commit 1, and seen-0-0" $ withFolderOf [] $ \folder -> do
      foldedOnce folder >>= closeWallet
      sizes <- mapM (\name -> BS.length <$> BS.readFile (folder </> name)) ("seen-0-0" : [kind <> "-1.dat" | kind <- numberedKinds])
      checkStore folder `shouldReturn` Right Verified {files = 5, bytes = fromIntegral (sum sizes)}
    it "names each damaged file, of the store and of the seen set, with its two checksums" $ withFolderOf [] $ \folder -> do
      foldedOnce folder >>= closeWallet
      damaged <- forM ["addresses-1.dat", "seen-0-0"] $ \name -> do
        let file = folder </> name
        wanted <- checksumFile file
        changeByte file 0
        found <- checksumFile file
        pure Damaged {file, wanted, found}
      checkStore folder `shouldReturn` Left (DamagedFiles damaged)
    it "cannot check a store with no journal-1.dat, and names it" $ withFolderOf [] $ \folder -> do
      foldedOnce folder >>= closeWallet
      removeFile (folder </> "journal-1.dat")
      checkStore folder >>= (`shouldSatisfy` cannotVerify (folder </> "journal-1.dat"))
    forM_ ["blocks.dat", "records.dat", "records-keys.dat"] $ \name ->
      it ("cannot check a store whose " <> name <> " is one byte shorter than the manifest counts, and names it") $ withFolderOf [] $ \folder -> do
        foldedOnce folder >>= closeWallet
        size <- BS.length <$> BS.readFile (folder </> name)
        cutFile (folder </> name) (size - 1)
        checkStore folder >>= (`shouldSatisfy` cannotVerify (folder </> name))
    it "is the check of --check-database on a folder of wallet mode, in the folder of its live generation, sound and then damaged" $ withFolderOf [] $ \folder -> do
      let store = folder </> generationFolder firstGeneration
      writeModeFile folder (newModeFile btcRegTest ModeFile.defaultWidth)
      createDirectory store
      foldedOnce store >>= closeWallet
      sound <- checkFiles folder
      wanted <- checksumFile (store </> "txids-1.dat")
      changeByte (store </> "txids-1.dat") 0
      found <- checksumFile (store </> "txids-1.dat")
      damaged <- checkFiles folder
      (fmap (const ()) sound, snd (reportOf folder sound), damaged, snd (reportOf folder damaged))
        `shouldBe` (Right (), ExitSuccess, Left (DamagedFiles [Damaged {file = store </> "txids-1.dat", wanted, found}]), ExitFailure 1)
    it "cannot check a store whose manifest is cut short, and names it" $ withFolderOf [] $ \folder -> do
      foldedOnce folder >>= closeWallet
      cutFile (storeManifestPath folder) 100
      checkStore folder >>= (`shouldSatisfy` cannotVerify (storeManifestPath folder))

  describe "blocks.dat" $ aroundAll withFoldedChain $ do
    it "has the line of the whole index for each block, but the place of the block in the node's files, which is zero, and of its undo data, which is none" $ \(regtest, wallet) -> do
      whole <- BS.readFile (regtest.folder </> "index" </> "blocks.dat")
      mine <- BS.readFile (storeFolder (walletStore wallet) </> "blocks.dat")
      -- Each line of 180 bytes: the header (80), the file and the offset
      -- of the block (8), its size (4), the place of its undo data (12)
      let placeless line = BS.take 80 line <> BS.replicate 8 0 <> BS.take 4 (BS.drop 88 line) <> BS.replicate 12 0 <> BS.drop 104 line
      mine `shouldBe` BS.concat (map placeless (linesOf whole))
    it "has the 241 blocks of the chain" $ \(_, wallet) ->
      storeHeight (walletStore wallet) `shouldBe` 240
    it "gives each height the header of the node's block there, when 8 threads read at once" $ \(regtest, wallet) -> do
      let hashes = Map.fromList [(node.height, blockHash node.hash) | node <- regtest.chain]
          -- Each thread reads every height 20 times, from its own start
          heightsOf n = [(n * 31 + i) `mod` 241 | i <- [0 .. 241 * 20 - 1]]
          readAll n = forM (heightsOf n) $ \height -> do
            entry <- entryAt (walletStore wallet) height >>= orFail
            pure [height | Just (headerHash entry.header) /= Map.lookup height hashes]
      wrong <- concat . concat <$> forConcurrently [0 .. 7 :: Int] readAll
      take 5 wrong `shouldBe` []

  describe "records.dat" $ aroundAll withFoldedChain $ do
    it "reads each record back as it was written" $ \(_, wallet) -> do
      records <- allRecords (walletStore wallet) >>= orFail
      mapM (decodeRecord . encodeRecord) records `shouldBe` Right records
    it "keeps as wallet transactions those that pay or spend from an address of the chain, as the node's blocks give them" $ \(regtest, wallet) -> do
      records <- allRecords (walletStore wallet) >>= orFail
      Set.fromList [record.number | record <- records, record.kind == WalletTx] `shouldBe` Set.fromList (concatMap (\address -> address.history) (nodeAddresses regtest.chain))
    it "keeps as the other records the transactions that spend an output of a wallet transaction and are not one" $ \(regtest, wallet) -> do
      records <- allRecords (walletStore wallet) >>= orFail
      let numbered = zip [0 :: Word32 ..] (concatMap (\node -> node.transactions) regtest.chain)
          walletTxs = Set.fromList (concatMap (\address -> address.history) (nodeAddresses regtest.chain))
          walletIds = Set.fromList [tx.txid | (n, tx) <- numbered, Set.member n walletTxs]
          spenders = Set.fromList [n | (n, tx) <- numbered, Set.notMember n walletTxs, any (\input -> maybe False (`Set.member` walletIds) input.txid) tx.inputs]
      Set.fromList [record.number | record <- records, record.kind == SpenderRecord] `shouldBe` spenders

  describe "the journal" $
    it "reads back as it was written" $
      let entries =
            [ JournalEntry {height = 7, recordsEnd = 100, keysEnd = 18, lastBlock = 0, changes = []},
              JournalEntry {height = 8, recordsEnd = 312, keysEnd = 18, lastBlock = 0, changes = [Changes {key = keyOfName kinds "w1", funded = [Output {tx = 9, position = 3, amount = 5000}], spent = [(Output {tx = 4, position = 1, amount = 70}, 9)]}]}
            ]
       in decodeJournal (encodeJournal entries) `shouldBe` Right entries

  describe "the files of the window, the unknown addresses and the ids" $ do
    it "read back as they were written" $ withFolderOf [] $ \folder -> do
      let lines' = [ChainLine {label = "receiving", used = 4, end = 100004}, ChainLine {label = "change", used = -1, end = 99999}]
          unknown = Map.fromList [(keyOfName kinds "w4", SeenWhenEntered)]
      writeWindow folder lines'
      writeUnknown folder unknown
      writeIds folder "left-ids" Set.empty
      (,,) <$> readWindow folder <*> readUnknown folder <*> readIds folder "left-ids" `shouldReturn` (Right (Just lines'), Right unknown, Right Set.empty)
    it "a start cuts the keys of a chain past the end that the window gives" $ withFolderOf [] $ \folder -> do
      appendKeys folder 0 0 (packKeys (map (\n -> keyOfName kinds ("w" <> show n)) [0 .. 9 :: Int]))
      _ <- readKeys folder 0 4
      BS.length <$> BS.readFile (folder </> "window-0.dat") `shouldReturn` 60

  describe "the carried ids of a new first sync" $ do
    it "are 8 bytes of the height to reach, then each id of 32 bytes in its order" $ withFolderOf [] $ \folder -> do
      writeCarried folder Carried {reach = 1040, ids = Set.fromList [firstId]}
      -- 1040 = 0x0410; the id in the order of its bytes, the reverse of
      -- its hex
      BS.readFile (folder </> "carried-ids")
        `shouldReturn` BS.pack ([0, 0, 0, 0, 0, 0, 4, 16] <> reverse [0x4a, 0x5e, 0x1e, 0x4b, 0xaa, 0xb8, 0x9f, 0x3a, 0x32, 0x51, 0x8a, 0x88, 0xc3, 0x1b, 0xc8, 0x7f, 0x61, 0x8f, 0x76, 0x67, 0x3e, 0x2c, 0xc7, 0x7a, 0xb2, 0x12, 0x7b, 0x7a, 0xfd, 0xed, 0xa3, 0x3b])
    it "read back as they were written" $ withFolderOf [] $ \folder -> do
      writeCarried folder Carried {reach = -1, ids = Set.fromList [firstId, secondId]}
      readCarried folder `shouldReturn` Right (Just Carried {reach = -1, ids = Set.fromList [firstId, secondId]})
    it "are none without their file: no new first sync carries ids" $ withFolderOf [] $ \folder ->
      readCarried folder `shouldReturn` Right Nothing
    it "are refused when the file is too short for a height, and never read as height 0" $ withFolderOf [] $ \folder -> do
      BS.writeFile (folder </> "carried-ids") (BS.replicate 7 0)
      readCarried folder `shouldReturn` Left "carried-ids of the wallet is not whole"
    it "are refused when the file ends inside an id" $ withFolderOf [] $ \folder -> do
      BS.writeFile (folder </> "carried-ids") (BS.replicate (8 + 31) 0)
      readCarried folder `shouldReturn` Left "carried-ids of the wallet is not whole"

  -- The step is planned after blocks 0 to 14, and takes run 4 and the
  -- file seen-0-4 ('withWrittenStep'). Blocks 15 to 17 then make a fold
  -- at block 17, commit 5, of blocks 12 to 14, whose run takes the next
  -- names: run 5 and seen-0-5
  describe "a step of a merge of the seen set, written apart and committed after" $ do
    it "commits after a fold that committed since it was planned: the fold's 15 blocks, commit 6, and the merged run before the fold's" $ withWrittenStep $ \folder wallet written -> do
      folded <- foldM (stepUnmerged quietHooks noSource) wallet (map (.checked) (drop 15 madeBlocks))
      committed <- commitWrittenStep quietHooks folded written
      manifest <- decodeStoreManifest <$> BS.readFile (storeManifestPath folder)
      closeWallet committed
      ofMerge <- checksumFile (folder </> "seen-0-4")
      ofFold <- checksumFile (folder </> "seen-0-5")
      -- The step merges the 4 × 3 keys of blocks 0 to 11, and the fold
      -- holds the 3 keys of blocks 12 to 14: one block of each
      fmap (\m -> (m.commit, m.blocks, m.seen)) manifest
        `shouldBe` Right
          ( 6,
            15,
            SeenState
              { width = defaultWidth,
                lineage = 0,
                nextRun = 6,
                nextFile = 6,
                runs =
                  [ Run {number = 4, tier = Fresh 1, files = [RunFile {name = fromJust (fileName "seen-0-4"), part = wholeRange, count = 12, blocks = 1, checksum = ofMerge}]},
                    Run {number = 5, tier = Fresh 0, files = [RunFile {name = fromJust (fileName "seen-0-5"), part = wholeRange, count = 3, blocks = 1, checksum = ofFold}]}
                  ],
                merging = Nothing
              }
          )
    it "gives a wallet whose seen set holds the keys of the 15 folded blocks after a fold beside it" $ withWrittenStep $ \_ wallet written -> do
      folded <- foldM (stepUnmerged quietHooks noSource) wallet (map (.checked) (drop 15 madeBlocks))
      committed <- commitWrittenStep quietHooks folded written
      -- Blocks 0 to 14 are folded, each paying x0 to x14
      let keys = [keyOfName kinds ("x" <> show h) | h <- [0 .. 14 :: Int]]
      seen <- seenAmong (walletSeen committed) keys
      closeWallet committed
      fmap sort seen `shouldBe` Right (sort keys)
    it "is refused after another step committed since it was planned, and the manifest stays that step's" $ withWrittenStep $ \folder wallet written -> do
      -- The same merge, planned again on the wallet of the plan, runs in
      -- line under the next names: commit 5
      merged <- mergeSeenStep quietHooks wallet >>= orFail >>= maybe (fail "no step of a merge is due") pure
      refused <- try (commitWrittenStep quietHooks merged written)
      manifest <- decodeStoreManifest <$> BS.readFile (storeManifestPath folder)
      closeWallet merged
      (either (\e -> show (e :: IOException)) (const "committed") refused, (.commit) <$> manifest)
        `shouldBe` ("user error (a step of a merge of the seen set cannot be committed: the seen set changed since the step was planned, by more than folds)", Right 5)
    it "is refused on a store whose manifest is not the one on the drive, and the manifest stays the fold's" $ withWrittenStep $ \folder wallet written -> do
      folded <- foldM (stepUnmerged quietHooks noSource) wallet (map (.checked) (drop 15 madeBlocks))
      -- The wallet of the plan, at commit 4, after the fold of commit 5
      refused <- try (commitWrittenStep quietHooks wallet written)
      manifest <- decodeStoreManifest <$> BS.readFile (storeManifestPath folder)
      closeWallet folded
      (either (\e -> show (e :: IOException)) (const "committed") refused, (.commit) <$> manifest)
        `shouldBe` ("user error (a step of a merge of the seen set cannot be committed: the store is not the one whose manifest is on the drive)", Right 5)
    it "is refused on a store of another folder" $ withWrittenStep $ \folder wallet written -> withWrittenStep $ \otherFolder other _ -> do
      refused <- try (commitWrittenStep quietHooks other written)
      closeWallet other
      closeWallet wallet
      either (\e -> show (e :: IOException)) (const "committed") refused
        `shouldBe` "user error (a step of a merge of the seen set cannot be committed: it was written in " <> folder <> ", and the store is in " <> otherFolder <> ")"
    it "is refused when its file is not on the drive with its bytes, and the manifest stays at the commit before" $ withWrittenStep $ \folder wallet written -> do
      cutFile (folder </> "seen-0-4") 0
      refused <- try (commitWrittenStep quietHooks wallet written)
      manifest <- decodeStoreManifest <$> BS.readFile (storeManifestPath folder)
      closeWallet wallet
      -- The 12 keys of the four runs fit one block: 4,096 bytes, and its
      -- first fingerprint of 8 bytes, 4,104
      (either (\e -> show (e :: IOException)) (const "committed") refused, (.commit) <$> manifest)
        `shouldBe` ("user error (a step of a merge of the seen set cannot be committed: " <> (folder </> "seen-0-4") <> " is not on the drive with its 4104 bytes)", Right 4)
    it "lets an undo of a folded block commit a manifest that a start opens, with the seen set of the commit before the plan" $ withWrittenStep $ \folder wallet _ -> do
      -- Blocks 14, 13 and 12 leave the tip layer, then block 11 leaves the
      -- store: commit 5, 11 blocks
      undone <- foldM (\w _ -> disconnectBlock quietHooks w >>= orFail) wallet [1 .. 4 :: Int]
      closeWallet undone
      reopened <- openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w"] quietHooks
      closeWallet reopened
      manifest <- decodeStoreManifest <$> BS.readFile (storeManifestPath folder)
      fmap (\m -> (m.commit, m.blocks, m.seen.nextRun, m.seen.nextFile, length m.seen.runs)) manifest `shouldBe` Right (5, 11, 4, 4, 4)

  describe "a fold beside a planned step whose file is not on the drive yet" $
    it "commits, and tells that it synced its own run, seen-0-5, not the file of the step, seen-0-4" $
      withPlannedStep $ \plan -> do
        removeFile (stepFile plan)
        told <- newIORef []
        let point = \case
              StoreAt (Synced names) -> writeIORef told names
              _ -> pure ()
        -- Blocks 15 to 17: the fold at block 17, commit 5, of blocks 12 to
        -- 14, which pay no watched address
        folded <- foldM (stepUnmerged quietHooks {point} noSource) plan.reserved (map (.checked) (drop 15 madeBlocks))
        closeWallet folded
        names <- readIORef told
        (storeHeight (walletStore folded), sort names)
          `shouldBe` (14, ["addresses-5.dat", "blocks.dat", "journal-5.dat", "manifest.new", "seen-0-5", "spenders-5.dat", "txids-5.dat"])

  -- The step of 'withPlannedStep' never commits, and its file seen-0-4
  -- is deleted only when no manifest can name it
  describe "the delete of the file of a step that never commits" $ do
    it "deletes the file beside the store of the plan, before any commit" $ withPlannedStep $ \plan -> do
      deleted <- discardStep (walletStore plan.reserved) plan.planned
      there <- doesFileExist (stepFile plan)
      closeWallet plan.reserved
      (deleted, there) `shouldBe` (Right (), False)
    it "keeps the file beside a store whose state names it: the store of the commit of the step" $ withPlannedStep $ \plan -> do
      committed <- commitWrittenStep quietHooks plan.reserved plan.written
      kept <- discardStep (walletStore committed) plan.planned
      there <- doesFileExist (stepFile plan)
      closeWallet committed
      (kept, there) `shouldBe` (Left "seen-0-4 may still be named by the seen set", True)
    it "keeps the file beside a store whose next file is not past it: the store of before the plan" $ withPlannedStep $ \plan -> do
      kept <- discardStep (walletStore plan.beforePlan) plan.planned
      there <- doesFileExist (stepFile plan)
      closeWallet plan.beforePlan
      (kept, there) `shouldBe` (Left "seen-0-4 may still be named by the seen set", True)
    it "keeps the file that the manifest on the drive names, beside the store of the plan, whose commit of the step began and did not end" $ withPlannedStep $ \plan -> do
      committed <- commitWrittenStep quietHooks plan.reserved plan.written
      kept <- discardStep (walletStore plan.reserved) plan.planned
      there <- doesFileExist (stepFile plan)
      closeWallet committed
      (kept, there) `shouldBe` (Left "seen-0-4 may be named by the manifest on the drive", True)
    it "keeps the file beside a store of another folder" $ withPlannedStep $ \plan -> withPlannedStep $ \other -> do
      kept <- discardStep (walletStore other.reserved) plan.planned
      there <- doesFileExist (stepFile plan)
      closeWallet other.reserved
      closeWallet plan.reserved
      (kept, there) `shouldBe` (Left ("the step was planned in " <> plan.folder <> ", and the store is in " <> other.folder), True)
  where
    kinds = addressKinds btcRegTest
    noChecksum name = "the field " <> name <> " of the manifest of the wallet store is not 2 counts and a checksum"

-- | The kinds of the four files with a number, in the order of the
-- manifest.
numberedKinds :: [String]
numberedKinds = ["txids", "spenders", "addresses", "journal"]

-- | A wallet of 'twoBlockFolds' in a folder that read blocks 0 and 1 of
-- 'spentThenTwo' and folded them: commit 1, and an empty tip layer.
foldedOnce :: FilePath -> IO (Wallet 'BtcRegTest)
foldedOnce folder = connectedTo twoBlockFolds folder spentW0 >>= foldNow

-- | The wallet of 'foldedOnce' after blocks 2 and 3, with no fold: they
-- make one due.
nextTwo :: Wallet 'BtcRegTest -> IO (Wallet 'BtcRegTest)
nextTwo wallet = foldM (\w one -> connectBlock quietHooks noSource w one.checked >>= orFail) wallet (drop 2 spentThenTwo)

-- | A wallet after the fold that is due, and no merge of the seen set.
foldNow :: Wallet 'BtcRegTest -> IO (Wallet 'BtcRegTest)
foldNow wallet = do
  (folded, ids) <- foldTip quietHooks (newestHeight wallet) wallet >>= orFail
  forgetFolded quietHooks ids folded

-- | A wallet of the small settings in a folder at commit 4, whose seen
-- set holds the runs seen-0-0 to seen-0-3, as 'withPlannedStep' makes it:
-- their merge is due.
fourRunsIn :: FilePath -> IO (Wallet 'BtcRegTest)
fourRunsIn folder = do
  opened <- openedWallet (smallSettings btcRegTest) folder [namedChain (addressKinds btcRegTest) "w"] quietHooks
  foldM (stepUnmerged quietHooks noSource) opened (map (.checked) (take 15 madeBlocks))

-- | The files to which the manifest of a folder gives a checksum, and
-- those of them whose bytes have it.
summedFiles :: FilePath -> IO ([FilePath], [FilePath])
summedFiles folder = do
  manifest <- BS.readFile (storeManifestPath folder) >>= orFail . decodeStoreManifest
  let sums = numberedSums folder manifest <> seenSums folder manifest
  same <- filterM (\(path, checksum) -> (== checksum) <$> checksumFile path) sums
  pure (names sums, names same)
  where
    names = map (makeRelative folder . fst)

-- | A wallet of 'foldedOnce' after an action, with one bit of the byte
-- at an offset of a file of its folder changed. The three sorted files
-- change in place, under the open store, which reads them through their
-- open descriptors. The journal changes before an opening, which reads
-- it: the store then holds it in memory.
damagedWallet :: FilePath -> FilePath -> Int -> (Wallet 'BtcRegTest -> IO (Wallet 'BtcRegTest)) -> IO (Wallet 'BtcRegTest)
damagedWallet folder name at next
  | name == "journal-1.dat" = do
      foldedOnce folder >>= closeWallet
      changeByte (folder </> name) at
      openedWallet twoBlockFolds folder [namedChain (addressKinds btcRegTest) "w"] quietHooks >>= next
  | otherwise = do
      wallet <- foldedOnce folder >>= next
      changeByte (folder </> name) at
      pure wallet

-- | The checksum that the manifest of a folder gives a file of it.
sumOf :: FilePath -> FilePath -> IO Checksum
sumOf folder name = do
  manifest <- BS.readFile (storeManifestPath folder) >>= orFail . decodeStoreManifest
  maybe (fail ("the manifest gives " <> name <> " no checksum")) pure (lookup (folder </> name) (numberedSums folder manifest <> seenSums folder manifest))

-- | The damage of a file of a folder that 'damagedWallet' changed, as the
-- manifest and its bytes now say.
expectedDamage :: FilePath -> FilePath -> IO Damaged
expectedDamage folder name = do
  let file = folder </> name
  wanted <- sumOf folder name
  found <- checksumFile file
  pure Damaged {file, wanted, found}

-- | The damaged file that an action threw, if it threw one.
damageOf :: IO a -> IO (Maybe Damaged)
damageOf action = either (\(DamagedFile damaged) -> Just damaged) (const Nothing) <$> try action

-- | The byte of the journal of 'foldedOnce' that 'damagedWallet' changes:
-- the last of the end of the records in its first entry, after the size
-- of the entry and its height. An opening reads the journal so changed.
journalByte :: Int
journalByte = 15

-- | The bytes of each file of a folder, by its name.
contentsOf :: FilePath -> IO (Map.Map FilePath BS.ByteString)
contentsOf folder = do
  names <- listDirectory folder
  Map.fromList <$> forM names (\name -> (name,) <$> BS.readFile (folder </> name))

-- | Whether a check of a store could not be made, for a reason that names
-- this file.
cannotVerify :: FilePath -> Either VerifyFailure Verified -> Bool
cannotVerify path = \case
  Left (CannotVerify why) -> path `isInfixOf` why
  _ -> False

-- | Blocks 0 to 17, which pay x0 to x17.
madeBlocks :: [Made]
madeBlocks = chainPaying ["x" <> show h | h <- [0 .. 17 :: Int]]

-- | A block that no test reads again.
noSource :: BlockSource
noSource _ = pure (Left "no read again")

-- | A step of a merge of the seen set planned and written apart
-- ('withPlannedStep').
data Plan = Plan
  { folder :: FilePath,
    -- | the wallet before the plan, at commit 4: its next file is 4
    beforePlan :: Wallet 'BtcRegTest,
    planned :: PlannedStep,
    -- | the wallet of the plan, which holds the names of the step: its
    -- next file is 5
    reserved :: Wallet 'BtcRegTest,
    written :: WrittenStep
  }

-- | A wallet of the small settings in a new folder that read blocks 0 to
-- 14 with no merge: folds at blocks 5, 8, 11 and 14, commits 1 to 4, made
-- four runs of tier 0 of the seen set, whose merge of one step the
-- default policy makes due. Then that step planned, which takes run 4
-- and the file seen-0-4, and written apart, not committed. The wallets
-- share one store: close one of them, once.
withPlannedStep :: (Plan -> IO ()) -> IO ()
withPlannedStep action = withFolderOf [] $ \folder -> do
  let kinds = addressKinds btcRegTest
  opened <- openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w"] quietHooks
  beforePlan <- foldM (stepUnmerged quietHooks noSource) opened (map (.checked) (take 15 madeBlocks))
  (planned, reserved) <- maybe (fail "no step of a merge is due after four folds") pure (planMergeStep beforePlan)
  written <- writeSeenStep planned >>= orFail
  action Plan {folder, beforePlan, planned, reserved, written}

-- | 'withPlannedStep', whose action gets the folder, the wallet of the
-- plan and the written step.
withWrittenStep :: (FilePath -> Wallet 'BtcRegTest -> WrittenStep -> IO ()) -> IO ()
withWrittenStep action = withPlannedStep (\plan -> action plan.folder plan.reserved plan.written)

-- | The file of the step of 'withPlannedStep' in its folder.
stepFile :: Plan -> FilePath
stepFile plan = plan.folder </> "seen-0-4"

-- | A seen set of 64 bits, of lineage 0, at run 7 and file 7, with these
-- runs.
seenOf :: [Run] -> SeenState
seenOf runs = SeenState {width = defaultWidth, lineage = 0, nextRun = 7, nextFile = 7, runs, merging = Nothing}

-- | A run of one file of the whole range, of one block, given its
-- number, its tier, the name of its file and its count of fingerprints.
-- No test reads the file: its checksum is any.
oneFileRun :: Int -> Tier -> String -> Int -> Run
oneFileRun number tier name count = Run {number, tier, files = [RunFile {name = fromJust (fileName name), part = wholeRange, count, blocks = 1, checksum = Checksum 0x0123456789abcdef}]}

-- | Runs 0 to 3 of tier 0, of 3 keys each, in seen-0-0 to seen-0-3.
fourRuns :: [Run]
fourRuns = [freshRun n | n <- [0 .. 3]]

-- | A run of tier 0 of 3 keys, of a number, in the file of that number.
freshRun :: Int -> Run
freshRun n = oneFileRun n (Fresh 0) ("seen-0-" <> show n) 3

-- | The run that a step of a merge of runs 0 to 3 writes: run 4, of tier
-- 1, of 12 keys, in seen-0-4.
mergedRun :: Run
mergedRun = oneFileRun 4 (Fresh 1) "seen-0-4" 12

-- | The manifest of a store at commit 5, of 15 blocks, with 900 bytes of
-- records and 16 of their table, whose seen set holds these runs.
atCommit5 :: [Run] -> StoreManifest
atCommit5 runs = StoreManifest {commit = 5, blocks = 15, recordsEnd = 900, keysEnd = 16, lastBlock = 0, txidsFile = 5, txidsCount = 3, spendersFile = 5, spendersCount = 1, addressesFile = 5, addressesBytes = 120, journalFile = 5, journalBytes = 300, checksums = checksumsOf 5, seen = seenOf runs}

-- | The manifest after a fold of 3 blocks on 'atCommit5', at commit 6,
-- with these bytes of records and of their table, whose seen set holds
-- these runs.
foldedAt6 :: Int -> Int -> [Run] -> StoreManifest
foldedAt6 recordBytes tableBytes runs = StoreManifest {commit = 6, blocks = 18, recordsEnd = recordBytes, keysEnd = tableBytes, lastBlock = 0, txidsFile = 6, txidsCount = 4, spendersFile = 6, spendersCount = 2, addressesFile = 6, addressesBytes = 160, journalFile = 6, journalBytes = 400, checksums = checksumsOf 6, seen = seenOf runs}

-- | Checksums of the four files of a commit, which no test reads.
checksumsOf :: Word64 -> Numbered Checksum
checksumsOf commit = Numbered {txids = Checksum commit, spenders = Checksum (commit + 1), addresses = Checksum (commit + 2), journal = Checksum (commit + 3)}

-- | The small settings with folds of 2 blocks that leave no block in the
-- tip layer.
twoBlockFolds :: WalletSettings 'BtcRegTest
twoBlockFolds = (smallSettings btcRegTest) {keep = 0, foldSize = 2}

-- | Block 0, which pays w0, and block 1, which pays x1 and spends the
-- coin of w0 to x2.
spentW0 :: [Made]
spentW0 = take 2 spentThenTwo

-- | The blocks of 'spentW0', then blocks 2 and 3, which pay x3 and x4.
spentThenTwo :: [Made]
spentThenTwo = madeChain (addressKinds btcRegTest) Map.empty genesisPrev 0 0 [[coinbaseOf 0 0 "w0" 5000000000], [coinbaseOf 1 0 "x1" 5000000000, spendOfW0], [coinbaseOf 2 0 "x3" 5000000000], [coinbaseOf 3 0 "x4" 5000000000]]
  where
    spendOfW0 = spending [OutPoint (txHash (coinbaseOf 0 0 "w0" 5000000000)) 0] [("x2", 4999990000)]

-- | A wallet of some settings in a folder, which watches the chain w, and
-- reads these blocks from height 0 with no fold.
connectedTo :: WalletSettings 'BtcRegTest -> FilePath -> [Made] -> IO (Wallet 'BtcRegTest)
connectedTo settings folder made = do
  let kinds = addressKinds btcRegTest
      source = sourceOf (Map.fromList [(one.hash, one.checked) | one <- made])
  wallet <- openedWallet settings folder [namedChain kinds "w"] quietHooks
  foldM (\w one -> connectBlock quietHooks source w one.checked >>= orFail) wallet made

-- | What a fold tells, and what its folder holds, at its point between
-- its syncs and its commit.
data SyncPoint = SyncPoint
  { -- | the files that it names
    told :: [FilePath],
    -- | the names of the folder then that were not there before the fold
    added :: [FilePath]
  }

-- | A wallet of 'twoBlockFolds' in a folder that reads these blocks,
-- then folds them: what the fold tells and leaves at its point between
-- its syncs and its commit.
syncPointOf :: [Made] -> FilePath -> IO SyncPoint
syncPointOf blocks folder = do
  connected <- connectedTo twoBlockFolds folder blocks
  namesBefore <- Set.fromList <$> listDirectory folder
  noted <- newIORef Nothing
  let point = \case
        StoreAt (Synced names) -> do
          now <- listDirectory folder
          writeIORef noted (Just SyncPoint {told = names, added = filter (`Set.notMember` namesBefore) now})
        _ -> pure ()
  (folded, _) <- foldTip quietHooks {point} (newestHeight connected) connected >>= orFail
  closeWallet folded
  readIORef noted >>= maybe (fail "the fold told no point between its syncs and its commit") pure

-- | What a start finds: the height of its store, and whether the folder
-- holds a manifest.new.
data Started = Started
  { height :: Int,
    newManifest :: Bool
  }

-- | A wallet of 'twoBlockFolds' in a folder that reads blocks 0 to 3,
-- stopped at the point between the syncs and the commit of its second
-- fold, of blocks 2 and 3; then a start.
stoppedAfterSyncs :: FilePath -> IO Started
stoppedAfterSyncs folder = do
  let kinds = addressKinds btcRegTest
  syncs <- newIORef (0 :: Int)
  let point = \case
        StoreAt (Synced _) -> do
          modifyIORef' syncs (+ 1)
          readIORef syncs >>= \n -> when (n == 2) (throwIO Stop)
        _ -> pure ()
  wallet <- openedWallet twoBlockFolds folder [namedChain kinds "w"] quietHooks
  stopped <- try (foldM (stepUnmerged quietHooks {point} noSource) wallet (map (.checked) (take 4 madeBlocks)))
  -- The steps share the store of the wallet opened: closing it closes the
  -- files of every wallet after it
  closeWallet wallet
  either (\Stop -> pure ()) (\_ -> expectationFailure "no stop between the syncs and the commit of the second fold") stopped
  reopened <- openedWallet twoBlockFolds folder [namedChain kinds "w"] quietHooks
  closeWallet reopened
  Started (storeHeight (walletStore reopened)) <$> doesFileExist (folder </> "manifest.new")

-- | What a fold leaves whose run of the seen set is deleted once written,
-- before its syncs: if it fails, whether for a file that does not exist,
-- and the name of that file in the folder; then a start.
data LostRun = LostRun
  { failure :: Maybe (Bool, Maybe FilePath),
    started :: Started
  }

-- | A wallet of 'twoBlockFolds' in a folder that reads blocks 0 and 1,
-- and deletes each run of the seen set once written; then a start.
lostRunAtFold :: FilePath -> IO LostRun
lostRunAtFold folder = do
  let kinds = addressKinds btcRegTest
      point = \case
        StoreAt (SeenAt (FileWritten name)) -> removeFile (folder </> fileNameText name)
        _ -> pure ()
  wallet <- openedWallet twoBlockFolds folder [namedChain kinds "w"] quietHooks
  failed <- try (foldM (stepUnmerged quietHooks {point} noSource) wallet (map (.checked) (take 2 madeBlocks)))
  -- The steps share the store of the wallet opened, as in 'stoppedAfterSyncs'
  closeWallet wallet
  reopened <- openedWallet twoBlockFolds folder [namedChain kinds "w"] quietHooks
  closeWallet reopened
  started <- Started (storeHeight (walletStore reopened)) <$> doesFileExist (folder </> "manifest.new")
  let failure = either (\e -> Just (isDoesNotExistError e, makeRelative folder <$> ioeGetFileName e)) (const Nothing) (failed :: Either IOException (Wallet 'BtcRegTest))
  pure LostRun {failure, started}

-- | What a fold of many runs leaves: the keys of its blocks, those that
-- the seen set of a start finds, and the files of the folder open after
-- the wallet of the fold is closed.
data ManyRuns = ManyRuns
  { asked :: [AddressKey],
    found :: Either String [AddressKey],
    openAfter :: [FilePath],
    -- | the count of runs of the seen set that the manifest names
    runs :: Either String Int
  }

-- | A wallet of 'twoBlockFolds' whose seen set writes a run for each key,
-- which reads block 0, paying x0, and block 1, paying x1 and y0 to y19,
-- and folds them; then a start.
foldOfManyRuns :: FilePath -> IO ManyRuns
foldOfManyRuns folder = do
  let kinds = addressKinds btcRegTest
      settings = twoBlockFolds {seenPolicy = defaultPolicy {foldKeys = 1}}
      payees = ["y" <> show i | i <- [0 .. 19 :: Int]]
      paysPayees = spending [OutPoint (txHash (coinbaseOf 0 0 "x0" 5000000000)) 0] [(payee, 200000000) | payee <- payees]
      made = madeChain kinds Map.empty genesisPrev 0 0 [[coinbaseOf 0 0 "x0" 5000000000], [coinbaseOf 1 0 "x1" 5000000000, paysPayees]]
      asked = map (keyOfName kinds) ("x0" : "x1" : payees)
  wallet <- openedWallet settings folder [namedChain kinds "w"] quietHooks
  folded <- foldM (stepUnmerged quietHooks noSource) wallet (map (.checked) made)
  closeWallet folded
  openAfter <- filesOpenIn folder
  runs <- fmap (\m -> length m.seen.runs) . decodeStoreManifest <$> BS.readFile (storeManifestPath folder)
  reopened <- openedWallet settings folder [namedChain kinds "w"] quietHooks
  found <- seenAmong (walletSeen reopened) asked
  closeWallet reopened
  pure ManyRuns {asked, found, openAfter, runs}

-- | Two ids of transactions: the coinbase of block 0 of Bitcoin, and of
-- block 1.
firstId, secondId :: TxHash
firstId = fromJust (hexToTxHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b")
secondId = fromJust (hexToTxHash "0e3e2357e806b6cdb1f70b54c3a3a17b6714ee1f0e68bebb44a74b1efd512098")

-- | The lines of 180 bytes of a file of blocks.
linesOf :: BS.ByteString -> [BS.ByteString]
linesOf bytes
  | BS.null bytes = []
  | otherwise = BS.take 180 bytes : linesOf (BS.drop 180 bytes)

-- | The whole index of the regtest chain of Bitcoin Core, and a wallet
-- that followed its main chain with a fold at each block: every block
-- is in its store.
withFoldedChain :: ((Regtest 'BtcRegTest, Wallet 'BtcRegTest) -> IO ()) -> IO ()
withFoldedChain action = withRegtestIndex $ \regtest -> withFolderOf [] $ \folder -> do
  rest <- loadRestChain bitcoinRegtest
  let kinds = addressKinds rest.fixture.network
      checked node = either (error . show) id (checkBlock kinds (blockHash node.hash) (rest.blocks Map.! blockHash node.hash) (rest.spent Map.! blockHash node.hash))
      -- Every address of the chain, watched from the start
      settings = (walletSettings rest.fixture.network) {window = WindowSettings {lookahead = 1000, gap = 1000, growth = 1000}, keep = 0, foldSize = 1, journalKeep = Newest 288, cores = 1}
  -- The steps share the store of the wallet opened: closing it closes the
  -- files of every wallet after it
  bracket (openedWallet settings folder [listedChain "all" (map (scriptAs rest.fixture.network) (nodeAddresses rest.chain))] quietHooks) closeWallet $ \wallet -> do
    followed <- foldM (\w node -> stepWallet quietHooks (\_ -> pure (Left "no read again")) w (Connect (checked node))) wallet rest.chain
    action (regtest, followed)
