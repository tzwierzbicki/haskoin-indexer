{-# LANGUAGE DerivingVia #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE TypeFamilies #-}

-- |
-- Module      : Haskoin.Indexer.Files.Address.Record
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The record of an address in the address file: its bytes, how they are
-- written and how they are read.
--
-- == The problem
--
-- The wallet asks three things about an address: its balance, its newest
-- transactions, and its unspent outputs. It asks the balance of thousands
-- of addresses at each sync. The chain has 1.57 billion addresses with
-- 6.0 billion entries of history between them, so each byte of a
-- record is 1.6 GB of file. Most addresses were paid once and spent
-- once, and a few have millions of transactions and hundreds of thousands
-- of unspent outputs. One format must be small for the first and must
-- not make the second slow.
--
-- == The record
--
-- A record is its /start/, then three lists. The start is the key and a
-- few numbers of variable length ("Sediment.Vlq"). It
-- answers the question of the balance alone, and says where each list
-- is, so that a list is read without the others.
--
-- +---------------+-------------------------------------------------+
-- | Size          | Field                                           |
-- +===============+=================================================+
-- | 12            | the address key                                 |
-- +---------------+-------------------------------------------------+
-- | 1 to 10       | the count of the bytes of the record after this |
-- |               | field                                           |
-- +---------------+-------------------------------------------------+
-- | 1 to 5        | the count of its transactions, 1 at least       |
-- +---------------+-------------------------------------------------+
-- | 1 to 5        | the count of its unspent outputs                |
-- +---------------+-------------------------------------------------+
-- | 1 to 10       | the total that it received, in satoshis         |
-- +---------------+-------------------------------------------------+
-- | 0, or 1 to 10 | its balance, in satoshis: the sum of its        |
-- |               | unspent outputs. Left out when it has none.     |
-- +---------------+-------------------------------------------------+
-- | 16 for each   | its unspent outputs, newest first               |
-- +---------------+-------------------------------------------------+
-- | 6 for each    | the table of the blocks of its history, when    |
-- |               | the history has more than one block             |
-- +---------------+-------------------------------------------------+
-- | the rest      | its history, in blocks, newest first            |
-- +---------------+-------------------------------------------------+
--
-- An __unspent output__ is 16 bytes: the number of its transaction (4),
-- its position among the outputs of its block (4), and its amount (8).
-- These are the last 16 bytes of the funding record of the first build.
-- Bits 51 to 61 of the amount are the index of the output in its
-- transaction ("Haskoin.Indexer.Scan.OutputIndex"), and on Bitcoin Cash
-- bit 62 is the mark of an output that holds tokens
-- ("Haskoin.Indexer.Scan.Tokens"); every sum of the record, the balance
-- and the total received among them, is in satoshis, without them.
-- The position gives the output number, for the file of spenders, with
-- the table of blocks alone. The outputs are by falling transaction number, and those of one
-- transaction by rising position. Their size is fixed so that the place
-- of each list, and of output N, is arithmetic.
--
-- The __history__ is the number of each transaction that pays the address
-- or spends from it, once each, by falling number: a listing shows the
-- newest first. It is cut in blocks of 1,024 numbers, counted from the
-- oldest, so the newest block is the one that can have fewer. A block is
-- its newest number in 4 bytes, then each other number as its difference
-- from the one before it, which is 1 at least, in variable length. So a
-- block is read from its first byte, with no other block, and the blocks
-- follow each other with nothing between them: the newest transactions
-- are at the start of the history, at an offset that the start of the
-- record gives.
--
-- The __table of the blocks__ has, for each block, newest first, its
-- newest number (4 bytes) and its size in bytes (2 bytes: a block has
-- 5,119 bytes at most). It serves a listing that starts at a transaction
-- or deep in the history: the block is found in the table, and its
-- offset is the sum of the sizes before it. A listing of the newest
-- transactions does not read it.
--
-- Every number of fixed width has its most significant byte first, as in
-- the other sorted file and in the records of the first build.
--
-- == The record of the recent file
--
-- The address file exists twice: a large base, and a small recent file
-- for what changed since the base was written. A record of the recent
-- file has the same layout, with two more fields at the end of its start
-- and one more list after the unspent outputs:
--
-- +---------------+-------------------------------------------------+
-- | 1 to 5        | the count of the outputs of the base record     |
-- |               | that are now spent                              |
-- +---------------+-------------------------------------------------+
-- | 0, or 1 to 10 | the sum of their amounts. Left out when there   |
-- |               | is none.                                        |
-- +---------------+-------------------------------------------------+
-- | 16 for each   | these outputs, in the order and the form of the |
-- |               | unspent outputs                                 |
-- +---------------+-------------------------------------------------+
--
-- Its other fields count what the recent blocks add: their transactions,
-- what they paid to the address, and the outputs that they made and that
-- are still unspent. The two starts then give the balance of the address
-- with no read of a list
-- ('Haskoin.Indexer.Files.Address.Join.joinTotals'). The two kinds are
-- not told apart by a byte of the record, which would cost 1.6 GB in the
-- base: the manifest says which file is which.
--
-- == Sizes
--
-- An address that was paid once and spent once takes 26 bytes or so: 12
-- of key, 3 of counts, 3 to 5 for the amount received, 4 for the first
-- transaction number and 2 to 4 for the difference to the second. An
-- address with a million transactions and 1,000 unspent outputs takes
-- about 2 MB: 16 kB of outputs, 6 kB of table, and 1 to 3 bytes for each
-- transaction.
--
-- == The rejected designs
--
-- * Unspent outputs in variable length. About 10 bytes for each and
--   not 16, which is 1 GB less for the 160 million unspent outputs of the
--   addresses. The place of the history would then need a size in the
--   start of every record, which is 1.6 GB more.
-- * The table of blocks first, with offsets, in every record. The
--   newest block would be read through it, at the cost of a read for a
--   long table. With blocks that stand alone, the table is for the rare
--   listings only.
-- * Counts packed in half bytes, keys without the bytes that the block
--   shares. They save 1 to 4 GB of 49, and a record could no longer be
--   read alone or by hand.
module Haskoin.Indexer.Files.Address.Record
  ( -- * What a record holds
    Kind (..),
    Output (..),
    AddressData (..),

    -- * The whole record
    encodeRecord,
    decodeRecord,
    recentAsBase,

    -- * A base record in parts
    Parts (..),
    splitBase,
    encodeParts,

    -- * The start of a record
    Start (..),
    maxStartSize,
    recordFrame,
    recordSizeAt,
    decodeStart,

    -- * The lists of outputs
    outputSize,
    decodeOutputs,
    outputAt,
    sumOf,

    -- * The history
    historyBlockLength,
    historyBlockCount,
    historyBlockLengths,
    maxHistoryBlockSize,
    directoryEntrySize,
    decodeDirectory,
    decodeHistoryBlocks,

    -- * Outputs in an unboxed vector
    -- $unboxed

    -- "pattern" exports a constructor without its type, which is the
    -- vector type of the library
    pattern MV_Output,
    pattern V_Output,
    columnsOf,
    outputsOf,
  )
where

import Control.Monad (replicateM, unless, when, (>=>))
import Control.Monad.ST (runST)
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (unsafeCreate)
import Data.ByteString.Short (fromShort, toShort)
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.ByteString.Unsafe qualified as BS (unsafeIndex)
import Data.Bytewise (getBE, runGet)
import Data.Maybe (listToMaybe)
import Data.Vector.Generic qualified as VG
import Data.Vector.Generic.Mutable qualified as VGM
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as VUM
import Data.Word (Word16, Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, minusPtr, plusPtr)
import Foreign.Storable (pokeByteOff)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Scan.Tokens (withoutMark)
import Sediment.Vlq (pokeVlq, vlqAt, vlqSize)

-- $unboxed
-- An t'Output' can be an element of a vector of "Data.Vector.Unboxed":
-- an address can have hundreds of thousands of them. The two
-- constructors that this needs are exported because the instances name
-- them, and serve nobody else.

-- | Which of the two address files a record is of. The layout of the
-- recent file has three more fields: see the head of the module.
data Kind
  = -- | the large file, which the first build writes
    Base
  | -- | the small file of what changed since the base was written
    Recent
  deriving (Eq, Show)

-- | An output that pays to an address, as the address file names it.
data Output = Output
  { -- | the number of the transaction of the output
    tx :: !Word32,
    -- | The position of the output among the outputs of its block: the
    -- count of the outputs of the block before it.
    position :: !Word32,
    -- | the amount, in satoshis
    amount :: !Word64
  }
  deriving (Eq, Ord, Show)

-- | An output in an unboxed vector is its three numbers, in three arrays.
-- The five declarations that follow are what "Data.Vector.Unboxed" asks
-- for that.
instance VU.IsoUnbox Output (Word32, Word32, Word64) where
  toURepr output = (output.tx, output.position, output.amount)
  fromURepr (tx, position, amount) = Output {tx, position, amount}

-- | Outputs in an unboxed vector that can change: three arrays.
newtype instance VU.MVector s Output = MV_Output (VU.MVector s (Word32, Word32, Word64))

-- | Outputs in an unboxed vector: three arrays.
newtype instance VU.Vector Output = V_Output (VU.Vector (Word32, Word32, Word64))

deriving via (Output `VU.As` (Word32, Word32, Word64)) instance VGM.MVector VU.MVector Output

deriving via (Output `VU.As` (Word32, Word32, Word64)) instance VG.Vector VU.Vector Output

instance VU.Unbox Output

-- | The numbers of the transactions of outputs, their positions and their
-- amounts: the three arrays that hold them, with no copy.
columnsOf :: VU.Vector Output -> (VU.Vector Word32, VU.Vector Word32, VU.Vector Word64)
columnsOf (V_Output columns) = VU.unzip3 columns

-- | Outputs from the three arrays that 'columnsOf' gives.
outputsOf :: VU.Vector Word32 -> VU.Vector Word32 -> VU.Vector Word64 -> VU.Vector Output
outputsOf txs positions amounts = V_Output (VU.zip3 txs positions amounts)

-- | What the record of an address holds, as values. The count of its
-- transactions and its balance are not fields: they are the length of
-- the history and the sum of the unspent outputs.
data AddressData = AddressData
  { key :: !AddressKey,
    -- | the total that the address received, in satoshis
    received :: !Word64,
    -- | The number of each transaction that pays the address or spends
    -- from it, once each, newest first. Never empty.
    history :: !(VU.Vector Word32),
    -- | Its unspent outputs: by falling transaction number, and those of
    -- one transaction by rising position.
    unspent :: !(VU.Vector Output),
    -- | In a record of the recent file, the outputs of the base record
    -- that are now spent, in the order of the unspent outputs. Empty in a
    -- record of the base.
    spent :: !(VU.Vector Output)
  }
  deriving (Eq, Show)

-- | Bytes with their count, so that a record knows its size before it is
-- written: the size is one of its first fields. The bytes are an action
-- that writes them at a place of memory with room for them, and gives
-- the place after them.
--
-- A record is written into one string of its size, field by field and
-- number by number, with no value of the heap for a number: a history
-- has up to millions of them. With a builder of "Data.ByteString.Builder",
-- each number was a few values: the record of 1,186 bytes of an address
-- of 1,001 transactions allocated 322 kB and took 26 µs to write, and now
-- 7 kB and 4.4 µs. A small record takes 130 ns in place of 370.
data Sized = Sized !Int (Ptr Word8 -> IO (Ptr Word8))

instance Semigroup Sized where
  Sized a x <> Sized b y = Sized (a + b) (x >=> y)

instance Monoid Sized where
  mempty = Sized 0 pure

-- | A number of variable length.
vlq :: Word64 -> Sized
vlq n = Sized (vlqSize n) (`pokeVlq` n)

-- | A number in this many bytes, the most significant first.
fixed :: Int -> Word64 -> Sized
fixed size n = Sized size (pokeBig size n)

-- | Writes a number in this many bytes at a place, the most significant
-- first, and gives the place after them.
pokeBig :: Int -> Word64 -> Ptr Word8 -> IO (Ptr Word8)
pokeBig size n at = do
  mapM_ (\rank -> pokeByteOff at rank (fromIntegral (n `shiftR` (8 * (size - 1 - rank))) :: Word8)) [0 .. size - 1]
  pure (at `plusPtr` size)

-- | Bytes as they are.
copied :: ByteString -> Sized
copied bytes = Sized (BS.length bytes) $ \at ->
  unsafeUseAsCStringLen bytes $ \(from, size) -> copyBytes at (castPtr from) size >> pure (at `plusPtr` size)

-- | The bytes, in one string of exactly their count.
bytesOf :: Sized -> ByteString
bytesOf (Sized size write) = unsafeCreate size $ \at -> do
  end <- write at
  -- Each piece writes the bytes that it counts: a piece that did not
  -- would have written past the string
  when (end `minusPtr` at /= size) (error "an address record was not written in the bytes that it counts")

-- | The bytes of a record: the key, the count of the bytes after that
-- count, then those bytes.
framed :: AddressKey -> Sized -> ByteString
framed (AddressKey keyBytes) body@(Sized bodySize _) =
  bytesOf (copied (fromShort keyBytes) <> vlq (fromIntegral bodySize) <> body)

-- | The bytes of the record of an address, of a kind of file.
--
-- Refused, because the record could not be read back: no transaction, a
-- history that does not fall, outputs that are not in their order, and
-- spent outputs in a record of the base.
encodeRecord :: Kind -> AddressData -> Either String ByteString
encodeRecord kind address = do
  when (VU.null address.history) (Left "an address record has no transaction")
  unless (falling address.history) (Left "the history of an address record does not fall")
  unless (inOrder address.unspent && inOrder address.spent) (Left "the outputs of an address record are not in their order")
  when (kind == Base && not (VU.null address.spent)) (Left "an address record of the base has spent outputs")
  pure . framed address.key $
    count address.history
      <> count address.unspent
      <> vlq address.received
      <> ifAny address.unspent (vlq (sumOf address.unspent))
      <> (if kind == Recent then count address.spent <> ifAny address.spent (vlq (sumOf address.spent)) else mempty)
      <> outputs address.unspent
      <> outputs address.spent
      <> historyOf (newBlocks address.history)
  where
    count :: (VU.Unbox a) => VU.Vector a -> Sized
    count = vlq . fromIntegral . VU.length
    ifAny list sized = if VU.null list then mempty else sized

-- | Whether numbers fall, each below the one before it.
falling :: VU.Vector Word32 -> Bool
falling = pairwise (>)

-- | Whether outputs are in the order of a record.
inOrder :: VU.Vector Output -> Bool
inOrder = pairwise before

-- | Whether each entry of a vector and the one after it are in an order.
-- A loop over the ranks: a zip of the vector with its tail made a value
-- of the heap for each entry.
pairwise :: (VU.Unbox a) => (a -> a -> Bool) -> VU.Vector a -> Bool
pairwise ordered list = go 1
  where
    go !rank = rank >= VU.length list || (ordered (VU.unsafeIndex list (rank - 1)) (VU.unsafeIndex list rank) && go (rank + 1))
{-# INLINE pairwise #-}

-- | Whether an output comes before another in a list of a record: by
-- falling transaction number, then by rising position.
before :: Output -> Output -> Bool
before a b = a.tx > b.tx || (a.tx == b.tx && a.position < b.position)

-- | The sum of the amounts of outputs, in satoshis: without the mark of
-- the outputs that hold tokens ("Haskoin.Indexer.Scan.Tokens").
sumOf :: VU.Vector Output -> Word64
sumOf = VU.foldl' (\total output -> total + withoutMark output.amount) 0

-- | A base record whose lists are each in two parts: the newest entries
-- as values, and the older entries as the bytes of a record, which are
-- written again as they are.
--
-- A join of base and recent ("Haskoin.Indexer.Files.Address.Join")
-- writes the record of an address of both files this way. What the
-- recent blocks add comes first in each list, so the base record keeps
-- its bytes but for the newest block of its history, which the new
-- transactions fill, and the outputs that they spend. A record of an
-- address of mainnet can have millions of transactions, which a join
-- decoded number by number, to write the same numbers back. The join of
-- 1.54 GB of recent files into the base of mainnet then allocated 730 GB
-- and took 100 to 115 s on 24 cores. This way, and with the loops of this
-- module, which make no value of the heap for a number, it allocated
-- 278 GB and took 70 to 73 s.
--
-- The older blocks of a history must each have 'historyBlockLength'
-- numbers, as every block of a record but the newest has: the blocks
-- are counted from the oldest transaction, so the new numbers are then
-- cut into blocks as the whole history would be.
data Parts = Parts
  { key :: !AddressKey,
    -- | the total that the address received, in satoshis
    received :: !Word64,
    -- | its newest unspent outputs
    newOutputs :: !(VU.Vector Output),
    -- | the bytes of its unspent outputs after those, in their order, in
    -- pieces of whole outputs
    oldOutputs :: ![ByteString],
    -- | the sum of the outputs of 'oldOutputs', in satoshis
    oldBalance :: !Word64,
    -- | the newest numbers of its history, newest first
    newHistory :: !(VU.Vector Word32),
    -- | the blocks of its history after those, newest first: the
    -- newest number of each block, and its bytes
    oldBlocks :: ![(Word32, ByteString)]
  }
  deriving (Eq, Show)

-- | A base record in t'Parts', from bytes that start with it: the
-- numbers of the newest block of its history as values, and all the
-- rest as bytes. This is all that a join decodes of a base record.
--
-- Refused, beside what 'decodeStart' refuses: bytes that end inside the
-- record, a newest block that does not decode, and a table of blocks
-- that does not say where the blocks are and what their newest numbers
-- are.
splitBase :: ByteString -> Either String Parts
splitBase bytes = do
  start <- decodeStart Base bytes
  when (BS.length bytes < start.size) (Left "an address record is cut short")
  listed <- decodeDirectory (part start.directoryAt start.historyAt)
  let newestLength = (start.txCount - 1) `mod` historyBlockLength + 1
      -- A history of one block has no table: the block is all of it
      newestEnd = start.historyAt + maybe (start.size - start.historyAt) snd (listToMaybe listed)
  newest <- decodeHistoryBlocks [newestLength] (part start.historyAt newestEnd)
  newHistory <- case newest of
    [(size, numbers)]
      | start.historyAt + size == newestEnd && all ((== VU.head numbers) . fst) (listToMaybe listed) -> Right numbers
    _ -> Left "the newest block of the history of an address record is not what its table says"
  oldBlocks <- blocksFrom start.size newestEnd (drop 1 listed)
  pure
    Parts
      { key = start.key,
        received = start.received,
        newOutputs = VU.empty,
        oldOutputs = [part start.unspentAt start.spentAt],
        oldBalance = start.balance,
        newHistory,
        oldBlocks
      }
  where
    part from to = BS.take (to - from) (BS.drop from bytes)
    -- The blocks of the table from an offset on, up to the end of the
    -- record, each with its newest number, which its first 4 bytes are
    blocksFrom :: Int -> Int -> [(Word32, Int)] -> Either String [(Word32, ByteString)]
    blocksFrom end at = \case
      [] | at == end -> Right []
      (newest, size) : rest
        | at + size <= end && size >= 4 && bigEndian (part at (at + 4)) == fromIntegral newest ->
            ((newest, part at (at + size)) :) <$> blocksFrom end (at + size) rest
      _ -> Left "the table of the blocks of an address record does not say what the blocks are"

-- | The bytes of a base record from its t'Parts'.
--
-- Refused, as by 'encodeRecord': no transaction, a history that does not
-- fall from the new numbers to the older blocks, outputs that are not in
-- their order from the new ones to the older ones, and pieces of bytes
-- that are not whole outputs.
encodeParts :: Parts -> Either String ByteString
encodeParts parts = do
  when (txCount == 0) (Left "an address record has no transaction")
  unless (falling parts.newHistory && aboveOld) (Left "the history of an address record does not fall")
  unless (inOrder parts.newOutputs && beforeOld) (Left "the outputs of an address record are not in their order")
  unless (all (\piece -> BS.length piece `mod` outputSize == 0) parts.oldOutputs) (Left "a list of outputs of an address record does not end with an output")
  pure . framed parts.key $
    vlq (fromIntegral txCount)
      <> vlq (fromIntegral unspentCount)
      <> vlq parts.received
      <> (if unspentCount > 0 then vlq (sumOf parts.newOutputs + parts.oldBalance) else mempty)
      <> outputs parts.newOutputs
      <> foldMap copied parts.oldOutputs
      <> historyOf (newBlocks parts.newHistory <> map (fmap copied) parts.oldBlocks)
  where
    txCount = VU.length parts.newHistory + historyBlockLength * length parts.oldBlocks
    unspentCount = VU.length parts.newOutputs + sum (map BS.length parts.oldOutputs) `div` outputSize
    -- The last new number is above the first old one, and the last new
    -- output before the first old one
    aboveOld = case parts.oldBlocks of
      (newest, _) : _ | not (VU.null parts.newHistory) -> VU.last parts.newHistory > newest
      _ -> True
    beforeOld = case filter (not . BS.null) parts.oldOutputs of
      first : _ | not (VU.null parts.newOutputs) -> before (VU.last parts.newOutputs) (outputAt first 0)
      _ -> True

-- | Bytes of an output in a list of a record.
outputSize :: Int
outputSize = 16

-- | The output at a rank of the bytes of a list of outputs, from 0. The
-- list must have it: a list that a damaged file cut short gives zeros.
--
-- One check for its 16 bytes, and no slice of them: a page of unspent
-- outputs decodes up to 200,000 (22 ns each with a slice for a number).
outputAt :: ByteString -> Int -> Output
outputAt bytes rank
  | at < 0 || at + outputSize > BS.length bytes = Output {tx = 0, position = 0, amount = 0}
  | otherwise = Output {tx = word at, position = word (at + 4), amount = fromIntegral (word (at + 8)) `shiftL` 32 .|. fromIntegral (word (at + 12))}
  where
    at = rank * outputSize
    word :: Int -> Word32
    word from = byte from `shiftL` 24 .|. byte (from + 1) `shiftL` 16 .|. byte (from + 2) `shiftL` 8 .|. byte (from + 3)
    byte = fromIntegral . BS.unsafeIndex bytes
{-# INLINE outputAt #-}

-- | The number of bytes with the most significant first.
bigEndian :: ByteString -> Word64
bigEndian = BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) 0

-- | The bytes of a list of outputs.
outputs :: VU.Vector Output -> Sized
outputs list = Sized (outputSize * VU.length list) (\at -> VU.foldM' write at list)
  where
    write place output = pokeBig 4 (fromIntegral output.tx) place >>= pokeBig 4 (fromIntegral output.position) >>= pokeBig 8 output.amount

-- | The outputs of a list, from its bytes. Bytes that are not whole
-- outputs are refused.
decodeOutputs :: ByteString -> Either String (VU.Vector Output)
decodeOutputs bytes
  | size /= 0 = Left "a list of outputs of an address record does not end with an output"
  | otherwise = Right (VU.generate count (outputAt bytes))
  where
    (count, size) = BS.length bytes `divMod` outputSize

-- | How many numbers a block of a history has, but the newest block,
-- which can have fewer.
historyBlockLength :: Int
historyBlockLength = 1024

-- | How many blocks a history of this many transactions has.
historyBlockCount :: Int -> Int
historyBlockCount txCount = (txCount + historyBlockLength - 1) `div` historyBlockLength

-- | How many numbers each block of a history of this many transactions
-- has, newest block first. The blocks are counted from the oldest
-- transaction, so only the newest can have fewer than 1,024.
historyBlockLengths :: Int -> [Int]
historyBlockLengths txCount
  | txCount < 1 = []
  | otherwise = newest : replicate (historyBlockCount txCount - 1) historyBlockLength
  where
    newest = (txCount - 1) `mod` historyBlockLength + 1

-- | The most bytes of a block of a history: 4 for its newest number, and
-- 5 for each of the 1,023 differences, which are below 2^32.
maxHistoryBlockSize :: Int
maxHistoryBlockSize = 4 + 5 * (historyBlockLength - 1)

-- | Bytes of an entry of the table of the blocks of a history.
directoryEntrySize :: Int
directoryEntrySize = 6

-- | Bytes of the table of the blocks of a history of this many
-- transactions: none for a history of one block.
directorySize :: Int -> Int
directorySize txCount = case historyBlockCount txCount of
  1 -> 0
  blocks -> directoryEntrySize * blocks

-- | The blocks of a history, newest first, each with its newest number.
newBlocks :: VU.Vector Word32 -> [(Word32, Sized)]
newBlocks numbers = map (\block -> (VU.head block, historyBlock block)) (cutHistory numbers)

-- | A history from its blocks, newest first: the table of the blocks,
-- then the blocks.
historyOf :: [(Word32, Sized)] -> Sized
historyOf blocks = directory blocks <> foldMap snd blocks

-- | A history, newest first, cut in its blocks.
cutHistory :: VU.Vector Word32 -> [VU.Vector Word32]
cutHistory history = go (historyBlockLengths (VU.length history)) history
  where
    go [] _ = []
    go (size : sizes) numbers = let (block, rest) = VU.splitAt size numbers in block : go sizes rest

-- | The bytes of a block of a history, from its numbers, newest first.
historyBlock :: VU.Vector Word32 -> Sized
historyBlock numbers =
  Sized
    (4 + VU.foldl' (\size step -> size + vlqSize (fromIntegral step)) 0 steps)
    (pokeBig 4 (fromIntegral (VU.head numbers)) >=> \at -> VU.foldM' (\place step -> pokeVlq place (fromIntegral step)) at steps)
  where
    steps = VU.zipWith (-) numbers (VU.drop 1 numbers)

-- | The bytes of the table of the blocks of a history, from the newest
-- number and the bytes of each block.
directory :: [(Word32, Sized)] -> Sized
directory [_] = mempty
directory blocks = foldMap (\(newest, Sized size _) -> fixed 4 (fromIntegral newest) <> fixed 2 (fromIntegral size)) blocks

-- | The table of the blocks of a history, from its bytes or from the
-- bytes of its first entries: the newest number and the size in bytes of
-- each block, newest first.
decodeDirectory :: ByteString -> Either String [(Word32, Int)]
decodeDirectory bytes
  | size /= 0 = Left "the table of the blocks of an address record does not end with an entry"
  | otherwise = runGet (replicateM count ((,) <$> getBE @Word32 <*> (fromIntegral <$> getBE @Word16))) bytes
  where
    (count, size) = BS.length bytes `divMod` directoryEntrySize

-- | Blocks of a history that follow each other, from their bytes and the
-- count of the numbers of each: for each block, its size in bytes and
-- its numbers, newest first. Bytes after the last block are left.
--
-- Refused: bytes that end inside a block, and a difference of 0 or one
-- that passes below 0, which no history has.
decodeHistoryBlocks :: [Int] -> ByteString -> Either String [(Int, VU.Vector Word32)]
decodeHistoryBlocks counts bytes = go counts 0
  where
    go [] _ = Right []
    go (count : rest) at = do
      Block numbers after <- historyBlockAt count bytes at
      ((after - at, numbers) :) <$> go rest after

-- | A block of a history that was read: its numbers, newest first, and
-- the offset after it. The offset is a strict field, and not a member of
-- a pair, so that the loop that reads the block keeps it in a register:
-- in a pair it was a value of the heap for each number.
data Block = Block !(VU.Vector Word32) !Int

-- | Reads the block of a history of this many numbers at an offset of
-- bytes. The numbers go straight into the vector, with no value of the
-- heap for each.
historyBlockAt :: Int -> ByteString -> Int -> Either String Block
historyBlockAt count bytes at
  | count < 1 = Left "a block of a history has no number"
  | at < 0 || at + 4 > BS.length bytes = Left "the bytes end inside a block of a history"
  | otherwise = runST $ do
      numbers <- VUM.unsafeNew count
      VUM.unsafeWrite numbers 0 newest
      -- The rank of the next number, the number before it, and the
      -- offset of its difference
      let fill !rank !above !offset
            | rank >= count = Right . (`Block` offset) <$> VU.unsafeFreeze numbers
            | otherwise = vlqAt bytes offset (pure . Left) $ \step next ->
                if step < 1 || step > fromIntegral above
                  then pure (Left "a difference of a history is 0 or passes below 0")
                  else do
                    let number = above - fromIntegral step
                    VUM.unsafeWrite numbers rank number
                    fill (rank + 1) number next
      fill 1 newest (at + 4)
  where
    newest = fromIntegral (bigEndian (BS.take 4 (BS.drop at bytes)))

-- | The start of a record: what answers the question of the balance, and
-- where each list of the record is. Every offset is from the first byte
-- of the record.
data Start = Start
  { key :: !AddressKey,
    -- | the size of the whole record, in bytes
    size :: !Int,
    -- | the count of the transactions of its history
    txCount :: !Int,
    unspentCount :: !Int,
    -- | the total that the address received, in satoshis
    received :: !Word64,
    -- | the sum of its unspent outputs, in satoshis
    balance :: !Word64,
    -- | In a record of the recent file, the count of the outputs of the
    -- base record that are now spent. 0 in a record of the base.
    spentCount :: !Int,
    -- | the sum of their amounts, in satoshis
    spentAmount :: !Word64,
    -- | where the unspent outputs start, which is where the start ends
    unspentAt :: !Int,
    -- | where the spent outputs start
    spentAt :: !Int,
    -- | where the table of the blocks of the history starts
    directoryAt :: !Int,
    -- | where the history starts, which is its newest block
    historyAt :: !Int
  }
  deriving (Eq, Show)

-- | The most bytes of the start of a record: the key, and seven numbers
-- of 10 bytes at most. A read of this many bytes from the first byte of a
-- record always holds its start, and a block of the address file is
-- larger.
maxStartSize :: Int
maxStartSize = addressKeySize + 7 * 10

-- | The key of the record that starts these bytes, and the size of the
-- whole record: what a reader needs to step over it.
recordFrame :: ByteString -> Either String (ByteString, Int)
recordFrame bytes = do
  when (BS.length bytes < addressKeySize) (Left "the bytes end inside the key of an address record")
  (body, afterSize) <- countAt bytes addressKeySize
  pure (BS.take addressKeySize bytes, afterSize + body)

-- | The size in bytes of the record that starts at an offset of these
-- bytes: the size that 'recordFrame' gives, with no value made on the
-- way. The table of first keys of the address file is cut by a walk of
-- every record of the file, 1.57 billion of them
-- ('Sediment.Run.partKeys').
--
-- 0 when the bytes end inside the key or inside the count that follows
-- it, and when that count is not a count. The size can pass the end of
-- the bytes: the caller compares.
recordSizeAt :: ByteString -> Int -> Int
recordSizeAt bytes at = go (at + addressKeySize) 0
  where
    -- The count so far, and the offset of its next byte
    go :: Int -> Int -> Int
    go !next !count
      | next >= BS.length bytes || more > 0x3fffffffffff = 0
      | byte < 0x80 = next + 1 - at + more
      | otherwise = go (next + 1) more
      where
        byte = BS.unsafeIndex bytes next
        more = count `shiftL` 7 .|. fromIntegral (byte .&. 0x7f)
{-# INLINE recordSizeAt #-}

-- | The number of variable length at an offset of bytes, and the offset
-- after it.
numberAt :: ByteString -> Int -> Either String (Word64, Int)
numberAt bytes at = vlqAt bytes at Left (\n next -> Right (n, next))
{-# INLINE numberAt #-}

-- | A count or a size at an offset of bytes, which must fit a number of
-- the machine with room to add a few of them, and the offset after it.
countAt :: ByteString -> Int -> Either String (Int, Int)
countAt bytes at = do
  (n, next) <- numberAt bytes at
  when (n > 0x3fffffffffff) (Left "a count of an address record is not a count")
  pure (fromIntegral n, next)
{-# INLINE countAt #-}

-- | The start of a record of a kind of file, from the first bytes of the
-- record: 'maxStartSize' of them are enough, and more do no harm.
--
-- Refused: bytes that end inside the start, a record without a
-- transaction, and counts whose lists do not fit in the size of the
-- record.
decodeStart :: Kind -> ByteString -> Either String Start
decodeStart kind bytes = do
  when (BS.length bytes < addressKeySize) (Left "the bytes end inside the key of an address record")
  (body, afterSize) <- countAt bytes addressKeySize
  (txCount, afterTxs) <- countAt bytes afterSize
  (unspentCount, afterUnspent) <- countAt bytes afterTxs
  (received, afterReceived) <- numberAt bytes afterUnspent
  (balance, afterBalance) <- if unspentCount > 0 then numberAt bytes afterReceived else pure (0, afterReceived)
  (spentCount, afterSpent) <- if kind == Recent then countAt bytes afterBalance else pure (0, afterBalance)
  (spentAmount, unspentAt) <- if spentCount > 0 then numberAt bytes afterSpent else pure (0, afterSpent)
  let size = afterSize + body
      spentAt = unspentAt + outputSize * unspentCount
      directoryAt = spentAt + outputSize * spentCount
      historyAt = directoryAt + directorySize txCount
  when (txCount < 1) (Left "an address record has no transaction")
  -- A history takes one byte at least for each of its transactions
  unless (historyAt + txCount <= size) (Left "the lists of an address record do not fit in its size")
  pure
    Start
      { key = AddressKey (toShort (BS.take addressKeySize bytes)),
        size,
        txCount,
        unspentCount,
        received,
        balance,
        spentCount,
        spentAmount,
        unspentAt,
        spentAt,
        directoryAt,
        historyAt
      }

-- | The base record of an address that the base file does not have,
-- from its record of the recent file: the same bytes, but for the count
-- of the spent outputs of the base, which is 0, and the size before it.
-- A join writes the record of each address that is new since the base
-- this way, without reading its lists.
--
-- Refused, beside what 'decodeStart' refuses: bytes that end inside the
-- record, and a record that spends outputs of the base.
recentAsBase :: ByteString -> Either String ByteString
recentAsBase bytes = do
  start <- decodeStart Recent bytes
  when (BS.length bytes < start.size) (Left "an address record is cut short")
  unless (start.spentCount == 0) (Left "a recent address record spends an output, and the base has no record of its address")
  (_, afterSize) <- countAt bytes addressKeySize
  -- The count of the spent outputs, 0, is the last byte of the start:
  -- no amount follows it
  pure (framed start.key (copied (part afterSize (start.unspentAt - 1)) <> copied (part start.unspentAt start.size)))
  where
    part from to = BS.take (to - from) (BS.drop from bytes)

-- | The whole of the record that starts these bytes, and the bytes after
-- it: for a join of two files, and for tests. A lookup reads a record by
-- its parts ("Haskoin.Indexer.Files.Address.Lookup").
--
-- Refused, beside what 'decodeStart' refuses: bytes that end inside the
-- record, a table of blocks that does not say what the blocks are, and a
-- history that does not end with the record.
decodeRecord :: Kind -> ByteString -> Either String (AddressData, ByteString)
decodeRecord kind bytes = do
  start <- decodeStart kind bytes
  when (BS.length bytes < start.size) (Left "an address record is cut short")
  let part from to = BS.take (to - from) (BS.drop from bytes)
  unspent <- decodeOutputs (part start.unspentAt start.spentAt)
  spent <- decodeOutputs (part start.spentAt start.directoryAt)
  listed <- decodeDirectory (part start.directoryAt start.historyAt)
  blocks <- decodeHistoryBlocks (historyBlockLengths start.txCount) (part start.historyAt start.size)
  unless (start.historyAt + sum (map fst blocks) == start.size) (Left "the history of an address record does not end with the record")
  unless (null listed || listed == [(VU.head numbers, size) | (size, numbers) <- blocks]) (Left "the table of the blocks of an address record does not say what the blocks are")
  pure
    ( AddressData {key = start.key, received = start.received, history = VU.concat (map snd blocks), unspent, spent},
      BS.drop start.size bytes
    )
