{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Record
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A transaction that wallet mode keeps whole: a __wallet transaction__,
-- which pays a watched address or spends from one, or a
-- __spender record__, which spends an output of a wallet transaction and
-- is not one itself. Its bytes, the outputs that it spends, its number and its place
-- in its block, in memory (the tip layer) and in the file of records of
-- the wallet store.
--
-- == The problem
--
-- The whole index answers a transaction from the node's block and undo
-- files. Wallet mode runs a pruned node, which deletes them, so it keeps
-- what an answer needs of each transaction that the wallet can ask
-- about: the bytes of the transaction, and the amount and the script of
-- each output that it spends, which no later read of the node can give
-- once the blocks are pruned.
--
-- == The design
--
-- A record is numbered as the whole index numbers transactions: its rank
-- in the main chain from the first block ("Haskoin.Indexer.Files.Blocks",
-- @firstTx@), so the address records of the wallet store hold the same
-- numbers as those of the whole index. The record also keeps its index
-- in its block and the position of its first output among the outputs of
-- its block, which the address records name outputs by.
--
-- In the file of records each record starts with its number, 4 bytes
-- most significant first, so that the file is sorted by number and
-- "Haskoin.Indexer.Files.Sorted" finds a record with one read; then the
-- count of the bytes that follow, 4 bytes least significant first, then:
-- its kind (1 byte: 0 a wallet transaction, 1 a spender record), its
-- index in its block, the position of its first output (4 bytes each),
-- the size of its bytes (4) and its bytes, the count of the outputs that
-- it spends (4), and for each, in the order of the inputs, its amount (8)
-- with its script field and its size (4). Numbers are least significant
-- byte first but the first one. The id is not stored: it is the hash of
-- the bytes ('txidOf'), computed when the record is read.
module Haskoin.Indexer.Wallet.Record
  ( RecordKind (..),
    higherKind,
    Record (..),
    recordTx,
    encodeRecord,
    decodeRecord,
    recordSizeAt,
    numberBytes,
  )
where

import Control.Monad (replicateM, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize (Get, Put, decode, getByteString, getWord32be, getWord32le, getWord64le, getWord8, putByteString, putWord32be, putWord32le, putWord64le, putWord8, remaining, runGet, runPut)
import Data.Word (Word32)
import Haskoin.Indexer.Settled.Txs (txidOf)
import Haskoin.Store.Data (Prev (..))
import Haskoin.Transaction.Common (Tx, TxHash)

-- | Why a transaction is kept. No 'Ord': the order of the constructors
-- is the byte of the kind in the file of records, not a rank; the kind
-- that wins when a transaction is both is 'higherKind'.
data RecordKind
  = -- | it pays a watched address or spends an output of one
    WalletTx
  | -- | it spends an output of a wallet transaction, and is not one
    SpenderRecord
  deriving (Eq, Show, Enum, Bounded)

-- | The kind of a transaction that a pass found of one kind and another
-- pass of another: a wallet transaction, if either says so. A spender
-- record becomes a wallet transaction when the key that it pays enters
-- the window.
higherKind :: RecordKind -> RecordKind -> RecordKind
higherKind a b = if a == WalletTx || b == WalletTx then WalletTx else SpenderRecord

-- | A transaction that wallet mode keeps: see the head of the module.
data Record = Record
  { -- | its rank in the main chain
    number :: !Word32,
    -- | its index in its block
    position :: !Word32,
    -- | the position of its first output among the outputs of its block
    firstOutput :: !Word32,
    kind :: !RecordKind,
    txid :: !TxHash,
    -- | its bytes, as its block holds them
    raw :: !ByteString,
    -- | the output that each input spends, in the order of the inputs:
    -- none for a coinbase
    prevs :: ![Prev]
  }
  deriving (Eq, Show)

-- | The transaction of a record, decoded.
recordTx :: Record -> Either String Tx
recordTx record = decode record.raw

-- | The 4 bytes of a number, most significant first: the key of a record
-- in the file of records.
numberBytes :: Word32 -> ByteString
numberBytes = runPut . putWord32be

-- | The bytes of a record in the file of records.
encodeRecord :: Record -> ByteString
encodeRecord record = runPut (putWord32be record.number >> putWord32le (fromIntegral (BS.length body)) >> putByteString body)
  where
    body = runPut $ do
      putWord8 (fromIntegral (fromEnum record.kind))
      mapM_ putWord32le [record.position, record.firstOutput, fromIntegral (BS.length record.raw)]
      putByteString record.raw
      putWord32le (fromIntegral (length record.prevs))
      mapM_ putPrev record.prevs
    putPrev :: Prev -> Put
    putPrev prev = putWord64le prev.value >> putWord32le (fromIntegral (BS.length prev.script)) >> putByteString prev.script

-- | A record from its bytes in the file of records, and its id computed
-- from them. Refused: bytes that are not one whole record.
decodeRecord :: ByteString -> Either String Record
decodeRecord bytes = do
  (number, kind, position, firstOutput, raw, prevs) <- runGet getRecord bytes
  tx <- decode raw
  txid <- txidOf raw tx
  pure Record {number, position, firstOutput, kind, txid, raw, prevs}
  where
    getRecord :: Get (Word32, RecordKind, Word32, Word32, ByteString, [Prev])
    getRecord = do
      number <- getWord32be
      size <- getWord32le
      left <- remaining
      unless (fromIntegral size == left) (fail "a record of the wallet store is not whole")
      kindByte <- getWord8
      kind <- case kindByte of
        0 -> pure WalletTx
        1 -> pure SpenderRecord
        _ -> fail "a record of the wallet store has an unknown kind"
      position <- getWord32le
      firstOutput <- getWord32le
      raw <- getByteString . fromIntegral =<< getWord32le
      count <- getWord32le
      prevs <- replicateM (fromIntegral count) (getWord64le >>= \value -> (\script -> Prev {script, value}) <$> (getByteString . fromIntegral =<< getWord32le))
      pure (number, kind, position, firstOutput, raw, prevs)

-- | The size of the record that starts at an offset of the bytes of the
-- file of records, for "Haskoin.Indexer.Files.Sorted": 0 when its head
-- is cut.
recordSizeAt :: ByteString -> Int -> Int
recordSizeAt bytes at
  | at + 8 > BS.length bytes = 0
  | otherwise = 8 + sum [fromIntegral (BS.index bytes (at + 4 + i)) * 256 ^ i | i <- [0 .. 3]]
