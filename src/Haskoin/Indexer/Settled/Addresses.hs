{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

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
-- to someone who makes both (@architecture.md@, "Why these choices").
-- Each output was once checked against its transaction, but that check
-- compared the same 12 bytes, and found no such pair either.
--
-- On Bitcoin Cash, the script field of an output that holds tokens starts
-- with a token prefix, which the address does not give: haskoin-store
-- gives the whole field, and the wallet tells such an output by its
-- first byte. Its record has the mark of "Haskoin.Indexer.Scan.Tokens"
-- in its amount, and only an output with the mark has its transaction
-- read from the node's files, for its field (@architecture.md@, edge case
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
  )
where

import Control.Applicative ((<|>))
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM, zipWithM)
import Control.Monad.Trans.Class (lift)
import Data.ByteString (ByteString)
import Data.List (mapAccumL, zipWith4)
import Data.List.NonEmpty qualified as NE
import Data.Bifunctor (first)
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Word (Word32)
import Haskoin.Indexer.Files.Address.Join (Totals (..), joinTotals, newestOfBoth)
import Haskoin.Indexer.Files.Address.Lookup (Found (..), Page (..), findAddress, historyNumbers, spentOutputs, unspentOutputs)
import Haskoin.Indexer.Files.Address.Record (Kind (..), Output (..), Start (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), holdsTx)
import Haskoin.Indexer.Files.Txs (outputIndex)
import Haskoin.Indexer.Networks (hasTokens)
import Haskoin.Indexer.Node.BlockFiles (File)
import Haskoin.Indexer.Scan.BuildRecord (TxPlace (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Scan.Tokens (holdsTokens, withoutMark)
import Haskoin.Indexer.Settled.Txs (SettledTx (..), inChain, nearRuns, placesOf, readTx)
import Haskoin.Address (scriptToAddressBS)
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.Data (BlockRef (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxOut (..))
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
findRecords :: Index -> AddressKey -> Lookup Records
findRecords index key = do
  base <- findIn Base index.addresses.base
  recent <- maybe (pure Nothing) (findIn Recent) index.addresses.recent
  pure Records {base, recent}
  where
    findIn kind sorted = orDefect AddressFile =<< lift (findAddress kind sorted.keys sorted.file key)

-- | The totals of an address in the settled blocks: all zero for an
-- address that none pays.
settledTotals :: Records -> Either String Totals
settledTotals records = fromMaybe zero <$> joinTotals (startOf records.base) (startOf records.recent)
  where
    startOf = fmap (\found -> found.start)
    zero = Totals {txCount = 0, unspentCount = 0, balance = 0, received = 0}

-- | The numbers of the transactions of the history of an address that a
-- page wants, newest first: those of the recent record, then those of the
-- base record.
settledHistory :: Index -> Records -> Page -> Lookup [Word32]
settledHistory index records = newestOfBoth (pageIn index.addresses.recent records.recent) (pageIn (Just index.addresses.base) records.base)
  where
    pageIn file found page = case (,) <$> file <*> found of
      Nothing -> pure []
      Just (sorted, record) -> orDefect AddressFile =<< lift (historyNumbers sorted.file record page)

-- | Transactions by their numbers, each by its id and its place in the
-- chain, in the order of the numbers. The place comes from the table of
-- blocks, in memory, and the id from the table of ids: no transaction is
-- read, and none is hashed. Each transaction was read from the node's
-- files and hashed before the table of ids: 1.16 s for the 200,000
-- newest transactions of the largest record of mainnet.
--
-- The numbers are cut into runs of near numbers ('nearRuns'), and each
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
txRefs :: Confirmed -> [Word32] -> Lookup [TxRef]
txRefs confirmed numbers = do
  inChain confirmed AddressFile numbers
  concat <$> inParallel confirmed.index refsOf (nearRuns numbers)
  where
    refsOf run = do
      ids <- confirmed.ids run
      places <- sequence (blockRefs confirmed run)
      -- Evaluated by the thread of the run, and not by the one that
      -- encodes the answer
      lift (evaluate (force (zipWith (\block txid -> TxRef {block, txid}) places ids)))

-- | The place in the chain of transactions by their numbers, in the order
-- of the numbers: the height of the block and the index in it.
blockRefs :: Confirmed -> [Word32] -> [Lookup BlockRef]
blockRefs = withBlocks refAt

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
withBlocks :: (Word32 -> (BlockHeight, BlockEntry) -> a) -> Confirmed -> [Word32] -> [Lookup a]
withBlocks make confirmed = snd . mapAccumL blockOf Nothing
  where
    blockOf before number = case before of
      Just block@(_, entry) | holdsTx entry number -> (before, pure (make number block))
      _ -> case confirmed.heightOfTx number of
        Nothing -> (before, defect AddressFile (printf "it names transaction %d, and the chain has %d" number confirmed.txCount))
        Just height -> case confirmed.entryAt height of
          Nothing -> (before, defect TableOfBlocks (printf "it has no block at height %d" height))
          Just entry -> (Just (height, entry), pure (make number (height, entry)))
{-# INLINE withBlocks #-}

-- | The newest unspent outputs of an address in the settled blocks, at or
-- below a transaction number when one is given: so many at least, or all
-- of them, and with them every other output of the transaction of the
-- last one. Those of the recent record come first, all of them, then
-- those of the base record that the recent record does not spend: see
-- 'newestOutputs'.
settledUnspent :: Index -> Records -> Maybe Word32 -> Int -> Lookup [Output]
settledUnspent index records from atLeast = do
  (newer, spent) <- case (,) <$> index.addresses.recent <*> records.recent of
    Nothing -> pure ([], [])
    Just (sorted, found) -> do
      newer <- newestIn sorted.file found from found.start.unspentCount
      spent <- orDefect AddressFile =<< lift (spentOutputs sorted.file found)
      pure (newer, spent)
  newestOutputs newer spent older atLeast
  where
    older = case records.base of
      Nothing -> \_ -> pure []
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
  [Output] ->
  -- | the outputs of the older list that the newer one spends
  [Output] ->
  -- | the newest outputs of the older list, so many at least, with
  -- every other output of the transaction of the last one
  (Int -> m [Output]) ->
  -- | how many outputs at least
  Int ->
  m [Output]
newestOutputs newer spent older atLeast = do
  rest <- older (atLeast `plus` length spent)
  let gone = Set.fromList [(output.tx, output.position) | output <- spent]
      both = newer <> filter (\output -> (output.tx, output.position) `Set.notMember` gone) rest
  -- Every transaction of both lists is whole: the cut keeps it so
  pure (fromMaybe both (wholeGroups atLeast True both))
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
newestIn :: File IO -> Found -> Maybe Word32 -> Int -> Lookup [Output]
newestIn file found from atLeast =
  -- One more than asked, which shows whether the last one ends its
  -- transaction
  grow (if atLeast >= count then count else atLeast + 1)
  where
    count = found.start.unspentCount
    outputs size = orDefect AddressFile =<< lift (unspentOutputs file found Page {from, skip = 0, limit = size})
    -- Fewer outputs than asked are all those from the start
    wanted size got = maybe (grow (min count (2 * size))) pure (wholeGroups atLeast (size >= count || length got < size) got)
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

-- | Unspent outputs of an address as haskoin-store answers them, in the
-- order given, from the index alone: no transaction is read, and none is
-- decoded or hashed. The record of each output gives its amount, its
-- transaction and its position among the outputs of its block; the table
-- of ids gives the id of the transaction, the table of blocks its place
-- in the chain, and the file of transactions where its outputs start,
-- which gives the index of the output ('placesOf'). The transactions are
-- taken by runs of numbers near each other ('nearRuns'), with one read of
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
unspentsOf :: Confirmed -> ByteString -> [Output] -> Lookup [Unspent]
unspentsOf confirmed script outputs = concat <$> inParallel confirmed.index ofRun (inRuns (NE.groupWith (\output -> output.tx) outputs))
  where
    -- The outputs of one transaction are together in the lists of an
    -- address. A transaction whose outputs were apart would only have its
    -- facts read twice.
    numberOf group = (NE.head group).tx
    -- The groups of the transactions of each run
    inRuns groups = cut (map length (nearRuns (map numberOf groups))) groups
    cut lengths groups = case lengths of
      [] -> []
      count : rest -> let (now, later) = splitAt count groups in now : cut rest later
    address = eitherToMaybe (scriptToAddressBS confirmed.index.network script)
    ofRun groups = do
      let numbers = map numberOf groups
      -- The blocks first: they refuse a number past the chain, which the
      -- table of ids must not be given
      blocks <- sequence (withBlocks ends confirmed numbers)
      ids <- confirmed.ids numbers
      places <- placesOf confirmed AddressFile numbers
      facts <- sequence (zipWith4 factsOf numbers ids places blocks)
      concat <$> zipWithM answer facts groups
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
        | output.position < end, Just field <- fieldOf index output ->
            pure $! Unspent {block, outpoint = OutPoint {hash = txid, index}, value = withoutMark output.amount, script = field, address}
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
