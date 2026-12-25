{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Build.BucketRecords
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The bucket files of step 2 of the first build, written and read: step 2
-- adds full buffers of records to them, and steps 3 and 4 read the
-- records back.
--
-- A bucket file is chunks ("Haskoin.Indexer.Kernel.Chunk"), one after the
-- other, each the records of one buffer of one task. So the size of a
-- file does not say how many records it holds: the writer counts them,
-- and the marker of step 2 has both, for each file.
--
-- == Why a file is read by parts
--
-- A step that needs the records of a file in memory would hold its bytes
-- too if it read the file whole. 'readRecords' reads a part of the file at
-- a time, and decodes it to where the caller wants the records: step 4 to
-- the array that it sorts, step 3 to a small one that it joins at once.
module Haskoin.Indexer.Build.BucketRecords
  ( -- * The writer
    BucketWriter,
    withBucketWriter,
    appendRecords,
    chunkMemory,
    writtenBuckets,
    syncWriter,

    -- * The reader
    readRecords,
    partBytes,
    mostRecords,
    ReadCost (..),
  )
where

import Control.Exception (bracket)
import Control.Monad (forM)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Vector qualified as V
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word8)
import Foreign.Ptr (Ptr, plusPtr)
import Haskoin.Indexer.Build.ScanFiles (RecordKind, ScanFolders, bucketFile, kindFolder, kinds, recordSize)
import Haskoin.Indexer.Kernel.Chunk (Decoded (..), chunkRoom, decodeChunks, encodeChunk)
import Sediment.Buckets (BucketFiles, appendTo, bucketSizes, closeBuckets, createBuckets, syncBuckets)
import Sediment.Drive (readPart, timed, withPartReader)
import Text.Printf (printf)

-- | The bucket files of one kind, open, with the count of the records of
-- each. Several threads may write at once.
data BucketWriter = BucketWriter
  { kind :: !RecordKind,
    files :: !BucketFiles,
    counts :: !(V.Vector (IORef Int))
  }

-- | Runs an action with new files for this count of buckets of a kind,
-- and closes them.
withBucketWriter :: ScanFolders -> RecordKind -> Int -> (BucketWriter -> IO a) -> IO a
withBucketWriter folders kind buckets action =
  bracket (createBuckets (kindFolder folders kind) (map (bucketFile folders kind) [0 .. buckets - 1])) closeBuckets $ \files -> do
    counts <- V.replicateM buckets (newIORef 0)
    action BucketWriter {kind, files, counts}

-- | The most records of a chunk of a bucket file. A reader holds a chunk
-- whole, so this bounds what it needs whatever the buffers of step 2 were:
-- the largest buffer that step 2 plans has as many history records, and
-- fewer of the other kinds.
mostRecords :: Int
mostRecords = 16384

-- | The bytes that 'appendRecords' needs to encode chunks in, for buffers
-- of this count of bytes: about 1.2 times those of a buffer.
chunkMemory :: Int -> Int
chunkMemory bufferBytes = maximum [chunkRoom kind (max 1 (min mostRecords (bufferBytes `div` recordSize kind))) | kind <- kinds]

-- | Adds the records of a buffer at the end of the file of their bucket,
-- as one chunk, or as several when they are more than 'mostRecords'. The
-- first pointer is to 'chunkMemory' bytes, which only this call uses.
-- Gives the seconds that the kernel took.
appendRecords :: BucketWriter -> Ptr Word8 -> Int -> Ptr Word8 -> Int -> IO Double
appendRecords writer chunk bucket bytes size = do
  times <- forM [0, mostRecords .. count - 1] $ \from -> do
    (written, time) <- timed (encodeChunk writer.kind (bytes `plusPtr` (recordSize writer.kind * from)) (min mostRecords (count - from)) chunk)
    appendTo writer.files bucket chunk written
    pure time
  atomicModifyIORef' (writer.counts V.! bucket) (\before -> (before + count, ()))
  pure (sum times)
  where
    count = size `div` recordSize writer.kind

-- | The records that each file has, and its bytes.
writtenBuckets :: BucketWriter -> IO (VU.Vector Int, VU.Vector Int)
writtenBuckets writer = (,) <$> (VU.fromList <$> mapM readIORef (V.toList writer.counts)) <*> bucketSizes writer.files

-- | Has the system write the files to the drive ('syncBuckets').
syncWriter :: BucketWriter -> IO ()
syncWriter writer = syncBuckets writer.files

-- | The bytes of a file that 'readRecords' reads at once: 1.375 MiB, a
-- multiple of the 4,096 bytes of a read past the cache of the system. A
-- chunk is always smaller: one of 'mostRecords' funding records takes at
-- most 0.53 MiB.
partBytes :: Int
partBytes = 352 * 4096

-- | What the reads of a bucket file cost, in seconds.
data ReadCost = ReadCost
  { -- | the time of the reads
    reading :: !Double,
    -- | the time of the chunk kernel
    decoding :: !Double
  }
  deriving (Eq, Show)

instance Semigroup ReadCost where
  a <> b = ReadCost (a.reading + b.reading) (a.decoding + b.decoding)

instance Monoid ReadCost where
  mempty = ReadCost 0 0

-- | Reads the records of a bucket file that has this count of bytes and
-- this count of records, in the order of the file.
--
-- The first function says where the records from a rank on go, and for how
-- many there is room: 'mostRecords' at least, or all those that are left.
-- The action is called with the place and the count of the records that
-- were put there, before the next ones are read.
--
-- Gives what the reads cost, or what is wrong with the file, for a
-- message: it is not what the writer wrote, such as a file with a byte
-- that changed. The records before the damage were given to the action.
readRecords :: RecordKind -> FilePath -> Int -> Int -> (Int -> (Ptr Word8, Int)) -> (Ptr Word8 -> Int -> IO ()) -> IO (Either String ReadCost)
readRecords kind path bytes count place action =
  withPartReader path partBytes $ \reader ->
    let -- The part of the file from a byte on, whose first record has this
        -- rank
        go !cost !at !rank
          | at >= bytes = pure $ if rank == count then Right cost else wrong (printf "holds %d records, and the marker of the scan says %d" rank count)
          | otherwise = do
              let size = min partBytes (bytes - at)
              (part, reading) <- timed (readPart reader at size)
              chunks (cost <> ReadCost reading 0) part size at 0 rank
        chunks !cost part !size !at !from !rank = do
          let (out, room) = place rank
          (decoded, decoding) <- timed (decodeChunks kind (part `plusPtr` from) (size - from) out (min room (count - rank)))
          let spent = cost <> ReadCost 0 decoding
          if
            | decoded.damaged -> pure (damage (at + from + decoded.used))
            | decoded.records > 0 -> do
                action out decoded.records
                chunks spent part size at (from + decoded.used) (rank + decoded.records)
            -- The next chunk needs bytes after this part. A chunk at the
            -- start of a part has all the bytes that a chunk can have.
            | from > 0 -> go spent (at + from) rank
            | otherwise -> pure (damage at)
     in go mempty 0 0
  where
    wrong what = Left (path <> " " <> what)
    damage :: Int -> Either String ReadCost
    damage at = wrong (printf "is damaged at byte %d" at)
