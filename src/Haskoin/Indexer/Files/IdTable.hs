{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Files.IdTable
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The table of ids, @ids.dat@: the whole id of each settled transaction,
-- by its number.
--
-- == The problem
--
-- Inside the index a transaction is a number. Many answers give ids: the
-- transactions of an address, the transactions of a block, the spender of
-- an output. The file of ids ("Haskoin.Indexer.Files.Txids") goes the
-- other way, from an id to the numbers whose ids start with its first 8
-- bytes, and keeps no more of an id. Without this table, the id of a
-- number is the double SHA-256 of the transaction: a read of the file of
-- transactions, a read of the block file, and a hash for each id. On
-- testnet4 that made three answers slower than haskoin-store, which keeps
-- the ids (@docs\/design\/http.md@, "Against haskoin-store"): a page of 200,000
-- transactions of an address, the ids of a large block, and the spenders
-- of a transaction with many spent outputs.
--
-- == The format
--
-- A flat array: the record of transaction N is the 32 bytes at offset 32
-- × N, its id in the byte order of the hash, which is the order of an
-- outpoint; the id as the node prints it is these bytes reversed. The
-- start of a record is the key of the transaction in the file of ids.
-- The record has no number, so the order of the bytes of the processor
-- does not matter. This is the layout of
-- t'Haskoin.Indexer.Scan.BuildRecord.WholeId' as the scanner kernel fills
-- it, so step 2 of the first build writes its arrays to the file as they
-- are, and a fold appends the ids that the tip layer keeps.
--
-- The id of one transaction is one read of 32 bytes, and the ids of the
-- transactions of a block one read, since a block has numbers that follow
-- each other. The ids of numbers near each other, as the transactions of
-- an address often are, are one read too, of the records between them.
--
-- For mainnet at height 978,160: 1.49 billion transactions, 47.7 GB. It
-- is the one file of the index that keeps whole hashes, against the rule
-- that a hash is a short prefix: @docs\/design\/choices.md@, "Why these choices",
-- says why, and what it costs.
--
-- == What is not checked
--
-- The file has no checksum. The first build writes ids that the merkle
-- root of each block proved, and a fold the ids of the same scan. A read
-- gives the 32 bytes that are there: a damaged byte gives a wrong id, as
-- a damaged number of the history of an address gives a wrong
-- transaction. A check on each read would read the transaction from the
-- block file and hash it, the work that this table saves.
module Haskoin.Indexer.Files.IdTable
  ( idRecordSize,
    idRecordOffset,
    decodeIdRecord,
    readIds,
    readIdBytes,
  )
where

import Data.ByteString qualified as BS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Crypto.Hash (hash256FromBytes)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Transaction.Common (TxHash (..))
import Text.Printf (printf)

-- | Bytes of a record.
idRecordSize :: Int
idRecordSize = 32

-- | Where the record of a transaction number starts in the file.
idRecordOffset :: Word32 -> Int
idRecordOffset number = idRecordSize * fromIntegral number

-- | The id of a record, from its 32 bytes. Bytes that are fewer are
-- refused.
decodeIdRecord :: BS.ByteString -> Either String TxHash
decodeIdRecord bytes
  | BS.length bytes < idRecordSize = Left "a record of the table of ids is cut short"
  | otherwise = maybe (Left "a record of the table of ids does not decode") (Right . TxHash) (hash256FromBytes (BS.take idRecordSize bytes))

-- | The records of so many transactions that follow each other, from a
-- number, with one read: 32 bytes each, as an answer that lists the ids
-- of a block writes them, with no value for each id. Refused: numbers at
-- or above the count of settled transactions, and a file that ends
-- before their records do.
readIdBytes ::
  (Monad m) =>
  File m ->
  -- | the count of the settled transactions
  Word32 ->
  -- | the first number
  Word32 ->
  -- | how many
  Int ->
  m (Either String BS.ByteString)
readIdBytes file count first many
  | many < 0 || fromIntegral first + many > fromIntegral count = pure (Left (printf "it has no record for transaction %d, and the index settles %d" (fromIntegral first + many - 1) count))
  | otherwise = whole <$> file.range (idRecordOffset first) (idRecordSize * many)
  where
    whole bytes
      | BS.length bytes < idRecordSize * many = Left "the table of ids ends before the record of a settled transaction"
      | otherwise = Right bytes

-- | The ids of transactions whose numbers lie near each other, in the
-- order of the numbers, with one read of the records from the lowest
-- number to the highest. Only the records of the numbers are decoded:
-- the records between them are read and left. Refused: a number at or
-- above the count of settled transactions, which the manifest holds. A
-- fold that did not complete can have left records past it, which are
-- not part of the index.
readIds ::
  (Monad m) =>
  File m ->
  -- | the count of the settled transactions
  Word32 ->
  [Word32] ->
  m (Either String [TxHash])
readIds file count numbers = case numbers of
  [] -> pure (Right [])
  _
    | highest >= count -> pure (Left (printf "it has no record for transaction %d, and the index settles %d" highest count))
    | otherwise -> decodeEach <$> file.range (idRecordOffset lowest) (idRecordSize * records)
  where
    lowest = minimum numbers
    highest = maximum numbers
    records = fromIntegral (highest - lowest) + 1
    decodeEach bytes
      | BS.length bytes < idRecordSize * records = Left "the table of ids ends before the record of a settled transaction"
      | otherwise = idsIn bytes
    -- Every record is in the bytes now, so each id decodes, and the ids
    -- decode as they are used: a page of 200,000 transactions so holds
    -- the bytes of its runs and an array of its numbers until its answer
    -- is written, and not a list of ids that each collection of the
    -- young heap copied
    idsIn bytes = let !kept = VU.fromList numbers in Right (map (idAt bytes) (VU.toList kept))
    idAt bytes number = case hash256FromBytes (BS.take idRecordSize (BS.drop (idRecordOffset (number - lowest)) bytes)) of
      Just hash -> TxHash hash
      Nothing -> error "Haskoin.Indexer.Files.IdTable.readIds: a record of 32 bytes is not an id"
