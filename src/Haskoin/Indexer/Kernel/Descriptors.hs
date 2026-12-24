{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Kernel.Descriptors
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A file of the index opened several times, so that the cores that read it
-- at once do not wait for each other.
--
-- == The problem
--
-- Each read of a program with threads counts a use of its open file in the
-- system, and takes it back after. The count is one number in memory for
-- all the cores that read through one descriptor, and it moves from core to
-- core at each read. A read of 32 bytes that are in memory took 320 ns on
-- one core, and 450 ns on each of 4 cores at once; with the file opened for
-- each core, 320 ns on each. A page of an address reads up to a thousand
-- ids so.
--
-- == The design
--
-- A file is opened once more for each core of the runtime, up to 8 times in
-- all, and a read takes the descriptor of the core that runs its thread
-- ('descriptor'). A copy made with @dup@ would share the count: the file is
-- opened again by its descriptor in @\/proc@, which is the same file even
-- when its name now leads to another. Where that fails, on a system without
-- @\/proc@ or with no descriptor left, the cores share what is open.
--
-- This is for the reads that take no more than their call of the system,
-- those of the kernels: around the others, the count does not show.
module Haskoin.Indexer.Kernel.Descriptors
  ( Descriptors,
    openAgain,
    descriptor,
    descriptorOf,
    countOf,
    rankAmong,
    closeAgain,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (IOException, try)
import Data.Vector.Storable qualified as VS
import Haskoin.Indexer.Cores (ownCore)
import System.Posix.IO (OpenFileFlags (..), OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd)

-- | The descriptors of one file, that of its owner first.
newtype Descriptors = Descriptors (VS.Vector Fd)

-- | The file of a descriptor, opened again for the other cores. The
-- descriptor stays the one of the caller, who closes it after 'closeAgain'.
openAgain :: Fd -> IO Descriptors
openAgain first = do
  cores <- getNumCapabilities
  Descriptors . VS.fromList . (first :) <$> copies (min mostDescriptors cores - 1)
  where
    copies :: Int -> IO [Fd]
    copies left
      | left <= 0 = pure []
      | otherwise =
          try @IOException (openFd ("/proc/self/fd/" <> show first) ReadOnly defaultFileFlags {cloexec = True}) >>= \case
            Left _ -> pure []
            Right copy -> (copy :) <$> copies (left - 1)

-- | The most descriptors of a file: the cores past them share. A server
-- needs its descriptors for its clients.
mostDescriptors :: Int
mostDescriptors = 8

-- | The descriptor for a read of the thread that asks.
descriptor :: Descriptors -> IO Fd
descriptor (Descriptors every) = VS.unsafeIndex every <$> rankAmong (VS.length every)

-- | The descriptor at a rank, for a kernel that takes those of several files
-- at once: the ranks past the last one start again.
descriptorOf :: Int -> Descriptors -> Fd
descriptorOf rank (Descriptors every) = VS.unsafeIndex every (rank `rem` VS.length every)

-- | How many descriptors the file has, one at least.
countOf :: Descriptors -> Int
countOf (Descriptors every) = VS.length every

-- | The rank, among so many, of what the core of the calling thread takes.
rankAmong :: Int -> IO Int
rankAmong = \case
  1 -> pure 0
  count -> (`rem` count) <$> ownCore

-- | Closes what 'openAgain' opened.
closeAgain :: Descriptors -> IO ()
closeAgain (Descriptors every) = VS.mapM_ closeFd (VS.drop 1 every)
