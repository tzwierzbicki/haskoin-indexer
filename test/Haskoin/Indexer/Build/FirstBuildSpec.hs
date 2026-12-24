{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The whole first build on the regtest folder, into a temporary
-- folder: its index, its temporary files, a build that is stopped at
-- each step and starts again, and the memory that it may use. The bytes
-- of each file of the index are pinned, on the regtest folder and on
-- the one of Bitcoin Cash Node, by their SHA-256.
--
-- The chain has 241 blocks, 530 transactions and 1,343 outputs. Its
-- files have the sizes that the specs of the steps check against
-- @chain.json@: @txids@ 530 × 12 = 6,360 bytes and @addresses@ 4,647.
-- Block 127 is the last block of @blk00000.dat@.
module Haskoin.Indexer.Build.FirstBuildSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (sort)
import Haskoin.Indexer.Build.FirstBuild
import Haskoin.Indexer.Build.Runs
import Haskoin.Indexer.Build.ScanFiles (RecordKind (..), ScanFolders (..), ScanPart (..), kindFolder, txIdsFile)
import Haskoin.Indexer.Build.ScanPlan (Machine (Machine))
import Haskoin.Indexer.Build.SpendersFiles (spendersMarkerFile, unspentFile)
import Haskoin.Indexer.Build.Step (Step (..))
import Haskoin.Indexer.Files.Manifest (manifestPath)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Node.BlocksFolder (SurveyError (..))
import Haskoin.Indexer.Node.ChainMap (MapError (..))
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestIndex (fileDigests, sameBytes, soundSums)
import System.Directory (createDirectory, createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory, removeFile)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  indexSpec
  bytesSpec
  temporarySpec
  stopSpec
  chainSpec
  memorySpec

-- | The manifest of the index of the 241 blocks, as the file holds it.
manifest240 :: ByteString
manifest240 =
  "haskoin-indexer-manifest 1\n\
  \height 240\n\
  \block 612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0\n\
  \transactions 530\n\
  \outputs 1343\n\
  \blocks blocks.dat minted\n\
  \txs txs.dat\n\
  \ids ids.dat\n\
  \spenders spenders.dat 6\n\
  \undo-groups undo-groups.dat 16 37\n\
  \txids-base txids txids.keys 6360 68ae37483947aca9 60608872870ac422\n\
  \addresses-base addresses addresses.keys 4647 23ec76f87f327d75 1bf5612aae2bc726\n\
  \end\n"

indexSpec :: Spec
indexSpec = describe "firstBuild" $ do
  it "writes the manifest of block 240, with its 530 transactions and 1,343 outputs, last" $
    builtIndex id blocksFolder $ \out _ ->
      BS.readFile (manifestPath (out </> "index")) `shouldReturn` manifest240
  it "names in the manifest the checksum of each of the two sorted files and of their tables, as the files are" $
    builtIndex id blocksFolder $ \out _ ->
      soundSums (out </> "index") `shouldReturn` [("txids", True), ("txids.keys", True), ("addresses", True), ("addresses.keys", True)]
  it "writes the files of the index with their sizes" $
    builtIndex id blocksFolder $ \out _ ->
      -- 241 × 180 of blocks.dat, 530 × 8 of txs.dat, 530 × 32 of
      -- ids.dat, 1,343 × 6 of spenders.dat, 530 × 12 of txids, 37 × 8 of
      -- undo-groups.dat, and the tables of first keys. The 289
      -- transactions that are not a coinbase make 37 groups of 16 entries
      -- or fewer: 255 in block 131 make 16, and the 34 others of 33
      -- blocks make 21.
      sizes (out </> "index")
        `shouldReturn` [("addresses", 4647), ("addresses.keys", 36), ("blocks.dat", 43380), ("ids.dat", 16960), ("manifest", 396), ("spenders.dat", 8058), ("txids", 6360), ("txids.keys", 28), ("txs.dat", 4240), ("undo-groups.dat", 296)]
  it "runs steps 2, 3, 5 and 4 in that order, and deletes the spend records after step 3 and txids.dat after step 5" $
    builtIndex id blocksFolder $ \_ events ->
      milestones events `shouldBe` [Done ScanStep True, Done SpendersStep True, Gone SpendRecords, Done TxidsStep True, Gone IdStarts, Done AddressesStep True]
  it "tells each part of each step once, from 1 to the count of the parts that it tells" $
    builtIndex (\settings -> settings {processors = Just 1}) blocksFolder $ \_ events ->
      [(step, done == [1 .. length done] && parts == [length done]) | (step, done, parts) <- progress events]
        `shouldBe` [(ScanStep, True), (SpendersStep, True), (TxidsStep, True), (AddressesStep, True)]
  it "counts a part of step 2 for each of the 5 block files" $
    builtIndex id blocksFolder $ \_ events ->
      [parts | (ScanStep, _, parts) <- progress events] `shouldBe` [[5]]
  it "gives each of the 4 steps the 2 processors of the settings, and no more memory than the build read" $
    builtIndex id blocksFolder $ \_ events ->
      [(cores, bytes <= budget) | MachineRead (Machine _ budget _) <- events, Started _ (Machine cores bytes _) <- events]
        `shouldBe` replicate 4 (2, True)
  it "does nothing when the manifest is there" $
    builtIndex id blocksFolder $ \out _ -> do
      (result, events) <- wholeBuild (buildSettings out) blocksFolder
      (fmap (const ()) result, milestones events) `shouldBe` (Right (), [])
  it "refuses an index of version 2 of the format, which a later indexer built, runs no step over it, and asks to build it again" $
    builtIndex id blocksFolder $ \out _ -> do
      let path = manifestPath (out </> "index")
      manifest <- BS.readFile path
      -- The first line of a manifest of version 2, then the lines of
      -- this one
      BS.writeFile path ("haskoin-indexer-manifest 2" <> BS.drop 26 manifest)
      (result, events) <- wholeBuild (buildSettings out) blocksFolder
      (either describeBuildFailure (const "built") result, milestones events)
        `shouldBe` ("The manifest of the index is refused: the index is in version 2 of the format of its files, and this indexer reads version 1 only. Build the index again.", [])
  it "deletes the files of an index from before the checksums before its scan, keeps the folder of the node and the files that it does not know, and builds the index again" $
    builtIndex id blocksFolder $ \out _ -> do
      let index = out </> "index"
          path = manifestPath index
          others = ["lock", "node/blocks/blk00000.dat", "notes"]
          -- A line of a sorted file: its two names and its size
          withoutChecksums line = if "-base " `BS.isInfixOf` line then BC.unwords (take 4 (BC.words line)) else line
      createDirectoryIfMissing True (index </> "node" </> "blocks")
      forM_ (["addresses-base-212", "addresses-base-212.keys", "txids-recent-224", "txids-recent-224.keys", "fold-journal"] <> others) $ \name ->
        BS.writeFile (index </> name) "x"
      BS.writeFile path . BC.unlines . map withoutChecksums . BC.lines =<< BS.readFile path
      stoppedAt (firstPartOf ScanStep) (buildSettings out) blocksFolder
      atScan <- map fst <$> writtenFiles index
      (result, _) <- wholeBuild (buildSettings out) blocksFolder
      -- The files of step 2 are those of the new scan
      (filter (`notElem` ["ids.dat", "txs.dat", "undo-groups.dat"]) atScan, fmap (const ()) result) `shouldBe` (others, Right ())
      BS.readFile path `shouldReturn` manifest240
  it "refuses a folder that holds the mode file of wallet mode, and writes nothing in it or in the build folder" $
    withFolderOf [] $ \out -> do
      let index = out </> "index"
      createDirectory index
      BS.writeFile (index </> "wallet") "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 56\nlive wallet-1\nend\n"
      (result, events) <- wholeBuild (buildSettings out) blocksFolder
      (either describeBuildFailure (const "built") result, length events)
        `shouldBe` ("The folder " <> index <> " holds a wallet index, and the whole index is never built in it. Give another folder.", 0)
      writtenFiles out `shouldReturn` [("index/wallet", "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 56\nlive wallet-1\nend\n")]
  it "writes the same index into the folder of the index as its build folder" $
    withFolderOf [] $ \out -> do
      (result, _) <- wholeBuild (buildSettings out) {folders = ScanFolders out out} blocksFolder
      fmap (const ()) result `shouldBe` Right ()
      BS.readFile (manifestPath out) `shouldReturn` manifest240
  it "leaves only the files of the index in the folder of the index, when it is the build folder too" $
    withFolderOf [] $ \out -> do
      _ <- wholeBuild (buildSettings out) {folders = ScanFolders out out} blocksFolder
      map fst <$> sizes out `shouldReturn` ["addresses", "addresses.keys", "blocks.dat", "ids.dat", "manifest", "spenders.dat", "txids", "txids.keys", "txs.dat", "undo-groups.dat"]
  where
    sizes folder = mapM (\name -> (name,) . BS.length <$> BS.readFile (folder </> name)) . sort =<< listDirectory folder

-- | The bytes of each file of the index that a whole build writes from
-- the files of each node, to the last block of its chain.
bytesSpec :: Spec
bytesSpec = describe "firstBuild, byte for byte" $ do
  beforeAll (indexDigests bitcoinRegtest) . describe "on the files of Bitcoin Core, to block 240" $
    sameBytes index240Digests
  beforeAll (indexDigests cashRegtest) . describe "on the files of Bitcoin Cash Node, to block 130" $
    sameBytes cashIndex130Digests
  where
    indexDigests fixture = builtIndexAs fixture.network id (blocksFolderOf fixture) (\out _ -> fileDigests (out </> "index"))

-- | The SHA-256 of each file of the index of block 240 of the regtest
-- folder, as the indexer of commit e3365d9 wrote it. Its builds wrote the
-- same bytes with 1 to 24 processors, with 8 MiB to 2 GiB of memory or
-- what the machine had, and with the temporary folder in memory or on a
-- drive. 'sameBytes' says when these digests change, and how to take
-- them again. The manifest changed since, when it got the checksums of
-- the sorted files: its digest is the one of the text that a program in
-- Python writes from chain.json, without the code of the indexer. The
-- address file changed when its amounts got the index of each output
-- (2026-12-24): its digest is the one of the file that
-- @test\/data\/regtest\/address_file.py@ writes.
index240Digests :: [(FilePath, String)]
index240Digests =
  [ ("addresses", "239a41210c85a12d37c05780509c55385ee2d2e0cddfd8b8b873823fd94df0e7"),
    ("addresses.keys", "7e626e18895cdb3a4d4a3e4314f89b330c0a6e9f9a2d1437ea783e305014798c"),
    ("blocks.dat", "3b19b25f939ac3a2348e6765e75fb33a04485fd5c5b3d3f7ff49066a9577301a"),
    ("ids.dat", "aea2a83025c57b4b039eed5f966955e0fc06884d22ffc355a7cb737b3ef7c155"),
    ("manifest", "ea5dab578dc688ea37b0aaf94ca5aafc9807cdf09784c32ee60948b05d4e73cd"),
    ("spenders.dat", "e337bfe189d06184bcc4bdfb7ce45baf5ca1a578cb1fb18c2622311b121837ee"),
    ("txids", "1dfb192a8ce531d4e65967a5c2e83de5fd1de175fcefcd05fd2fee4947f55e24"),
    ("txids.keys", "508dea597fcba27f6d25c0f5cfb76d99bbe49d10a3b7d28953b3362bc92a7c01"),
    ("txs.dat", "395c57daa264e3904207ed75099878dc93768b594acd1f871212e96fba936919"),
    ("undo-groups.dat", "17463bb692bb15f8055f555abe260703327eff34877b720c1adde1faf4540010")
  ]

-- | The same for the index of block 130 of the folder of Bitcoin Cash
-- Node, @test\/data\/bch-regtest@, its whole chain of 131 blocks.
cashIndex130Digests :: [(FilePath, String)]
cashIndex130Digests =
  [ ("addresses", "31bc2a32aa0454ffe029f2b4a7147f54f0dcc40b415fe8ccfdf73025c786fa25"),
    ("addresses.keys", "08d59b3390632998bd48a8904b8b6b5e40c8d1a9fbf8003f56e340028bc52f6b"),
    ("blocks.dat", "323fefc3538dfcdcd3c366a749ab1cb378d5b26c7311b872ddadb549905b0d17"),
    ("ids.dat", "5aa4e59cead9955cd7f0c500bb438a7d0bd2bff35ca2fb09f20141f45ce261bf"),
    ("manifest", "5f410d9b6f390f0f7738fe4a57c8d7561b38478fc04e04c422f4d09939cf7075"),
    ("spenders.dat", "a2d672103c8b6ff4131f1cf7cf061d71c527cc4062899e809ac462297af96f64"),
    ("txids", "71bdc125de2b62222b5f12b7953ae63b9b6e6cdc099b4e7c22563348f3b098ac"),
    ("txids.keys", "669f778b7eeffaa83d0ccfb9b7188b5a1a4c9b88c8b981fcf9020a42b0ae8f9d"),
    ("txs.dat", "c8681115ef35bee29e5d739a06013b6f71c262eac41d50564161870950187810"),
    ("undo-groups.dat", "5b96740e202ff77853c753d37bfe5e51ced0263c9adf7c2804b6565b49299ae0")
  ]

-- | The memory that a build may use, from its setting.
memorySpec :: Spec
memorySpec = describe "the memory of firstBuild" $ do
  it "is enough at 256 MiB for the index of block 240, in a process that held 320 MiB of other memory before the build" $
    -- What the process held before the build is not the build's: a test
    -- process holds what the specs before it left
    holding (320 * mebibyte) . builtIndex (\settings -> settings {memory = Just (256 * mebibyte)}) blocksFolder $ \out _ ->
      BS.readFile (manifestPath (out </> "index")) `shouldReturn` manifest240
  it "is enough at 256 MiB for step 4, when the process grew by 320 MiB before it, as by what the steps before left" $
    -- Step 4 needs a few kilobytes here, and the build has them
    withFolderOf [] $ \out ->
      fmap (const ()) <$> grownAt (releaseOf IdStarts) (320 * mebibyte) (buildSettings out) {memory = Just (256 * mebibyte)} blocksFolder
        `shouldReturn` Right ()
  it "stops the build before any step when the setting is no more than what the map took: a setting of no memory" $
    withFolderOf [] $ \out -> do
      (result, events) <- wholeBuild (buildSettings out) {memory = Just 0} blocksFolder
      (either settingTaken (const Nothing) result, [step | Started step _ <- events]) `shouldBe` (Just 0, [])
  it "says what the build may use and what its map took, when the map leaves nothing to the steps" $
    -- 400 MiB and 530 MiB
    describeBuildFailure (MemoryTaken 419430400 555745280)
      `shouldBe` "The build may use 419430400 bytes of memory, and the map of the node's files took 555745280 bytes of them, which leaves nothing to the steps. Give the build more memory."
  it "says that block files without the first block are those of a pruned node or of another network" $
    describeBuildFailure (SurveyFailed (Unmapped NoFirstBlock))
      `shouldBe` "The node's block files do not hold the first block of the network: the node is pruned, or the files are those of another network. The indexer needs every block, from the first."
  describe "stepMemory" $ do
    it "gives a step the budget less what the process grew by since the build read the machine" $
      -- 5,000 − 1,200
      stepMemory 5000 1200 0 `shouldBe` 3800
    it "gives a step the whole budget when the process gave memory back since" $
      stepMemory 5000 (-300) 0 `shouldBe` 5000
    it "gives a step no less than it needs at least, when the budget holds that" $
      -- 5,000 − 4,500 = 500 is less than 1,000
      stepMemory 5000 4500 1000 `shouldBe` 1000
    it "gives a step that needs more than the budget the whole budget" $
      stepMemory 5000 4500 6000 `shouldBe` 5000
    it "gives no memory to a step that needs none at least, when the process grew by more than the budget" $
      stepMemory 5000 6000 0 `shouldBe` 0
  where
    mebibyte = 1024 * 1024
    settingTaken = \case
      MemoryTaken setting _ -> Just setting
      _ -> Nothing

temporarySpec :: Spec
temporarySpec = describe "the temporary files of firstBuild" $ do
  it "are all deleted, with the build folder, when the index is complete" $
    builtIndex id blocksFolder $ \out _ ->
      doesDirectoryExist (out </> "build") `shouldReturn` False
  it "are all kept when the settings say so" $
    builtIndex (\settings -> settings {temporaryFiles = KeepTemporaryFiles}) blocksFolder $ \out _ -> do
      let folders = foldersIn out
      (,) <$> mapM (doesDirectoryExist . kindFolder folders) [Spends, Fundings, Histories] <*> mapM doesFileExist [txIdsFile folders, unspentFile folders]
        `shouldReturn` ([True, True, True], [True, True])
  it "are not deleted when kept: the build tells no part as deleted" $
    builtIndex (\settings -> settings {temporaryFiles = KeepTemporaryFiles}) blocksFolder $ \_ events ->
      [milestone | milestone@(Gone _) <- milestones events] `shouldBe` []
  it "that a complete build kept are deleted by a later run that is told to delete them, which does nothing else" $
    builtIndex (\settings -> settings {temporaryFiles = KeepTemporaryFiles}) blocksFolder $ \out _ -> do
      (_, events) <- wholeBuild (buildSettings out) blocksFolder
      milestones events `shouldBe` []
      doesDirectoryExist (out </> "build") `shouldReturn` False

-- | Where a build can stop: at the start of each step, inside it, at its
-- end, and after a part of the files of step 2 is deleted.
stopSpec :: Spec
stopSpec = describe "a firstBuild that stops and starts again" $ do
  it "runs again only the steps after the last that was complete, and the step that stopped" $
    forM_ stops $ \(name, matches, again) ->
      withFolderOf [] $ \out -> do
        stoppedAt matches (buildSettings out) blocksFolder
        (_, events) <- wholeBuild (buildSettings out) blocksFolder
        (name, worked events) `shouldBe` (name, again)
  it "ends with the same index as a build that did not stop, wherever it stopped" $
    builtIndex id blocksFolder $ \reference _ -> do
      expected <- mapM (\name -> BS.readFile (reference </> "index" </> name)) indexNames
      forM_ stops $ \(name, matches, _) ->
        withFolderOf [] $ \out -> do
          stoppedAt matches (buildSettings out) blocksFolder
          _ <- wholeBuild (buildSettings out) blocksFolder
          files <- mapM (\file -> BS.readFile (out </> "index" </> file)) indexNames
          (name, files == expected) `shouldBe` (name, True)
  it "scans again, and builds everything again, when a step that is not complete needs the spend records that the build deleted" $
    withFolderOf [] $ \out -> do
      stoppedAt (releaseOf SpendRecords) (buildSettings out) blocksFolder
      -- A new version of step 3 has a marker of another version
      removeFile (spendersMarkerFile (foldersIn out))
      (result, events) <- wholeBuild (buildSettings out) blocksFolder
      fmap (const ()) result `shouldBe` Right ()
      milestones events
        `shouldBe` [Done ScanStep False, Again (InputGone SpendersStep SpendRecords), Done ScanStep True, Done SpendersStep True, Gone SpendRecords, Done TxidsStep True, Gone IdStarts, Done AddressesStep True]
  where
    stops :: [(String, Event -> Bool, [Step])]
    stops =
      [ ("at the start of step 2", startOf ScanStep, [ScanStep, SpendersStep, TxidsStep, AddressesStep]),
        ("inside step 2", firstPartOf ScanStep, [ScanStep, SpendersStep, TxidsStep, AddressesStep]),
        ("at the end of step 2", endOf ScanStep, [SpendersStep, TxidsStep, AddressesStep]),
        ("inside step 3", firstPartOf SpendersStep, [SpendersStep, TxidsStep, AddressesStep]),
        ("at the end of step 3", endOf SpendersStep, [TxidsStep, AddressesStep]),
        ("after the spend records are deleted", releaseOf SpendRecords, [TxidsStep, AddressesStep]),
        ("inside step 5", firstPartOf TxidsStep, [TxidsStep, AddressesStep]),
        ("at the end of step 5", endOf TxidsStep, [AddressesStep]),
        ("after txids.dat is deleted", releaseOf IdStarts, [AddressesStep]),
        ("inside step 4", firstPartOf AddressesStep, [AddressesStep]),
        ("at the end of step 4", endOf AddressesStep, [])
      ]
    indexNames = ["addresses", "addresses.keys", "blocks.dat", "ids.dat", "manifest", "spenders.dat", "txids", "txids.keys", "txs.dat", "undo-groups.dat"]

-- | The chain that a build keeps when it starts again.
chainSpec :: Spec
chainSpec = describe "the chain of a firstBuild that starts again" $ do
  it "is the chain of the first start when the node has more blocks since, even after a stop inside step 2" $
    forM_ [firstPartOf ScanStep, endOf ScanStep, endOf SpendersStep] $ \matches ->
      withFolderOf [] $ \out -> do
        -- The first start sees block 127 as the best block of the node
        stoppedAt matches (buildSettings out) {bestBlock = Just block127} blocksFolder
        _ <- wholeBuild (buildSettings out) blocksFolder
        BS.take 37 <$> BS.readFile (manifestPath (out </> "index")) `shouldReturn` "haskoin-indexer-manifest 1\nheight 127"
  it "leaves out the last blocks of the chain of the node when it starts: 100 below block 240 is block 140" $
    builtIndex (\settings -> settings {unsettledBlocks = 100}) blocksFolder $ \out _ ->
      BS.take 37 <$> BS.readFile (manifestPath (out </> "index")) `shouldReturn` "haskoin-indexer-manifest 1\nheight 140"
  it "is the chain of now, and every step runs again, when the node's files do not hold the chain of the marker of step 2" $
    withFolderOf ["xor.dat", "blk00000.dat", "rev00000.dat"] $ \short ->
      withFolderOf [] $ \out -> do
        stoppedAt (endOf ScanStep) (buildSettings out) blocksFolder
        (_, events) <- wholeBuild (buildSettings out) short
        take 2 (milestones events) `shouldBe` [Again ChainLeft, Done ScanStep True]
  it "is the same chain, scanned again, when the node's files hold its blocks at other places, as after a reindex" $
    withFolderOf regtestFiles $ \copy ->
      withFolderOf [] $ \out -> do
        stoppedAt (endOf SpendersStep) (buildSettings out) copy
        reindexed copy
        (result, events) <- wholeBuild (buildSettings out) copy
        (milestones events, fmap (const ()) result)
          `shouldBe` ([Again BlocksMoved, Done ScanStep True, Done SpendersStep True, Gone SpendRecords, Done TxidsStep True, Gone IdStarts, Done AddressesStep True], Right ())
  where
    block127 = blockHash "649d7a86f77a1b73a21e530901d1d8efe9ec64bc65bab28a5263069222f7cda1"
