{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.TipTxids
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The ids of every transaction of the blocks of the tip layer of wallet
-- mode, to tell exactly whether a block of the layer holds a
-- transaction.
--
-- == The problem
--
-- The follower of the node asks, for each transaction that the node
-- names, whether a block of the tip layer holds it
-- ('Haskoin.Indexer.Follow.Node.Keeper'): when the node takes a block off
-- its chain, it names the block's transactions again, and one of them
-- told absent while the layer still holds its block would join the
-- mempool and count twice. The answer must be exact: a transaction told
-- present while it is not would never join the mempool. The tip layer of
-- wallet mode keeps of a block only its key sets and the transactions of
-- the wallet ("Haskoin.Indexer.Wallet.Tip"), not the ids of the others.
--
-- == The design
--
-- For each block of the layer, the ids of its transactions, 32 bytes
-- each, sorted, in one array of bytes: 32 bytes a transaction, and a
-- search by halves in each block. On Bitcoin, the 243 newest blocks of
-- December 2026 held 1,126,694 transactions (4,637 a block on average,
-- 11,128 at most): 36 MB, measured, and nothing more on the heap; at that
-- rate, about 79 MB for the 531 blocks of a layer far behind the node
-- ("Haskoin.Indexer.Wallet.Index"). A lookup searches every block: 22 µs
-- there, in one run of the release build. One sorted array for the whole
-- layer would search once, but
-- each block that comes or leaves would then copy it all. A table of
-- shorter prefixes would take less, but would need the whole id from
-- elsewhere to be exact, and the layer keeps no bytes of the blocks.
--
-- The ids of a block are sorted apart from the insertion
-- ('blockTxids', then 'withBlockTxids'), with the sort kernel in C: the
-- follower sorts them in the reader thread that read the block
-- ("Haskoin.Indexer.Wallet.Follow.Steps"), so that the thread of the
-- steps, the limit of a first sync, does not. The kernel sorts the ids
-- where they are, with no value on the heap for an id; a sort of a list
-- of 'ByteString' would allocate several for each.
module Haskoin.Indexer.Wallet.Follow.TipTxids
  ( TipTxids,
    emptyTipTxids,
    BlockTxids (..),
    blockTxids,
    withBlockTxids,
    keepBlocks,
    holdsTxid,
    tipTxidsBytes,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Serialize (encode)
import Data.Set (Set)
import Data.Vector.Storable qualified as VS
import Foreign.Storable (sizeOf)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Kernel.Sort (sortedFields)
import Haskoin.Indexer.Scan.Record (TxRecord)
import Haskoin.Transaction.Common (TxHash)

-- | The ids of the transactions of each block of the tip layer, by the
-- hash of the block: see the head of the module.
newtype TipTxids = TipTxids (Map BlockHash ByteString)

-- | No block.
emptyTipTxids :: TipTxids
emptyTipTxids = TipTxids Map.empty

-- | The ids of the transactions of a block, 32 bytes each in the order
-- of 'encode', sorted, joined: what the ids keep of a block.
newtype BlockTxids = BlockTxids ByteString
  deriving (Eq, Show)

-- | The ids of the transactions of a block from the records of its scan,
-- whose first 32 bytes are the id in the order of 'encode'
-- ("Haskoin.Indexer.Scan.Record"). An id that a block holds twice is
-- kept twice.
blockTxids :: VS.Vector TxRecord -> BlockTxids
blockTxids records = BlockTxids (sortedFields (sizeOf (undefined :: TxRecord)) 0 32 (const True) (VS.unsafeCast records))

-- | With the ids of the transactions of one more block.
withBlockTxids :: BlockHash -> BlockTxids -> TipTxids -> TipTxids
withBlockTxids hash (BlockTxids txids) (TipTxids blocks) = TipTxids (Map.insert hash txids blocks)

-- | Only the blocks of these hashes: those of the tip layer after a
-- fold or a block that left.
keepBlocks :: Set BlockHash -> TipTxids -> TipTxids
keepBlocks hashes (TipTxids blocks) = TipTxids (Map.restrictKeys blocks hashes)

-- | Whether a block holds the transaction of an id.
holdsTxid :: TipTxids -> TxHash -> Bool
holdsTxid (TipTxids blocks) txid = any (sortedHolds (encode txid)) blocks

-- | Whether sorted ids of 32 bytes hold an id, by halves.
sortedHolds :: ByteString -> ByteString -> Bool
sortedHolds wanted ids = go 0 (BS.length ids `div` 32)
  where
    go low high
      | low >= high = False
      | otherwise =
          let middle = (low + high) `div` 2
           in case compare (BS.take 32 (BS.drop (32 * middle) ids)) wanted of
                EQ -> True
                LT -> go (middle + 1) high
                GT -> go low middle

-- | The bytes of the ids held, for a measure of the memory.
tipTxidsBytes :: TipTxids -> Int
tipTxidsBytes (TipTxids blocks) = sum (map BS.length (Map.elems blocks))
