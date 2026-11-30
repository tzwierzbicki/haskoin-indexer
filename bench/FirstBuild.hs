{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The steps of the first build that exist, on a node's blocks folder,
-- with what they cost: a tool of the developers. It maps the chain,
-- runs step 2, the scan, step 3, the spenders, step 5, the file of
-- transaction ids, and step 4, the address file, which needs the three
-- before it, for the processors
-- of the runtime (@+RTS -N@) and a budget of memory, and prints the plan
-- of each step, the files that it wrote and its cost, one fact a line,
-- as @name: value@. It exits with a failure when a step stopped.
--
-- > first-build BLOCKS_FOLDER INDEX_FOLDER [--step N] [--build FOLDER] [--network NAME] [--memory SIZE] [--delete-spends] [--delete-buckets] [--files FIRST-LAST] [--scanners N] [--readers N] [--in-memory N] [--buffer SIZE] [--key-buckets N] [--ranges N]
--
-- @--step@ runs one step alone, on what the steps before it left in the
-- two folders: 2, 3, 4 or 5. With a step other than 2 the program has
-- no way to the code of step 2, and writes nothing that step 2 wrote.
-- Step 5 leaves @txids.dat@ of step 2 where it is.
--
-- The chain is the one of the marker of step 2, when the folders have
-- one whose tip is in the node's files, and the best chain of the map
-- when not ("Haskoin.Indexer.Build.Tip"): a node that got blocks since
-- the scan does not make the program scan again. For a scan of the
-- chain of today, give it folders that hold no build.
--
-- @--memory@ is what the whole program may use: a step gets it less
-- the resident memory after the map. Without it, a step gets half of
-- the memory that the system has available after the map
-- (@MemAvailable@ of @\/proc\/meminfo@), and leaves the rest to the
-- pages of the files.
--
-- Step 3 leaves the spend records of step 2 where they are, so that it
-- can be measured again: @--delete-spends@ has it delete them, as the
-- indexer does. Step 4 leaves the funding records and the history
-- records of step 2 in the same way, and @--delete-buckets@ has it
-- delete them.
--
-- @--files@ scans some block files only, for a measure of step 2: the
-- step then writes no marker, the flat files still have the size of the
-- whole chain, and the later steps do not run. The six options after it
-- replace a number of the plan of step 2, to compare plans.
--
-- The program deletes nothing else when it is done: the files of the
-- steps stay in the two folders. A step that finds its marker for the
-- chain there does nothing.
--
-- The peak memory is @VmHWM@ of @\/proc\/self\/status@, set back after
-- the map as @scan-chain@ does. The open files are counted in
-- @\/proc\/self\/fd@ each time a block file is done.
module Main (main) where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (evaluate)
import Control.Monad (forM_, unless, when)
import Data.Char (isDigit)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe, isNothing)
import Data.Vector.Unboxed qualified as VU
import GHC.Stats (RTSStats (..), getRTSStats)
import Haskoin.Block.Common (blockHashToHex)
import Haskoin.Indexer.Build.Addresses qualified as Addresses
import Haskoin.Indexer.Build.AddressesFiles (AddressesMarker (..))
import Haskoin.Indexer.Build.Scan qualified as Scan
import Haskoin.Indexer.Build.ScanFiles
import Haskoin.Indexer.Build.ScanPlan
import Haskoin.Indexer.Build.Spenders qualified as Spenders
import Haskoin.Indexer.Build.SpendersFiles (SpendersMarker (..))
import Haskoin.Indexer.Build.Tip (buildChain)
import Haskoin.Indexer.Build.Txids qualified as Txids
import Haskoin.Indexer.Build.TxidsFiles (TxidsMarker (..))
import Haskoin.Indexer.Node.BlocksFolder
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.Scan.Plan (FileBlocks (..), filesOfChain, firstTxNumbers)
import Haskoin.Network.Constants (btc, netByName)
import Haskoin.Network.Data (Network)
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
    chosenNetwork :: Network,
    memoryLimit :: Maybe Int,
    -- | the one step to run, or every step
    onlyStep :: Maybe Int,
    -- | whether step 3 deletes the spend records of step 2
    deleteSpends :: Bool,
    -- | whether step 4 deletes the funding records and the history
    -- records of step 2
    deleteBuckets :: Bool,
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
data Bench = Bench
  { options :: Options,
    folder :: BlocksFolder,
    survey :: Survey,
    folders :: ScanFolders,
    machine :: Machine
  }

