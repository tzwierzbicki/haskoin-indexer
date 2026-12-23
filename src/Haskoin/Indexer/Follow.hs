{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Follow
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The follower of the chain: it keeps the layers of the answers up to
-- date with the chain that the node's files hold (@docs\/design\/following-the-chain.md@,
-- "Following the chain").
--
-- == What it does
--
-- 'withFollower' opens the index, repairs a fold that stopped
-- ("Haskoin.Indexer.Follow.Fold"), walks the node's files once
-- ("Haskoin.Indexer.Follow.Watch"), and makes the tip layer of the blocks
-- above the last settled block again, which lives in memory only. What the
-- start before remembered in the folder @follower@ of the index spares
-- most of this work: the walk of the files of the node that kept their
-- stamps ("Haskoin.Indexer.Follow.Remembered"), and the summaries of the
-- blocks ("Haskoin.Indexer.Follow.Summaries"), which each call writes as
-- it makes them. 'followChain' then brings the layers up to date with the
-- chain that the node's files hold now: it reads the new records at the
-- end of the files, chooses the best chain
-- ("Haskoin.Indexer.Follow.Chain"), drops the blocks of the tip layer that
-- left it, summarises the blocks that joined it, and folds the lowest
-- blocks into the settled files when the tip layer holds 'foldSize' blocks
-- more than the 'keep' that it keeps. The blocks that join the chain take
-- their transactions out of the mempool layer, and the transactions that
-- spend what they spend, in the same publication: no answer counts a
-- transaction in a block and in the mempool. 'changeMempool' changes the
-- mempool layer, in turn with the calls.
--
-- == Folds beside the calls
--
-- A fold writes for 10 to 40 s on mainnet: its writing grows with the
-- recent files, which a join empties about every 14 weeks
-- (@docs\/design\/following-the-chain.md@, "Following the chain"). Made in the call, it would
-- hold the new blocks and the mempool that long. So the program calls
-- 'followTip', which folds nothing, when the node names a new block, and
-- 'foldBeside' in a thread of its own: the fold writes without the lock
-- of the follower, while 'followTip' publishes new blocks and the mempool
-- changes, and takes the lock only to open the new index and publish it,
-- with the tip layer and the mempool of that moment. A chain that would
-- leave a block that a fold writes is refused, as a chain that leaves
-- the settled blocks is: it is more than 'keep' blocks deep. The start,
-- which may fold several times, and 'followChain' fold in the call.
--
-- == Joins beside the calls
--
-- When the recent files hold 'joinAt' bytes, 'joinBeside' joins the base
-- and recent files into a new base ("Haskoin.Indexer.Follow.Join"), in
-- the thread of the folds, beside the calls. It reads the files of the
-- index that the questions read, and holds that index open as a question
-- does. It takes the lock only to open the new index and publish it. No
-- fold runs while a join writes: a fold would change the recent files
-- that the join reads. So a fold that falls due waits for the end of the
-- join, and the tip layer holds the new blocks meanwhile; 'foldBeside'
-- and the folds of 'followChain' make none then. A join that does not
-- find the room on the drive writes nothing, and the index goes on with
-- its recent files.
--
-- == Readers
--
-- A question runs in 'withLayers', on one value of the layers, whatever
-- the follower does meanwhile. A fold replaces the open index by a new
-- one, and the index before stays open until its last question ends:
-- each open index counts the questions that use it. Its recent files,
-- which the fold deletes, stay on the drive while it holds them open.
--
-- One call of 'followChain' runs at a time: a second call waits for the
-- first.
--
-- == Stops
--
-- A stop, an asynchronous exception such as the one that a signal makes,
-- may come anywhere: in the start of 'withFollower' too, which walks
-- every file of the node and may fold, a minute or more on a busy
-- machine. A fold commits with its manifest, and the next start undoes
-- what a fold that stopped left, so the follower lets a stop end it
-- there and closes the index. Only the switch from the index before a
-- fold to the index after it is masked, so that a stop leaves neither
-- open.
--
-- == Failures
--
-- Every failure is a t'FollowFailure', and the layers stay those of the
-- last step that ended well. A reorganisation deeper than the tip layer,
-- and node's files whose settled blocks moved, say that the index must be
-- built again; so does a file of the index that a fold or a join finds
-- damaged ('FileDamaged'), before it writes anything. A best block that
-- the node's files do not hold yet asks for a later call.
module Haskoin.Indexer.Follow
  ( -- * Settings
    FollowSettings (..),
    followSettings,

    -- * The follower
    Follower,
    withFollower,
    withLayers,
    readLayers,
    followChain,
    followTip,
    foldBeside,
    joinBeside,
    Joining (..),
    changeMempool,
    Followed (..),
    Started (..),

    -- * Failures
    FollowFailure (..),
    describeFollowFailure,
  )
