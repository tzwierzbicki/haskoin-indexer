{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.SeenMerges
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The merges of the seen set while the follower of wallet mode reads a
-- range of blocks: a worker thread writes the file of a step of a merge,
-- while the thread of the steps connects the next blocks (@docs\/design\/wallet\/follower.md@,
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
-- One rule: __one step at a time, and each name given once__. A step of a
-- merge is planned on the state of the follower, and takes the name of
-- its file and the number of its run out of the counters of that state
-- at once ('Haskoin.Indexer.Wallet.Index.planMergeStep'); the state that
-- holds them is given to the readers before the step goes to the worker
-- ('Haskoin.Indexer.Wallet.Follow.Steps.planStep'). Folds commit while
-- the step is written, under later names. The step then commits on the
-- state of that moment, after a check that only folds came since its
-- plan ('Haskoin.Indexer.Wallet.Index.commitWrittenStep'): the state
-- that it makes is the one that the step, committed first, then the
-- folds, would have made ("Haskoin.Indexer.Wallet.Seen.State", a step
-- and the folds beside it). Only the write of the file of a step runs
-- outside the thread of the steps.
--
-- So the thread of the steps keeps at most one step in flight, in a
-- worker that lives for the read of one range ('withWorker'), and
-- decides what to do after each block and at the end of the range by a
-- pure function ('decide'):
--
-- 1. after a block, it commits the step in flight that has ended, and
--    gives the next step that is due to the worker;
-- 2. a fold that is due runs beside the step in flight, which goes on;
--    with no step in flight, the next step is given after the fold;
-- 3. after a block, while the pile of the seen set
--    ('Haskoin.Indexer.Wallet.Index.walletPile') is over its bound, it
--    waits for the step in flight, commits it, and runs the steps that
--    are due in line: the merges then fall behind the folds, and each
--    run that a check of a key reads costs it a read of 4 kB. The next
--    blocks wait for these steps, so each writes several parts of its
--    merge at once ('Haskoin.Indexer.Wallet.Index.mergeSeenStep');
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
-- planned on: that one is older than the folds and the blocks since. The
-- points of a write that the specs stop at are told by the thread of the
-- steps, when it commits: the worker tells none.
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
-- The cost: a fold and the write of a step now overlap, so the heap can
-- hold the memory of one step more at its peak, up to about 30 MB. The
-- steps in line hold up to 4 times that, and no fold runs beside them.
--
-- The rejected ways: every step due ended before the next fold, which
-- hides almost nothing of a flush of the base, about 100 s on Bitcoin;
-- each fold waiting for the step in flight, the rule before this one,
-- which made the folds wait for a sixth of the time of a first sync of
-- Bitcoin on its late blocks; folds that wait late, with their blocks
-- kept in the tip layer meanwhile, which costs memory; and the names
-- reserved in the manifest on the drive, which would make a commit of
-- its own for each plan: the reservation lives in the writer of the
-- store alone.
--
-- == Failures
--
-- A step that is refused (its inputs do not read as the state says)
-- commits nothing; it is logged once ('mergeLater'), and no step starts
-- before the next fold, as when the steps ran in line. A write of a step
-- that throws (a full drive, a read that fails) is thrown again in the
-- thread of the steps, where the caller makes it a halt that lasts. An
-- input whose checksum differs throws
-- 'Haskoin.Indexer.Files.Damage.DamagedFile' at the first step of its
-- merge, before any write, in the worker or in line: it goes through the
-- thread of the steps, and ends the follower and the program, since no
-- later merge can pass. A check before the commit that fails is a
-- defect: the commit throws, and the follower stops for good.
--
-- The worker forgets the file of a step when the thread of the steps
-- takes the result that the worker put, before the checks and the
-- manifest of the commit: a step that was taken keeps its file, whatever
-- comes after, since its manifest may be on the drive. A write that is
-- refused has deleted its own file already. One that throws has too,
-- unless that delete failed: the follower then stops for good, and the
-- next start deletes the file, which no state names. A step whose result
-- was never put or never taken (a worker that ended, or a range that ends
-- by a failure or a stop while the step is in flight) never commits: once
-- the worker has been joined, 'withWorker' deletes its
-- file, if the state of the follower does not name it and is past its
-- name, and the manifest on the drive does not name it
-- ('Haskoin.Indexer.Wallet.Store.discardStep'). Else, or when the delete
-- itself fails (a manifest that cannot be read, an unlink that the drive
-- refuses), it deletes nothing and throws t'StepFileKept', which the
-- follower makes a halt that lasts, also after a failure that may mend:
-- a retry would go on beside a file that the checks kept. A stop of the
-- program wins over it, and goes out as it came: the program must end.
-- The failure that ended the range, if any, goes with t'StepFileKept',
-- so that a halt that lasts keeps its own sentence, the first cause
-- (@keptFileLasts@ of "Haskoin.Indexer.Wallet.Follow.Chain").
-- A crash leaves the file to the next start, which deletes the files
-- that no state names. The names of a step that never commits stay
-- unused in the run of the program: the next plan takes later ones.
module Haskoin.Indexer.Wallet.Follow.SeenMerges
  ( -- * The decision
    Moment (..),
    Facts (..),
    Action (..),
    decide,

    -- * The worker
    Worker,
    withWorker,
    StepFileKept (..),

    -- * The calls of the follower
    afterBlock,
    rangeEnds,
    mergeLater,
  )
where

import Control.Concurrent.Async (Async, pollSTM, waitCatchSTM, withAsync)
import Control.Concurrent.STM (TMVar, atomically, isEmptyTMVar, newEmptyTMVarIO, orElse, putTMVar, readTMVar, takeTMVar)
import Control.Exception (Exception (..), SomeAsyncException, SomeException, mask, throwIO, try)
import Control.Monad (forever, void, when)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Index (WalletSettings (..), foldDue, walletMergeDue, walletPile, walletSettingsOf, walletStore)
import Haskoin.Indexer.Wallet.Store (PlannedStep, WrittenStep, discardStep, writeSeenStep)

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

-- | The next action, by the rules of the head of the module. With a step
-- in flight, no other step is given or run in line, and a fold runs
-- beside it.
decide :: Moment -> Facts -> Action
decide moment facts
  | facts.inFlight = if facts.ended || atEnd || facts.overBound then TakeStep else if facts.foldIsDue then Fold else Rest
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
  { -- | the step that the worker writes next
    requests :: !(TMVar PlannedStep),
    -- | the result of the step, or the exception of its write
    results :: !(TMVar (Either SomeException (Either String WrittenStep))),
    -- | the step in flight: given, and its result not taken yet. Its
    -- file, if written, is one that no manifest names
    untaken :: !(IORef (Maybe PlannedStep)),
    thread :: !(Async ())
  }

-- | The file of a step whose result was never taken, which 'withWorker'
-- could not delete safely: why, and the failure that ended the read of
-- the range before, if one did, for the caller to tell the first cause
-- of a halt that lasts. A defect, or a drive that fails, which the
-- follower makes a halt that lasts; the next start deletes the file if
-- no state names it.
data StepFileKept = StepFileKept !String !(Maybe SomeException)
  deriving (Show)

instance Exception StepFileKept

-- | Runs an action, the read of a range, with a worker that writes the
-- steps given to it, one at a time; the worker is cancelled and joined
-- when the action ends, whatever ends it. Then the file of a step whose
-- result was never taken, if any, is deleted when that is safe, and the
-- range ends as the failures in the head of the module say.
--
-- Not a @finally@, whose second exception replaces the first: a delete
-- that throws would turn a stop of the program into a failure that the
-- follower tries again. The delete runs masked, so that the exception
-- that ended the action is thrown again after it. A second stop comes in
-- only where the delete may block, at the open of the manifest; it then
-- ends the delete before its unlink, the only change that it makes, and
-- goes out as the stop: the file stays to the next start.
withWorker :: Context n -> (Worker -> IO a) -> IO a
withWorker context action = do
  requests <- newEmptyTMVarIO
  results <- newEmptyTMVarIO
  untaken <- newIORef Nothing
  mask $ \restore -> do
    ended <- try (restore (withAsync (work context requests results) (\thread -> action Worker {requests, results, untaken, thread})))
    kept <- discardUntaken context untaken
    either throwIO pure (rangeEnd ended kept)

-- | How the read of a range ends, given how its action ended and why the
-- file of its untaken step was kept, if it was: a stop of the program
-- (an asynchronous exception) wins; else a kept file, with the failure
-- of the action, if any; else what the action gave.
rangeEnd :: Either SomeException a -> Maybe String -> Either SomeException a
rangeEnd ended kept = case (ended, kept) of
  (Left stop, _) | Just (_ :: SomeAsyncException) <- fromException stop -> Left stop
  (_, Just why) -> Left (toException (StepFileKept why (either Just (const Nothing) ended)))
  _ -> ended

-- | Deletes the file of the step whose result was never taken, if any,
-- by the checks of 'Haskoin.Indexer.Wallet.Store.discardStep' against the
-- state of the follower: why the file was kept, if it was. A delete that
-- fails keeps the file too, with the failure as its reason. Runs once the
-- worker has been joined: nothing writes the file any more.
discardUntaken :: Context n -> IORef (Maybe PlannedStep) -> IO (Maybe String)
discardUntaken context untaken =
  readIORef untaken >>= \case
    Nothing -> pure Nothing
    Just planned -> do
      follower <- currentState context
      either (Just . displayException) (either Just (const Nothing)) <$> trySync (discardStep (walletStore follower.wallet) planned)

-- | The loop of the worker: the file of each step given written, between
-- the gates of the context.
work :: Context n -> TMVar PlannedStep -> TMVar (Either SomeException (Either String WrittenStep)) -> IO ()
work context requests results = forever $ do
  planned <- atomically (takeTMVar requests)
  context.gate BeforeWrite
  result <- trySync (writeSeenStep planned)
  context.gate AfterWrite
  atomically (putTMVar results result)

-- | Waits until the step in flight has ended: its result is put, or the
-- worker ended.
awaitResult :: Worker -> IO ()
awaitResult worker = atomically (void (readTMVar worker.results) `orElse` void (waitCatchSTM worker.thread))

-- | The merges after a block of a range has been connected and given,
-- given the height of the node's best block, the top of the range, and
-- whether the block is the last of the range, with the folds that are
-- due: whether a fold ran, or why a fold was refused.
afterBlock :: Context n -> Worker -> Int -> Bool -> IO (Either String Bool)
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
            Right _ -> do
              writeIORef context.mergeRefused False
              inFlight <- isJust <$> readIORef worker.untaken
              when inFlight (context.gate (FoldBeside (awaitResult worker)))
              go True
        StepInLine -> stepInLine context follower >> go folded
        GiveStep -> giveStep context worker follower >> go folded
        Rest -> pure (Right folded)

-- | The merges when the read of a range ends, level with the node's best
-- block or not.
rangeEnds :: Context n -> Worker -> Bool -> IO ()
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
factsOf :: Context n -> Worker -> Maybe Int -> Follower n -> IO Facts
factsOf context worker best follower = do
  inFlight <- isJust <$> readIORef worker.untaken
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

-- | Plans the next step of the follower's wallet, gives the state that
-- holds its names, and only then gives the step to the worker (see the
-- design in the head of the module). With a step in flight it throws, a
-- defect of 'decide': the worker takes one step at a time, so the thread
-- of the steps would wait for ever to give it a second one.
giveStep :: Context n -> Worker -> Follower n -> IO ()
giveStep context worker follower = do
  inFlight <- isJust <$> readIORef worker.untaken
  when inFlight (throwIO (userError "A step of a merge of the seen set was given to the worker while another is in flight."))
  planStep context follower
    >>= mapM_
      ( \planned -> do
          writeIORef worker.untaken (Just planned)
          atomically (putTMVar worker.requests planned)
          context.gate (StepGiven (awaitResult worker))
      )

-- | Waits for the step in flight, and commits it on the follower's state
-- now. The worker forgets the step as soon as its result is taken,
-- before the commit: see the failures in the head of the module. A write
-- that threw throws again here; a worker that ended throws, and leaves
-- its step to the end of the range, as a step whose result never came.
takeStep :: Context n -> Worker -> IO ()
takeStep context worker = do
  context.gate StepAwaited
  result <- atomically ((Right <$> takeTMVar worker.results) `orElse` (Left <$> waitCatchSTM worker.thread))
  case result of
    Left ended -> throwIO (userError ("The writer of the merges of the seen set ended: " <> either displayException (const "it returned.") ended))
    Right outcome -> do
      writeIORef worker.untaken Nothing
      case outcome of
        Left failure -> throwIO failure
        Right (Left why) -> refuse context why
        Right (Right written) -> currentState context >>= \follower -> commitStep context follower written

-- | The next step that is due, written and committed in line.
stepInLine :: Context n -> Follower n -> IO ()
stepInLine context follower = mergeStep context follower >>= mapM_ (refuse context)

-- | A step refused: logged, and no step starts before the next fold.
refuse :: Context n -> String -> IO ()
refuse context why = writeIORef context.mergeRefused True >> context.logLine (mergeLater why)

-- | The sentence of a step of a merge of the seen set that was refused.
mergeLater :: String -> String
mergeLater why = "A merge of the seen set failed, and runs again at the next fold: " <> why
