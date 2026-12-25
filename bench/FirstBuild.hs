{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The first build on a node's blocks folder, with what it costs: a
-- tool of the developers. Without @--step@, it runs the whole build as
-- the indexer does ("Haskoin.Indexer.Build.FirstBuild"), and prints
-- what each step left and cost, and the cost of the whole build, one
-- fact a line, as @name: value@. It exits with a failure when the build
-- stopped.
--
-- > first-build BLOCKS_FOLDER INDEX_FOLDER [--step N] [--build FOLDER] [--network NAME] [--memory SIZE] [--keep] [--unsettled N] [--best HASH] [--files FIRST-LAST] [--scanners N] [--readers N] [--in-memory N] [--buffer SIZE] [--key-buckets N] [--ranges N]
--
-- The whole build deletes its temporary files as the indexer does, and
-- @--keep@ keeps them, for a measure of a step alone after it. It
-- leaves out the last 100 blocks of the chain of the node's files, or
-- @--unsettled N@. @--best HASH@ ends the chain at the block of that
-- hash, and not at the block with the most work: an index of a height
-- that a later new block of the node does not change.
--
-- @--step@ runs one step alone, on what the steps before it left in the
-- two folders: 2, 3, 4 or 5. With a step other than 2 the program has
-- no way to the code of step 2, and writes nothing that step 2 wrote. A
-- step alone deletes no file of the steps before it. Its chain is the
-- one of the marker of step 2, when the folders have one whose tip is
-- in the node's files, and the best chain of the map when not
-- ("Haskoin.Indexer.Build.Tip.buildChain").
--
-- @--memory@ is what the whole build may use, as @--build-memory@ of
-- the indexer: the steps get it less what the process grew by during
-- the map. Without it, they get half of the memory that the system has
-- available after the map ("Haskoin.Indexer.Build.Machine").
--
-- @--files@ scans some block files only, for a measure of step 2 alone:
-- the step then writes no marker, the flat files still have the size of
-- the whole chain, and the later steps do not run. The six options
-- after it replace a number of the plan of step 2 alone, to compare
-- plans.
--
-- The peak memory is @VmHWM@ of @\/proc\/self\/status@, set back after
-- the map as @scan-chain@ does, and at the start of each step of the
-- whole build. The open files are counted in @\/proc\/self\/fd@ each
-- time a block file is done.
module Main (main) where

import Control.Exception (evaluate)
import Control.Monad (forM_, unless, when)
import Data.ByteString qualified as BS
import Data.Char (isDigit)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe, isJust)
import Data.Text qualified as T
import Data.Vector.Unboxed qualified as VU
import GHC.Stats (RTSStats (..), getRTSStats)
import Haskoin.Block.Common (BlockHash, blockHashToHex, hexToBlockHash)
import Haskoin.Indexer.Build.Addresses qualified as Addresses
import Haskoin.Indexer.Build.AddressesFiles (AddressesMarker (..))
import Haskoin.Indexer.Build.FirstBuild
import Haskoin.Indexer.Build.Machine (readMachine)
import Haskoin.Indexer.Build.Scan qualified as Scan
import Haskoin.Indexer.Build.ScanFiles
import Haskoin.Indexer.Build.ScanPlan
import Haskoin.Indexer.Build.Spenders qualified as Spenders
import Haskoin.Indexer.Build.SpendersFiles (SpendersMarker (..))
import Haskoin.Indexer.Build.Step (stepNumber)
import Haskoin.Indexer.Build.Step qualified as Step
import Haskoin.Indexer.Build.Tip (buildChain, unsettled)
import Haskoin.Indexer.Build.Txids qualified as Txids
import Haskoin.Indexer.Build.TxidsFiles (TxidsMarker (..))
import Haskoin.Indexer.Files.IdTable (idRecordSize)
import Haskoin.Indexer.Files.Manifest (encodeManifest)
import Haskoin.Indexer.Networks (networkNamed)
import Haskoin.Indexer.Node.BlocksFolder
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.Scan.Plan (FileBlocks (..), filesOfChain, firstTxNumbers)
import Haskoin.Network.Constants (SomeNetwork (..), btc, withNetwork)
import Haskoin.Network.Data (KnownChain, Net, Network)
import Measure
import System.Directory (listDirectory)
import System.Environment (getArgs)
import System.Exit (die, exitFailure)
import System.IO (hPutStrLn, stderr)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | What the command line asks.
data Options = Options
  { folderPath :: FilePath,
    indexPath :: FilePath,
    buildPath :: Maybe FilePath,
    -- | the network of the command line, which 'main' opens once
    chosenNetwork :: SomeNetwork,
    memoryLimit :: Maybe Int,
    -- | the one step to run, or the whole build
    onlyStep :: Maybe Int,
    -- | whether the whole build keeps its temporary files
    keep :: Bool,
    -- | the blocks at the top of the chain that the whole build leaves
    -- out
    unsettledCount :: Int,
    -- | the best block of the chain, instead of the one with the most work
    bestHash :: Maybe BlockHash,
    fileRange :: Maybe (Int, Int),
    -- | the numbers that replace those of the plan of step 2
    chosenScanners :: Maybe Int,
    chosenReaders :: Maybe Int,
    chosenInMemory :: Maybe Int,
    chosenBuffer :: Maybe Int,
    chosenKeyBuckets :: Maybe Int,
    chosenRanges :: Maybe Int
  }