where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.DeepSeq (force)
import Control.Exception (IOException, bracket, evaluate, finally, interruptible, mask, mask_, onException, try)
import Control.Monad (foldM, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE, withExceptT)
import Data.Bifunctor (first)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Files.Damage (DamagedFile (..), describeDamage)
import Haskoin.Indexer.Files.Manifest (GroupsFile (..), Manifest (..))
import Haskoin.Indexer.Follow.Chain (ChainProblem (..), Link (..), chainAbove, describeChainProblem)
import Haskoin.Indexer.Follow.Fold (FoldStep, foldBlocks, removeUnnamed, undoStoppedFold)
import Haskoin.Indexer.Follow.Join (DriveRoom, JoinStep (..), joinFiles, recentBytes, roomMargin)
import Haskoin.Indexer.Follow.Remembered (readRemembered, trustWindow, writeRemembered)
import Haskoin.Indexer.Follow.Summaries (SummaryKey (..), keepSummaries, readSummary, removeSummaries, summaryPath, writeSummary)
import Haskoin.Indexer.Follow.Watch (FirstWalk (..), Seen (..), Watch, WatchFailure (..), describeWatchFailure, settleWatch, startWatch, updateWatch)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, addressKinds)
import Haskoin.Indexer.Layers (Layers (..), NewBlock (..), blockTxsOf, chainLayers, indexBelow, setMempool, setTip, settledLayers, summarise)
import Haskoin.Indexer.Layers.Mempool (Mempool, afterBlock, mempoolSize)
import Haskoin.Indexer.Layers.Tip (Below (..), Taken (..), Tip, TipBlock (..), addSummaries, dropAbove, takeOldest, tipBelow, tipBlocks, tipOutputCount, tipTxCount)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder (..), pooled, readBlock, readUndo, walksAtOnce)
import Haskoin.Indexer.Scan.Summary (Summary (..))
import Haskoin.Indexer.Settled.Index (Failure (..), Index (..), OpenFailure, Settings (..), describeFailure, describeOpenFailure, openIndex, reopenIndex)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Net)
import Sediment.Verify (Damaged)
import System.Directory (doesFileExist)

-- | How the follower works.
data FollowSettings = FollowSettings
  { -- | the index: its folder, and the reads of a question at once
    index :: !Settings,
    -- | The blocks that the tip layer keeps above the settled files: a
    -- reorganisation deeper than these is refused. 100, the depth after
    -- which the chain of the node is taken as final.
    keep :: !Int,
    -- | The blocks of one fold. 144, a day of blocks: one fold a day
    -- writes the recent files again once a day.
    foldSize :: !Int,
    -- | The blocks that are read and summarised together. They take the
    -- memory of their bytes, 2 to 4 MB each on mainnet, and a summary of
    -- several blocks sorts the records of the tip layer once.
    batch :: !Int,
    -- | the files of the node that the first walk reads at once, and the
    -- blocks of a batch read at once
    walkers :: !Int,
    -- | Told each step of a fold when it is done: for a test that stops a
    -- fold there, or for a log.
    onFoldStep :: FoldStep -> IO (),
    -- | The bytes of the recent files, both kinds, at which a join of the
    -- base and recent files falls due: see 'joinBeside'.
    joinAt :: !Int,
    -- | The bytes of a part of the address file that a join joins at
    -- once, in each of its threads, and of a part of a recent file that a
    -- fold writes again at once. A thread holds about three times as
    -- many.
    partBytes :: !Int,
    -- | the bytes that a join leaves free on the drive, beyond its files
    joinMargin :: !Int,
    -- | told each step of a join when it is done, as 'onFoldStep'
    onJoinStep :: JoinStep -> IO (),
    -- | The nanoseconds that the last change of a file of the node must be
    -- older than its stamp for the next start to take it from the
    -- remembered walk: 'trustWindow'.
    trustAfter :: !Int64,
    -- | Told what the start took from the folder @follower@ of the index
    -- and what it made again: for a test, or a log.
    onStart :: Started -> IO (),
    -- | Run when blocks leave the chain, before the layers without them
    -- are published: the program asks the node again for its best
    -- header, which @\/health@ compares with the new best block
    -- (@renewFacts@ of "Haskoin.Indexer.Follow.Node").
    beforeLeave :: IO ()
  }

