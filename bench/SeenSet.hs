{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The seen set of wallet mode ("Haskoin.Indexer.Wallet.Seen.Writer"),
-- built fold by fold from the outputs of a chain, then checked: a tool of
-- the developers. It prints one fact a line, as @name: value@.
--
-- > seen-set keys BLOCKS INDEX [--network NAME] [--from HEIGHT] [--to HEIGHT] [--fold N] [--workers N]
-- > seen-set build FOLDER [--width BITS] [--fan-in N] [--flush-share N] [--part-bytes BYTES] [--fold-keys N] [--join N] [--every N] [--fold-log FILE]
-- > seen-set check FOLDER INDEX [--checks N] [--probes N] [--seed N] [--walk BYTES]
--
-- @keys@ scans the blocks of the chain of an index, from the height of
-- @--from@, 0 when none, up to the height of @--to@ if it is lower than
-- the last of the index, from the node's
-- files in the folder BLOCKS, with the scanner of the first build, and
-- writes to its standard output the address keys of the outputs of each
-- fold of 144 blocks, in the order of the chain: for each fold, the
-- height of its last block and the count of its keys, 4 bytes each, most
-- significant first, then the keys, 12 bytes each.
--
-- @build@ reads them from its standard input, in pieces of 65,536 keys,
-- and adds each fold to the seen set in FOLDER, then makes every step of
-- a merge that is due, and commits each change in the manifest of the
-- set alone. The options of the policy
-- ("Haskoin.Indexer.Wallet.Seen.State") are those of the indexer when
-- none is given, and so is the width of the fingerprints, @--width@, 48
-- to 96 bits: a FOLDER that holds a set keeps the width of its manifest.
-- With @--join N@, one fold of the set takes N folds of the input, for
-- larger first runs. The runs of a fold are written as many at once as
-- the indexer writes on as many cores as @+RTS -N@ gives
-- ('Haskoin.Indexer.Wallet.Seen.Writer.runsAtOnce').
-- A FOLDER that holds a set goes on from it: the keys of the last folds
-- of a chain, given again to a copy of its set, measure what following
-- the chain writes once the set is whole. @--fold-log FILE@ adds a line
-- to FILE for each fold: the height of its last block, its keys, the
-- fingerprints of its run and the bytes of its file. The two run as
-- two programs, @keys ... | build ...@, so that the time, the memory and
-- the writes of @build@ are those of the seen set alone. It prints a line
-- of progress every so many folds, and at the end: the size of the set,
-- the largest bytes of the folder at any time, the bytes written, the
-- slowest fold and step, the time spent and the largest resident memory,
-- and the bytes written by the folds and by the merges into each tier.
--
-- @check@ checks a set that @build@ made from the chain of the index of
-- the folder INDEX, at the width that its manifest gives: the time and
-- the reads of a check of one key, with and without the pages of the set
-- in the cache of the system; a check of 100,001 keys at once, both
-- ways; that the set holds every address key of the address file of the
-- index, or of its first bytes with @--walk@; and the false alarms of
-- random keys against the share of fingerprints that the set holds.
module Main (main) where

import Control.Concurrent (forkIO, getNumCapabilities)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.QSem (newQSem, signalQSem, waitQSem)
import Control.Exception (bracket, evaluate)
import Control.Monad (foldM, forM, forM_, replicateM_, when)
import Data.Bits (shiftL, shiftR, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Short (fromShort, toShort)
import Data.ByteString.Unsafe (unsafeIndex)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word64, Word8)
import Foreign.Ptr (plusPtr)
import Foreign.Storable (pokeByteOff)
import GHC.Clock (getMonotonicTime)
import GHC.Stats (RTSStats (..), getRTSStats)
import Haskoin.Block.Common (BlockHeader (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), blockAt, blocksTable)
import Haskoin.Indexer.Files.Manifest (Manifest (..), decodeManifest)
import Haskoin.Indexer.Files.UndoGroups (buildGroupSize)
import Haskoin.Indexer.Kernel.Scan (BlockPlace (..))
import Haskoin.Indexer.Kernel.ScanRecords (BlockJob (..), UndoPlace (..), addressKinds, scanBlockRecords)
import Haskoin.Indexer.Networks (networkNamed)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder, readBlock, readUndo)
import Haskoin.Indexer.Node.UndoFiles (checksumSize)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Scan.BuildRecord (BlockRecords (..), FundingRecord (..))
import Haskoin.Indexer.Wallet.Seen.Coder (Width, defaultWidth, fingerprintsOf, mergeFingerprints, widthBits, widthBytes, widthOfBits)
import Haskoin.Indexer.Wallet.Seen.Snapshot
import Haskoin.Indexer.Wallet.Seen.State
import Haskoin.Indexer.Wallet.Seen.Writer
import Haskoin.Network.Constants (SomeNetwork (..), btc, withNetwork)
import Haskoin.Network.Data (Network)
import Measure (line, seconds, statusBytes, timed)
import Sediment.Vlq (vlqAt)
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.Environment (getArgs)
import System.Exit (die)
import System.FilePath ((</>))
import System.IO (BufferMode (LineBuffering), Handle, IOMode (ReadMode), hFlush, hSetBinaryMode, hSetBuffering, hTell, stdin, stdout, withBinaryFile)
import System.Posix.Fcntl (Advice (AdviceDontNeed), fileAdvise)
import System.Posix.Files (fileSize, getFileStatus)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import Text.Printf (printf)

