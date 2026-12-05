{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Files.Txids
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The file of transaction ids, @txids@: the number of a transaction from
-- its id.
--
-- == The problem
--
-- The wallet asks for a transaction by its id, and inside the index a
-- transaction is a number. The chain has 1.5 billion transactions: their
-- ids in full would take 48 GB, and nothing needs them, because whoever
-- reads a transaction from the block files hashes it and sees whether it
-- is the one that was asked.
--
-- == The format
--
-- One record of 12 bytes for each transaction, sorted by its 12 bytes as
-- unsigned bytes:
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 8    | the first 8 bytes of the id, in the order of the   |
-- |      |      | hash, which is the order of an outpoint: the id as |
-- |      |      | the node prints it ends with them, reversed        |
-- +------+------+----------------------------------------------------+
-- | 8    | 4    | the transaction number, most significant byte      |
-- |      |      | first                                              |
-- +------+------+----------------------------------------------------+
--
-- This is the record that step 5 of the first build sorts, with the sort
-- kernel and a key of 12 bytes: the file is the sorted array as it is.
-- The number has its most significant byte first because the kernel
-- compares bytes.
--
-- The file is a sorted file of "Haskoin.Indexer.Files.Sorted", with the 8
-- bytes of the id as the key: its table of first keys finds the block of
-- an id, and records with the same 8 bytes are in one block.
--
-- == More than one candidate
--
-- Two transactions can share the first 8 bytes of their id, and two
-- coinbase transactions of 2010 have the whole id of two earlier ones. So
-- a lookup gives candidates ('candidates'), and the caller reads each
-- one and compares the id. The candidates come newest first: the first
-- one with the right id is the answer, which is the later of two
-- transactions with the same id, as the node answers.
--
-- For mainnet at height 978,160: 1.49 billion records, 17.9 GB, read one
-- block at a time. Its table of first keys takes 0.06 GB of memory.
module Haskoin.Indexer.Files.Txids
  ( txidSize,
    txidKeySize,
    idPrefix,
    encodeTxid,
    decodeTxid,
    txidKeys,
    sameStarts,
    candidates,
  )
where

import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (fromShort, toShort)
import Data.ByteString.Unsafe (unsafeIndex)
import Data.Serialize (encode)
import Data.Serialize.Get (getWord32be, runGet)
import Data.Serialize.Put (putWord32be, runPut)
import Data.Word (Word32)
import Haskoin.Indexer.Files.Sorted (FirstKeys, Span (..), blockOf, fixedKeys, recordsBelow)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Scan.BuildRecord (IdPrefix (..), idPrefixSize)
import Haskoin.Transaction.Common (TxHash)

-- | Bytes of a record.
txidSize :: Int
txidSize = 12

-- | Bytes of the key of a record: the start of the id.
txidKeySize :: Int
txidKeySize = idPrefixSize

-- | The first 8 bytes of an id, which the file keeps of it.
idPrefix :: TxHash -> IdPrefix
idPrefix = IdPrefix . toShort . BS.take idPrefixSize . encode

-- | The 12 bytes of a record: the start of an id, and the number of its
-- transaction.
encodeTxid :: IdPrefix -> Word32 -> ByteString
encodeTxid (IdPrefix prefix) number = fromShort prefix <> runPut (putWord32be number)

-- | A record from its 12 bytes. Bytes that are fewer are refused.
decodeTxid :: ByteString -> Either String (IdPrefix, Word32)
decodeTxid bytes
  | BS.length bytes < txidSize = Left "a record of the file of transaction ids is cut short"
  | otherwise = (,) (IdPrefix (toShort (BS.take idPrefixSize bytes))) <$> runGet getWord32be (BS.drop idPrefixSize bytes)

-- | The table of first keys of sorted records that are in one string:
-- the whole file, or a part of it, whose tables
-- 'Haskoin.Indexer.Files.Sorted.concatKeys' joins. The order of the
-- records is not checked.
txidKeys :: ByteString -> Either String FirstKeys
txidKeys = fixedKeys txidKeySize txidSize

-- | The transactions of sorted records whose id starts with the 8 bytes
-- of another record: the numbers of each group of such records, rising,
-- in the order of the records. Bytes after the last whole record are
-- not a record.
--
-- The first build asks this of every record of the file, to find the
-- transactions that have the whole id of another one
-- ("Haskoin.Indexer.Build.Replaced"). So a record that differs from the
-- one before it, which is nearly every record, costs a look at one byte
-- of each, the last of the 8: sorted records that follow each other
-- differ there first.
sameStarts :: ByteString -> [[Word32]]
sameStarts records = go 1
  where
    count = BS.length records `div` txidSize
    go :: Int -> [[Word32]]
    go !record
      | record >= count = []
      | sameAsBefore record (idPrefixSize - 1) =
          let end = until (\next -> next >= count || not (sameAsBefore next (idPrefixSize - 1))) (+ 1) (record + 1)
           in map (numberAt records) [record - 1 .. end - 1] : go (end + 1)
      | otherwise = go (record + 1)
    -- Whether a record has the bytes of the record before it, from the
    -- byte at this rank down to the first
    sameAsBefore :: Int -> Int -> Bool
    sameAsBefore record byte =
      unsafeIndex records (record * txidSize + byte) == unsafeIndex records ((record - 1) * txidSize + byte)
        && (byte == 0 || sameAsBefore record (byte - 1))

-- | The numbers of the transactions whose id starts with these 8 bytes,
-- newest first, with one read of the file at most. None, when no id of
-- the file starts so. The caller reads each transaction and compares its
-- id: see the head of the module.
--
-- In the block of the id, a search by halves finds the first record of
-- the 8 bytes ('recordsBelow'), and the others follow it. A list of the
-- records of the block, each compared with the 8 bytes, made the lookup
-- of an id in the settled files take 4.1 µs and 21 kB, against 1.65 µs
-- and 10 kB with the search, on testnet4; on mainnet 4.5 µs against
-- 2.45 µs, with the block in memory (2026-12-05).
candidates :: (Monad m) => FirstKeys -> File m -> IdPrefix -> m (Either String [Word32])
candidates keys file (IdPrefix prefix) = case blockOf keys key of
  Nothing -> pure (Right [])
  Just block -> do
    bytes <- file.range block.offset block.size
    pure $
      if BS.length bytes < block.size
        then Left "the file of transaction ids ends inside a block"
        else Right (newestFirst bytes (recordsBelow txidSize key bytes) [])
  where
    key = fromShort prefix
    -- The numbers of the records of the key from a rank on, each put
    -- before those of the records before it
    newestFirst :: ByteString -> Int -> [Word32] -> [Word32]
    newestFirst bytes !rank found
      | rank < BS.length bytes `div` txidSize && key `BS.isPrefixOf` BS.drop (rank * txidSize) bytes =
          newestFirst bytes (rank + 1) (numberAt bytes rank : found)
      | otherwise = found

-- | The transaction number of the record at a rank of records, from 0.
-- The record must be whole.
numberAt :: ByteString -> Int -> Word32
numberAt records rank = foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral (unsafeIndex records (start + byte))) 0 [0 .. 3]
  where
    start = rank * txidSize + idPrefixSize
