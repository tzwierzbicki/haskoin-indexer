{-# LANGUAGE MagicHash #-}
{-# LANGUAGE UnboxedTuples #-}

-- |
-- Module      : Haskoin.Indexer.Cores
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Which cores of the runtime work for a question, so that other work goes
-- to a core that has none.
--
-- == The problem
--
-- The program holds the thread of each connection on a core
-- (@connectionsInTurn@ of "Haskoin.Indexer.Run.Serve"), and GHC's runtime
-- never moves a held thread. With many clients, several heavy questions
-- came on the connections of one core and shared it, while other cores had
-- nothing to run: 64 clients that asked the transactions of a block kept
-- 1.8 of 4 cores busy. And a question that shares its many items among the
-- cores must know which are free ("Haskoin.Indexer.FanOut"). The runtime
-- does not tell which cores are at work.
--
-- == The design
--
-- A mark for each core, which one claim at a time holds. A claim is one
-- instruction of the processor and never waits: a core that is taken is
-- passed. The marks are those of the whole process, as the cores of the
-- runtime are. They are advice and not a lock: a thread without a claim
-- runs on any core as before, and a thread that the runtime may move
-- claims a core for the count alone, wherever it runs.
module Haskoin.Indexer.Cores
  ( ownCore,
    claim,
    claimFree,
    release,
  )
where

import Control.Concurrent (getNumCapabilities, myThreadId, threadCapability)
import GHC.Exts (Int (..), Int#, MutableByteArray#, RealWorld, atomicWriteIntArray#, casIntArray#, isTrue#, newByteArray#, setByteArray#, (*#), (==#))
import GHC.IO (IO (..))
import System.IO.Unsafe (unsafePerformIO)

-- | The core that the calling thread runs on. The runtime may move the
-- thread after, unless it is held.
ownCore :: IO Int
ownCore = fst <$> (threadCapability =<< myThreadId)

-- | Claims a core: 'False' when another claim holds it. Whoever claimed
-- it gives it back with 'release'.
claim :: Int -> IO Bool
claim core
  | core >= mostCores = pure False
  | otherwise = IO $ \s -> case casIntArray# bytes (place core) 0# 1# s of
      (# s1, before #) -> (# s1, isTrue# (before ==# 0#) #)
  where
    !(Marks bytes) = marks

-- | Claims at most so many of the cores that no claim holds.
claimFree :: Int -> IO [Int]
claimFree most = go most 0 =<< getNumCapabilities
  where
    go left core cores
      | left <= 0 || core >= cores = pure []
      | otherwise =
          claim core >>= \case
            True -> (core :) <$> go (left - 1) (core + 1) cores
            False -> go left (core + 1) cores

-- | Gives back a core that 'claim' or 'claimFree' gave.
release :: Int -> IO ()
release core = IO $ \s -> case atomicWriteIntArray# bytes (place core) 0# s of
  s1 -> (# s1, () #)
  where
    !(Marks bytes) = marks

-- | The marks of the cores: 0 for a core that no claim holds, 1 for the
-- others. Each has a cache line of its own ('place').
data Marks = Marks (MutableByteArray# RealWorld)

marks :: Marks
marks = unsafePerformIO . IO $ \s -> case newByteArray# size s of
  (# s1, bytes #) -> case setByteArray# bytes 0# size 0# s1 of
    s2 -> (# s2, Marks bytes #)
  where
    !(I# size) = 64 * mostCores
{-# NOINLINE marks #-}

-- | Where the mark of a core is, counted in numbers of 8 bytes: 64 bytes,
-- a cache line, after the one before.
place :: Int -> Int#
place (I# core) = core *# 8#

-- | The most cores of GHC's runtime. A core past them is never claimed.
mostCores :: Int
mostCores = 256
