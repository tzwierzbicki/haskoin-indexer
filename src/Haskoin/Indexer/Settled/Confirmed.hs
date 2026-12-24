{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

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
    switchOfBlocks,
    settledIds,
    settledIdBytes,
    settledPlaceRecords,
    settledTxids,
    settledTxidsAt,
  )
where

import Control.Monad (join)
import Control.Monad.Trans.Class (lift)
import Data.ByteString (ByteString)
import Data.Maybe (fromMaybe)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight)
import Haskoin.Indexer.FasterBlocks (switchAfter)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), TxSpan, blockAt, blockHashAt, heightOfHash, heightOfTx, holdsTx, spanOfTx)
import Haskoin.Indexer.Files.IdTable (readIdBytes, readIds)
import Haskoin.Indexer.Files.Manifest (Manifest (..), SortedFile (..), SortedFiles (..))
import Haskoin.Indexer.Files.Spenders (SpendingInput, readSpenders)
import Haskoin.Indexer.Files.Txids (candidates, txidSize)
import Haskoin.Indexer.Files.Txs (readTxPlaces, readTxRecords)
import Haskoin.Indexer.Kernel.Lookup (DirectFile, numbersIn)
import Haskoin.Indexer.Scan.BuildRecord (IdPrefix, TxPlace)
import Haskoin.Indexer.Settled.Index
import Haskoin.Network.Data (Net, Network)
import Haskoin.Transaction.Common (TxHash)

-- | The facts of the confirmed chain that a reader asks: see the head of
-- the module. Each function answers for the blocks of the chain that it
-- covers, and as the settled files answer for the others: 'Nothing',
-- none, no spender.
data Confirmed (n :: Net) = Confirmed
  { -- | the open index, for the reads of the node's files and of the
    -- address files
    index :: !(Index n),
    -- | the height of the best block of the chain
    best :: !BlockHeight,
    -- | the count of transactions of the chain
    txCount :: !Word32,
    -- | The height of the block that switched the chain to one-minute
    -- blocks, if it has, on Bitcoin Cash from May 2027: what the subsidy
    -- of each of its blocks follows from
    -- ("Haskoin.Indexer.FasterBlocks"). Whoever makes the value searches
    -- it; no reader does.
    switched :: Maybe BlockHeight,
    -- | the entry of the block at a height of the chain
    entryAt :: BlockHeight -> Maybe BlockEntry,
    -- | the height of a block of the chain
    heightOfHash :: BlockHash -> Maybe BlockHeight,
    -- | the hash of the block at a height of the chain
    hashAt :: BlockHeight -> Maybe BlockHash,
    -- | the height of the block of a transaction, by its number
    heightOfTx :: Word32 -> Maybe BlockHeight,
    -- | The block of a transaction, by its number: its height, and which
    -- transactions and how many outputs it has.
    blockOfTx :: Word32 -> Maybe TxSpan,
    -- | The records of the file of transactions, 8 bytes each, of
    -- transactions of the chain that follow each other, from the one of
    -- this number, so many of them: fewer at the end of the chain.
    placeRecords :: Word32 -> Int -> Lookup ByteString,
    -- | The places of transactions, from the one of this number, so many
    -- of them at most, in one block: the two fields of @txs.dat@.
    txPlaces :: Word32 -> Int -> Lookup [TxPlace],
    -- | The ids of transactions whose numbers lie near each other, in the
    -- order of the numbers: the records of the table of ids, with one
    -- read of the settled ones ("Haskoin.Indexer.Files.IdTable"). The
    -- caller gives numbers of the chain only.
    ids :: [Word32] -> Lookup [TxHash],
    -- | The ids of so many transactions that follow each other, from the
    -- one of this number: 32 bytes each, in the order of the hash, with one
    -- read of the settled ones. The ids of a block and those of the rows of
    -- a list ("Haskoin.Indexer.Settled.Rows") are written from these bytes.
    idBytes :: Word32 -> Int -> Lookup ByteString,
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
    txidsAt :: IdPrefix -> BlockHeight -> Lookup [Word32],
    -- | Whether the blocks above the settled ones have a transaction whose
    -- id starts with these 8 bytes.
    heldAbove :: IdPrefix -> Bool,
    -- | Whether those blocks spend one of so many outputs, from the one of
    -- this output number. With the field before, it says whether the settled
    -- files alone know a transaction
    -- ("Haskoin.Indexer.Settled.CachedTxs").
    spentAbove :: Word64 -> Int -> Bool
  }

