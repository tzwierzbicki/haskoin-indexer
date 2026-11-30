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
-- an answer"). Only the first, the settled files, is written: each
-- function here asks the modules of @Haskoin.Indexer.Settled@ and builds
-- the answer from what they give. Those give the forms that the other
-- layers will join, before the answer is built: a t'TxData', whose
-- spenders the tip adds to, totals of an address, transactions by
-- number, unspent outputs with their transactions. What is pure here,
-- the order of a list, its limits and the forms of haskoin-store, stays
-- when the other layers come.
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
-- * The indexer knows the settled blocks only, for now: the best block is
--   the last settled block, 100 below the best block of the node.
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

import Data.ByteString.Short qualified as BSS
import Data.Containers.ListUtils (nubOrd, nubOrdOn)
import Data.List (sortBy)
import Data.Maybe (catMaybes)
import Data.Ord (Down (..), comparing)
import Data.Word (Word32, byteSwap32)
import Haskoin.Address (Address, addressToScriptBS, scriptToAddressBS)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Files.Address.Join (Totals (..))
import Haskoin.Indexer.Files.Address.Lookup (Page (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), Blocks, blockAt, heightOfHash)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey, scriptKey)
import Haskoin.Indexer.Settled.Addresses
import Haskoin.Indexer.Settled.Blocks (TxList (..), blockData, blockTxs)
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (SettledTx (..), findTx, fullTx)
import Haskoin.Store.Data (Balance (..), BlockData, BlockRef (..), Transaction, TxRef (..), Unspent (..), toTransactionWithId)
import Haskoin.Transaction.Common (OutPoint (..), Tx, TxHash)
import Haskoin.Util (eitherToMaybe)

-- | The best block, as haskoin-store gives it: the last settled block,
-- for now.
bestBlock :: Index -> TxList -> IO (Either Failure BlockData)
bestBlock index list =
  runLookup $
    maybe (defect TableOfBlocks "it has no block at the height of the manifest") pure
      =<< blockData index list index.manifest.height

-- | The blocks at heights, in the order of the heights, each once. A
-- height that the index settles no block at gives none.
blocksAtHeights :: Index -> TxList -> [BlockHeight] -> IO (Either Failure [BlockData])
blocksAtHeights index list heights = runLookup (catMaybes <$> inParallel index (blockData index list) (nubOrd heights))

-- | The 100 latest blocks, newest first, as @\/block\/latest@ of
-- haskoin-store: never the first block of the chain, at height 0.
latestBlocks :: Index -> TxList -> IO (Either Failure [BlockData])
latestBlocks index list = blocksAtHeights index list (takeWhile (> 0) (take 100 [top, top - 1 ..]))
  where
    top = index.manifest.height

-- | The transactions of a block of the main chain, in their order in it,
-- or 'Nothing' for a block that the index does not settle.
blockTransactions :: Index -> BlockHash -> IO (Either Failure (Maybe [Transaction]))
blockTransactions index hash = runLookup $ case heightOfHash index.blocks hash of
  Nothing -> pure Nothing
  Just height -> fmap (map (uncurry (toTransactionWithId index.network))) <$> blockTxs index height

-- | The transactions of ids, in the order of the ids, each once. An id
-- that no settled transaction has gives none.
--
-- Two pairs of coinbases of mainnet have the same id (@architecture.md@,
-- edge case 6). The id gives the later one, as in haskoin-store. The
-- earlier one stays in the transactions of its block and in the history
-- of its addresses, where haskoin-store moved it to the later block. The
-- four pay to a public key, which has no address: no history shows them.
transactions :: Index -> [TxHash] -> IO (Either Failure [Transaction])
transactions index txids = runLookup (catMaybes <$> inParallel index full (nubOrd txids))
  where
    full txid = findTx index txid >>= traverse (\found -> toTransactionWithId index.network found.txid <$> fullTx index found)