-- | The settings of the follower of an index: a tip layer of 100 blocks,
-- folds of 144 blocks, 16 blocks summarised together, 64 files of the
-- node walked at once ('walksAtOnce'), a join when the recent files hold
-- 2 GiB, parts of 64 MiB in a join and a fold, 1 GiB left free on the
-- drive, and files of the node that changed in the last minute walked
-- again at the next start.
followSettings :: Settings -> FollowSettings
followSettings index =
  FollowSettings
    { index,
      keep = 100,
      foldSize = 144,
      batch = 16,
      walkers = walksAtOnce,
      onFoldStep = \_ -> pure (),
      joinAt = 2 * 1024 * 1024 * 1024,
      partBytes = 64 * 1024 * 1024,
      joinMargin = roomMargin,
      onJoinStep = \_ -> pure (),
      trustAfter = trustWindow,
      onStart = \_ -> pure (),
      beforeLeave = pure ()
    }

-- | Why the follower stopped.
data FollowFailure
  = -- | the index cannot be opened, before or after a fold
    IndexRefused !OpenFailure
  | -- | the node's files cannot be followed
    FilesRefused !WatchFailure
  | -- | the node's files give no chain for the tip layer
    ChainRefused !ChainProblem
  | -- | a block of the node's files, or a file of the index, does not
    -- hold what the summary of a block needs
    BlockRefused !Failure
  | -- | a fold could not write the settled files, with the reason: the
    -- manifest before stays
    FoldRefused !String
  | -- | a join could not write the new base files, with the reason: the
    -- manifest before stays
    JoinRefused !String
  | -- | A file of the index that a fold or a join was about to read does
    -- not have the checksum of the manifest. Nothing was written, and the
    -- index must be built again.
    FileDamaged !Damaged
  deriving (Eq, Show)

-- | A sentence that says why the follower stopped.
describeFollowFailure :: FollowFailure -> String
describeFollowFailure = \case
  IndexRefused failure -> describeOpenFailure failure
  FilesRefused failure -> describeWatchFailure failure
  ChainRefused problem -> describeChainProblem problem
  BlockRefused failure -> describeFailure failure
  FoldRefused why -> "The blocks could not be written into the settled files: " <> why
  JoinRefused why -> "The base and recent files of the index could not be joined: " <> why
  -- The folder of the index may hold the node of the indexer, whose
  -- blocks take days to download
  FileDamaged damaged -> describeDamage damaged <> " The index must be built again: stop the indexer, delete everything in its folder except the folder node, and start it again."

-- | What a call of 'followChain' changed.
data Followed = Followed
  { -- | the blocks that left the chain, from the highest
    disconnected :: ![BlockHash],
    -- | the blocks that joined the chain, from the lowest
    connected :: ![BlockHash],
    -- | the height of the last settled block after each fold
    folded :: ![BlockHeight]
  }
  deriving (Eq, Show)

-- | What a start took from the folder @follower@ of the index, and what
-- it made again.
data Started = Started
  { -- | the names of the node's files that it walked: all of them, but
    -- those of the remembered walk whose stamp did not change
    walked :: ![FilePath],
    -- | the blocks whose summary it read from their file
    summariesRead :: !Int,
    -- | the blocks that it summarised
    summarised :: !Int
  }
  deriving (Eq, Show)

-- | An open index, with the count of the questions that use it.
data Generation = Generation
  { close :: IO (),
    users :: !(TVar Int),
    -- | replaced by the index after a fold: closed when no question uses it
    retired :: !(TVar Bool)
  }

-- | The layers that a new question takes, with the open index of their
-- settled files.
data Current (n :: Net) = Current
  { layers :: !(Layers n),
    generation :: !Generation
  }