-- | The confirmed chain of the settled files alone.
settledOnly :: Index n -> Confirmed n
settledOnly index =
  Confirmed
    { index,
      best = index.manifest.height,
      txCount = index.manifest.txCount,
      switched = switchOfBlocks index.network (blockAt index.blocks) Nothing index.manifest.height,
      entryAt = blockAt index.blocks,
      heightOfHash = heightOfHash index.blocks,
      hashAt = blockHashAt index.blocks,
      heightOfTx = heightOfTx index.blocks,
      txPlaces = \first count -> orDefect TxsFile =<< lift (readTxPlaces index.txs index.manifest.txCount first count),
      blockOfTx = spanOfTx index.blocks,
      placeRecords = settledPlaceRecords index,
      ids = settledIds index,
      idBytes = settledIdBytes index,
      spenders = \first count -> orDefect SpendersFile =<< lift (readSpenders index.spenders index.manifest.txCount first count),
      txids = settledTxids index,
      txidsAt = settledTxidsAt index,
      heldAbove = const False,
      spentAbove = \_ _ -> False
    }

-- | Where a chain whose blocks are in memory switched to one-minute
-- blocks ('switchAfter'), given the network, the entry of its block at
-- each height, what the chain before it gave with the height of the
-- highest block that both hold, if there was one, and the height of its
-- best block. A chain that lacks a block below its best one has no times
-- to search, and is said not to have switched: no chain of the index
-- does, and a question about that block fails by itself.
switchOfBlocks ::
  Network n ->
  (BlockHeight -> Maybe BlockEntry) ->
  Maybe (Maybe BlockHeight, BlockHeight) ->
  BlockHeight ->
  Maybe BlockHeight
switchOfBlocks network entryAt before best = join (switchAfter network timeAt known kept best)
  where
    timeAt height = (\entry -> entry.header.timestamp) <$> entryAt height
    (known, kept) = fromMaybe (Nothing, 0) before

-- | The ids of settled transactions whose numbers lie near each other,
-- in the order of the numbers, with one read of the table of ids.
settledIds :: Index n -> [Word32] -> Lookup [TxHash]
settledIds index numbers = orDefect TableOfIds =<< lift (readIds index.ids index.manifest.txCount numbers)

-- | The ids of so many settled transactions that follow each other, from
-- a number, as the records of the table of ids, with one read.
settledIdBytes :: Index n -> Word32 -> Int -> Lookup ByteString
settledIdBytes index first count = orDefect TableOfIds =<< lift (readIdBytes index.ids index.manifest.txCount first count)

-- | The records of the file of transactions of settled transactions that
-- follow each other, with one read: fewer past the last one.
settledPlaceRecords :: Index n -> Word32 -> Int -> Lookup ByteString
settledPlaceRecords index first count = orDefect TxsFile =<< lift (readTxRecords index.txs index.manifest.txCount first count)

-- | The settled transactions whose id starts with these 8 bytes, newest
-- first: those of the recent file, then those of the base file. The two
-- files are read one after the other: read at once, a question about one
-- id took 0.1 to 0.2 ms less on a cold cache, but 100 ids at once took
-- 0.7 ms more, as these reads already run side by side.
settledTxids :: Index n -> IdPrefix -> Lookup [Word32]
settledTxids index prefix = do
  recent <- inRecentTxids index prefix
  (recent <>) <$> inBaseTxids index prefix

-- | The settled transactions of the block at a height whose id starts
-- with these 8 bytes, newest first, from the one file of ids that holds
-- the block. The base file has a record for each of the first
-- transactions of the chain, and the recent file for each of those
-- after them. A height above the settled blocks has none.
settledTxidsAt :: Index n -> IdPrefix -> BlockHeight -> Lookup [Word32]
settledTxidsAt index prefix height = case blockAt index.blocks height of
  Nothing -> pure []
  Just entry -> filter (holdsTx entry) <$> (if entry.firstTx < baseTxCount then inBaseTxids else inRecentTxids) index prefix
  where
    baseTxCount = fromIntegral (index.manifest.txids.base.size `div` txidSize)

-- | The transactions of the base file of ids, and of the recent file,
-- whose id starts with these 8 bytes, newest first.
inBaseTxids, inRecentTxids :: Index n -> IdPrefix -> Lookup [Word32]
inBaseTxids index = inTxidFile ((\direct -> direct.txids.base) <$> index.direct) index.txids.base
inRecentTxids index prefix = maybe (pure []) (\sorted -> inTxidFile ((\direct -> direct.txids.recent) =<< index.direct) sorted prefix) index.txids.recent

-- | The transactions of one file of ids whose id starts with these 8
-- bytes, newest first: from the kernel, or through the file.
inTxidFile :: Maybe DirectFile -> Sorted -> IdPrefix -> Lookup [Word32]
inTxidFile direct sorted prefix =
  kernelOr direct (`numbersIn` prefix) $
    orDefect TxidsFile =<< lift (candidates sorted.keys sorted.file prefix)
