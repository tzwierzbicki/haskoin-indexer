{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | Step 2 of the first build on a node's blocks folder, with what it
-- cost: a tool of the developers. It maps the chain, plans the step for
-- the processors of the runtime (@+RTS -N@) and a budget of memory, runs
-- it, and prints the plan, the files that it wrote and its cost, one
-- fact a line, as @name: value@. It exits with a failure when the step
-- stopped.
--
-- > first-build BLOCKS_FOLDER INDEX_FOLDER [--build FOLDER] [--network NAME] [--memory SIZE] [--files FIRST-LAST] [--scanners N] [--readers N] [--in-memory N] [--buffer SIZE] [--key-buckets N] [--ranges N]
--
-- @--memory@ is what the whole program may use: the step gets it less
-- the resident memory after the map. Without it, the step gets half of
-- the memory that the system has available after the map
-- (@MemAvailable@ of @\/proc\/meminfo@), and leaves the rest to the
-- pages of the files.
--
-- @--files@ scans some block files only, for a measure: the step then
-- writes no marker, and the flat files still have the size of the whole
-- chain. The six options after it replace a number of the plan, to
-- compare plans.
--
-- The program deletes nothing when it is done: the files of the step
-- stay in the two folders. A run with no @--files@ that finds the marker
-- of the chain there does nothing.
--
-- The peak memory is @VmHWM@ of @\/proc\/self\/status@, set back after
-- the map as @scan-chain@ does. The open files are counted in
-- @\/proc\/self\/fd@ each time a block file is done.
module Main (main) where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (evaluate)
import Control.Monad (forM_, unless)
import Data.Char (isDigit)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe)
import Data.Vector.Unboxed qualified as VU
import GHC.Stats (RTSStats (..), getRTSStats)
import Haskoin.Block.Common (blockHashToHex)
import Haskoin.Indexer.Build.Scan
import Haskoin.Indexer.Build.ScanFiles
import Haskoin.Indexer.Build.ScanPlan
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
    fileRange :: Maybe (Int, Int),
    -- | the numbers that replace those of the plan
    chosenScanners :: Maybe Int,
    chosenReaders :: Maybe Int,
    chosenInMemory :: Maybe Int,
    chosenBuffer :: Maybe Int,
    chosenKeyBuckets :: Maybe Int,
    chosenRanges :: Maybe Int
  }

main :: IO ()
main = do
  options <- either (die . (<> usage)) pure . parseOptions =<< getArgs
  processors <- getNumCapabilities
  folder <- openBlocksFolder options.chosenNetwork options.folderPath
  ((survey, chain), mapTime) <- timed $ do
    survey <- either (die . show) pure =<< surveyFolder processors folder
    chain <- evaluate (bestChain survey.tree survey.pairing)
    pure (survey, chain)
  let tip = (chainTip chain).block
      doubts = survey.pairing.doubts
  line "map: main-chain blocks" (chainLength chain)
  line "map: tip height" tip.height
  printf "map: tip hash: %s\n" (blockHashToHex tip.hash)
  line "map: doubts" (length doubts)
  seconds "map: seconds" mapTime
  afterMap <- statusBytes "VmRSS"
  line "map: resident bytes after the map" afterMap
  available <- meminfoBytes "MemAvailable"
  limit <- raiseOpenFiles
  open <- openFiles
  numbers <- evaluate (firstTxNumbers chain)
  let machine = Machine {processors, memory = maybe (available `div` 2) (subtract afterMap) options.memoryLimit, openFiles = limit - open}
      files = filesOfChain chain
      size = chainSize numbers files
      estimate = estimateRecords size
      planned = planScan machine size numbers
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
      folders = ScanFolders options.indexPath (fromMaybe options.indexPath options.buildPath)
      toScan = filter (maybe (const True) inside options.fileRange . (.file)) files
  line "machine: processors" machine.processors
  line "machine: memory budget of the step, bytes" machine.memory
  line "machine: files that the step may open" machine.openFiles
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
  writeFile "/proc/self/clear_refs" "5"
  progress <- newIORef (0 :: Int, 0 :: Int)
  let report number = do
        opened <- openFiles
        (finished, _) <- atomicModifyIORef' progress (\(n, most) -> let next = (n + 1, max most opened) in (next, next))
        hPutStrLn stderr (printf "scanned blk%05d.dat, %d of %d" number finished (length toScan))
  (result, time) <- timed $ case options.fileRange of
    Nothing -> scanWithPlan plan folders folder chain doubts report
    Just _ -> scanPart plan folders folder chain doubts toScan report
  peak <- statusBytes "VmHWM"
  case result of
    Left failure -> putStrLn ("failed: " <> describeFailure failure) >> exitFailure
    Right done -> do
      printMarker done.marker
      case done.cost of
        Nothing -> putStrLn "scan: nothing to do, the marker of this chain is there"
        Just cost -> printCost cost time
  line "memory: peak resident bytes" peak
  line "memory: peak resident bytes, less those after the map" (peak - afterMap)
  line "files: most open files" . snd =<< readIORef progress
  line "read: bytes that the program read, the map included" =<< bytesReadSoFar
  stats <- getRTSStats
  line "memory: most memory of the collector, bytes" stats.max_mem_in_use_bytes
  seconds "memory: seconds of collection" (fromIntegral stats.gc_elapsed_ns / 1e9)
  where
    inside (first, final) number = first <= number && number <= final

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
printCost :: ScanCost -> Double -> IO ()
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
        go (Options folder index Nothing btc Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing) rest
  _ -> Left "the blocks folder or the index folder is missing"
  where
    go options = \case
      [] -> Right options
      "--build" : path : rest -> go options {buildPath = Just path} rest
      "--network" : name : rest -> maybe (Left ("no network " <> name)) (\net -> go options {chosenNetwork = net} rest) (netByName name)
      "--memory" : size : rest | Just bytes <- sizeBytes size -> go options {memoryLimit = Just bytes} rest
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
  "\n\nfirst-build BLOCKS_FOLDER INDEX_FOLDER [--build FOLDER] [--network NAME] [--memory SIZE] [--files FIRST-LAST]\n\
  \            [--scanners N] [--readers N] [--in-memory N] [--buffer SIZE] [--key-buckets N] [--ranges N]\n\
  \  --build        the folder of the temporary files, instead of the index folder\n\
  \  --network      btc (the default), btctest, btctest4, btcreg, bch, ...\n\
  \  --memory       the memory that the whole program may use: bytes, or with M or G for MiB or GiB\n\
  \  --files        the numbers of the first and of the last block file to scan: a measure, with no marker\n\
  \  --scanners     the block files scanned at once, instead of the count of the plan\n\
  \  --readers      the block files read at once\n\
  \  --in-memory    the block files held in memory at once\n\
  \  --buffer       the bytes of the buffer of a bucket, for each scan\n\
  \  --key-buckets  the buckets of address keys\n\
  \  --ranges       the ranges of heights, at most"