main :: IO ()
main = do
  arguments <- getArgs
  -- Each line of the reports reaches a log at once, also when a limit
  -- stops the program; the keys are bytes, written in large pieces
  let report = (hSetBuffering stdout LineBuffering >>)
  case arguments of
    "keys" : blocks : index : rest -> keys blocks index (options rest)
    "build" : folder : rest -> report (build folder (options rest))
    "check" : folder : index : rest -> report (check folder index (options rest))
    _ -> die usage
  where
    usage = "seen-set (keys BLOCKS INDEX [--network NAME] [--from HEIGHT] [--to HEIGHT] [--fold N] [--workers N] | build FOLDER [--width BITS] [--fan-in N] [--flush-share N] [--part-bytes BYTES] [--fold-keys N] [--join N] [--every N] [--fold-log FILE] | check FOLDER INDEX [--checks N] [--probes N] [--seed N] [--walk BYTES])"

-- | The options of the command line, by name, without their dashes.
options :: [String] -> Map.Map String String
options = \case
  ('-' : '-' : name) : value : rest -> Map.insert name value (options rest)
  _ -> Map.empty

-- | An option that is a number, or its default.
number :: Map.Map String String -> String -> Int -> Int
number given name fallback = maybe fallback read (Map.lookup name given)

-- | The width of the option @--width@, that of the indexer when none.
widthOption :: Map.Map String String -> IO Width
widthOption given = maybe (die "--width is 48 to 96 in whole bytes") pure (widthOfBits (number given "width" (widthBits defaultWidth)))

-- * The keys of the folds

-- | Writes the keys of the outputs of each fold to the standard output:
-- see the head of the module. Several folds are scanned at once, and
-- written in their order.
keys :: FilePath -> FilePath -> Map.Map String String -> IO ()
keys blocksPath index given = do
  chosen <-
    maybe (die "no such network") pure $
      maybe (Just (SomeNetwork btc)) networkNamed (Map.lookup "network" given)
  -- The network of the options is opened here, once: the scan is typed by it
  withNetwork chosen (\network -> keysOn network blocksPath index given)

