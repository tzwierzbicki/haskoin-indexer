{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.FanOut
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The items of a question on the cores that have nothing to do.
--
-- == The problem
--
-- A question about 100 addresses or transactions ends sooner when several
-- cores share its items. @inParallel@ of "Sediment.Parallel" starts a
-- thread for each core of the runtime as soon as a question has more than
-- 8 items, whatever the cores do. When they work for other questions, the
-- threads gain nothing and cost 25 to 45 µs of processor time a question:
-- as much as the whole list of the 100 latest blocks. Each item that has
-- many reads of its own starts as many threads again.
--
-- == The design
--
-- A question with more than 8 items claims the cores that no question
-- works on ("Haskoin.Indexer.Cores"), and shares its items between a
-- thread for each of them and one for its own core, which the gate has
-- claimed ("Haskoin.Indexer.Web.Gate"). When no core is free it runs its
-- items itself and starts no thread. So one client gets all the cores as
-- before, and of many clients each keeps to its own.
--
-- The claim of a core only counts the threads: they are not held on the
-- core that was claimed, and the runtime places them.
--
-- Three other ways were measured and rejected:
--
-- * To hold each thread on the core that was claimed. It stood in the way
--   of the next question of a connection of that core: 4 clients got 5 to
--   10 % fewer answers of the sync, of the balances of 100 addresses and
--   of the pages of 200,000 unspent outputs.
-- * To start alone, and to share the items only when a clock says that
--   those left would take 100 µs or more: 1 client got 25 % fewer answers
--   about the latest blocks.
-- * To run items in the thread of the question too, and to look again for
--   free cores while many items are left: 1 client got 5 to 8 % fewer
--   answers of 100 full transactions.
--
-- == The reads that wait for the drive
--
-- An item whose bytes are not in memory ends at its first such read, which
-- it names ("Haskoin.Indexer.Cold"), and its thread goes on with the next
-- items. The thread then waits for what they all miss in one call, so that
-- the drive has all these reads at once, and runs them again, until none
-- misses anything. The first reads of an item are made again at each round,
-- from memory: 100 transactions with nothing in memory take 5 rounds.
--
-- Such items inside an item of another question wait for nothing: they end
-- the item around them with all that they miss, and it runs again with the
-- others of its question. So the reads of all the levels are on the drive
-- together, with no thread more than there are free cores.
--
-- Where the system cannot say what is in memory, an item ends without a
-- word on its read ("Sediment.CacheFirst"). The items left then run many at
-- a time, each on a thread of its own whose reads wait. Until 2026-12-24 all
-- cold reads were made so.
module Haskoin.Indexer.FanOut
  ( inParallel,
    oneByOne,
    onFreeCores,
  )
where

import Control.Concurrent.Async (replicateConcurrently_)
import Control.Exception (bracket, throwIO, try)
import Control.Monad (unless, void, when)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (partition, sort)
import Data.Maybe (isNothing)
import Data.Vector qualified as V
import Data.Vector.Mutable qualified as MV
import Haskoin.Indexer.Cold (ColdRead, ColdReads (..), mostRounds, readTogether)
import Haskoin.Indexer.Cores (claimFree, release)
import Sediment.CacheFirst (fromDrive, fromMemory, inMemoryOnly)
import Sediment.Parallel (inThread, newCounter, pooled, takeNext)

-- | A part for each item, in the order of the items, or the failure of
-- the first item that has one: see the head of the module. The first
-- argument is the most items at a time that wait for the drive on threads
-- of their own. The part of an item may run its own items several at once
-- too. A single item runs once, in the thread of the caller.
inParallel :: Int -> (a -> IO (Either e b)) -> [a] -> IO (Either e [b])
inParallel = fanOut (\count -> if count > inThread then withFreeCores (count - 1) else ($ 1))

-- | 'inParallel' for items of a few hundred nanoseconds, which gain nothing
-- from another core: all of them in the thread of the caller, but for those
-- that wait for the drive on threads of their own.
oneByOne :: Int -> (a -> IO (Either e b)) -> [a] -> IO (Either e [b])
oneByOne = fanOut (const ($ 1))

-- | The items on as many threads as the first argument gives for their
-- count.
fanOut :: (Int -> (Int -> IO ()) -> IO ()) -> Int -> (a -> IO (Either e b)) -> [a] -> IO (Either e [b])
fanOut _ _ action [one] = fmap (: []) <$> action one
fanOut threadsFor readsAtOnce action items = do
  results <- MV.new count
  let item rank = MV.write results rank =<< action (work V.! rank)
  waiting <- fromMemoryFirst (threadsFor count) count item
  unless (null waiting) $ void (fromDrive (pooled (min readsAtOnce (length waiting)) waiting item))
  sequence . V.toList <$> V.unsafeFreeze results
  where
    work = V.fromList items
    count = V.length work

-- | An item by its rank, and how many times it ran before.
data Try = Try {rank :: !Int, before :: !Int}

-- | The state of a round of a thread: the item that runs, those of the round
-- before that did not run again yet, and those that missed bytes.
data Round = Round {running :: !(IORef Try), again :: !(IORef [Try]), missed :: !(IORef Missed)}

-- | The count of the reads that items missed, and these items, newest first.
data Missed = Missed !Int [(Try, [ColdRead])]

-- | Runs the items of ranks 0 to the count, less 1, with their bytes in
-- memory only, round after round, and gives the ranks of the items left to
-- threads that wait, in order: when the system does not say what is in
-- memory, those that did not run, and else those that ran 'mostRounds'
-- times. In an attempt of the caller, ends it after one round with the
-- reads that the items miss.
--
-- Each thread runs the items of a round in one attempt ('fromMemory'),
-- which costs a few hundred nanoseconds.
fromMemoryFirst :: ((Int -> IO ()) -> IO ()) -> Int -> (Int -> IO ()) -> IO [Int]
fromMemoryFirst onThreads count item = do
  next <- newCounter
  noAnswer <- newIORef False
  left <- newIORef []
  cold <- newIORef []
  inside <- inMemoryOnly
  let -- Items that ran before, then new ones until so many reads are missing
      rounds again = do
        run <- Round <$> newIORef (Try 0 0) <*> newIORef again <*> newIORef (Missed 0 [])
        fromMemory (walks run) >>= after run
      -- An item that misses bytes ends the walk, which goes on with the next
      -- one: items with their bytes in memory share one 'try'
      walks run =
        try (walk run) >>= \case
          Right () -> pure ()
          Left (ColdReads reads') -> do
            one <- readIORef run.running
            modifyIORef' run.missed (\(Missed count' those) -> Missed (count' + length reads') ((one {before = one.before + 1}, reads') : those))
            walks run
      walk run =
        readIORef run.again >>= \case
          one : more -> writeIORef run.again more >> start run one
          [] -> do
            stop <- readIORef noAnswer
            Missed reads' _ <- readIORef run.missed
            rank <- if stop || reads' >= readsARound then pure count else takeNext next
            when (rank < count) $ start run (Try rank 0)
      start run one = writeIORef run.running one >> item one.rank >> walk run
      after run done = do
        Missed _ missed <- readIORef run.missed
        let (tries, reads') = concat <$> unzip (reverse missed)
        if isNothing done
          then do
            writeIORef noAnswer True
            one <- readIORef run.running
            more <- readIORef run.again
            add left (one : more <> tries)
          else unless (null tries) $
            if inside
              then add cold reads'
              else do
                readTogether reads'
                let (spent, again) = partition (\one -> one.before >= mostRounds) tries
                add left spent
                rounds again
      -- Neither inlined nor given the fields of the round, so that each keeps
      -- two or three words of the stack while an item runs. A thread starts
      -- with 1 KiB of stack, and an item that needs more makes it take 32 KiB:
      -- the unspent outputs of 100 addresses then took 5 % more processor time
      {-# OPAQUE walks #-}
      {-# OPAQUE walk #-}
      {-# OPAQUE start #-}
      {-# OPAQUE after #-}
  onThreads (\threads -> if threads == 1 then rounds [] else replicateConcurrently_ threads (rounds []))
  missing <- readIORef cold
  unless (null missing) $ throwIO (ColdReads missing)
  -- The first rank that no thread took
  untaken <- takeNext next
  tries <- readIORef left
  pure (sort (map (.rank) tries) ++ [untaken .. count - 1])
  where
    add :: IORef [b] -> [b] -> IO ()
    add to more = atomicModifyIORef' to (\those -> (more <> those, ()))

-- | How many reads a thread collects before it waits for them: enough for a
-- drive of flash to give its most reads a second, and few enough to keep
-- what they bring in the memory of a small machine.
readsARound :: Int
readsARound = 128

-- | What an action gives for each of a few large parts of a question, in
-- their order: on the free cores and the one of the caller, as above, or
-- one after the other in the thread of the caller when none is free. For
-- parts that never wait for the drive, each of 100 µs of work or more.
onFreeCores :: [a] -> (a -> IO b) -> IO [b]
onFreeCores parts action = withFreeCores (length parts - 1) (\threads -> pooled threads parts action)

-- | Claims the cores that are free, at most so many, while an action runs,
-- which gets the count of the threads to start: one for each of them, and
-- one for the core of the caller. For 1, the caller does the work itself.
withFreeCores :: Int -> (Int -> IO a) -> IO a
withFreeCores most action = bracket (claimFree most) (mapM_ release) (action . (+ 1) . length)
