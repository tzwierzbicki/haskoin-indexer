{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Build.FirstBuild
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The first build as one thing: from the node's files to a complete
-- index with its manifest.
--
-- == What it does
--
-- 'firstBuild' maps the chain, reads what the machine gives the build
-- ("Haskoin.Indexer.Build.Machine"), then runs step 2, the scan, step 3,
-- the spenders, step 5, the file of transaction ids, and step 4, the
-- address file, with one budget of memory and one count of processors
-- for all of them: a step gets the budget less what the process holds
-- beyond what it held when the budget was read, which a step before it
-- can leave. It writes the manifest of the index last, then
-- deletes the build folder. It tells its caller what happens through
-- typed t'Event's, and has no text of its own: the caller shows them.
--
-- Step 3 runs before step 5 because the build needs less room on the
-- drive so. Both read @txids.dat@ of step 2, step 3 also reads the spend
-- records, and step 4 needs both of them.
--
-- == The room on the drive
--
-- The temporary files of step 2 are 246 GB on mainnet. The build
-- deletes each part as soon as the steps that read it are complete: the
-- spend records (72 GB) when step 3 is, and @txids.dat@ (12 GB) when
-- steps 3 and 5 are ("Haskoin.Indexer.Build.Scan.releaseParts"). The
-- funding records and the history records (162 GB), the bits of the
-- unspent outputs and the markers go with the build folder when the
-- manifest is on the drive. The most room is at the end of step 3:
-- every temporary file of step 2, the bits, and the first 28 GB of the
-- index, 274 GB. 'KeepTemporaryFiles' deletes nothing, for measures.
--
-- == A build that stops
--
-- Each step writes a marker last, and a run of a step that finds its
-- marker for the chain of the build does nothing
-- ("Haskoin.Indexer.Build.Step"). So a build that stops, at any point,
-- and starts again, goes on with the first step that is not complete.
-- What a start finds, and what it does:
--
-- * a manifest: nothing, but the temporary files that are left when
--   the settings say to delete them. A build that stopped between the
--   manifest and the removal of the build folder leaves them.
-- * a marker of step 2 whose chain is in the node's files: the chain of
--   that marker, and the first step that has no marker for its tip.
-- * no marker of step 2, and the tip that a start before wrote
--   ('tipFile'): step 2 again, from nothing, on the chain that ends with
--   that tip. A stop inside step 2 leaves this, and the next start keeps
--   the chain of the first.
-- * nothing: the chain of the node of now, less its last
--   'Haskoin.Indexer.Build.Tip.unsettled' blocks, whose tip is written
--   first.
--
-- Three cases make step 2 run again, and with it each step after it.
-- A t'Rescan' says which:
--
-- * the node's files do not hold the chain of the marker any more: the
--   build starts again on the chain of now;
-- * they hold it, with blocks or undo records at other places, as after
--   a reindex: the build starts again on the same chain;
-- * a step that is not complete needs a part of the files of step 2
--   that the build deleted, as when a new version of the indexer has
--   another version of its marker: the build starts again on the same
--   chain.
--
-- A marker of another version is no marker: a new version of a step
-- makes that step and each step after it run again.
module Haskoin.Indexer.Build.FirstBuild
  ( -- * The settings
    Settings (..),
    TemporaryFiles (..),
    settingsFor,

    -- * The build
    firstBuild,

    -- * What it tells
    Event (..),
    Outcome (..),
    Rescan (..),

    -- * A build that stops
    BuildFailure (..),
    describeBuildFailure,

    -- * The chain of a run
    chooseChain,
    tipFile,

    -- * The manifest
    manifestOf,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (IOException, try)
import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT, runExceptT, throwE)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.Serialize (decode, encode)
import Data.Vector.Unboxed qualified as VU
import Foreign.Storable (sizeOf)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Build.Addresses qualified as Addresses
import Haskoin.Indexer.Build.AddressesFiles (AddressesMarker (..), addressKeysFile, addressesFile)
import Haskoin.Indexer.Build.Drive (readDecoded, removeIfThere, sizesDiffer, timed, writeDurably)
import Haskoin.Indexer.Build.Machine (readMachine, residentBytes)
import Haskoin.Indexer.Build.Scan qualified as Scan
import Haskoin.Indexer.Build.ScanFiles (Marker (..), ScanFolders (..), ScanPart (..), readMarker, txsFile)
import Haskoin.Indexer.Build.ScanPlan (Machine (..))
import Haskoin.Indexer.Build.Spenders qualified as Spenders
import Haskoin.Indexer.Build.SpendersFiles (SpendersMarker (..), blocksFile, spendersFile)
import Haskoin.Indexer.Build.Step (Step (..), startOver, stepFolder)
import Haskoin.Indexer.Build.Step qualified as Step
import Haskoin.Indexer.Build.Tip (ChainGone (..), markedChain, settledChain, unsettled)
import Haskoin.Indexer.Build.Txids qualified as Txids
import Haskoin.Indexer.Build.TxidsFiles (TxidsMarker (..), txidKeysFile, txidsFile)
import Haskoin.Indexer.Build.TxidsPlan (Plan (..), planTxids)
import Haskoin.Indexer.Files.Blocks (entrySize)
import Haskoin.Indexer.Files.Manifest (Manifest (..), SortedFile (..), SortedFiles (..), decodeManifest, encodeManifest, fileName, manifestPath)
import Haskoin.Indexer.Files.Txids (txidSize)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder, Survey (..), SurveyError, surveyFolder)
import Haskoin.Indexer.Node.ChainMap (BlockTree, ChainBlock (..), ChainMap, LinkedBlock (..), MapError, Pairing (..), chainTip, chainTo)
import Haskoin.Indexer.Scan.BuildRecord (TxPlace)
import Haskoin.Indexer.Scan.Plan (filesOfChain)
import System.Directory (createDirectoryIfMissing, removeDirectory, removePathForcibly)
import System.FilePath (equalFilePath, takeFileName, (</>))

