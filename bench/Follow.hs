{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The cost of the follower of the chain ("Haskoin.Indexer.Follow") on
-- a node's blocks folder and an index: a tool of the developers. It
-- prints one fact a line, as @name: value@.
--
-- > follow BLOCKS INDEX [--network NAME] [--best HASH] [--then HASH]... [--start] [--beside] [--keep N] [--fold N] [--hash-at HEIGHT] [--join [--parts BYTES]] [--compare OTHER]
--
-- The node is one of mainnet, or of the network that @--network@ names by
-- its name in haskoin-core, such as @btctest4@. It opens the index alone,
-- then walks the node's files alone, then
-- starts the follower, which repairs a fold that stopped, walks the
-- files, summarises the blocks above the last settled block, and folds
-- when the tip layer is long enough: the time of each, the time of each
-- step of a fold, and the memory that the tip layer adds to the open
-- index, and the sizes of the files that a fold writes whole: its journal
-- and the recent files. The start prints how many files of the node it
-- walked, and how many summaries it read from the folder @follower@ of
-- the index and made again: a second run on the same index times a
-- restart, which takes what the first one remembered. @--start@ times the
-- start alone: without the index opened alone and the walk alone before
-- it, which fill the cache of the system. @--best@ names the best block of the start, which is the one
-- with the most work without it. Each @--then@ is a call of the follower
-- with the best block of this hash, timed: a hash one block above the
-- best block of the start measures a new block, and the same hash an
-- update with no new block. @--keep@ and @--fold@ change the 100 blocks
-- that the tip layer keeps and the 144 of a fold. @--hash-at@ prints the
-- hash of the block at a height after the start, for a later @--best@.
--
-- @--beside@ makes the calls of @--then@ as the program makes them while
-- it serves: 'followTip', and the fold that the first call makes due in a
-- thread of its own ('foldBeside'). The later calls start a second after
-- the fold, while it writes. Each call and the fold print when they
-- started and ended, after the first call: the calls that end before the
-- fold did not wait for it.
--
-- @--join@ then joins the base and recent files of the index into a new
-- base ('joinBeside'), whatever the size of the recent files: the time
-- of each step, the whole time, the room on the drive before and after,
-- and the largest resident memory of the join, which the start of the
-- follower does not count: it is set back to the resident memory before
-- the join (by writing 5 to @\/proc\/self\/clear_refs@). @--parts@
-- changes the 64 MiB of a part of the address file.
--
-- The follower writes the index when it folds and when it joins: give
-- it a copy.
--
-- @--compare OTHER@ starts a second follower on the index of the folder
-- OTHER, made by the first build at the height of the last fold of the
-- first one, to the best block that the command line names last, and
-- compares the answers of both to the same questions,
-- with the tip layer and on the settled files alone: blocks, the
-- transactions of blocks of the tip layer and of the blocks below it,
-- the transactions that they spend, and the addresses that these pay and
-- spend from. It prints the count of questions and of answers that
-- differ, and the first ones.
module Main (main) where

import Control.Concurrent (getNumCapabilities, threadDelay)
import Control.Concurrent.Async (wait, withAsync)
import Control.Monad (forM, forM_, when)
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (mapMaybe)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTime)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import Haskoin.Block.Common (BlockHash, BlockHeight, blockHashToHex, hexToBlockHash)
import Haskoin.Indexer.Answers
import Haskoin.Indexer.Files.Manifest (Manifest (..), SortedFile (..), SortedFiles (..))
import Haskoin.Indexer.Follow
import Haskoin.Indexer.Files.Manifest (journalPath)
import Haskoin.Indexer.Follow.Fold (FoldStep (..))
import Haskoin.Indexer.Follow.Join (JoinStep)
import Haskoin.Indexer.Follow.Watch (describeWatchFailure, startWatch)
import Haskoin.Indexer.Layers (Layers (..), settledLayers)
import Haskoin.Indexer.Layers.Tip (Below (..), tipBelow, tipBlocks)
import Haskoin.Indexer.Networks (networkNamed)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder, openBlocksFolder)
import Haskoin.Indexer.Settled.Blocks (ChainBlock (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Network.Constants (KnownNetwork, SomeNetwork (..), btc, withNetwork)
import Haskoin.Network.Data (Net, Network)
import Haskoin.Store.Data (StoreInput (..), StoreOutput (..), Transaction (..))
import Haskoin.Transaction.Common (OutPoint (..))
import Measure (line, seconds, statusBytes, timed)
import Sediment.Drive (freeBytes)
import System.Directory (getFileSize)
import System.Environment (getArgs)
import System.Exit (die)
import System.FilePath ((</>))
import System.Mem (performMajorGC)
import Text.Printf (printf)

main :: IO ()
main = do
  run <- maybe (die usage) pure . options =<< getArgs
  -- The network of the options is opened here, once: the follower is typed by it
  withNetwork run.net (followOn run)
  where
    usage = "follow BLOCKS INDEX [--network NAME] [--best HASH] [--then HASH]... [--start] [--beside] [--keep N] [--fold N] [--hash-at HEIGHT] [--join [--parts BYTES]] [--compare OTHER]"

-- | The measures of a command line, on the node's files of a network.
followOn :: (KnownNetwork n) => Run -> Network n -> IO ()
followOn run net = do
  node <- openBlocksFolder net run.blocks
  cores <- getNumCapabilities
  line "cores" cores
  let index = settingsFor run.folder
      defaults = followSettings index
      settings = defaults {keep = run.tipKeep, foldSize = run.tipFold, joinAt = 1, partBytes = maybe defaults.partBytes id run.parts}
  -- The index alone, and the walk of the node's files alone
  alone <-
    if run.startOnly
      then pure (0, 0)
      else do
        opening <- getMonotonicTime
        orOpenFailure . withIndex index node $ \opened -> do
          seconds "index opened alone (s)" . subtract opening =<< getMonotonicTime
          live <- liveBytes
          (walked, walkTime) <- timed (startWatch settings.walkers settings.trustAfter node opened.blocks Nothing)
          either (die . describeWatchFailure) (const (pure ())) walked
          seconds "first walk of the node's files (s)" walkTime
          pure (live, opened.manifest.height)
  line "settled height" (snd alone)
  line "memory of the open index alone: live data (bytes)" (fst alone)
  -- The start of the follower, with the time of each step of its folds
  began <- getMonotonicTime
  steps <- newIORef []
  let noted step = do
        now <- getMonotonicTime
        -- The sizes of the recent files that a fold just wrote, before a
        -- later fold deletes them
        sizes <- case step of
          Journaled -> (\size -> [("fold-journal", size)]) <$> getFileSize (journalPath run.folder)
          Committed -> recentSizes run.folder
          _ -> pure []
        modifyIORef' steps ((step, now, sizes) :)
      -- The time of each step of the folds since the last call, from a
      -- moment before them
      foldSteps from = do
        done <- readIORef steps
        writeIORef steps []
        forM_ (reverse done) $ \(step, at, sizes) -> do
          printf "fold step %s done at (s): %.2f\n" (show step) (at - from)
          forM_ sizes $ \(name, size) -> printf "  %s (bytes): %d\n" name size
  joinFrom <- newIORef 0
  let joinStep :: JoinStep -> IO ()
      joinStep step = do
        now <- getMonotonicTime
        from <- readIORef joinFrom
        printf "join step %s done at (s): %.2f\n" (show step) (now - from)
        line "  free on the drive (bytes)" =<< freeBytes run.folder
  let started :: Started -> IO ()
      started facts = do
        line "files of the node walked at the start" (length facts.walked)
        line "summaries read from their files at the start" facts.summariesRead
        line "blocks summarised at the start" facts.summarised
  result <- withFollower settings {onFoldStep = noted, onJoinStep = joinStep, onStart = started} node run.best $ \follower -> do
    -- More digits than the other times: the standard benchmark compares it
    printf "start of the follower (s): %.4f\n" . subtract began =<< getMonotonicTime
    foldSteps began
    describeLayers follower
    forM_ run.hashAt $ \height -> withLayers follower $ \layers -> do
      found <- orDie (blocksAtHeights layers CoinbaseOnly [height])
      forM_ found $ \block -> printf "hash of block %d: %s\n" height (T.unpack (blockHashToHex block.hash))
    live <- liveBytes
    line "memory of the open index and the tip layer: live data (bytes)" live
    line "memory of the tip layer and the walk: live data (bytes)" (live - fst alone)
    if run.beside
      then besideCalls follower run.thens
      else forM_ run.thens $ \hash -> do
        called <- getMonotonicTime
        (followed, time) <- timed (followChain follower (Just hash))
        foldSteps called
        case followed of
          Left failure -> printf "follow to %s: %s\n" (show hash) (describeFollowFailure failure)
          Right done -> printf "follow to %s: %d blocks out, %d in, folds at %s: %.6f s\n" (show hash) (length done.disconnected) (length done.connected) (show done.folded) time
        describeLayers follower
        line "memory of the tip layer and the walk: live data (bytes)" . subtract (fst alone) =<< liveBytes
    when run.join (joinNow run.folder joinFrom follower)
    forM_ run.compare $ \other -> compareWith settings node (lastBest run) follower other
    line "largest resident memory (bytes)" =<< statusBytes "VmHWM"
  either (die . describeFollowFailure) pure result
  where
    orOpenFailure action = action >>= either (die . describeOpenFailure) pure

-- | The calls of @--then@ with the fold beside them: see the head of the
-- module.
besideCalls :: (KnownNetwork n) => Follower n -> [BlockHash] -> IO ()
besideCalls follower = \case
  [] -> pure ()
  first : later -> do
    call first
    origin <- getMonotonicTime
    let since = subtract origin <$> getMonotonicTime
    withAsync (timed (foldBeside follower)) $ \folding -> do
      threadDelay 1000000
      forM_ later $ \hash -> do
        start <- since
        call hash
        end <- since
        printf "  from %.2f s to %.2f s after the first call\n" start end
      (folded, time) <- wait folding
      end <- since
      case folded of
        Left failure -> printf "fold beside: %s\n" (describeFollowFailure failure)
        Right height -> printf "fold beside to %s: %.2f s, ended %.2f s after the first call\n" (show height) time end
    describeLayers follower
  where
    call hash = do
      (followed, time) <- timed (followTip follower (Just hash))
      case followed of
        Left failure -> printf "follow to %s: %s\n" (show hash) (describeFollowFailure failure)
        Right done -> printf "follow to %s: %d blocks in, %.3f s\n" (show hash) (length done.connected) time

-- | Joins the base and recent files, and prints the time of each step,
-- the whole time and the room on the drive before and after.
joinNow :: FilePath -> IORef Double -> Follower n -> IO ()
joinNow folder started follower = do
  line "free on the drive before the join (bytes)" =<< freeBytes folder
  performMajorGC
  line "resident memory before the join (bytes)" =<< statusBytes "VmRSS"
  writeFile "/proc/self/clear_refs" "5"
  writeIORef started =<< getMonotonicTime
  (joined, time) <- timed (joinBeside follower)
  case joined of
    Left failure -> printf "join: %s\n" (describeFollowFailure failure)
    Right done -> printf "join: %s, %.1f s\n" (show done) time
  line "largest resident memory since the start of the join (bytes)" =<< statusBytes "VmHWM"
  line "free on the drive after the join (bytes)" =<< freeBytes folder
  describeLayers follower

-- | Prints the heights of the layers, and the sizes of the recent files.
describeLayers :: Follower n -> IO ()
describeLayers follower = withLayers follower $ \layers -> do
  let below = tipBelow layers.tip
  line "last settled block" below.height
  line "blocks of the tip layer" (length (tipBlocks layers.tip))
  let manifest = layers.settled.manifest
  forM_ [("txids", manifest.txids.recent), ("addresses", manifest.addresses.recent)] $ \(name, recent) ->
    forM_ recent $ \file -> line ("recent file of " <> name <> " (bytes)") file.size

-- | The recent files of the folder and their tables, as the manifest
-- names them, with their sizes.
recentSizes :: FilePath -> IO [(String, Integer)]
recentSizes folder = do
  text <- readFile (folder </> "manifest")
  -- A line of a recent file: its kind, the file, its table, its size
  let named = [name | kind : files <- map words (lines text), kind `elem` ["txids-recent", "addresses-recent"], name <- take 2 files]
  forM named $ \name -> (,) name <$> getFileSize (folder </> name)

-- | The live data after a collection, in bytes.
liveBytes :: IO Int
liveBytes = do
  performMajorGC
  fromIntegral . (.gc.gcdetails_live_bytes) <$> getRTSStats

-- | The best block that the command line names last.
lastBest :: Run -> Maybe BlockHash
lastBest run = case reverse run.thens of
  hash : _ -> Just hash
  [] -> run.best

-- | Compares the answers of the follower with those of a follower of
-- another index, to the same best block: see the head of the module.
compareWith ::
  (KnownNetwork n) => FollowSettings -> BlocksFolder n -> Maybe BlockHash -> Follower n -> FilePath -> IO ()
compareWith settings node best follower other = do
  result <- withFollower (followSettings (settingsFor other)) {keep = settings.keep, foldSize = settings.foldSize} node best $ \reference ->
    withLayers reference $ \theirs -> withLayers follower $ \ours -> do
      questions <- questionsOf theirs
      printf "questions: %d\n" (length questions)
      forM_ [("with the tip layer", id), ("on the settled files alone", \layers -> settledLayers layers.settled)] $ \(name, part) -> do
        (differing, time) <- timed (forM questions (\question -> (,) question.name <$> ((/=) <$> question.ask (part ours) <*> question.ask (part theirs))))
        let wrong = [asked | (asked, True) <- differing]
        printf "answers that differ %s: %d of %d, in %.0f s\n" (name :: String) (length wrong) (length differing) time
        mapM_ (printf "  differs: %s\n") (take 10 wrong)
  either (die . describeFollowFailure) pure result

-- | A question, by its name, and its answer shown.
data Question (n :: Net) = Question {name :: String, ask :: Layers n -> IO String}

-- | The questions of a comparison, from the answers of the layers of the
-- reference: the blocks of the tip layer and 144 below it, the
-- transactions of some of these blocks, the transactions that they
-- spend, and the addresses of their inputs and outputs.
questionsOf :: forall n. (KnownNetwork n) => Layers n -> IO [Question n]
questionsOf layers = do
  let below = tipBelow layers.tip
      top = below.height + fromIntegral (length (tipBlocks layers.tip))
      heights = [below.height - 143 .. top]
      sampled = [height | height <- heights, height `mod` 12 == 0]
  hashes <- map (\block -> block.hash) <$> orDie (blocksAtHeights layers CoinbaseOnly sampled)
  txs <- fmap concat . forM hashes $ \hash -> take 50 . concat <$> orDie (blockTransactions layers hash)
  let spent = nubOrd [input.outpoint.hash | tx <- txs, input@StoreInput {} <- tx.inputs]
      addresses = take 3000 (nubOrd (mapMaybe (\output -> output.address) (concatMap (\tx -> tx.outputs) txs) <> [address | tx <- txs, StoreInput {address = Just address} <- tx.inputs]))
      ids = nubOrd (map (\tx -> tx.txid) txs) <> take 2000 spent
      page = Limits {limit = 100, offset = 0, start = Nothing}
  pure $
    [ask "best block" (\l -> bestBlock l EveryTx), ask "latest blocks" (\l -> latestBlocks l EveryTx)]
      <> [ask ("blocks at " <> show height) (\l -> blocksAtHeights l EveryTx [height]) | height <- heights]
      <> [ask ("transactions of block " <> show hash) (\l -> blockTransactions l hash) | hash <- take 4 hashes]
      <> [ask ("transactions " <> show (take 1 group)) (\l -> transactions l group) | group <- chunks 100 ids]
      <> [ask ("raw transactions " <> show (take 1 group)) (\l -> rawTransactions l group) | group <- chunks 100 ids]
      <> [ask ("balances " <> show (take 1 group)) (\l -> balances l group) | group <- chunks 100 addresses]
      <> [ask ("history " <> show address) (\l -> addressTxs l address page) | address <- addresses]
      <> [ask ("history from " <> show top <> " " <> show address) (\l -> addressTxs l address page {start = Just (AtBlock (top - 50))}) | address <- take 500 addresses]
      <> [ask ("unspent " <> show (take 1 group)) (\l -> unspents l group page) | group <- chunks 10 addresses]
  where
    ask :: (Show a) => String -> (Layers n -> IO a) -> Question n
    ask name answer = Question {name, ask = fmap show . answer}

-- | Lists of so many items, the last one shorter.
chunks :: Int -> [a] -> [[a]]
chunks size = \case
  [] -> []
  items -> take size items : chunks size (drop size items)

-- | The result of a lookup, or the end of the program with its failure.
orDie :: IO (Either Failure a) -> IO a
orDie action = action >>= either (die . describeFailure) pure

-- | What the command line asks.
data Run = Run
  { blocks :: FilePath,
    folder :: FilePath,
    -- | the network of the node, which 'main' opens once
    net :: SomeNetwork,
    best :: Maybe BlockHash,
    thens :: [BlockHash],
    tipKeep :: Int,
    tipFold :: Int,
    hashAt :: Maybe BlockHeight,
    compare :: Maybe FilePath,
    beside :: Bool,
    startOnly :: Bool,
    join :: Bool,
    parts :: Maybe Int
  }

-- | The run of a command line.
options :: [String] -> Maybe Run
options (blocks : folder : rest) = go Run {blocks, folder, net = SomeNetwork btc, best = Nothing, thens = [], tipKeep = 100, tipFold = 144, hashAt = Nothing, compare = Nothing, beside = False, startOnly = False, join = False, parts = Nothing} rest
  where
    go run = \case
      [] -> Just run {thens = reverse run.thens}
      "--network" : name : more -> networkNamed name >>= \net -> go run {net} more
      "--best" : hash : more -> hashOf hash >>= \found -> go run {best = Just found} more
      "--then" : hash : more -> hashOf hash >>= \found -> go run {thens = found : run.thens} more
      "--keep" : n : more -> go run {tipKeep = read n} more
      "--fold" : n : more -> go run {tipFold = read n} more
      "--compare" : other : more -> go run {compare = Just other} more
      "--beside" : more -> go run {beside = True} more
      "--start" : more -> go run {startOnly = True} more
      "--join" : more -> go run {join = True} more
      "--parts" : n : more -> go run {parts = Just (read n)} more
      "--hash-at" : height : more -> go run {hashAt = Just (read height)} more
      _ -> Nothing
    hashOf = hexToBlockHash . T.pack
options _ = Nothing
