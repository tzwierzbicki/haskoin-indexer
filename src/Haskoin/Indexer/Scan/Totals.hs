{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Scan.Totals
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The check of each scanned block against the map of the chain, and the
-- totals of the scan of many blocks: counts, sizes, amounts, and the
-- blocks that failed.
--
-- == The problem
--
-- The scan of a block file gives an array of records that shares the
-- memory of the whole file ("Haskoin.Indexer.Kernel.Scan"). The scan of
-- the chain reads about 4,400 such files, several at once, and must keep
-- nothing of them. This module reduces the scan of one file to a small,
-- strict value, the t'Totals', which is a 'Monoid': the totals of the
-- files combine in any order, so the files can be scanned in any order
-- and on any count of threads.
--
-- == The check of a block
--
-- A scan is right only when the merkle root that the kernel computed from
-- the ids is the root of the header that the map of the chain has for the
-- block, since the hash of that header linked it to the chain
-- ('checkBlock'). A block that the kernel refused, or whose root differs,
-- is a t'FailedBlock'. It is listed with its height and its place, and it
-- counts in no other total: a failed block never stops a scan, and the
-- caller decides what to do with it. On a node that is running, the
-- likely cause is a block that the node is still writing.
--
-- Everything here is pure.
module Haskoin.Indexer.Scan.Totals
  ( Totals (..),
    FailedBlock (..),
    Failure (..),
    checkBlock,
    blockTotals,
    fileTotals,
    witnessTxCount,
  )
where

import Control.DeepSeq (NFData (..), rwhnf)
import Data.List (sortOn)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight)
import Haskoin.Crypto.Hash (Hash256)
import Haskoin.Indexer.Kernel.Scan (ScanError)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.ChainMap (LinkedBlock (..))
import Haskoin.Indexer.Scan.Record (BlockScan (..), TxRecord)
import Numeric.Natural (Natural)

-- | The totals of the blocks of a scan that passed the check. Each field
-- is a sum, so totals combine with '<>'.
data Totals = Totals
  { -- | the block files scanned
    files :: !Int,
    -- | the blocks that passed the check
    blocks :: !Int,
    -- | the transactions of these blocks, the coinbases included
    txs :: !Int,
    -- | the transactions that have a witness (BIP 144)
    witnessTxs :: !Int,
    inputs :: !Int,
    outputs :: !Int,
    -- | the sizes of the blocks, as they are in the files
    bytes :: !Int,
    -- | the sizes of the blocks without the witness data
    baseBytes :: !Int,
    -- | The sum of the amounts of all the outputs, in satoshis. A natural
    -- number: the sum over the chain can pass 64 bits.
    amount :: !Natural,
    -- | the blocks that failed, by height
    failed :: ![FailedBlock]
  }
  deriving (Eq, Show)

-- | The totals of two scans. The blocks that failed stay in height order,
-- so the result does not depend on the order of the files.
instance Semigroup Totals where
  a <> b =
    Totals
      { files = a.files + b.files,
        blocks = a.blocks + b.blocks,
        txs = a.txs + b.txs,
        witnessTxs = a.witnessTxs + b.witnessTxs,
        inputs = a.inputs + b.inputs,
        outputs = a.outputs + b.outputs,
        bytes = a.bytes + b.bytes,
        baseBytes = a.baseBytes + b.baseBytes,
        amount = a.amount + b.amount,
        -- A sort, and not a merge: failed blocks are rare
        failed = sortOn (.height) (a.failed <> b.failed)
      }

-- | The totals of no block.
instance Monoid Totals where
  mempty = Totals 0 0 0 0 0 0 0 0 0 []

-- | Every field but the list is a number kept evaluated.
instance NFData Totals where
  rnf totals = rnf totals.failed

-- | A block of the main chain whose scan is not right.
data FailedBlock = FailedBlock
  { height :: !BlockHeight,
    hash :: !BlockHash,
    -- | where the block is in the block files
    place :: !Place,
    failure :: !Failure
  }
  deriving (Eq, Show)

-- | Every field is kept evaluated.
instance NFData FailedBlock where
  rnf = rwhnf

-- | Why the scan of a block is not right.
data Failure
  = -- | the kernel refused the bytes
    Refused !ScanError
  | -- | The kernel scanned the bytes, and the merkle root of their ids,
    -- given here, is not the one of the header in the map: a byte of a
    -- transaction is not the one that the header commits to.
    RootDiffers !Hash256
  deriving (Eq, Show)

-- | The scan of a block of the map, if it is right: the kernel accepted
-- the bytes, and the merkle root of their ids is the one of the header in
-- the map.
checkBlock :: LinkedBlock -> Either ScanError BlockScan -> Either FailedBlock BlockScan
checkBlock block = \case
  Left refusal -> Left (failedWith (Refused refusal))
  Right scan
    | scan.merkleRoot /= block.header.merkle -> Left (failedWith (RootDiffers scan.merkleRoot))
    | otherwise -> Right scan
  where
    failedWith = FailedBlock block.height block.hash block.place

-- | The totals of one block that passed the check.
blockTotals :: LinkedBlock -> BlockScan -> Totals
blockTotals block scan =
  Totals
    { files = 0,
      blocks = 1,
      txs = VS.length scan.txs,
      witnessTxs = witnessTxCount scan.txs,
      inputs = scan.inputCount,
      outputs = scan.outputCount,
      bytes = block.place.size,
      baseBytes = scan.baseSize,
      amount = fromIntegral scan.amount,
      failed = []
    }

-- | The totals of the scan of one block file: its blocks, and the result
-- of the kernel for each, in the same order. Evaluate the result whole
-- ('Control.DeepSeq.force') before the memory of the scans is freed: it
-- then keeps nothing of them.
fileTotals :: [LinkedBlock] -> [Either ScanError BlockScan] -> Totals
fileTotals blocks scans = (foldl' (<>) mempty (zipWith totalsOf blocks scans)) {files = 1}
  where
    totalsOf block = either (\failure -> mempty {failed = [failure]}) (blockTotals block) . checkBlock block

-- | The count of the transactions that have a witness among these
-- records: those whose size is not their size without the witness.
--
-- It reads the two sizes where the kernel wrote them, as numbers of 4
-- bytes, and builds no t'TxRecord': reading a record copies its id, which
-- would cost more than the scan of a file. The places are those of the
-- 'Foreign.Storable.Storable' instance of t'TxRecord': 13 numbers of 4
-- bytes for each record, the size at byte 36 and the size without the
-- witness at byte 40.
witnessTxCount :: VS.Vector TxRecord -> Int
witnessTxCount records = foldl' count 0 [0 .. VS.length records - 1]
  where
    numbers = VS.unsafeCast records :: VS.Vector Word32
    count n i = if numbers VS.! (13 * i + 9) /= numbers VS.! (13 * i + 10) then n + 1 else n
