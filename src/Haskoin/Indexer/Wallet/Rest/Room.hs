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
-- t'Memory' grows to the largest array that it served, and serves the
-- next one from its start: nothing is allocated for a block that fits. A
-- reading of a range takes a room for each block that it reads ahead
-- ('takeRoom') and gives it back once the block was used ('giveRoom'), so
-- it has as many rooms as blocks in memory at once, and the rooms go with
-- it at its end.
--
-- A use above 'largestKept' gets memory of its own, which the room does
-- not keep: one block of 32 MB of Bitcoin Cash would otherwise leave its
-- size behind in each room until the end of the reading.
--
-- The memory is of the collector, pinned, and not of the C heap: a room
-- that nothing holds any more is freed with no action to run, also after
-- an exception, and bytes that someone kept by mistake after the room was
-- given back are wrong, but never memory that is gone. What keeps such a
-- mistake away is t'Haskoin.Indexer.Wallet.Rest.Lent.Lent'.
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

import Control.Monad (when)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Word (Word8)
import Foreign.ForeignPtr (ForeignPtr, castForeignPtr, mallocForeignPtrBytes)
import Foreign.Storable (Storable, sizeOf)

-- | Memory for one array after another, of one user at a time: the array
-- of its last use, and the bytes that it has.
newtype Memory = Memory (IORef Held)

data Held = Held !(ForeignPtr Word8) !Int

-- | Memory that holds nothing yet.
newMemory :: IO Memory
newMemory = Memory <$> (mallocForeignPtrBytes 0 >>= \none -> newIORef (Held none 0))

-- | Pinned memory for so many values, which the use before may have
-- written: the array that the use before got is lost.
memoryFor :: forall a. (Storable a) => Memory -> Int -> IO (ForeignPtr a)
memoryFor (Memory held) count = do
  Held kept room <- readIORef held
  if size <= room
    then pure (castForeignPtr kept)
    else do
      new <- mallocForeignPtrBytes size
      when (size <= largestKept) (writeIORef held (Held new size))
      pure (castForeignPtr new)
  where
    size = count * sizeOf (undefined :: a)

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