main :: IO ()
main = do
  options <- either (die . (<> usage)) pure . parseOptions =<< getArgs
  processors <- getNumCapabilities
  folder <- openBlocksFolder options.chosenNetwork options.folderPath
  let folders = ScanFolders options.indexPath (fromMaybe options.indexPath options.buildPath)
  marker <- readMarker folders
  (survey, mapTime) <- timed (either (die . show) pure =<< surveyFolder processors folder)
  printMap marker survey mapTime
  afterMap <- statusBytes "VmRSS"
  line "map: resident bytes after the map" afterMap
  available <- meminfoBytes "MemAvailable"
  limit <- Scan.raiseOpenFiles
  open <- openFiles
  let machine = Machine {processors, memory = maybe (available `div` 2) (subtract afterMap) options.memoryLimit, openFiles = limit - open}
      bench = Bench {options, folder, survey, folders, machine}
      runs step = maybe True (== step) options.onlyStep
  line "machine: processors" machine.processors
  line "machine: memory budget of a step, bytes" machine.memory
  line "machine: files that a step may open" machine.openFiles
  writeFile "/proc/self/clear_refs" "5"
  when (runs 2) (scanStep bench marker)
  when (runs 3 && isNothing options.fileRange) (spendersStep bench)
  when (runs 5 && isNothing options.fileRange) (txidsStep bench)
  when (runs 4 && isNothing options.fileRange) (addressesStep bench)
  peak <- statusBytes "VmHWM"
  line "memory: peak resident bytes" peak
  line "memory: peak resident bytes, less those after the map" (peak - afterMap)
  line "read: bytes that the program read, the map included" =<< bytesReadSoFar
  stats <- getRTSStats
  line "memory: most memory of the collector, bytes" stats.max_mem_in_use_bytes
  seconds "memory: seconds of collection" (fromIntegral stats.gc_elapsed_ns / 1e9)

-- | The lines of the map: the chain of the build, and whether it is the
-- one of a marker of step 2.
printMap :: Maybe Marker -> Survey -> Double -> IO ()
printMap marker survey mapTime = do
  let chain = buildChain marker survey.tree survey.pairing
      tip = (chainTip chain).block
  line "map: blocks of the chain of the build" (chainLength chain)
  line "map: tip height" tip.height
  printf "map: tip hash: %s\n" (blockHashToHex tip.hash)
  line "map: tip of the best chain of the node's files" (chainTip (bestChain survey.tree survey.pairing)).block.height
  printf "map: the chain is the one of a marker of step 2: %s\n" (if fmap (.tipHash) marker == Just tip.hash then "yes" else "no" :: String)
  line "map: doubts" (length survey.pairing.doubts)
  seconds "map: seconds" mapTime

-- | Step 2: plans it, runs it, and prints its plan, its files and its
-- cost.
scanStep :: Bench -> Maybe Marker -> IO ()
scanStep bench marker = do
  chain <- evaluate (buildChain marker bench.survey.tree bench.survey.pairing)
  numbers <- evaluate (firstTxNumbers chain)
  let options = bench.options
      files = filesOfChain chain
      size = chainSize numbers files
      estimate = estimateRecords size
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
  case result of
    Left failure -> putStrLn ("failed: " <> Scan.describeFailure failure) >> exitFailure
    Right done -> do
      printMarker done.marker
      case done.cost of
        Nothing -> putStrLn "scan: nothing to do, the marker of this chain is there"
        Just cost -> printCost cost time
  line "files: most open files" . snd =<< readIORef progress
  where
    inside (first, final) number = first <= number && number <= final

