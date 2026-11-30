{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Node.HashIndex
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Hashes of 32 bytes in one string of bytes, and the row of each of them
-- found from the hash.
--
-- == The problem
--
-- The map of the chain links a million blocks by the hash of the block
-- before, so it looks a million hashes up. A 'Data.Map.Map' of the hashes
-- takes about 110 bytes for each on the heap, which the garbage collector
-- copies, and its build was most of the 19 seconds that the linking of a
-- mainnet chain took.
--
-- == The design
--
-- The hashes are the rows of a table: hash N is bytes 32 × N to 32 × N +
-- 31 of one string. The index is a hash table with open addressing, in
-- one array of numbers: a slot holds a row, or nothing. The slot of a
-- hash comes from its first 8 bytes, and a hash that finds its slot taken
-- by another goes to the next one. The array has at least twice as many
-- slots as there are hashes, so a search looks at one or two slots. The
-- whole index takes 16 bytes or more for each hash, beside the 32 of the
-- hash.
--
-- A search always compares the 32 bytes, so the first 8 bytes only decide
-- its speed, never its answer. They are evenly spread for the hash of a
-- block or of a transaction.
--
-- A hash that is in the table more than once is found at its first row.
--
-- Everything here is pure: the array is filled in the 'Control.Monad.ST.ST'
-- monad, which nothing outside 'indexHashes' sees.
module Haskoin.Indexer.Node.HashIndex
  ( HashIndex,
    indexHashes,
    hashSize,
    hashAt,
    firstRow,
  )
where

import Control.Monad (forM_, unless)
import Data.Bits (shiftL, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as VUM

-- | Hashes, and the row of each one from the hash.
data HashIndex = HashIndex
  { -- | the hashes one after the other, 32 bytes each
    hashes :: !ByteString,
    -- | The slots: each holds the row of a hash, or 'free'. Their count is
    -- a power of two.
    slots :: !(VU.Vector Int)
  }
  deriving (Eq, Show)

-- | Bytes of a hash.
hashSize :: Int
hashSize = 32

-- | What a slot without a row holds.
free :: Int
free = -1

-- | The index of these hashes, 32 bytes each, one after the other. Bytes
-- after the last whole hash are not a hash.
indexHashes :: ByteString -> HashIndex
indexHashes hashes = HashIndex {hashes, slots}
  where
    count = BS.length hashes `div` hashSize
    slotCount = slotsFor count
    slots = VU.create $ do
      table <- VUM.replicate slotCount free
      forM_ [0 .. count - 1] $ \row ->
        let hash = rowHash hashes row
            -- Takes the first free slot from this one. Stops without a
            -- change at a slot that holds the same hash: its first row
            -- stays.
            place slot = do
              held <- VUM.read table slot
              if held == free
                then VUM.write table slot row
                else unless (rowHash hashes held == hash) (place (next slotCount slot))
         in place (home slotCount hash)
      pure table

-- | The count of slots for a count of hashes: the first power of two that
-- is at least twice the count. Half the slots or more stay free, so a
-- search ends soon, and always ends.
slotsFor :: Int -> Int
slotsFor count = until (>= 2 * count) (* 2) 1

-- | The slot where the search of a hash starts: its first 8 bytes, as a
-- number, modulo the count of slots, which is a power of two.
home :: Int -> ByteString -> Int
home slotCount hash = BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) 0 (BS.take 8 hash) .&. (slotCount - 1)

-- | The slot after a slot, around the end of the array.
next :: Int -> Int -> Int
next slotCount slot = (slot + 1) .&. (slotCount - 1)

-- | The hash of a row of these hashes: a slice of them.
rowHash :: ByteString -> Int -> ByteString
rowHash hashes row = BS.take hashSize (BS.drop (hashSize * row) hashes)

-- | The 32 bytes of the hash of a row. They are a slice of the index, and
-- keep all of it alive: copy them before they are kept without it.
hashAt :: HashIndex -> Int -> ByteString
hashAt index = rowHash index.hashes

-- | The first row that holds these 32 bytes, if one does.
firstRow :: HashIndex -> ByteString -> Maybe Int
firstRow index hash = search (home slotCount hash)
  where
    slotCount = VU.length index.slots
    search slot = case index.slots VU.! slot of
      held
        | held == free -> Nothing
        | hashAt index held == hash -> Just held
        | otherwise -> search (next slotCount slot)
