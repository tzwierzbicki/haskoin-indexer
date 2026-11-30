{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Follow.Loop
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The calls of the follower that keep the layers up to date while the
-- program serves: when they are made, what they log, and what a failure
-- does.
--
-- == When
--
-- 'followLoop' calls 'followTip' each time that its t'Timing' wakes it,
-- until a failure stops it, and folds beside the calls, in a thread of
-- its own ('foldBeside'): a fold writes for 7 to 13 s on mainnet today,
-- and longer as the recent files grow, while new blocks and the mempool
-- go on (@architecture.md@, "Following the chain").
--
-- The timing is a parameter. The program gives the timing of the node
-- ("Haskoin.Indexer.Follow.Node"): it wakes the follower when the node
-- says that a block joined or left its chain, with the best block that
-- the node names, and every 'followSeconds' while the indexer hears
-- nothing from the node. A test gives a timing of its own.
--
-- While the indexer hears nothing from the node, its timer wakes the
-- follower every 'followSeconds'. A call costs 0.02 to 0.04 s on mainnet
-- when the node's files hold nothing new, and 0.16 s with a new block.
-- The interval bounds how late a new block reaches the answers then,
-- against the cost of the calls that find nothing.
--
-- == Failures
--
-- A failure leaves the layers of the last call that ended well: the
-- answers stay right, and only get older. 'lasting' says whether a later
-- call can mend a failure. One that can is logged, and the loop calls
-- again after a pause ('retrySeconds'). One that cannot ends the loop
-- with it, and the program stops with its sentence: it would otherwise
-- serve a chain that gets older with each block, which @\/health@ would
-- say only 4 hours later. Nothing here deletes the index: when the index
-- must be built again, the sentence says so, and the user decides.
--
-- A fold that fails is logged in the same way, and the next one is tried
-- after 'retrySeconds'; one that cannot be mended ends the loop.
--
-- The loop does not catch the exceptions of a call. One that a call
-- throws, which is no t'FollowFailure', ends the loop with it, and a stop
-- of the program cancels the loop where it is, a fold included: the
-- manifest is the commit point of a fold, and the next start undoes what
-- a fold that stopped left.
module Haskoin.Indexer.Follow.Loop
  ( -- * The loop
    followLoop,
    Timing (..),
    followSeconds,
    retrySeconds,

    -- * What it decides and logs
    lasting,
    followedLines,
    retryLine,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, writeTVar)
import Control.Monad (unless)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Follow (FollowFailure (..), Followed (..), Follower, describeFollowFailure, foldBeside, followTip, withLayers)
import Haskoin.Indexer.Follow.Chain (ChainProblem (..))
import Haskoin.Indexer.Follow.Watch (WatchFailure (..))
import Haskoin.Indexer.Layers (confirmed)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Failure (..))

-- | When the loop calls the follower.
data Timing = Timing
  { -- | Waits until the chain may have changed, and gives the best block
    -- that the node names, when it names one.
    wake :: IO (Maybe BlockHash),
    -- | Waits after a failure that a later call may mend, before the
    -- next wake.
    pause :: IO ()
  }

-- | The seconds between two calls of the timer, while the indexer hears
-- nothing from the node: 5. A new block reaches the answers at most 5 s
-- after the node wrote it, which is short beside the 10 minutes between
-- two blocks. The calls that find nothing new cost 0.02 to 0.04 s of one
-- core every 5 s on mainnet: under 1%. While the node's messages come, a
-- block comes with its message instead.
followSeconds :: Int
followSeconds = 5

-- | The seconds of the pause after a failure that a later call may mend:
-- 60. A fold that cannot write, on a full drive, writes for seconds
-- before it fails, and each failure writes a line in the log: a minute
-- keeps both small, and a read that the system refused for a moment
-- costs a minute of delay.
retrySeconds :: Int
retrySeconds = 60