-- | What the steps share: the node's files with their survey, the
-- folders of the build, and what the machine gives a step.
data Bench (n :: Net) = Bench
  { options :: Options,
    folder :: BlocksFolder n,
    survey :: Survey,
    folders :: ScanFolders,
    machine :: Machine
  }

main :: IO ()
main = do
  options <- either (die . (<> usage)) pure . parseOptions =<< getArgs
  -- The network of the options is opened here, once: the build is typed by it
  withNetwork options.chosenNetwork (buildOn options)
  line "read: bytes that the program read, the map included" =<< bytesReadSoFar
  stats <- getRTSStats
  line "memory: most memory of the collector, bytes" stats.max_mem_in_use_bytes
  seconds "memory: seconds of collection" (fromIntegral stats.gc_elapsed_ns / 1e9)

-- | The whole build or one step, on the node's files of a network.
buildOn :: (KnownChain n) => Options -> Network n -> IO ()
buildOn options network = do
  folder <- openBlocksFolder network options.folderPath
  let folders = ScanFolders options.indexPath (fromMaybe options.indexPath options.buildPath)
  when (options.onlyStep /= Just 2 && forStepTwo options) (die "--files and the numbers of the plan are for --step 2")
  maybe (wholeBuild options folder folders) (oneStep options folder folders) options.onlyStep

-- | Whether the options give a part of the chain or a number of the
-- plan of step 2.
forStepTwo :: Options -> Bool
forStepTwo options =
  isJust options.fileRange
    || any isJust [options.chosenScanners, options.chosenReaders, options.chosenInMemory, options.chosenBuffer, options.chosenKeyBuckets, options.chosenRanges]

-- | The whole build, as the indexer runs it, with the lines of each
-- event.
wholeBuild :: (KnownChain n) => Options -> BlocksFolder n -> ScanFolders -> IO ()
wholeBuild options folder folders = do
  let settings =
        (settingsFor folders)
          { memory = options.memoryLimit,
            temporaryFiles = if options.keep then KeepTemporaryFiles else DeleteTemporaryFiles,
            unsettledBlocks = options.unsettledCount,
            bestBlock = options.bestHash
          }
  mapped <- newIORef Nothing
  firstBuild settings folder (printEvent folders mapped) >>= either (\failure -> putStrLn ("failed: " <> describeBuildFailure failure) >> exitFailure) (const (pure ()))