-- | The follower of the chain: see the head of the module.
data Follower (n :: Net) = Follower
  { settings :: !FollowSettings,
    node :: !(BlocksFolder n),
    kinds :: !AddressKinds,
    current :: !(TVar (Current n)),
    -- | what the walks of the node's files found, which only the call of
    -- 'followChain' that holds the lock changes
    watch :: !(IORef Watch),
    lock :: !(MVar ()),
    -- | the count of the lowest blocks of the tip layer that a fold beside
    -- the calls writes, 0 when none does
    folding :: !(TVar Int),
    -- | whether a join writes: no fold runs then
    joining :: !(TVar Bool)
  }

-- | Runs an action with the follower of the index of the settings, which
-- has the tip layer of the chain that the node's files hold, up to the
-- best block that the node names, or else up to the block with the most
-- work: see the head of the module. The index and its files are closed
-- when the action ends, once no question uses them.
withFollower ::
  (KnownNetwork n) =>
  FollowSettings ->
  BlocksFolder n ->
  Maybe BlockHash ->
  (Follower n -> IO a) ->
  IO (Either FollowFailure a)
withFollower settings node named action =
  bracket (start settings node named) (either (const (pure ())) stop) $ \case
    Left failure -> pure (Left failure)
    Right follower -> Right <$> action follower
  where
    stop follower = withMVar follower.lock $ \_ -> retire . (\now -> now.generation) =<< readTVarIO follower.current

-- | Opens the index, repairs a fold that stopped, walks the node's files
-- and makes the tip layer, with what the start before remembered, and
-- remembers its walk for the next one.
--
-- 'withFollower' runs it as the start of a bracket, where a stop would
-- otherwise wait for its end, the threads of its walks included: so what
-- follows the opening of the index is interruptible (see the head of the
-- module). On a failure or an exception, the index of the layers is
-- closed: the one of the last fold, if the start folded.
start ::
  (KnownNetwork n) =>
  FollowSettings ->
  BlocksFolder n ->
  Maybe BlockHash ->
  IO (Either FollowFailure (Follower n))
start settings node named =
  openIndex settings.index node >>= \case
    Left failure -> pure (Left (IndexRefused failure))
    Right (index, close) -> do
      generation <- newGeneration close
      current <- newTVarIO Current {layers = settledLayers index, generation}
      let retireCurrent = retire . (\now -> now.generation) =<< readTVarIO current
      started <- interruptible (runExceptT (prepare index current)) `onException` retireCurrent
      either (\problem -> retireCurrent >> pure (Left problem)) (pure . Right) started
  where
    prepare index current = do
      written FoldRefused (undoStoppedFold settings.index.folder index.manifest)
      memory <- lift (readRemembered settings.index.folder)
      walk <- withExceptT FilesRefused (ExceptT (startWatch settings.walkers settings.trustAfter node index.blocks memory))
      lift (writeRemembered settings.index.folder walk.remembered)
      follower <- lift $ do
        watchRef <- newIORef walk.watch
        lock <- newMVar ()
        folding <- newTVarIO 0
        joining <- newTVarIO False
        pure Follower {settings, node, kinds = addressKinds node.network, current, watch = watchRef, lock, folding, joining}
      (followed, fromFiles) <- ExceptT (followCounted follower FoldInCall named)
      lift $ do
        keepTipSummaries follower
        settings.onStart Started {walked = walk.walked, summariesRead = fromFiles, summarised = length followed.connected - fromFiles}
      pure follower

-- | Brings the layers up to date with the chain that the node's files hold
-- now, whose best block the node names, when it is known, and makes the
-- folds that fall due: see the head of the module.
followChain :: (KnownNetwork n) => Follower n -> Maybe BlockHash -> IO (Either FollowFailure Followed)
followChain = followWith FoldInCall

-- | 'followChain' without the folds, which 'foldBeside' makes: see the
-- head of the module.
followTip :: (KnownNetwork n) => Follower n -> Maybe BlockHash -> IO (Either FollowFailure Followed)
followTip = followWith FoldBeside

-- | How a call of the follower makes the folds that fall due.
data Folds
  = -- | in the call, after each batch of blocks
    FoldInCall
  | -- | not at all: 'foldBeside' makes them
    FoldBeside