-- | Calls the follower each time that a timing wakes it, folds beside the
-- calls, and logs what each call and each fold changed
-- ('followedLines') and each failure that a later call may mend
-- ('retryLine'), until a 'lasting' failure, which it gives: see the head
-- of the module.
followLoop :: (String -> IO ()) -> Timing -> Follower -> IO FollowFailure
followLoop logLine timing follower = do
  -- Whether a fold may have fallen due since the last one
  due <- newTVarIO True
  either id id <$> race (calls due) (folds due)
  where
    calls due = do
      named <- timing.wake
      followTip follower named >>= \case
        Right followed -> do
          best <- withLayers follower (\layers -> pure (confirmed layers).best)
          mapM_ logLine (followedLines best followed)
          unless (null followed.connected) $ atomically (writeTVar due True)
          calls due
        Left failure
          | lasting failure -> pure failure
          | otherwise -> logLine (retryLine failure) >> timing.pause >> calls due
    folds due = do
      atomically (readTVar due >>= check >> writeTVar due False)
      foldBeside follower >>= \case
        Right Nothing -> folds due
        Right (Just height) -> do
          logLine (foldedLine height)
          atomically (writeTVar due True)
          folds due
        Left failure
          | lasting failure -> pure failure
          | otherwise -> do
              logLine (retryLine failure)
              threadDelay (retrySeconds * 1000000)
              atomically (writeTVar due True)
              folds due

-- | Whether no later call of the follower can mend a failure, so that the
-- follower stops for good:
--
-- * a reorganisation deeper than the tip layer, or node's files that no
--   longer hold a settled block at its place: the index must be built
--   again;
-- * a file of the node that is shorter than a walk read it: its files
--   were replaced, and a walk can only go on from where it read, which
--   is no longer a record; a new start checks the files again;
-- * an index that cannot be opened after a fold: the new manifest may
--   be written, and a new start opens what it names;
-- * a block of the node's files, or a file of the index, that holds what
--   cannot be right: a later call reads the same bytes.
--
-- The others may pass: a best block or an undo record that the node's
-- files do not hold yet, a read that the system refused, and a fold that
-- could not write, which the next fold undoes before it writes again.
lasting :: FollowFailure -> Bool
lasting = \case
  ChainRefused (DeepReorganisation _ _) -> True
  ChainRefused (UnknownBest _) -> False
  ChainRefused (NoUndoYet _) -> False
  FilesRefused (SettledMoved _ _) -> True
  FilesRefused (FileShrank _) -> True
  FilesRefused (NodeUnreadable _) -> False
  IndexRefused _ -> True
  BlockRefused (IndexDefect _ _) -> True
  BlockRefused (NodeDefect _ _) -> True
  BlockRefused (Unreadable _) -> False
  FoldRefused _ -> False

-- | The lines of the log of a call of the follower that changed the
-- layers, given the height of the best block after it: the blocks that
-- left the chain, those that joined it, and the height of each fold. A
-- call that changed nothing gives none.
followedLines :: BlockHeight -> Followed -> [String]
followedLines best followed =
  [blocks (fork + 1) left <> " left the chain." | left > 0]
    <> [blocks (fork + 1) joined <> " joined the chain." | joined > 0]
    <> map foldedLine followed.folded
  where
    left = fromIntegral (length followed.disconnected)
    joined = fromIntegral (length followed.connected)
    -- The last block that both chains share
    fork = best - joined
    blocks :: BlockHeight -> BlockHeight -> String
    blocks first count
      | count == 1 = "Block " <> show first
      | otherwise = "Blocks " <> show first <> " to " <> show (first + count - 1)

-- | The line of the log of a fold, given the height of the last settled
-- block after it.
foldedLine :: BlockHeight -> String
foldedLine height = "The blocks up to " <> show height <> " are settled in the files of the index."

-- | The line of the log of a failure that a later call may mend.
retryLine :: FollowFailure -> String
retryLine failure = "The indexer cannot follow the chain now, and tries again later: " <> describeFollowFailure failure
