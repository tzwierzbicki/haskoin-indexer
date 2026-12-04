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
-- files and the transactions that the records name.
--
-- == The problem
--
-- The address file says how much an address holds, and which transaction
-- numbers pay it or spend from it. An answer of the wallet wants ids, and
-- for an unspent output its index in its transaction and its script: they
-- are in the transactions, in the node's files.
--
-- == The design
--
-- An address has a record in the base file, in the recent file, or in
-- both: the recent file holds what the blocks of the folds since the
-- first build changed, and the outputs of the base record that they
-- spent ("Haskoin.Indexer.Files.Address.Join"). The totals are the start
-- of each record, one read for each file
-- ("Haskoin.Indexer.Files.Address.Lookup"). A list reads the records,
-- the recent one first, then each transaction that they name, several
-- at once ("Haskoin.Indexer.Settled.Txs"). Each unspent output is checked against
-- its transaction: the transaction has the output, the script of the
-- output has the key of the address, and the amount is the one of the
-- record. A record that fails is a defect of the address file.
--
-- Of each transaction, only what the answer needs is kept, as soon as it
-- is read: an address can have millions of transactions and of unspent
-- outputs, and their transactions, kept whole, would not fit in the
-- memory of a small machine.
--
-- The script of an unspent output is the one of the transaction, and not
-- the script that the address gives: a script can name an address with
-- pushes that are not the shortest, and haskoin-store answers with the
-- script as it is.
module Haskoin.Indexer.Settled.Addresses
  ( Records (..),
    findRecords,
    settledTotals,
    settledHistory,
    txRefs,
    settledUnspent,
    newestOutputs,
    wholeGroups,
    UnspentOutput (..),
    unspentTxs,
  )
where

import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM, unless)
import Control.Monad.Trans.Class (lift)
import Data.ByteString.Short (ShortByteString)
import Data.ByteString.Short qualified as BSS
import Data.IntMap.Strict qualified as IntMap
import Data.List (mapAccumL)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Word (Word32, Word64)
import Haskoin.Indexer.Files.Address.Join (Totals (..), joinTotals, newestOfBoth)
import Haskoin.Indexer.Files.Address.Lookup (Found (..), Page (..), findAddress, historyNumbers, newest, spentOutputs, unspentOutputs)
import Haskoin.Indexer.Files.Address.Record (Kind (..), Output (..), Start (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), holdsTx)
import Haskoin.Indexer.Node.BlockFiles (File)
import Haskoin.Indexer.Scan.AddressKey (AddressKey, addressKey)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (SettledTx (..), idsOf, readTx)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Haskoin.Transaction.Common (Tx (..), TxHash, TxOut (..))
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
-- read, and none is hashed ('idsOf'). The places are worked out on one
-- thread while the ids are read on others: for the 200,000 newest
-- transactions of the largest record of mainnet, on 4 cores and warm,
-- 73 to 76 ms, against 93 to 99 ms one after the other. Each transaction
-- was read from the node's files and hashed before the table of ids: 1.16
-- s.
txRefs :: Confirmed -> [Word32] -> Lookup [TxRef]
txRefs confirmed numbers = do
  -- The places on one thread while the ids are read on others
  (ids, places) <- together (idsOf confirmed AddressFile numbers) (sequence (blockRefs confirmed numbers) >>= lift . evaluate . force)
  pure (zipWith (\block txid -> TxRef {block, txid}) places ids)