-- | A call of the follower: see 'followChain'.
followWith :: (KnownNetwork n) => Folds -> Follower n -> Maybe BlockHash -> IO (Either FollowFailure Followed)
followWith folds follower named = withMVar follower.lock $ \_ -> runExceptT $ do
  layers <- lift (readLayers follower)
  watch <- lift (readIORef follower.watch)
  updated <- lift (updateWatch follower.node layers.settled.blocks watch)
  either (throwE . FilesRefused) (\new -> lift (writeIORef follower.watch $! new)) updated
  ExceptT (follow follower folds named)

-- | Gives new questions the layers with another mempool, made from the one
-- that they have, in turn with the calls of the follower: a call that
-- connects a block then takes the transactions of the block out of the
-- new mempool.
changeMempool :: Follower n -> (Mempool n -> Mempool n) -> IO ()
changeMempool follower change = withMVar follower.lock $ \_ -> do
  now <- readLayers follower
  mempool <- evaluate (change now.mempool)
  publish follower (setMempool mempool now)

-- | Runs a question on one value of the layers: see the head of the
-- module.
withLayers :: Follower n -> (Layers n -> IO a) -> IO a
withLayers follower action = bracket acquire release (\now -> action now.layers)
  where
    acquire = atomically $ do
      now <- readTVar follower.current
      modifyTVar' now.generation.users (+ 1)
      pure now
    release now = do
      closing <- atomically $ do
        modifyTVar' now.generation.users (subtract 1)
        (&&) . (== 0) <$> readTVar now.generation.users <*> readTVar now.generation.retired
      when closing now.generation.close

-- | The layers that a new question takes, without holding the files of
-- their index open: for what reads no file, such as the report of
-- @\/health@, which so does not change the count of 'withLayers'. Every
-- core changes that count, and @\/health@ gave 6 % more answers a second
-- with 16 and 64 clients on 4 cores without it.
readLayers :: Follower n -> IO (Layers n)
readLayers follower = (\now -> now.layers) <$> readTVarIO follower.current

-- | An open index that no question uses yet.
newGeneration :: IO () -> IO Generation
newGeneration close = Generation close <$> newTVarIO 0 <*> newTVarIO False

-- | Closes an open index once no question uses it.
retire :: Generation -> IO ()
retire generation = do
  closing <- atomically $ do
    writeTVar generation.retired True
    (== 0) <$> readTVar generation.users
  when closing generation.close

-- | Brings the tip layer to the chain that the watch gives: the blocks
-- above the fork leave it, the new ones join it, a batch at a time, with
-- their transactions out of the mempool, and the folds that fall due are
-- made in the call when it makes them. The layers are published after
-- each fold and at the end. When blocks leave the chain, @beforeLeave@
-- of the settings runs before the first of these. A chain that leaves a
-- block that a fold beside writes is refused.
follow :: (KnownNetwork n) => Follower n -> Folds -> Maybe BlockHash -> IO (Either FollowFailure Followed)
follow follower folds named = fmap fst <$> followCounted follower folds named

-- | 'follow', and the count of the blocks that joined the chain whose
-- summary was read from its file ("Haskoin.Indexer.Follow.Summaries").
-- A block takes the summary of its file only while each block before it
-- took one, or was summarised, so that its numbers can be checked
-- against those of the block below it; the others are summarised in
-- batches, which stop before a block whose summary has a file.
followCounted ::
  (KnownNetwork n) =>
  Follower n ->
  Folds ->
  Maybe BlockHash ->
  IO (Either FollowFailure (Followed, Int))