-- | The lines of an event of the whole build. The peak memory of each
-- step is the peak since its start. The chain of the map is kept for the
-- plan of step 2, which is printed with the machine.
printEvent :: ScanFolders -> IORef (Maybe ChainMap) -> Event -> IO ()
printEvent folders mapped = \case
  Mapped survey chain mapTime -> do
    writeIORef mapped (Just chain)
    printMap survey chain mapTime
    line "map: peak resident bytes" =<< statusBytes "VmHWM"
    line "map: resident bytes after the map" =<< statusBytes "VmRSS"
  MachineRead machine -> do
    printMachine machine
    readIORef mapped >>= mapM_ (\chain -> printPlan (Scan.planOf (Step.Settings folders machine) chain) (chainSize (firstTxNumbers chain) (filesOfChain chain)))
  ScanAgain reason -> putStrLn ("build: the scan runs again: " <> show reason)
  Started step machine -> do
    writeFile "/proc/self/clear_refs" "5"
    line (printf "step %d: resident bytes at the start" (stepNumber step)) =<< statusBytes "VmRSS"
    line (printf "step %d: memory budget, bytes" (stepNumber step)) machine.memory
    hPutStrLn stderr (printf "step %d started" (stepNumber step))
  Progress step done parts -> hPutStrLn stderr (printf "step %d: %d of %d" (stepNumber step) done parts)
  Complete step time outcome -> do
    case outcome of
      ScanDone done -> printScanned done time
      SpendersDone done -> printSpent done time
      TxidsDone done -> printTxids done time
      AddressesDone done -> printAddresses done time
    line (printf "step %d: peak resident bytes" (stepNumber step)) =<< statusBytes "VmHWM"
    stats <- getRTSStats
    line (printf "step %d: most memory of the collector so far, bytes" (stepNumber step)) stats.max_mem_in_use_bytes
  Released part -> putStrLn ("build: deleted " <> partName part)
  Finished manifest time -> do
    BS.putStr (encodeManifest manifest)
    seconds "build: seconds" time

-- | The lines of the map: the chain of the build.
printMap :: Survey -> ChainMap -> Double -> IO ()
printMap survey chain mapTime = do
  let tip = (chainTip chain).block
  line "map: blocks of the chain of the build" (chainLength chain)
  line "map: tip height" tip.height
  printf "map: tip hash: %s\n" (blockHashToHex tip.hash)
  line "map: tip of the best chain of the node's files" (chainTip (bestChain survey.tree survey.pairing)).block.height
  line "map: doubts" (length survey.pairing.doubts)
  seconds "map: seconds" mapTime

-- | The lines of what the machine gives the steps.
printMachine :: Machine -> IO ()
printMachine machine = do
  line "machine: processors" machine.processors
  line "machine: memory budget of a step, bytes" machine.memory
  line "machine: files that a step may open" machine.openFiles

-- | One step alone, on what the steps before it left in the folders.
oneStep :: (KnownChain n) => Options -> BlocksFolder n -> ScanFolders -> Int -> IO ()
oneStep options folder folders step = do
  marker <- readMarker folders
  beforeMap <- statusBytes "VmRSS"
  (survey, mapTime) <- timed (either (die . show) pure =<< surveyFolder walksAtOnce folder)
  printMap survey (buildChain marker survey.tree survey.pairing) mapTime
  afterMap <- statusBytes "VmRSS"
  line "map: resident bytes after the map" afterMap
  machine <- readMachine Nothing options.memoryLimit (afterMap - beforeMap)
  printMachine machine
  let bench = Bench {options, folder, survey, folders, machine}
  writeFile "/proc/self/clear_refs" "5"
  case step of
    2 -> scanStep bench marker
    3 -> spendersStep bench
    5 -> txidsStep bench
    _ -> addressesStep bench
  peak <- statusBytes "VmHWM"
  line "memory: peak resident bytes" peak
  line "memory: peak resident bytes, less those after the map" (peak - afterMap)

-- | Step 2: plans it, runs it, and prints its plan, its files and its
-- cost.
scanStep :: (KnownChain n) => Bench n -> Maybe Marker -> IO ()
scanStep bench marker = do
  chain <- evaluate (buildChain marker bench.survey.tree bench.survey.pairing)
  numbers <- evaluate (firstTxNumbers chain)
  let options = bench.options
      files = filesOfChain chain
      size = chainSize numbers files
      planned = planScan bench.machine size numbers
      plan =
        Plan
          { scanners = fromMaybe planned.scanners options.chosenScanners,
            readers = fromMaybe planned.readers options.chosenReaders,
            filesInMemory = fromMaybe planned.filesInMemory options.chosenInMemory,
            keyBuckets = fromMaybe planned.keyBuckets options.chosenKeyBuckets,
            heightRanges = maybe planned.heightRanges (`heightRanges` numbers) options.chosenRanges,
            idBuckets = planned.idBuckets,
            bufferBytes = fromMaybe planned.bufferBytes options.chosenBuffer
          }
      toScan = filter (maybe (const True) inside options.fileRange . (.file)) files
  printPlan plan size
  line "scan: files" (length toScan)
  progress <- newIORef (0 :: Int, 0 :: Int)
  let report number = do
        opened <- openFiles
        (finished, _) <- atomicModifyIORef' progress (\(n, most) -> let next = (n + 1, max most opened) in (next, next))
        hPutStrLn stderr (printf "scanned blk%05d.dat, %d of %d" number finished (length toScan))
      doubts = bench.survey.pairing.doubts
  (result, time) <- timed $ case options.fileRange of
    Nothing -> Scan.scanWithPlan plan bench.folders bench.folder chain doubts report
    Just _ -> Scan.scanPart plan bench.folders bench.folder chain doubts toScan report
  either (\failure -> putStrLn ("failed: " <> Scan.describeFailure failure) >> exitFailure) (`printScanned` time) result
  line "files: most open files" . snd =<< readIORef progress
  where
    inside (first, final) number = first <= number && number <= final