-- | What a first build is given besides the node's files.
data Settings = Settings
  { -- | the folder of the index, and the folder of the temporary files,
    -- which can be the same
    folders :: !ScanFolders,
    -- | the processors that the steps may use, instead of those of the
    -- runtime
    processors :: !(Maybe Int),
    -- | The memory, in bytes, that the whole process may use, instead of
    -- half of what the system has available: see
    -- "Haskoin.Indexer.Build.Machine".
    memory :: !(Maybe Int),
    -- | what becomes of the temporary files
    temporaryFiles :: !TemporaryFiles,
    -- | The blocks at the top of the chain of the node that a build that
    -- starts leaves out. A build that goes on keeps its chain.
    unsettledBlocks :: !Int,
    -- | The best block of the node, when the node says. Without it, a
    -- build that starts takes the best chain of the node's files.
    bestBlock :: !(Maybe BlockHash)
  }
  deriving (Eq, Show)

-- | What the build does with the temporary files of its steps.
data TemporaryFiles
  = -- | Deletes each as soon as no step needs it, and the build folder
    -- at the end: what the indexer does.
    DeleteTemporaryFiles
  | -- | Deletes none: for a measure, or a look at them after a build.
    KeepTemporaryFiles
  deriving (Eq, Show)

-- | The settings of the indexer for these folders: everything from the
-- machine, the temporary files deleted, and the settled blocks of the
-- best chain of the node's files.
settingsFor :: ScanFolders -> Settings
settingsFor folders =
  Settings
    { folders,
      processors = Nothing,
      memory = Nothing,
      temporaryFiles = DeleteTemporaryFiles,
      unsettledBlocks = unsettled,
      bestBlock = Nothing
    }

-- | What the build tells its caller, in the order in which it happens.
data Event
  = -- | The map of the node's files is done: the survey, the chain of
    -- the build, and the seconds of the map.
    Mapped !Survey !ChainMap !Double
  | -- | what the steps may use, for the whole build
    MachineRead !Machine
  | -- | Step 2 runs again, and each step after it: why.
    ScanAgain !Rescan
  | -- | A step starts, or finds its marker, with what it may use: the
    -- machine of the build, with its memory less what the process holds
    -- beyond what it held when the machine was read.
    Started !Step !Machine
  | -- | A step did one more of its parts, of this many: the block files
    -- for step 2, the ranges of heights for step 3, the buckets for
    -- steps 5 and 4.
    Progress !Step !Int !Int
  | -- | A step is complete, after this many seconds: what it left, and
    -- its cost when it did not find its files complete.
    Complete !Step !Double !Outcome
  | -- | the build deleted this part of the files of step 2
    Released !ScanPart
  | -- | The index is complete, after this many seconds of this run: its
    -- manifest.
    Finished !Manifest !Double

