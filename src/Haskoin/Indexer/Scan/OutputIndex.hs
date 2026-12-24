-- |
-- Module      : Haskoin.Indexer.Scan.OutputIndex
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The index of an output in its transaction, in the amount of its record
-- of an address.
--
-- == The problem
--
-- The record of an address names an output by its position among the
-- outputs of its block, which orders them and gives their number in the
-- chain. An answer names it by its index in its transaction: the position
-- less the one of the first output of the transaction, which the file of
-- transactions holds. So each run of near transactions of a page of
-- unspent outputs took two reads, one for the ids and one for that alone.
--
-- == The design
--
-- An amount is below 2^51 satoshis, as all the coins of Bitcoin and of
-- Bitcoin Cash are, and its record has 8 bytes for it. Bits 51 to 61 hold
-- the index plus one, up to index 2,046 ('withIndex'), and 0 for an output
-- after that, whose index comes from the file of transactions as before.
-- Bit 62 is the mark of the tokens ("Haskoin.Indexer.Scan.Tokens"), and
-- bit 63 the one of an unspent output during the first build.
--
-- The scanner kernel sets these bits in the funding record of each output,
-- and "Haskoin.Indexer.Scan.Summary" in the record of each output that a
-- block of the tip spends, so that both records of an output have the same
-- bytes, which a join compares. They then move with the amount, as the
-- mark of the tokens does, and 'Haskoin.Indexer.Scan.Tokens.withoutMark'
-- takes them away. Wallet mode does not set them: it has the transaction
-- of each of its outputs at hand.
--
-- Rejected: the index in the place of the position, which is the number of
-- the output for the file of spenders; 4 more bytes for each output.
module Haskoin.Indexer.Scan.OutputIndex
  ( withIndex,
    indexOf,
  )
where

import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.Word (Word32, Word64)

-- | The amount of a record of an output, with the index of the output in
-- its transaction when it is below 2,047. The amount has no index yet.
withIndex :: Word32 -> Word64 -> Word64
withIndex index amount
  | index < indexBits = amount .|. fromIntegral (index + 1) `shiftL` 51
  | otherwise = amount

-- | The index of an output in its transaction, if the amount of its record
-- holds it.
indexOf :: Word64 -> Maybe Word32
indexOf amount = case fromIntegral (amount `shiftR` 51) .&. indexBits of
  0 -> Nothing
  next -> Just (next - 1)
{-# INLINE indexOf #-}

-- | The 11 bits of the index.
indexBits :: Word32
indexBits = 2047
