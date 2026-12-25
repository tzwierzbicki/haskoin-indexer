{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Kernel.Chunk
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The chunk kernel in C, @cbits\/haskoin_indexer_chunk.c@: the records of
-- a bucket file in fewer bytes.
--
-- == The problem
--
-- Step 2 of the first build writes 11 billion records to bucket files,
-- and steps 3 and 4 read them once. With the records as the scanner makes
-- them, these files are 242 GB on mainnet: more than all the rest that a
-- first build writes, and most of the room that it needs on the drive
-- beside the index. The drive limits step 2, so fewer bytes make it
-- faster.
--
-- == The design
--
-- A /chunk/ is the records of one full buffer of the router
-- ("Haskoin.Indexer.Kernel.Route"), and is decoded alone. The C header
-- has its layout. In short: the first number of a record is less the
-- smallest one of its chunk, a transaction number is less the one of the
-- record before, the other numbers take the bytes that they need, and a
-- CRC-32C covers all of it. The part of the records that is a hash stays
-- as it is.
--
-- The router fills its buffers with whole records, and a full buffer is
-- encoded in one call when it is written. Rejected: a router that encodes
-- each record into its buffer. It copies each record once and not twice,
-- but it needs the last transaction of each bucket and a layout that a
-- buffer can stop at any record, for a pass that costs a few nanoseconds
-- a record.
--
-- "Haskoin.Indexer.Build.BucketRecords" writes and reads the files.
--
-- == The foreign calls
--
-- They are @safe@: a buffer takes some tens of microseconds, and a task
-- must not hold the other threads at a collection. So every pointer that
-- the kernel gets is to memory that the collector does not move.
module Haskoin.Indexer.Kernel.Chunk
  ( -- * On memory of the caller
    chunkRoom,
    encodeChunk,
    Decoded (..),
    decodeChunks,

    -- * Whole values
    chunkOf,
    recordsOfChunks,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Word (Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (peek)
import Haskoin.Indexer.Build.ScanFiles (RecordKind, recordSize)
import System.IO.Unsafe (unsafePerformIO)

-- | The bytes that a chunk of this count of records of a kind can take at
-- most, with a few bytes that 'encodeChunk' writes past the end of the
-- chunk.
chunkRoom :: RecordKind -> Int -> Int
chunkRoom kind = fromIntegral . c_room (kindNumber kind) . fromIntegral

-- | Writes this count of records of a kind, one after the other at the
-- first pointer, as one chunk at the second one, which has 'chunkRoom'
-- bytes: the bytes of the chunk. The count is 1 or more.
encodeChunk :: RecordKind -> Ptr Word8 -> Int -> Ptr Word8 -> IO Int
encodeChunk kind records count out = fromIntegral <$> c_encode (kindNumber kind) records (fromIntegral count) out

-- | What 'decodeChunks' read.
data Decoded = Decoded
  { -- | the bytes of the chunks that it read
    used :: !Int,
    -- | the records that it wrote
    records :: !Int,
    -- | Whether the chunk after them is one that no 'encodeChunk' wrote,
    -- such as one with a byte that changed.
    damaged :: !Bool
  }
  deriving (Eq, Show)

-- | Reads the chunks at the start of this count of bytes, and writes
-- their records at the second pointer, which has room for the second
-- count of records. It stops before the first chunk whose bytes are not
-- all there or whose records have no room, so a caller can give the bytes
-- of a file a part at a time.
decodeChunks :: RecordKind -> Ptr Word8 -> Int -> Ptr Word8 -> Int -> IO Decoded
decodeChunks kind bytes size out room =
  alloca $ \usedAt -> alloca $ \countAt -> do
    status <- c_decode (kindNumber kind) bytes (fromIntegral size) out (fromIntegral room) usedAt countAt
    used <- fromIntegral <$> peek usedAt
    records <- fromIntegral <$> peek countAt
    pure Decoded {used, records, damaged = status /= 0}

-- | The chunk of whole records of a kind, one at least: for a test.
chunkOf :: RecordKind -> ByteString -> ByteString
chunkOf kind records = unsafePerformIO $
  unsafeUseAsCStringLen records $ \(source, size) ->
    let count = size `div` recordSize kind
     in BI.createAndTrim (chunkRoom kind count) (encodeChunk kind (castPtr source) count)

-- | The records of whole chunks of a kind, as many as this count at most,
-- or 'Nothing' for bytes that are not whole chunks: for a test.
recordsOfChunks :: RecordKind -> Int -> ByteString -> Maybe ByteString
recordsOfChunks kind room bytes = unsafePerformIO $
  unsafeUseAsCStringLen bytes $ \(source, size) -> do
    (records, whole) <- BI.createUptoN' (room * recordSize kind) $ \out -> do
      decoded <- decodeChunks kind (castPtr source) size out room
      pure (decoded.records * recordSize kind, not decoded.damaged && decoded.used == size)
    pure (if whole then Just records else Nothing)

-- | The number of a kind in the C header.
kindNumber :: RecordKind -> CInt
kindNumber = fromIntegral . fromEnum

foreign import ccall unsafe "haskoin_indexer_chunk_room"
  c_room :: CInt -> CSize -> CSize

foreign import ccall safe "haskoin_indexer_chunk_encode"
  c_encode :: CInt -> Ptr Word8 -> CSize -> Ptr Word8 -> IO CSize

-- | Answers a status of the C header.
foreign import ccall safe "haskoin_indexer_chunk_decode"
  c_decode :: CInt -> Ptr Word8 -> CSize -> Ptr Word8 -> CSize -> Ptr CSize -> Ptr CSize -> IO CInt
