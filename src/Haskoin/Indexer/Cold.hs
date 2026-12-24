{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Cold
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The reads whose bytes are not in the memory of the system, and the wait
-- for many of them in one call.
--
-- == The problem
--
-- The index and the node's files of mainnet take 1,060 GB: most bytes that
-- a question needs are on the drive. A drive of flash answers 100 reads at
-- once in little more time than one, so a question must ask for all it can
-- at once. With a thread for each read that waits, a question of 100
-- transactions made 700 @safe@ calls, each of which hands the core of the
-- runtime from one thread of the system to another: 8 to 15 µs of processor
-- time a read, of which the system needs 3.
--
-- == The design
--
-- A read asks for its bytes in memory only. When they are not there, it
-- does not wait: it says which bytes it misses, a t'ColdRead'. What happens
-- then depends on who asks ('waitFor'):
--
-- * In an attempt of "Sediment.CacheFirst", the exception t'ColdReads'
--   ends the item that asked, and "Haskoin.Indexer.FanOut" goes on with the
--   other items of the question. It then waits for what all of them miss
--   with one call ('readTogether'), and runs the items again, whose earlier
--   reads now come from memory: each is one read further at each round.
-- * Outside an attempt, there is nothing else to do: the read is waited
--   for at once.
--
-- The kernels say it with a status and a list ('untilRead'), and the reads
-- in Haskell through 'positionedFile' and 'readRange'.
--
-- This is for the system that can say what is in memory: Linux, on the
-- usual file systems. Where it cannot, a read ends the attempt as
-- "Sediment.CacheFirst" does, and the items run on threads that wait. So
-- does an item whose bytes leave the memory again and again before it comes
-- to them ('mostRounds').
--
-- Rejected:
--
-- * To tell the system of a missing read (@posix_fadvise@) in the kernel
--   itself. This call can wait, when the queue of the drive is full or when
--   the file system must read where the bytes are, and the kernels are
--   @unsafe@ calls, during which no collection can start.
-- * @io_uring@: many containers and sandboxes forbid it.
module Haskoin.Indexer.Cold
  ( -- * Reads that miss their bytes
    ColdRead (..),
    ColdReads (..),
    waitFor,
    readTogether,

    -- * Kernels
    Asked (..),
    untilRead,
    mostRounds,

    -- * Reads at a place
    positionedFile,
    readRange,
    fillAt,
  )
where

import Control.Exception (Exception, throwIO)
import Control.Monad (forM_, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (createAndTrim)
import Data.Int (Int64)
import Data.Word (Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (Ptr, plusPtr)
import Foreign.Storable (pokeByteOff)
import Sediment.CacheFirst (inMemoryOnly)
import Sediment.CacheFirst qualified as CacheFirst
import Sediment.File (File (..))
import System.Posix.Types (Fd (..))

-- | The bytes that a read did not find in memory. The descriptor may be
-- closed by the time that they are waited for, or name another file: that
-- does no harm, as @cbits\/haskoin_indexer_cold.h@ says.
data ColdRead = ColdRead
  { file :: !Fd,
    offset :: !Int,
    size :: !Int
  }
  deriving (Eq, Show)

-- | What ends an item of a question in an attempt: the reads that it
-- misses, one at least.
newtype ColdReads = ColdReads [ColdRead]
  deriving (Show)

instance Exception ColdReads

-- | Waits for reads, or ends the item that needs them in an attempt: see
-- the head of the module.
waitFor :: [ColdRead] -> IO ()
waitFor reads' = do
  inside <- inMemoryOnly
  if inside then throwIO (ColdReads reads') else readTogether reads'

-- | Brings the bytes of reads to the memory of the system, and returns once
-- they are there: 128 reads a call, all of them at once on the drive. A
-- question that is stopped ends between two calls.
readTogether :: [ColdRead] -> IO ()
readTogether reads' = unless (null reads') $ do
  allocaBytes (24 * count) $ \at -> do
    forM_ (zip [0 ..] now) $ \(rank, ColdRead {file = Fd descriptor, offset, size}) -> do
      let word :: Int -> Int64 -> IO ()
          word field = pokeByteOff at (24 * rank + 8 * field)
      word 0 (fromIntegral descriptor) >> word 1 (fromIntegral offset) >> word 2 (fromIntegral size)
    c_wait at (fromIntegral count)
  readTogether later
  where
    (now, later) = splitAt 128 reads'
    count = length now

-- | What a kernel answers to a call.
data Asked a
  = Answered !a
  | -- | the path in Haskell answers
    Undecided
  | -- | nothing yet: these reads are not in memory
    Cold ![ColdRead]

-- | Asks a kernel until it has what it reads, and waits in between
-- ('waitFor'): its answer, or 'Nothing' for the path in Haskell.
untilRead :: IO (Asked a) -> IO (Maybe a)
untilRead ask = go mostRounds
  where
    go rounds =
      ask >>= \case
        Answered answer -> pure (Just answer)
        Cold reads' | rounds > 0 -> waitFor reads' >> go (rounds - 1)
        _ -> pure Nothing
{-# INLINE untilRead #-}

-- | How many times an item is run again for the reads that it misses. A
-- transaction needs 4 rounds. An item that needs more has its bytes taken
-- from memory while it waits for others, or many reads that depend on each
-- other: it then waits for each read by itself, on a thread of its own. More
-- rounds would only read the same bytes again: with 16, a server held to 200
-- or 300 MB of memory gave 13 to 18 % fewer answers of some lists.
mostRounds :: Int
mostRounds = 6

-- | A file that is read at a place, by any count of threads at once: as
-- 'Sediment.File.positionedFile', with the rule of this module for the
-- bytes that are not in memory.
positionedFile ::
  -- | the name of the file, for the errors
  FilePath ->
  -- | its size in bytes, past which no read gives a byte
  Int ->
  Fd ->
  File IO
positionedFile name fileSize descriptor = File {size = pure fileSize, range}
  where
    range offset count
      | offset < 0 || wanted <= 0 = pure BS.empty
      | otherwise = readRange name descriptor offset wanted
      where
        wanted = min count (fileSize - offset)

-- | At most this count of bytes of an open file from this offset: fewer
-- at the end of the file, and none past it. The path names the file in
-- the errors.
readRange :: FilePath -> Fd -> Int -> Int -> IO ByteString
readRange path descriptor offset count = createAndTrim count (\buffer -> fillAt path descriptor buffer count offset)

-- | Reads at most a count of bytes of an open file from an offset into a
-- buffer, and gives the count read: fewer at the end of the file only. A
-- read may give fewer bytes than it was asked for before the end of the
-- file: only a read that gives none says that the file ends.
fillAt :: FilePath -> Fd -> Ptr Word8 -> Int -> Int -> IO Int
fillAt path descriptor buffer count offset = fill 0
  where
    fill got
      | got == count = pure got
      | otherwise =
          readAt path descriptor (buffer `plusPtr` got) (count - got) (offset + got) >>= \case
            0 -> pure got
            more -> fill (got + more)

-- | 'Sediment.CacheFirst.readAt', which waits for the bytes that are not
-- in memory or ends an attempt; but an attempt ends with the read.
readAt :: FilePath -> Fd -> Ptr Word8 -> Int -> Int -> IO Int
readAt path file@(Fd descriptor) buffer size offset = do
  -- As there: a large copy hands the core over
  let cached = if size <= 65536 then c_cachedRead else c_cachedReadSafe
  got <- cached descriptor buffer (fromIntegral size) (fromIntegral offset)
  if got >= 0
    then pure (fromIntegral got)
    else do
      -- -2 where the system cannot say
      inside <- if got == -1 then inMemoryOnly else pure False
      when inside $ throwIO (ColdReads [ColdRead {file, offset, size}])
      CacheFirst.readAt path file buffer size offset

foreign import ccall unsafe "sediment_cached_read"
  c_cachedRead :: CInt -> Ptr Word8 -> CSize -> Word64 -> IO Int64

foreign import ccall safe "sediment_cached_read"
  c_cachedReadSafe :: CInt -> Ptr Word8 -> CSize -> Word64 -> IO Int64

-- | It waits for the drive.
foreign import ccall safe "haskoin_indexer_cold_wait"
  c_wait :: Ptr Word8 -> CSize -> IO ()