-- | 'keys', on the node's files of a network.
keysOn :: Network n -> FilePath -> FilePath -> Map.Map String String -> IO ()
keysOn network blocksPath index given = do
  folder <- openBlocksFolder network blocksPath
  manifest <- either die pure . decodeManifest =<< BS.readFile (index </> "manifest")
  let count = min (number given "to" maxBound) (fromIntegral manifest.height) + 1
  table <- either die pure . blocksTable count =<< BS.readFile (index </> "blocks.dat")
  workers <- maybe getNumCapabilities (pure . read) (Map.lookup "workers" given)
  let foldSize = number given "fold" 144
      from = number given "from" 0
      folds = V.fromList [(start, min count (start + foldSize) - 1) | start <- [from, from + foldSize .. count - 1]]
      kinds = addressKinds network
      scanFold (first, final) = fmap BS.concat . forM [first .. final] $ \height -> do
        entry <- maybe (die ("no block at height " <> show height)) pure (blockAt table (fromIntegral height))
        bytes <- readBlock folder entry.block
        undo <- maybe (pure BS.empty) (readUndo folder) entry.undo
        let job =
              BlockJob
                { block = BlockPlace 0 (BS.length bytes) (fromIntegral entry.txCount),
                  undo = UndoPlace 0 (BS.length undo - checksumSize) <$ entry.undo,
                  height = fromIntegral height,
                  firstTx = fromIntegral entry.firstTx,
                  previous = entry.header.prev,
                  merkleRoot = entry.header.merkle
                }
        records <- either (\failure -> die ("the scan refuses block " <> show height <> ": " <> show failure)) pure (scanBlockRecords kinds buildGroupSize job bytes undo)
        evaluate (BS.concat [fromShort key | FundingRecord {key = AddressKey key} <- VS.toList records.fundings])
  -- Each fold has a slot; a worker takes the next fold once fewer than
  -- twice as many folds as workers wait to be written
  slots <- V.replicateM (V.length folds) newEmptyMVar
  next <- newIORef 0
  ahead <- newQSem (2 * workers)
  let worker = do
        waitQSem ahead
        index' <- atomicModifyIORef' next (\i -> (i + 1, i))
        if index' >= V.length folds
          then signalQSem ahead
          else scanFold (folds V.! index') >>= putMVar (slots V.! index') >> worker
  replicateM_ workers (forkIO worker)
  hSetBinaryMode stdout True
  forM_ (V.zip folds slots) $ \((_, final), slot) -> do
    bytes <- takeMVar slot
    BS.hPut stdout (word32 final <> word32 (BS.length bytes `div` 12) <> bytes)
    signalQSem ahead
  hFlush stdout

-- | A number in 4 bytes, most significant first.
word32 :: Int -> ByteString
word32 n = BS.pack [fromIntegral (n `shiftR` s) | s <- [24, 16, 8, 0]]

-- | The head of a fold of the standard input: the height of its last
-- block and the count of its keys, which follow it.
data FoldHead = FoldHead {height :: !Int, keyCount :: !Int}

-- | The head of the next fold of the standard input, or 'Nothing' at
-- its end.
readHead :: Handle -> IO (Maybe FoldHead)
readHead handle = do
  header <- BS.hGet handle 8
  let numberAt at = foldl (\n i -> n `shiftL` 8 .|. fromIntegral (unsafeIndex header (at + i))) 0 [0 .. 3]
  pure (if BS.length header < 8 then Nothing else Just FoldHead {height = numberAt 0, keyCount = numberAt 4})

-- | Gives so many keys of the standard input in pieces of 65,536 keys at
-- most, so that the build never holds the keys of a whole fold.
feedKeys :: Handle -> Int -> Pieces
feedKeys handle count feed
  | count <= 0 = pure (Right ())
  | otherwise = do
      let now = min count 65536
      bytes <- BS.hGet handle (12 * now)
      if BS.length bytes < 12 * now
        then pure (Left "the keys of a fold end before their count")
        else feed bytes >>= either (pure . Left) (const (feedKeys handle (count - now) feed))

-- * The build

-- | What the build measured so far.
data Totals = Totals
  { folds :: !Int,
    -- | the height of the last block of the last fold
    height :: !Int,
    keysIn :: !Int,
    -- | the time of the folds, then of the steps, with their commits
    foldTime :: !Double,
    stepTime :: !Double,
    steps :: !Int,
    flushes :: !Int,
    -- | the slowest fold, at the height of its last block
    slowestFold :: !(AtHeight Double),
    -- | the slowest step, at the height of the fold before it
    slowestStep :: !(AtHeight Double),
    -- | the slowest fold with the steps after it
    slowestTurn :: !(AtHeight Double),
    -- | the largest bytes of the folder, and the height then
    peak :: !(AtHeight Int),
    -- | the bytes of the files written, and of the manifests
    written :: !Int,
    -- | the bytes of the files written, by what wrote them
    byKind :: !(Map.Map String Int),
    -- | the fingerprints of the runs that the folds wrote
    foldFingerprints :: !Int
  }

