{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Settled.Addresses
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the settled blocks say of an address: its totals, its
-- transactions and its unspent outputs, from its records in the address
-- files and the facts of the transactions that the records name.
--
-- == The problem
--
-- The address file says how much an address holds, and which transaction
-- numbers pay it or spend from it. An answer of the wallet wants ids, and
-- for an unspent output its index in its transaction and its script.
--
-- == The design
--
-- An address has a record in the base file, in the recent file, or in
-- both: the recent file holds what the blocks of the folds since the
-- first build changed, and the outputs of the base record that they
-- spent ("Haskoin.Indexer.Files.Address.Join"). The totals are the start
-- of each record, one read for each file
-- ("Haskoin.Indexer.Files.Address.Lookup"). A list reads the records,
-- the recent one first, then the facts of the transactions that they
-- name ("Haskoin.Indexer.Settled.Rows").
module Haskoin.Indexer.Settled.Addresses
  ( Records (..),
    findRecords,
    settledTotals,
    settledHistory,
    settledUnspent,
    newestOutputs,
    wholeGroups,
    unspentOrder,
  )
where

import Control.Monad.Trans.Class (lift)
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..), comparing)
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, byteSwap32)
import Haskoin.Indexer.Files.Address.Join (Totals (..), joinTotals, newestOfBoth)
import Haskoin.Indexer.Files.Address.Lookup (Found (..), Page (..), findAddress, historyArray, spentArray, unspentArray)
import Haskoin.Indexer.Files.Address.Record (Kind (..), Output (..), Start (..))
import Haskoin.Indexer.Kernel.Lookup (DirectFile, foundIn, startIn)
import Haskoin.Indexer.Node.BlockFiles (File)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Settled.Index
import Haskoin.Store.Data (Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..))

-- | The records of an address in the two address files, each with one
-- read: 'Nothing' for a file that has none.
data Records = Records
  { base :: !(Maybe Found),
    recent :: !(Maybe Found)
  }

-- | The records of an address in the address files: none for an address
-- that no settled block pays.
findRecords :: Index n -> AddressKey -> Lookup Records
findRecords index key = uncurry Records <$> inBothFiles index foundIn id key

-- | The totals of an address in the settled blocks: all zero for an
-- address that none pays. They are the start of each of its records, so
-- the kernel keeps no byte of a record for them.
settledTotals :: Index n -> AddressKey -> Lookup Totals
settledTotals index key = do
  (base, recent) <- inBothFiles index startIn (\found -> found.start) key
  orDefect AddressFile (fromMaybe zero <$> joinTotals base recent)
  where
    zero = Totals {txCount = 0, unspentCount = 0, balance = 0, received = 0}