-- | The place in the chain of transactions by their numbers, in the order
-- of the numbers: the height of the block and the index in it. The entry
-- of a block serves the numbers after it that it holds: a page of a
-- history has many transactions of one block. The 200,000 transactions
-- above lie in 41,253 blocks: their places took 39 to 51 ms so, and 110
-- to 137 ms with a search of the table and a decoded entry for each.
blockRefs :: Confirmed -> [Word32] -> [Lookup BlockRef]
blockRefs confirmed = snd . mapAccumL refOf Nothing
  where
    refOf before number = case before of
      Just (height, entry) | holdsTx entry number -> (before, pure (BlockRef {height, position = number - entry.firstTx}))
      _ -> case confirmed.heightOfTx number of
        Nothing -> (before, defect AddressFile (printf "it names transaction %d, and the chain has %d" number confirmed.txCount))
        Just height -> case confirmed.entryAt height of
          Nothing -> (before, defect TableOfBlocks (printf "it has no block at height %d" height))
          Just entry -> (Just (height, entry), pure (BlockRef {height, position = number - entry.firstTx}))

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
-- transaction, twice as many are read again: a transaction rarely pays
-- one address hundreds of times.
newestIn :: File IO -> Found -> Maybe Word32 -> Int -> Lookup [Output]
newestIn file found from atLeast = case from of
  -- From a transaction, the whole list is read in all cases
  Just _ -> wanted True =<< outputs Page {from, skip = 0, limit = count}
  -- One more than asked, which shows whether the last one ends its
  -- transaction
  Nothing -> grow (if atLeast >= count then count else atLeast + 1)
  where
    count = found.start.unspentCount
    outputs page = orDefect AddressFile =<< lift (unspentOutputs file found page)
    wanted whole got = maybe (grow (min count (2 * length got))) pure (wholeGroups atLeast whole got)
    grow size = wanted (size >= count) =<< outputs (newest size)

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

-- | An unspent output of an address, with what an answer needs of its
-- transaction.
data UnspentOutput = UnspentOutput
  { txid :: !TxHash,
    -- | the height of the block of its transaction
    height :: !BlockHeight,
    -- | the place of its transaction in its block
    position :: !Word32,
    -- | the index of the output in its transaction
    index :: !Word32,
    -- | its amount, in satoshis
    value :: !Word64,
    -- | its script, in memory that the collector moves. A slice of the
    -- transaction would keep the transaction, and a copy that is pinned
    -- keeps the block of memory that it shares with the transactions
    -- read meanwhile. For the 1.5 million unspent outputs of the largest
    -- record of mainnet, the most live data was 4.0 GB that way, and 1.1
    -- GB this way, the open index included.
    script :: !ShortByteString
  }

-- | The transactions of unspent outputs of an address, each read once,
-- several at once, and each output checked against its transaction: see
-- the head of the module. The outputs keep their order.
unspentTxs :: Confirmed -> AddressKey -> [Output] -> Lookup [UnspentOutput]
unspentTxs confirmed key outputs = do
  -- Each output goes in front of the list of its transaction, whose order
  -- does not count: an output put at the end copies the list, a cost that
  -- grows as the square of the outputs that one transaction pays the
  -- address
  let byTx = IntMap.fromListWith (<>) [(fromIntegral output.tx, [output]) | output <- outputs]
  checked <- Map.fromList . concat <$> inParallel confirmed.index checkTx (IntMap.toList byTx)
  forM outputs $ \output ->
    -- Never Nothing: every output was checked
    maybe (defect AddressFile (printf "output %d of transaction %d was not read" output.position output.tx)) pure (Map.lookup (output.tx, output.position) checked)
  where
    checkTx (number, wanted) = do
      found <- readTx confirmed AddressFile (fromIntegral number)
      forM wanted $ \output -> do
        let at = output.position - found.firstOutput
        txOut <- case drop (fromIntegral at) found.tx.outputs of
          txOut : _ | output.position >= found.firstOutput -> pure txOut
          _ -> defect AddressFile (printf "it gives output %d of the block to transaction %d, which does not have it" output.position output.tx)
        unless (addressKey confirmed.index.network txOut.script == Just key && txOut.value == output.amount) $
          defect AddressFile (printf "output %d of transaction %d does not pay the address the amount that the record gives" at output.tx)
        -- Every field evaluated: the bytes of the transaction are not kept
        let !script = BSS.toShort txOut.script
        unspent <- lift (evaluate UnspentOutput {txid = found.txid, height = found.height, position = found.position, index = at, value = txOut.value, script})
        pure ((output.tx, output.position), unspent)