followCounted follower folds named = runExceptT $ do
  layers <- lift (readLayers follower)
  watch <- lift (readIORef follower.watch)
  links <- except (first ChainRefused (chainAbove layers.settled.blocks watch named))
  let held = [block.hash | block <- tipBlocks layers.tip]
      common = length (takeWhile id (zipWith (==) held [link.block.hash | link <- links]))
      below = tipBelow layers.tip
      kept = setTip (dropAbove (below.height + fromIntegral common) layers.tip) layers
      added = drop common links
  writing <- lift (readTVarIO follower.folding)
  when (common < writing) $
    throwE (ChainRefused (DeepReorganisation (last (below.hash : [link.block.hash | link <- links])) (below.height + fromIntegral common)))
  -- Evaluated before the batches, which would otherwise hold the tip
  -- layer before them
  disconnected <- lift (evaluate (force (reverse (drop common held))))
  -- Before the batches too: a fold in the call publishes the layers
  unless (null disconnected) (lift follower.settings.beforeLeave)
  final <- addLinks (Progress kept [] 0) added
  lift (publish follower final.layers >> removeSummaries index disconnected)
  pure (Followed {disconnected, connected = [link.block.hash | link <- added], folded = final.folded}, final.fromFiles)
  where
    index = follower.settings.index.folder
    addLinks now [] = pure now
    addLinks now links = do
      (stored, rest) <- lift (storedSummaries index now.layers links)
      withStored <- if null stored then pure now else grow now now.layers.mempool stored (length stored)
      (part, later) <- lift (nextBatch follower (mempoolSize withStored.layers.mempool == 0) rest)
      summarised <- if null part then pure withStored else addBatch withStored part
      addLinks summarised later
    addBatch now part = do
      blocks <- readBlocks follower part
      summaries <- withExceptT BlockRefused (summarise now.layers follower.kinds blocks)
      lift (mapM_ (\(link, summary) -> writeSummary index (summaryKey now.layers link) summary) (zip part summaries))
      mempool <- except (first BlockRefused (mempoolAfter now.layers.mempool (zip blocks summaries)))
      grow now mempool (zip part summaries) 0
    -- The layers with blocks that joined the chain, each with its summary,
    -- so many of them read from their file, and the folds that fall due
    grow now mempool added fromFiles = do
      let tip = addSummaries [(link.block.hash, summary) | (link, summary) <- added] now.layers.tip
          grown = Progress {layers = setMempool mempool (setTip tip now.layers), folded = now.folded, fromFiles = now.fromFiles + fromFiles}
      case folds of
        FoldInCall -> foldDue follower grown
        FoldBeside -> pure grown

-- | The summaries that the files of the follower hold for the first
-- links, in their order, while each holds the key of its link and
-- follows the block below it; and the links after them. None while the
-- mempool layer has a transaction: a block that joins the chain then
-- takes its transactions out of the mempool, which needs its bytes.
storedSummaries :: FilePath -> Layers n -> [Link] -> IO ([(Link, Summary)], [Link])
storedSummaries index layers links
  | mempoolSize layers.mempool > 0 = pure ([], links)
  | otherwise = go (tipTxCount layers.tip) (tipOutputCount layers.tip) links
  where
    go _ _ [] = pure ([], [])
    go firstTx firstOutput (link : rest) =
      readSummary index (summaryKey layers link) >>= \case
        Just summary
          | follows summary.entry ->
              first ((link, summary) :) <$> go (firstTx + summary.entry.txCount) (firstOutput + fromIntegral summary.entry.outputCount) rest
          where
            follows entry =
              entry.header == link.block.header
                && entry.firstTx == firstTx
                && entry.firstOutput == firstOutput
                && fromIntegral entry.txCount == link.block.txCount
                && entry.work == link.work
        _ -> pure ([], link : rest)

-- | The links of the next batch to summarise, and those after it: the
-- first link, and the links after it up to the size of a batch, but not
-- from one whose summary has a file, when the summaries of the files are
-- read.
nextBatch :: Follower n -> Bool -> [Link] -> IO ([Link], [Link])
nextBatch follower reading links = case links of
  [] -> pure ([], [])
  link : rest
    | reading -> do
        present <- mapM (\later -> doesFileExist (summaryPath follower.settings.index.folder later.block.hash)) (take (size - 1) rest)
        let more = length (takeWhile not present)
        pure (link : take more rest, drop more rest)
    | otherwise -> pure (splitAt size links)
  where
    size = max 1 follower.settings.batch

-- | What the summary of the block of a link is a function of, above the
-- settled blocks of these layers.
summaryKey :: Layers n -> Link -> SummaryKey
summaryKey layers link = SummaryKey {hash = link.block.hash, block = link.block.place, undo = link.undo, groupSize = layers.settled.manifest.undoGroups.groupSize}

-- | Deletes the files of the summaries of the blocks that are not in the
-- tip layer, at the end of a start: those that a stop left.
keepTipSummaries :: Follower n -> IO ()
keepTipSummaries follower = do
  layers <- readLayers follower
  keepSummaries follower.settings.index.folder [block.hash | block <- tipBlocks layers.tip]

-- | Deletes the files of the summaries of the blocks that a fold settled.
removeSettled :: Follower n -> Taken -> IO ()
removeSettled follower taken = removeSummaries follower.settings.index.folder [block.hash | block <- taken.blocks]

