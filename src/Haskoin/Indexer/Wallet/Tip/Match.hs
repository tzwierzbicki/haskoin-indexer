{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Tip.Match
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The match kernel in C, @cbits\/haskoin_indexer_match.c@: whether a
-- block of wallet mode holds a key of the wallet, asked of the tables of
-- its keys for the whole block in one call. The pass of
-- "Haskoin.Indexer.Wallet.Tip" asks it first, and reads the block
-- transaction by transaction only when it says that the block may hold
-- one.
--
-- == The problem
--
-- The pass asks of each output, and of each output that an input
-- spends, whether the window watches its key, and of each input whether
-- it spends an output of a wallet transaction, by the first 12 bytes of
-- the id ('Haskoin.Indexer.Wallet.KeyTable.firstRank'): about 30,000
-- questions for a late block of Bitcoin, nearly every answer no. One by
-- one in Haskell they took 1.65 ms a block on blocks 856,000 to 897,000
-- of mainnet, in the one thread that applies the blocks, the limit of a
-- first sync then: 66 s of the 119 s that this thread was busy there, and
-- about 1,000 s of the 2,511 s of a first sync of Bitcoin.
--
-- == The design
--
-- 'blockMatch' is a test before the pass, not a second pass: it says
-- 'NoMatch' only when no output and no spent output with a key has a key
-- of the window, and no input has the first 12 bytes of its outpoint in
-- a table of ids, and 'MayMatch' otherwise. These are the lookups of the
-- pass, on the same bytes, so the pass finds nothing in a block of
-- 'NoMatch' ('Haskoin.Indexer.Wallet.Tip.passBlock' proves it), and the
-- pass itself does not change: the whole script, the wallet transactions
-- of the block itself and the kinds stay in Haskell.
--
-- The kernel reads the tables as they are in memory, with the filter of
-- each ("Haskoin.Indexer.Wallet.KeyTable", "The filter"), in groups of
-- 32 keys: the filter of each, with no branch, then the slots only of
-- those that pass. The C header says why. Measured on 2026-12-12 on 16
-- blocks of mainnet from heights 478,000 to 895,003, against a window of
-- the 3 accounts of the test wallet of BIP 39 (600,000 keys) and tables
-- of 1,000 and 50 ids, in a program apart built with @-O2@, the median
-- of 101 calls, one core, two runs:
--
-- * the pass of these blocks with no key of the wallet, before: 358 to
--   716 µs a block with the block and the tables in the cache of the
--   processor, 747 to 1,489 µs with every cache emptied before each
--   call;
-- * the pass now, this test alone for these blocks: 42 to 79 µs, and 209
--   to 374 µs with every cache emptied; 144 to 251 µs with the caches
--   emptied but for the filters and the tables of ids, which each block
--   reads, so that a sync keeps them in the cache;
-- * the keys that pass the filter of the window: 34 to 264 a block, 1,881
--   of 214,119 (0.9 %).
--
-- Rejected:
--
-- * A call for each key: a call costs more than a lookup.
-- * The same loops with no filter: the window of 3 accounts has 9.6 MB
--   of slots, and a lookup is a branch that the processor cannot guess.
--   130 to 270 µs a block in the cache, 280 to 500 µs without; with the
--   reads of a group ahead, 10 % less.
-- * The slots of the tables of ids read with no branch, 8 slots a key:
--   a key whose 8 slots hold no empty one, about 1 in 50, sends its
--   whole group of 32 to the slots: 2 to 3 times slower than the filter.
-- * A filter of a fixed size, one bit for each of 2^23 hashes: a
--   wallet of 20 chains, 2 million keys, would pass 1 key in 7, and a
--   wallet of one chain hold 1 MB for 100,000 keys.
--
-- Measured, not taken: the test on the key sets that the readers sort
-- ("Haskoin.Indexer.Wallet.Tip.KeySets"), with the first 12 bytes of
-- the outpoints in a third set, sorted in the reader too, read 12 bytes
-- a key one after the other where this test reads the records of 32 and
-- 40 bytes and the outpoints all over the block: in a program of the
-- first designs, 50 to 100 µs a block with the caches emptied but for
-- the filters, against 125 to 190 µs for this test. It needs a set more in each
-- reader, and the second caller of the pass, which reads a block of the
-- tip layer again, has no sorted sets.
--
-- == The foreign call
--
-- The call is @safe@: a block of 32 MB of Bitcoin Cash has hundreds of
-- thousands of keys, and the call must not hold the other threads at a
-- collection. So every pointer that it gets is to memory that the
-- collector does not move: storable vectors, the bytes of the block, and
-- the tables written with 'allocaBytes'.
module Haskoin.Indexer.Wallet.Tip.Match
  ( Match (..),
    blockMatch,
  )
where

import Control.DeepSeq (NFData (..), rwhnf)
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Word (Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (pokeByteOff)
import Haskoin.Indexer.Wallet.KeyTable (KeyTable, tableArrays)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock (..))
import System.IO.Unsafe (unsafePerformIO)

-- | What the kernel says of a block against the tables of the wallet.
data Match
  = -- | No output and no spent output with a key has a key of the
    -- window, and no input has the first 12 bytes of its outpoint in a
    -- table of ids.
    NoMatch
  | -- | A key of the block is in a table, or the kernel cannot tell: a
    -- table that is not well formed, or an outpoint past the end of the
    -- block, which the checks of a block leave none of.
    MayMatch
  deriving (Eq, Show)

instance NFData Match where
  rnf = rwhnf

-- | Whether a block may hold a key of the window, or spend from a
-- transaction whose first 12 bytes of id a table of ids holds: see the
-- head of the module.
blockMatch :: KeyTable -> [KeyTable] -> CheckedBlock -> Match
blockMatch window ids block = unsafePerformIO $
  withTables (window : ids) $ \tables ->
    VS.unsafeWith (VS.unsafeCast block.outputs :: VS.Vector Word8) $ \outputs ->
      VS.unsafeWith (VS.unsafeCast block.inputs :: VS.Vector Word8) $ \inputs ->
        unsafeUseAsCStringLen block.bytes $ \(bytes, size) -> do
          status <-
            c_match
              tables
              (tables `plusPtr` tableSize)
              (fromIntegral (length ids))
              outputs
              (fromIntegral (VS.length block.outputs))
              inputs
              (fromIntegral (VS.length block.inputs))
              (castPtr bytes)
              (fromIntegral size)
          -- HASKOIN_INDEXER_MATCH_NONE; FOUND and UNSURE both send the
          -- block to the pass
          pure (if status == 0 then NoMatch else MayMatch)

-- | The bytes of @struct haskoin_indexer_match_table@: six words.
tableSize :: Int
tableSize = 48

-- | Tables one after the other as the C header gives them, for the time
-- of an action: the pointers of their arrays, then the count of the
-- slots, of the keys and of the words of the filter, at bytes 0 to 40,
-- the places that @haskoin_indexer_match.c@ asserts.
withTables :: [KeyTable] -> (Ptr Word8 -> IO a) -> IO a
withTables tables action = allocaBytes (tableSize * length tables) $ \structs -> go structs (zip [0 ..] tables)
  where
    go structs [] = action structs
    go structs ((n, table) : rest) =
      let (slots, keys, bits) = tableArrays table
          at = structs `plusPtr` (tableSize * n)
       in VS.unsafeWith slots $ \slotsAt -> VS.unsafeWith keys $ \keysAt -> VS.unsafeWith bits $ \bitsAt -> do
            pokeByteOff at 0 slotsAt
            pokeByteOff at 8 keysAt
            pokeByteOff at 16 bitsAt
            pokeByteOff at 24 (fromIntegral (VS.length slots) :: Word64)
            pokeByteOff at 32 (fromIntegral (VS.length keys `div` 3) :: Word64)
            pokeByteOff at 40 (fromIntegral (VS.length bits) :: Word64)
            go structs rest

-- | @haskoin_indexer_match_block@: answers a status of the C header.
foreign import ccall safe "haskoin_indexer_match_block"
  c_match :: Ptr Word8 -> Ptr Word8 -> CSize -> Ptr Word8 -> CSize -> Ptr Word8 -> CSize -> Ptr Word8 -> CSize -> IO CInt
