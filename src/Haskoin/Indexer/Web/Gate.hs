{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Web.Gate
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The turns of the questions that the server answers at once.
--
-- == The problem
--
-- Many clients may ask at once, and some questions cost seconds of
-- reads. The server admits at most 'atOnce' questions, and refuses one
-- that finds no room within 'wait' with 429, as haskoin-store does
-- (decision 8 of @docs\/design\/decisions.md@). But 100 questions that run at once
-- on 4 cores cost more each than the same questions one after the other:
-- their threads and their reads are handed between the cores, and the
-- collector copies the data of all of them.
--
-- == The design
--
-- Two bounds:
--
-- * __Admitted.__ At most 'atOnce' questions are in the gate. A question
--   that finds it full waits at the door for room, up to 'wait', and is
--   refused after. Only such a question starts a timer: a timer is a
--   change of the one queue of timers of GHC's runtime, which every core
--   shares. One for each question made the questions queue on it, and
--   cost 40 % of the balances of one address a second past 4 clients on
--   4 cores.
-- * __Running.__ Of the admitted questions, a 'Light' one runs at once.
--   The others run in turns, one a core ('turnsOn'): a 'Heavy' one takes
--   one turn, and a 'Huge' one two. Those that find too few turns free
--   wait for them, with no timer: the wait of an admitted question is
--   bounded by the questions before it.
--
-- A heavy question is one about many items ('weightOf'): many
-- transactions, many addresses, a large page. Its reads and its answer
-- cost milliseconds, and many of them at once cost more each: 100 full
-- transactions took 8.75 ms of processor time an answer with 16 clients
-- on 4 cores and no bound, and 7.70 ms with 4 at once. A light question
-- costs tens of microseconds, and a turn would cost it more than that: a
-- question that waits is woken by another thread. With a turn for every
-- question, the balances of one address fell from 150,000 answers a
-- second to 44,700 with 16 clients.
--
-- A huge question asks more than 'hugeAbove' items, as a page of all the
-- transactions of a busy address: 23 MB of answer for 200,000 of them,
-- against 0.6 MB for a page of 5,000. More than half the cores of such
-- questions at once starved the light questions. Two turns each keep
-- them to half the cores, and leave the turns of a core to heavy ones
-- when fewer huge ones run.
--
-- Both queues serve the questions in the order in which they came: a
-- heavy question waits behind a huge one that waits for its second
-- turn. Each question that waits stands at a place of its own, which
-- only the question that gives it room or a turn changes: a question
-- that leaves wakes the next one alone. A wait on one value of the gate wakes every
-- question that waits at each change of the gate: the sync of a wallet
-- with 64 clients gave 1,589 answers a second so, against 1,902.
--
-- A question keeps its turn until its action ends, and gives it back
-- when the action throws, or when it is stopped while it waits.
--
-- == The threads
--
-- The program holds the thread of each connection on a core
-- (@connectionsInTurn@ of the program), so that one client that asks one
-- small question at a time keeps its core awake. GHC's runtime hands a
-- thread that waits behind another on a busy core to a core that has
-- nothing to run, but never a held thread. So the thread of the
-- connection is not always the right one to run the question:
--
-- * A __light__ question runs on the thread of its connection. A thread of
--   its own would cost it more than it takes. It marks its core as taken
--   while it runs, so that no question about many items shares its items
--   with that core ("Haskoin.Indexer.FanOut").
-- * A __heavy__ question takes a core that no other heavy one works on
--   ("Haskoin.Indexer.Cores"). It runs on the thread of its connection
--   when the core of that thread is free, as with a few clients: a
--   thread of its own cost the balances of 100 addresses 2.5 % of their
--   answers a second with 4 clients. Otherwise it runs on a thread of its
--   own, held on a free core. With many clients, several heavy questions
--   shared one core before while others had nothing to run: the
--   transactions of a block for 64 clients kept 1.8 of 4 cores busy.
-- * A __huge__ question runs on a thread of its own that no core holds.
--   On the thread of its connection, a page of 200,000 items made a light
--   question of the same core wait until its slice ended. Now the runtime
--   hands the page to a core that has nothing to run, and the light
--   question takes its own core (@docs\/design\/http.md@, \"A huge
--   question on a thread of its own\").
--
-- A heavy question that waits for its turn is started by the question that
-- gives it the turn, on the core which that one leaves, and not by the
-- thread that asked it: that thread is held on its core, may wait there
-- behind another question until a slice ends, and the core that came free
-- did nothing meanwhile (@docs\/design\/http.md@, \"A core for each heavy
-- question\").
--
-- The thread that asked a huge question starts it itself, on purpose. It
-- waits on its core behind the threads that send the answers made before,
-- so that pages of many megabytes are made only as fast as they leave.
-- Started by the question before it, a page was made while earlier ones
-- still waited to be sent: 256 clients that asked pages of 200,000 items
-- took 1.3 to 3.3 GB so, in place of 0.3 to 0.6, for a quarter fewer pages
-- (@docs\/design\/http.md@, \"A huge page starts behind those that leave\").
--
-- When the thread of the connection is stopped, as Warp stops it at its
-- time limit or when the server stops, the thread of the question is
-- stopped too, and the gate gives its turns back only once that thread
-- ended: a stopped question never runs beside the one that took its
-- turns.
module Haskoin.Indexer.Web.Gate
  ( Gate,
    Weight (..),
    weightOf,
    hugeAbove,
    newGate,
    turnsOn,
    inTurn,
    countsOf,
  )
where

import Control.Concurrent (newEmptyMVar, putMVar, readMVar)
import Control.Concurrent.Async (Async)
import Control.Concurrent.Async qualified as Async
import Control.Concurrent.STM (STM, TVar, atomically, check, newTVar, newTVarIO, orElse, readTVar, readTVarIO, registerDelay, writeTVar)
import Control.Exception (bracket, finally, mask, onException)
import Control.Monad (when)
import Data.Foldable (toList)
import Data.Maybe (listToMaybe)
import Data.Sequence (Seq, ViewL (..), viewl, (|>))
import Data.Sequence qualified as Seq
import Data.Word (Word64)
import Haskoin.Indexer.Answers (TxList (..))
import Haskoin.Indexer.Cores (claim, claimFree, ownCore, release)
import Haskoin.Indexer.Web.Limits (WebLimits (..))
import Haskoin.Indexer.Web.Routes (Paging (..), Question (..))

-- | The turns of the questions: see the head of the module.
data Gate = Gate
  { -- | the turns to run: a heavy question takes one, a huge one two
    runs :: !Int,
    turns :: !(TVar Turns)
  }

-- | What a question costs, as far as its request tells: see the head of
-- the module.
data Weight
  = -- | about one item: it runs as soon as it is admitted
    Light
  | -- | about many items: it runs in a turn
    Heavy
  | -- | about more than 'hugeAbove' items: it runs in two turns
    Huge
  deriving (Eq, Ord, Show)

-- | The weight of a question. A list is light when it names one item,
-- and a page of one address when it holds at most 100 items, the
-- default of a list; a page of a limit of 0, which is no limit (a server
-- whose bounds set no most items keeps it), is huge. The unspent outputs
-- of several addresses weigh by their count, not by their page: a wallet
-- asks them with a limit of 0, and its addresses hold few outputs. Those
-- of 100 addresses in two turns each gave 3 % fewer answers a second
-- than 37b9d66 with 4 clients on 4 cores (2026-12-05).
weightOf :: Question n -> Weight
weightOf = \case
  BestBlock CoinbaseOnly -> Light
  BlocksAtHeights CoinbaseOnly heights -> named heights
  BlocksAtHeights _ heights -> max Heavy (named heights)
  Transactions txids -> named txids
  RawTransactions txids -> named txids
  Balances addresses -> named addresses
  AddressTxs _ paging -> paged paging
  Unspents [_] paging -> paged paging
  Unspents addresses _ -> named addresses
  Publish _ -> Light
  Health -> Light
  _ -> Heavy
  where
    named = \case
      [_] -> Light
      items -> if fromIntegral (length items) > hugeAbove then Huge else Heavy
    paged paging
      | paging.limit == 0 || items > hugeAbove = Huge
      | items > 100 = Heavy
      | otherwise = Light
      where
        -- in 64 bits: both are 32 bits, and their sum may not fit
        items = fromIntegral paging.limit + fromIntegral paging.offset

-- | The most items of a question that is not huge. On 4 cores, beside
-- 8 clients that asked pages of 200,000 transactions, 3 or 4 of those
-- pages at once starved the light questions (6,200 to 11,200 answered a
-- second of 12,666 asked), and 2 at once let them all through. Pages of
-- 5,000 transactions, and 100 full transactions, 4 at once let them all
-- through (2026-12-05).
hugeAbove :: Word64
hugeAbove = 5000

-- | The turns that a question of a weight takes to run in a gate of so
-- many turns.
turnsOf :: Int -> Weight -> Int
turnsOf runs = \case
  Light -> 0
  Heavy -> 1
  Huge -> min runs 2

-- | Who is in the gate and at its door: the count of the questions
-- admitted, those that run and those that wait to run; the turns that
-- those that run take; the heavy and huge questions that wait to run,
-- the first first; and the questions that wait for room, the first
-- first.
data Turns = Turns !Int !Int !(Seq Waiting) !(Seq Waiting)

-- | A question that could not run at once.
data Waiting = Waiting
  { weight :: !Weight,
    place :: !(TVar Place),
    -- | starts a heavy question, once it has its turn, on a thread of its
    -- own: whoever gives it the turn runs it. Nothing for a light or huge
    -- question, which its asker starts.
    start :: IO ()
  }

-- | Where a question that could not run at once stands.
data Place
  = -- | at the door: it waits for room, up to the wait of the bounds
    Outside
  | -- | admitted, and heavy or huge: it waits for its turns to run
    Queued
  | -- | it runs
    Called
  | -- | stopped, or refused after its wait: the queues pass it
    Gone
  deriving (Eq)

-- | A gate with every turn free, of so many turns to run (at least one).
newGate :: Int -> IO Gate
newGate runs = Gate (max 1 runs) <$> newTVarIO (Turns 0 0 Seq.empty Seq.empty)

-- | The turns to run on so many cores of the runtime: one a core. On 4
-- cores, the sync of a wallet with 64 clients gave 1,919 answers a
-- second with 4 heavy questions at once, 1,901 with 3, 1,852 with 2,
-- 1,862 with 8, and 1,660 with no bound; the balances of 100 addresses
-- with 4 clients 8 % fewer with 2 than 37b9d66, which ran them all at
-- once (2026-12-04 and 2026-12-05).
turnsOn :: Int -> Int
turnsOn cores = cores

-- | Runs an action of a weight in a gate, or gives 'Nothing' when the
-- gate had no room for it within the wait of the bounds: see the head of
-- the module.
inTurn :: WebLimits -> Gate -> Weight -> IO a -> IO (Maybe a)
inTurn limits gate = \case
  Light -> startedByAsker limits gate Light . onOwnCore
  Heavy -> startedByGiver limits gate
  Huge -> startedByAsker limits gate Huge . apart

-- | Runs a light or huge question: its asker waits for its turns, and
-- then runs the action.
startedByAsker :: WebLimits -> Gate -> Weight -> IO a -> IO (Maybe a)
startedByAsker limits gate weight action = mask $ \restore -> do
  entry <- atomically (enter limits gate weight (pure ()))
  let turns place = do
        room <- waitAtDoor limits place
        when room (atomically (readTVar place >>= check . (== Called)))
        pure room
  admitted <- maybe (pure True) (\place -> turns place `onException` leaving (giveUp limits gate weight place)) entry
  if admitted
    then Just <$> restore action `finally` leaving (leave limits gate weight)
    else pure Nothing

-- | Runs the action of a light question where its asker is. The core
-- counts as taken, but the question runs there whoever has it.
onOwnCore :: IO a -> IO a
onOwnCore action = mask $ \restore -> do
  own <- ownCore
  mine <- claim own
  restore action `finally` when mine (release own)

-- | Runs the action of a huge question on a thread of its own that no core
-- holds, and waits for it. It claims a core for the count. A stop of the
-- asker stops the action and waits until it ended, so that its turns are
-- free only once it ran out.
apart :: IO a -> IO a
apart action = Async.withAsync (bracket (claimFree 1) (mapM_ release) (const action)) Async.wait

-- | Runs a heavy question, which the question that gives it its turn
-- starts when it had to wait.
startedByGiver :: WebLimits -> Gate -> IO a -> IO (Maybe a)
startedByGiver limits gate action = mask $ \restore -> do
  -- The thread of the question, once it is started: by this thread, or by
  -- the question that gives it its turn
  started <- newEmptyMVar
  let start = putMVar started =<< onFreeCore action (leaving (leave limits gate Heavy))
      answer = readMVar started >>= \running -> restore (Async.wait running) `onException` Async.uninterruptibleCancel running
  atomically (enter limits gate Heavy start) >>= \case
    Nothing -> do
      own <- ownCore
      mine <- claim own
      Just
        <$> if mine
          then restore action `finally` (release own >> leaving (leave limits gate Heavy))
          else start >> answer
    Just place -> do
      let stopped = do
            leaving (giveUp limits gate Heavy place)
            now <- readTVarIO place
            when (now == Called) (readMVar started >>= Async.uninterruptibleCancel)
      (waitAtDoor limits place >>= \room -> if room then Just <$> answer else pure Nothing) `onException` stopped

-- | Starts the action of a heavy question on a thread of its own, which
-- runs a last action when it ends, however it ends. The thread is held on
-- a core that no other heavy question works on, the core of the caller
-- first. See the head of the module.
onFreeCore :: IO a -> IO () -> IO (Async a)
onFreeCore action after = do
  own <- ownCore
  mine <- claim own
  core <- if mine then pure (Just own) else listToMaybe <$> claimFree 1
  let start = case core of
        Just free -> Async.asyncOnWithUnmask free
        Nothing -> Async.asyncWithUnmask
  start (\unmask -> unmask action `finally` (mapM_ release core >> after))

-- | Admits a question that runs at once ('Nothing'), or gives its place
-- in a queue, given what starts it later. A heavy or huge question runs
-- at once only when none waits before it to run: a huge one may wait for
-- a second turn.
enter :: WebLimits -> Gate -> Weight -> IO () -> STM (Maybe (TVar Place))
enter limits gate weight start = do
  Turns admitted running waiting door <- readTVar gate.turns
  if
    | admitted >= limits.atOnce -> do
        place <- newTVar Outside
        writeTVar gate.turns (Turns admitted running waiting (door |> Waiting {weight, place, start}))
        pure (Just place)
    | weight == Light -> do
        writeTVar gate.turns (Turns (admitted + 1) running waiting door)
        pure Nothing
    | otherwise ->
        firstAt Queued waiting >>= \case
          Nothing | running + turnsOf gate.runs weight <= gate.runs -> do
            writeTVar gate.turns (Turns (admitted + 1) (running + turnsOf gate.runs weight) waiting door)
            pure Nothing
          _ -> do
            place <- newTVar Queued
            writeTVar gate.turns (Turns (admitted + 1) running (waiting |> Waiting {weight, place, start}) door)
            pure (Just place)

-- | Waits at a place for room, up to the wait of the bounds. 'False'
-- when none came. Only a question at the door starts a timer.
waitAtDoor :: WebLimits -> TVar Place -> IO Bool
waitAtDoor limits place =
  readTVarIO place >>= \case
    Outside -> do
      late <- registerDelay limits.wait
      atomically $
        (readTVar place >>= check . (/= Outside) >> pure True)
          `orElse` (readTVar late >>= check >> writeTVar place Gone >> pure False)
    _ -> pure True

-- | Makes a change of the gate that may give turns to questions that
-- wait, and starts those. The caller runs it masked, so that a question
-- that has its turns always starts.
leaving :: STM [IO ()] -> IO ()
leaving change = sequence_ =<< atomically change

-- | Takes a question of a weight that ran out of the gate, and gives
-- what starts the questions that have its turns now.
leave :: WebLimits -> Gate -> Weight -> STM [IO ()]
leave limits gate weight = do
  Turns admitted running waiting door <- readTVar gate.turns
  settle limits gate (Turns (admitted - 1) (running - turnsOf gate.runs weight) waiting door)

-- | Takes out of the gate a question that was stopped while it waited. A
-- heavy one that has its turn runs, or will: its own thread takes it out.
giveUp :: WebLimits -> Gate -> Weight -> TVar Place -> STM [IO ()]
giveUp limits gate weight place =
  readTVar place >>= \case
    Called | weight == Heavy -> pure []
    Called -> leave limits gate weight
    Queued -> do
      writeTVar place Gone
      Turns admitted running waiting door <- readTVar gate.turns
      settle limits gate (Turns (admitted - 1) running waiting door)
    _ -> [] <$ writeTVar place Gone

-- | Gives the free turns to run to the first questions that wait for
-- them, as long as the first has turns enough, then the free room to
-- the first questions at the door, keeps the turns, and gives what
-- starts the questions that got theirs, the first first.
settle :: WebLimits -> Gate -> Turns -> STM [IO ()]
settle limits gate = run []
  where
    run starts turns@(Turns admitted running waiting door) =
      firstAt Queued waiting >>= \case
        Just (first, rest)
          | running + turnsOf gate.runs first.weight <= gate.runs ->
              writeTVar first.place Called >> run (first.start : starts) (Turns admitted (running + turnsOf gate.runs first.weight) rest door)
          | otherwise -> room starts turns
        Nothing -> room starts (Turns admitted running Seq.empty door)
    room starts turns@(Turns admitted running waiting door)
      | admitted < limits.atOnce =
          firstAt Outside door >>= \case
            Just (first, rest)
              | first.weight == Light -> writeTVar first.place Called >> room starts (Turns (admitted + 1) running waiting rest)
              | otherwise -> writeTVar first.place Queued >> run starts (Turns (admitted + 1) running (waiting |> first) rest)
            Nothing -> reverse starts <$ writeTVar gate.turns (Turns admitted running waiting Seq.empty)
      | otherwise = reverse starts <$ writeTVar gate.turns turns

-- | The first question of a queue whose place still stands where the
-- queue keeps it, and the queue after it, without the questions before it
-- that left.
firstAt :: Place -> Seq Waiting -> STM (Maybe (Waiting, Seq Waiting))
firstAt kept queue = case viewl queue of
  EmptyL -> pure Nothing
  item :< rest ->
    readTVar item.place >>= \case
      now | now == kept -> pure (Just (item, rest))
      _ -> firstAt kept rest

-- | The count of the questions in a gate, of the turns that those of them
-- that run take, and of the questions that wait for room at its door.
countsOf :: Gate -> IO (Int, Int, Int)
countsOf gate = atomically $ do
  Turns admitted running _ door <- readTVar gate.turns
  outside <- length . filter (== Outside) <$> mapM (\waiting -> readTVar waiting.place) (toList door)
  pure (admitted, running, outside)