-- | What a step left.
data Outcome
  = ScanDone !Scan.Scanned
  | SpendersDone !Spenders.Spent
  | TxidsDone !Txids.Written
  | AddressesDone !Addresses.Written
  deriving (Eq, Show)

-- | Why step 2 runs again: see the head of the module.
data Rescan
  = -- | the node's files do not hold the chain of the marker of step 2
    ChainLeft
  | -- | the node's files hold the chain at other places
    BlocksMoved
  | -- | this step needs this part, which the build deleted
    InputGone !Step !ScanPart
  deriving (Eq, Show)

-- | Why a first build stopped.
data BuildFailure
  = -- | the node's files could not be mapped
    SurveyFailed !SurveyError
  | -- | the node's files have no chain to build
    NoChain !MapError
  | ScanFailed !Scan.ScanFailure
  | SpendersFailed !Spenders.SpendersFailure
  | TxidsFailed !Txids.TxidsFailure
  | AddressesFailed !Addresses.AddressesFailure
  | -- | The files of the index are not what the markers of the steps
    -- say: the text says what differs.
    IndexDiffers !String
  deriving (Eq, Show)

-- | A failure as a message for the user of the indexer: the message of
-- the step that stopped.
describeBuildFailure :: BuildFailure -> String
describeBuildFailure = \case
  SurveyFailed failure -> show failure
  NoChain failure -> show failure
  ScanFailed failure -> Scan.describeFailure failure
  SpendersFailed failure -> Spenders.describeSpendersFailure failure
  TxidsFailed failure -> Txids.describeTxidsFailure failure
  AddressesFailed failure -> Addresses.describeAddressesFailure failure
  IndexDiffers what -> "The files of the index are not what the steps of the build left: " <> what

-- | The file of the build folder that names the tip of the chain of a
-- build that has no marker of step 2 yet: the 32 bytes of its hash.
tipFile :: ScanFolders -> FilePath
tipFile folders = folders.build </> "tip"

-- | The first build: see the head of the module. The action is called
-- with each t'Event', by one thread at a time.
firstBuild :: Settings -> BlocksFolder -> (Event -> IO ()) -> IO (Either BuildFailure Manifest)
firstBuild settings node tell = do
  (result, time) <-
    timed $
      readDecoded decodeManifest (manifestPath settings.folders.index) >>= \case
        Just manifest -> Right manifest <$ tidy settings
        Nothing -> runExceptT (fromMarkers settings node tell)
  forM_ result (\manifest -> tell (Finished manifest time))
  pure result

-- | What the steps of a run share.
data Run = Run
  { settings :: !Settings,
    node :: !BlocksFolder,
    survey :: !Survey,
    chain :: !ChainMap,
    -- | what each step is given, with the machine of the build
    step :: !Step.Settings,
    -- | the memory that the process held when the machine was read
    resident :: !Int,
    tell :: !(Event -> IO ())
  }

-- | How a run of the steps stops.
data Stop
  = -- | step 2 must run again, for this reason, and this is the failure
    -- of the step that needs it
    Rescan !Rescan !BuildFailure
  | Failed !BuildFailure

-- | The build of an index that has no manifest: the map, the chain, the
-- machine, then the steps.
fromMarkers :: Settings -> BlocksFolder -> (Event -> IO ()) -> ExceptT BuildFailure IO Manifest
fromMarkers settings node tell = do
  readers <- lift (maybe getNumCapabilities pure settings.processors)
  (surveyed, mapping) <- lift (timed (surveyFolder readers node))
  survey <- either (throwE . SurveyFailed) pure surveyed
  marker <- lift (readMarker folders)
  recorded <- lift (readDecoded decode (tipFile folders))
  (chain, rescan) <- either (throwE . NoChain) pure (chooseChain settings.unsettledBlocks settings.bestBlock marker recorded survey.tree survey.pairing)
  lift (tell (Mapped survey chain mapping))
  resident <- lift residentBytes
  machine <- lift (readMachine settings.processors settings.memory)
  lift (tell (MachineRead machine))
  let tip = (chainTip chain).block.hash
      run = Run {settings, node, survey, chain, step = Step.Settings {folders, machine}, resident, tell}
  unless (recorded == Just tip) . lift $ do
    createDirectoryIfMissing True folders.build
    writeDurably (tipFile folders) (encode tip)
  forM_ rescan (lift . scanAgain run)
  steps run True
  where
    folders = settings.folders