-- | The raw transactions of ids, in the order of the ids, each once. An
-- id that no settled transaction has gives none.
rawTransactions :: Index -> [TxHash] -> IO (Either Failure [Tx])
rawTransactions index txids = runLookup (map (\found -> found.tx) . catMaybes <$> inParallel index (findTx index) (nubOrd txids))

-- | The balance of each address, in the order of the addresses: one read
-- of the address file for each.
balances :: Index -> [Address] -> IO (Either Failure [Balance])
balances index = runLookup . inParallel index balanceOf
  where
    balanceOf address = do
      found <- maybe (pure Nothing) (findRecord index) (keyOf address)
      totals <- orDefect AddressFile (settledTotals found)
      pure
        Balance
          { address,
            confirmed = totals.balance,
            unconfirmed = 0,
            utxo = totals.unspentCount,
            txs = totals.txCount,
            received = totals.received
          }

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

-- | The page of the settled part of a list that limits want, or
-- 'Nothing' when the start is a transaction that the index does not
-- have.
settledPage :: Index -> Limits -> Lookup (Maybe Page)
settledPage index limits = fmap page <$> start
  where
    start = case limits.start of
      Nothing -> pure (Just Nothing)
      Just (AtBlock height) -> pure (Just (lastTxAt index.blocks height))
      Just (AtTx txid) -> fmap (\found -> Just found.number) <$> findTx index txid
    page from = Page {from, skip = fromIntegral limits.offset, limit = limitOf limits}

-- | The number of the last transaction of a block, or 'Nothing' above the
-- settled blocks, where every settled transaction is below.
lastTxAt :: Blocks -> BlockHeight -> Maybe Word32
lastTxAt blocks height = (\entry -> entry.firstTx + entry.txCount - 1) <$> blockAt blocks height

-- | The most entries that limits want.
limitOf :: Limits -> Int
limitOf limits = if limits.limit == 0 then maxBound else fromIntegral limits.limit

-- | The transactions of an address, newest first, as haskoin-store lists
-- them: by block, then by place in the block.
addressTxs :: Index -> Address -> Limits -> IO (Either Failure [TxRef])
addressTxs index address limits = runLookup $ do
  found <- maybe (pure Nothing) (findRecord index) (keyOf address)
  page <- settledPage index limits
  case (,) <$> found <*> page of
    Nothing -> pure []
    Just (record, from) -> historyTxs index record from

-- | The unspent outputs of addresses, newest first, each once, in the
-- order of haskoin-store ('unspentOrder'), then cut by the offset and the
-- limit.
--
-- Each address gives its newest outputs, as many as the offset and the
-- limit together, and the other outputs of the transaction of the last
-- one ('newestUnspent'); the lists are joined and ordered, then cut.
unspents :: Index -> [Address] -> Limits -> IO (Either Failure [Unspent])
unspents index addresses limits = runLookup $ do
  page <- settledPage index limits
  case page of
    Nothing -> pure []
    Just from -> do
      lists <- inParallel index (unspentOf from) (nubOrdOn fst [(key, address) | address <- addresses, Just key <- [keyOf address]])
      pure (take (limitOf limits) (drop (fromIntegral limits.offset) (sortBy unspentOrder (concat lists))))
  where
    -- So many outputs of each address, saturated at the largest Int
    wanted = fromIntegral (min (toInteger (maxBound :: Int)) (toInteger limits.offset + toInteger (limitOf limits)))
    unspentOf from (key, _) =
      findRecord index key >>= \case
        Nothing -> pure []
        Just record -> do
          outputs <- newestUnspent index record from.from wanted
          map unspent <$> unspentTxs index key outputs
    unspent output =
      let script = BSS.fromShort output.script
       in Unspent
            { block = BlockRef {height = output.height, position = output.position},
              outpoint = OutPoint {hash = output.txid, index = output.index},
              value = output.value,
              script,
              address = eitherToMaybe (scriptToAddressBS index.network script)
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
