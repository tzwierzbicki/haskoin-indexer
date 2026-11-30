{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Follow
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The follower of the chain: it keeps the layers of the answers up to
-- date with the chain that the node's files hold (@architecture.md@,
-- "Following the chain").
--
-- == What it does
--
-- 'withFollower' opens the index, repairs a fold that stopped
-- ("Haskoin.Indexer.Follow.Fold"), walks the node's files once
-- ("Haskoin.Indexer.Follow.Watch"), and makes the summaries of the blocks
-- above the last settled block again: the tip layer lives in memory
-- only. 'followChain' then brings the layers up to date with the chain
-- that the node's files hold now: it reads the new records at the end of
-- the files, chooses the best chain ("Haskoin.Indexer.Follow.Chain"),
-- drops the blocks of the tip layer that left it, summarises the blocks
-- that joined it, and folds the lowest blocks into the settled files when
-- the tip layer holds 'foldSize' blocks more than the 'keep' that it
-- keeps. The program calls it every few seconds while it serves
-- ("Haskoin.Indexer.Follow.Loop"); build-order step 5 is to call it when
-- the node says that it connected a block, with the hash of its best
-- block.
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
-- built again. A best block that the node's files do not hold yet asks
-- for a later call.
module Haskoin.Indexer.Follow
  ( -- * Settings
    FollowSettings (..),
    followSettings,

    -- * The follower
    Follower,
    withFollower,
    withLayers,
    followChain,
    Followed (..),

    -- * Failures
    FollowFailure (..),
    describeFollowFailure,
  )
where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.DeepSeq (force)
import Control.Exception (IOException, bracket, evaluate, interruptible, mask_, onException, try)
import Control.Monad (unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE, withExceptT)
import Data.Bifunctor (first)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Follow.Chain (ChainProblem, Link (..), chainAbove, describeChainProblem)
import Haskoin.Indexer.Follow.Fold (FoldStep, foldBlocks, undoStoppedFold)
import Haskoin.Indexer.Follow.Watch (Seen (..), Watch, WatchFailure (..), describeWatchFailure, settleWatch, startWatch, updateWatch)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, addressKinds)
import Haskoin.Indexer.Layers (Layers (..), NewBlock (..), indexBelow, settledLayers, summarise)
import Haskoin.Indexer.Layers.Tip (Below (..), Tip, TipBlock (..), addSummaries, dropAbove, takeOldest, tipBelow, tipBlocks)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder (..), pooled, readBlock, readUndo)
import Haskoin.Indexer.Settled.Index (Failure, Index (..), OpenFailure, Settings (..), describeFailure, describeOpenFailure, openIndex, reopenIndex)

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
    -- | the files of the node that the first walk reads at once
    walkers :: !Int,
    -- | Told each step of a fold when it is done: for a test that stops a
    -- fold there, or for a log.
    onFoldStep :: FoldStep -> IO ()
  }

-- | The settings of the follower of an index: a tip layer of 100 blocks,
-- folds of 144 blocks, 16 blocks summarised together, and 8 files of the
-- node walked at once.
followSettings :: Settings -> FollowSettings
followSettings index = FollowSettings {index, keep = 100, foldSize = 144, batch = 16, walkers = 8, onFoldStep = \_ -> pure ()}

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
  deriving (Eq, Show)

-- | A sentence that says why the follower stopped.
describeFollowFailure :: FollowFailure -> String
describeFollowFailure = \case
  IndexRefused failure -> describeOpenFailure failure
  FilesRefused failure -> describeWatchFailure failure
  ChainRefused problem -> describeChainProblem problem
  BlockRefused failure -> describeFailure failure
  FoldRefused why -> "The blocks could not be written into the settled files: " <> why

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

-- | An open index, with the count of the questions that use it.
data Generation = Generation
  { close :: IO (),
    users :: !(TVar Int),
    -- | replaced by the index after a fold: closed when no question uses it
    retired :: !(TVar Bool)
  }

-- | The layers that a new question takes, with the open index of their
-- settled files.
data Current = Current
  { layers :: !Layers,
    generation :: !Generation
  }

