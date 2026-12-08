{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Journal
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The journal of the wallet store: for each folded block that a
-- reorganisation may still take away, what its fold changed, so that the
-- block can be undone after the fold.
--
-- == The problem
--
-- A pruned node keeps the blocks above its prune height, and can
-- disconnect any of them. The wallet store has folded some of these
-- blocks: their records are in the files, their outputs in the address
-- records, and the outputs that they spent are gone from them. When the
-- node disconnects such a block, the store must come back to what it was
-- before the block, exactly, with no block of the node to read: a pruned
-- node may no longer have the outputs that the block spent.
--
-- == The design
--
-- An entry for each folded block, in the order of the heights: the
-- height; where the file of records and its table ended before the
-- block's records, where the manifest of "Haskoin.Indexer.Wallet.Store"
-- ends them after an undo; and,
-- for each address key whose record the block changed, the outputs that
-- the block paid it and those of it that the block spent, each with its
-- spender: the t'Haskoin.Indexer.Files.Address.Fold.Changes' of the
-- block alone.
--
-- These are enough to give each address record its value before the
-- block back ('undoChanges'): every transaction of the block has a
-- number from the block's first one on, which no transaction before it
-- has, so the history loses the numbers from there and the unspent
-- outputs those of the block, the outputs that the block spent from
-- before it come back, and the received total loses what the block
-- paid. The ids of the records that the block added are those numbered
-- from its first transaction on; the spender of an output is set by
-- the block that spends it and by no other, so the spenders that the
-- block set are those whose spender is numbered from there.
--
-- Rejected: the old bytes of each address record that the block
-- changed. A record of an address that the block paid once, among
-- 100,000 transactions, is hundreds of kilobytes, and on a node that
-- keeps its blocks the journal holds 288 blocks: a busy address would
-- cost its record 288 times. The changes cost 16 bytes for each output
-- that the block paid or spent, and 4 for each spender.
--
-- == The bytes
--
-- An entry is its size (4 bytes), then its height (4), the end of the
-- file of records, the end of its table and the start of its last block
-- (8 each), the count of keys (4), and for each key: the key (12), the
-- count of outputs paid (4) and each (16), the count of outputs spent (4)
-- and each with the number of its spender (20). An output is its
-- transaction number (4), its position (4) and its amount (8), with the
-- mark of tokens. Numbers are least significant byte first.
module Haskoin.Indexer.Wallet.Journal
  ( JournalEntry (..),
    encodeJournal,
    decodeJournal,
    undoChanges,
  )
where

import Control.Monad (replicateM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short qualified as SBS
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Serialize (Get, Put, getByteString, getWord32le, getWord64le, isEmpty, putByteString, putWord32le, putWord64le, runGet, runPut)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Indexer.Files.Address.Fold (Changes (..))
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Output (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Scan.Tokens (withoutMark)

-- | What the fold of one block changed: see the head of the module.
data JournalEntry = JournalEntry
  { height :: !Int,
    -- | where the file of records ended before the block's records
    recordsEnd :: !Int,
    -- | where the table of the file of records ended, and where its last
    -- block started, before them
    keysEnd :: !Int,
    lastBlock :: !Int,
    -- | the changes of the block for each address key it touched, by
    -- rising key
    changes :: ![Changes]
  }
  deriving (Eq, Show)

-- | The bytes of entries.
encodeJournal :: [JournalEntry] -> ByteString
encodeJournal = runPut . mapM_ putEntry
  where
    putEntry entry = let body = runPut (putBody entry) in putWord32le (fromIntegral (BS.length body)) >> putByteString body
    putBody :: JournalEntry -> Put
    putBody entry = do
      putWord32le (fromIntegral entry.height)
      mapM_ (putWord64le . fromIntegral) [entry.recordsEnd, entry.keysEnd, entry.lastBlock]
      putWord32le (fromIntegral (length entry.changes))
      mapM_ putChanges entry.changes
    putChanges changes = do
      putByteString (case changes.key of AddressKey key -> SBS.fromShort key)
      putWord32le (fromIntegral (length changes.funded))
      mapM_ putOutput changes.funded
      putWord32le (fromIntegral (length changes.spent))
      mapM_ (\(output, spender) -> putOutput output >> putWord32le spender) changes.spent
    putOutput output = putWord32le output.tx >> putWord32le output.position >> putWord64le output.amount

-- | Entries from their bytes. Refused: bytes that are not whole entries.
decodeJournal :: ByteString -> Either String [JournalEntry]
decodeJournal = runGet entries
  where
    entries = isEmpty >>= \case
      True -> pure []
      False -> do
        size <- getWord32le
        body <- getByteString (fromIntegral size)
        entry <- either fail pure (runGet getBody body)
        (entry :) <$> entries
    getBody :: Get JournalEntry
    getBody = do
      height <- fromIntegral <$> getWord32le
      [recordsEnd, keysEnd, lastBlock] <- replicateM 3 (fromIntegral <$> getWord64le)
      count <- getWord32le
      changes <- replicateM (fromIntegral count) getChanges
      done <- isEmpty
      if done then pure JournalEntry {height, recordsEnd, keysEnd, lastBlock, changes} else fail "bytes follow an entry of the journal"
    getChanges = do
      key <- AddressKey . SBS.toShort <$> getByteString addressKeySize
      funded <- getWord32le >>= \n -> replicateM (fromIntegral n) getOutput
      spent <- getWord32le >>= \n -> replicateM (fromIntegral n) ((,) <$> getOutput <*> getWord32le)
      pure Changes {key, funded, spent}
    getOutput = Output <$> getWord32le <*> getWord32le <*> getWord64le

-- | The record of an address before a block, from its record after the
-- block and the block's changes, given the number of the block's first
-- transaction: 'Nothing' when the address had no record before it.
undoChanges :: Word32 -> AddressData -> Changes -> Maybe AddressData
undoChanges first after changes
  | VU.null history = Nothing
  | otherwise =
      Just
        AddressData
          { key = after.key,
            received = after.received - sum [withoutMark output.amount | output <- changes.funded],
            history,
            unspent = VU.fromList (sortOn (\output -> (Down output.tx, output.position)) (filter (\output -> output.tx < first) (VU.toList after.unspent) <> [output | (output, _) <- changes.spent, output.tx < first])),
            spent = after.spent
          }
  where
    history = VU.filter (< first) after.history
