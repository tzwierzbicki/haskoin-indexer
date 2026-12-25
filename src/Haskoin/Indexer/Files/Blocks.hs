{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Files.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The table of blocks, @blocks.dat@: one record for each settled block of
-- the main chain, by height, which the indexer holds in memory whole.
--
-- == The problem
--
-- Three routes of the wallet are about blocks alone: the best block, the
-- blocks at some heights and the latest blocks, each with its work, its
-- size, its weight and its fees. Every other route needs a block on its
-- way: a transaction number is turned into a block and a place in it, an
-- output into an output number, a block hash into a height. All of this
-- must cost no read of the disk, and the fees of a block cannot be
-- computed at the time of the question: they need every output that the
-- block spends.
--
-- == The format
--
-- A flat array: the record of the block at height H is the 180 bytes at
-- offset 180 × H. Every number has its least significant byte first, on
-- every machine. The header is the 80 bytes of the block.
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 80   | the header of the block                            |
-- +------+------+----------------------------------------------------+
-- | 80   | 4    | the number of the block file of the node           |
-- +------+------+----------------------------------------------------+
-- | 84   | 4    | the offset of the block in it                      |
-- +------+------+----------------------------------------------------+
-- | 88   | 4    | the size of the block in bytes, witnesses included |
-- +------+------+----------------------------------------------------+
-- | 92   | 4    | the number of the undo file of the node            |
-- +------+------+----------------------------------------------------+
-- | 96   | 4    | the offset of the undo data in it                  |
-- +------+------+----------------------------------------------------+
-- | 100  | 4    | the size of the undo data, without its checksum;   |
-- |      |      | 0 for a block without undo data: the first block   |
-- +------+------+----------------------------------------------------+
-- | 104  | 4    | the number of its first transaction                |
-- +------+------+----------------------------------------------------+
-- | 108  | 4    | the count of its transactions                      |
-- +------+------+----------------------------------------------------+
-- | 112  | 4    | the count of its outputs                           |
-- +------+------+----------------------------------------------------+
-- | 116  | 4    | the count of its inputs, the one of the coinbase   |
-- |      |      | included                                           |
-- +------+------+----------------------------------------------------+
-- | 120  | 8    | the number of its first output                     |
-- +------+------+----------------------------------------------------+
-- | 128  | 8    | the sum of the fees of its transactions, in        |
-- |      |      | satoshis                                           |
-- +------+------+----------------------------------------------------+
-- | 136  | 8    | the sum of the amounts of its outputs, in satoshis |
-- +------+------+----------------------------------------------------+
-- | 144  | 4    | its weight                                         |
-- +------+------+----------------------------------------------------+
-- | 148  | 24   | the work of the chain up to it, the block included |
-- +------+------+----------------------------------------------------+
-- | 172  | 8    | the part of that sum that its coinbase pays, in    |
-- |      |      | satoshis                                           |
-- +------+------+----------------------------------------------------+
--
-- The undo data of a block is 1 byte at least, so a size of 0 says that
-- there is none. The two places are those of the map of the chain, each
-- with its file number: the node keeps the undo data of a block in the
-- undo file with the number of its block file, and the record does not
-- rest on that.
--
-- The counts of the transactions and of the outputs are in the record,
-- though the record of the next block gives them: a record then says all
-- about its block, the last one too, and the totals of the chain are in
-- the last record ('settledTxCount', 'settledOutputCount').
--
-- What the coinbase pays is apart, since haskoin-store leaves it out of the
-- sum of the outputs of a block: without it, each answer about a block
-- read and decoded the coinbase from the node's files. The 8 bytes come
-- from the work, which had 32 until 2026-12-24: the work of mainnet takes
-- 12 bytes, and 24 hold 2^95 times as much. The manifest says that the
-- table has this field ("Haskoin.Indexer.Files.Manifest"), so a table
-- without it is never read as one that has it.
--
-- The record does not hold the hash of the block. The table computes the
-- hashes when it is loaded, with the SHA-256 kernel, which takes a
-- fraction of a second for a million headers.
--
-- == The table in memory
--
-- The table is the bytes of the file, and a block is decoded when it is
-- asked for: a million values on the heap would cost more than the bytes
-- and would be copied by the garbage collector. Beside the bytes, the
-- table holds the hash of each block and an index of the hashes
-- ("Haskoin.Indexer.Node.HashIndex").
--
-- The transaction numbers rise with the height, so the block of a
-- transaction is found by a search. A list asks it for each of its
-- transactions, and a search by halves on the records took 20 steps for a
-- million blocks, each a miss of the cache of the processor. So the table
-- has two arrays beside the file: the first transaction number of each
-- block, and, for runs of as many numbers as a block has on average, or
-- up to twice as many, the block of the first number of each run
-- (@runs@). A search by halves is then between two blocks that are near
-- each other, mostly the same or the next one: two misses in all. A walk
-- from the block of the number before, for a list whose numbers rise, was
-- not written: it reads the same two places.
--
-- For mainnet at height 978,160: 978,161 records, 176 MB of file. In
-- memory: these 176 MB, 31 MB of hashes, 16 MB of index and at most 8 MB
-- for the two arrays, 0.23 GB in all.
module Haskoin.Indexer.Files.Blocks
  ( -- * The record of a block
    BlockEntry (..),
    blockEntry,
    holdsTx,
    TxSpan (..),
    txSpan,
    entrySize,
    encodeEntry,
    decodeEntry,

    -- * The table
    Blocks,
    blocksTable,
    blockCount,
    blockAt,
    blockHashAt,
    placesAt,
    placeFilesAt,
    placesDigest,
    heightOfHash,
    heightOfTx,
    spanOfTx,
    outputNumber,
    settledTxCount,
    settledOutputCount,
    firstTxs,
    HeightSearch (..),
    heightSearch,
    tableBytes,
    txCounts,
    firstOutputs,
  )
where

import Control.DeepSeq (NFData (..))
import Control.Monad (guard, unless)
import Data.Bits (unsafeShiftL, unsafeShiftR, shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (byteString, toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short (fromShort)
import Data.ByteString.Unsafe qualified as BU
import Data.Bytewise (Put, put, putLE)
import Data.Maybe (fromMaybe)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Haskoin.Block.Common (BlockHash (..), BlockHeader, BlockHeight, headerFromBytes)
import Haskoin.Crypto.Hash (hash256FromBytes)
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256, sha256Pieces)
import Haskoin.Indexer.Node.BlockFiles (Place (..), headerSize)
import Haskoin.Indexer.Node.HashIndex (HashIndex, firstRow, hashAt, indexHashes)
import Haskoin.Indexer.Scan.BuildRecord (BlockResult (..))
import Haskoin.Util.Helpers (runPutSized)

-- | A settled block of the main chain: what the table of blocks keeps of
-- it. Its height is its rank in the table, and is not in the record.
data BlockEntry = BlockEntry
  { -- | Decoded when it is first read: most readers of a block want its
    -- place or its numbers only.
    header :: BlockHeader,
    -- | Where the block is in the block files of the node. Its size is
    -- the size of the block, witnesses included.
    block :: !Place,
    -- | Where its undo data is in the undo files of the node. 'Nothing'
    -- for the first block of the chain, which has none.
    undo :: !(Maybe Place),
    -- | The number of its first transaction, which is its coinbase. The
    -- number of a transaction is this, plus its index in the block.
    firstTx :: !Word32,
    -- | the count of its transactions, the coinbase included
    txCount :: !Word32,
    outputCount :: !Word32,
    -- | the count of its inputs, the one of the coinbase included
    inputCount :: !Word32,
    -- | The number of its first output. The number of an output is this,
    -- plus the position of the output among the outputs of the block.
    firstOutput :: !Word64,
    -- | the sum of the fees of its transactions, in satoshis
    fees :: !Word64,
    -- | the sum of the amounts of its outputs, in satoshis
    outputValue :: !Word64,
    -- | the part of that sum that the outputs of its coinbase pay
    minted :: !Word64,
    -- | its weight, as BIP 141 defines it
    weight :: !Word32,
    -- | The work of the chain up to the block, the block included. It is
    -- decoded when it is first read, as the header is: whoever makes an
    -- entry from the work of the block before evaluates it first, or each
    -- work would keep the one before it.
    work :: Integer
  }
  deriving (Eq, Show)

-- | The other fields are strict numbers and places.
instance NFData BlockEntry where
  rnf entry = rnf entry.header `seq` rnf entry.work

-- | Whether a transaction, by its number, is one of the block's.
holdsTx :: BlockEntry -> Word32 -> Bool
holdsTx entry number = number >= entry.firstTx && number - entry.firstTx < entry.txCount

-- | What a row of a list needs of the block of its transaction: its
-- height, which transactions it has, and how many outputs they have. A
-- page can have as many blocks as rows, and a whole t'BlockEntry' for each
-- would build two places and the work of the chain for nothing.
data TxSpan = TxSpan
  { height :: !BlockHeight,
    -- | the number of its first transaction
    firstTx :: !Word32,
    -- | the count of its transactions
    txCount :: !Word32,
    -- | the count of their outputs
    outputCount :: !Word32
  }
  deriving (Eq, Show)

-- | The transactions of the block at a height, from its entry.
txSpan :: BlockHeight -> BlockEntry -> TxSpan
txSpan height entry = TxSpan {height, firstTx = entry.firstTx, txCount = entry.txCount, outputCount = entry.outputCount}

-- | The entry of one block in the table of blocks, from the totals of its
-- scan: the first build makes one for each block of the chain, and a fold
-- one for each block that it settles.
blockEntry ::
  BlockHeader ->
  -- | where the block is in the node's files
  Place ->
  -- | where its undo data is
  Maybe Place ->
  -- | the number of its first transaction
  Word32 ->
  -- | the number of its first output
  Word64 ->
  -- | the work of the chain up to it, the block included
  Integer ->
  BlockResult ->
  BlockEntry
blockEntry header place undo firstTx firstOutput !work result =
  BlockEntry
    { header,
      block = place,
      undo,
      firstTx,
      txCount = fromIntegral result.txCount,
      outputCount = fromIntegral result.outputCount,
      inputCount = fromIntegral result.inputCount,
      firstOutput,
      fees = result.fees,
      outputValue = result.amount,
      minted = result.minted,
      weight = fromIntegral (3 * result.baseSize + place.size),
      work
    }

-- | Bytes of a record.
entrySize :: Int
entrySize = 180

-- | Bytes of the work of a chain.
workSize :: Int
workSize = 24

-- | Where the number of the first transaction is in a record.
firstTxAt :: Int
firstTxAt = 104

-- | Where the count of transactions is in a record.
txCountAt :: Int
txCountAt = 108

-- | Where the number of the first output is in a record.
firstOutputAt :: Int
firstOutputAt = 120

-- | Where the work of the chain is in a record.
workAt :: Int
workAt = 148

-- | The 180 bytes of a record.
--
-- A value that does not fit its field is refused: a place with a number
-- that is negative or above 4 bytes, undo data of no byte, and work that
-- is negative or above 24 bytes.
encodeEntry :: BlockEntry -> Either String ByteString
encodeEntry entry = do
  unless (all fits places) (Left "a place of a block does not fit in 4 bytes")
  unless (maybe True (\place -> place.size > 0) entry.undo) (Left "the undo data of a block has no byte")
  unless (entry.work >= 0 && entry.work < 1 `shiftL` (8 * workSize)) (Left "the work of a chain does not fit in 24 bytes")
  pure . runPutSized entrySize $ do
    put entry.header
    mapM_ (putLE @Word32 . fromIntegral) places
    mapM_ (putLE @Word32) [entry.firstTx, entry.txCount, entry.outputCount, entry.inputCount]
    mapM_ (putLE @Word64) [entry.firstOutput, entry.fees, entry.outputValue]
    putLE @Word32 entry.weight
    putWork entry.work
    putLE @Word64 entry.minted
  where
    places = numbers entry.block <> maybe [0, 0, 0] numbers entry.undo
    numbers place = [place.file, place.offset, place.size]
    fits n = n >= 0 && n < 1 `shiftL` 32

-- | The work of a chain in 24 bytes, least significant first.
putWork :: Integer -> Put ()
putWork work = mapM_ (\byte -> put @Word8 (fromIntegral (work `shiftR` (8 * byte)))) [0 .. workSize - 1]

-- | A record from its 180 bytes. Bytes that are fewer are refused.
decodeEntry :: ByteString -> Either String BlockEntry
decodeEntry bytes
  | BS.length bytes < entrySize = Left "a record of the table of blocks is cut short"
  | otherwise = Right (entryFrom bytes)

-- | A record from bytes that have at least its 180. The fields are read
-- at their offsets, with no parser. A reader of a list asks the entry of a
-- block for each of its transactions, and wants its places and its
-- numbers: the header and the work wait until they are asked.
entryFrom :: ByteString -> BlockEntry
entryFrom bytes =
  BlockEntry
    { header = fromMaybe (error "Haskoin.Indexer.Files.Blocks.entryFrom: 80 bytes are not a header") (headerFromBytes (BU.unsafeTake headerSize bytes)),
      block = placeIn bytes placesStart,
      undo = undoIn bytes 0,
      firstTx = word32In bytes firstTxAt,
      txCount = word32In bytes txCountAt,
      outputCount = word32In bytes (txCountAt + 4),
      inputCount = word32In bytes (txCountAt + 8),
      firstOutput = word64In bytes firstOutputAt,
      fees = word64In bytes (firstOutputAt + 8),
      outputValue = word64In bytes (firstOutputAt + 16),
      minted = word64In bytes (workAt + workSize),
      weight = word32In bytes (firstOutputAt + 24),
      work = foldr (\at work -> work `shiftL` 64 .|. toInteger (word64In bytes at)) 0 [workAt, workAt + 8 .. workAt + workSize - 8]
    }

-- | The place at an offset of bytes that hold it: its file, its offset
-- and its size.
placeIn :: ByteString -> Int -> Place
placeIn bytes at = Place {file = number 0, offset = number 4, size = number 8}
  where
    number more = fromIntegral (word32In bytes (at + more))

-- | The place of the undo data of the record at an offset, if its block
-- has undo data.
undoIn :: ByteString -> Int -> Maybe Place
undoIn bytes start = if undo.size == 0 then Nothing else Just undo
  where
    undo = placeIn bytes (start + placesStart + 12)

-- | A number of 4 bytes, least significant first, at an offset of bytes
-- that hold it: the offset is not checked.
word32In :: ByteString -> Int -> Word32
word32In bytes at = byte 0 .|. byte 1 `unsafeShiftL` 8 .|. byte 2 `unsafeShiftL` 16 .|. byte 3 `unsafeShiftL` 24
  where
    byte n = fromIntegral (BU.unsafeIndex bytes (at + n))
{-# INLINE word32In #-}

-- | A number of 8 bytes, the same.
word64In :: ByteString -> Int -> Word64
word64In bytes at = fromIntegral (word32In bytes at) .|. fromIntegral (word32In bytes (at + 4)) `unsafeShiftL` 32

-- | The table of blocks in memory: see the head of the module.
data Blocks = Blocks
  { -- | how many blocks the table has: the height of the last one, plus 1
    count :: !Int,
    -- | the records, one after the other
    entries :: !ByteString,
    -- | the hash of each block, by height, and the height of a hash
    hashes :: !HashIndex,
    -- | the number of the first transaction of each block, by height
    firstTxs :: !(VS.Vector Word32),
    -- | The transaction numbers in runs of @2^runBits@: the height of the
    -- block of the first number of each run, then the height of the last
    -- block. There are no more runs than blocks.
    runs :: !(VS.Vector Word32),
    runBits :: !Int
  }
  deriving (Eq, Show)

-- | The table from the bytes of its file. The count of settled blocks
-- comes from the manifest: the height of the last settled block, plus 1.
-- Bytes after that many records are not part of the index, and are left
-- out: a fold that did not complete can have added some. A file with
-- fewer records is refused.
blocksTable ::
  -- | the count of the settled blocks
  Int ->
  ByteString ->
  Either String Blocks
blocksTable count bytes
  | count < 0 = Left "the table of blocks has a negative count of blocks"
  | BS.length bytes < count * entrySize = Left ("the table of blocks has fewer than its " <> show count <> " records")
  | otherwise =
      Right
        Blocks
          { count,
            entries,
            hashes = indexHashes (BL.toStrict (toLazyByteString (foldMap hashOf [0 .. count - 1]))),
            firstTxs = numbers,
            runs = runsOf numbers runBits runCount,
            runBits
          }
  where
    numbers = VS.generate count (\height -> word32In entries (height * entrySize + firstTxAt))
    -- The last number of the table, on which the size of a run depends
    lastTx = if count > 0 then max 1 (settledTxs entries count) - 1 else 0
    runBits = until (\bits -> fromIntegral (lastTx `unsafeShiftR` bits) < max 1 count) (+ 1) 0
    runCount = fromIntegral (lastTx `unsafeShiftR` runBits) + 1
    entries = BS.take (count * entrySize) bytes
    hashOf height = byteString (doubleSha256 (BS.take headerSize (BS.drop (height * entrySize) entries)))

-- | The height of the block of the first number of each run of
-- transaction numbers, then the height of the last block, from the first
-- number of each block: one walk over the blocks.
runsOf ::
  VS.Vector Word32 ->
  -- | a run has 2 to this power numbers
  Int ->
  -- | how many runs
  Int ->
  VS.Vector Word32
runsOf numbers bits count
  | VS.null numbers = VS.empty
  | otherwise = VS.unfoldrExactN count next (0, 0) `VS.snoc` fromIntegral highest
  where
    highest = VS.length numbers - 1
    next (run, height) = (fromIntegral found, (run + 1, found))
      where
        found = blockFrom height
        start = run `unsafeShiftL` bits :: Word32
        blockFrom at
          | at < highest && numbers VS.! (at + 1) <= start = blockFrom (at + 1)
          | otherwise = at

-- | How many blocks a table has.
blockCount :: Blocks -> Int
blockCount blocks = blocks.count

-- | The bytes of the record of a height that the table has.
entryBytes :: Blocks -> Int -> ByteString
entryBytes blocks height = BS.take entrySize (BS.drop (height * entrySize) blocks.entries)

-- | The block at a height, if the table has it.
blockAt :: Blocks -> BlockHeight -> Maybe BlockEntry
blockAt blocks height = do
  guard (fromIntegral height < blocks.count)
  pure (entryFrom (entryBytes blocks (fromIntegral height)))

-- | The hash of the block at a height, if the table has it.
blockHashAt :: Blocks -> BlockHeight -> Maybe BlockHash
blockHashAt blocks height = do
  guard (fromIntegral height < blocks.count)
  BlockHash <$> hash256FromBytes (hashAt blocks.hashes (fromIntegral height))

-- | The places of the block at a height that the table has, and of its
-- undo data, read from the bytes of its record without the rest: the
-- start of the follower checks those of every settled block
-- ("Haskoin.Indexer.Follow.Watch"), and 'blockAt' would decode a million
-- records for it, 0.75 s on mainnet.
placesAt :: Blocks -> Int -> (Place, Maybe Place)
placesAt blocks height = (placeIn blocks.entries (start + placesStart), undoIn blocks.entries start)
  where
    start = height * entrySize

-- | The numbers of the block file and of the undo file of the block at a
-- height that the table has, and whether it has undo data: the part of
-- 'placesAt' that a start needs for each settled block, read with no
-- allocation.
placeFilesAt :: Blocks -> Int -> (Int, Int, Bool)
placeFilesAt blocks height = (numberAt blocks height placesStart, numberAt blocks height (placesStart + 12), numberAt blocks height (placesStart + 20) /= 0)

-- | Where the places start in a record: after the header.
placesStart :: Int
placesStart = headerSize

-- | The number of 4 bytes, least significant first, at an offset of the
-- record at a height that the table has.
numberAt :: Blocks -> Int -> Int -> Int
numberAt blocks height at = fromIntegral (word32In blocks.entries (height * entrySize + at))

-- | The SHA-256 of the places of the first so many blocks of the table,
-- in their order, then of the hash of the last of them: what a walk of
-- the node's files checked of these blocks. The hash of a block commits
-- to the header of every block below it, through the hash of its parent,
-- so two tables whose first blocks have the same digest give these blocks
-- the same headers and the same places. The places alone are hashed, 24
-- bytes of each record of 180: without the SHA instructions of the
-- processor, the whole table of mainnet takes 0.38 s and its places
-- 0.08 s. 'Nothing' for a count that the table does not have.
placesDigest :: Blocks -> Int -> Maybe ByteString
placesDigest blocks count
  | count < 0 || count > blocks.count = Nothing
  | otherwise = Just (sha256Pieces ([BU.unsafeTake 24 (BU.unsafeDrop (height * entrySize + placesStart) blocks.entries) | height <- [0 .. count - 1]] <> lastHash))
  where
    lastHash = [hashAt blocks.hashes (count - 1) | count > 0]

-- | The height of the settled block of the main chain with this hash, if
-- there is one. A block that left the main chain is not in the table.
heightOfHash :: Blocks -> BlockHash -> Maybe BlockHeight
heightOfHash blocks hash = fromIntegral <$> firstRow blocks.hashes (fromShort hash.get.get)

-- | The transactions of the block of a transaction number, if the
-- transaction is settled, read from the bytes of the record of the block.
spanOfTx :: Blocks -> Word32 -> Maybe TxSpan
spanOfTx blocks number = spanAt <$> heightOfTx blocks number
  where
    spanAt height = TxSpan {height, firstTx = field firstTxAt, txCount = field txCountAt, outputCount = field (txCountAt + 4)}
      where
        field = fromIntegral . numberAt blocks (fromIntegral height)

-- | The height of the block of a transaction number, if the transaction
-- is settled. The index of the transaction in its block is its number,
-- less the number of the first transaction of the block. See the head of
-- the module for the search.
heightOfTx :: Blocks -> Word32 -> Maybe BlockHeight
heightOfTx blocks number = do
  guard (number < settledTxCount blocks)
  let run = fromIntegral (number `unsafeShiftR` blocks.runBits)
  pure (fromIntegral (search (height run) (height (run + 1) + 1)))
  where
    height run = fromIntegral (blocks.runs VS.! run)
    -- The last block whose first transaction is not above the number is
    -- from low, whose first transaction is not above it, to before high
    search low high
      | high - low <= 1 = low
      | blocks.firstTxs VS.! middle <= number = search middle high
      | otherwise = search low middle
      where
        middle = (low + high) `div` 2

-- | What 'heightOfTx' searches, for the kernels that make the same search
-- ("Haskoin.Indexer.Kernel.Fetch", "Haskoin.Indexer.Kernel.Rows"): see the
-- head of the module.
data HeightSearch = HeightSearch
  { -- | the number of the first transaction of each block, by height
    firstTxs :: !(VS.Vector Word32),
    -- | the height of the block of the first number of each run of
    -- @2^runBits@ numbers, then the height of the last block
    runs :: !(VS.Vector Word32),
    runBits :: !Int
  }

-- | The arrays that find the block of a transaction of a table.
heightSearch :: Blocks -> HeightSearch
heightSearch blocks = HeightSearch {firstTxs = blocks.firstTxs, runs = blocks.runs, runBits = blocks.runBits}

-- | The records of a table, one after the other, for the same kernels.
tableBytes :: Blocks -> ByteString
tableBytes blocks = blocks.entries

-- | The number of an output: the number of the first output of the block
-- of its transaction, plus its position among the outputs of that block.
-- 'Nothing' when the transaction is not settled, or its block has no
-- output at this position.
outputNumber ::
  Blocks ->
  -- | the transaction number
  Word32 ->
  -- | the position of the output among the outputs of its block
  Word32 ->
  Maybe Word64
outputNumber blocks tx position = do
  entry <- blockAt blocks =<< heightOfTx blocks tx
  guard (position < entry.outputCount)
  pure (entry.firstOutput + fromIntegral position)

-- | The count of the transactions of all the blocks of a table: the
-- first transaction number that is not settled.
settledTxCount :: Blocks -> Word32
settledTxCount blocks
  | blocks.count > 0 = settledTxs blocks.entries blocks.count
  | otherwise = 0

-- | The same, from the records of so many blocks, at least one.
settledTxs :: ByteString -> Int -> Word32
settledTxs entries count = word32In entries (last' + firstTxAt) + word32In entries (last' + txCountAt)
  where
    last' = (count - 1) * entrySize

-- | The count of the outputs of all the blocks of a table: the first
-- output number that is not settled.
settledOutputCount :: Blocks -> Word64
settledOutputCount = maybe 0 (\entry -> entry.firstOutput + fromIntegral entry.outputCount) . lastBlock

-- | The last block of a table, if it has a block.
lastBlock :: Blocks -> Maybe BlockEntry
lastBlock blocks = guard (blocks.count > 0) >> blockAt blocks (fromIntegral (blocks.count - 1))

-- | The number of the first transaction of each block of a table, by
-- height: one array of 4 bytes for each block, for the one who asks the
-- block of billions of transactions, as step 4 of the first build does.
firstTxs :: Blocks -> VS.Vector Word32
firstTxs blocks = blocks.firstTxs

-- | The count of the transactions of each block of a table, by height:
-- for the first group of undo entries of each block
-- ("Haskoin.Indexer.Files.UndoGroups"), which an index computes when it
-- opens.
txCounts :: Blocks -> VS.Vector Word32
txCounts blocks = VS.generate blocks.count (\height -> fromIntegral (numberAt blocks height txCountAt))

-- | The number of the first output of each block of a table, by
-- height, then the count of the outputs of all its blocks: one number
-- more than the table has blocks.
firstOutputs :: Blocks -> VS.Vector Word64
firstOutputs blocks = VS.generate (blocks.count + 1) $ \height ->
  if height < blocks.count
    then word64In blocks.entries (height * entrySize + firstOutputAt)
    else settledOutputCount blocks
