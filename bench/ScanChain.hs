{-# LANGUAGE OverloadedRecordDot #-}

-- | The scan of the main chain of a node's blocks folder, with its speed
-- and its memory: a tool of the developers, which measures step 2 of the
-- first build with ids only. It maps the chain, scans each block file of
-- the main chain, and prints what it found and what it cost, one fact a
-- line, as @name: value@. It exits with a failure when a block failed.
--
-- > scan-chain BLOCKS_FOLDER [--network NAME] [--workers N] [--memory SIZE] [--files FIRST-LAST]
--
-- The count of workers comes from 'workerCount', with the processors of
-- the runtime (@+RTS -N@) and a budget of memory: @--memory@ is what the
-- whole program may use, and the workers get it less the resident memory
-- after the map. Without it, they get the memory that the system has
-- available after the map (@MemAvailable@ of @\/proc\/meminfo@).
--
-- The peak memory is @VmHWM@ of @\/proc\/self\/status@, the most resident
-- memory of the process. It is read once after the map, then set back to
-- the resident memory of that moment (by writing 5 to
-- @\/proc\/self\/clear_refs@) and read again after the scan: the peak of
-- the scan includes what the map holds.
module Main (main) where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (evaluate)
import Control.Monad (unless)
import Data.Char (isDigit)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe)
import Data.Map.Strict qualified as Map
import GHC.Clock (getMonotonicTime)
import GHC.Stats (RTSStats (..), getRTSStats)
import Haskoin.Block.Common (blockHashToHex)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.BlocksFolder
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.Scan.Chain
import Haskoin.Indexer.Scan.Plan
import Haskoin.Indexer.Scan.Totals
import Haskoin.Network.Constants (btc, netByName)
import Haskoin.Network.Data (Network)
import System.Environment (getArgs)
import System.Exit (die, exitFailure)
import System.IO (hPutStrLn, stderr)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | What the command line asks.
data Options = Options
  { folderPath :: FilePath,
    chosenNetwork :: Network,
    chosenWorkers :: Maybe Int,
    memoryLimit :: Maybe Int,
    fileRange :: Maybe (Int, Int)
  }

main :: IO ()
main = do
  options <- either (die . (<> usage)) pure . parseOptions =<< getArgs
  processors <- getNumCapabilities
  folder <- openBlocksFolder options.chosenNetwork options.folderPath
  ((survey, chain), mapTime) <- timed $ do
    survey <- either (die . show) pure =<< surveyFolder processors folder
    -- Evaluated here, so that the time of the map counts it
    chain <- evaluate (bestChain survey.tree survey.pairing).chain
    _ <- evaluate (length chain)
    pure (survey, chain)
  blockFiles <- length <$> fileNumbers folder BlockFile
  let tip = (last chain).block
      toScan = filter (maybe (const True) inside options.fileRange . (.file)) (filesOfChain chain)
  line "map: block files" blockFiles
  line "map: blocks linked to the first block" (Map.size survey.tree.blocks)
  line "map: main-chain blocks" (length chain)
  line "map: tip height" tip.height
  printf "map: tip hash: %s\n" (blockHashToHex tip.hash)
  seconds "map: seconds" mapTime
  afterMap <- statusBytes "VmRSS"
  line "map: resident bytes after the map" afterMap
  line "map: peak resident bytes" =<< statusBytes "VmHWM"
  budget <- maybe (meminfoBytes "MemAvailable") (pure . subtract afterMap) options.memoryLimit
  let peak = maximum (0 : map filePeak toScan)
      count = fromMaybe (workerCount processors budget peak) options.chosenWorkers
  line "scan: files" (length toScan)
  case toScan of
    first : _ -> line "scan: first file" first.file >> line "scan: last file" (last toScan).file
    [] -> pure ()
  line "scan: processors" processors
  line "scan: memory budget of the workers, bytes" budget
  line "scan: largest peak of one file, bytes" peak
  line "scan: workers" count
  writeFile "/proc/self/clear_refs" "5"
  done <- newIORef (0 :: Int)
  (scan, scanTime) <- timed . scanChain count folder toScan $ \number _ -> do
    finished <- atomicModifyIORef' done (\n -> (n + 1, n + 1))
    hPutStrLn stderr (printf "scanned blk%05d.dat, %d of %d" number finished (length toScan))
  printTotals scan.totals
  seconds "time: seconds" scanTime
  seconds "time: reading, summed over the workers" scan.cost.reading
  seconds "time: unmasking, summed over the workers" scan.cost.unmasking
  seconds "time: scanning, summed over the workers" scan.cost.scanning
  line "speed: bytes read" scan.cost.bytesRead
  printf "speed: GB per second: %.3f\n" (fromIntegral scan.cost.bytesRead / 1e9 / scanTime)
  printf "speed: transactions per second: %.0f\n" (fromIntegral scan.totals.txs / scanTime)
  line "memory: peak resident bytes of the scan" =<< statusBytes "VmHWM"
  stats <- getRTSStats
  line "memory: most memory of the collector, bytes" stats.max_mem_in_use_bytes
  line "memory: most live data, bytes" stats.max_live_bytes
  line "memory: major collections" stats.major_gcs
  seconds "memory: seconds of collection" (fromIntegral stats.gc_elapsed_ns / 1e9)
  unless (null scan.totals.failed) exitFailure
  where
    inside (first, final) number = first <= number && number <= final