-- | Step 3, on what step 2 left: runs it, and prints its counts and its
-- cost. Nothing here calls step 2.
spendersStep :: Bench -> IO ()
spendersStep bench = do
  let settings =
        Spenders.Settings
          { folders = bench.folders,
            machine = bench.machine,
            spendFiles = if bench.options.deleteSpends then Spenders.DeleteSpendFiles else Spenders.KeepSpendFiles
          }
      report range = hPutStrLn stderr (printf "joined the range of heights %d" range)
  (result, time) <- timed (Spenders.spendersToFiles settings bench.folder bench.survey.tree bench.survey.pairing report)
  case result of
    Left failure -> putStrLn ("failed: " <> Spenders.describeSpendersFailure failure) >> exitFailure
    Right done -> do
      line "spenders: tip height" done.marker.tipHeight
      line "spenders: outputs" done.marker.outputs
      line "spenders: outputs with a spender" done.marker.spent
      line "spenders: outputs with no spender" done.marker.unspent
      case done.cost of
        Nothing -> putStrLn "spenders: nothing to do, the marker of this chain is there"
        Just cost -> printSpendersCost done.marker cost time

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
  forM_ [("reading", cost.reading), ("indexing", cost.indexing), ("joining", cost.joining), ("packing", cost.packing), ("writing", cost.writing)] $ \(name, part) -> do
    seconds (printf "spenders: %s, seconds summed over the threads" name) part
    printf "spenders: share of %s, of the time of the threads: %.1f%%\n" (name :: String) (100 * part / max 1e-9 threads)
  where
    threads = cost.reading + cost.indexing + cost.joining + cost.packing + cost.writing

-- | Step 5, on what step 2 left: runs it, and prints its counts and its
-- cost. Nothing here calls step 2.
txidsStep :: Bench -> IO ()
txidsStep bench = do
  let settings = Txids.Settings {folders = bench.folders, machine = bench.machine, deleteStarts = False}
  (result, time) <- timed (Txids.buildTxids settings)
  case result of
    Left failure -> putStrLn ("failed: " <> Txids.describeTxidsFailure failure) >> exitFailure
    Right done -> do
      line "txids: tip height" done.marker.tipHeight
      line "txids: transactions" done.marker.transactions
      line "txids: buckets" done.marker.buckets
      case done.cost of
        Nothing -> putStrLn "txids: nothing to do, the marker of this chain is there"
        Just cost -> printTxidsCost cost time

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
  forM_ [("reading", cost.reading), ("counting", cost.counting), ("spreading", cost.spreading), ("sorting", cost.sorting), ("tabling", cost.tabling), ("writing", cost.writing)] $ \(name, part) -> do
    seconds (printf "txids: %s, seconds summed over the threads" name) part
    printf "txids: share of %s, of the time of the threads: %.1f%%\n" (name :: String) (100 * part / max 1e-9 threads)
  where
    threads = cost.reading + cost.counting + cost.spreading + cost.sorting + cost.tabling + cost.writing

-- | Step 4, on what steps 2, 3 and 5 left: runs it, and prints its
-- counts and its cost. Nothing here calls another step.
addressesStep :: Bench -> IO ()
addressesStep bench = do
  let settings =
        Addresses.Settings
          { folders = bench.folders,
            machine = bench.machine,
            bucketFiles = if bench.options.deleteBuckets then Addresses.DeleteBucketFiles else Addresses.KeepBucketFiles
          }
      report bucket = hPutStrLn stderr (printf "wrote the addresses of bucket %d" bucket)
  (result, time) <- timed (Addresses.addressesToFiles settings bench.folder report)
  case result of
    Left failure -> putStrLn ("failed: " <> Addresses.describeAddressesFailure failure) >> exitFailure
    Right done -> do
      line "addresses: tip height" done.marker.tipHeight
      line "addresses: address keys" done.marker.addresses
      line "addresses: bytes of the file" done.marker.bytes
      line "addresses: bytes of the table of first keys" done.marker.keysBytes
      line "addresses: transactions of all the histories" done.marker.transactions
      line "addresses: unspent outputs" done.marker.unspent
      line "addresses: satoshis received, summed" (toInteger done.marker.received)
      line "addresses: satoshis of the balances, summed" (toInteger done.marker.balance)
      line "addresses: outputs that a later transaction replaced" done.marker.replaced
      case done.cost of
        Nothing -> putStrLn "addresses: nothing to do, the marker of this chain is there"
        Just cost -> printAddressesCost done.marker cost time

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
  forM_ [("reading", cost.reading), ("marking", cost.marking), ("sorting", cost.sorting), ("encoding", cost.packing), ("waiting for the turn", cost.waiting), ("tabling", cost.tabling), ("writing", cost.writing)] $ \(name, part) -> do
    seconds (printf "addresses: %s, seconds summed over the threads" name) part
    printf "addresses: share of %s, of the time of the threads: %.1f%%\n" (name :: String) (100 * part / max 1e-9 threads)
  where
    threads = cost.reading + cost.marking + cost.sorting + cost.packing + cost.waiting + cost.tabling + cost.writing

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
  forM_ [(Spends, marker.spendCounts), (Fundings, marker.fundingCounts), (Histories, marker.historyCounts)] $ \(kind, counts) -> do
    let name = show kind
        bytes = recordSize kind
    line (printf "files: %s, records" name) (VU.sum counts)
    line (printf "files: %s, bytes" name) (bytes * VU.sum counts)
    line (printf "files: %s, files" name) (VU.length counts)
    unless (VU.null counts) $ do
      line (printf "files: %s, bytes of the smallest file" name) (bytes * VU.minimum counts)
      line (printf "files: %s, bytes of the largest file" name) (bytes * VU.maximum counts)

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
  forM_ [("reading", cost.reading), ("unmasking", cost.unmasking), ("scanning", cost.scanning), ("routing", cost.routing), ("writing", cost.writing)] $ \(name, part) -> do
    seconds (printf "time: %s, summed over the threads" name) part
    printf "share: %s, of the time of the threads: %.1f%%\n" (name :: String) (100 * part / max 1e-9 threads)
  where
    threads = cost.reading + cost.unmasking + cost.scanning + cost.routing + cost.writing

