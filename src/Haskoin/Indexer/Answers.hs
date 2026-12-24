{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Answers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The answers to the questions that haskoin-wallet asks its server, as
-- values of the types of @Haskoin.Store.Data@ of haskoin-core: a server
-- encodes them, and
-- its JSON is the one of haskoin-store.
--
-- == The problem
--
-- The questions are those of the record @Store@ of haskoin-wallet, and of
-- the routes of haskoin-store behind them (@docs\/design\/README.md@, "What the
-- wallet asks"). Each answer must be what haskoin-store answers, in its
-- order and with its limits, from files that hold far less than its
-- database.
--
-- == The design
--
-- An answer joins three layers (@docs\/design\/layers.md@, "The three layers of
-- an answer"): the settled files, the tip layer above them, and the
-- mempool layer over both ("Haskoin.Indexer.Layers"). A function here
-- takes one value of the layers, so that its answer is of one state of
-- the chain and of the mempool.
--
-- Blocks and transactions are read as the settled ones are, through the
-- facts that the two confirmed layers give
-- ("Haskoin.Indexer.Settled.Confirmed"): a transaction of the tip layer
-- is in the node's files as a settled one is. An address is joined here:
-- its totals are those of its records in the address files, plus what the
-- tip layer pays it, less what the tip layer spends of it; its
-- transactions and its unspent outputs are those of the tip layer,
-- newest, then those of the settled files.
--
-- The mempool is laid over the chain by the rules of haskoin-store
-- (@Haskoin.Store.Database.Query.Pooled@): a transaction of the mempool
-- comes first in a list of transactions, newest first; its outputs that
-- the mempool does not spend are unspent, and the outputs of the chain
-- that it spends are not; a balance takes what the mempool spends from
-- its confirmed amount and counts what it pays and does not spend as
-- unconfirmed (@withMempool@); and each output of a transaction shows the
-- input of the mempool that spends it, after those of blocks. A list that
-- starts at a transaction of the mempool starts in the mempool's part;
-- one that starts at a block has none of it.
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
-- * A transaction that left the mempool without a block is not known:
--   haskoin-store keeps none either, but those that its database of
--   version 20 still has.
module Haskoin.Indexer.Answers
  ( -- * Blocks
    TxList (..),
    bestBlock,
    blocksAtHeights,
    latestBlocks,
    foundInBlock,
    blockTransactions,

    -- * Transactions
    foundByIds,
    transactions,
    rawTransactions,

    -- * Addresses
    balances,
    Limits (..),
    Start (..),
    addressTxs,
    unspents,
    unspentOrder,

    -- * The mempool over a chain
    -- $overlay
    keyOf,
    From (From),
    limitOf,
    withMempool,
    withMempoolSpenders,
    pooledTransaction,
    pooledRaw,
    pooledTxRefs,
    pooledUnspents,
    chainSpentByMempool,
  )
where

import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.ByteString.Short qualified as BSS
import Data.Containers.ListUtils (nubOrd, nubOrdOn)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortBy, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Files.Address.Join (Totals (..), newestOfBoth)
import Haskoin.Indexer.Files.Address.Lookup (Page (..), pageOf)
import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Layers (Layers (..), confirmed)
import Haskoin.Indexer.Layers.Mempool (AddressPool (..), Member (..), Mempool, addressPool, memTxData, memberOf, memberTx, spendersOfTx, summaryOf)
import Haskoin.Indexer.Layers.Mempool qualified as Mempool
import Haskoin.Indexer.Layers.Tip (Below (..), Tip, tipBelow, tipFundings, tipSpent)
import Haskoin.Indexer.Scan.AddressKey (AddressKey, addressScript, scriptKey)
import Haskoin.Indexer.Scan.Summary (Spent (..))
import Haskoin.Indexer.Scan.Tokens (withoutMark)
import Haskoin.Indexer.Settled.Addresses
import Haskoin.Indexer.Settled.Blocks (ChainBlock, TxList (..), blockData)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.FullTxs (FoundTxs (..), foundTransactions, fullBlock, fullTx)
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (Located (..), RawTx (..), SettledTx (..), findRaw, findTx)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (KnownChain)
import Haskoin.Store.Data (Balance (..), BlockRef (..), Spender, Transaction, TxData (..), TxRef (..), Unspent (..), toTransactionWithId)
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), Tx, TxHash)

-- $overlay
-- What lays the mempool over a chain, for an index of another kind that
-- answers the same questions with the same JSON (wallet mode,
-- "Haskoin.Indexer.Wallet.Web.Answers"): the functions that the answers
-- here use, so that both apply the rules of haskoin-store with one code.

-- | The best block, as haskoin-store gives it: the best block of the
-- node's files that the layers hold.
bestBlock :: (KnownNetwork n) => Layers n -> TxList -> IO (Either Failure ChainBlock)
bestBlock layers list =
  runLookup $
    maybe (defect TableOfBlocks "it has no block at the height of the best block") pure
      =<< blockData chain list chain.best
  where
    chain = confirmed layers

-- | The blocks at heights, in the order of the heights, each once. A
-- height above the best block gives none.
blocksAtHeights :: (KnownNetwork n) => Layers n -> TxList -> [BlockHeight] -> IO (Either Failure [ChainBlock])
blocksAtHeights layers list = blocksAt layers list . nubOrd

-- | The blocks at different heights, in the order of the heights. Blocks
-- of the tip layer alone, as the latest ones are, are in memory, and need
-- no thread.
blocksAt :: (KnownNetwork n) => Layers n -> TxList -> [BlockHeight] -> IO (Either Failure [ChainBlock])
blocksAt layers list heights = runLookup (catMaybes <$> each (blockData (confirmed layers) list) heights)
  where
    each
      | all (> (tipBelow layers.tip).height) heights = traverse
      | otherwise = inParallel layers.settled

-- | The 100 latest blocks, newest first, as @\/block\/latest@ of
-- haskoin-store: never the first block of the chain, at height 0.
latestBlocks :: (KnownNetwork n) => Layers n -> TxList -> IO (Either Failure [ChainBlock])
latestBlocks layers list = blocksAt layers list (takeWhile (> 0) (take 100 [top, top - 1 ..]))
  where
    top = (confirmed layers).best

-- | The transactions of a block of the main chain, in their order in it,
-- or 'Nothing' for a block that is not in the chain, as an answer of the
-- server takes them: the bytes that their JSON is written from
-- ("Haskoin.Indexer.Web.TxsJson"). 'blockTransactions' gives the values.
foundInBlock :: Layers n -> BlockHash -> IO (Either Failure (Maybe [FoundTxs n]))
foundInBlock layers hash = runLookup $ case chain.heightOfHash hash of
  Nothing -> pure Nothing
  Just height -> fmap (\txs -> [OfBlock txs]) <$> fullBlock chain (spendersOfTx layers.mempool) height
  where
    chain = confirmed layers

-- | The transactions of ids, in the order of the ids, each once, as an
-- answer of the server takes them (see 'foundInBlock'). An id that no
-- transaction of the chain has gives none. 'transactions' gives the
-- values.
--
-- Two pairs of coinbases of mainnet have the same id (@docs\/design\/edge-cases.md@,
-- edge case 6). The id gives the later one, as in haskoin-store. The
-- earlier one stays in the transactions of its block and in the history
-- of its addresses, where haskoin-store moved it to the later block. The
-- four pay to a public key, which has no address: no history shows them.
--
-- A transaction of the mempool comes from it, and the others from the
-- chain, as in haskoin-store.
foundByIds :: (KnownNetwork n) => Layers n -> [TxHash] -> IO (Either Failure [FoundTxs n])
foundByIds layers txids = runLookup (catMaybes <$> inParallel layers.settled full (nubOrd txids))
  where
    chain = confirmed layers
    full txid = case pooledTransaction layers.mempool txid of
      Just pooled -> pure (Just (Decoded pooled))
      Nothing -> fmap OfBlock <$> fullTx chain (spendersOfTx layers.mempool) txid

-- | 'foundInBlock' as values, for a program that reads them.
blockTransactions :: (KnownNetwork n) => Layers n -> BlockHash -> IO (Either Failure (Maybe [Transaction n]))
blockTransactions layers hash = (>>= traverse foundTransactions) <$> foundInBlock layers hash

-- | 'foundByIds' as values, for a program that reads them.
transactions :: (KnownNetwork n) => Layers n -> [TxHash] -> IO (Either Failure [Transaction n])
transactions layers txids = (>>= foundTransactions) <$> foundByIds layers txids

-- | The raw transactions of ids, in the order of the ids, each once: from
-- the mempool, or else from the chain. An id that neither has gives none.
--
-- A raw transaction is its bytes, as the node gave them to the mempool or
-- as its block holds them: haskoin-store answers the bytes that it
-- writes for the transaction, which are the same for any transaction
-- that Bitcoin Core accepts. Nothing is decoded (see 'findRaw').
rawTransactions :: Layers n -> [TxHash] -> IO (Either Failure [ByteString])
rawTransactions layers txids = runLookup (catMaybes <$> inParallel layers.settled raw (nubOrd txids))
  where
    raw txid = case pooledRaw layers.mempool txid of
      Just bytes -> pure (Just bytes)
      Nothing -> fmap (\found -> found.raw) <$> findRaw (confirmed layers) txid

-- | A transaction of the mempool, decoded, with what the mempool keeps of
-- it.
unconfirmed :: (KnownChain n) => Mempool n -> TxHash -> Maybe (Tx n, Member)
unconfirmed mempool txid = memberOf mempool txid >>= \member -> (,member) <$> memberTx member

-- | A transaction of the mempool, whole, as haskoin-store gives it, for
-- the addresses of a network: 'Nothing' for an id that the mempool does
-- not hold.
pooledTransaction :: (KnownNetwork n) => Mempool n -> TxHash -> Maybe (Transaction n)
pooledTransaction mempool txid = (\(tx, member) -> toTransactionWithId txid (memTxData mempool txid tx member)) <$> unconfirmed mempool txid

-- | The bytes of a transaction of the mempool, as the node gave them.
pooledRaw :: Mempool n -> TxHash -> Maybe ByteString
pooledRaw mempool txid = (\member -> BSS.fromShort member.raw) <$> memberOf mempool txid

-- | A transaction of the chain with the inputs of the mempool that spend
-- its outputs, after those of blocks, as haskoin-store joins them
-- (@withSpenders@).
withMempoolSpenders :: Mempool n -> TxHash -> TxData n -> TxData n
withMempoolSpenders mempool txid data' =
  TxData
    { block = data'.block,
      tx = data'.tx,
      prevs = data'.prevs,
      deleted = data'.deleted,
      rbf = data'.rbf,
      timestamp = data'.timestamp,
      spenders = IntMap.union data'.spenders (spendersOfTx mempool txid :: IntMap.IntMap Spender)
    }

-- | The balance of each address, in the order of the addresses: one read
-- of each address file for each, the tip layer in memory, and the
-- mempool over them (@withMempool@).
balances :: Layers n -> [Address n] -> IO (Either Failure [Balance n])
balances layers = runLookup . inParallel layers.settled (\address -> withMempool (keyOf address >>= addressPool layers.mempool) <$> balanceOf address)
  where
    balanceOf address = do
      (settled, atTip) <- case keyOf address of
        Nothing -> pure (zero, TipAddress [] [])
        Just key -> do
          records <- findRecords layers.settled key
          (,tipAddress layers.tip key) <$> orDefect AddressFile (settledTotals records)
      let gained = sum [withoutMark output.amount | output <- atTip.funded]
          lost = sum [withoutMark spent.amount | spent <- atTip.spent]
          made = fromIntegral (length atTip.funded)
          gone = fromIntegral (length atTip.spent)
          txs = Set.size (Set.fromList (map (\output -> output.tx) atTip.funded <> map (\spent -> spent.spender) atTip.spent))
      when (settled.unspentCount + made < gone || settled.balance + gained < lost) $
        defect AddressFile "the blocks of the tip spend outputs of an address that its records do not have"
      pure
        Balance
          { address,
            confirmed = Satoshi (settled.balance + gained - lost),
            unconfirmed = Satoshi 0,
            utxo = settled.unspentCount + made - gone,
            txs = settled.txCount + fromIntegral txs,
            received = Satoshi (settled.received + gained)
          }
    zero = Totals {txCount = 0, unspentCount = 0, balance = 0, received = 0}

-- | A balance of the chain with what the mempool does at its address, as
-- haskoin-store applies it (@applySummary@): what the mempool spends of
-- the confirmed outputs leaves the confirmed amount, and what it pays and
-- does not spend is unconfirmed. A difference that would fall below zero
-- is zero.
withMempool :: Maybe AddressPool -> Balance n -> Balance n
withMempool Nothing chain = chain
withMempool (Just pool) chain =
  Balance
    { address = chain.address,
      confirmed = Satoshi (chain.confirmed.get `minus` (pooled.spent `minus` pooled.both)),
      unconfirmed = Satoshi (chain.unconfirmed.get + (pooled.paid `minus` pooled.both)),
      utxo = (chain.utxo `minus` (pooled.spentCount `minus` pooled.bothCount)) + (pooled.paidCount `minus` pooled.bothCount),
      txs = chain.txs + pooled.txs,
      received = Satoshi (chain.received.get + pooled.paid)
    }
  where
    pooled = summaryOf pool
    minus :: Word64 -> Word64 -> Word64
    minus x y = if y > x then 0 else x - y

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

-- | The key of an address in the address file: none for an address that
-- no output script has ('addressScript').
keyOf :: Address n -> Maybe AddressKey
keyOf address = scriptKey <$> addressScript address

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

-- | Where a list starts, as haskoin-store places it (@From@ of
-- @Haskoin.Store.Database.Query.Pooled@).
data From = From
  { -- | where the part of the mempool starts: at its newest entry, at the
    -- transaction that came at a second and has an id, or nowhere, for a
    -- list that has no part of the mempool
    mempool :: !(Maybe (Maybe (Down Word64, TxHash))),
    -- | the page of the part of the chain
    page :: !Page
  }

-- | Where the list that limits want starts, or 'Nothing' when the start
-- is a transaction that neither the mempool nor the chain has.
fromOf :: (KnownChain n) => Layers n -> Limits -> Lookup (Maybe From)
fromOf layers limits = case limits.start of
  Nothing -> pure (Just (From (Just Nothing) (page Nothing)))
  Just (AtBlock height) -> pure (Just (From Nothing (page (lastTxAt chain height))))
  Just (AtTx txid) -> case memberOf layers.mempool txid of
    Just member -> pure (Just (From (Just (Just (Down member.time, txid))) (page Nothing)))
    Nothing -> fmap (\found -> From Nothing (page (Just found.number))) <$> findTx chain txid
  where
    chain = confirmed layers
    page from = Page {from, skip = fromIntegral limits.offset, limit = limitOf limits}

-- | The transactions of the mempool of an address, newest first, from
-- where the list starts (the field @mempool@ of t'From'): by the second
-- each came, then by id, as haskoin-store lists them.
pooledTxRefs :: Maybe (Maybe (Down Word64, TxHash)) -> Maybe AddressPool -> [TxRef]
pooledTxRefs start pool = fromStart start [(entry, TxRef {block = MemRef time, txid}) | entry@(Down time, txid) <- maybe [] (\p -> Set.toAscList p.txs) pool]

-- | The outputs that the mempool pays an address and does not spend,
-- newest first, from where the list starts (the field @mempool@ of
-- t'From'): a start at a transaction is at its first output. They are not
-- yet in the order of haskoin-store ('unspentOrder').
pooledUnspents :: (KnownNetwork n) => Mempool n -> Maybe (Maybe (Down Word64, TxHash)) -> AddressPool -> [Unspent n]
pooledUnspents mempool from pool = fromStart start (sortOn fst [((Down time, output.outpoint), output) | output@Unspent {block = MemRef time} <- Mempool.unspentOf mempool pool])
  where
    start = fmap (fmap (\(time, txid) -> (time, OutPoint txid 0))) from

-- | The outputs of the chain that the mempool spends from an address:
-- those that it spends and did not pay itself.
chainSpentByMempool :: AddressPool -> [OutPoint]
chainSpentByMempool pool = [outpoint | outpoint <- Map.keys pool.spent, Map.notMember outpoint pool.paid]

-- | The entries of the part of the mempool of a list, from where it starts,
-- given them all, newest first.
fromStart :: (Ord k) => Maybe (Maybe k) -> [(k, a)] -> [a]
fromStart start entries = case start of
  Nothing -> []
  Just Nothing -> map snd entries
  Just (Just first) -> [entry | (k, entry) <- entries, k >= first]

-- | The number of the last transaction of a block, or 'Nothing' above the
-- best block, where every transaction is below.
lastTxAt :: Confirmed n -> BlockHeight -> Maybe Word32
lastTxAt chain height = (\entry -> entry.firstTx + entry.txCount - 1) <$> chain.entryAt height

-- | The most entries that limits want.
limitOf :: Limits -> Int
limitOf limits = if limits.limit == 0 then maxBound else fromIntegral limits.limit

-- | The transactions of an address, newest first, as haskoin-store lists
-- them: those of the mempool, by the second they came, then by id; then
-- those of the chain, by block, then by place in the block. Those of the
-- tip layer come before those of the settled files.
addressTxs :: (KnownChain n) => Layers n -> Address n -> Limits -> IO (Either Failure [TxRef])
addressTxs layers address limits = runLookup $ do
  start <- fromOf layers limits
  case (,) <$> keyOf address <*> start of
    Nothing -> pure []
    Just (key, from) -> do
      let pooled = pooledTxRefs from.mempool (addressPool layers.mempool key)
          ofChain part = do
            records <- findRecords layers.settled key
            let atTip = tipHistory (tipAddress layers.tip key)
            txRefs chain =<< newestOfBoth (\tipPart -> pure (VU.fromList (pageOf tipPart id atTip))) (settledHistory layers.settled records) part
      newestOfBoth (\part -> pure (take part.limit (drop part.skip pooled))) ofChain from.page
  where
    chain = confirmed layers

-- | The unspent outputs of addresses, newest first, each once, in the
-- order of haskoin-store ('unspentOrder'), then cut by the offset and the
-- limit.
--
-- Each address gives the outputs that the mempool pays it and does not
-- spend, then its newest outputs of the chain that the mempool does not
-- spend, as many as the offset and the limit together, and the other
-- outputs of the transaction of the last one: those of the tip layer that
-- its blocks do not spend, then those of the settled files that the tip
-- layer does not spend ('newestOutputs'). The outputs of the mempool come
-- first in the order, and those of the chain after them, by transaction,
-- newest first.
--
-- The records of the address files give the transaction of each output
-- of the chain, so the offset is passed over by whole transactions with
-- no fact of a transaction read (@pageOutputs@). Only the facts of the
-- transactions of the page are read ('unspentsOf': their ids and where
-- their outputs start, with no read of the node's files), and their
-- outputs ordered, before the rest of the offset is left out:
-- haskoin-store orders the outputs of one transaction by the bytes of
-- their index, which the records do not give. The outputs of
-- each address stay in their own list, in the order the records give
-- them, from the records to the reads: a page of 200,000 outputs costs no
-- sort and no grouping more than the reads. On testnet4, in one
-- process, 100 outputs after 50,000 take 5 ms, and took 289 ms when every
-- transaction up to the offset was read (@docs\/design\/http.md@, "Against
-- haskoin-store").
unspents :: (KnownNetwork n) => Layers n -> [Address n] -> Limits -> IO (Either Failure [Unspent n])
unspents layers addresses limits = runLookup $ do
  start <- fromOf layers limits
  case start of
    Nothing -> pure []
    Just from -> do
      -- The key of each address, with its script, which is the script of
      -- each of its outputs of the chain ('unspentsOf')
      let keyed = nubOrdOn fst [(scriptKey script, script) | address <- addresses, Just script <- [addressScript address]]
      parts <- inParallel layers.settled (partOf from . fst) keyed
      let pooled = inOrder unspentOrder (concatMap fst parts)
          offset = fromIntegral limits.offset
          shown = take (limitOf limits) (drop offset pooled)
          -- What the outputs of the mempool leave of the offset and of
          -- the limit to the outputs of the chain
          chainOffset = offset - min offset (length pooled)
          chainLimit = limitOf limits - length shown
          (inside, page) = pageOutputs chainOffset chainLimit (map snd parts)
      let ofAddresses = [(script, outputs) | ((_, script), outputs) <- zip keyed page, not (VU.null outputs)]
          -- The outputs of one address are made as the answer is written;
          -- those of several now, on the threads of their runs, and not by
          -- the sort of them all ('chainOrder')
          now = length ofAddresses > 1
      ofChain <- if chainLimit == 0 then pure [] else inParallel layers.settled (\(script, outputs) -> unspentsIn chain now script outputs) ofAddresses
      pure (shown <> take chainLimit (drop inside (chainOrder ofChain)))
  where
    chain = confirmed layers
    -- The outputs of each address come in their order ('unspentsOf'): those
    -- of one address are taken as they come, unsorted, as the answer is
    -- written
    chainOrder = \case
      [one] -> one
      lists -> inOrder unspentOrder (concat lists)
    below = tipBelow layers.tip
    -- So many outputs of each address, saturated at the largest Int
    wanted extra = fromIntegral (min (toInteger (maxBound :: Int)) (toInteger limits.offset + toInteger (limitOf limits) + toInteger extra))
    -- The outputs of the mempool of an address, and its outputs of the
    -- chain that the mempool does not spend
    partOf from key = case addressPool layers.mempool key of
      Nothing -> ([],) <$> chainOutputs from.page (wanted (0 :: Int)) key
      Just pool -> do
        let -- The outputs of the chain that the mempool spends are left
            -- out, so as many more are read
            spentHere = Map.size pool.spent - Map.size (Map.intersection pool.spent pool.paid)
            pooled = pooledUnspents layers.mempool from.mempool pool
        gone <- spentOfChain pool
        ofChain <- chainOutputs from.page (wanted spentHere) key
        pure (pooled, if Set.null gone then ofChain else VU.filter (\output -> (output.tx, output.position) `Set.notMember` gone) ofChain)
    -- The newest outputs of the chain of an address, as 'newestOutputs'
    -- gives them
    chainOutputs page want key = do
      records <- findRecords layers.settled key
      let atTip = tipAddress layers.tip key
          gone = Set.fromList [(spent.tx, spent.position) | spent <- atTip.spent]
          made =
            VU.fromList $
              sortOn
                (\output -> (Down output.tx, output.position))
                [output | output <- atTip.funded, (output.tx, output.position) `Set.notMember` gone, maybe True (output.tx <=) page.from]
          spentSettled = VU.fromList [Output {tx = spent.tx, position = spent.position, amount = spent.amount} | spent <- atTip.spent, spent.tx < below.txCount]
      newestOutputs made spentSettled (settledUnspent layers.settled records page.from) want
    -- The outputs of the chain that the mempool spends from an address,
    -- by the number of their transaction and their position in their
    -- block: the transaction of each is found by its id
    spentOfChain pool = do
      let outpoints = chainSpentByMempool pool
      found <- Map.fromList . catMaybes <$> inParallel layers.settled (\txid -> fmap (\raw -> (txid, raw.located)) <$> findRaw chain txid) (nubOrd [outpoint.hash | outpoint <- outpoints])
      pure (Set.fromList [(at.number, at.firstOutput + outpoint.index) | outpoint <- outpoints, Just at <- [Map.lookup outpoint.hash found]])

-- | The outputs of the chain that a page of unspent outputs needs, from
-- the outputs of each address of a question, and the offset and the
-- limit of the page in them: each list cut to the page.
--
-- The outputs are taken by transaction, newest first: the transactions
-- that the offset passes over whole are left out, and then whole
-- transactions until the page has its outputs. Gives with them how many
-- outputs of the first transaction the offset still leaves out, once the
-- outputs are in the order of haskoin-store. The outputs of each address
-- must be newest first, end with a whole transaction, as 'newestOutputs'
-- gives them, and be at least the offset and the limit together, or all
-- of them.
--
-- The lists are merged only to count the outputs of each transaction:
-- the page is a range of transaction numbers, which cuts each list where
-- it is. A sort and a grouping of all the outputs, with the key of each,
-- allocated 217 MB more for a page of 200,000 outputs of one address,
-- which took 10% longer than before the offset was passed over.
pageOutputs :: Int -> Int -> [VU.Vector Output] -> (Int, [VU.Vector Output])
pageOutputs offset limit lists = (inside, map (maybe (const VU.empty) cut range) lists)
  where
    (inside, rest) = passOver offset (newestFirst (map VU.toList lists))
    passOver left outputs@(first : _)
      | size <= left = passOver (left - size) after
      where
        (size, after) = sameTx first.tx outputs
    passOver left outputs = (left, outputs)
    -- The newest and the oldest transaction of the page
    range = case rest of
      first : _ | limit > 0 -> Just (first.tx, oldest first.tx 0 rest)
      _ -> Nothing
    -- The transaction taken last, with the outputs taken so far. Written
    -- so that a limit of the largest Int does not overflow
    oldest taken count outputs = case outputs of
      first : _ | count - inside < limit -> let (size, after) = sameTx first.tx outputs in oldest first.tx (count + size) after
      _ -> taken
    cut (newest, oldestTx) = VU.takeWhile (\output -> output.tx >= oldestTx) . VU.dropWhile (\output -> output.tx > newest)

-- | The outputs at the head of a list that belong to a transaction: how
-- many, and the rest of the list.
sameTx :: Word32 -> [Output] -> (Int, [Output])
sameTx tx = go 0
  where
    go !count (output : more) | output.tx == tx = go (count + 1) more
    go count outputs = (count, outputs)

-- | Lists of outputs, each newest first with the outputs of one
-- transaction together, as one list in that order. One list is its own
-- merge, with nothing made.
newestFirst :: [[Output]] -> [Output]
newestFirst = \case
  [] -> []
  [list] -> list
  lists -> newestFirst (pairs lists)
  where
    pairs (a : b : more) = merge a b : pairs more
    pairs lists = lists
    merge as@(a : moreA) bs@(b : moreB)
      | a.tx >= b.tx = a : merge moreA bs
      | otherwise = b : merge as moreB
    merge as [] = as
    merge [] bs = bs

-- | 'sortBy', with no work for a list that is in order already, as the
-- outputs of one address read from its records most often are. The sort is
-- stable, so it gives such a list unchanged.
inOrder :: (a -> a -> Ordering) -> [a] -> [a]
inOrder order items
  | ordered items = items
  | otherwise = sortBy order items
  where
    ordered (one : rest@(next : _)) = order one next /= GT && ordered rest
    ordered _ = True
