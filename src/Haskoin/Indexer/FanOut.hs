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
-- The reads keep the rule of "Sediment.CacheFirst": the items run first
-- with their bytes in memory only. Once a read would wait for the drive,
-- the items left run many at a time, each on a thread of its own and
-- whatever the cores do, so that the drive has all their reads at once.
module Haskoin.Indexer.FanOut
  ( inParallel,
    onFreeCores,
  )
where

import Control.Concurrent.Async (replicateConcurrently_)
import Control.Exception (bracket)
import Control.Monad (unless, void, when)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Maybe (isNothing)
import Data.Vector qualified as V
import Data.Vector.Mutable qualified as MV
import Haskoin.Indexer.Cores (claimFree, release)
import Sediment.CacheFirst (fromDrive, fromMemory)
import Sediment.Parallel (inThread, newCounter, pooled, takeNext)

-- | A part for each item, in the order of the items, or the failure of
-- the first item that has one: see the head of the module. The first
-- argument is the most items at a time that wait for the drive. The part
-- of an item may run its own items several at once too. A single item
-- runs once, in the thread of the caller.
inParallel :: Int -> (a -> IO (Either e b)) -> [a] -> IO (Either e [b])
inParallel _ action [one] = fmap (: []) <$> action one
inParallel readsAtOnce action items = do
  results <- MV.new count
  let item rank = MV.write results rank =<< action (work V.! rank)
  waiting <- fromMemoryFirst count item
  unless (null waiting) $ void (fromDrive (pooled (min readsAtOnce (length waiting)) waiting item))
  sequence . V.toList <$> V.unsafeFreeze results
  where
    work = V.fromList items
    count = V.length work

-- | Runs the items of ranks 0 to the count, less 1, with their bytes in
-- memory only, and gives the ranks of the items that did not run, in
-- order. A thread stops at its first read that would wait for the drive,
-- and the others before their next item: when one read is cold, the next
-- ones mostly are too. At most 'inThread' items stay in the thread of the
-- caller: a thread would cost more than it gains.
--
-- Each thread runs its items in one attempt ('fromMemory'), which costs a
-- few hundred nanoseconds.
fromMemoryFirst :: Int -> (Int -> IO ()) -> IO [Int]
fromMemoryFirst count item = do
  next <- newCounter
  cold <- newIORef False
  stopped <- newIORef []
  let worker = do
        current <- newIORef 0
        let walk = do
              stop <- readIORef cold
              rank <- if stop then pure count else takeNext next
              when (rank < count) $ writeIORef current rank >> item rank >> walk
        done <- fromMemory walk
        when (isNothing done) $ do
          writeIORef cold True
          rank <- readIORef current
          atomicModifyIORef' stopped (\ranks -> (rank : ranks, ()))
  let onThreads threads = if threads == 1 then worker else replicateConcurrently_ threads worker
  if count > inThread then withFreeCores (count - 1) onThreads else worker
  -- The first rank that no thread took
  untaken <- takeNext next
  ranks <- readIORef stopped
  pure (sort ranks ++ [untaken .. count - 1])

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