-- | The follower of the chain: see the head of the module.
data Follower = Follower
  { settings :: !FollowSettings,
    node :: !BlocksFolder,
    kinds :: !AddressKinds,
    current :: !(TVar Current),
    -- | what the walks of the node's files found, which only the call of
    -- 'followChain' that holds the lock changes
    watch :: !(IORef Watch),
    lock :: !(MVar ())
  }

-- | Runs an action with the follower of the index of the settings, which
-- has the tip layer of the chain that the node's files hold, up to the
-- best block that the node names, or else up to the block with the most
-- work: see the head of the module. The index and its files are closed
-- when the action ends, once no question uses them.
withFollower :: FollowSettings -> BlocksFolder -> Maybe BlockHash -> (Follower -> IO a) -> IO (Either FollowFailure a)
withFollower settings node named action =
  bracket (start settings node named) (either (const (pure ())) stop) $ \case
    Left failure -> pure (Left failure)
    Right follower -> Right <$> action follower
  where
    stop follower = withMVar follower.lock $ \_ -> retire . (\now -> now.generation) =<< readTVarIO follower.current

-- | Opens the index, repairs a fold that stopped, walks the node's files
-- and makes the tip layer.
--
-- 'withFollower' runs it as the start of a bracket, where a stop would
-- otherwise wait for its end, the threads of its walks included: so what
-- follows the opening of the index is interruptible (see the head of the
-- module). On a failure or an exception, the index of the layers is
-- closed: the one of the last fold, if the start folded.
start :: FollowSettings -> BlocksFolder -> Maybe BlockHash -> IO (Either FollowFailure Follower)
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
      repaired <- lift (tryIO (undoStoppedFold settings.index.folder index.manifest))
      either (throwE . FoldRefused . show) (either (throwE . FoldRefused) pure) repaired
      watch <- withExceptT FilesRefused (ExceptT (startWatch settings.walkers node index.blocks))
      follower <- lift $ do
        watchRef <- newIORef watch
        lock <- newMVar ()
        pure Follower {settings, node, kinds = addressKinds node.network, current, watch = watchRef, lock}
      _ <- ExceptT (follow follower named)
      pure follower

-- | Brings the layers up to date with the chain that the node's files hold
-- now, whose best block the node names, when it is known: see the head of
-- the module.
followChain :: Follower -> Maybe BlockHash -> IO (Either FollowFailure Followed)
followChain follower named = withMVar follower.lock $ \_ -> runExceptT $ do
  layers <- lift (readLayers follower)
  watch <- lift (readIORef follower.watch)
  updated <- lift (updateWatch follower.node layers.settled.blocks watch)
  either (throwE . FilesRefused) (\new -> lift (writeIORef follower.watch $! new)) updated
  ExceptT (follow follower named)

-- | Runs a question on one value of the layers: see the head of the
-- module.
withLayers :: Follower -> (Layers -> IO a) -> IO a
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

-- | The layers that a new question takes.
readLayers :: Follower -> IO Layers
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
-- above the fork leave it, the new ones join it, a batch at a time, and
-- the folds that fall due are made. The layers are published after each
-- fold and at the end.
follow :: Follower -> Maybe BlockHash -> IO (Either FollowFailure Followed)
follow follower named = runExceptT $ do
  layers <- lift (readLayers follower)
  watch <- lift (readIORef follower.watch)
  links <- except (first ChainRefused (chainAbove layers.settled.blocks watch named))
  let held = [block.hash | block <- tipBlocks layers.tip]
      common = length (takeWhile id (zipWith (==) held [link.block.hash | link <- links]))
      kept = Layers {settled = layers.settled, tip = dropAbove ((tipBelow layers.tip).height + fromIntegral common) layers.tip}
      added = drop common links
  -- Evaluated before the batches, which would otherwise hold the tip
  -- layer before them
  disconnected <- lift (evaluate (force (reverse (drop common held))))
  final <- foldlM' addBatch (Progress kept []) (chunks follower.settings.batch added)
  lift (publish follower final.layers)
  pure Followed {disconnected, connected = [link.block.hash | link <- added], folded = final.folded}
  where
    addBatch now part = do
      blocks <- readBlocks follower part
      summaries <- withExceptT BlockRefused (summarise now.layers follower.kinds blocks)
      let grown = Layers {settled = now.layers.settled, tip = addSummaries (zip [link.block.hash | link <- part] summaries) now.layers.tip}
      foldDue follower (Progress grown now.folded)

