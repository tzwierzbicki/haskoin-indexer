{-# LANGUAGE BangPatterns #-}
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
-- name, several at once: the id from the table of ids, the place in the
-- chain from the table of blocks, and for an unspent output where the
-- outputs of its transaction start, from the file of transactions
-- ("Haskoin.Indexer.Settled.Txs"). No transaction is read from the
-- node's files: an address can have millions of unspent outputs, and the
-- transactions of a page of 200,000 of them took most of its time.
--
-- The script of an unspent output is the script of the address that the
-- question asks. The record holds the outputs whose script has the key of
-- the address, the first 12 bytes of the SHA-256 of the script
-- ("Haskoin.Indexer.Scan.AddressKey"). A script has a key only when
-- haskoin-core gives it an address, and it is then the script that
-- haskoin-core makes of that address, byte for byte: each kind of address
-- of the Bitcoin networks is one form with the shortest pushes, and the
-- same form with longer pushes has no address. So the script of every
-- output of the record is the script of the address, unless two scripts
-- share the first 12 bytes of their SHA-256, which takes about 2^48 tries
-- to someone who makes both (@docs\/design\/choices.md@, "Why these choices").
-- Each output was once checked against its transaction, but that check
-- compared the same 12 bytes, and found no such pair either.
--
-- On Bitcoin Cash, the script field of an output that holds tokens starts
-- with a token prefix, which the address does not give: haskoin-store
-- gives the whole field, and the wallet tells such an output by its
-- first byte. Its record has the mark of "Haskoin.Indexer.Scan.Tokens"
-- in its amount, and only an output with the mark has its transaction
-- read from the node's files, for its field (@docs\/design\/edge-cases.md@, edge case
-- 11).
module Haskoin.Indexer.Settled.Addresses
  ( Records (..),
    findRecords,
    settledTotals,
    settledHistory,
    txRefs,
    settledUnspent,
    newestOutputs,
    wholeGroups,
    unspentsOf,
    unspentsIn,
    unspentOrder,
  )
where

import Control.Applicative ((<|>))
import Control.Monad (forM, zipWithM)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (except, throwE)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.List (sortBy, zipWith4)
import Data.List.NonEmpty qualified as NE
import Data.Maybe (fromMaybe, isJust, listToMaybe)
import Data.Ord (Down (..), comparing)
import Data.Set qualified as Set
import Data.Vector qualified as V
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, byteSwap32)
import Haskoin.Address (scriptToAddressBS)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Files.Address.Join (Totals (..), joinTotals, newestOfBoth)
import Haskoin.Indexer.Files.Address.Lookup (Found (..), Page (..), findAddress, historyArray, spentArray, unspentArray)
import Haskoin.Indexer.Files.Address.Record (Kind (..), Output (..), Start (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), holdsTx)
import Haskoin.Indexer.Files.Txs (outputIndex)
import Haskoin.Indexer.Kernel.Lookup (DirectFile, foundIn, startIn)
import Haskoin.Indexer.Networks (hasTokens)
import Haskoin.Indexer.Node.BlockFiles (File)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Scan.BuildRecord (TxPlace (..))
import Haskoin.Indexer.Scan.Tokens (holdsTokens, withoutMark)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (SettledTx (..), inChain, nearSlices, placesOf, readTx)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Store.Data (BlockRef (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), Tx (..), TxOut (..))
import Haskoin.Util (eitherToMaybe)
import Text.Printf (printf)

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

