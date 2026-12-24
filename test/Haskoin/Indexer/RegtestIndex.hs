{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The index of the regtest chain, for the specs that read an index:
-- made by the whole first build and opened on the regtest folder; a copy
-- of it with a change, for a spec of a defect; an index whose reads are
-- noted, for a spec of the cost of a question; the settings of a
-- build that settles fewer blocks and of a follower that folds often,
-- for the specs of the follower; and the digests of the files of an
-- index, which the specs pin, so that a change of the code that changes
-- a byte of the index fails a test.
module Haskoin.Indexer.RegtestIndex
  ( Regtest (..),
    withRegtestIndex,
    withCashRegtestIndex,
    withIndexAt,
    withChangedCopy,
    withIndexCopy,
    withColdCopy,
    takeFromMemory,
    Reads (..),
    countedIndex,
    settledAt,
    followerSettings,
    flatFiles,
    fileDigests,
    sameBytes,
    soundSums,
  )
where

import Control.Exception (bracket, try)
import Control.Monad (forM, forM_)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.ByteString qualified as BS
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Haskoin.Indexer.Build.FirstBuild qualified as FirstBuild
import Haskoin.Indexer.Build.Runs (builtIndexAs, writtenFiles)
import Haskoin.Indexer.Cold (ColdReads (..))
import Haskoin.Indexer.CountedFile (countedReads)
import Haskoin.Indexer.Files.Manifest (checksums, decodeManifest, fileNameText, manifestPath, sortedFiles)
import Haskoin.Indexer.Follow (FollowSettings (..), followSettings)
import Haskoin.Indexer.Layers (Layers, settledLayers)
import Haskoin.Indexer.Node.BlockFiles (Place)
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock, bitcoinRegtest, blocksFolder, blocksFolderOf, cashRegtest, loadChainFrom, regtestFiles, withFolderOf)
import Haskoin.Indexer.Settled.Index
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (KnownChain, Net (..))
import Sediment.CacheFirst (fromMemory)
import Sediment.Checksum (checksumFile)
import Sediment.File (File (..))
import System.Directory (copyFile, createDirectory, listDirectory, removeDirectoryRecursive)
import System.FilePath ((</>))
import System.Posix.Fcntl (Advice (AdviceDontNeed), fileAdvise)
import System.Posix.IO (OpenMode (ReadWrite), closeFd, defaultFileFlags, openFd)
import System.Posix.Temp (mkdtemp)
import System.Posix.Unistd (fileSynchronise)
import Test.Hspec (SpecWith, it, pendingWith, shouldBe)

-- | The index of the regtest chain, open, with what a spec compares it
-- with.
data Regtest (n :: Net) = Regtest
  { -- | the folder of the build, which holds the index in @index@
    folder :: FilePath,
    index :: Index n,
    -- | the index, with no block above its last settled block
    layers :: Layers n,
    -- | the main chain as the node describes it
    chain :: [NodeBlock]
  }