-- | The chain of a run, and why step 2 must run again on it when it
-- must: the chain of a marker of step 2 when the node's files hold it,
-- else the chain of the tip that a run before wrote, else the settled
-- chain of the node. A chain whose places moved is the chain of the
-- marker all the same, as its blocks are the same. See the head of the
-- module.
chooseChain :: Int -> Maybe BlockHash -> Maybe Marker -> Maybe BlockHash -> BlockTree -> Pairing -> Either MapError (ChainMap, Maybe Rescan)
chooseChain left best marker recorded tree pairing = case marker of
  Just found -> case markedChain found tree pairing of
    Right chain -> Right (chain, Nothing)
    Left PlacesMoved -> (,Just BlocksMoved) <$> chainTo found.tipHash tree pairing
    Left (TipGone _) -> (,Just ChainLeft) <$> settled
  Nothing
    | Just tip <- recorded, Right chain <- chainTo tip tree pairing -> Right (chain, Nothing)
    | otherwise -> (,Nothing) <$> settled
  where
    settled = settledChain left best tree pairing

-- | Tells why step 2 runs again, and deletes all that it wrote, with the
-- markers of the steps after it: the step then runs from nothing, even
-- on the chain of its marker.
scanAgain :: Run -> Rescan -> IO ()
scanAgain run reason = run.tell (ScanAgain reason) >> startOver run.step.folders ScanStep

-- | The steps, then the manifest and the removal of the temporary
-- files. Step 2 runs again once at most, when a step needs it: a second
-- time stops the build with the failure of that step.
steps :: Run -> Bool -> ExceptT BuildFailure IO Manifest
steps run again =
  lift (runExceptT (stepsOnce run)) >>= \case
    Right manifest -> pure manifest
    Left (Rescan reason _) | again -> lift (scanAgain run reason) >> steps run False
    Left (Rescan _ failure) -> throwE failure
    Left (Failed failure) -> throwE failure

-- | Each step in its order, each part of the files of step 2 deleted as
-- soon as no step needs it, then the manifest, then the removal of the
-- build folder.
stepsOnce :: Run -> ExceptT Stop IO Manifest
stepsOnce run = do
  scanned <-
    (.marker)
      <$> runStep run ScanStep (const (length (filesOfChain run.chain))) (\step -> Scan.scanToFiles step run.node run.chain run.survey.pairing.doubts) (Failed . ScanFailed) ScanDone
  spent <-
    (.marker)
      <$> runStep run SpendersStep (const (VU.length scanned.spendCounts)) (\step -> Spenders.spendersToFiles step run.node run.survey.tree run.survey.pairing) spendersStop SpendersDone
  release run SpendRecords
  ids <-
    (.marker)
      <$> runStep run TxidsStep (\machine -> (planTxids machine scanned.transactions).buckets) Txids.buildTxids txidsStop TxidsDone
  release run IdStarts
  written <-
    (.marker)
      <$> runStep run AddressesStep (const (VU.length scanned.fundingCounts)) (`Addresses.addressesToFiles` run.node) (Failed . AddressesFailed) AddressesDone
  manifest <- either (throwE . Failed . IndexDiffers) pure (manifestOf run.step.folders scanned spent ids written)
  lift (sizesDiffer (indexSizes run.step.folders scanned spent ids written)) >>= mapM_ (throwE . Failed . IndexDiffers)
  lift (writeDurably (manifestPath run.step.folders.index) (encodeManifest manifest))
  lift (tidy run.settings)
  pure manifest
  where
    spendersStop = \case
      failure@(Spenders.InputDeleted part) -> Rescan (InputGone SpendersStep part) (SpendersFailed failure)
      failure -> Failed (SpendersFailed failure)
    txidsStop = \case
      failure@(Txids.InputDeleted part) -> Rescan (InputGone TxidsStep part) (TxidsFailed failure)
      failure -> Failed (TxidsFailed failure)

