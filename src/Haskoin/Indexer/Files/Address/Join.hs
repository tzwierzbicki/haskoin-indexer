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
-- The base address file has 50 GB and is written once. What the blocks
-- after it change goes to a small recent file, which is written again at
-- each fold. So an address can have two records, and an answer must be
-- the one that a single file of the whole chain would give.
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
-- So the join never changes an entry, and needs no search:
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
-- 'joinData' gives the one record that says the same as the two, and
-- 'joinRecords' the records of the new base that replaces both files
-- when the recent file has grown too large.
--
-- Everything here is pure, on what "Haskoin.Indexer.Files.Address.Record"
-- and "Haskoin.Indexer.Files.Address.Lookup" decoded.
module Haskoin.Indexer.Files.Address.Join
  ( Totals (..),
    joinTotals,
    withoutSpent,
    newestOfBoth,
    joinData,
    joinRecords,
  )
where

import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.Ord (Down (..), comparing)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word64)
import Haskoin.Indexer.Files.Address.Lookup (Page (..))
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Kind (..), Output (..), Start (..), decodeRecord, encodeRecord, recordFrame)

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

-- | The unspent outputs of a base record that are still unspent: the
-- list without the outputs that the recent record lists as spent. Both
-- lists are in the order of an address record.
--
-- Refused: a spent output that the list does not have, with its amount.
withoutSpent ::
  -- | the spent outputs of the recent record
  [Output] ->
  -- | the unspent outputs of the base record
  [Output] ->
  Either String [Output]
withoutSpent [] unspent = Right unspent
withoutSpent (_ : _) [] = Left "a recent address record spends an output that its base record does not have"
withoutSpent (gone : spent) (output : unspent) = case comparing rank gone output of
  -- The spent output would be before this one, and is not there
  LT -> withoutSpent (gone : spent) []
  EQ
    | gone == output -> withoutSpent spent unspent
    | otherwise -> withoutSpent (gone : spent) []
  GT -> (output :) <$> withoutSpent (gone : spent) unspent
  where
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

-- | The one record that says what a base record and a recent record of
-- the same address say together, as a record of a base.
--
-- Refused: records of two keys, a recent history that is not above the
-- base history, and a spent output that the base record does not have.
joinData ::
  -- | the record of the base file
  AddressData ->
  -- | the record of the recent file
  AddressData ->
  Either String AddressData
joinData base recent = do
  unless (base.key == recent.key) (Left "the two records of a join are of two addresses")
  unless (VU.null recent.history || VU.null base.history || VU.last recent.history > VU.head base.history) $
    Left "the history of a recent address record is not above the history of its base record"
  kept <- withoutSpent (VU.toList recent.spent) (VU.toList base.unspent)
  pure
    AddressData
      { key = base.key,
        received = base.received + recent.received,
        history = recent.history <> base.history,
        unspent = recent.unspent <> VU.fromList kept,
        spent = VU.empty
      }

-- | The records of a new base file, from the records of the base file
-- and those of the recent file, each list in the order of the keys. The
-- answer is in that order, and is the bytes of the new file: it goes to
-- 'Haskoin.Indexer.Files.Address.Build.addressStream' as it is.
--
-- A record of an address that only the base has is passed on with no
-- decoding: this is nearly every record of the 50 GB. The lists are read
-- as far as the answer is, so the join of two whole files holds two
-- records in memory at a time.
--
-- The list ends with the reason at the first record that cannot be
-- joined: one that 'joinData' refuses, or a recent record that spends an
-- output when the base has no record of its address.
joinRecords ::
  -- | the records of the base file
  [ByteString] ->
  -- | the records of the recent file
  [ByteString] ->
  [Either String ByteString]
joinRecords bases [] = map Right bases
joinRecords [] (recent : recents) = thenRest (onlyRecent recent) [] recents
joinRecords (base : bases) (recent : recents) = case compare <$> keyOf base <*> keyOf recent of
  Left problem -> [Left problem]
  Right LT -> Right base : joinRecords bases (recent : recents)
  Right GT -> thenRest (onlyRecent recent) (base : bases) recents
  Right EQ -> thenRest (ofBoth base recent) bases recents
  where
    keyOf = fmap fst . recordFrame

-- | One record of a join, then the join of the records that are left, or
-- the reason why the join ends.
thenRest :: Either String ByteString -> [ByteString] -> [ByteString] -> [Either String ByteString]
thenRest (Left problem) _ _ = [Left problem]
thenRest record bases recents = record : joinRecords bases recents

-- | The base record of an address that is new since the base was written,
-- from its recent record.
onlyRecent :: ByteString -> Either String ByteString
onlyRecent recent = do
  (address, _) <- decodeRecord Recent recent
  unless (VU.null address.spent) (Left "a recent address record spends an output, and the base has no record of its address")
  encodeRecord Base address

-- | The base record that says what the two records of an address say.
ofBoth :: ByteString -> ByteString -> Either String ByteString
ofBoth base recent = do
  (old, _) <- decodeRecord Base base
  (new, _) <- decodeRecord Recent recent
  encodeRecord Base =<< joinData old new
