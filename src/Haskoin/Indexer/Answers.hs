{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Answers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The answers to the questions that haskoin-wallet asks its server, as
-- values of the types of haskoin-store-data: a server encodes them, and
-- its JSON is the one of haskoin-store.
--
-- == The problem
--
-- The questions are those of the record @Store@ of haskoin-wallet, and of
-- the routes of haskoin-store behind them (@architecture.md@, "What the
-- wallet asks"). Each answer must be what haskoin-store answers, in its
-- order and with its limits, from files that hold far less than its
-- database.
--
-- == The design
--
-- An answer joins three layers (@architecture.md@, "The three layers of
-- an answer"). Two are written: the settled files and the tip layer
-- above them ("Haskoin.Indexer.Layers"). A function here takes one value
-- of the layers, so that its answer is of one state of the chain.
--
-- Blocks and transactions are read as the settled ones are, through the
-- facts that both layers give ("Haskoin.Indexer.Settled.Confirmed"): a
-- transaction of the tip layer is in the node's files as a settled one
-- is. An address is joined here: its totals are those of its records in
-- the address files, plus what the tip layer pays it, less what the tip
-- layer spends of it; its transactions and its unspent outputs are those
-- of the tip layer, newest, then those of the settled files. What is pure
-- here, the order of a list, its limits and the forms of haskoin-store,
-- stays when the mempool layer comes.
--
-- Each function runs the reads of its question several at once, and ends
-- with a t'Failure' when a file holds what cannot be right.
--
-- == Where the answers differ from haskoin-store
--
-- * A block is one of the main chain. haskoin-store also gives the
--   blocks of other branches that it saw at a height.
-- * The two pairs of coinbases of mainnet that have the same id: see
--   'transactions'.
-- * The best block is the best block of the node's files that the
--   layers hold, which the follower brings up to date when the node
--   connects a block ("Haskoin.Indexer.Follow").
module Haskoin.Indexer.Answers
  ( -- * Blocks
    TxList (..),
    bestBlock,
    blocksAtHeights,
    latestBlocks,
    blockTransactions,

    -- * Transactions
    transactions,
    rawTransactions,

    -- * Addresses
    balances,
    Limits (..),
    Start (..),
    addressTxs,
    unspents,
    unspentOrder,
  )
where

import Control.Monad (when)
import Data.ByteString.Short qualified as BSS
import Data.Containers.ListUtils (nubOrd, nubOrdOn)
import Data.List (sortBy, sortOn)
import Data.Maybe (catMaybes)
import Data.Ord (Down (..), comparing)
import Data.Set qualified as Set
import Data.Word (Word32, byteSwap32)
import Haskoin.Address (Address, addressToScriptBS, scriptToAddressBS)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Files.Address.Join (Totals (..), newestOfBoth)
import Haskoin.Indexer.Files.Address.Lookup (Page (..), pageOf)
import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Layers (Layers (..), confirmed)
import Haskoin.Indexer.Layers.Tip (Below (..), Tip, tipBelow, tipFundings, tipSpent)
import Haskoin.Indexer.Scan.AddressKey (AddressKey, scriptKey)
import Haskoin.Indexer.Scan.Summary (Spent (..))
import Haskoin.Indexer.Settled.Addresses
import Haskoin.Indexer.Settled.Blocks (TxList (..), blockData, blockTxs)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (SettledTx (..), findTx, fullTx)
import Haskoin.Store.Data (Balance (..), BlockData, BlockRef (..), Transaction, TxRef (..), Unspent (..), toTransactionWithId)
import Haskoin.Transaction.Common (OutPoint (..), Tx, TxHash)
import Haskoin.Util (eitherToMaybe)

-- | The best block, as haskoin-store gives it: the best block of the
-- node's files that the layers hold.
bestBlock :: Layers -> TxList -> IO (Either Failure BlockData)
bestBlock layers list =
  runLookup $
    maybe (defect TableOfBlocks "it has no block at the height of the best block") pure
      =<< blockData chain list chain.best
  where
    chain = confirmed layers

-- | The blocks at heights, in the order of the heights, each once. A
-- height above the best block gives none.
blocksAtHeights :: Layers -> TxList -> [BlockHeight] -> IO (Either Failure [BlockData])
blocksAtHeights layers list heights = runLookup (catMaybes <$> inParallel layers.settled (blockData (confirmed layers) list) (nubOrd heights))

-- | The 100 latest blocks, newest first, as @\/block\/latest@ of
-- haskoin-store: never the first block of the chain, at height 0.
latestBlocks :: Layers -> TxList -> IO (Either Failure [BlockData])
latestBlocks layers list = blocksAtHeights layers list (takeWhile (> 0) (take 100 [top, top - 1 ..]))
  where
    top = (confirmed layers).best

-- | The transactions of a block of the main chain, in their order in it,
-- or 'Nothing' for a block that is not in the chain.
blockTransactions :: Layers -> BlockHash -> IO (Either Failure (Maybe [Transaction]))
blockTransactions layers hash = runLookup $ case chain.heightOfHash hash of
  Nothing -> pure Nothing
  Just height -> fmap (map (uncurry (toTransactionWithId layers.settled.network))) <$> blockTxs chain height
  where
    chain = confirmed layers

-- | The transactions of ids, in the order of the ids, each once. An id
-- that no transaction of the chain has gives none.
--
-- Two pairs of coinbases of mainnet have the same id (@architecture.md@,
-- edge case 6). The id gives the later one, as in haskoin-store. The
-- earlier one stays in the transactions of its block and in the history
-- of its addresses, where haskoin-store moved it to the later block. The
-- four pay to a public key, which has no address: no history shows them.
transactions :: Layers -> [TxHash] -> IO (Either Failure [Transaction])
transactions layers txids = runLookup (catMaybes <$> inParallel layers.settled full (nubOrd txids))
  where
    chain = confirmed layers
    full txid = findTx chain txid >>= traverse (\found -> toTransactionWithId layers.settled.network found.txid <$> fullTx chain found)

-- | The raw transactions of ids, in the order of the ids, each once. An
-- id that no transaction of the chain has gives none.
rawTransactions :: Layers -> [TxHash] -> IO (Either Failure [Tx])
rawTransactions layers txids = runLookup (map (\found -> found.tx) . catMaybes <$> inParallel layers.settled (findTx (confirmed layers)) (nubOrd txids))

-- | The balance of each address, in the order of the addresses: one read
-- of each address file for each, and the tip layer in memory.
balances :: Layers -> [Address] -> IO (Either Failure [Balance])
balances layers = runLookup . inParallel layers.settled balanceOf
  where
    balanceOf address = do
      (settled, atTip) <- case keyOf address of
        Nothing -> pure (zero, TipAddress [] [])
        Just key -> do
          records <- findRecords layers.settled key
          (,tipAddress layers.tip key) <$> orDefect AddressFile (settledTotals records)
      let gained = sum [output.amount | output <- atTip.funded]
          lost = sum [spent.amount | spent <- atTip.spent]
          made = fromIntegral (length atTip.funded)
          gone = fromIntegral (length atTip.spent)
          txs = Set.size (Set.fromList (map (\output -> output.tx) atTip.funded <> map (\spent -> spent.spender) atTip.spent))
      when (settled.unspentCount + made < gone || settled.balance + gained < lost) $
        defect AddressFile "the blocks of the tip spend outputs of an address that its records do not have"
      pure
        Balance
          { address,
            confirmed = settled.balance + gained - lost,
            unconfirmed = 0,
            utxo = settled.unspentCount + made - gone,
            txs = settled.txCount + fromIntegral txs,
            received = settled.received + gained
          }
    zero = Totals {txCount = 0, unspentCount = 0, balance = 0, received = 0}

-- | What the tip layer says of an address.
data TipAddress = TipAddress
  { -- | the outputs of its blocks that pay it, oldest first
    funded :: [Output],
    -- | the outputs of the address that its blocks spend
    spent :: [Spent]
  }

-- | What the tip layer says of the address of a key.
tipAddress :: Tip -> AddressKey -> TipAddress
tipAddress tip key = TipAddress {funded = tipFundings tip key, spent = tipSpent tip key}

-- | The numbers of the transactions of the tip layer of an address,
-- newest first, each once.
tipHistory :: TipAddress -> [Word32]
tipHistory atTip = Set.toDescList (Set.fromList (map (\output -> output.tx) atTip.funded <> map (\spent -> spent.spender) atTip.spent))

-- | The key of an address in the address file: none for an address with
-- no script.
keyOf :: Address -> Maybe AddressKey
keyOf address = scriptKey <$> addressToScriptBS address

-- | Which part of a list a question wants, as the limits of haskoin-store
-- say it. The list is newest first: the start is applied first, then the
-- offset, then the limit.
data Limits = Limits
  { -- | the most entries, or 0 for all of them
    limit :: !Word32,
    -- | how many entries to leave out after the start
    offset :: !Word32,
    -- | where the list starts, or 'Nothing' for its newest entry
    start :: !(Maybe Start)
  }
  deriving (Eq, Show)

-- | Where a list starts.
data Start
  = -- | At the transaction of this id, which the list has. A start at a
    -- transaction that the index does not have gives an empty list, as in
    -- haskoin-store.
    AtTx !TxHash
  | -- | at the last transaction of the block at this height
    AtBlock !BlockHeight
  deriving (Eq, Show)

-- | The page of a list that limits want, or 'Nothing' when the start is
-- a transaction that the chain does not have.
pageFor :: Confirmed -> Limits -> Lookup (Maybe Page)
pageFor chain limits = fmap page <$> start
  where
    start = case limits.start of
      Nothing -> pure (Just Nothing)
      Just (AtBlock height) -> pure (Just (lastTxAt chain height))
      Just (AtTx txid) -> fmap (\found -> Just found.number) <$> findTx chain txid
    page from = Page {from, skip = fromIntegral limits.offset, limit = limitOf limits}

-- | The number of the last transaction of a block, or 'Nothing' above the
-- best block, where every transaction is below.
lastTxAt :: Confirmed -> BlockHeight -> Maybe Word32
lastTxAt chain height = (\entry -> entry.firstTx + entry.txCount - 1) <$> chain.entryAt height

-- | The most entries that limits want.
limitOf :: Limits -> Int
limitOf limits = if limits.limit == 0 then maxBound else fromIntegral limits.limit

-- | The transactions of an address, newest first, as haskoin-store lists
-- them: by block, then by place in the block. Those of the tip layer come
-- first, then those of the settled files.
addressTxs :: Layers -> Address -> Limits -> IO (Either Failure [TxRef])
addressTxs layers address limits = runLookup $ do
  page <- pageFor chain limits
  case (,) <$> keyOf address <*> page of
    Nothing -> pure []
    Just (key, from) -> do
      records <- findRecords layers.settled key
      let atTip = tipHistory (tipAddress layers.tip key)
      txRefs chain =<< newestOfBoth (\part -> pure (pageOf part id atTip)) (settledHistory layers.settled records) from
  where
    chain = confirmed layers

-- | The unspent outputs of addresses, newest first, each once, in the
-- order of haskoin-store ('unspentOrder'), then cut by the offset and the
-- limit.
--
-- Each address gives its newest outputs, as many as the offset and the
-- limit together, and the other outputs of the transaction of the last
-- one: those of the tip layer that its blocks do not spend, then those of
-- the settled files that the tip layer does not spend ('newestOutputs').
-- The lists are joined and ordered, then cut.
unspents :: Layers -> [Address] -> Limits -> IO (Either Failure [Unspent])
unspents layers addresses limits = runLookup $ do
  page <- pageFor chain limits
  case page of
    Nothing -> pure []
    Just from -> do
      lists <- inParallel layers.settled (unspentOf from) (nubOrdOn fst [(key, address) | address <- addresses, Just key <- [keyOf address]])
      pure (take (limitOf limits) (drop (fromIntegral limits.offset) (sortBy unspentOrder (concat lists))))
  where
    chain = confirmed layers
    below = tipBelow layers.tip
    -- So many outputs of each address, saturated at the largest Int
    wanted = fromIntegral (min (toInteger (maxBound :: Int)) (toInteger limits.offset + toInteger (limitOf limits)))
    unspentOf from (key, _) = do
      records <- findRecords layers.settled key
      let atTip = tipAddress layers.tip key
          gone = Set.fromList [(spent.tx, spent.position) | spent <- atTip.spent]
          made =
            sortOn
              (\output -> (Down output.tx, output.position))
              [output | output <- atTip.funded, (output.tx, output.position) `Set.notMember` gone, maybe True (output.tx <=) from.from]
          spentSettled = [Output {tx = spent.tx, position = spent.position, amount = spent.amount} | spent <- atTip.spent, spent.tx < below.txCount]
      outputs <- newestOutputs made spentSettled (settledUnspent layers.settled records from.from) wanted
      map unspent <$> unspentTxs chain key outputs
    unspent output =
      let script = BSS.fromShort output.script
       in Unspent
            { block = BlockRef {height = output.height, position = output.position},
              outpoint = OutPoint {hash = output.txid, index = output.index},
              value = output.value,
              script,
              address = eitherToMaybe (scriptToAddressBS layers.settled.network script)
            }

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
unspentOrder :: Unspent -> Unspent -> Ordering
unspentOrder = comparing (\unspent -> Down (unspent.block, Down (unspent.outpoint.hash, byteSwap32 unspent.outpoint.index)))
