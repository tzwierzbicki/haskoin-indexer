{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Scan.Reference
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The scan of a block, written the slow and plain way: the definition of
-- the right answer for the scanner kernel in C.
--
-- == The problem
--
-- The scanner kernel ("Haskoin.Indexer.Kernel.Scan") walks the bytes of a
-- block without building a value, and hashes ranges of the block to get
-- the ids. It is fast, and a mistake in it would be silent. This module
-- does the same work with the decoder of haskoin-core: it builds every
-- transaction, asks haskoin-core for its id, and writes it again to count
-- its bytes without the witness. A test gives both the same blocks and
-- demands the same answer.
--
-- == What is a block here
--
-- Bytes are a block when haskoin-core decodes them as a header, a count
-- and that many transactions, with nothing left, and when also:
--
-- * the count is the one that the caller expects, and is not 0;
-- * every transaction has an input and an output, which
--   @CheckTransaction@ of Bitcoin Core demands;
-- * the merkle tree has no two equal nodes side by side, which
--   @CheckBlock@ of Bitcoin Core demands (CVE-2012-2459);
-- * the amounts of the outputs sum in 64 bits.
--
-- The node writes no block to its files that fails one of these, so they
-- cost nothing, and they make the answer of a scan a fact about a block,
-- not about bytes that only look like one. No other rule of Bitcoin is
-- checked.
--
-- == When to use it
--
-- In tests, and nowhere else: it is tens of times slower than the kernel
-- and builds every value of the block. It is in the library, and not in
-- the tests, because it is the specification of the kernel.
module Haskoin.Indexer.Scan.Reference
  ( scanBlock,
  )
where

import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize (Get, encode, get, runGetState)
import Data.Vector.Storable qualified as VS
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHeader)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Indexer.Scan.Record
import Haskoin.Network.Common (VarInt (..), maxListSize)
import Haskoin.Transaction.Common (Tx (..), TxOut (..), txHash)

-- | The scan of the bytes of one block that must have this count of
-- transactions, or why the bytes are not such a block.
scanBlock :: Int -> ByteString -> Either String BlockScan
scanBlock expected bytes = do
  (_, afterHeader) <- runGetState (get :: Get BlockHeader) bytes 0
  (VarInt count, afterCount) <- runGetState get afterHeader 0
  when (count > maxListSize) $ Left "the count of transactions is above the largest of Bitcoin Core"
  unless (count > 0 && toInteger count == toInteger expected) $
    Left ("the block has " <> show count <> " transactions, not " <> show expected)
  (placed, rest) <- transactions expected (BS.length bytes - BS.length afterCount) afterCount
  unless (BS.null rest) $ Left "bytes follow the last transaction"
  let txs = map snd placed
      total = sum [toInteger output.value | tx <- txs, output <- tx.outputs]
  when (any (null . (.inputs)) txs) $ Left "a transaction has no input"
  when (any (null . (.outputs)) txs) $ Left "a transaction has no output"
  when (total > toInteger (maxBound :: Word64)) $ Left "the amounts do not sum in 64 bits"
  merkleRoot <- buildMerkleRoot (map txHash txs)
  let records = map (uncurry record) placed
  pure
    BlockScan
      { txs = VS.fromList records,
        merkleRoot,
        amount = fromInteger total,
        baseSize = BS.length bytes - BS.length afterCount + sum (map (.baseSize) records),
        inputCount = sum (map (.inputCount) records),
        outputCount = sum (map (.outputCount) records)
      }

-- | This count of transactions from the start of the bytes, each with
-- its offset and its size in the block, and the bytes after them. The
-- size of a transaction is what the decoder took, not what an encoder
-- would write.
transactions :: Int -> Int -> ByteString -> Either String ([((Int, Int), Tx)], ByteString)
transactions 0 _ bytes = Right ([], bytes)
transactions count offset bytes = do
  (tx, rest) <- runGetState get bytes 0
  let size = BS.length bytes - BS.length rest
  (later, end) <- transactions (count - 1) (offset + size) rest
  pure (((offset, size), tx) : later, end)

-- | The record of a transaction from its place and its value. Its size
-- without the witness is the size of the transaction written without it.
record :: (Int, Int) -> Tx -> TxRecord
record (offset, size) tx =
  TxRecord
    { txid = txHash tx,
      offset,
      size,
      baseSize = BS.length (encode (tx {witness = []} :: Tx)),
      inputCount = length tx.inputs,
      outputCount = length tx.outputs
    }
