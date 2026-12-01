{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Files.Address.Join
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The record of an address in the base file and its record in the recent
-- file, joined into one answer, or into one record of a new base.
--
-- == The problem
--
-- The base address file has 49 GB on mainnet and is written again only
-- by a join, every few months. What the blocks after it change goes to a
-- small recent file, which is written again at each fold. So an address
-- can have two records, and an answer must be the one that a single file
-- of the whole chain would give.
--
-- == What a recent record says
--
-- The record of the recent file is about the blocks after the base
-- only. Its history is the transactions of these blocks, which all have
-- numbers above those of the base. Its unspent outputs are those that
-- these blocks made and that are still unspent. Its total received is
-- what these blocks paid. And it lists the outputs of the base record
-- that these blocks spent, with their amounts.
--
-- So the join never changes an entry:
--
-- * the totals are sums and differences of the two starts
--   ('joinTotals'), with no read of a list: the question of the balance
--   costs the same two reads as before;
-- * the history is the recent history, then the base history;
-- * the unspent outputs are the recent ones, then those of the base
--   that the recent record does not list as spent ('withoutSpent').
--
-- 'newestOfBoth' pages through two such lists, and reads the base only
-- when the recent list does not fill the page.
--
-- 'joinRecords' gives the one record that says the same as the two, and
-- 'joinPart' a part of the new base that replaces both files when the
-- recent file has grown too large ("Haskoin.Indexer.Follow.Join"). Both
-- copy the bytes of the base that the recent blocks do not change, which
-- is nearly all of them.
--
-- Everything here is pure, on what "Haskoin.Indexer.Files.Address.Record"
-- and "Haskoin.Indexer.Files.Address.Lookup" decoded, or on the bytes of
-- records.
module Haskoin.Indexer.Files.Address.Join
  ( Totals (..),
    joinTotals,
    withoutSpent,
    newestOfBoth,
    joinRecords,
    joinPart,
  )
where

import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Ord (Down (..))
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word64)
import Haskoin.Indexer.Files.Address.Lookup (Page (..))
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Kind (..), Output (..), Parts (..), Start (..), decodeRecord, encodeParts, outputAt, outputSize, recentAsBase, recordSizeAt, splitBase)
import Haskoin.Indexer.Files.Sorted (bytesBelow)
import Haskoin.Indexer.Scan.AddressKey (addressKeySize)

-- | What the settled blocks say of an address, for the question of its
-- balance. The mempool layer adds its part to this.
data Totals = Totals
  { -- | the count of its transactions
    txCount :: !Word64,
    -- | the count of its unspent outputs
    unspentCount :: !Word64,
    -- | the sum of its unspent outputs, in satoshis
    balance :: !Word64,
    -- | the total that it received, in satoshis
    received :: !Word64
  }
  deriving (Eq, Show)

-- | The totals of an address from the start of its record in the base
-- file and the start of its record in the recent file, for an address
-- that has either. 'Nothing' for an address that has neither.
--
-- Refused: a recent record that says that more outputs of the base are
-- spent, or a larger amount, than the base record has. The two files
-- are then not of the same chain.
joinTotals :: Maybe Start -> Maybe Start -> Either String (Maybe Totals)
joinTotals Nothing Nothing = Right Nothing
joinTotals base recent = do
  when (spentCount > unspentOf base || spentAmount > balanceOf base) $
    Left "a recent address record spends more than its base record has"
  pure . Just $
    Totals
      { txCount = total (\start -> fromIntegral start.txCount),
        unspentCount = total (\start -> fromIntegral start.unspentCount) - spentCount,
        balance = total (\start -> start.balance) - spentAmount,
        received = total (\start -> start.received)
      }
  where
    total :: (Start -> Word64) -> Word64
    total field = maybe 0 field base + maybe 0 field recent
    spentCount = maybe 0 (\start -> fromIntegral start.spentCount) recent
    spentAmount = maybe 0 (\start -> start.spentAmount) recent
    unspentOf = maybe 0 (\start -> fromIntegral start.unspentCount)
    balanceOf = maybe 0 (\start -> start.balance)

-- | The bytes of the unspent outputs of a base record without the
-- outputs that the recent record lists as spent: the runs of outputs
-- between them, in their order, which are copied as they are. Both
-- lists are in the order of an address record, so each spent output is
-- searched by halves after the one before it, and no other output is
-- decoded: an address can have hundreds of thousands.
--
-- Refused: a spent output that the list does not have, with its amount.
withoutSpent ::
  -- | the spent outputs of the recent record
  VU.Vector Output ->
  -- | the bytes of the unspent outputs of the base record
  ByteString ->
  Either String [ByteString]
withoutSpent spent unspent = go 0 (VU.toList spent)
  where
    count = BS.length unspent `div` outputSize
    -- The outputs from this rank on are not taken yet
    go :: Int -> [Output] -> Either String [ByteString]
    go from [] = Right (run from count)
    go from (gone : rest)
      | place < count && outputAt unspent place == gone = (run from place <>) <$> go (place + 1) rest
      | otherwise = Left "a recent address record spends an output that its base record does not have"
      where
        place = firstFrom gone from count
    -- The bytes of the outputs from a rank to before another, if any
    run from to = [BS.take ((to - from) * outputSize) (BS.drop (from * outputSize) unspent) | to > from]
    -- The first rank from low to before high whose output is not before
    -- an output, or high when none is
    firstFrom :: Output -> Int -> Int -> Int
    firstFrom output low high
      | low >= high = low
      | rank (outputAt unspent middle) < rank output = firstFrom output (middle + 1) high
      | otherwise = firstFrom output low middle
      where
        middle = (low + high) `div` 2
    rank o = (Down o.tx, o.position)