-- | Transactions by their numbers, each by its id and its place in the
-- chain, in the order of the numbers. The place comes from the table of
-- blocks, in memory, and the id from the table of ids: no transaction is
-- read, and none is hashed. Each transaction was read from the node's
-- files and hashed before the table of ids: 1.16 s for the 200,000
-- newest transactions of the largest record of mainnet.
--
-- The numbers are cut into runs of near numbers ('nearSlices'), and each
-- run reads its ids with one read and works out its places and its
-- items, on the threads of 'inParallel': from memory on as many threads
-- as the cores, and the runs whose reads wait for the drive @readsAtOnce@
-- at a time. The threads so share all the work of the page. Before, the
-- places of a whole page were worked out on one thread while its ids
-- were read on the others ('togetherFor'): beside two clients that asked
-- pages of 200,000 transactions, light requests waited 3.1 to 3.5 ms at
-- the median, against 1.2 to 1.5 now, and a page alone took 61 to 63 ms,
-- against 48 to 49 (testnet4, 4 cores, warm, 2026-12-05). Runs taken 4
-- at a time gave the same page, and light requests that waited 1.2 to
-- 1.7 ms, against 0.8 to 1.3 run by run in the same screen.
txRefs :: Confirmed n -> VU.Vector Word32 -> Lookup [TxRef]
txRefs confirmed numbers = do
  inChain confirmed AddressFile (VU.toList numbers)
  concat <$> inParallel confirmed.index (refsOf . VU.toList) (nearSlices numbers)
  where
    -- The places are worked out on the thread of the run, into an array,
    -- and the references are made as the answer is written: a list of
    -- them, made here, lived until the answer was written, and each
    -- collection of the young heap copied it
    refsOf run = do
      ids <- confirmed.ids run
      places <- except (withBlocks (\number (height, entry) -> (height, number - entry.firstTx)) confirmed run)
      let !packed = VU.fromListN (length run) places
      pure (zipWith (\(height, position) txid -> TxRef {block = BlockRef {height, position}, txid}) (VU.toList packed) ids)

-- | The place in the chain of a transaction, from its number and its block.
refAt :: Word32 -> (BlockHeight, BlockEntry) -> BlockRef
refAt number (height, entry) = BlockRef {height, position = number - entry.firstTx}