-- | What a question wants of the record of an address in the base file and
-- in the recent file: from the kernel, or made of the record that
-- 'findAddress' finds.
inBothFiles :: Index n -> (Kind -> DirectFile -> AddressKey -> IO (Maybe (Maybe a))) -> (Found -> a) -> AddressKey -> Lookup (Maybe a, Maybe a)
inBothFiles index fromKernel ofFound key = do
  base <- findIn Base ((\direct -> direct.addresses.base) <$> index.direct) index.addresses.base
  recent <- maybe (pure Nothing) (findIn Recent ((\direct -> direct.addresses.recent) =<< index.direct)) index.addresses.recent
  pure (base, recent)
  where
    findIn kind direct sorted =
      kernelOr direct (\file -> fromKernel kind file key) $
        orDefect AddressFile . fmap (fmap ofFound) =<< lift (findAddress kind sorted.keys sorted.file key)
{-# INLINE inBothFiles #-}

-- | The numbers of the transactions of the history of an address that a
-- page wants, newest first: those of the recent record, then those of the
-- base record.
settledHistory :: Index n -> Records -> Page -> Lookup (VU.Vector Word32)
settledHistory index records = newestOfBoth (pageIn index.addresses.recent records.recent) (pageIn (Just index.addresses.base) records.base)
  where
    pageIn file found page = case (,) <$> file <*> found of
      Nothing -> pure VU.empty
      Just (sorted, record) -> orDefect AddressFile =<< lift (historyArray sorted.file record page)

-- | The newest unspent outputs of an address in the settled blocks, at or
-- below a transaction number when one is given: so many at least, or all
-- of them, and with them every other output of the transaction of the
-- last one. Those of the recent record come first, all of them, then
-- those of the base record that the recent record does not spend: see
-- 'newestOutputs'.
settledUnspent :: Index n -> Records -> Maybe Word32 -> Int -> Lookup (VU.Vector Output)
settledUnspent index records from atLeast = do
  (newer, spent) <- case (,) <$> index.addresses.recent <*> records.recent of
    Nothing -> pure (VU.empty, VU.empty)
    Just (sorted, found) -> do
      newer <- newestIn sorted.file found from found.start.unspentCount
      spent <- orDefect AddressFile =<< lift (spentArray sorted.file found)
      pure (newer, spent)
  newestOutputs newer spent older atLeast
  where
    older = case records.base of
      Nothing -> \_ -> pure VU.empty
      Just found -> newestIn index.addresses.base.file found from

-- | The newest outputs of two lists of an address, the newer list first:
-- so many at least, or all of them, with every other output of the
-- transaction of the last one, as 'wholeGroups' cuts them.
--
-- The newer list is whole, and its blocks are above those of the older
-- list. The older list is asked for as many more outputs as the newer
-- list spends of it, so that what is left after the spent ones are taken
-- out is still enough.
newestOutputs ::
  (Monad m) =>
  -- | the outputs of the newer list, all of them, newest first
  (VU.Vector Output) ->
  -- | the outputs of the older list that the newer one spends
  (VU.Vector Output) ->
  -- | the newest outputs of the older list, so many at least, with
  -- every other output of the transaction of the last one
  (Int -> m (VU.Vector Output)) ->
  -- | how many outputs at least
  Int ->
  m (VU.Vector Output)
newestOutputs newer spent older atLeast = do
  rest <- older (atLeast `plus` VU.length spent)
  let gone = Set.fromList [(output.tx, output.position) | output <- VU.toList spent]
      kept = if VU.null spent then rest else VU.filter (\output -> (output.tx, output.position) `Set.notMember` gone) rest
      both = if VU.null newer then kept else newer VU.++ kept
  -- Every transaction of both lists is whole: the cut keeps it so
  pure (fromMaybe both (wholeArray atLeast True both))
  where
    -- A sum that stops at the largest number, for a list asked whole
    plus a b = if a > maxBound - b then maxBound else a + b

-- | The newest unspent outputs of one record of an address, at or below
-- a transaction number when one is given: so many at least, or all of
-- them, and with them every other output of the transaction of the last
-- one.
--
-- haskoin-store orders the outputs of one transaction by the bytes of
-- their index, which puts output 256 before output 1, and the address
-- file by their index. A page of the address file that ends inside a
-- transaction may then lack an output that haskoin-store would put in the
-- page: the whole transaction is taken, and the answer orders and cuts
-- the outputs as haskoin-store does. When the outputs read end inside a
-- transaction, twice as many are read again, from a search again when
-- there is a start: a transaction rarely pays one address hundreds of
-- times.
newestIn :: File IO -> Found -> Maybe Word32 -> Int -> Lookup (VU.Vector Output)
newestIn file found from atLeast =
  -- One more than asked, which shows whether the last one ends its
  -- transaction
  grow (if atLeast >= count then count else atLeast + 1)
  where
    count = found.start.unspentCount
    outputs size = orDefect AddressFile =<< lift (unspentArray file found Page {from, skip = 0, limit = size})
    -- Fewer outputs than asked are all those from the start
    wanted size got = maybe (grow (min count (2 * size))) pure (wholeArray atLeast (size >= count || VU.length got < size) got)
    grow size = wanted size =<< outputs size

-- | The first outputs of a list, so many of them, with every other output
-- of the transaction of the last one: see 'settledUnspent'. 'Nothing'
-- when the outputs given end before that transaction does, and are not
-- the whole list.
wholeGroups ::
  -- | how many outputs at least
  Int ->
  -- | whether the outputs given are the whole list
  Bool ->
  [Output] ->
  Maybe [Output]
wholeGroups atLeast whole outputs
  | atLeast <= 0 = Just []
  | otherwise = case drop (atLeast - 1) outputs of
      [] | whole -> Just outputs
      [] -> Nothing
      boundary : after ->
        let (same, others) = span (\output -> output.tx == boundary.tx) after
         in if null others && not whole then Nothing else Just (take atLeast outputs <> same)

-- | 'wholeGroups' on an array: a slice of it.
wholeArray :: Int -> Bool -> VU.Vector Output -> Maybe (VU.Vector Output)
wholeArray atLeast whole outputs
  | atLeast <= 0 = Just VU.empty
  | VU.length outputs < atLeast = if whole then Just outputs else Nothing
  | otherwise =
      let boundary = VU.unsafeIndex outputs (atLeast - 1)
          same = VU.length (VU.takeWhile (\output -> output.tx == boundary.tx) (VU.unsafeDrop atLeast outputs))
       in if atLeast + same == VU.length outputs && not whole then Nothing else Just (VU.unsafeTake (atLeast + same) outputs)

-- | The order of haskoin-store for unspent outputs, newest first: by
-- block and place in the block, falling, then by the bytes of the output
-- point, rising. The bytes of the index of an output are least
-- significant first, so output 256 of a transaction comes before output
-- 1.
--
-- The bytes are not made: a hash compares as its bytes do, and the bytes
-- of an index compare as the index with its bytes swapped. An encoding
-- for each comparison made 30 million strings of bytes to sort the 1.5
-- million unspent outputs of the largest record of mainnet.
unspentOrder :: Unspent n -> Unspent n -> Ordering
unspentOrder = comparing (\unspent -> Down (unspent.block, Down (unspent.outpoint.hash, byteSwap32 unspent.outpoint.index)))