-- | The mempool after blocks joined the chain, in their order: without
-- their transactions, nor those that spend what they spend. The blocks
-- are decoded only when the mempool has a transaction.
mempoolAfter :: (KnownNetwork n) => Mempool n -> [(NewBlock, Summary)] -> Either Failure (Mempool n)
mempoolAfter mempool blocks
  | mempoolSize mempool == 0 = Right mempool
  | otherwise = foldM afterOne mempool blocks
  where
    afterOne pool (block, summary) = either (Left . NodeDefect block.place) (\txs -> Right (afterBlock txs pool)) (blockTxsOf block summary)

-- | The layers so far, the heights of the folds made, and the count of
-- the blocks whose summary was read from its file.
data Progress (n :: Net) = Progress
  { layers :: !(Layers n),
    folded :: ![BlockHeight],
    fromFiles :: !Int
  }

-- | The blocks of links, with their undo records, read from the node's
-- files.
readBlocks :: Follower n -> [Link] -> ExceptT FollowFailure IO [NewBlock]
readBlocks follower links = ExceptT (sequence <$> pooled follower.settings.walkers links readOne)
  where
    readOne link = first (FilesRefused . NodeUnreadable . show) <$> tryIO (newBlock link)
    newBlock link = do
      bytes <- readBlock follower.node link.block.place
      undo <- mapM (\place -> (place,) <$> readUndo follower.node place) link.undo
      pure NewBlock {header = link.block.header, place = link.block.place, txCount = link.block.txCount, work = link.work, bytes, undo}

-- | Folds the lowest blocks of the tip layer into the settled files while
-- it holds 'foldSize' blocks more than the 'keep' that it keeps, and no
-- join writes.
foldDue :: Follower n -> Progress n -> ExceptT FollowFailure IO (Progress n)
foldDue follower progress
  | length (tipBlocks progress.layers.tip) < settings.keep + settings.foldSize = pure progress
  | otherwise = do
      joining <- lift (readTVarIO follower.joining)
      if joining then pure progress else foldOnce
  where
    settings = follower.settings
    foldOnce = do
      let layers = progress.layers
          (taken, left) = takeOldest settings.foldSize layers.tip
      manifest <- written FoldRefused (foldBlocks settings.index.folder layers.settled.manifest settings.partBytes taken settings.onFoldStep)
      folded <- ExceptT (switchIndex follower layers.settled manifest left layers.mempool)
      lift (settleWatchOf follower folded >> removeSettled follower taken)
      foldDue follower (Progress folded (progress.folded <> [manifest.height]) progress.fromFiles)

-- | The watch after a fold, with the blocks that the fold settled.
-- Evaluated now: a fold of the start would otherwise hold the table of
-- blocks of each index before it.
settleWatchOf :: Follower n -> Layers n -> IO ()
settleWatchOf follower folded = do
  watch <- readIORef follower.watch
  writeIORef follower.watch $! settleWatch folded.settled.blocks watch

-- | Folds the lowest blocks of the tip layer into the settled files once,
-- when they fall due, beside the calls of 'followTip': see the head of the
-- module. It gives the height of the last settled block after the fold,
-- or 'Nothing' when no fold was due, or when a join writes. One runs at a
-- time.
foldBeside :: Follower n -> IO (Either FollowFailure (Maybe BlockHeight))
foldBeside follower = (begin >>= maybe (pure (Right Nothing)) write) `finally` atomically (writeTVar follower.folding 0)
  where
    settings = follower.settings
    begin = withMVar follower.lock $ \_ -> do
      layers <- readLayers follower
      joining <- readTVarIO follower.joining
      if joining || length (tipBlocks layers.tip) < settings.keep + settings.foldSize
        then pure Nothing
        else do
          atomically (writeTVar follower.folding settings.foldSize)
          pure (Just (layers.settled, fst (takeOldest settings.foldSize layers.tip)))
    write (settled, taken) = runExceptT $ do
      manifest <- written FoldRefused (foldBlocks settings.index.folder settled.manifest settings.partBytes taken settings.onFoldStep)
      ExceptT . withMVar follower.lock $ \_ -> runExceptT $ do
        now <- lift (readLayers follower)
        let (still, left) = takeOldest settings.foldSize now.tip
        unless (map hashOf still.blocks == map hashOf taken.blocks) $
          throwE (FoldRefused "the blocks that the fold wrote are no longer the lowest blocks of the tip layer")
        folded <- ExceptT (switchIndex follower now.settled manifest left now.mempool)
        lift (atomically (writeTVar follower.folding 0) >> settleWatchOf follower folded >> removeSettled follower taken)
        pure (Just manifest.height)
    hashOf :: TipBlock -> BlockHash
    hashOf block = block.hash

