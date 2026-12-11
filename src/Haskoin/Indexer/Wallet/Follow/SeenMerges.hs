{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.SeenMerges
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The merges of the seen set while the follower of wallet mode reads a
-- range of blocks: a worker thread writes the file of a step of a merge,
-- while the thread of the steps connects the next blocks (@architecture.md@,
-- "The follower of wallet mode").
--
-- == The problem
--
-- A fold makes merges of the seen set due ("Haskoin.Indexer.Wallet.Seen.State").
-- A step of a merge is mostly work of the processor: it reads files that
-- no one changes, merges, and writes one new file. Run in line after
-- each fold, the steps took close to a third of the time of the thread
-- of the steps in a first sync of Bitcoin, which that thread limits.
--
-- == The design
--
-- One rule: __one change of the seen set at a time__. A change, a fold
-- or a step of a merge, is planned on the committed state, and committed
-- before the next one is planned. Only the write of the file of a step
-- runs outside the thread of the steps. A step and the first run of a
-- fold take the name of their file from the same number of the state, so
-- a fold that committed while a step was written would take its name.
--
-- So the thread of the steps keeps at most one step in flight, in a
-- worker that lives for the read of one range ('withWorker'), and
-- decides what to do after each block and at the end of the range by a
-- pure function ('decide'):
--
-- 1. after a block, it commits the step in flight that has ended, and
--    gives the next step that is due to the worker;
-- 2. before a fold, it waits for the step in flight and commits it;
--    after the fold, it gives the next step and does not wait;
-- 3. after a block, while the pile of the seen set
--    ('Haskoin.Indexer.Wallet.Index.walletPile') is over its bound, it
--    runs the steps that are due in line: the merges then fall behind
--    the folds, and each run that a check of a key reads costs it a read
--    of 4 kB;
-- 4. for the last block of a range, it gives no step to the worker:
--    near the tip each block is a range of its own, and its merges run
--    in line after it, as before the worker;
-- 5. at the end of the range, it waits for the step in flight and
--    commits it; level with the node's best block, it runs every step
--    that is still due in line, so that no merge is due at rest. On
--    another end, the steps left wait for the next range, also when the
--    pile is over its bound: the read may have ended for a failure, which
--    they would hold back, and the first block of the next range runs
--    them.
--
-- The thread of the steps is two threads in turn. 'afterBlock' runs in
-- the thread that 'Haskoin.Indexer.Wallet.Rest.Range.readRange' starts
-- for its action, a new one each time that it reads again from a
-- position, and 'rangeEnds' in the thread of the follower, which waits
-- for the reading meanwhile. They never run at once: the reading ends the
-- thread of its action, and waits for it, before it returns or throws,
-- also on a stop. So the worker and its variables are used by one thread
-- at a time, and that wait orders their reads and writes. A stop of the
-- program comes to the thread of the follower as an asynchronous
-- exception: the reading cancels the thread of the action, and waits for
-- it, then 'withWorker' cancels the worker, and waits for it; neither
-- cancel is ever read as a failed write. Nothing here may depend on which
-- thread runs it: no @myThreadId@, no exception thrown to the thread of
-- the steps, no @link@ of the worker, no bound thread.
--
-- The commit is the one of a step run in line, on the wallet that the
-- follower holds when it commits, never on the one that the step was
-- written from: that one is older than the blocks connected since. A
-- check before the commit says that no commit came between
-- ('Haskoin.Indexer.Wallet.Index.commitWrittenStep'); else it is a
-- defect, and the follower stops for good. The points of a write that the
-- specs stop at are told by the thread of the steps, when it commits: the
-- worker tells none.
--
-- The worker joins the thread of the steps on every way out of the range,
-- whatever ends it: 'withAsync' cancels it and waits for it. Its result is
-- then never read, and it is not linked to the thread of the steps. No
-- step is in flight outside the read of a range: the undo of a folded
-- block, the steps of the mempool and the close of the store never meet
-- one. No code opens a store of the folder while the follower runs: the
-- open of a store deletes the files that its state does not name, such as
-- the file of the step in flight.
--
-- The rejected ways: every step due ended before the next fold, which
-- hides almost nothing of a flush of the base, about 100 s on Bitcoin;
-- and folds that commit while a step is written, which need names
-- reserved outside the committed state, and a deeper tip layer.
--
-- == Failures
--
-- A step that is refused (its inputs do not read as the state says)
-- commits nothing; it is logged once ('mergeLater'), and no step starts
-- before the next fold, as when the steps ran in line. A write of a step
-- that throws (a full drive, a read that fails) is thrown again in the
-- thread of the steps, where the caller makes it a halt that lasts. A
-- stop while a step is written leaves a file that no state names: the
-- next write of the seen set takes its name again, and the next start
-- deletes it. The follower never deletes the file of a step: by the time
-- it would, another change may have taken the name.
module Haskoin.Indexer.Wallet.Follow.SeenMerges
  ( -- * The decision
    Moment (..),
    Facts (..),
    Action (..),
    decide,

    -- * The worker
    Worker,
    withWorker,

    -- * The calls of the follower
    afterBlock,
    rangeEnds,
    mergeLater,
  )
where

import Control.Concurrent.Async (Async, pollSTM, waitCatchSTM, withAsync)
import Control.Concurrent.STM (TMVar, atomically, isEmptyTMVar, newEmptyTMVarIO, orElse, putTMVar, readTMVar, takeTMVar)
import Control.Exception (SomeException, displayException, throwIO)
import Control.Monad (forever, void)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Index (WalletSettings (..), foldDue, walletMergeDue, walletPile, walletSettingsOf, walletStore)
import Haskoin.Indexer.Wallet.Store (Store, WrittenStep, writeSeenStep)

-- | When the follower decides.
data Moment
  = -- | after a block of a range, the last of the range or not
    AfterBlock !Bool
  | -- | when the read of a range ends, level with the node's best block
    -- or not
    RangeEnds !Bool
  deriving (Eq, Show)

-- | What the follower knows when it decides.
data Facts = Facts
  { -- | a step is in flight in the worker
    inFlight :: !Bool,
    -- | the step in flight has ended: its result waits
    ended :: !Bool,
    foldIsDue :: !Bool,
    mergeIsDue :: !Bool,
    -- | a step was refused since the last fold
    refused :: !Bool,
    -- | the pile of the seen set is over its bound
    overBound :: !Bool
  }
  deriving (Eq, Show)

-- | What the follower does next.
data Action
  = -- | wait for the step in flight, if it has not ended, and commit it
    TakeStep
  | Fold
  | -- | write the next step that is due and commit it, in line
    StepInLine
  | -- | give the next step that is due to the worker
    GiveStep
  | -- | nothing more: read the next block, or end the range
    Rest
  deriving (Eq, Show)

-- | The next action, by the rules of the head of the module.
decide :: Moment -> Facts -> Action
decide moment facts
  | facts.inFlight = if facts.ended || facts.foldIsDue || atEnd then TakeStep else Rest
  | facts.foldIsDue = Fold
  | not facts.mergeIsDue || facts.refused = Rest
  | otherwise = case moment of
      AfterBlock lastOfRange
        | facts.overBound -> StepInLine
        | lastOfRange -> Rest
        | otherwise -> GiveStep
      -- The bound does not count at an end below the best block: the read
      -- may have ended for a failure, which the steps would hold back,
      -- and the first block of the next range runs them
      RangeEnds level -> if level then StepInLine else Rest
  where
    atEnd = case moment of
      RangeEnds _ -> True
      AfterBlock _ -> False

-- | The worker of the read of a range, and its step in flight.
data Worker = Worker
  { -- | the store whose next step the worker writes
    requests :: !(TMVar Store),
    -- | the result of the step, or the exception of its write
    results :: !(TMVar (Either SomeException (Either String (Maybe WrittenStep)))),
    inFlight :: !(IORef Bool),
    thread :: !(Async ())
  }

-- | Runs an action, the read of a range, with a worker that writes the
-- steps given to it, one at a time; the worker is cancelled and joined
-- when the action ends, whatever ends it.
withWorker :: Context -> (Worker -> IO a) -> IO a
withWorker context action = do
  requests <- newEmptyTMVarIO
  results <- newEmptyTMVarIO
  inFlight <- newIORef False
  withAsync (work context requests results) $ \thread -> action Worker {requests, results, inFlight, thread}

-- | The loop of the worker: a step written for each store given, between
-- the gates of the context.
work :: Context -> TMVar Store -> TMVar (Either SomeException (Either String (Maybe WrittenStep))) -> IO ()
work context requests results = forever $ do
  store <- atomically (takeTMVar requests)
  context.gate BeforeWrite
  result <- trySync (writeSeenStep store)
  context.gate AfterWrite
  atomically (putTMVar results result)

-- | The merges after a block of a range has been connected and given,
-- given the height of the node's best block, the top of the range, and
-- whether the block is the last of the range, with the folds that are
-- due: whether a fold ran, or why a fold was refused.
afterBlock :: Context -> Worker -> Int -> Bool -> IO (Either String Bool)
afterBlock context worker best lastOfRange = go False
  where
    go folded = do
      follower <- currentState context
      facts <- factsOf context worker (Just best) follower
      case decide (AfterBlock lastOfRange) facts of
        TakeStep -> takeStep context worker >> go folded
        Fold ->
          foldStep context best follower >>= \case
            Left why -> pure (Left why)
            Right _ -> writeIORef context.mergeRefused False >> go True
        StepInLine -> stepInLine context follower >> go folded
        GiveStep -> giveStep context worker follower >> go folded
        Rest -> pure (Right folded)

-- | The merges when the read of a range ends, level with the node's best
-- block or not.
rangeEnds :: Context -> Worker -> Bool -> IO ()
rangeEnds context worker level = do
  follower <- currentState context
  facts <- factsOf context worker Nothing follower
  case decide (RangeEnds level) facts of
    TakeStep -> takeStep context worker >> rangeEnds context worker level
    StepInLine -> stepInLine context follower >> rangeEnds context worker level
    -- No fold is due at the end of a range, and no step is given
    _ -> pure ()

-- | The facts of a follower, given the node's best block after a block,
-- for the folds; none at the end of a range.
factsOf :: Context -> Worker -> Maybe Int -> Follower -> IO Facts
factsOf context worker best follower = do
  inFlight <- readIORef worker.inFlight
  -- A worker that died ended its step too: its exception is taken then
  ended <- atomically ((||) . not <$> isEmptyTMVar worker.results <*> (isJust <$> pollSTM worker.thread))
  refused <- readIORef context.mergeRefused
  let wallet = follower.wallet
  pure
    Facts
      { inFlight,
        ended,
        foldIsDue = maybe False (`foldDue` wallet) best,
        mergeIsDue = walletMergeDue wallet,
        refused,
        overBound = walletPile wallet > (walletSettingsOf wallet).pileBound
      }

-- | Gives the next step of the follower's wallet to the worker.
giveStep :: Context -> Worker -> Follower -> IO ()
giveStep context worker follower = do
  writeIORef worker.inFlight True
  atomically (putTMVar worker.requests (walletStore follower.wallet))
  context.gate (StepGiven (atomically (void (readTMVar worker.results) `orElse` void (waitCatchSTM worker.thread))))

-- | Waits for the step in flight, and commits it on the follower's state
-- now. A write that threw throws again here; a worker that ended throws.
takeStep :: Context -> Worker -> IO ()
takeStep context worker = do
  context.gate StepAwaited
  result <- atomically ((Right <$> takeTMVar worker.results) `orElse` (Left <$> waitCatchSTM worker.thread))
  writeIORef worker.inFlight False
  case result of
    Left ended -> throwIO (userError ("The writer of the merges of the seen set ended: " <> either displayException (const "it returned.") ended))
    Right (Left failure) -> throwIO failure
    Right (Right (Left why)) -> refuse context why
    Right (Right (Right Nothing)) -> pure ()
    Right (Right (Right (Just written))) -> currentState context >>= \follower -> commitStep context follower written

-- | The next step that is due, written and committed in line.
stepInLine :: Context -> Follower -> IO ()
stepInLine context follower = mergeStep context follower >>= mapM_ (refuse context)

-- | A step refused: logged, and no step starts before the next fold.
refuse :: Context -> String -> IO ()
refuse context why = writeIORef context.mergeRefused True >> context.logLine (mergeLater why)

-- | The sentence of a step of a merge of the seen set that was refused.
-- A proposal.
mergeLater :: String -> String
mergeLater why = "A merge of the seen set failed, and runs again at the next fold: " <> why
