{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Files.Address.Lookup
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The record of an address read from an address file, with as few reads
-- of the disk as the question needs.
--
-- == The problem
--
-- The three address routes of the wallet read the same record, and want
-- different parts of it: the balance wants its start, a listing wants
-- its newest transactions, and the unspent outputs want one list. A
-- record is 26 bytes for most addresses and megabytes for a few. Reading
-- a record whole would make a question about a busy address cost its
-- whole history.
--
-- == The design
--
-- 'findAddress' reads one block of the file: 4,096 bytes at most, at the
-- place that the table of first keys gives
-- ("Sediment.Run"). It answers with the start of the
-- record and with the bytes of the record that the block held: all of a
-- small record, and the first 4,096 bytes of a large one, which is a
-- block alone. An address that the file does not have costs the same
-- read, or none when its key is below the first key of the file.
--
-- The other functions take what was found and read a list of the
-- record. A list that is within the bytes already read costs nothing.
-- Else it costs one read, at an offset that the start of the record
-- gives, or two for a listing that starts deep in a long history:
--
-- +----------------------------------------------+-------------------+
-- | Question, for one file                       | Reads of the file |
-- +==============================================+===================+
-- | The balance, of any address                  | 1                 |
-- +----------------------------------------------+-------------------+
-- | Any list of a record of 4,096 bytes or less  | 1                 |
-- +----------------------------------------------+-------------------+
-- | The newest transactions of a long history    | 1, and 1 when     |
-- |                                              | they are past the |
-- |                                              | first 4,096 bytes |
-- +----------------------------------------------+-------------------+
-- | Transactions from a number, or after many    | 1, then 1 for the |
-- | others                                       | table of blocks   |
-- |                                              | and 1 for the     |
-- |                                              | blocks            |
-- +----------------------------------------------+-------------------+
-- | Unspent outputs, newest first                | 1, and 1 when     |
-- |                                              | they are past the |
-- |                                              | first 4,096 bytes |
-- +----------------------------------------------+-------------------+
-- | Unspent outputs from a transaction           | 1, then 1 for     |
-- |                                              | each step of a    |
-- |                                              | search past the   |
-- |                                              | first 4,096 bytes,|
-- |                                              | and 1 for the     |
-- |                                              | outputs           |
-- +----------------------------------------------+-------------------+
--
-- The unspent outputs from a transaction are found by a search of the
-- list, which is by falling transaction number: each step reads 256
-- outputs, 4,096 bytes, in the middle of the outputs left, and halves
-- them. The 2.2 million unspent outputs of the busiest address of
-- testnet4 take 14 steps at most, where a read of the whole list took
-- 35 MB. A step of 16 bytes would take 8 steps more, at the same cost
-- each: a read of the disk costs its call more than its bytes.
--
-- A read of the newest transactions asks for the most bytes that their
-- blocks can take, 5,119 for each block, and not for their true size,
-- which only the table of blocks has: one read of twice the bytes is
-- cheaper than two reads.
--
-- Everything here is a function of a t'File' in any monad, as the
-- readers of the node's files are: the server gives the reads of a file
-- on disk, and a test counts them. 'findAddress' is the path of the server
-- for a page that is not in memory, and for a damaged one: the kernel of
-- "Haskoin.Indexer.Kernel.Lookup" answers for the others.
module Haskoin.Indexer.Files.Address.Lookup
  ( Found (..),
    findAddress,
    Page (..),
    newest,
    pageOf,
    historyNumbers,
    historyArray,
    unspentOutputs,
    unspentArray,
    unspentRank,
    spentOutputs,
    spentArray,
  )
where

import Control.Monad (when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (fromShort)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Indexer.Files.Address.Record
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Sediment.Key (compareAt, soughtKey)
import Sediment.Run (FirstKeys, Span (..), blockOf, blockSize)

-- | The record of an address, as a lookup found it in a file.
data Found = Found
  { -- | the start of the record: the counts, the balance, and where each
    -- list is
    start :: !Start,
    -- | the offset of the record in the file
    place :: !Int,
    -- | The bytes of the record that the lookup kept, from its first
    -- byte: the whole record when it fits in a block of the file, and at
    -- most 3,072 bytes from the kernel ("Haskoin.Indexer.Kernel.Lookup").
    loaded :: !ByteString
  }
  deriving (Eq, Show)

-- | The record of an address in an address file of a kind, with one read
-- of the file, or with none when the table shows that the file cannot
-- have it. 'Nothing' for an address that the file does not have.
findAddress :: (Monad m) => Kind -> FirstKeys -> File m -> AddressKey -> m (Either String (Maybe Found))
findAddress kind keys file (AddressKey short) = case blockOf keys key of
  Nothing -> pure (Right Nothing)
  Just block -> do
    let size = min blockSize block.size
    bytes <- file.range block.offset size
    pure $
      if BS.length bytes < size
        then Left "the address file ends inside a block"
        else search bytes block.offset 0
  where
    key = fromShort short
    sought = soughtKey key
    -- Steps from record to record of a block, from an offset in it, on
    -- numbers of the machine: a block has some 60 records, and a value
    -- made for each was a fifth of the time of a balance
    search bytes offset !at
      | at >= BS.length bytes = Right Nothing
      | size == 0 = Left (either id (const "a count of an address record is not a count") (recordFrame record))
      | otherwise = case compareAt addressKeySize bytes at sought of
          LT -> search bytes offset (at + size)
          GT -> Right Nothing
          EQ -> do
            start <- decodeStart kind record
            pure (Just Found {start, place = offset + at, loaded = BS.take size record})
      where
        size = recordSizeAt bytes at
        record = BS.drop at bytes

-- | Which entries of a list a question wants. A list is newest first.
data Page = Page
  { -- | Only the entries of transactions at or below this number. With
    -- 'Nothing', from the newest entry.
    from :: !(Maybe Word32),
    -- | how many of these entries to leave out first
    skip :: !Int,
    -- | how many entries at most
    limit :: !Int
  }
  deriving (Eq, Show)

-- | The newest entries of a list, this many at most.
newest :: Int -> Page
newest limit = Page {from = Nothing, skip = 0, limit}

-- | The entries of a page, from a whole list, newest first, and the
-- transaction number of an entry.
pageOf :: Page -> (a -> Word32) -> [a] -> [a]
pageOf page number = take page.limit . drop page.skip . maybe id (\top -> dropWhile ((> top) . number)) page.from

-- | Bytes of a record, from an offset in it: from the bytes that the
-- lookup read when they are all there, and else with one read of the
-- file.
part :: (Monad m) => File m -> Found -> Int -> Int -> ExceptT String m ByteString
part file found from size
  | from + size <= BS.length found.loaded = pure (BS.take size (BS.drop from found.loaded))
  | otherwise = do
      bytes <- lift (file.range (found.place + from) size)
      when (BS.length bytes < size) (throwE "the address file ends inside a record")
      pure bytes

-- | The unspent outputs of a record that a page wants, newest first.
--
-- The outputs are at a place that is computed, and one read takes them
-- and no other. With a start, 'unspentRank' first finds where the
-- outputs at or below it begin.
unspentOutputs :: (Monad m) => File m -> Found -> Page -> m (Either String [Output])
unspentOutputs file found page = fmap VU.toList <$> unspentArray file found page

-- | 'unspentOutputs' in an array, as the record holds them.
unspentArray :: (Monad m) => File m -> Found -> Page -> m (Either String (VU.Vector Output))
unspentArray file found page = runExceptT $ do
  newer <- maybe (pure 0) (ExceptT . unspentRank file found) page.from
  let first = newer + min (count - newer) (max 0 page.skip)
      wanted = min (count - first) (max 0 page.limit)
  outputsArray file found first wanted
  where
    count = found.start.unspentCount

-- | How many unspent outputs of a record are of transactions above a
-- number: the rank of the first output at or below it.
--
-- The outputs that the lookup read are tried first, at no cost: they
-- answer a start at a recent transaction. Else a search halves the
-- outputs left at each step, with one read of 256 outputs in their
-- middle: see the head of the module.
unspentRank :: (Monad m) => File m -> Found -> Word32 -> m (Either String Int)
unspentRank file found top = runExceptT $ do
  first <- numbersAt 0 held
  if held == count || any (<= top) first
    then pure (newer first)
    else narrow held count
  where
    count = found.start.unspentCount
    -- How many outputs the bytes that the lookup read hold whole
    held = max 0 (min count ((BS.length found.loaded - found.start.unspentAt) `div` outputSize))
    -- The rank is between low and high: the outputs below low are of
    -- transactions above top, and those from high on are not
    narrow low high
      | high - low <= window = (low +) . newer <$> numbersAt low (high - low)
      | otherwise = step . newer =<< numbersAt middle window
      where
        middle = low + (high - low - window) `div` 2
        -- The outputs read are all above top, or none is, or the rank is
        -- among them
        step above
          | above == window = narrow (middle + window) high
          | above == 0 = narrow low middle
          | otherwise = pure (middle + above)
    window = blockSize `div` outputSize
    newer = length . takeWhile (> top)
    numbersAt rank size = map (\output -> output.tx) <$> outputsAt file found rank size

-- | Unspent outputs of a record, from a rank, this many: with one read
-- at most, and none when there are none.
outputsAt :: (Monad m) => File m -> Found -> Int -> Int -> ExceptT String m [Output]
outputsAt file found rank size = VU.toList <$> outputsArray file found rank size

outputsArray :: (Monad m) => File m -> Found -> Int -> Int -> ExceptT String m (VU.Vector Output)
outputsArray _ _ _ 0 = pure VU.empty
outputsArray file found rank size =
  except . decodeOutputs =<< part file found (found.start.unspentAt + outputSize * rank) (outputSize * size)

-- | The outputs of the base record that a record of the recent file says
-- are now spent, in the order of the unspent outputs. None in a record
-- of the base.
spentOutputs :: (Monad m) => File m -> Found -> m (Either String [Output])
spentOutputs file found = fmap VU.toList <$> spentArray file found

-- | 'spentOutputs' in an array, as the record holds them.
spentArray :: (Monad m) => File m -> Found -> m (Either String (VU.Vector Output))
spentArray file found =
  runExceptT $
    except . decodeOutputs =<< part file found found.start.spentAt (outputSize * found.start.spentCount)

-- | The transaction numbers of the history of a record that a page
-- wants, newest first.
--
-- The blocks of the history that hold them are read in one read, and no
-- other block. Which blocks they are is arithmetic for a page without a
-- start, and comes from the table of the blocks for a page with one. See
-- the head of the module for the count of reads.
historyNumbers :: (Monad m) => File m -> Found -> Page -> m (Either String [Word32])
historyNumbers file found page = fmap VU.toList <$> historyArray file found page

-- | 'historyNumbers' in one array, as a page of a history reads them: no
-- value of the heap for each number, which the collections of the young
-- heap would copy while the page is worked out.
historyArray :: (Monad m) => File m -> Found -> Page -> m (Either String (VU.Vector Word32))
historyArray file found page = runExceptT $ case page.from of
  _ | wanted < 1 -> pure VU.empty
  Nothing
    | firstBlock == 0 -> VU.take wanted . VU.drop skip <$> blocks 0 lastBlock 0 (most (lastBlock + 1))
    | otherwise -> do
        sizes <- map snd <$> directory (lastBlock + 1)
        let (before, held) = splitAt firstBlock sizes
        VU.take wanted . VU.drop (skip - numbersBefore firstBlock) <$> blocks firstBlock lastBlock (sum before) (sum held)
  Just top
    | blockCount == 1 -> pageArray <$> blocks 0 0 0 (most 1)
    | otherwise -> do
        entries <- directory blockCount
        -- The numbers at or below the start begin in the last block
        -- whose newest number is above it, or in the first block. That
        -- block can hold none of them, and each block after it holds
        -- 1,024, so this many blocks hold the page.
        let startBlock = max 0 (length (takeWhile ((> top) . fst) entries) - 1)
            endBlock = min (blockCount - 1) (startBlock + (skip + wanted + historyBlockLength - 1) `div` historyBlockLength)
            (before, held) = splitAt startBlock (map snd entries)
        pageArray <$> blocks startBlock endBlock (sum before) (sum (take (endBlock - startBlock + 1) held))
  where
    start = found.start
    -- 'pageOf' on the array
    pageArray = VU.take page.limit . VU.drop page.skip . maybe id (\top -> VU.dropWhile (> top)) page.from
    lengths = historyBlockLengths start.txCount
    blockCount = length lengths
    -- The page without a start, as ranks in the history, newest first
    skip = min start.txCount (max 0 page.skip)
    wanted = min (start.txCount - skip) (max 0 page.limit)
    firstBlock = blockOfRank skip
    lastBlock = blockOfRank (skip + wanted - 1)
    -- The block of the number at a rank: the newest block can have fewer
    -- numbers than the others
    blockOfRank rank = case lengths of
      newestLength : _ | rank >= newestLength -> 1 + (rank - newestLength) `div` historyBlockLength
      _ -> 0
    numbersBefore block = sum (take block lengths)
    -- The most bytes of this many blocks, and never more than the history
    most count = min (start.size - start.historyAt) (count * maxHistoryBlockSize)
    -- The first entries of the table of the blocks
    directory count = except . decodeDirectory =<< part file found start.directoryAt (directoryEntrySize * count)
    -- The numbers of the blocks from one to another, which start at this
    -- offset of the history and take this many bytes at most. The bytes
    -- that the lookup read are tried first: they often hold the newest
    -- block, though not the most bytes that it could take.
    blocks from to offset size =
      let counts = take (to - from + 1) (drop from lengths)
          decode = fmap (VU.concat . map snd) . decodeHistoryBlocks counts
          at = start.historyAt + offset
       in case decode (BS.take size (BS.drop at found.loaded)) of
            Right numbers | at < BS.length found.loaded -> pure numbers
            _ -> except . decode =<< part file found at (min size (start.size - at))