-- | The lines of the plan of step 2, and of the chain that it is for.
printPlan :: Plan -> ChainSize -> IO ()
printPlan plan size = do
  let estimate = estimateRecords size
  line "chain: transactions" size.transactions
  line "chain: bytes of the blocks" size.blockBytes
  line "chain: largest block file with its undo file, bytes" size.largestFile
  line "chain: largest memory of one scan, bytes" size.largestScan
  line "estimate: outputs" estimate.outputs
  line "estimate: spend records" estimate.spends
  line "plan: scanners" plan.scanners
  line "plan: readers" plan.readers
  line "plan: files in memory" plan.filesInMemory
  line "plan: buckets of keys" plan.keyBuckets
  line "plan: ranges of heights" (VU.length plan.heightRanges)
  line "plan: buckets of ids" plan.idBuckets
  line "plan: bytes of a buffer" plan.bufferBytes
  line "plan: bucket files" (bucketFiles plan)
  line "plan: memory that the plan holds, bytes" (planMemory plan size)

-- | What step 2 left, and what it cost when it ran.
printScanned :: Scan.Scanned -> Double -> IO ()
printScanned done time = do
  printMarker done.marker
  maybe (putStrLn "scan: nothing to do, the marker of this chain is there") (`printCost` time) done.cost

-- | Step 3, on what step 2 left: runs it, and prints its counts and its
-- cost. Nothing here calls step 2.
spendersStep :: (KnownChain n) => Bench n -> IO ()
spendersStep bench = do
  let report range = hPutStrLn stderr (printf "joined the range of heights %d" range)
  (result, time) <- timed (Spenders.spendersToFiles (stepSettings bench) bench.folder bench.survey.tree bench.survey.pairing report)
  either (\failure -> putStrLn ("failed: " <> Spenders.describeSpendersFailure failure) >> exitFailure) (`printSpent` time) result

-- | What a step alone is given.
stepSettings :: Bench n -> Step.Settings
stepSettings bench = Step.Settings {folders = bench.folders, machine = bench.machine}

-- | What step 3 left, and what it cost when it ran.
printSpent :: Spenders.Spent -> Double -> IO ()
printSpent done time = do
  line "spenders: tip height" done.marker.tipHeight
  line "spenders: outputs" done.marker.outputs
  line "spenders: outputs with a spender" done.marker.spent
  line "spenders: outputs with no spender" done.marker.unspent
  maybe (putStrLn "spenders: nothing to do, the marker of this chain is there") (\cost -> printSpendersCost done.marker cost time) done.cost

-- | What step 3 cost: its time, its speed, its tasks, and the share of
-- each kind of work in the time that the threads spent, summed.
printSpendersCost :: SpendersMarker -> Spenders.SpendersCost -> Double -> IO ()
printSpendersCost marker cost time = do
  seconds "spenders: seconds" time
  seconds "spenders: the table of blocks, written while the tasks run" cost.tabling
  seconds "spenders: the end of the step, the writes to the drive, the bits and the marker" cost.finishing
  line "spenders: ranges of heights" cost.ranges
  line "spenders: memory that the tasks share, bytes" cost.shared
  line "spenders: memory of the largest task, bytes" cost.largestTask
  line "spenders: most tasks at once" cost.mostAtOnce
  line "spenders: bytes read from the files of step 2" cost.bytesRead
  line "spenders: bytes written" cost.bytesWritten
  line "spenders: transactions that are twins" cost.twins
  line "spenders: spend records settled by whole ids" cost.twinSpends
  printf "spenders: GB read per second: %.3f\n" (fromIntegral cost.bytesRead / 1e9 / time)
  printf "spenders: million spend records per second: %.1f\n" (fromIntegral marker.spent / 1e6 / time)
  forM_ [("reading", cost.reading), ("decoding", cost.decoding), ("indexing", cost.indexing), ("joining", cost.joining), ("packing", cost.packing), ("writing", cost.writing)] $ \(name, part) -> do
    seconds (printf "spenders: %s, seconds summed over the threads" name) part
    printf "spenders: share of %s, of the time of the threads: %.1f%%\n" (name :: String) (100 * part / max 1e-9 threads)
  where
    threads = cost.reading + cost.decoding + cost.indexing + cost.joining + cost.packing + cost.writing

