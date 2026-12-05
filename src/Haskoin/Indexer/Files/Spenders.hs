{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Files.Spenders
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The file of spenders, @spenders.dat@: for each output of the settled
-- blocks, the transaction that spends it.
--
-- == The problem
--
-- The wallet reads the spender of an output to find a payment in
-- conflict, and to refuse a sweep of a coin that is spent. A transaction
-- names the outputs that it spends, and nothing in the chain goes the
-- other way.
--
-- == The format
--
-- A flat array: the record of output number N is the 4 bytes at offset 4
-- × N. The output number is the number of the first output of its block,
-- from the table of blocks, plus the position of the output in the block
-- ('Haskoin.Indexer.Files.Blocks.outputNumber'). So the spenders of all
-- the outputs of a block, or of a transaction, are one range of the file
-- and one read.
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 4    | the transaction number of the spender, or          |
-- |      |      | @ffffffff@ for an output that nothing spends       |
-- +------+------+----------------------------------------------------+
--
-- The number has its least significant byte first, on every machine, as
-- the numbers of the other flat files.
--
-- The record holds the transaction and not its input. The answer wants
-- the index of the input too: whoever builds it reads the bytes of the
-- spender in its block file and walks its inputs to find the one that
-- spends the output ('Haskoin.Indexer.Settled.Txs.spendersFrom'). The id
-- of the spender comes from the table of ids, @ids.dat@, with no read of
-- the spender. The index of the input in the record, 2 bytes more for
-- each output (8.1 GB on mainnet), would spare that read, the read of
-- the place of the spender in @txs.dat@, and the walk, which stops at
-- the input since 2026-12-05. On mainnet they took 14 µs of the 42 µs of
-- a whole answer of one recent transaction with the files in memory, and
-- 26 µs of 59 µs for transactions at random heights; with the pages
-- dropped first, 79 to 135 µs of 404 to 536 µs, at the median.
--
-- == The one file that is written in place
--
-- A fold writes the spender of each old output that its blocks spend, at
-- the place of the output. If the indexer stops before the manifest is
-- replaced, such a record names a transaction that is not settled: its
-- number is at or above the count of settled transactions of the
-- manifest. 'decodeSpender' reads such a number as no spender, so the
-- file is right with the old manifest and with the new one. Transaction
-- number @ffffffff@ is never used, since the count that follows it does
-- not fit in 4 bytes.
--
-- For mainnet at height 978,160: 4.04 billion outputs, 16.2 GB. The file
-- is read at a place and never held in memory.
module Haskoin.Indexer.Files.Spenders
  ( spenderSize,
    spenderOffset,
    noSpender,
    encodeSpender,
    decodeSpender,
    decodeSpenders,
    readSpenders,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize.Get (getWord32le, runGet)
import Data.Serialize.Put (putWord32le, runPut)
import Data.Word (Word32, Word64)
import Haskoin.Indexer.Node.BlockFiles (File (..))

-- | Bytes of a record.
spenderSize :: Int
spenderSize = 4

-- | Where the record of an output number starts in the file.
spenderOffset :: Word64 -> Int
spenderOffset output = spenderSize * fromIntegral output

-- | What a record holds for an output that nothing spends.
noSpender :: Word32
noSpender = maxBound

-- | The 4 bytes of a record: the number of the spender, or 'Nothing'.
encodeSpender :: Maybe Word32 -> ByteString
encodeSpender = runPut . putWord32le . maybe noSpender id

-- | The spender of an output from the 4 bytes of its record. A number at
-- or above the count of settled transactions is no spender: see the head
-- of the module. Bytes that are fewer are refused.
decodeSpender ::
  -- | the count of the settled transactions
  Word32 ->
  ByteString ->
  Either String (Maybe Word32)
decodeSpender count bytes
  | BS.length bytes < spenderSize = Left "a record of the file of spenders is cut short"
  | otherwise = settled <$> runGet getWord32le bytes
  where
    settled spender = if spender < count then Just spender else Nothing

-- | The spenders of outputs that follow each other, from their records
-- one after the other. Bytes that are not whole records are refused.
decodeSpenders :: Word32 -> ByteString -> Either String [Maybe Word32]
decodeSpenders count bytes
  | BS.null bytes = Right []
  | otherwise = (:) <$> decodeSpender count bytes <*> decodeSpenders count (BS.drop spenderSize bytes)

-- | The spenders of a run of outputs, with one read.
readSpenders ::
  (Monad m) =>
  File m ->
  -- | the count of the settled transactions
  Word32 ->
  -- | the number of the first output
  Word64 ->
  -- | how many outputs
  Int ->
  m (Either String [Maybe Word32])
readSpenders file count first outputs = do
  bytes <- file.range (spenderOffset first) (spenderSize * outputs)
  pure $
    if BS.length bytes < spenderSize * outputs
      then Left "the file of spenders ends before the last output that was asked"
      else decodeSpenders count bytes