-- | Runs a step that reports this many parts with the machine that it
-- is given ('stepSettings'), and tells when it starts, each part that it
-- did, and when it is complete.
runStep :: Run -> Step -> (Machine -> Int) -> (Step.Settings -> (Int -> IO ()) -> IO (Either failure done)) -> (failure -> Stop) -> (done -> Outcome) -> ExceptT Stop IO done
runStep run step parts action stop outcome = do
  given <- lift (stepSettings run)
  lift (run.tell (Started step given.machine))
  count <- lift (newIORef (0 :: Int))
  let report _ = atomicModifyIORef' count (\n -> (n + 1, n + 1)) >>= \n -> run.tell (Progress step n (parts given.machine))
  (result, time) <- lift (timed (action given report))
  done <- either (throwE . stop) pure result
  lift (run.tell (Complete step time (outcome done)))
  pure done

-- | What a step is given: the machine of the build, with its memory
-- less what the process holds now beyond what it held when the machine
-- was read. A step before can leave memory in the process that neither
-- the collector nor the C library gave back to the system: on mainnet
-- with 4 processors and 5 GB, step 5 held 5.5 GB when it was given the
-- whole budget after steps 2 and 3.
stepSettings :: Run -> IO Step.Settings
stepSettings run = do
  resident <- residentBytes
  let whole = run.step.machine
      held = max 0 (resident - run.resident)
      machine = Machine {processors = whole.processors, memory = max 0 (whole.memory - held), openFiles = whole.openFiles}
  pure Step.Settings {folders = run.step.folders, machine}

-- | Deletes a part of the files of step 2, when the settings say so,
-- and tells it when it was there.
release :: Run -> ScanPart -> ExceptT Stop IO ()
release run part = when (run.settings.temporaryFiles == DeleteTemporaryFiles) . lift $ do
  newly <- Scan.releaseParts run.step.folders [part]
  mapM_ (run.tell . Released) newly

-- | Deletes the temporary files of the build, when the settings say so:
-- the folder of each step, the tip, and the build folder itself when it
-- is empty and is not the folder of the index.
tidy :: Settings -> IO ()
tidy settings = when (settings.temporaryFiles == DeleteTemporaryFiles) $ do
  mapM_ (removePathForcibly . stepFolder folders) [minBound .. maxBound]
  removeIfThere (tipFile folders)
  unless (equalFilePath folders.build folders.index) $
    -- A folder that holds files of someone else stays
    () <$ (try (removeDirectory folders.build) :: IO (Either IOException ()))
  where
    folders = settings.folders

-- | The manifest of the index that the markers of the four steps
-- describe, or why they describe none.
manifestOf :: ScanFolders -> Marker -> SpendersMarker -> TxidsMarker -> AddressesMarker -> Either String Manifest
manifestOf folders scanned spent ids written = do
  unless (scanned.transactions < 2 ^ (32 :: Int)) $ Left "the chain has 4,294,967,296 transactions or more"
  blocks <- name (blocksFile folders)
  txs <- name (txsFile folders)
  spenders <- name (spendersFile folders)
  txids <- sorted (txidsFile folders) (txidKeysFile folders) (txidSize * ids.transactions)
  addresses <- sorted (addressesFile folders) (addressKeysFile folders) written.bytes
  pure
    Manifest
      { height = scanned.tipHeight,
        hash = scanned.tipHash,
        txCount = fromIntegral scanned.transactions,
        outputCount = fromIntegral spent.outputs,
        blocks,
        txs,
        spenders,
        txids,
        addresses
      }
  where
    name path = maybe (Left (path <> " has a name that a manifest cannot hold")) Right (fileName (takeFileName path))
    -- A first build writes no recent file
    sorted records keys size = (\base -> SortedFiles {base, recent = Nothing}) <$> (SortedFile <$> name records <*> name keys <*> pure size)

-- | Each file of the index with the count of bytes that the markers of
-- the steps give it.
indexSizes :: ScanFolders -> Marker -> SpendersMarker -> TxidsMarker -> AddressesMarker -> [(FilePath, Int)]
indexSizes folders scanned spent ids written =
  [ (blocksFile folders, entrySize * (fromIntegral scanned.tipHeight + 1)),
    (txsFile folders, sizeOf (undefined :: TxPlace) * scanned.transactions),
    (spendersFile folders, 4 * spent.outputs),
    (txidsFile folders, txidSize * ids.transactions),
    (txidKeysFile folders, ids.keysBytes),
    (addressesFile folders, written.bytes),
    (addressKeysFile folders, written.keysBytes)
  ]
