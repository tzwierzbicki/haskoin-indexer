{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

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
-- go on (@docs\/design\/following-the-chain.md@, "Following the chain").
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
-- == A node behind the settled blocks
--
-- When the node names a settled block below the last one, it is behind
-- the index on the index's own chain, as after a kill
-- ("Haskoin.Indexer.Follow.Chain"): the call ends well, and the layers
-- end at the last settled block, above the block named. The loop then
-- tells its timing ('behind'), which waits if its next wake would else
-- come at once. The timing of a node of Bitcoin Cash compares the
-- mempools at each wake until the layers end at the block of the node's
-- list, which a node below them never names, and each comparison names
-- that block, which is a wake: without a wait, the loop called the node's
-- RPC 3,900 times a second on regtest, for as long as the node was below
-- the settled blocks. It waits 'followSeconds'. Wallet mode met the same
-- loop, and waits in its own ("Haskoin.Indexer.Wallet.Follow"). The
-- timing of a node of Bitcoin Core does not wait: its next wake waits
-- for a message of the node, and a wait here would hold the messages
-- that follow.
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
-- after 'retrySeconds'; one that cannot be mended ends the loop. So does
-- a fold or a join that finds a damaged file of the index
-- ("Haskoin.Indexer.Files.Damage"): each later try would read the files
-- again, 70 GB for a join on mainnet, to find the same.
--
-- == Joins
--
-- The thread of the folds also joins the base and recent files of the
-- index into a new base when the recent files have grown enough
-- ('joinBeside'): once when the loop starts, and after each fold. So a
-- fold that falls due during a join waits for its end. A join that finds
-- no room on the drive, or that fails, is logged ('joiningLines',
-- 'joinRetryLine'), and the index goes on with its recent files until
-- the next fold, about a day later on mainnet, tries again.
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
    joiningLines,
    joinRetryLine,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, writeTVar)
import Control.Monad (unless)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Follow (FollowFailure (..), Followed (..), Follower, Joining (..), describeFollowFailure, foldBeside, followTip, joinBeside, withLayers)
import Haskoin.Indexer.Follow.Chain (ChainProblem (..))
import Haskoin.Indexer.Follow.Join (DriveRoom (..))
import Haskoin.Indexer.Follow.Watch (WatchFailure (..))
import Haskoin.Indexer.Layers (confirmed)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Failure (..))
import Haskoin.Network.Constants (KnownNetwork)
import Text.Printf (printf)

-- | When the loop calls the follower.
data Timing = Timing
  { -- | Waits until the chain may have changed, and gives the best block
    -- that the node names, when it names one.
    wake :: IO (Maybe BlockHash),
    -- | Waits after a failure that a later call may mend, before the
    -- next wake.
    pause :: IO (),
    -- | Run after a call that left the layers above the block named: the
    -- node is behind the settled blocks. A timing whose next wake would
    -- come at once waits here (the head of the module).
    behind :: IO ()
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

-- | Calls the follower each time that a timing wakes it, folds and joins
-- beside the calls, and logs what each call, each fold and each join
-- changed ('followedLines', 'joiningLines') and each failure that a
-- later call may mend ('retryLine', 'joinRetryLine'), until a 'lasting'
-- failure, which it gives: see the head of the module.
followLoop :: (KnownNetwork n) => (String -> IO ()) -> Timing -> Follower n -> IO FollowFailure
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
          -- The block named is not the best block of the layers: the node
          -- is behind the settled blocks (the head of the module)
          level <- withLayers follower (\layers -> pure $! all ((== Just best) . (confirmed layers).heightOfHash) named)
          unless level timing.behind
          calls due
        Left failure
          | lasting failure -> pure failure
          | otherwise -> logLine (retryLine failure) >> timing.pause >> calls due
    -- A join if one is due, then the next fold
    folds due = joins >>= maybe (nextFold due) pure
    nextFold due = do
      atomically (readTVar due >>= check >> writeTVar due False)
      foldBeside follower >>= \case
        Right Nothing -> nextFold due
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
              nextFold due
    -- The failure that ends the loop, if a join ends with one
    joins =
      joinBeside follower >>= \case
        Right joining -> Nothing <$ mapM_ logLine (joiningLines joining)
        Left failure
          | lasting failure -> pure (Just failure)
          | otherwise -> Nothing <$ logLine (joinRetryLine failure)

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
--   cannot be right: a later call reads the same bytes;
-- * a file of the index that does not have its checksum: the index must
--   be built again.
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
  BlockRefused (Disagreement _) -> True
  BlockRefused (Unreadable _) -> False
  -- The reads of the follower never refuse: only those of a question do
  BlockRefused (Refusal _) -> False
  FoldRefused _ -> False
  JoinRefused _ -> False
  FileDamaged _ -> True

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

-- | The lines of the log of a call of 'joinBeside': none when no join was
-- due.
joiningLines :: Joining -> [String]
joiningLines = \case
  NotDue -> []
  Joined height -> ["The base and recent files of the index are joined into new base files, up to block " <> show height <> "."]
  NoRoom room ->
    [ "The base and recent files of the index are not joined: the join needs "
        <> gigabytes room.needed
        <> " on the drive, and "
        <> gigabytes room.free
        <> " are free. The index goes on with its recent files, and the join is tried again after the next fold."
    ]
  where
    gigabytes :: Int -> String
    gigabytes bytes = printf "%.1f GB" (fromIntegral bytes / 1e9 :: Double)

-- | The line of the log of a join that failed: the index goes on with its
-- recent files. The line already says that the join failed, so the
-- reason of a v'JoinRefused' comes alone.
joinRetryLine :: FollowFailure -> String
joinRetryLine failure = "The indexer cannot join its base and recent files now, and tries again after the next fold: " <> why
  where
    why = case failure of
      JoinRefused reason -> reason
      other -> describeFollowFailure other

-- | The line of the log of a failure that a later call may mend.
retryLine :: FollowFailure -> String
retryLine failure = "The indexer cannot follow the chain now, and tries again later: " <> describeFollowFailure failure