-- | What a function makes of transactions by their numbers and their
-- blocks, the height and the entry of each, in the order of the numbers.
-- The entry of a block serves the numbers after it that it holds: a page
-- of a history has many transactions of one block. The 200,000 newest
-- transactions of the largest record of mainnet lie in 41,253 blocks:
-- their places took 39 to 51 ms so, and 110 to 137 ms with a search of
-- the table and a decoded entry for each.
withBlocks :: (Word32 -> (BlockHeight, BlockEntry) -> a) -> Confirmed n -> [Word32] -> Either Failure [a]
withBlocks make confirmed = go Nothing []
  where
    -- one strict loop, the first defect in the order of the numbers: a
    -- list of lookups, each sequenced, allocated 270 bytes a number
    go before done = \case
      [] -> Right (reverse done)
      number : rest -> case before of
        Just block@(_, entry) | holdsTx entry number -> let !a = make number block in go before (a : done) rest
        _ -> case confirmed.heightOfTx number of
          Nothing -> Left (IndexDefect AddressFile (printf "it names transaction %d, and the chain has %d" number confirmed.txCount))
          Just height -> case confirmed.entryAt height of
            Nothing -> Left (IndexDefect TableOfBlocks (printf "it has no block at height %d" height))
            Just entry -> let block = (height, entry); !a = make number block in go (Just block) (a : done) rest
{-# INLINE withBlocks #-}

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

-- | Unspent outputs of an address as haskoin-store answers them, in the
-- order given, from the index alone: no transaction is read, and none is
-- decoded or hashed. The record of each output gives its amount, its
-- transaction and its position among the outputs of its block; the table
-- of ids gives the id of the transaction, the table of blocks its place
-- in the chain, and the file of transactions where its outputs start,
-- which gives the index of the output ('placesOf'). The transactions are
-- taken by runs of numbers near each other ('nearSlices'), with one read of
-- each file for a run, several runs at once; the tip layer gives its own
-- from memory. A run is answered whole before the next one is taken, so
-- that a page of 200,000 outputs keeps the facts of a few runs at a
-- time, and not those of every transaction of the page.
--
-- The script of each output is the script of the address, which the
-- caller gives, and its address the one of that script: see the head of
-- the module. On a network with tokens, an output whose record has the
-- mark of the tokens is the exception: its transaction is read and
-- decoded, for the script field of the output, which must be a token
-- prefix and the script of the address; a Bitcoin index has no mark. A
-- record whose position falls outside the outputs of its
-- transaction is a defect of the address file. Nothing else of the record
-- is checked, as for the totals and the history.
unspentsOf :: (KnownNetwork n) => Confirmed n -> ByteString -> [Output] -> Lookup [Unspent n]
unspentsOf confirmed script = unspentsIn confirmed True script . VU.fromList

-- | 'unspentsOf' for outputs in an array, as the records give them: made
-- now, on the threads of the runs, or as the answer is written. The
-- outputs of one address are made as the answer is written; those of
-- several now, as the order of them all is made of them.
unspentsIn :: (KnownNetwork n) => Confirmed n -> Bool -> ByteString -> VU.Vector Output -> Lookup [Unspent n]
unspentsIn confirmed now script outputs = do
  runs <- inParallel confirmed.index ofRun (outputRuns outputs)
  -- Each run is in the order of haskoin-store, and the runs follow each
  -- other in it, newest first, as the records give them: the outputs are
  -- made as the answer is written. Otherwise they are made here and
  -- sorted, as a stable sort of the whole list would give them.
  pure $
    if and (zipWith (\one next -> keyBefore one.lastKey next.firstKey) runs (drop 1 runs))
      then concatMap (\run -> run.made) runs
      else sortBy unspentOrder (concatMap (\run -> run.made) runs)
  where
    address = eitherToMaybe (scriptToAddressBS script)
    -- A run: the numbers of its transactions, and the outputs from its
    -- first one on, which it takes while they are of its numbers. No list
    -- of groups is made, nor a list of outputs for each run: a page of
    -- 200,000 outputs of one address made a group and a key for each
    -- transaction, and a copy of the groups cut into runs.
    ofRun (run, outs) = do
      let numbers = VU.toList run
      -- The blocks first: they refuse a number past the chain, which the
      -- table of ids must not be given
      blocks <- except (withBlocks ends confirmed numbers)
      ids <- confirmed.ids numbers
      places <- placesOf confirmed AddressFile numbers
      facts <- sequence (zipWith4 factsOf numbers ids places blocks)
      if tokens
        then madeRun . concat <$> zipWithM answer facts (take (length numbers) (NE.groupWith (\output -> output.tx) (VU.toList outs)))
        else -- Checked here, on the thread of the run, and not by the
        -- caller once every run is done
          either throwE pure ((if now then plainNow else plainRun ids) (zip [0 ..] (zip numbers facts)) outs)
    -- The outputs of a run with no tokens: checked in one strict loop,
    -- then what each one needs kept in an array (the rank of its
    -- transaction in the run, its block, its index and its amount), in
    -- the order of haskoin-store, from which the outputs are made as the
    -- answer is written. A page of 200,000 outputs kept them all on the
    -- heap until then, and the collector copied them. The records give
    -- the outputs of one transaction in the order of their positions,
    -- which is not always that of the bytes of their index.
    plainRun ids facts outs = do
      let checked = checkedIn outs
          step = stepIn outs
      count <- checked facts 0 0
      let given = VU.unfoldrExactN count step (facts, 0)
          !rows
            | pairwiseIn (\one next -> keyOrder (keyOfRow one) (keyOfRow next) /= GT) given = given
            | otherwise = VU.fromListN count (sortBy (\one next -> keyOrder (keyOfRow one) (keyOfRow next)) (VU.toList given))
          !txids = V.fromListN (length facts) ids
      Right $! Run {firstKey = keyOfRow <$> rows VU.!? 0, lastKey = keyOfRow <$> rows VU.!? (count - 1), made = madeOf txids rows}
    -- The outputs of a run with no tokens, made now in one strict loop
    plainNow facts outs = go facts 0 []
      where
        go remaining !at done = case remaining of
          (_, (number, (block, txid, place, end))) : more
            | at < VU.length outs,
              output <- VU.unsafeIndex outs at ->
                if output.tx == number
                  then case outputIndex place output.position of
                    Just index
                      | output.position < end ->
                          let !unspent = Unspent {block, outpoint = OutPoint {hash = txid, index}, value = Satoshi (withoutMark output.amount), script, address}
                           in go remaining (at + 1) (unspent : done)
                    _ -> Left (notHeld output)
                  else go more at done
          _ -> Right $! madeRun (reverse done)
    notHeld output = IndexDefect AddressFile (printf "it gives output %d of the block to transaction %d, which does not have it" output.position output.tx)
    checkedIn outs facts !at !count = case facts of
      (_, (number, (_, _, place, end))) : more
        | at < VU.length outs,
          output <- VU.unsafeIndex outs at ->
            if output.tx == number
              then case outputIndex place output.position of
                Just _ | output.position < end -> checkedIn outs facts (at + 1) (count + 1)
                _ -> Left (notHeld output)
              else checkedIn outs more at count
      _ -> Right count
    -- The outputs that 'checkedIn' counted, in its order
    stepIn outs (facts, at) = case facts of
      (rank, (number, (block, _, place, _))) : more
        | at < VU.length outs,
          output <- VU.unsafeIndex outs at ->
            if output.tx == number
              then ((rank :: Int, block.height, block.position, output.position - place.firstOutput, withoutMark output.amount), (facts, at + 1))
              else stepIn outs (more, at)
      _ -> error "Haskoin.Indexer.Settled.Addresses.unspentsOf: fewer outputs than were checked"
    madeOf txids rows = go 0
      where
        go !at
          | at >= VU.length rows = []
          | otherwise = case VU.unsafeIndex rows at of
              (rank, height, position, index, amount) ->
                let !unspent = Unspent {block = BlockRef {height, position}, outpoint = OutPoint {hash = txids V.! rank, index}, value = Satoshi amount, script, address}
                 in unspent : go (at + 1)
    keyOfRow (_, height, position, index, _) = (height, position, index)
    -- A run of the path with tokens, whose outputs are made already
    madeRun given =
      let made = if and (zipWith (\one next -> keyOrder (keyOf one) (keyOf next) /= GT) given (drop 1 given)) then given else sortBy (\one next -> keyOrder (keyOf one) (keyOf next)) given
       in Run {firstKey = keyOf <$> listToMaybe made, lastKey = keyOf <$> listToMaybe (reverse made), made}
    keyOf unspent = case unspent.block of
      BlockRef {height, position} -> (height, position, unspent.outpoint.index)
      MemRef {} -> error "Haskoin.Indexer.Settled.Addresses.unspentsOf: an output of the chain in the mempool"
    numberOf group = (NE.head group).tx
    -- Of the block of a transaction: its place in the chain, and the end
    -- of the outputs of the block when the transaction is its last one
    ends number (height, entry) = (refAt number (height, entry), if number + 1 == entry.firstTx + entry.txCount then Just entry.outputCount else Nothing)
    -- Where the outputs of a transaction start and end among those of its
    -- block: the next transaction of the block starts where it ends
    factsOf number txid (place, next) (block, blockEnd) = case blockEnd <|> fmap (\after -> after.firstOutput) next of
      Just end -> pure (block, txid, place, end)
      Nothing -> defect TxsFile (printf "it has no record for transaction %d" (number + 1))
    -- The transaction is read only when an output holds tokens, which only
    -- a network with tokens has. The cases are apart so that the outputs
    -- of Bitcoin take the path of before the tokens, with no test of the
    -- mark of each output.
    answer facts group
      | tokens && any (\output -> holdsTokens output.amount) group = do
          tx <- readTx confirmed AddressFile (numberOf group)
          forM (NE.toList group) (unspentOf facts (fieldIn tx))
      | otherwise = forM (NE.toList group) (unspentOf facts (\_ _ -> Just script))
    tokens = hasTokens confirmed.index.network
    -- An output as haskoin-store gives it, with its script field
    unspentOf (block, txid, place, end) fieldOf output = case outputIndex place output.position of
      Just index
        | output.position < end,
          Just field <- fieldOf index output ->
            pure $! Unspent {block, outpoint = OutPoint {hash = txid, index}, value = Satoshi (withoutMark output.amount), script = field, address}
        | output.position < end -> defect AddressFile (printf "it gives output %d of transaction %d tokens, which it does not hold" index output.tx)
      _ -> defect AddressFile (printf "it gives output %d of the block to transaction %d, which does not have it" output.position output.tx)
    -- Inlined, so that the script of the address is known at each output
    -- of the path with no tokens
    {-# INLINE unspentOf #-}
    -- The script field of an output in its transaction: the script of the
    -- address, or, for an output that holds tokens, its field, if it is a
    -- token prefix and the script of the address
    fieldIn found index output
      | holdsTokens output.amount = case drop (fromIntegral index) found.tx.outputs of
          held : _ | either (const False) (== (True, script)) (first isJust <$> splitTokenData held.script) -> Just held.script
          _ -> Nothing
      | otherwise = Just script

-- | The outputs of a run, made or to be made as the answer is written,
-- with the keys of the first and the last ('keyBefore') and whether they
-- are in the order of haskoin-store.
data Run n = Run {firstKey :: !(Maybe Key), lastKey :: !(Maybe Key), made :: [Unspent n]}

-- | Of an output of the chain: the height and the position of its
-- transaction, and its index.
type Key = (BlockHeight, Word32, Word32)

-- | Whether an output may come before another in the order of
-- haskoin-store ('unspentOrder'). Two outputs of one block and position
-- are of one transaction, so of one id; with no key there is nothing to
-- order.
keyBefore :: Maybe Key -> Maybe Key -> Bool
keyBefore (Just one) (Just next) = keyOrder one next /= GT
keyBefore _ _ = True

-- | 'unspentOrder' for the keys of outputs of the chain.
keyOrder :: Key -> Key -> Ordering
keyOrder = comparing (\(height, position, index) -> (Down (height, position), byteSwap32 index))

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

-- | Whether each entry of an array and the one after it are in an order,
-- by a loop over the ranks.
pairwiseIn :: (VU.Unbox a) => (a -> a -> Bool) -> VU.Vector a -> Bool
pairwiseIn ordered list = go 1
  where
    go !rank = rank >= VU.length list || (ordered (VU.unsafeIndex list (rank - 1)) (VU.unsafeIndex list rank) && go (rank + 1))

-- | The runs of the transactions of outputs ('nearSlices'), each with
-- the outputs of its transactions, slices of the array. The outputs of one transaction
-- are together; a transaction whose outputs are apart is two
-- transactions of the runs.
outputRuns :: VU.Vector Output -> [(VU.Vector Word32, VU.Vector Output)]
outputRuns outputs = go (nearSlices (VU.uniq (VU.map (\output -> output.tx) outputs))) outputs
  where
    go runs outs = case runs of
      run : more -> let !size = sizeOf (VU.length run) outs in (run, VU.unsafeTake size outs) : go more (VU.unsafeDrop size outs)
      [] -> []
    -- How many outputs the first transactions, so many, have
    sizeOf count outs = walk 0 0
      where
        walk !at !seen
          | at >= VU.length outs = at
          | at > 0 && (VU.unsafeIndex outs at).tx == (VU.unsafeIndex outs (at - 1)).tx = walk (at + 1) seen
          | seen < count = walk (at + 1) (seen + 1)
          | otherwise = at
