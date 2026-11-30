{-# LANGUAGE OverloadedRecordDot #-}

-- | The scan of the main chain of a node's blocks folder, with its speed
-- and its memory: a tool of the developers, which measures step 2 of the
-- first build. It maps the chain, scans each block file of the main
-- chain, and prints what it found and what it cost, one fact a line, as
-- @name: value@. It exits with a failure when a block failed.
--
-- > scan-chain BLOCKS_FOLDER [--network NAME] [--workers N] [--memory SIZE] [--files FIRST-LAST] [--records | --agree STEP]
--
-- It has three scans:
--
-- * with no other option, the scan of the ids;
-- * with @--records@, the scan with records, which also reads the undo
--   files. The records are counted and left in their arrays: writing them
--   to files is a later step, with a cost of its own;
-- * with @--agree STEP@, no measure: the kernel against the reference in
--   Haskell, on one block in @STEP@ of each file, with their undo records.
--   The reference is slow, so choose few files, or a large step.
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
import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Char (isDigit)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe)
import Data.Vector.Unboxed qualified as VU
import GHC.Clock (getMonotonicTime)
import GHC.Stats (RTSStats (..), getRTSStats)
import Haskoin.Block.Common (BlockHeight, blockHashToHex)
import Haskoin.Indexer.Kernel.Scan (BlockPlace (..), unmask)
import Haskoin.Indexer.Kernel.ScanRecords (BlockJob (..), UndoPlace (..), addressKinds, capacityBytes, scanBlockRecords)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.BlocksFolder
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.Scan.Chain
import Haskoin.Indexer.Scan.Plan
import Haskoin.Indexer.Scan.Reference (scanRecords)
import Haskoin.Indexer.Scan.Totals
import Haskoin.Network.Constants (btc, netByName)
import Haskoin.Network.Data (Network)
import System.Environment (getArgs)
import System.Exit (die, exitFailure)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | What the command line asks.
data Options = Options
  { folderPath :: FilePath,
    chosenNetwork :: Network,
    chosenWorkers :: Maybe Int,
    memoryLimit :: Maybe Int,
    fileRange :: Maybe (Int, Int),
    chosenScan :: Scan
  }

-- | The three scans of the program.
data Scan
  = -- | the scan of the ids
    Ids
  | -- | the scan with records
    Records
  | -- | the kernel against the reference, on one block in this many
    Agree Int

main :: IO ()
main = do
  options <- either (die . (<> usage)) pure . parseOptions =<< getArgs
  processors <- getNumCapabilities
  folder <- openBlocksFolder options.chosenNetwork options.folderPath
  ((survey, chain), mapTime) <- timed $ do
    survey <- either (die . show) pure =<< surveyFolder processors folder
    -- Evaluated here, so that the time of the map counts it
    chain <- evaluate (bestChain survey.tree survey.pairing)
    pure (survey, chain)
  blockFiles <- length <$> fileNumbers folder BlockFile
  let tip = (chainTip chain).block
      toScan = filter (maybe (const True) inside options.fileRange . (.file)) (filesOfChain chain)
  line "map: block files" blockFiles
  line "map: blocks linked to the first block" (linkedCount survey.tree)
  line "map: main-chain blocks" (chainLength chain)
  line "map: tip height" tip.height
  printf "map: tip hash: %s\n" (blockHashToHex tip.hash)
  seconds "map: seconds" mapTime
  afterMap <- statusBytes "VmRSS"
  line "map: resident bytes after the map" afterMap
  line "map: peak resident bytes" =<< statusBytes "VmHWM"
  budget <- maybe (meminfoBytes "MemAvailable") (pure . subtract afterMap) options.memoryLimit
  let peakOf = case options.chosenScan of
        Ids -> filePeak
        Records -> recordsPeak
        -- The two files, each masked and unmasked, and the values of the
        -- reference for one block, which this does not count
        Agree _ -> \blocks -> 2 * (recordsEnd blocks + undoEnd blocks)
      peak = maximum (0 : map peakOf toScan)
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
  let report :: Int -> a -> IO ()
      report number _ = do
        finished <- atomicModifyIORef' done (\n -> (n + 1, n + 1))
        hPutStrLn stderr (printf "scanned blk%05d.dat, %d of %d" number finished (length toScan))
  failed <- case options.chosenScan of
    Ids -> do
      (scan, scanTime) <- timed (scanChain count folder toScan report)
      printTotals scan.totals
      printCost scan.cost scan.totals.txs scanTime
      pure (not (null scan.totals.failed))
    Records -> do
      numbers <- evaluate (firstTxNumbers chain)
      (scan, scanTime) <- timed (scanChainRecords count folder numbers toScan (\_ _ -> pure ()) report)
      printTotals scan.totals.scanned
      printRecords scan.totals
      line "scan: arrays of one file, bytes" (maximum (0 : map (capacityBytes . recordCapacity) toScan))
      printCost scan.cost scan.totals.scanned.txs scanTime
      pure (not (null scan.totals.scanned.failed))
    Agree step -> do
      numbers <- evaluate (firstTxNumbers chain)
      (agreement, scanTime) <- timed (scanFiles count (agreeFile folder numbers step) toScan report)
      printAgreement agreement
      seconds "time: seconds" scanTime
      pure (not (null agreement.differing))
  line "memory: peak resident bytes of the scan" =<< statusBytes "VmHWM"
  line "read: bytes that the program read, the map included" =<< bytesReadSoFar
  stats <- getRTSStats
  line "memory: most memory of the collector, bytes" stats.max_mem_in_use_bytes
  line "memory: most live data, bytes" stats.max_live_bytes
  line "memory: major collections" stats.major_gcs
  seconds "memory: seconds of collection" (fromIntegral stats.gc_elapsed_ns / 1e9)
  when failed exitFailure
  where
    inside (first, final) number = first <= number && number <= final