-- | Step 5, on what step 2 left: runs it, and prints its counts and its
-- cost. Nothing here calls step 2.
txidsStep :: Bench n -> IO ()
txidsStep bench = do
  (result, time) <- timed (Txids.buildTxids (stepSettings bench) (\_ -> pure ()))
  either (\failure -> putStrLn ("failed: " <> Txids.describeTxidsFailure failure) >> exitFailure) (`printTxids` time) result

-- | What step 5 left, and what it cost when it ran.
printTxids :: Txids.Written -> Double -> IO ()
printTxids done time = do
  line "txids: tip height" done.marker.tipHeight
  line "txids: transactions" done.marker.transactions
  line "txids: buckets" done.marker.buckets
  maybe (putStrLn "txids: nothing to do, the marker of this chain is there") (`printTxidsCost` time) done.cost

-- | What step 5 cost: its time, its passes, and the share of each kind
-- of work in the time that the threads spent, summed.
printTxidsCost :: Txids.TxidsCost -> Double -> IO ()
printTxidsCost cost time = do
  seconds "txids: seconds" time
  seconds "txids: the pass that counts" cost.countPass
  seconds "txids: the passes that make the records" cost.spreadPasses
  seconds "txids: the sorts and the writes" cost.sortPasses
  seconds "txids: the end of the step, the table and the writes to the drive" cost.finishing
  line "txids: groups of buckets" cost.groups
  line "txids: records of the smallest bucket" cost.smallestBucket
  line "txids: records of the largest bucket" cost.largestBucket
  line "txids: bytes read from the file of step 2" cost.bytesRead
  line "txids: bytes written" cost.bytesWritten
  forM_ [("reading", cost.reading), ("counting", cost.counting), ("spreading", cost.spreading), ("sorting", cost.sorting), ("tabling", cost.tabling), ("writing", cost.writing), ("waiting for the checksum", cost.summing)] $ \(name, part) -> do
    seconds (printf "txids: %s, seconds summed over the threads" name) part
    printf "txids: share of %s, of the time of the threads: %.1f%%\n" (name :: String) (100 * part / max 1e-9 threads)
  where
    threads = cost.reading + cost.counting + cost.spreading + cost.sorting + cost.tabling + cost.writing + cost.summing

-- | Step 4, on what steps 2, 3 and 5 left: runs it, and prints its
-- counts and its cost. Nothing here calls another step.
addressesStep :: (KnownChain n) => Bench n -> IO ()
addressesStep bench = do
  let report bucket = hPutStrLn stderr (printf "wrote the addresses of bucket %d" bucket)
  (result, time) <- timed (Addresses.addressesToFiles (stepSettings bench) bench.folder report)
  either (\failure -> putStrLn ("failed: " <> Addresses.describeAddressesFailure failure) >> exitFailure) (`printAddresses` time) result

-- | What step 4 left, and what it cost when it ran.
printAddresses :: Addresses.Written -> Double -> IO ()
printAddresses done time = do
  line "addresses: tip height" done.marker.tipHeight
  line "addresses: address keys" done.marker.addresses
  line "addresses: bytes of the file" done.marker.bytes
  line "addresses: bytes of the table of first keys" done.marker.keysBytes
  line "addresses: transactions of all the histories" done.marker.transactions
  line "addresses: unspent outputs" done.marker.unspent
  line "addresses: satoshis received, summed" (toInteger done.marker.received)
  line "addresses: satoshis of the balances, summed" (toInteger done.marker.balance)
  line "addresses: outputs that a later transaction replaced" done.marker.replaced
  maybe (putStrLn "addresses: nothing to do, the marker of this chain is there") (\cost -> printAddressesCost done.marker cost time) done.cost

