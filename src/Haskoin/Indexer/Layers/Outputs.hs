{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE UnboxedTuples #-}

-- |
-- Module      : Haskoin.Indexer.Layers.Outputs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The outputs of a transaction read in its bytes, with no decode of the
-- transaction, for the mempool layer ("Haskoin.Indexer.Layers.Mempool").
--
-- == The problem
--
-- The mempool layer keeps each transaction as the bytes that the node
-- gave. A transaction that comes needs the amount and the script of each
-- output that it spends, and an output of the mempool is in the bytes of
-- its parent. A decode of the parent for each child makes a parent of
-- /n/ outputs and its /n/ children cost /n/ times the size of the parent,
-- which itself grows with /n/: on Bitcoin Cash, where the node does not
-- limit the descendants of a transaction, a mempool can hold such a
-- family (@architecture.md@, "The mempool and the node", gives the
-- measures).
--
-- == The design
--
-- 'outputStarts' walks the bytes once, when the transaction comes, and
-- notes where each output starts: 4 bytes for each output. 'outputIn' then
-- reads one output in constant time: its amount, and a copy of its
-- script.
--
-- The walk takes the bytes for a transaction only when they are one whole
-- transaction and nothing more, in the layout that haskoin-core reads
-- ('Haskoin.Transaction.Common.decodeTx'): the version; the marker and the
-- flag of a witness, 0x00 then 0x01, or neither; the inputs; the outputs;
-- with the marker, one stack for each input, of which one at least holds
-- an item; the lock time; and the end of the bytes. Like haskoin-core and
-- Bitcoin Core, it takes each count and length in its shortest form only,
-- and refuses a flag other than 0x01 after the marker but 0x00, which
-- reads as a transaction with no input and no output. So for any bytes of
-- less than 32 MiB, the walk succeeds when haskoin-core decodes the bytes,
-- and only then: haskoin-core also refuses a count or a length above
-- 32 MiB, which such bytes cannot hold. A child then never takes an
-- output from bytes that are not a transaction.
--
-- The walk checks the layout and nothing else: it reads no script, and
-- checks no amount, signature or limit of the network. It is not a
-- validation of the transaction: the node validated it.
--
-- A count is bounded by the bytes left before anything is made for it:
-- an input takes 41 bytes at least, an output 9, an item of a witness 1.
-- Bytes that announce more items than they can hold give 'Nothing' at
-- once. (The table of places grows as the walk goes, by the code of
-- @vector@ 0.13.2, so such a count did not allocate before this bound
-- either: 152 bytes for a count of 2^32 or of 2^60, measured on
-- 2026-12-06.)
module Haskoin.Indexer.Layers.Outputs
  ( Coin (..),
    OutputStarts,
    outputStarts,
    outputIn,
  )
where

import Control.DeepSeq (NFData (..))
import Control.Monad (guard)
import Control.Monad.ST (runST)
import Data.Array.Byte (ByteArray (..))
import Data.Bits (shiftL, (.|.))
import Data.ByteString.Short (ShortByteString (..))
import Data.ByteString.Short qualified as SBS
import Data.Vector.Primitive qualified as VP
import Data.Word (Word32, Word64)
import GHC.Exts (Int (..), copyByteArray#, newByteArray#, unsafeFreezeByteArray#)
import GHC.ST (ST (..))

-- | An output that an input of the mempool spends: its amount and its
-- script, which give the input its value and its address.
data Coin = Coin
  { value :: !Word64,
    script :: !ShortByteString
  }
  deriving (Eq, Show)

instance NFData Coin where
  rnf coin = rnf coin.value `seq` rnf coin.script

-- | Where each output of a transaction starts in its bytes, in the order
-- of the outputs. A transaction is at most 4 MB, so 4 bytes hold a place.
newtype OutputStarts = OutputStarts (VP.Vector Word32)
  deriving (Eq, Show)

-- | Where each output of a transaction starts in its bytes, or 'Nothing'
-- when the bytes are not one whole transaction: see the head of the
-- module.
outputStarts :: ShortByteString -> Maybe OutputStarts
outputStarts bytes = do
  (witness, inputsAt) <- case (SBS.indexMaybe bytes 4, SBS.indexMaybe bytes 5) of
    (Just 0, Just 1) -> Just (True, 6)
    (Just 0, Just flag) -> (False, 4) <$ guard (flag == 0)
    _ -> Just (False, 4)
  (inputCount, firstInput) <- countAt bytes inputsAt 41
  afterInputs <- repeatFrom inputCount (\at -> (+ 4) <$> pastItem (at + 36)) firstInput
  (count, firstOutput) <- countAt bytes afterInputs 9
  let starts = VP.unfoldrN (fromIntegral count) (\at -> (fromIntegral at,) <$> pastItem (at + 8)) firstOutput
  guard (VP.length starts == fromIntegral count)
  afterOutputs <- if count == 0 then Just firstOutput else pastItem (fromIntegral (VP.last starts) + 8)
  afterWitness <- if witness then stacksFrom inputCount afterOutputs else Just afterOutputs
  guard (afterWitness + 4 == SBS.length bytes)
  pure (OutputStarts starts)
  where
    -- Where the item whose length is at an offset ends: a script, or an
    -- item of a witness
    pastItem at = (\(start, size) -> start + size) <$> itemAt bytes at
    -- Where the stacks of a witness end, one for each input. A stack with
    -- no item is the one byte of its count: when the stacks take no more
    -- than a byte each, none holds an item, and haskoin-core refuses them
    stacksFrom stacks at = do
      end <- repeatFrom stacks (\stack -> countAt bytes stack 1 >>= \(items, first) -> repeatFrom items pastItem first) at
      end <$ guard (end - at > fromIntegral stacks)

-- | Where so many items one after the other end, from where the first
-- starts, given where an item ends from where it starts.
--
-- This function and the two below are inlined, the loop of this one
-- included, so that the walk makes no tuple and no 'Maybe' between its
-- steps: measured on 2026-12-06, the walk of a transaction of 1 to 3
-- inputs and outputs then takes 24 ns and allocates 157 bytes, instead
-- of 53 ns and 822 bytes.
{-# INLINE repeatFrom #-}
repeatFrom :: Word64 -> (Int -> Maybe Int) -> Int -> Maybe Int
repeatFrom count itemEnd = go count
  where
    go 0 at = Just at
    go left at = itemEnd at >>= go (left - 1)

-- | The count at an offset of bytes, with the offset after it, when the
-- bytes after it can hold so many items of a least size.
{-# INLINE countAt #-}
countAt :: ShortByteString -> Int -> Int -> Maybe (Word64, Int)
countAt bytes at least = do
  (count, next) <- compactSizeAt bytes at
  guard (count <= fromIntegral ((SBS.length bytes - next) `div` least))
  pure (count, next)

-- | Where the bytes of an item whose length is at an offset start, and
-- how many they are, when the bytes hold them.
{-# INLINE itemAt #-}
itemAt :: ShortByteString -> Int -> Maybe (Int, Int)
itemAt bytes at = do
  (size, start) <- countAt bytes at 1
  pure (start, fromIntegral size)

-- | The output at an index of a transaction, from its bytes and where its
-- outputs start in them, or 'Nothing' past its last output. It reads the
-- amount and copies the script, and nothing else.
outputIn :: ShortByteString -> OutputStarts -> Word32 -> Maybe Coin
outputIn bytes (OutputStarts starts) index = do
  start <- fromIntegral <$> starts VP.!? fromIntegral index
  value <- littleEndianAt bytes start 8
  (at, size) <- itemAt bytes (start + 8)
  pure Coin {value, script = copyOf bytes at size}

-- | The number that the variable length of Bitcoin (@CompactSize@) writes
-- at an offset of bytes, with the offset after it, when it is written in
-- its shortest form, as haskoin-core and Bitcoin Core require it.
{-# INLINE compactSizeAt #-}
compactSizeAt :: ShortByteString -> Int -> Maybe (Word64, Int)
compactSizeAt bytes at =
  SBS.indexMaybe bytes at >>= \case
    0xfd -> wide 2 0xfd
    0xfe -> wide 4 0x10000
    0xff -> wide 8 0x100000000
    small -> Just (fromIntegral small, at + 1)
  where
    wide count least = do
      number <- littleEndianAt bytes (at + 1) count
      guard (number >= least)
      pure (number, at + 1 + count)

-- | The number of so many bytes at an offset, the lowest byte first.
littleEndianAt :: ShortByteString -> Int -> Int -> Maybe Word64
littleEndianAt bytes at count = do
  guard (at >= 0 && at + count <= SBS.length bytes)
  pure (go (count - 1) 0)
  where
    go k total
      | k < 0 = total
      | otherwise = go (k - 1) (total `shiftL` 8 .|. fromIntegral (SBS.index bytes (at + k)))

-- | A copy of so many bytes from an offset, which the caller checked: what
-- @cloneByteArray@ of the package primitive does, which the indexer does
-- not depend on. @Data.ByteString.Short.drop@ would copy all the bytes
-- after the offset first.
copyOf :: ShortByteString -> Int -> Int -> ShortByteString
copyOf (ShortByteString (ByteArray from)) (I# at) (I# count) =
  runST $ ST $ \s -> case newByteArray# count s of
    (# s1, to #) -> case unsafeFreezeByteArray# to (copyByteArray# from at to 0# count s1) of
      (# s2, frozen #) -> (# s2, ShortByteString (ByteArray frozen) #)