-- | The layers so far, and the heights of the folds made.
data Progress = Progress
  { layers :: !Layers,
    folded :: ![BlockHeight]
  }

-- | A fold left of a list, in a monad.
foldlM' :: (Monad m) => (b -> a -> m b) -> b -> [a] -> m b
foldlM' step = go
  where
    go acc [] = pure acc
    go acc (x : xs) = step acc x >>= \next -> next `seq` go next xs

-- | Lists of so many items, the last one shorter.
chunks :: Int -> [a] -> [[a]]
chunks size items = case splitAt (max 1 size) items of
  ([], _) -> []
  (part, rest) -> part : chunks size rest

-- | The blocks of links, with their undo records, read from the node's
-- files.
readBlocks :: Follower -> [Link] -> ExceptT FollowFailure IO [NewBlock]
readBlocks follower links = ExceptT (sequence <$> pooled follower.settings.walkers links readOne)
  where
    readOne link = first (FilesRefused . NodeUnreadable . show) <$> tryIO (newBlock link)
    newBlock link = do
      bytes <- readBlock follower.node link.block.place
      undo <- mapM (\place -> (place,) <$> readUndo follower.node place) link.undo
      pure NewBlock {header = link.block.header, place = link.block.place, txCount = link.block.txCount, work = link.work, bytes, undo}

-- | Folds the lowest blocks of the tip layer into the settled files while
-- it holds 'foldSize' blocks more than the 'keep' that it keeps.
foldDue :: Follower -> Progress -> ExceptT FollowFailure IO Progress
foldDue follower progress
  | length (tipBlocks progress.layers.tip) < settings.keep + settings.foldSize = pure progress
  | otherwise = do
      let layers = progress.layers
          (taken, left) = takeOldest settings.foldSize layers.tip
      written <- lift (tryIO (foldBlocks settings.index.folder layers.settled.manifest taken settings.onFoldStep))
      manifest <- either (throwE . FoldRefused . show) (either (throwE . FoldRefused) pure) written
      folded <- ExceptT (switchIndex follower layers.settled manifest left)
      lift $ do
        watch <- readIORef follower.watch
        -- Evaluated now: a fold of the start would otherwise hold the
        -- table of blocks of each index before it
        writeIORef follower.watch $! settleWatch folded.settled.blocks watch
      foldDue follower (Progress folded (progress.folded <> [manifest.height]))
  where
    settings = follower.settings

-- | Opens the index that a fold wrote, given the index before it, the
-- manifest of the fold and the blocks that the tip layer keeps, and
-- gives new questions its layers. Masked from the opening to the
-- publication: a stop between the two would leave the new index open.
switchIndex :: Follower -> Index -> Manifest -> Tip -> IO (Either FollowFailure Layers)
switchIndex follower before manifest left = mask_ . runExceptT $ do
  (index, close) <- withExceptT IndexRefused (ExceptT (reopenIndex follower.settings.index follower.node before))
  unless (indexBelow index == tipBelow left && manifest.height == (tipBelow left).height) $ do
    lift close
    throwE (FoldRefused "the settled files after the fold do not end at the block below the tip layer")
  generation <- lift (newGeneration close)
  let folded = Layers {settled = index, tip = left}
  lift $ do
    old <- readTVarIO follower.current
    atomically (writeTVar follower.current Current {layers = folded, generation})
    retire old.generation
  pure folded

-- | Gives new questions these layers, of the open index that they have
-- now.
publish :: Follower -> Layers -> IO ()
publish follower layers = atomically (modifyTVar' follower.current (\now -> Current {layers, generation = now.generation}))

-- | An action, or the error of the system that it threw.
tryIO :: IO a -> IO (Either IOException a)
tryIO = try