-- | What step 4 cost: its time, its speed, its tasks, and the share of
-- each kind of work in the time that the threads spent, summed.
printAddressesCost :: AddressesMarker -> Addresses.AddressesCost -> Double -> IO ()
printAddressesCost marker cost time = do
  seconds "addresses: seconds" time
  seconds "addresses: the start of the step, the table of blocks, the bits and the whole ids" cost.starting
  seconds "addresses: the end of the step, the writes to the drive and the marker" cost.finishing
  line "addresses: buckets" cost.buckets
  line "addresses: memory that the tasks share, bytes" cost.shared
  line "addresses: memory of the largest bucket, bytes" cost.largestBucket
  line "addresses: most buckets at once" cost.mostAtOnce
  line "addresses: buckets whose records needed more room" cost.grown
  line "addresses: whole ids read in the node's files" cost.idsRead
  line "addresses: bytes read from the files of step 2" cost.bytesRead
  line "addresses: bytes written" cost.bytesWritten
  printf "addresses: bytes written for each byte read: %.3f\n" (fromIntegral cost.bytesWritten / max 1 (fromIntegral cost.bytesRead) :: Double)
  printf "addresses: GB read per second: %.3f\n" (fromIntegral cost.bytesRead / 1e9 / time)
  printf "addresses: million address keys per second: %.2f\n" (fromIntegral marker.addresses / 1e6 / time)
  forM_ [("waiting to read", cost.queuing), ("reading", cost.reading), ("decoding", cost.decoding), ("marking", cost.marking), ("sorting", cost.sorting), ("encoding", cost.packing), ("waiting for the turn", cost.waiting), ("tabling", cost.tabling), ("writing", cost.writing), ("waiting for the checksum", cost.summing)] $ \(name, part) -> do
    seconds (printf "addresses: %s, seconds summed over the threads" name) part
    printf "addresses: share of %s, of the time of the threads: %.1f%%\n" (name :: String) (100 * part / max 1e-9 threads)
  where
    threads = cost.queuing + cost.reading + cost.decoding + cost.marking + cost.sorting + cost.packing + cost.waiting + cost.tabling + cost.writing + cost.summing

-- | The files that the process has open.
openFiles :: IO Int
openFiles = length <$> listDirectory "/proc/self/fd"

-- | The counts of a marker, and the bytes of the files of each kind, with
-- the smallest and the largest bucket file.
printMarker :: Marker -> IO ()
printMarker marker = do
  line "records: transactions" marker.transactions
  line "records: inputs" marker.inputs
  line "records: outputs" marker.outputs
  line "files: bytes of txs.dat and of txids.dat, each" (8 * marker.transactions)
  line "files: bytes of ids.dat" (idRecordSize * marker.transactions)
  forM_ [(Spends, marker.spendCounts), (Fundings, marker.fundingCounts), (Histories, marker.historyCounts)] $ \(kind, counts) -> do
    let name = show kind
        bytes = bucketBytes marker kind
    line (printf "files: %s, records" name) (VU.sum counts)
    line (printf "files: %s, bytes" name) (VU.sum bytes)
    line (printf "files: %s, files" name) (VU.length counts)
    unless (VU.null counts) $ do
      line (printf "files: %s, bytes of the smallest file" name) (VU.minimum bytes)
      line (printf "files: %s, bytes of the largest file" name) (VU.maximum bytes)

-- | What the step cost: its time, its speed, and the share of each kind
-- of work in the time that the threads spent, summed.
printCost :: Scan.ScanCost -> Double -> IO ()
printCost cost time = do
  seconds "time: seconds" time
  seconds "time: the end of the step, the writes to the drive and the marker" cost.finishing
  line "speed: bytes read from the block files" cost.blocksRead
  line "speed: bytes read from the undo files" cost.undoRead
  line "speed: bytes written to the bucket files" cost.bucketsWritten
  line "speed: bytes written to the flat files" cost.flatWritten
  printf "speed: GB of blocks per second: %.3f\n" (fromIntegral cost.blocksRead / 1e9 / time)
  printf "speed: GB read per second, with the undo files: %.3f\n" (fromIntegral (cost.blocksRead + cost.undoRead) / 1e9 / time)
  printf "speed: GB written per second: %.3f\n" (fromIntegral (cost.bucketsWritten + cost.flatWritten) / 1e9 / time)
  forM_ [("reading", cost.reading), ("unmasking", cost.unmasking), ("scanning", cost.scanning), ("routing", cost.routing), ("coding", cost.coding), ("writing", cost.writing)] $ \(name, part) -> do
    seconds (printf "time: %s, summed over the threads" name) part
    printf "share: %s, of the time of the threads: %.1f%%\n" (name :: String) (100 * part / max 1e-9 threads)
  where
    threads = cost.reading + cost.unmasking + cost.scanning + cost.routing + cost.coding + cost.writing