-- | The totals of the scan, then each failed block.
printTotals :: Totals -> IO ()
printTotals totals = do
  line "totals: files" totals.files
  line "totals: blocks" totals.blocks
  line "totals: transactions" totals.txs
  line "totals: transactions with a witness" totals.witnessTxs
  line "totals: inputs" totals.inputs
  line "totals: outputs" totals.outputs
  line "totals: bytes" totals.bytes
  line "totals: bytes without witness" totals.baseBytes
  printf "totals: amount of the outputs, satoshis: %d\n" (toInteger totals.amount)
  line "totals: failed blocks" (length totals.failed)
  mapM_ failedLine totals.failed
  where
    failedLine :: FailedBlock -> IO ()
    failedLine b =
      printf
        "failed: height %d hash %s file %d offset %d size %d: %s\n"
        b.height
        (blockHashToHex b.hash)
        b.place.file
        b.place.offset
        b.place.size
        (show b.failure)

-- | A line of a name and a number.
line :: (Integral a) => String -> a -> IO ()
line name value = printf "%s: %d\n" name (toInteger value)

-- | A line of a name and a time.
seconds :: String -> Double -> IO ()
seconds name = printf "%s: %.2f\n" name

-- | The result of an action and the time it took, in seconds.
timed :: IO a -> IO (a, Double)
timed action = do
  start <- getMonotonicTime
  result <- action
  end <- getMonotonicTime
  pure (result, end - start)

-- | A size of @\/proc\/self\/status@, such as @VmHWM@, in bytes.
statusBytes :: String -> IO Int
statusBytes = kibField "/proc/self/status"

-- | A size of @\/proc\/meminfo@, such as @MemAvailable@, in bytes.
meminfoBytes :: String -> IO Int
meminfoBytes = kibField "/proc/meminfo"

-- | The field of a file of @\/proc@ that gives a size in kB, which are
-- KiB: @VmHWM:   1234 kB@.
kibField :: FilePath -> String -> IO Int
kibField file name = do
  content <- readFile file
  case [value | field : value : _ <- map words (lines content), field == name <> ":"] of
    value : _ | Just kib <- readMaybe value -> pure (kib * 1024)
    _ -> die (file <> " has no " <> name)

-- | The options from the arguments, or what is wrong with them.
parseOptions :: [String] -> Either String Options
parseOptions = \case
  folder : rest | not ("--" `isPrefixOf` folder) -> go (Options folder btc Nothing Nothing Nothing) rest
  _ -> Left "the blocks folder is missing"
  where
    go options = \case
      [] -> Right options
      "--network" : name : rest -> maybe (Left ("no network " <> name)) (\net -> go options {chosenNetwork = net} rest) (netByName name)
      "--workers" : n : rest | Just count <- readMaybe n, count > 0 -> go options {chosenWorkers = Just count} rest
      "--memory" : size : rest | Just bytes <- sizeBytes size -> go options {memoryLimit = Just bytes} rest
      "--files" : range : rest
        | (first, '-' : final) <- span isDigit range,
          Just a <- readMaybe first,
          Just b <- readMaybe final ->
            go options {fileRange = Just (a, b)} rest
      argument : _ -> Left ("cannot read the argument " <> argument)

-- | A size in bytes, or in MiB or GiB with the suffix M or G.
sizeBytes :: String -> Maybe Int
sizeBytes size = case span isDigit size of
  (digits, suffix) -> (*) <$> readMaybe digits <*> lookup suffix [("", 1), ("M", 2 ^ (20 :: Int)), ("G", 2 ^ (30 :: Int))]

-- | How to call the program.
usage :: String
usage =
  "\n\nscan-chain BLOCKS_FOLDER [--network NAME] [--workers N] [--memory SIZE] [--files FIRST-LAST]\n\
  \  --network  btc (the default), btctest, btctest4, btcreg, bch, ...\n\
  \  --workers  the block files scanned at once, instead of the count from the memory\n\
  \  --memory   the memory that the whole program may use: bytes, or with M or G for MiB or GiB\n\
  \  --files    the numbers of the first and of the last block file to scan"