-- | What a scan cost, and its speed: the bytes of the block files for
-- each second, and with those of the undo files when the scan read them.
printCost :: Cost -> Int -> Double -> IO ()
printCost cost txs scanTime = do
  seconds "time: seconds" scanTime
  seconds "time: reading, summed over the workers" cost.reading
  seconds "time: unmasking, summed over the workers" cost.unmasking
  seconds "time: scanning, summed over the workers" cost.scanning
  line "speed: bytes read" cost.bytesRead
  line "speed: bytes read from the undo files" cost.undoBytesRead
  printf "speed: GB per second: %.3f\n" (fromIntegral cost.bytesRead / 1e9 / scanTime)
  printf "speed: GB per second, with the undo files: %.3f\n" (fromIntegral (cost.bytesRead + cost.undoBytesRead) / 1e9 / scanTime)
  printf "speed: transactions per second: %.0f\n" (fromIntegral txs / scanTime)

-- | What the scan with records adds to the totals: the fees, the count of
-- the records of each kind, and the bytes that they take in the arrays.
-- A transaction takes 16 bytes, for its place and the start of its id, a
-- spend record 20, a funding record 28 and a history record 16.
printRecords :: RecordTotals -> IO ()
printRecords totals = do
  printf "totals: fees, satoshis: %d\n" (toInteger totals.fees)
  line "records: transactions" txs
  line "records: spend records" totals.spends
  line "records: funding records" totals.fundings
  line "records: history records" totals.histories
  line "records: bytes of the transactions" (16 * txs)
  line "records: bytes of the spend records" (20 * totals.spends)
  line "records: bytes of the funding records" (28 * totals.fundings)
  line "records: bytes of the history records" (16 * totals.histories)
  line "records: bytes" bytes
  printf "records: bytes for each byte of block: %.4f\n" (fromIntegral bytes / fromIntegral (max 1 totals.scanned.bytes) :: Double)
  where
    txs = totals.scanned.txs
    bytes = 16 * txs + 20 * totals.spends + 28 * totals.fundings + 16 * totals.histories

-- | The kernel against the reference on blocks of files.
data Agreement = Agreement
  { -- | the blocks that both scanned
    compared :: !Int,
    -- | their transactions
    txs :: !Int,
    -- | the blocks that the kernel refused
    refused :: !Int,
    -- | the heights of the blocks for which the two do not give the same
    -- records, or do not both refuse
    differing :: ![BlockHeight],
    -- | the bytes read from the block and undo files
    fileBytes :: !Int
  }

instance Semigroup Agreement where
  a <> b = Agreement (a.compared + b.compared) (a.txs + b.txs) (a.refused + b.refused) (a.differing <> b.differing) (a.fileBytes + b.fileBytes)