-- | A page of a list that is in two parts, the recent part first: the
-- history of an address, or its unspent outputs. Each part is given as
-- the function that reads a page of it.
--
-- The recent part is asked for the page and for what the page leaves
-- out before it. When that fills the page, the base part is not read.
-- Else the base part is asked for the rest.
newestOfBoth ::
  (Monad m) =>
  -- | a page of the recent part
  (Page -> m [a]) ->
  -- | a page of the base part
  (Page -> m [a]) ->
  Page ->
  m [a]
newestOfBoth recent base page = do
  first <- recent page {skip = 0, limit = needed}
  let found = length first
      fromRecent = take limit (drop skip first)
  if found >= needed
    then pure fromRecent
    else (fromRecent <>) <$> base page {skip = skip - min skip found, limit = limit - length fromRecent}
  where
    skip = max 0 page.skip
    limit = max 0 page.limit
    -- The sum, or the largest number when the sum passes it
    needed = if limit > maxBound - skip then maxBound else skip + limit

-- | The base record that says what a base record and a recent record of
-- the same address say together, from their bytes.
--
-- The recent record is decoded whole: it holds the recent blocks only.
-- Of the base record, only the newest block of the history is: the new
-- transactions fill it. Its older blocks, and its unspent outputs between
-- those that the recent record spends, are copied as they are: see
-- t'Parts'.
-- The record of a busy address of mainnet has millions of transactions,
-- which a join would otherwise decode and write back one by one.
--
-- Refused: records of two addresses, a recent history that is not above
-- the base history, a spent output that the base record does not have,
-- and records that do not decode.
joinRecords ::
  -- | the record of the base file
  ByteString ->
  -- | the record of the recent file
  ByteString ->
  Either String ByteString
joinRecords base recent = do
  old <- splitBase base
  (new, _) <- decodeRecord Recent recent
  unless (old.key == new.key) (Left "the two records of a join are of two addresses")
  unless (VU.null new.history || VU.null old.newHistory || VU.last new.history > VU.head old.newHistory) $
    Left "the history of a recent address record is not above the history of its base record"
  kept <- withoutSpent new.spent (BS.concat old.oldOutputs)
  let spentAmount = VU.foldl' (\total output -> total + output.amount) 0 new.spent
  when (spentAmount > old.oldBalance) (Left "a recent address record spends more than its base record has")
  encodeParts
    Parts
      { key = old.key,
        received = old.received + new.received,
        newOutputs = new.unspent,
        oldOutputs = kept,
        oldBalance = old.oldBalance - spentAmount,
        newHistory = new.history <> old.newHistory,
        oldBlocks = old.oldBlocks
      }

-- | A part of a new base file, from the records of the same keys in the
-- base file and in the recent file, each as whole records in the order
-- of the keys: the bytes of the records of that part of the new file, in
-- the order of the keys.
--
-- A record of an address that only the base has is copied with no
-- decoding: this is nearly every record of the 49 GB of mainnet. The
-- base records between two recent ones are copied as one run, and only
-- the records that a recent one joins or follows are walked. The
-- function finds for a key a place of the base records where the walk
-- to the key may start: the start of the block of the key, from the
-- table of first keys, so that no walk is longer than a block.
--
-- Refused, with the reason: a record that is not whole, recent records
-- whose keys do not rise, a pair of records that 'joinRecords' refuses, and
-- a recent record that spends an output when the base has no record of
-- its address.
joinPart ::
  -- | for a key, an offset of the base records at a record and not past
  -- the record of the key, or the place where it would be
  (ByteString -> Int) ->
  -- | the base records
  ByteString ->
  -- | the recent records
  ByteString ->
  Either String ByteString
joinPart near bases recents = BS.concat . reverse <$> go 0 0 BS.empty []
  where
    -- The bytes of the base from the offset from on are not in the
    -- pieces yet, nor the recent records from the offset at on
    go :: Int -> Int -> ByteString -> [ByteString] -> Either String [ByteString]
    go !from !at before pieces
      | at >= BS.length recents = Right (BS.drop from bases : pieces)
      | recentSize < addressKeySize + 1 || at + recentSize > BS.length recents = Left ("the recent address record at offset " <> show at <> " of a part is not whole")
      | key <= before = Left ("the recent address record at offset " <> show at <> " of a part has a key that is not above the key before it")
      | otherwise = do
          let start = max from (min (BS.length bases) (near key))
          place <- (start +) <$> bytesBelow addressKeySize recordSizeAt key (BS.drop start bases)
          let copied = BS.take (place - from) (BS.drop from bases)
              baseSize = recordSizeAt bases place
          if place < BS.length bases && BS.take addressKeySize (BS.drop place bases) == key
            then (\joined -> go (place + baseSize) (at + recentSize) key (joined : copied : pieces)) =<< joinRecords (BS.take baseSize (BS.drop place bases)) recent
            else (\new -> go place (at + recentSize) key (new : copied : pieces)) =<< recentAsBase recent
      where
        recentSize = recordSizeAt recents at
        recent = BS.take recentSize (BS.drop at recents)
        key = BS.take addressKeySize recent
