{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Settled.Confirmed
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The confirmed chain as the readers of blocks and of transactions see
-- it: the settled files alone, or the settled files with the tip layer
-- above them.
--
-- == The problem
--
-- A transaction of the tip layer is read as a settled one is: its block
-- in the node's files, the place of the transaction in the block, its
-- spent outputs in the undo data, and the spenders of its outputs. Only
-- the source of a few small facts differs: the entry of its block, the
-- place of the transaction, its whole id, the spender of an output, and
-- the transactions whose id starts with 8 given bytes. The settled files
-- hold them for the settled blocks, and the tip layer in memory for the
-- blocks above.
--
-- A spend of a new block knows the height of the transaction that it
-- spends, from the undo data: its candidates come from the one place
-- that holds that block ('txidsAt'), the tip layer or one file of ids. A
-- question about an id does not know the height, and reads both files
-- of ids ('settledTxids').
--
-- == The design
--
-- The readers of "Haskoin.Indexer.Settled.Txs",
-- "Haskoin.Indexer.Settled.Blocks" and
-- "Haskoin.Indexer.Settled.Addresses" take these facts from a
-- t'Confirmed', and nothing else of the index but the reads of the
-- node's files and of the address files. 'settledOnly' gives the facts
-- of the settled files; "Haskoin.Indexer.Layers" gives them with the
-- tip layer joined. One reader then serves both layers, and an answer
-- that names a settled output spent at the tip, or a tip transaction
-- that spends a settled output, needs no code of its own.
--
-- The alternative, a reader for each layer, would write each answer
-- twice, and the join of the two layers once more.
module Haskoin.Indexer.Settled.Confirmed
  ( Confirmed (..),
    settledOnly,
    settledIds,
    settledTxids,
    settledTxidsAt,
  )
where

import Control.Monad.Trans.Class (lift)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), blockAt, heightOfHash, heightOfTx, holdsTx)
import Haskoin.Indexer.Files.IdTable (readIds)
import Haskoin.Indexer.Files.Manifest (Manifest (..), SortedFile (..), SortedFiles (..))
import Haskoin.Indexer.Files.Spenders (SpendingInput, readSpenders)
import Haskoin.Indexer.Files.Txids (candidates, txidSize)
import Haskoin.Indexer.Files.Txs (readTxPlaces)
import Haskoin.Indexer.Scan.BuildRecord (IdPrefix, TxPlace)
import Haskoin.Indexer.Settled.Index
import Haskoin.Transaction.Common (TxHash)

-- | The facts of the confirmed chain that a reader asks: see the head of
-- the module. Each function answers for the blocks of the chain that it
-- covers, and as the settled files answer for the others: 'Nothing',
-- none, no spender.
data Confirmed = Confirmed
  { -- | the open index, for the reads of the node's files and of the
    -- address files
    index :: !Index,
    -- | the height of the best block of the chain
    best :: !BlockHeight,
    -- | the count of transactions of the chain
    txCount :: !Word32,
    -- | the entry of the block at a height of the chain
    entryAt :: BlockHeight -> Maybe BlockEntry,
    -- | the height of a block of the chain
    heightOfHash :: BlockHash -> Maybe BlockHeight,
    -- | the height of the block of a transaction, by its number
    heightOfTx :: Word32 -> Maybe BlockHeight,
    -- | The places of transactions, from the one of this number, so many
    -- of them at most, in one block: the two fields of @txs.dat@.
    txPlaces :: Word32 -> Int -> Lookup [TxPlace],
    -- | The ids of transactions whose numbers lie near each other, in the
    -- order of the numbers: the records of the table of ids, with one
    -- read of the settled ones ("Haskoin.Indexer.Files.IdTable"). The
    -- caller gives numbers of the chain only.
    ids :: [Word32] -> Lookup [TxHash],
    -- | The spenders of outputs, from the one of this output number, so
    -- many of them: the number of the transaction and the index of its
    -- input, or 'Nothing' for an output that no transaction of the chain
    -- spends.
    spenders :: Word64 -> Int -> Lookup [Maybe SpendingInput],
    -- | The numbers of the transactions whose id starts with these 8
    -- bytes, newest first. The caller compares the whole id.
    txids :: IdPrefix -> Lookup [Word32],
    -- | The same, in the block at this height only, from the one place
    -- that holds the block.
    txidsAt :: IdPrefix -> BlockHeight -> Lookup [Word32]
  }

-- | The confirmed chain of the settled files alone.
settledOnly :: Index -> Confirmed
settledOnly index =
  Confirmed
    { index,
      best = index.manifest.height,
      txCount = index.manifest.txCount,
      entryAt = blockAt index.blocks,
      heightOfHash = heightOfHash index.blocks,
      heightOfTx = heightOfTx index.blocks,
      txPlaces = \first count -> orDefect TxsFile =<< lift (readTxPlaces index.txs index.manifest.txCount first count),
      ids = settledIds index,
      spenders = \first count -> orDefect SpendersFile =<< lift (readSpenders index.spenders index.manifest.txCount first count),
      txids = settledTxids index,
      txidsAt = settledTxidsAt index
    }

-- | The ids of settled transactions whose numbers lie near each other,
-- in the order of the numbers, with one read of the table of ids.
settledIds :: Index -> [Word32] -> Lookup [TxHash]
settledIds index numbers = orDefect TableOfIds =<< lift (readIds index.ids index.manifest.txCount numbers)

-- | The settled transactions whose id starts with these 8 bytes, newest
-- first: those of the recent file, then those of the base file. The two
-- files are read one after the other: read at once, a question about one
-- id took 0.1 to 0.2 ms less on a cold cache, but 100 ids at once took
-- 0.7 ms more, as these reads already run side by side.
settledTxids :: Index -> IdPrefix -> Lookup [Word32]
settledTxids index prefix = do
  recent <- maybe (pure []) (inTxidFile prefix) index.txids.recent
  (recent <>) <$> inTxidFile prefix index.txids.base

-- | The settled transactions of the block at a height whose id starts
-- with these 8 bytes, newest first, from the one file of ids that holds
-- the block. The base file has a record for each of the first
-- transactions of the chain, and the recent file for each of those
-- after them. A height above the settled blocks has none.
settledTxidsAt :: Index -> IdPrefix -> BlockHeight -> Lookup [Word32]
settledTxidsAt index prefix height = case blockAt index.blocks height of
  Nothing -> pure []
  Just entry -> filter (holdsTx entry) <$> maybe (pure []) (inTxidFile prefix) (fileOf entry)
  where
    fileOf entry
      | entry.firstTx < baseTxCount = Just index.txids.base
      | otherwise = index.txids.recent
    baseTxCount = fromIntegral (index.manifest.txids.base.size `div` txidSize)

-- | The transactions of one file of ids whose id starts with these 8
-- bytes, newest first.
inTxidFile :: IdPrefix -> Sorted -> Lookup [Word32]
inTxidFile prefix sorted = orDefect TxidsFile =<< lift (candidates sorted.keys sorted.file prefix)
