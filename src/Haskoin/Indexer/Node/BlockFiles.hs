{-# LANGUAGE DerivingVia #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE TypeFamilies #-}

-- |
-- Module      : Haskoin.Indexer.Node.BlockFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The block files of a node of Bitcoin Core or of Bitcoin Cash Node,
-- @blk*.dat@: the key that masks them, and the place, the header and the
-- count of transactions of each block they hold.
--
-- == The problem
--
-- The node stores each block once, in the order in which the blocks came,
-- which is not the order of the chain. The indexer keeps no copy, so it
-- must first learn where each block is. A mainnet node has about 770 GB of
-- block files, and the map of the chain must take seconds. So a block file
-- is never read whole here: it is walked from record to record, and about
-- 100 bytes are read for each block.
--
-- == The format, as Bitcoin Core 32.1 and Bitcoin Cash Node 29.2.0 write it
--
-- A block file is a sequence of records with nothing between them. A
-- record is the 4 magic bytes of the files of the network
-- ('Haskoin.Indexer.Networks.fileMagic'), the length of the block in 4
-- bytes (little-endian), then the block. A block starts with its header of
-- 80 bytes and the count of its transactions as a compact size. The magic
-- bytes of the files are not always those of haskoin-core's network,
-- which are those of the messages between nodes: Bitcoin Cash Node writes
-- the magic bytes of Bitcoin in its files.
--
-- Byte N of the file is masked: it is combined by exclusive or with byte N
-- modulo 8 of the key in @xor.dat@. A node without that file has a key of
-- zeros, which masks nothing: Bitcoin Core before version 28, and Bitcoin
-- Cash Node. The node reserves space ahead, so a file that it still writes
-- ends with zero bytes, which it does not mask.
--
-- == The design
--
-- Everything here is pure. A walk is a function of a t'File', which is two
-- actions in any monad: the size of the file, and a range of its bytes.
-- "Haskoin.Indexer.Node.BlocksFolder" gives these actions for a file on
-- disk, 'bytesFile' gives them for bytes in memory, and a test can count
-- what a walk reads. The walk of the undo files is the same one, with
-- another content: 'walkRecords' is shared.
--
-- == What a walk refuses, and what it tolerates
--
-- * A record that passes the end of the file is refused with a
--   'FileError': the file has lost bytes. The node reserves the space of a
--   record before it writes it, so a healthy file never shows this.
-- * Zero bytes after the last record are the reserved space: the walk ends
--   there, with 'Reserved'.
-- * Other bytes that are not a record end the walk too, with 'NotARecord',
--   and the caller decides. This is not refused here because a healthy
--   node can show it: after a crash, the node writes again from the last
--   place that its index knows, and what it wrote past that place before
--   the crash stays until it is written over.
-- * The last record of a file that the node is writing can be incomplete
--   for a moment: its start is on disk, and the rest still reads as zeros.
--   A walk cannot see that, since it reads only the start. The reader of
--   the whole block must check what it reads, and read it again.
--
-- A walk gives every record up to the first thing that is not one. It
-- relies on one fact about the node: the records of a file have no gap
-- between them, from the first byte of the file.
--
-- == What a walk keeps in memory
--
-- A record of a walk shares no memory with the bytes that were read: a
-- walk evaluates each record as it finds it, and the header of a block is
-- a copy of its 80 bytes. So a record can be kept for as long as needed,
-- and it keeps nothing else alive, also when the file is in memory whole.
module Haskoin.Indexer.Node.BlockFiles
  ( -- * The key of @xor.dat@
    XorKey,
    xorKey,
    noXorKey,
    xorKeyBytes,
    masksBytes,
    unmask,

    -- * A file and its records
    File (..),
    bytesFile,
    Place (..),
    Walk (..),
    End (..),
    FileError (..),
    walkRecords,

    -- * Block files
    BlockRecord (..),
    blockRecords,
    blockRecordsFrom,
    headerSize,

    -- * Shared with the undo files
    compactSize,
    maxCompactSize,

    -- * Places in an unboxed vector
    -- $unboxed

    -- "pattern" exports a constructor without its type, which is the
    -- vector type of the library
    pattern MV_Place,
    pattern V_Place,
  )
where

import Control.DeepSeq (NFData (..), rwhnf)
import Control.Monad (guard)
import Data.Bits (xor)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Semigroup (stimes)
import Data.Serialize.Get (Get, getByteString, getWord16le, getWord32be, getWord32le, getWord64le, getWord8, runGet)
import Data.Vector.Generic qualified as VG
import Data.Vector.Generic.Mutable qualified as VGM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin.Indexer.Networks (NetworkFacts (..), factsOf)
import Haskoin.Network.Data (Network (..))

-- $unboxed
-- A t'Place' can be an element of a vector of "Data.Vector.Unboxed". The
-- two constructors that this needs are exported because the instances
-- name them, and serve nobody else.

-- | The 8 bytes that mask the block and undo files of a node, and whether
-- they mask anything: a key of zeros does not. The second is known when
-- the key is made, so that a read of a node that masks nothing skips the
-- unmasking for the cost of one test ('Haskoin.Indexer.Kernel.Scan.unmask').
data XorKey = XorKey !ByteString !Bool
  deriving (Eq, Show)

-- | The key from the content of @xor.dat@, which must be 8 bytes.
xorKey :: ByteString -> Either String XorKey
xorKey bytes
  | BS.length bytes == keySize = Right (XorKey bytes (BS.any (/= 0) bytes))
  | otherwise = Left ("the key of xor.dat has " <> show (BS.length bytes) <> " bytes, not 8")

-- | The key of a node that has no @xor.dat@: 8 zero bytes, which mask
-- nothing. Bitcoin Core before version 28 and Bitcoin Cash Node write
-- their files this way.
noXorKey :: XorKey
noXorKey = XorKey (BS.replicate keySize 0) False

-- | The 8 bytes of a key, as @xor.dat@ holds them: for code that unmasks
-- in other ways than 'unmask', such as the kernel in C.
xorKeyBytes :: XorKey -> ByteString
xorKeyBytes (XorKey key _) = key

-- | Whether a key masks any byte: whether it is not 8 zero bytes.
masksBytes :: XorKey -> Bool
masksBytes (XorKey _ masks) = masks

-- | Bytes of a key.
keySize :: Int
keySize = 8

-- | The true bytes, from bytes as they are in a block or undo file. The
-- offset is the place in the file of the first byte: the mask of a byte
-- depends on its place. Masking again gives the bytes of the file back.
--
-- This plain function builds a mask as large as the bytes. It is the
-- reference, and serves the walks, which unmask about 100 bytes at a
-- time. For a block or a whole file,
-- 'Haskoin.Indexer.Kernel.Scan.unmask' gives the same answer, in C.
unmask :: XorKey -> Int -> ByteString -> ByteString
unmask (XorKey key masks) offset bytes
  | not masks = bytes
  | otherwise = BS.packZipWith xor bytes mask
  where
    -- The key, turned so that it starts with the byte of this offset
    turned = let (end, start) = BS.splitAt (offset `mod` keySize) key in start <> end
    mask = BS.take (BS.length bytes) (stimes (BS.length bytes `div` keySize + 1) turned)

-- | A block or undo file, as a walk reads it, in any monad. The bytes are
-- those of the disk, still masked.
data File m = File
  { -- | the size of the file now, in bytes. A walk asks for it only to
    -- tell a file that ends at a record from one that ends inside it.
    size :: m Int,
    -- | at most this count of bytes from this offset: fewer at the end of
    -- the file, and none past it
    range :: Int -> Int -> m ByteString
  }

-- | A file whose bytes are in memory, for a file that was read whole, and
-- for tests.
bytesFile :: (Applicative m) => ByteString -> File m
bytesFile bytes =
  File
    { size = pure (BS.length bytes),
      range = \offset count -> pure (BS.take count (BS.drop offset bytes))
    }

-- | Where a block, or the undo data of a block, is in the files of the
-- node. The 8 bytes before the offset are the magic bytes and the length.
-- Bitcoin Core keeps the three numbers in 4 bytes each.
data Place = Place
  { -- | the number in the name of the file: 12 for @blk00012.dat@ and for
    -- @rev00012.dat@
    file :: !Int,
    -- | the offset of the first byte in the file
    offset :: !Int,
    -- | the length in bytes. For undo data, without the checksum.
    size :: !Int
  }
  deriving (Eq, Ord, Show)

-- | Every field is a number that is kept evaluated.
instance NFData Place where
  rnf = rwhnf

-- | A place in an unboxed vector is its three numbers, so that a million
-- places take three arrays of numbers and no value each. The five
-- declarations that follow are what "Data.Vector.Unboxed" asks for that.
instance VU.IsoUnbox Place (Int, Int, Int) where
  toURepr place = (place.file, place.offset, place.size)
  fromURepr (file, offset, size) = Place {file, offset, size}

-- | Places in an unboxed vector that can change: three arrays of numbers.
newtype instance VU.MVector s Place = MV_Place (VU.MVector s (Int, Int, Int))

-- | Places in an unboxed vector: three arrays of numbers.
newtype instance VU.Vector Place = V_Place (VU.Vector (Int, Int, Int))

deriving via (Place `VU.As` (Int, Int, Int)) instance VGM.MVector VU.MVector Place

deriving via (Place `VU.As` (Int, Int, Int)) instance VG.Vector VU.Vector Place

instance VU.Unbox Place

-- | What a walk found in a file.
data Walk records = Walk
  { -- | The records, in the order of the file, as the walk was asked to
    -- pack them: a list of them, or something more compact.
    records :: !records,
    -- | why the walk ended
    end :: !End
  }
  deriving (Eq, Show)

-- | What follows the last record of a file.
data End
  = -- | nothing: the file ends with its last record, as a file does that
    -- the node has left for the next one
    FileEnd
  | -- | from this offset, zero bytes that the node reserved
    Reserved !Int
  | -- | at this offset, bytes that are neither a record nor zeros
    NotARecord !Int
  deriving (Eq, Show)

-- | A file that cannot be walked.
data FileError
  = -- | The record that starts at this offset of the file with this number
    -- passes the end of the file.
    TruncatedRecord
    { file :: !Int,
      offset :: !Int
    }
  deriving (Eq, Show)

-- | The start of a record: 4 magic bytes and 4 bytes of length.
frameSize :: Int
frameSize = 8

-- | Walks a file of the node from record to record, from the first
-- record at an offset, and reads only the start of each. A walk from the
-- start of the file starts at offset 0; the follower of the chain walks
-- again from where its last walk of the file ended, and reads only the
-- records that the node wrote since.
--
-- A record is its frame of 8 bytes, its content, and a tail of fixed size
-- that the length does not count. The decoder gets the place of the
-- content and its first bytes, and answers 'Nothing' when they cannot be
-- the content of a record. Each record is evaluated as it is found, so
-- that the walk keeps none of the bytes that it read: a record must not
-- hold a slice of them, which is for its decoder to see to.
--
-- The walk packs the records with the function that it is given, 1,024
-- at a time, and joins the packs at the end: 'id' gives the list of the
-- records, and a function to arrays gives arrays. The first block file of
-- mainnet has 120,000 blocks. As a list, they are 26 MB of small values
-- that the garbage collector moves several times before the walk ends,
-- and a survey walks many files at once.
walkRecords ::
  (Monad m, Monoid records) =>
  -- | how the records are packed: it gets a list of them, in their order
  ([a] -> records) ->
  -- | how many bytes of the content the decoder needs, at most
  Int ->
  -- | the size of the tail
  Int ->
  -- | the decoder
  (Place -> ByteString -> Maybe a) ->
  Network ->
  XorKey ->
  -- | the number in the name of the file
  Int ->
  -- | the offset of the first record to read
  Int ->
  File m ->
  m (Either FileError (Walk records))
walkRecords pack startSize tailSize decode net key number from file = go (Found [] [] 0) from from
  where
    fileMagic = (factsOf net).fileMagic
    -- found: the records so far, evaluated at each step. before: where
    -- the last one starts. start: where the next one should.
    go !found before start = do
      masked <- file.range start (frameSize + startSize)
      let (frame, content) = BS.splitAt frameSize (unmask key start masked)
      case runGet getFrame frame of
        Right (magic, size)
          | magic == fileMagic ->
              let place = Place {file = number, offset = start + frameSize, size}
                  next = place.offset + size + tailSize
               in if BS.length content < min startSize (size + tailSize)
                    then pure (Left (TruncatedRecord number start))
                    else case decode place content of
                      Just !record -> go (found `with` record) start next
                      Nothing -> done found (NotARecord start)
        _
          | BS.null masked -> atEndOfFile found before start
          | BS.all (== 0) (BS.take frameSize masked) -> done found (Reserved start)
          | otherwise -> done found (NotARecord start)
    -- No byte at the place of the next record: the last record ends with
    -- the file, or the file ends inside it.
    atEndOfFile found before start = do
      size <- file.size
      if start > size
        then pure (Left (TruncatedRecord number before))
        else done found FileEnd
    -- The walk is evaluated before it is returned, so that whoever runs
    -- the walk packs the last records, and not whoever reads them first
    done (Found packs loose _) end = pure . Right $! Walk (mconcat (reverse (pack (reverse loose) : packs))) end
    -- One more record, and one more pack when enough records are loose.
    -- The pack is evaluated now: left for later, it would keep its list.
    Found packs loose count `with` record
      | count + 1 < packSize = Found packs (record : loose) (count + 1)
      | otherwise = let !full = pack (reverse (record : loose)) in Found (full : packs) [] 0

-- | The records of a walk so far: the packs, last first, then the records
-- found since the last pack, last first, and their count.
data Found a records = Found [records] [a] !Int

-- | How many records a walk packs at a time: few enough that the list of
-- them is short-lived, and enough that a pack is not small.
packSize :: Int
packSize = 1024

-- | The magic bytes, as a number in the form of
-- 'Haskoin.Indexer.Networks.fileMagic', and the length of the content.
getFrame :: Get (Word32, Int)
getFrame = (,) <$> getWord32be <*> (fromIntegral <$> getWord32le)

-- | A block of a block file, as far as a walk reads it.
data BlockRecord = BlockRecord
  { -- | where the block is
    place :: !Place,
    -- | the 80 bytes of its header, in memory of their own
    header :: !ByteString,
    -- | the count of its transactions, the coinbase included
    txCount :: !Int
  }
  deriving (Eq, Show)

-- | Every field is kept evaluated.
instance NFData BlockRecord where
  rnf = rwhnf

-- | Bytes of a block header.
headerSize :: Int
headerSize = 80

-- | The blocks of a block file, in the order of the file. At most 97 bytes
-- are read for each: the frame, the header, and the count of transactions.
-- See the head of the module for what ends a walk and what is refused.
--
-- The first argument packs the records: 'id' for the list of them, and
-- 'Haskoin.Indexer.Node.BlockTable.blockTable' for a table, which is what
-- the map of a whole node needs.
blockRecords ::
  (Monad m, Monoid records) =>
  ([BlockRecord] -> records) ->
  Network ->
  XorKey ->
  Int ->
  File m ->
  m (Either FileError (Walk records))
blockRecords pack net key number = blockRecordsFrom pack net key number 0

-- | 'blockRecords' from the first record at an offset of the file.
blockRecordsFrom ::
  (Monad m, Monoid records) =>
  ([BlockRecord] -> records) ->
  Network ->
  XorKey ->
  -- | the number in the name of the file
  Int ->
  -- | the offset of the first record to read
  Int ->
  File m ->
  m (Either FileError (Walk records))
blockRecordsFrom pack = walkRecords pack (headerSize + maxCompactSize) 0 blockStart

-- | A block from its first bytes. A block has at least its coinbase.
--
-- The header is a copy of its 80 bytes: 'getByteString' makes one, where
-- 'Data.Serialize.Get.getBytes' gives a slice. A slice would keep all the
-- bytes that the walk read at once alive for as long as the record: about
-- 100 bytes of a file on disk, and the whole file when it is in memory
-- ('bytesFile').
blockStart :: Place -> ByteString -> Maybe BlockRecord
blockStart place = either (const Nothing) Just . runGet block
  where
    block = do
      header <- getByteString headerSize
      txCount <- compactSize
      guard (txCount > 0)
      pure BlockRecord {place, header, txCount}

-- | The most bytes that a compact size takes.
maxCompactSize :: Int
maxCompactSize = 9

-- | A count in the compact size of Bitcoin: one byte below 253, else a
-- byte that says how many bytes follow, 2, 4 or 8, little-endian.
--
-- As Bitcoin Core and Bitcoin Cash Node do when they read the length of a
-- list, this refuses a count that is not in its shortest form, and a
-- count above 33,554,432 (@MAX_SIZE@ of both).
compactSize :: Get Int
compactSize =
  getWord8 >>= \case
    0xfd -> longForm 0xfd . fromIntegral =<< getWord16le
    0xfe -> longForm 0x10000 . fromIntegral =<< getWord32le
    0xff -> longForm 0x100000000 =<< getWord64le
    short -> pure (fromIntegral short)
  where
    longForm :: Word64 -> Word64 -> Get Int
    longForm least count
      | count < least = fail "a compact size is not in its shortest form"
      | count > 0x02000000 = fail "a compact size is above the largest count that the node reads"
      | otherwise = pure (fromIntegral count)
