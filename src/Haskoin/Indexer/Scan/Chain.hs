{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Scan.Chain
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The scan of every block of the main chain, one block file at a time,
-- several files at once: the input and output of the scan.
--
-- == One file
--
-- 'scanFile' reads the part of a block file that holds the blocks of the
-- chain into one buffer of the C heap, takes the mask off in place, scans
-- every block of the chain in the file in one call of the kernel, checks
-- each against the map of the chain, and reduces the result to
-- t'Totals'. The buffer and the records of the kernel are freed as soon
-- as the totals are evaluated, and the totals keep nothing of them.
--
-- The buffer is memory of the C heap, and not of the garbage collector,
-- for two reasons. The kernel is called with @safe@ calls, during which
-- the collector runs and moves what is not pinned. And a block file is up
-- to 134 MB: memory of the collector that was alive during a collection
-- is freed only by a major collection, which a program that holds the map
-- of the chain runs seldom, so the buffers of many files can add up.
--
-- == Several files at once
--
-- 'scanChain' runs a count of workers, which the caller chooses: see
-- 'Haskoin.Indexer.Scan.Plan.workerCount' for a count from the machine.
-- Each worker takes the next file of the list, so that a slow file does
-- not hold the others. The totals of the files combine in any order, and
-- give the same result whatever the count of workers.
--
-- == What is not here
--
-- The plan, the check of a block and the totals are pure, in
-- "Haskoin.Indexer.Scan.Plan" and "Haskoin.Indexer.Scan.Totals". Nothing
-- here prints: a caller that shows progress gets each file as it is done.
-- An 'IOError', such as a file that cannot be opened, stops the scan. A
-- block that fails does not: it is in 'failed' of the t'Totals'.
module Haskoin.Indexer.Scan.Chain
  ( FileScan (..),
    Cost (..),
    scanFile,
    scanChain,
  )
where

import Control.Concurrent.Async (replicateConcurrently)
import Control.Concurrent.MVar (newMVar, withMVar)
import Control.DeepSeq (force)
import Control.Exception (bracket, evaluate)
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.IORef (atomicModifyIORef', newIORef)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Ptr (castPtr)
import GHC.Clock (getMonotonicTime)
import Haskoin.Indexer.Kernel.Scan (unmaskInPlace, withBlockScans)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder (..), Kind (..), fileName)
import Haskoin.Indexer.Scan.Plan
import Haskoin.Indexer.Scan.Totals
import System.FilePath ((</>))
import System.IO (BufferMode (NoBuffering), IOMode (ReadMode), hFileSize, hGetBuf, hSetBuffering, withBinaryFile)

-- | The scan of one or more block files: what they hold, and what the
-- scan cost.
data FileScan = FileScan
  { totals :: !Totals,
    cost :: !Cost
  }
  deriving (Show)

-- | The scans of two sets of files.
instance Semigroup FileScan where
  a <> b = FileScan (a.totals <> b.totals) (a.cost <> b.cost)

-- | The scan of no file.
instance Monoid FileScan where
  mempty = FileScan mempty mempty

-- | What the scan of files cost. The times are in seconds, summed over
-- the files: with several workers, their sum is above the time that the
-- scan took.
data Cost = Cost
  { -- | the bytes read from the files
    bytesRead :: !Int,
    -- | the time of the reads from the disk
    reading :: !Double,
    -- | the time of the unmasking
    unmasking :: !Double,
    -- | the time of the scans by the kernel, with the check of each block
    -- and the totals
    scanning :: !Double
  }
  deriving (Show)

-- | The costs of two sets of files.
instance Semigroup Cost where
  a <> b = Cost (a.bytesRead + b.bytesRead) (a.reading + b.reading) (a.unmasking + b.unmasking) (a.scanning + b.scanning)

-- | The cost of no file.
instance Monoid Cost where
  mempty = Cost 0 0 0 0

-- | Scans the blocks of the chain in one block file. See the head of the
-- module.
--
-- A file that is now shorter than the places of its blocks is read up to
-- its end, and the blocks that pass that end are refused by the kernel:
-- 'Haskoin.Indexer.Kernel.Scan.OutsideBuffer'.
scanFile :: BlocksFolder -> FileBlocks -> IO FileScan
scanFile folder blocks =
  withBinaryFile (folder.path </> fileName BlockFile blocks.file) ReadMode $ \handle -> do
    -- One read of the whole part: a buffer of the handle would only be
    -- one more copy
    hSetBuffering handle NoBuffering
    size <- min (recordsEnd blocks) . fromIntegral <$> hFileSize handle
    bracket (mallocBytes size) free $ \buffer -> do
      (got, reading) <- timed (hGetBuf handle buffer size)
      ((), unmasking) <- timed (unmaskInPlace folder.key 0 buffer got)
      -- No copy: the bytes stay in the buffer, which outlives the scan
      bytes <- unsafePackCStringLen (castPtr buffer, got)
      (totals, scanning) <-
        timed . withBlockScans bytes (map blockPlace (fileBlocks blocks)) $
          evaluate . force . fileTotals (fileBlocks blocks)
      pure (FileScan totals (Cost got reading unmasking scanning))

-- | Scans the blocks of the chain in each of these files, with this count
-- of workers, and gives the scan of all of them.
--
-- The action is called once for each file, as soon as it is done, with
-- its number and its scan: for a caller that shows progress. The calls
-- come from several threads, one at a time.
scanChain :: Int -> BlocksFolder -> [FileBlocks] -> (Int -> FileScan -> IO ()) -> IO FileScan
scanChain workers folder files report = do
  waiting <- newIORef files
  reporting <- newMVar ()
  let next = atomicModifyIORef' waiting (\case [] -> ([], Nothing); file : rest -> (rest, Just file))
      worker done =
        next >>= \case
          Nothing -> pure done
          Just blocks -> do
            scan <- scanFile folder blocks
            withMVar reporting (const (report blocks.file scan))
            worker $! done <> scan
  mconcat <$> replicateConcurrently (max 1 workers) (worker mempty)

-- | The result of an action and the time it took, in seconds.
timed :: IO a -> IO (a, Double)
timed action = do
  start <- getMonotonicTime
  result <- action
  end <- getMonotonicTime
  pure (result, end - start)
