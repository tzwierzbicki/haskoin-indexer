{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE UnboxedTuples #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.KeyTable
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A set of keys of 12 bytes in memory, which answers "is this key in the
-- set" in tens of nanoseconds and makes no value of the heap: the watched
-- address keys of wallet mode ("Haskoin.Indexer.Wallet.Window"), and the
-- ids of its wallet transactions, by their first 12 bytes.
--
-- == The problem
--
-- Wallet mode looks up the key of every output of every block, and of
-- every output that an input spends: billions of lookups over the whole
-- chain of Bitcoin, nearly all of them misses. A lookup that made a value
-- of the heap for each key, as a 'Data.Map.Map' of t'AddressKey' does,
-- would cost more than the read of the block. The window of a wallet of
-- 20 chains has 2 million keys, so the set must also be small.
--
-- == The design
--
-- A key is three words of 32 bits, read from its bytes least significant
-- byte first, wherever the bytes are: in an t'AddressKey', in a block, or
-- in the array of outputs of "Haskoin.Indexer.Wallet.Rest.Block". The set
-- gives each key a __rank__, the order in which it was added, and keeps:
--
-- * the words of each key by rank: 12 bytes a key;
-- * a table of slots, exactly twice as many as the keys (at least 8): a
--   slot is 0 when empty, or the second word of a key in its high 32 bits
--   and its rank plus one in its low 32 bits. A key starts at the slot of
--   its first and third words taken as a hash of 64 bits, brought into
--   the slots by a multiplication and a shift (@startSlot@), and goes to
--   the next slot, past the last to the first, until an empty one (open
--   addressing, linear probing).
--
-- A lookup reads the slots from the start slot of the key until a slot
-- whose high word is the second word of the key, then the first and the
-- third words of that rank: a miss compares one word for each full slot
-- that it passes, about 1.5 of them at a load of one half, mostly in one
-- line of the cache. A key that was added twice has two ranks, both on
-- the path of the key: 'ranksOf' gives every one, which the window needs
-- when two chains derive the same address.
--
-- The words of the keys are sound for a table because the keys are the
-- first bytes of a SHA-256: their first and third words are as good as a
-- hash.
--
-- == The rejected designs
--
-- * A @HashMap@ or a 'Data.Map.Map' of keys: a node and a key on the
--   heap for each, about 80 bytes, and a value made by each lookup.
-- * Slots of 16 bytes holding the whole key: 4.2 MB for a window of
--   100,001 keys at a load of 0.38, against 2.8 MB here (1.6 MB of slots
--   and 1.2 MB of keys), with the same one line of the cache for a miss.
-- * A power of two of slots, at least twice the keys, with a mask in
--   place of @startSlot@: up to twice the slots. On 2026-12-11 a window of
--   3 accounts (600,006 keys) took 24.0 MB with it and 16.8 MB without; a
--   miss took 17 ns with it and 21 ns without, about 30 s of one core over
--   the 7.6 billion lookups of a first sync of Bitcoin. A growth placed
--   every key again in both: 57 to 60 ms for 1,000 keys a chain.
-- * A sorted array searched by halves: 17 reads of memory for each
--   lookup in a window of 100,001 keys, and a copy of the array to add
--   one key.
-- * A kernel in C: the loop in Haskell makes no value of the heap and
--   reads the same memory. On 2026-12-08 a lookup in the outputs of a
--   block took 12 to 13 ns in a window of one chain, hit or miss, and 16
--   ns a hit and 24 ns a miss in one of 20 chains, whose 58 MB do not
--   fit the cache (the benchmark @wallet-index@).
module Haskoin.Indexer.Wallet.KeyTable
  ( KeyTable,
    emptyTable,
    insertKeys,
    insertBytes,
    tableCount,
    tableBytes,
    rankKey,

    -- * The words of a key
    keyWords,
    wordsKey,
    bytesWords,
    vectorWords,
    packKeys,
    unpackKeys,

    -- * Lookups
    firstRank,
    ranksOf,
    memberKey,
  )
where

import Control.Monad (foldM_, forM_)
import Control.Monad.ST (ST, runST)
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe qualified as BS (unsafeIndex)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Word (Word32, Word64, Word8)
import GHC.Exts (Word (W#), timesWord2#)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)

-- | The set: see the head of the module.
data KeyTable = KeyTable
  { count :: !Int,
    -- | three words for each rank
    keys :: !(VS.Vector Word32),
    -- | twice as many slots as keys, at least 8
    slots :: !(VS.Vector Word64)
  }

-- | A set with no key.
emptyTable :: KeyTable
emptyTable = KeyTable {count = 0, keys = VS.empty, slots = VS.replicate 8 0}

-- | How many keys a set holds, counting a key added twice twice.
tableCount :: KeyTable -> Int
tableCount table = table.count

-- | The bytes of memory of the arrays of a set.
tableBytes :: KeyTable -> Int
tableBytes table = 4 * VS.length table.keys + 8 * VS.length table.slots

-- | The words of the key of a rank of a set.
rankKey :: KeyTable -> Int -> (Word32, Word32, Word32)
rankKey table rank = (table.keys VS.! (3 * rank), table.keys VS.! (3 * rank + 1), table.keys VS.! (3 * rank + 2))

-- | The slots for so many keys: exactly twice as many, and at least 8.
-- A count of keys that changes changes the count of slots: each growth
-- places every rank again ('placed').
slotsFor :: Int -> Int
slotsFor n = max 8 (2 * n)

-- | The first slot of the path of a key in so many slots: its first and
-- third words as a hash of 64 bits, times the count of slots, of which
-- the high 64 bits of the product (the range reduction of Lemire), in
-- place of a mask, which needs a power of two of slots. The keys are the
-- first bytes of a SHA-256, so the hash is even.
startSlot :: Int -> Word32 -> Word32 -> Int
startSlot size w0 w2 =
  case ((fromIntegral w2 `shiftL` 32) .|. fromIntegral w0 :: Word, fromIntegral size :: Word) of
    (W# hash, W# count) -> case timesWord2# hash count of (# high, _ #) -> fromIntegral (W# high)
{-# INLINE startSlot #-}

-- | The slot after one, past the last to the first.
nextSlot :: Int -> Int -> Int
nextSlot size i = let j = i + 1 in if j == size then 0 else j
{-# INLINE nextSlot #-}

-- | The set with these keys added, each with the next rank, in the order
-- of the list. A key that the set holds gets a second rank. The table
-- of slots is copied, or made anew when it must grow: a growth of the
-- window adds a thousand keys at a time, and a fold rebuilds the set of
-- the ids of the wallet.
insertKeys :: KeyTable -> [(Word32, Word32, Word32)] -> KeyTable
insertKeys table new
  | null new = table
  | otherwise = runST (appendWords table.keys new >>= placed table)

-- | The set with the keys of strings added, 12 bytes each ('packKeys'),
-- each with the next rank, in their order: 'insertKeys' with no value of
-- the heap for each key. For the window of a start, whose keys come from
-- files: a list of them held 100 bytes a key, and one 'insertKeys' a chain
-- copied the arrays at each chain.
insertBytes :: KeyTable -> [ByteString] -> KeyTable
insertBytes table pieces
  | all BS.null pieces = table
  | otherwise = runST (appendBytes table.keys pieces >>= placed table)

-- | The set of the words of keys that follow those of a set: its slots
-- copied when their count still suits, else made anew, and each new rank
-- placed, in the order of the ranks.
placed :: KeyTable -> VS.Vector Word32 -> ST s KeyTable
placed table keys = do
  let count = VS.length keys `div` 3
      size = slotsFor count
      kept = size == VS.length table.slots
  slots <- if kept then VS.thaw table.slots else VSM.replicate size 0
  forM_ [if kept then table.count else 0 .. count - 1] (place slots size keys)
  KeyTable count keys <$> VS.unsafeFreeze slots

-- | The words of keys after those of an array, in a new array of their
-- exact size. Rejected: @old VS.++ VS.fromList ...@, which the rules of
-- @vector@ fuse into one array of a size not known in advance, grown by
-- doubling: it kept up to as many bytes again (21 MB for 20 chains,
-- measured).
appendWords :: VS.Vector Word32 -> [(Word32, Word32, Word32)] -> ST s (VS.Vector Word32)
appendWords old new = do
  array <- VSM.new (VS.length old + 3 * length new)
  VS.copy (VSM.take (VS.length old) array) old
  forM_ (zip [VS.length old, VS.length old + 3 ..] new) $ \(i, (a, b, c)) ->
    VSM.unsafeWrite array i a >> VSM.unsafeWrite array (i + 1) b >> VSM.unsafeWrite array (i + 2) c
  VS.unsafeFreeze array

-- | The words of keys after those of an array, from strings of 12 bytes a
-- key, in a new array of their exact size.
appendBytes :: VS.Vector Word32 -> [ByteString] -> ST s (VS.Vector Word32)
appendBytes old pieces = do
  let counts = [BS.length piece `div` addressKeySize | piece <- pieces]
  array <- VSM.new (VS.length old + 3 * sum counts)
  VS.copy (VSM.take (VS.length old) array) old
  let write at piece n = do
        let (a, b, c) = bytesWords piece (n * addressKeySize)
        VSM.unsafeWrite array at a >> VSM.unsafeWrite array (at + 1) b >> VSM.unsafeWrite array (at + 2) c
      copyPiece at (piece, count) = forM_ [0 .. count - 1] (\n -> write (at + 3 * n) piece n) >> pure (at + 3 * count)
  foldM_ copyPiece (VS.length old) (zip pieces counts)
  VS.unsafeFreeze array

-- | Puts a rank in the first empty slot of the path of its key.
place :: VSM.MVector s Word64 -> Int -> VS.Vector Word32 -> Int -> ST s ()
place slots size keys rank = go (startSlot size (keys VS.! (3 * rank)) (keys VS.! (3 * rank + 2)))
  where
    slot = (fromIntegral (keys VS.! (3 * rank + 1)) `shiftL` 32) .|. fromIntegral (rank + 1)
    go !i =
      VSM.unsafeRead slots i >>= \case
        0 -> VSM.unsafeWrite slots i slot
        _ -> go (nextSlot size i)

-- | The words of an address key.
keyWords :: AddressKey -> (Word32, Word32, Word32)
keyWords (AddressKey key) = (at 0, at 4, at 8)
  where
    byte i = fromIntegral (SBS.index key i) :: Word32
    at i = byte i .|. (byte (i + 1) `shiftL` 8) .|. (byte (i + 2) `shiftL` 16) .|. (byte (i + 3) `shiftL` 24)

-- | The address key of its words.
wordsKey :: (Word32, Word32, Word32) -> AddressKey
wordsKey (a, b, c) = AddressKey (SBS.pack (concatMap bytesOf [a, b, c]))
  where
    bytesOf w = [fromIntegral (w `shiftR` s) | s <- [0, 8, 16, 24]]

-- | The bytes of keys, 12 a key, in their order: as the file of a chain
-- of the window holds them, and as 'insertBytes' takes them. Built as the
-- list is read: a key that is read is no longer held.
packKeys :: [AddressKey] -> ByteString
packKeys keys = BL.toStrict (BB.toLazyByteString (foldMap (\(AddressKey key) -> BB.shortByteString key) keys))

-- | The keys of bytes that 'packKeys' made, in their order. Made as the
-- list is read: a key that is read is no longer held, so that a pass
-- over 100,000 keys holds none of them.
unpackKeys :: ByteString -> [AddressKey]
unpackKeys bytes = [AddressKey (SBS.toShort (BS.take addressKeySize (BS.drop (i * addressKeySize) bytes))) | i <- [0 .. BS.length bytes `div` addressKeySize - 1]]

-- | The words of the 12 bytes of a string from an offset, which must
-- hold them: not checked.
bytesWords :: ByteString -> Int -> (Word32, Word32, Word32)
bytesWords bytes from = (at from, at (from + 4), at (from + 8))
  where
    byte i = fromIntegral (BS.unsafeIndex bytes i) :: Word32
    at i = byte i .|. (byte (i + 1) `shiftL` 8) .|. (byte (i + 2) `shiftL` 16) .|. (byte (i + 3) `shiftL` 24)
{-# INLINE bytesWords #-}

-- | The words of the 12 bytes of an array of bytes from an offset, which
-- must hold them: not checked.
vectorWords :: VS.Vector Word8 -> Int -> (Word32, Word32, Word32)
vectorWords bytes from = (at from, at (from + 4), at (from + 8))
  where
    byte i = fromIntegral (VS.unsafeIndex bytes i) :: Word32
    at i = byte i .|. (byte (i + 1) `shiftL` 8) .|. (byte (i + 2) `shiftL` 16) .|. (byte (i + 3) `shiftL` 24)
{-# INLINE vectorWords #-}

-- | The first rank of a key in a set, or -1 when the set does not hold
-- it. No value of the heap is made.
firstRank :: KeyTable -> Word32 -> Word32 -> Word32 -> Int
firstRank table w0 w1 w2 = nextRank table w0 w1 w2 (startSlot (VS.length table.slots) w0 w2)
{-# INLINE firstRank #-}

-- | The rank of a key at a slot of its path or after it, and -1 when an
-- empty slot comes first.
nextRank :: KeyTable -> Word32 -> Word32 -> Word32 -> Int -> Int
nextRank table = probe table.slots table.keys (VS.length table.slots)
{-# INLINE nextRank #-}

-- | The loop of 'nextRank', at the top level and with every value that
-- it reads an argument: a local loop that its caller does not call in
-- tail position is a closure, made at each lookup (40 bytes, measured).
probe :: VS.Vector Word64 -> VS.Vector Word32 -> Int -> Word32 -> Word32 -> Word32 -> Int -> Int
probe !slots !keys !size !w0 !w1 !w2 !i
  | slot == 0 = -1
  | fromIntegral (slot `shiftR` 32) == w1 && VS.unsafeIndex keys (3 * rank) == w0 && VS.unsafeIndex keys (3 * rank + 2) == w2 = rank
  | otherwise = probe slots keys size w0 w1 w2 (nextSlot size i)
  where
    slot = VS.unsafeIndex slots i
    rank = fromIntegral (slot .&. 0xffffffff) - 1

-- | Every rank of a key in a set, rising.
ranksOf :: KeyTable -> (Word32, Word32, Word32) -> [Int]
ranksOf table (w0, w1, w2) = go (startSlot size w0 w2) []
  where
    size = VS.length table.slots
    go i found
      | slot == 0 = reverse found
      | fromIntegral (slot `shiftR` 32) == w1 && VS.unsafeIndex table.keys (3 * rank) == w0 && VS.unsafeIndex table.keys (3 * rank + 2) == w2 = go (nextSlot size i) (rank : found)
      | otherwise = go (nextSlot size i) found
      where
        slot = VS.unsafeIndex table.slots i
        rank = fromIntegral (slot .&. 0xffffffff) - 1

-- | Whether a set holds an address key.
memberKey :: KeyTable -> AddressKey -> Bool
memberKey table key = let (a, b, c) = keyWords key in firstRank table a b c >= 0