-- | The options from the arguments, or what is wrong with them.
parseOptions :: [String] -> Either String Options
parseOptions = \case
  folder : index : rest
    | not ("--" `isPrefixOf` folder) && not ("--" `isPrefixOf` index) ->
        go (Options folder index Nothing (SomeNetwork btc) Nothing Nothing False unsettled Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing) rest
  _ -> Left "the blocks folder or the index folder is missing"
  where
    go options = \case
      [] -> Right options
      "--build" : path : rest -> go options {buildPath = Just path} rest
      "--network" : name : rest -> maybe (Left ("no network " <> name)) (\net -> go options {chosenNetwork = net} rest) (networkNamed name)
      "--memory" : size : rest | Just bytes <- sizeBytes size -> go options {memoryLimit = Just bytes} rest
      "--step" : n : rest | Just step <- readMaybe n, step `elem` [2, 3, 4, 5 :: Int] -> go options {onlyStep = Just step} rest
      "--keep" : rest -> go options {keep = True} rest
      "--unsettled" : n : rest | Just count <- readMaybe n, count >= 0 -> go options {unsettledCount = count} rest
      "--best" : hash : rest | Just found <- hexToBlockHash (T.pack hash) -> go options {bestHash = Just found} rest
      "--files" : range : rest
        | (first, '-' : final) <- span isDigit range,
          Just a <- readMaybe first,
          Just b <- readMaybe final ->
            go options {fileRange = Just (a, b)} rest
      "--scanners" : n : rest | Just count <- positive n -> go options {chosenScanners = Just count} rest
      "--readers" : n : rest | Just count <- positive n -> go options {chosenReaders = Just count} rest
      "--in-memory" : n : rest | Just count <- positive n -> go options {chosenInMemory = Just count} rest
      "--buffer" : size : rest | Just bytes <- sizeBytes size, bytes > 0 -> go options {chosenBuffer = Just bytes} rest
      "--key-buckets" : n : rest | Just count <- positive n -> go options {chosenKeyBuckets = Just count} rest
      "--ranges" : n : rest | Just count <- positive n -> go options {chosenRanges = Just count} rest
      argument : _ -> Left ("cannot read the argument " <> argument)
    positive text = case readMaybe text of
      Just count | count > (0 :: Int) -> Just count
      _ -> Nothing

-- | How to call the program.
usage :: String
usage =
  "\n\nfirst-build BLOCKS_FOLDER INDEX_FOLDER [--step N] [--build FOLDER] [--network NAME] [--memory SIZE] [--keep] [--unsettled N] [--best HASH]\n\
  \            [--files FIRST-LAST] [--scanners N] [--readers N] [--in-memory N] [--buffer SIZE] [--key-buckets N] [--ranges N]\n\
  \  --step           the one step to run, on what the steps before it left: 2, the scan, 3, the spenders, 4, the addresses,\n\
  \                   which needs steps 3 and 5, or 5, the transaction ids. Without it, the whole build.\n\
  \  --build          the folder of the temporary files, instead of the index folder\n\
  \  --network        btc (the default), btctest4, btcreg, bch, bchtest4 or bchreg\n\
  \  --memory         the memory that the whole build may use, its map included: bytes, or with M or G for MiB or GiB\n\
  \  --keep           the whole build keeps its temporary files\n\
  \  --unsettled      the blocks at the top of the chain that the whole build leaves out: 100 by default\n\
  \  --best           the hash of the block that ends the chain, instead of the one with the most work\n\
  \  --files          the numbers of the first and of the last block file to scan: a measure of step 2, with no marker\n\
  \  --scanners       the block files scanned at once, instead of the count of the plan\n\
  \  --readers        the block files read at once\n\
  \  --in-memory      the block files held in memory at once\n\
  \  --buffer         the bytes of the buffer of a bucket, for each scan\n\
  \  --key-buckets    the buckets of address keys\n\
  \  --ranges         the ranges of heights, at most"