-- | What a call of 'joinBeside' did.
data Joining
  = -- | no join was due, or a fold writes
    NotDue
  | -- | the base and recent files are joined into a new base, whose last
    -- settled block is at this height
    Joined !BlockHeight
  | -- | the drive has not the room for a join, which wrote nothing
    NoRoom !DriveRoom
  deriving (Eq, Show)

-- | Joins the base and recent files of the index into a new base, when
-- the recent files hold 'joinAt' bytes, beside the calls of 'followTip':
-- see the head of the module. One runs at a time, and no fold runs
-- meanwhile.
--
-- The files before are deleted once the new index is published: a
-- follower that cannot open the new index keeps the index before, and
-- its files.
joinBeside :: Follower n -> IO (Either FollowFailure Joining)
joinBeside follower = mask $ \restore -> do
  due <- begin
  if due
    then restore joinNow `finally` atomically (writeTVar follower.joining False)
    else pure (Right NotDue)
  where
    settings = follower.settings
    begin = withMVar follower.lock $ \_ -> do
      layers <- readLayers follower
      folding <- readTVarIO follower.folding
      joining <- readTVarIO follower.joining
      let due = not joining && folding == 0 && recentBytes layers.settled.manifest >= max 1 settings.joinAt
      due <$ when due (atomically (writeTVar follower.joining True))
    -- The join reads the index of the layers, which no fold replaces
    -- meanwhile
    joinNow = withLayers follower $ \layers -> runExceptT $ do
      written JoinRefused (joinFiles settings.index.folder layers.settled settings.partBytes settings.joinMargin settings.onJoinStep) >>= \case
        Left room -> pure (NoRoom room)
        Right manifest -> do
          ExceptT . withMVar follower.lock $ \_ -> do
            now <- readLayers follower
            fmap (const ()) <$> switchIndex follower now.settled manifest now.tip now.mempool
          lift (removeUnnamed settings.index.folder manifest >> settings.onJoinStep JoinCleaned)
          pure (Joined manifest.height)

-- | Opens the index that a fold wrote, given the index before it, the
-- manifest of the fold, the blocks that the tip layer keeps and the
-- mempool, and gives new questions its layers. Masked from the opening to
-- the publication: a stop between the two would leave the new index open.
switchIndex :: Follower n -> Index n -> Manifest -> Tip -> Mempool n -> IO (Either FollowFailure (Layers n))
switchIndex follower before manifest left mempool = mask_ . runExceptT $ do
  (index, close) <- withExceptT IndexRefused (ExceptT (reopenIndex follower.settings.index follower.node before))
  unless (indexBelow index == tipBelow left && manifest.height == (tipBelow left).height) $ do
    lift close
    throwE (FoldRefused "the settled files after the fold do not end at the block below the tip layer")
  generation <- lift (newGeneration close)
  let folded = chainLayers index left mempool
  lift $ do
    old <- readTVarIO follower.current
    atomically (writeTVar follower.current Current {layers = folded, generation})
    retire old.generation
  pure folded

-- | Gives new questions these layers, of the open index that they have
-- now.
publish :: Follower n -> Layers n -> IO ()
publish follower layers = atomically (modifyTVar' follower.current (\now -> Current {layers, generation = now.generation}))

-- | An action, or the error of the system that it threw.
tryIO :: IO a -> IO (Either IOException a)
tryIO = try

-- | A step that writes files of the index, with its failure: the reason
-- that it gives or the error of the system, as the failure given, and a
-- damaged file, as 'FileDamaged'.
written :: (String -> FollowFailure) -> IO (Either String a) -> ExceptT FollowFailure IO a
written refused action =
  ExceptT $
    try (tryIO action) >>= \case
      Left (DamagedFile damaged) -> pure (Left (FileDamaged damaged))
      Right (Left problem) -> pure (Left (refused (show problem)))
      Right (Right outcome) -> pure (first refused outcome)