instance Monoid Agreement where
  mempty = Agreement 0 0 0 [] 0

-- | Compares the kernel with the reference on one block in this many of
-- a file, with the numbers of 'firstTxNumbers'. The two files are read
-- whole, up to their last record of the chain.
agreeFile :: BlocksFolder -> VU.Vector Int -> Int -> FileBlocks -> IO Agreement
agreeFile folder numbers step blocks = do
  blockBytes <- start BlockFile (recordsEnd blocks)
  undoBytes <- start UndoFile (undoEnd blocks)
  let jobs = [job | (index, job) <- zip [0 :: Int ..] (fileJobs numbers blocks), index `mod` step == 0]
      one job =
        let kernel = scanBlockRecords (addressKinds folder.network) job blockBytes undoBytes
            reference = scanRecords folder.network job.block.txCount job.height job.firstTx job.previous job.merkleRoot (part job.block.offset job.block.size blockBytes) (undoRecord undoBytes <$> job.undo)
         in Agreement
              { compared = 1,
                txs = job.block.txCount,
                refused = either (const 1) (const 0) kernel,
                differing = [job.height | either (const Nothing) Just kernel /= either (const Nothing) Just reference],
                fileBytes = 0
              }
  agreement <- evaluate (foldl' (\total job -> let next = total <> one job in length next.differing `seq` next) mempty jobs)
  pure (agreement <> mempty {fileBytes = BS.length blockBytes + BS.length undoBytes})
  where
    start kind size = unmask folder.key 0 . BS.take size <$> BS.readFile (folder.path </> fileName kind blocks.file)
    part offset size = BS.take size . BS.drop offset
    -- The undo data, then its checksum of 32 bytes
    undoRecord :: ByteString -> UndoPlace -> ByteString
    undoRecord bytes place = part place.offset (place.size + 32) bytes

-- | What the comparison found, then each block that differs.
printAgreement :: Agreement -> IO ()
printAgreement agreement = do
  line "agree: blocks compared" agreement.compared
  line "agree: transactions of these blocks" agreement.txs
  line "agree: blocks that the kernel refused" agreement.refused
  line "agree: blocks that differ" (length agreement.differing)
  mapM_ (line "differs: height") agreement.differing
  line "agree: bytes read" agreement.fileBytes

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

-- | The bytes that the process read so far, from files and from anything
-- else: @rchar@ of @\/proc\/self\/io@. For the account of what a run
-- reads from the files of a node.
bytesReadSoFar :: IO Int
bytesReadSoFar = do
  content <- readFile "/proc/self/io"
  case [value | ["rchar:", value] <- map words (lines content)] of
    value : _ | Just bytes <- readMaybe value -> pure bytes
    _ -> die "/proc/self/io has no rchar"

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
  folder : rest | not ("--" `isPrefixOf` folder) -> go (Options folder btc Nothing Nothing Nothing Ids) rest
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
      "--records" : rest -> go options {chosenScan = Records} rest
      "--agree" : n : rest | Just step <- readMaybe n, step > 0 -> go options {chosenScan = Agree step} rest
      argument : _ -> Left ("cannot read the argument " <> argument)

-- | A size in bytes, or in MiB or GiB with the suffix M or G.
sizeBytes :: String -> Maybe Int
sizeBytes size = case span isDigit size of
  (digits, suffix) -> (*) <$> readMaybe digits <*> lookup suffix [("", 1), ("M", 2 ^ (20 :: Int)), ("G", 2 ^ (30 :: Int))]

-- | How to call the program.
usage :: String
usage =
  "\n\nscan-chain BLOCKS_FOLDER [--network NAME] [--workers N] [--memory SIZE] [--files FIRST-LAST] [--records | --agree STEP]\n\
  \  --network  btc (the default), btctest, btctest4, btcreg, bch, ...\n\
  \  --workers  the block files scanned at once, instead of the count from the memory\n\
  \  --memory   the memory that the whole program may use: bytes, or with M or G for MiB or GiB\n\
  \  --files    the numbers of the first and of the last block file to scan\n\
  \  --records  the scan with records, which also reads the undo files\n\
  \  --agree    no measure: the kernel against the reference, on one block in STEP of each file"