-- | The options from the arguments, or what is wrong with them.
parseOptions :: [String] -> Either String Options
parseOptions = \case
  folder : index : rest
    | not ("--" `isPrefixOf` folder) && not ("--" `isPrefixOf` index) ->
        go (Options folder index Nothing btc Nothing Nothing False False Nothing Nothing Nothing Nothing Nothing Nothing Nothing) rest
  _ -> Left "the blocks folder or the index folder is missing"
  where
    go options = \case
      [] -> Right options
      "--build" : path : rest -> go options {buildPath = Just path} rest
      "--network" : name : rest -> maybe (Left ("no network " <> name)) (\net -> go options {chosenNetwork = net} rest) (netByName name)
      "--memory" : size : rest | Just bytes <- sizeBytes size -> go options {memoryLimit = Just bytes} rest
      "--step" : n : rest | Just step <- readMaybe n, step `elem` [2, 3, 4, 5 :: Int] -> go options {onlyStep = Just step} rest
      "--delete-spends" : rest -> go options {deleteSpends = True} rest
      "--delete-buckets" : rest -> go options {deleteBuckets = True} rest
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
  "\n\nfirst-build BLOCKS_FOLDER INDEX_FOLDER [--step N] [--build FOLDER] [--network NAME] [--memory SIZE] [--delete-spends] [--delete-buckets]\n\
  \            [--files FIRST-LAST] [--scanners N] [--readers N] [--in-memory N] [--buffer SIZE] [--key-buckets N] [--ranges N]\n\
  \  --step           the one step to run, on what the steps before it left: 2, the scan, 3, the spenders, 4, the addresses,\n\
  \                   which needs steps 3 and 5, or 5, the transaction ids\n\
  \  --build          the folder of the temporary files, instead of the index folder\n\
  \  --network        btc (the default), btctest, btctest4, btcreg, bch, ...\n\
  \  --memory         the memory that the whole program may use: bytes, or with M or G for MiB or GiB\n\
  \  --delete-spends  step 3 deletes the spend records of step 2 when it is complete\n\
  \  --delete-buckets step 4 deletes the funding records and the history records of step 2 when it is complete\n\
  \  --files          the numbers of the first and of the last block file to scan: a measure of step 2, with no marker\n\
  \  --scanners       the block files scanned at once, instead of the count of the plan\n\
  \  --readers        the block files read at once\n\
  \  --in-memory      the block files held in memory at once\n\
  \  --buffer         the bytes of the buffer of a bucket, for each scan\n\
  \  --key-buckets    the buckets of address keys\n\
  \  --ranges         the ranges of heights, at most"
