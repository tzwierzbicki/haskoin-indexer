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
-- transactions and its unspent outputs, from its record in the address
-- file and the transactions that the record names.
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
-- The totals are the start of the record, one read
-- ("Haskoin.Indexer.Files.Address.Lookup"). A list reads the record, then
-- each transaction that it names, several at once
-- ("Haskoin.Indexer.Settled.Txs"). Each unspent output is checked against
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
  ( findRecord,
    settledTotals,
    historyTxs,
    newestUnspent,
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
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Word (Word32, Word64)
import Haskoin.Indexer.Files.Address.Join (Totals (..), joinTotals)
import Haskoin.Indexer.Files.Address.Lookup (Found (..), Page (..), findAddress, historyNumbers, newest, unspentOutputs)
import Haskoin.Indexer.Files.Address.Record (Kind (..), Output (..), Start (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey, addressKey)
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (SettledTx (..), readTx)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Haskoin.Transaction.Common (Tx (..), TxHash, TxOut (..))
import Text.Printf (printf)

-- | The record of an address in the address file, with one read, or
-- 'Nothing' for an address that no settled block pays.
findRecord :: Index -> AddressKey -> Lookup (Maybe Found)
findRecord index key = orDefect AddressFile =<< lift (findAddress Base index.addresses.keys index.addresses.file key)

-- | The totals of an address in the settled blocks: all zero for an
-- address that none pays.
settledTotals :: Maybe Found -> Either String Totals
settledTotals found = fromMaybe zero <$> joinTotals ((\record -> record.start) <$> found) Nothing
  where
    zero = Totals {txCount = 0, unspentCount = 0, balance = 0, received = 0}

-- | The transactions of the history of an address that a page wants,
-- newest first, each by its id and its place in the chain.
historyTxs :: Index -> Found -> Page -> Lookup [TxRef]
historyTxs index found page = do
  numbers <- orDefect AddressFile =<< lift (historyNumbers index.addresses.file found page)
  inParallel index refOf numbers
  where
    refOf number = do
      tx <- readTx index AddressFile number
      lift (evaluate (force TxRef {block = BlockRef {height = tx.height, position = tx.position}, txid = tx.txid}))

-- | The newest unspent outputs of an address, at or below a transaction
-- number when one is given: so many at least, or all of them, and with
-- them every other output of the transaction of the last one.
--
-- haskoin-store orders the outputs of one transaction by the bytes of
-- their index, which puts output 256 before output 1, and the address
-- file by their index. A page of the address file that ends inside a
-- transaction may then lack an output that haskoin-store would put in the
-- page: the whole transaction is taken, and the answer orders and cuts
-- the outputs as haskoin-store does. When the outputs read end inside a
-- transaction, twice as many are read again: a transaction rarely pays
-- one address hundreds of times.
newestUnspent :: Index -> Found -> Maybe Word32 -> Int -> Lookup [Output]
newestUnspent index found from atLeast = case from of
  -- From a transaction, the whole list is read in all cases
  Just _ -> wanted True =<< outputs Page {from, skip = 0, limit = count}
  -- One more than asked, which shows whether the last one ends its
  -- transaction
  Nothing -> grow (if atLeast >= count then count else atLeast + 1)
  where
    count = found.start.unspentCount
    outputs page = orDefect AddressFile =<< lift (unspentOutputs index.addresses.file found page)
    wanted whole got = maybe (grow (min count (2 * length got))) pure (wholeGroups atLeast whole got)
    grow size = wanted (size >= count) =<< outputs (newest size)

-- | The first outputs of a list, so many of them, with every other output
-- of the transaction of the last one: see 'newestUnspent'. 'Nothing'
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
unspentTxs :: Index -> AddressKey -> [Output] -> Lookup [UnspentOutput]
unspentTxs index key outputs = do
  let byTx = IntMap.fromListWith (flip (<>)) [(fromIntegral output.tx, [output]) | output <- outputs]
  checked <- Map.fromList . concat <$> inParallel index checkTx (IntMap.toList byTx)
  forM outputs $ \output ->
    -- Never Nothing: every output was checked
    maybe (defect AddressFile (printf "output %d of transaction %d was not read" output.position output.tx)) pure (Map.lookup (output.tx, output.position) checked)
  where
    checkTx (number, wanted) = do
      found <- readTx index AddressFile (fromIntegral number)
      forM wanted $ \output -> do
        let at = output.position - found.firstOutput
        txOut <- case drop (fromIntegral at) found.tx.outputs of
          txOut : _ | output.position >= found.firstOutput -> pure txOut
          _ -> defect AddressFile (printf "it gives output %d of the block to transaction %d, which does not have it" output.position output.tx)
        unless (addressKey index.network txOut.script == Just key && txOut.value == output.amount) $
          defect AddressFile (printf "output %d of transaction %d does not pay the address the amount that the record gives" at output.tx)
        -- Every field evaluated: the bytes of the transaction are not kept
        let !script = BSS.toShort txOut.script
        unspent <- lift (evaluate UnspentOutput {txid = found.txid, height = found.height, position = found.position, index = at, value = txOut.value, script})
        pure ((output.tx, output.position), unspent)