-- | A largest value, and the height of the chain when it came. Its fields
-- are strict, as are those of every record that the benchmark keeps
-- from fold to fold: a lazy field would hold what its value is computed
-- from, such as the keys of a fold, to the end.
data AtHeight a = AtHeight {value :: !a, at :: !Int}
  deriving (Eq, Ord)

-- | Builds the seen set of the folds of the standard input in a folder:
-- see the head of the module.
build :: FilePath -> Map.Map String String -> IO ()
build folder given = do
  width <- widthOption given
  createDirectoryIfMissing True folder
  let policy =
        defaultPolicy
          { fanIn = number given "fan-in" defaultPolicy.fanIn,
            flushShare = number given "flush-share" defaultPolicy.flushShare,
            partBytes = number given "part-bytes" defaultPolicy.partBytes,
            foldKeys = number given "fold-keys" defaultPolicy.foldKeys
          }
      every = number given "every" 500
      joined = number given "join" 1
      foldLog = Map.lookup "fold-log" given
  state <- either die pure =<< readAlone width folder
  writer <- either die pure =<< openWriter policy folder state
  atOnce <- runsAtOnce <$> getNumCapabilities
  totals <- newIORef (Totals 0 0 0 0 0 0 0 (AtHeight 0 0) (AtHeight 0 0) (AtHeight 0 0) (AtHeight 0 0) 0 Map.empty 0)
  hSetBinaryMode stdin True
  start <- getMonotonicTime
  let ignore _ = pure ()
      -- Writes a change, measures the folder before it drops anything,
      -- commits it and deletes what it dropped
      commit height kind w change = do
        bytes <- folderBytes folder
        manifestBytes <- pure (BS.length (encodeState change.state))
        modifyIORef' totals (\t -> t {peak = max t.peak (AtHeight bytes height), written = t.written + addedBytes change + manifestBytes, byKind = Map.insertWith (+) (kind change) (addedBytes change) t.byKind})
        commitAlone folder change.state
        applyChange w change ignore
      stepAll height w = do
        (result, time) <- timed (writeStep 1 w ignore >>= either die pure >>= traverse (commit height stepKind w))
        case result of
          Nothing -> pure (w, 0)
          Just w' -> do
            modifyIORef' totals (\t -> t {stepTime = t.stepTime + time, steps = t.steps + 1, flushes = t.flushes + fromEnum (flushStarted w w'), slowestStep = max t.slowestStep (AtHeight time height)})
            (w'', rest) <- stepAll height w'
            pure (w'', time + rest)
      foldKind = const "the runs of the folds"
      loop w =
        readHead stdin >>= \case
          Nothing -> pure w
          Just first -> do
            -- The keys of this fold and of so many more of the input,
            -- given in pieces; the head of the last one read, with the
            -- keys of all
            joinedHead <- newIORef first
            let more left feed =
                  whenRight (left > 1) $
                    readHead stdin >>= \case
                      Nothing -> pure (Right ())
                      Just next -> do
                        modifyIORef' joinedHead (\h -> FoldHead {height = next.height, keyCount = h.keyCount + next.keyCount})
                        feedKeys stdin next.keyCount feed >>= either (pure . Left) (const (more (left - 1) feed))
                pieces feed = feedKeys stdin first.keyCount feed >>= either (pure . Left) (const (more joined feed))
            (w', time) <- timed $ do
              change <- writeFold atOnce w pieces ignore >>= either die pure
              FoldHead {height, keyCount} <- readIORef joinedHead
              modifyIORef' totals (\t -> t {foldFingerprints = t.foldFingerprints + addedCount change})
              forM_ foldLog $ \file -> appendFile file (unwords (map show [height, keyCount, addedCount change, addedBytes change]) <> "\n")
              commit height foldKind w change
            FoldHead {height, keyCount} <- readIORef joinedHead
            (w'', stepsTime) <- stepAll height w'
            t <- readIORef totals
            let t' = t {folds = t.folds + 1, height, keysIn = t.keysIn + keyCount, foldTime = t.foldTime + time, slowestFold = max t.slowestFold (AtHeight time height), slowestTurn = max t.slowestTurn (AtHeight (time + stepsTime) height)}
            modifyIORef' totals (const t')
            when (t'.folds `mod` every == 0) (progress folder start t' (writerState w''))
            loop w''
  final <- loop writer
  end <- getMonotonicTime
  t <- readIORef totals
  progress folder start t (writerState final)
  let state' = writerState final
  line "final: folds" t.folds
  line "final: keys of the outputs" t.keysIn
  line "final: bytes of the set" (stateBytes state')
  line "final: runs" (length state'.runs)
  line "final: files" (fileCount state')
  line "final: fingerprints in the files (a fingerprint of two runs counts twice)" (sum [file.count | run <- state'.runs, file <- run.files])
  line "final: bytes of the tables of first fingerprints, in memory" (sum (map BS.length (Map.elems (writerTables final))))
  line "final: largest bytes of the folder" t.peak.value
  line "final: height at the largest bytes of the folder" t.peak.at
  line "final: bytes written, files and manifests" t.written
  forM_ (Map.toList t.byKind) $ \(kind, bytes) -> line ("final: bytes written by " <> kind) bytes
  line "final: fingerprints of the runs of the folds (each once in its fold)" t.foldFingerprints
  line "final: steps of merges" t.steps
  line "final: flushes into the base" t.flushes
  seconds "final: time of the folds (s)" t.foldTime
  seconds "final: time of the steps of merges (s)" t.stepTime
  seconds "final: time in all, with the waits for the keys (s)" (end - start)
  seconds "final: slowest fold (s)" t.slowestFold.value
  line "final: height of the slowest fold" t.slowestFold.at
  seconds "final: slowest step (s)" t.slowestStep.value
  line "final: height of the slowest step" t.slowestStep.at
  seconds "final: slowest fold with the steps after it (s)" t.slowestTurn.value
  line "final: height of the slowest fold with its steps" t.slowestTurn.at
  line "final: bytes written to the drive, write_bytes of /proc/self/io" =<< ioField "write_bytes"
  stats <- getRTSStats
  line "final: largest live data of the heap (bytes)" stats.max_live_bytes
  line "final: largest resident memory (bytes)" =<< statusBytes "VmHWM"

-- | What a step wrote into: the tier of the run of its file.
stepKind :: Change -> String
stepKind change = case [run.tier | run <- change.state.runs, file <- run.files, file.name `elem` map fst change.added] of
  Base : _ -> "the steps of the flushes into the base"
  Fresh tier : _ -> "the merges into tier " <> show tier
  [] -> "the steps that wrote no file"

-- | The fingerprints of the files that a change wrote.
addedCount :: Change -> Int
addedCount change = sum [file.count | run <- change.state.runs, file <- run.files, file.name `elem` map fst change.added]

-- | An action when a condition holds, else no failure.
whenRight :: Bool -> IO (Either String ()) -> IO (Either String ())
whenRight condition action = if condition then action else pure (Right ())

-- | Whether a step started a flush: its writer had no merge, and the next
-- one has a merge into the base, or a new base.
flushStarted :: Writer -> Writer -> Bool
flushStarted before after = (writerState before).merging == Nothing && (writerState after).nextRun > (writerState before).nextRun && any (\run -> run.tier == Base && run.number == (writerState before).nextRun) (writerState after).runs

-- | A line of progress.
progress :: FilePath -> Double -> Totals -> SeenState -> IO ()
progress folder start t state = do
  now <- getMonotonicTime
  bytes <- folderBytes folder
  rss <- statusBytes "VmRSS"
  printf
    "progress: height %d folds %d runs %d files %d set %d folder %d peak %d written %d busy %.1f s elapsed %.1f s resident %d\n"
    t.height
    t.folds
    (length state.runs)
    (fileCount state)
    (stateBytes state)
    bytes
    t.peak.value
    t.written
    (t.foldTime + t.stepTime)
    (now - start)
    rss
  hFlush stdout

-- | The bytes of the files of a folder.
folderBytes :: FilePath -> IO Int
folderBytes folder = do
  names <- listDirectory folder
  sum <$> mapM (fmap (fromIntegral . fileSize) . getFileStatus . (folder </>)) names

-- | A field of @\/proc\/self\/io@, in bytes.
ioField :: String -> IO Int
ioField name = do
  content <- readFile "/proc/self/io"
  pure $ case [read value | [field, value] <- map words (lines content), field == name <> ":"] of
    value : _ -> value
    [] -> 0

-- * The checks

-- | Checks a set: see the head of the module.
check :: FilePath -> FilePath -> Map.Map String String -> IO ()
check folder index given = do
  -- The width of the set, from its manifest: fingerprints of another
  -- width would be other numbers
  state <- either die pure =<< readAlone defaultWidth folder
  let width = state.width
  writer <- either die pure =<< openWriter defaultPolicy folder state
  let checks = number given "checks" 200
      seed = fromIntegral (number given "seed" 1)
  line "set: files" (fileCount state)
  line "set: runs" (length state.runs)
  line "set: bytes of the tables of first fingerprints" (sum (map BS.length (Map.elems (writerTables writer))))
  -- Keys that the set holds: the first key of blocks of the address
  -- file, each copied out at once, so that the table of the address file
  -- is not held through the checks
  firstKeys <- BS.readFile (index </> "addresses.keys")
  let entries = BS.length firstKeys `div` 18
  heldKeys <- forM [0 .. checks - 1] $ \i -> evaluate (AddressKey (toShort (BS.take 12 (BS.drop (18 * (i * (entries `div` checks))) firstKeys))))
  let random = map (AddressKey . toShort) (randomKeys seed checks)
  forM_ [("held", heldKeys), ("random", random)] $ \(kind, keys') -> do
    forM_ [True, False] $ \cold -> do
      results <- forM keys' $ \key -> do
        when cold (dropPages folder)
        (snapshot, readsSoFar) <- countedSnapshot width writer
        (answer, time) <- timed (isSeen snapshot key)
        reads' <- readsSoFar
        closeSnapshot snapshot
        either die (const (evaluate (OneCheck time reads'))) answer
      let times = sort (map (.took) results)
          reads'' = map (.blocksRead) results
          label = printf "check of one %s key, %s" (kind :: String) (if cold then "cold" else "warm") :: String
      printf "%s: mean %.3f ms median %.3f ms largest %.3f ms, reads mean %.2f largest %d\n" label (1000 * sum times / fromIntegral checks) (1000 * times !! (checks `div` 2)) (1000 * last times) (fromIntegral (sum reads'') / fromIntegral checks :: Double) (maximum reads'')
  -- A batch of 100,001 random keys
  forM_ [True, False] $ \cold -> do
    when cold (dropPages folder)
    snapshot <- openSnapshot writer
    (answer, time) <- timed (seenAmong snapshot (map (AddressKey . toShort) (randomKeys (seed + 1) 100001)))
    closeSnapshot snapshot
    seenCount <- either die (pure . length) answer
    printf "check of 100,001 random keys, %s: %.1f ms, seen %d\n" (if cold then "cold" else "warm" :: String) (1000 * time) seenCount
  allKeys width writer index (number given "walk" maxBound)
  falseAlarms width writer (number given "probes" 100000000) seed
  line "largest resident memory (bytes)" =<< statusBytes "VmHWM"

-- | A snapshot of a writer whose reads are counted, and the count of its
-- reads so far.
countedSnapshot :: Width -> Writer -> IO (Snapshot, IO Int)
countedSnapshot width writer = do
  plain <- openSnapshot writer
  count <- newIORef 0
  let counted file = file {file = File {size = file.file.size, range = \offset bytes -> modifyIORef' count (+ 1) >> file.file.range offset bytes}}
  pure (snapshotOf width (map counted (snapshotFiles plain)) (closeSnapshot plain), readIORef count)

-- | Drops the pages of the files of a folder from the cache of the system.
dropPages :: FilePath -> IO ()
dropPages folder = do
  names <- listDirectory folder
  forM_ names $ \name -> bracket (openFd (folder </> name) ReadOnly defaultFileFlags) closeFd (\fd -> fileAdvise fd 0 0 AdviceDontNeed)

-- | A check of one key: its time, and the blocks that it read.
data OneCheck = OneCheck {took :: !Double, blocksRead :: !Int}

-- | What the walk of the address file found so far.
data Walked = Walked
  { -- | the keys of the records
    keysOfFile :: !Int,
    -- | their distinct fingerprints
    distinctKeys :: !Int,
    -- | the fingerprints that the set does not hold
    keysMissing :: !Int
  }

instance Semigroup Walked where
  a <> b = Walked (a.keysOfFile + b.keysOfFile) (a.distinctKeys + b.distinctKeys) (a.keysMissing + b.keysMissing)

instance Monoid Walked where
  mempty = Walked 0 0 0

-- | What the probes of random fingerprints found so far.
data Probed = Probed
  { -- | the distinct fingerprints of the set in the slices probed
    held :: !Int,
    -- | the distinct random fingerprints
    probed :: !Int,
    -- | the random fingerprints that the set holds
    found :: !Int
  }

instance Semigroup Probed where
  a <> b = Probed (a.held + b.held) (a.probed + b.probed) (a.found + b.found)

instance Monoid Probed where
  mempty = Probed 0 0 0

-- | The fingerprints that the files of a snapshot hold from a fingerprint
-- to before another, each once.
unionIn :: Width -> Snapshot -> Integer -> Integer -> IO ByteString
unionIn width snapshot low high = do
  pieces <- forM (snapshotFiles snapshot) $ \file ->
    if partHigh width file.part <= low || partLow width file.part >= high
      then pure BS.empty
      else either die pure =<< fingerprintsIn width file.table file.file low high
  either die pure (mergeFingerprints width pieces)

-- | The count of fingerprints in an array of a width.
countOf :: Width -> ByteString -> Int
countOf width bytes = BS.length bytes `div` widthBytes width

-- | Checks that the set holds the fingerprint of every key of the address
-- file of the index, which it walks in order, a chunk of keys at a time,
-- up to so many bytes of the file: all of them, but for a short trial.
allKeys :: Width -> Writer -> FilePath -> Int -> IO ()
allKeys width writer index walk = do
  snapshot <- openSnapshot writer
  checked <- newIORef mempty
  let bytes = widthBytes width
      checkChunk fps = when (not (BS.null fps)) $ do
        distinct <- either die pure (mergeFingerprints width [fps])
        let low = valueOf (BS.take bytes distinct)
            high = valueOf (BS.drop (BS.length distinct - bytes) distinct) + 1
        union <- unionIn width snapshot low high
        merged <- either die pure (mergeFingerprints width [union, distinct])
        modifyIORef' checked (<> Walked (countOf width fps) (countOf width distinct) (countOf width merged - countOf width union))
  (_, time) <- timed $ withBinaryFile (index </> "addresses") ReadMode $ \handle -> do
    let go carry skip pending = do
          done <- fromIntegral <$> hTell handle
          piece <- BS.hGet handle (if done >= walk then 0 else 64 * 1024 * 1024)
          if
            -- The end of a short walk: the record that it cut is left out
            | done >= walk -> checkChunk (BS.concat (reverse pending))
            | BS.null piece -> let (fps, _, _) = recordKeys True bytes carry skip in checkChunk (BS.concat (reverse (fps : pending)))
            | otherwise -> do
                let buffer = carry <> piece
                    (fps, carry', skip') = recordKeys False bytes buffer skip
                    pending' = fps : pending
                if sum (map BS.length pending') >= bytes * 2000000
                  then checkChunk (BS.concat (reverse pending')) >> go carry' skip' []
                  else go carry' skip' pending'
    go BS.empty 0 []
  closeSnapshot snapshot
  walked <- readIORef checked
  line "all keys: keys of the address file" walked.keysOfFile
  line "all keys: their distinct fingerprints" walked.distinctKeys
  line "all keys: fingerprints that the set does not hold" walked.keysMissing
  seconds "all keys: time (s)" time

-- | The fingerprints of the keys of the address records that start in a
-- buffer, after so many bytes to skip: with the bytes of a record whose
-- start the buffer cuts, and the bytes to skip in the next buffer. The
-- last buffer of the file holds whole records.
recordKeys :: Bool -> Int -> ByteString -> Int -> (ByteString, ByteString, Int)
recordKeys final bytes buffer skip
  | skip >= BS.length buffer = (BS.empty, BS.empty, skip - BS.length buffer)
  | otherwise = go skip []
  where
    size = BS.length buffer
    go at found
      | at >= size || (not final && size - at < 12 + 10) = (BS.concat (reverse found), BS.drop at buffer, 0)
      | otherwise =
          vlqAt buffer (at + 12) (\why -> error ("the address file: " <> why)) $ \length' next ->
            let end = next + fromIntegral length'
                fp = BS.take bytes (BS.drop at buffer)
             in if end > size then (BS.concat (reverse (fp : found)), BS.empty, end - size) else go end (fp : found)

-- | The false alarms of random keys: for each of 4,096 slices of the
-- range of fingerprints, so many random fingerprints, and the count of
-- those that the set holds, against the share of all fingerprints that
-- the set holds.
falseAlarms :: Width -> Writer -> Int -> Word64 -> IO ()
falseAlarms width writer probes seed = do
  snapshot <- openSnapshot writer
  let bits = widthBits width
      slices = 4096 :: Int
      perSlice = probes `div` slices
      probe slice = do
        let low = toInteger slice `shiftL` (bits - 12)
            high = toInteger (slice + 1) `shiftL` (bits - 12)
        union <- unionIn width snapshot low high
        sorted <- either die pure (fingerprintsOf width (sliceKeys (seed * 7919 + fromIntegral slice) slice perSlice))
        distinct <- either die pure (mergeFingerprints width [sorted])
        merged <- either die pure (mergeFingerprints width [union, distinct])
        pure (Probed (countOf width union) (countOf width distinct) (countOf width union + countOf width distinct - countOf width merged))
  -- The sum is forced at each slice, and so its strict fields
  (total, time) <- timed (foldM (\sofar slice -> evaluate . (sofar <>) =<< probe slice) mempty [0 .. slices - 1])
  closeSnapshot snapshot
  let expected = fromIntegral total.probed * fromIntegral total.held / 2 ^ bits :: Double
  line "false alarms: distinct fingerprints of the set" total.held
  line "false alarms: random fingerprints checked" total.probed
  line "false alarms: seen" total.found
  printf "false alarms: expected from the share of the set, %d / 2^%d: %.2f\n" total.held bits expected
  seconds "false alarms: time (s)" time

-- | So many random keys of 12 bytes, the same for a seed.
randomKeys :: Word64 -> Int -> [ByteString]
randomKeys seed count = [BS.take 12 (BS.drop (12 * i) bytes) | i <- [0 .. count - 1]]
  where
    bytes = sliceKeys seed (-1) count

-- | So many random keys of 12 bytes, one after the other, the same for a
-- seed, whose first 12 bits are those of a slice of 4,096, when the
-- slice is not negative: SplitMix64, written in place.
sliceKeys :: Word64 -> Int -> Int -> ByteString
sliceKeys seed slice count = BI.unsafeCreate (12 * count) $ \out ->
  forM_ [0 .. count - 1] $ \i -> do
    let state = seed * 0x9e3779b97f4a7c15 + fromIntegral i * 2 * 0x9e3779b97f4a7c15
        a = mix (state + 0x9e3779b97f4a7c15)
        b = mix (state + 2 * 0x9e3779b97f4a7c15)
        at = out `plusPtr` (12 * i)
    forM_ [0 .. 7] $ \j -> pokeByteOff at j (fromIntegral (a `shiftR` (56 - 8 * j)) :: Word8)
    forM_ [0 .. 3] $ \j -> pokeByteOff at (8 + j) (fromIntegral (b `shiftR` (56 - 8 * j)) :: Word8)
    when (slice >= 0) $ do
      pokeByteOff at 0 (fromIntegral (slice `shiftR` 4) :: Word8)
      pokeByteOff at 1 (fromIntegral ((slice .&. 15) `shiftL` 4) .|. (fromIntegral (a `shiftR` 48) .&. 15) :: Word8)
  where
    mix z0 =
      let z1 = (z0 `xor` (z0 `shiftR` 30)) * 0xbf58476d1ce4e5b9
          z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94d049bb133111eb
       in z2 `xor` (z2 `shiftR` 31)
