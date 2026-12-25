{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Rest.Room
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The memory of a block that wallet mode reads through REST, which the
-- next blocks of the same reading use again.
--
-- == The problem
--
-- A block of Bitcoin takes 2 to 4 MB while it is read and checked: its
-- bytes, its spent outputs, and the arrays of its transactions, outputs
-- and inputs. A first sync reads a million blocks. With new arrays for
-- each, the collector must find each array dead before the memory serves
-- again: it finds only at a full collection those that lived through two
-- small ones, as most do. So hundreds of megabytes of dead arrays waited
-- for it; it gave their memory back to the system after each full
-- collection, and the system then cleared each page again for the next
-- blocks (@docs\/design\/wallet\/rest.md@, "The memory of a block").
--
-- == The design
--
-- A t'Room' holds the memory of the five large arrays of one block. Each
-- t'Memory' serves one array after another from its start, and gets larger
-- memory when an array does not fit. A reading of a range takes a room for
-- each block that it reads ahead ('takeRoom') and gives it back once the
-- block was used ('giveRoom'), so it has as many rooms as blocks in memory
-- at once, and the rooms go with it at its end.
--
-- The memory is outside the heap of the collector (@malloc@). In the heap,
-- the rooms would count as live data of the old generation, and the
-- collector takes room for garbage in proportion to that: it lets the
-- generation grow to twice its live data before the next full collection,
-- and keeps three to four times the live data after one. When the rooms
-- of a first sync, about 40 MiB, were in the heap, it was 106 MiB larger
-- (@docs\/design\/wallet\/rest.md@, "The memory of a block").
--
-- A use above 'largestKept' gets memory of its own, in the heap, which the
-- room does not keep: one block of 32 MB of Bitcoin Cash would otherwise
-- leave its size behind in each room until the end of the reading.
--
-- The collector frees the memory of a room, by the finalizer of its pointer,
-- once nothing points to it: after the end of the reading, by an exception
-- too, and after larger memory took its place. No code frees it at a set
-- moment. So a slice of a block that someone kept by mistake keeps the
-- memory alive: it shows wrong bytes, but never memory that is gone, as with
-- memory of the heap. What keeps such a mistake away is
-- t'Haskoin.Indexer.Wallet.Rest.Lent.Lent'.
module Haskoin.Indexer.Wallet.Rest.Room
  ( -- * Memory used again
    Memory,
    newMemory,
    memoryFor,
    largestKept,

    -- * The memory of a block
    Room (..),
    newRoom,

    -- * The rooms of a reading
    Rooms,
    newRooms,
    takeRoom,
    giveRoom,
  )
where

import Control.Exception (mask_)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Word (Word8)
import Foreign.ForeignPtr (ForeignPtr, castForeignPtr, mallocForeignPtrBytes, newForeignPtr)
import Foreign.Marshal.Alloc (finalizerFree, mallocBytes)
import Foreign.Storable (Storable, sizeOf)

-- | Memory for one array after another, of one user at a time: the array
-- of its last use, and the bytes that it has.
newtype Memory = Memory (IORef Held)

data Held = Held !(ForeignPtr Word8) !Int

-- | Memory that holds nothing yet.
newMemory :: IO Memory
newMemory = Memory <$> (mallocForeignPtrBytes 0 >>= \none -> newIORef (Held none 0))

-- | Memory that does not move for so many values, which the use before may
-- have written: the array that the use before got is lost.
memoryFor :: forall a. (Storable a) => Memory -> Int -> IO (ForeignPtr a)
memoryFor (Memory held) count = do
  Held kept room <- readIORef held
  if
    | size <= room -> pure (castForeignPtr kept)
    | size > largestKept -> castForeignPtr <$> mallocForeignPtrBytes size
    | otherwise -> do
        let larger = roomFor size
        new <- mask_ (mallocBytes larger >>= newForeignPtr finalizerFree)
        writeIORef held (Held new larger)
        pure (castForeignPtr new)
  where
    size = count * sizeOf (undefined :: a)

-- | The bytes that a t'Memory' takes for an array that does not fit: the
-- next power of two, from 64 KiB to 'largestKept'. So it grows six times at
-- most, however slowly the blocks of a chain grow, and the memory that it
-- leaves each time waits for the collector. The part of it that no array
-- reaches costs an address, not memory.
roomFor :: Int -> Int
roomFor size = until (>= size) (* 2) (64 * 1024)

-- | The most bytes that a t'Memory' keeps for its next use: 4 MiB. No
-- block of Bitcoin has more than 4,000,000 bytes, and 4 MiB hold the
-- records of 131,072 outputs, more than a block of Bitcoin can have.
largestKept :: Int
largestKept = 4 * 1024 * 1024

-- | The memory of the large arrays of one block: see
-- t'Haskoin.Indexer.Wallet.Rest.Block.CheckedBlock'.
data Room = Room
  { -- | the bytes of the block
    bytes :: !Memory,
    -- | the bytes of its spent outputs
    spentBytes :: !Memory,
    txs :: !Memory,
    outputs :: !Memory,
    inputs :: !Memory
  }

-- | A room that holds no memory yet: the block that is read into a new
-- room, which nobody uses again, is a value like any other.
newRoom :: IO Room
newRoom = Room <$> newMemory <*> newMemory <*> newMemory <*> newMemory <*> newMemory

-- | The rooms of a reading that no block uses now, the last one given
-- back first: its memory is the most likely to be in the processor's
-- caches.
newtype Rooms = Rooms (IORef [Room])

-- | No room yet: 'takeRoom' makes those that are missing.
newRooms :: IO Rooms
newRooms = Rooms <$> newIORef []

-- | A room that no block uses, a new one if there is none.
takeRoom :: Rooms -> IO Room
takeRoom (Rooms free) =
  atomicModifyIORef' free (\case [] -> ([], Nothing); room : rest -> (rest, Just room)) >>= maybe newRoom pure

-- | Gives a room back, for the next block: nothing may read the block that
-- it held any more.
giveRoom :: Rooms -> Room -> IO ()
giveRoom (Rooms free) room = atomicModifyIORef' free (\rooms -> (room : rooms, ()))
