{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Files.UndoGroups
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The file of undo groups, @undo-groups.dat@: where the entry of each
-- settled transaction is in the undo data of its block, by groups of
-- entries, and a CRC of each group.
--
-- == The problem
--
-- A full transaction has the output that each of its inputs spends,
-- which is in the entry of the transaction in the undo data of its
-- block ("Haskoin.Indexer.Node.UndoFiles"). Without this file, the
-- indexer reads the whole undo record of the block, 248 kB on average on
-- mainnet in the last weeks, checks its checksum, a double SHA-256 of all
-- of it, and steps over the entries before the one that it wants, for an
-- entry of 74 bytes on average. On 5,000 random settled transactions of
-- mainnet, that took 100 µs warm and 0.5 ms cold at the median; with
-- this file and groups of 16 entries, 9 µs and 0.13 ms.
--
-- == The design
--
-- The entries of the undo data of a block, one for each transaction but
-- the coinbase, are cut into groups of K entries from the first; the last
-- group of a block can have fewer. This file has one record for each
-- group: where the group starts in the undo data, and the CRC-32C of its
-- bytes. A full transaction reads the record of its group, and the next
-- one, which says where the group ends; it reads the bytes of the group
-- from the undo file, checks their CRC, and steps over the entries of the
-- group before its own. No record holds the end of the last group of a
-- block: it is the end of the undo data, whose size the table of blocks
-- holds.
--
-- The record of a group is found with no search: the groups of the
-- blocks below a block are a sum over the table of blocks, which the
-- index computes when it opens ('firstGroups'), and the group of a
-- transaction in its block is its position, less 1 for the coinbase,
-- divided by K.
--
-- The CRC replaces the checksum of the node, which covers the whole
-- undo data and cannot check a part of it. The first build checks the
-- checksum of each undo record, then computes the CRC of each group of
-- the bytes that it proved. A question finds with the CRC a byte that
-- changed since the build: a node that rewrote its undo files, as a
-- reindex does, or a damaged drive. A CRC of 32 bits misses a random
-- change once in four billion, and never misses a change of 32 bits or
-- fewer in a row; the checksum of the node is there against an
-- adversary, which a file of the node on the same machine is not. The
-- CRC-32C has an instruction of x86-64 processors
-- ("Haskoin.Indexer.Kernel.Crc32c").
--
-- K is the count of entries of a group, which the manifest holds. A
-- larger K makes the file smaller, and makes a question read and walk
-- more bytes. @architecture.md@ gives the measures that chose
-- 'buildGroupSize'.
--
-- == The format
--
-- A flat array: the record of group N is the 8 bytes at offset 8 × N.
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 4    | the offset of the first entry of the group in the  |
-- |      |      | undo data of its block, which starts with the      |
-- |      |      | count of the entries                               |
-- +------+------+----------------------------------------------------+
-- | 4    | 4    | the CRC-32C of the bytes of the group              |
-- +------+------+----------------------------------------------------+
--
-- Both numbers have their least significant byte first, on every
-- machine. This is the layout of t'UndoGroup' as the scanner kernel
-- fills it, so step 2 of the first build writes its arrays to the file as
-- they are.
--
-- A block with only a coinbase has no group, and neither has the first
-- block of the chain, which has no undo data.
module Haskoin.Indexer.Files.UndoGroups
  ( -- * The groups of a build
    buildGroupSize,

    -- * The records
    undoGroupSize,
    undoGroupOffset,
    encodeUndoGroup,
    decodeUndoGroup,
    readUndoGroups,

    -- * The group of a transaction
    firstGroups,
    GroupAt (..),
    groupOf,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize.Get (getWord32le, runGet)
import Data.Serialize.Put (putWord32le, runPut)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Scan.BuildRecord (UndoGroup (..), groupCount)

-- | The count of undo entries of a group in the index that a first build
-- writes: see @architecture.md@ for the measures that chose it. An index
-- keeps the count that it was built with, in its manifest.
buildGroupSize :: Int
buildGroupSize = 16

-- | Bytes of a record.
undoGroupSize :: Int
undoGroupSize = 8

-- | Where the record of a group starts in the file.
undoGroupOffset :: Word32 -> Int
undoGroupOffset number = undoGroupSize * fromIntegral number

-- | The 8 bytes of a record.
encodeUndoGroup :: UndoGroup -> ByteString
encodeUndoGroup group = runPut (putWord32le group.offset >> putWord32le group.crc)

-- | A record from its 8 bytes. Bytes that are fewer are refused.
decodeUndoGroup :: ByteString -> Either String UndoGroup
decodeUndoGroup bytes
  | BS.length bytes < undoGroupSize = Left "a record of the file of undo groups is cut short"
  | otherwise = runGet (UndoGroup <$> getWord32le <*> getWord32le) bytes

-- | The records of groups that follow each other, with one read: those
-- of so many numbers from a first one, and none at or above the count of
-- settled groups, which the manifest holds. A fold that did not complete
-- can have left bytes past it, which are not part of the index.
readUndoGroups ::
  (Monad m) =>
  File m ->
  -- | the count of the settled groups
  Word32 ->
  -- | the number of the first group
  Word32 ->
  -- | how many records at most
  Int ->
  m (Either String [UndoGroup])
readUndoGroups file count first wanted
  | records <= 0 = pure (Right [])
  | otherwise = decodeAll <$> file.range (undoGroupOffset first) (undoGroupSize * records)
  where
    records = min (max 0 wanted) (fromIntegral (count - min count first))
    decodeAll bytes
      | BS.length bytes < undoGroupSize * records = Left "the file of undo groups ends before the record of a settled group"
      | otherwise = traverse (\at -> decodeUndoGroup (BS.drop (undoGroupSize * at) bytes)) [0 .. records - 1]

-- | The number of the first group of each block, by height, from the
-- count of transactions of each block, then the count of the groups of
-- all the blocks: one number more than there are blocks. 4 bytes for
-- each block, 3.9 MB for mainnet.
firstGroups ::
  -- | the count of entries of a group
  Int ->
  -- | the count of transactions of each block, by height
  VS.Vector Word32 ->
  VS.Vector Word32
firstGroups groupSize = VS.scanl' (\before txs -> before + fromIntegral (groupCount groupSize (fromIntegral txs))) 0

-- | Where the entry of a transaction is among the groups.
data GroupAt = GroupAt
  { -- | the number of its group in the file
    number :: !Word32,
    -- | the rank of its entry in its group, 0 for the first
    rank :: !Int,
    -- | whether the group is the last of its block, which ends with the
    -- undo data
    lastOfBlock :: !Bool
  }
  deriving (Eq, Show)

-- | The group of the entry of a transaction that is not a coinbase, from
-- the count of entries of a group, the number of the first group of its
-- block, the count of transactions of the block and its position in it.
-- 'Nothing' for a coinbase, a position past the block, and a group size
-- below 1.
groupOf :: Int -> Word32 -> Int -> Int -> Maybe GroupAt
groupOf groupSize first txCount position
  | groupSize < 1 || position < 1 || position >= txCount = Nothing
  | otherwise =
      Just
        GroupAt
          { number = first + fromIntegral group,
            rank,
            lastOfBlock = group + 1 == groupCount groupSize txCount
          }
  where
    (group, rank) = (position - 1) `divMod` groupSize
