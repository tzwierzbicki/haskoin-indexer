{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Scan.Plan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The plan of the scan of a whole chain: which blocks of the main chain
-- each block file holds, how many bytes of each file to read, what the
-- scan of one file holds in memory at its peak, and how many files to
-- scan at once.
--
-- == The problem
--
-- The scan reads every block file of the main chain once, whole, so that
-- the kernel scans all the blocks of a file in one call. Each file is
-- independent of the others, so several files are scanned at once: as
-- many as the processors, unless their memory does not fit. The indexer
-- runs on any Linux machine, from 4 cores and 8 GB of memory, so the
-- count comes from the machine and from the files, never from a
-- constant: 'workerCount' takes the count of processors and a budget of
-- memory, and 'filePeak' gives the memory of one file from its sizes.
--
-- Everything here is pure. "Haskoin.Indexer.Scan.Chain" runs the plan.
module Haskoin.Indexer.Scan.Plan
  ( -- * The blocks of each file
    FileBlocks (..),
    filesOfChain,
    fileBlocks,
    recordsEnd,
    blockPlace,

    -- * Memory and workers
    filePeak,
    workerCount,
  )
where

import Data.Maybe (mapMaybe)
import Data.Vector.Unboxed qualified as VU
import Foreign.Storable (sizeOf)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Kernel.Scan (BlockPlace (..), recordCount)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.ChainMap (ChainBlock (..), ChainMap, LinkedBlock (..), chainBlock, chainByFile)
import Haskoin.Indexer.Scan.Record (TxRecord)

-- | The blocks of the main chain that one block file holds.
--
-- It holds the map of the chain and one height for each block, and no
-- value for a block: the plan of a mainnet chain has a million blocks.
-- 'fileBlocks' gives the blocks.
data FileBlocks = FileBlocks
  { -- | the number in the name of the file: 12 for @blk00012.dat@
    file :: !Int,
    -- | the map that the blocks are taken from
    chain :: !ChainMap,
    -- | The heights of the blocks, in the order of the file, which is not
    -- the order of the chain.
    heights :: !(VU.Vector BlockHeight)
  }

-- | The blocks of a main chain, by block file, in the order of the file
-- numbers. A file that holds no block of the chain is not listed.
filesOfChain :: ChainMap -> [FileBlocks]
filesOfChain chain = [FileBlocks file chain heights | (file, heights) <- chainByFile chain]

-- | The blocks of the chain in a file, in the order of the file. The list
-- is built when it is read: read it once, and do not keep it.
fileBlocks :: FileBlocks -> [LinkedBlock]
fileBlocks blocks = map (.block) (mapMaybe (chainBlock blocks.chain) (VU.toList blocks.heights))

-- | Where the last block of the chain in a file ends: the bytes of the
-- file to read for its scan. Stale blocks and the space that the node
-- reserved after them are not read.
recordsEnd :: FileBlocks -> Int
recordsEnd blocks = maximum (0 : [b.place.offset + b.place.size | b <- fileBlocks blocks])

-- | The place of a block in its file, as the kernel takes it.
blockPlace :: LinkedBlock -> BlockPlace
blockPlace b = BlockPlace b.place.offset b.place.size b.txCount

-- | The most memory, in bytes, that the scan of a file holds at once:
--
-- * the bytes of the file up to 'recordsEnd', in one buffer;
-- * the records of the kernel, 52 bytes for each transaction, as many as
--   the binding asks for ('recordCount'). It asks for none for a count of
--   transactions above the size of the block divided by 60, the size of
--   the smallest transaction, so the records never take more than 52
--   bytes for each 60 bytes of the file;
-- * 512 bytes for each block: 80 bytes of arrays for the kernel, the
--   place and the result of the block, and the values that the binding
--   builds for the block in Haskell, the lists of the places and of the
--   results, about 400 bytes, which this rounds up.
--
-- The first two are exact, and the third is an estimate. The totals of a
-- scan are a few words, whatever the file.
--
-- The blocks decide which part counts most. The first file of mainnet,
-- 134 MB with 120,000 blocks and 435,000 transactions, gives about 220
-- MB. A file of 2020, 133 MB with 110 blocks and 230,000 transactions,
-- gives about 145 MB.
filePeak :: FileBlocks -> Int
filePeak blocks =
  recordsEnd blocks
    + sizeOf (undefined :: TxRecord) * sum (map (recordCount . blockPlace) (fileBlocks blocks))
    + 512 * VU.length blocks.heights

-- | How many files to scan at once: one for each processor, and fewer
-- when that many would not fit in the memory budget, but never none.
workerCount ::
  -- | the processors that the program may use, such as
  -- 'Control.Concurrent.getNumCapabilities' gives
  Int ->
  -- | the memory, in bytes, that the scans may hold together
  Int ->
  -- | the memory, in bytes, that the scan of one file holds at its peak:
  -- the largest 'filePeak' of the files to scan
  Int ->
  Int
workerCount processors budget peak = max 1 (min processors (budget `div` max 1 peak))