-- | Builds the index of the 241 blocks of the regtest folder into a new
-- temporary folder, opens it on the regtest folder, and runs an action
-- with it. For 'Test.Hspec.aroundAll': the build runs once for the specs
-- that share it.
withRegtestIndex :: (Regtest 'BtcRegTest -> IO a) -> IO a
withRegtestIndex = withIndexOf bitcoinRegtest

-- | 'withRegtestIndex' on the data of Bitcoin Cash Node: the 131 blocks
-- of its chain, all settled.
withCashRegtestIndex :: (Regtest 'BchRegTest -> IO a) -> IO a
withCashRegtestIndex = withIndexOf cashRegtest

-- | 'withRegtestIndex' on the data of the node of a fixture.
withIndexOf :: (KnownChain n) => Fixture n -> (Regtest n -> IO a) -> IO a
withIndexOf fixture = withBuiltIndex fixture id

-- | The index of the chain of a fixture whose last settled block is at a
-- height, with no block above it in its layers: the whole index as it
-- was when the node's best block was at that height.
withIndexAt :: (KnownChain n) => Fixture n -> Int -> (Regtest n -> IO a) -> IO a
withIndexAt fixture height action = do
  chain <- loadChainFrom fixture
  withBuiltIndex fixture (\settings -> settings {FirstBuild.unsettledBlocks = length chain - 1 - height}) action

-- | 'withIndexOf' with the settings of the build changed.
withBuiltIndex ::
  (KnownChain n) =>
  Fixture n ->
  (FirstBuild.Settings -> FirstBuild.Settings) ->
  (Regtest n -> IO a) ->
  IO a
withBuiltIndex fixture changed action =
  builtIndexAs fixture.network changed (blocksFolderOf fixture) $ \out _ -> do
    node <- openBlocksFolder fixture.network (blocksFolderOf fixture)
    chain <- loadChainFrom fixture
    withIndex (settingsFor (out </> "index")) node (\index -> action Regtest {folder = out, index, layers = settledLayers index, chain}) >>= either (fail . describeOpenFailure) pure

-- | Opens a copy of the index of a build on a copy of the regtest folder,
-- after a change to each copy, and runs an action with it: what the
-- action gives, or why the copy does not open. Each change gets the
-- folder of its copy.
withChangedCopy ::
  FilePath ->
  (FilePath -> IO ()) ->
  (FilePath -> IO ()) ->
  (Index 'BtcRegTest -> IO a) ->
  IO (Either OpenFailure a)
withChangedCopy out changeIndex changeNode action =
  withFolderOf regtestFiles $ \nodeCopy ->
    withIndexCopy out $ \indexCopy -> do
      changeIndex indexCopy
      changeNode nodeCopy
      node <- openBlocksFolder btcRegTest nodeCopy
      withIndex (settingsFor indexCopy) node action

-- | Runs an action on a new folder that holds a copy of the index of a
-- build, then removes it.
withIndexCopy :: FilePath -> (FilePath -> IO a) -> IO a
withIndexCopy out action =
  withFolderOf [] $ \indexCopy -> do
    names <- listDirectory (out </> "index")
    forM_ names (\name -> copyFile (out </> "index" </> name) (indexCopy </> name))
    action indexCopy

-- | Takes the bytes of a file out of the memory of the system, which may
-- keep them all the same.
takeFromMemory :: FilePath -> IO ()
takeFromMemory file =
  -- Only bytes that the drive has leave the memory
  bracket (openFd file ReadWrite defaultFileFlags) closeFd (\fd -> fileSynchronise fd >> fileAdvise fd 0 0 AdviceDontNeed)

-- | 'withChangedCopy' on a drive, for a spec of files that are not in
-- memory: the action also gets what takes every file of the two copies out
-- of the memory of the system. In a system that keeps them there, as one
-- whose @\/var\/tmp@ is itself in memory, the spec is pending.
withColdCopy ::
  FilePath ->
  (FilePath -> IO ()) ->
  (FilePath -> IO ()) ->
  (IO () -> Index 'BtcRegTest -> IO ()) ->
  IO ()
withColdCopy out changeIndex changeNode action =
  bracket (mkdtemp "/var/tmp/haskoin-indexer-cold") removeDirectoryRecursive $ \folder -> do
    let copies = [(folder </> "index", out </> "index"), (folder </> "node", blocksFolder)]
    forM_ copies $ \(to, from) -> do
      createDirectory to
      listDirectory from >>= mapM_ (\name -> copyFile (from </> name) (to </> name))
    changeIndex (folder </> "index")
    changeNode (folder </> "node")
    files <- concat <$> mapM (\(to, _) -> map (to </>) <$> listDirectory to) copies
    let forget = mapM_ takeFromMemory files
    node <- openBlocksFolder btcRegTest (folder </> "node")
    opened <- withIndex (settingsFor (folder </> "index")) node $ \index -> do
      forget
      try (fromMemory (index.ids.range 0 32)) >>= \case
        Left (ColdReads _) -> action forget index
        Right _ -> pendingWith "the system keeps the files of /var/tmp in memory"
    either (fail . describeOpenFailure) pure opened

-- | The reads of an index so far, by file: the offset and the count of
-- bytes of each read of a file of the index, and the place of each read
-- of the node's files. Reads that run at once are noted in any order.
data Reads = Reads
  { txs :: [(Int, Int)],
    -- | the reads of the table of ids
    ids :: [(Int, Int)],
    spenders :: [(Int, Int)],
    txids :: [(Int, Int)],
    addresses :: [(Int, Int)],
    undoGroups :: [(Int, Int)],
    blocks :: [Place],
    -- | the reads of whole undo records
    undo :: [Place],
    -- | the reads of groups of undo entries
    undoParts :: [Place]
  }
  deriving (Eq, Show)

-- | An index that reads another and notes each of its reads of its base
-- files, and the action that gives them. It looks up through its files
-- alone ('Haskoin.Indexer.Settled.Index.Direct'), where a read is noted.
countedIndex :: Index n -> IO (Index n, IO Reads)
countedIndex index = do
  (txs, txsReads) <- countedReads index.txs
  (ids, idsReads) <- countedReads index.ids
  (spenders, spendersReads) <- countedReads index.spenders
  (txidFile, txidReads) <- countedReads index.txids.base.file
  (addressFile, addressReads) <- countedReads index.addresses.base.file
  (undoGroups, groupReads) <- countedReads index.undoGroups
  (block, blockReads) <- counted index.node.block
  (undo, undoReads) <- counted index.node.undo
  (undoPart, partReads) <- counted index.node.undoPart
  let noted = Reads <$> txsReads <*> idsReads <*> spendersReads <*> txidReads <*> addressReads <*> groupReads <*> blockReads <*> undoReads <*> partReads
  pure
    ( Index
        { network = index.network,
          manifest = index.manifest,
          blocks = index.blocks,
          txs,
          ids,
          spenders,
          undoGroups,
          firstGroups = index.firstGroups,
          txids = SortedPair {base = Sorted {keys = index.txids.base.keys, file = txidFile}, recent = index.txids.recent},
          addresses = SortedPair {base = Sorted {keys = index.addresses.base.keys, file = addressFile}, recent = index.addresses.recent},
          direct = Nothing,
          node = NodeReads {block, undo, undoPart},
          readsAtOnce = index.readsAtOnce
        },
      noted
    )
  where
    counted readAt = do
      asked <- newIORef []
      let noted place = atomicModifyIORef' asked (\places -> (place : places, ())) >> readAt place
      pure (noted, reverse <$> readIORef asked)

-- | The settings of a first build of the regtest chain whose last
-- settled block is at a height, below 240: the blocks above it are the
-- unsettled ones.
settledAt :: Int -> FirstBuild.Settings -> FirstBuild.Settings
settledAt height settings = settings {FirstBuild.unsettledBlocks = 240 - height}

-- | The settings of a follower of the index in a folder: a tip layer of
-- 10 blocks and folds of 12, so that the 40 blocks above 200 fold twice.
followerSettings :: FilePath -> FollowSettings
followerSettings folder = (followSettings (settingsFor folder)) {keep = 10, foldSize = 12}

-- | The flat files of an index, which a fold appends to and a first
-- build writes whole: a spec of the follower compares them, byte for
-- byte, with those of a first build.
flatFiles :: [FilePath]
flatFiles = ["blocks.dat", "txs.dat", "ids.dat", "spenders.dat", "undo-groups.dat"]

-- | The files of the index in a folder that its manifest names with a
-- checksum, in the order of the manifest, each with whether it is the
-- checksum of the file.
soundSums :: FilePath -> IO [(FilePath, Bool)]
soundSums folder = do
  manifest <- either fail pure . decodeManifest =<< BS.readFile (manifestPath folder)
  forM (concatMap checksums (sortedFiles manifest)) $ \(name, checksum) ->
    (fileNameText name,) . (== checksum) <$> checksumFile (folder </> fileNameText name)

-- | The SHA-256 of each file under a folder, as hex, by its path from
-- the folder. It is the SHA-256 of @crypton@, and not the kernel of the
-- indexer, which is code under test.
fileDigests :: FilePath -> IO [(FilePath, String)]
fileDigests folder = map (fmap (show . hashWith SHA256)) <$> writtenFiles folder

-- | A test for each file of a list and its SHA-256, as hex, that the
-- digests of a folder ('fileDigests') give the file this SHA-256: the
-- guard that a change of the code keeps the bytes of the index.
--
-- The list holds the digests of the files that the indexer wrote at one
-- commit. They change only with a change of the format of a file that
-- was decided on purpose. Then the name of each test that fails names
-- its file, and its message gives the new SHA-256 after \"but got\": put
-- it in the list, and say in the commit which files changed and why.
-- Any other failure is a change of the bytes of the index that nobody
-- asked for.
sameBytes :: [(FilePath, String)] -> SpecWith [(FilePath, String)]
sameBytes pinned =
  forM_ pinned $ \(name, digest) ->
    it (name <> " has the same bytes as before") $ \digests ->
      lookup name digests `shouldBe` Just digest
