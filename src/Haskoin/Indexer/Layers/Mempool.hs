{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Layers.Mempool
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The mempool layer: the unconfirmed transactions of the node, in memory,
-- with what the answers need of them (@architecture.md@, "The mempool and
-- the node").
--
-- == The problem
--
-- An answer of haskoin-store lays the mempool over the chain: a balance
-- counts what unconfirmed transactions pay and spend, a list of
-- transactions starts with the unconfirmed ones, an output that an
-- unconfirmed transaction spends is no longer unspent, and a transaction
-- shows the unconfirmed input that spends each of its outputs. The node
-- names its mempool transactions and gives their bytes, but not the
-- outputs that they spend: those are found once, when a transaction
-- comes, in the mempool, in the tip layer or in the settled files
-- ("Haskoin.Indexer.Layers", 'Haskoin.Indexer.Layers.coinsOf'), and kept
-- with it.
--
-- == The design
--
-- A t'Mempool' is an immutable value, as the tip layer is: a change gives
-- a new value, and a question keeps the one that it took. It holds each
-- transaction as the bytes that the node gave, the time that it came, and
-- the output that each of its inputs spends, a t'Coin', and three indexes
-- that follow from them: the input that spends each output, the
-- transactions of each address, and what the mempool pays to each address
-- and spends of it. This module is pure: the follower of the node's
-- messages makes the changes ("Haskoin.Indexer.Follow.Node").
--
-- The rules of the answers are those of the pool of haskoin-store
-- (@Haskoin.Store.Fleet.Pool@ and @applySummary@ of
-- @Haskoin.Store.Database.Query.Pooled@): a transaction touches each
-- address that it pays or spends from, the transactions of an address are
-- newest first, and by id within a second, and a balance takes away what
-- the mempool both pays and spends ('summaryOf').
--
-- A transaction that a block confirms leaves the mempool with no message
-- of the node, and so do those that spend what the block spends: the
-- follower removes them when it publishes the block ('afterBlock'), so
-- that no answer counts a transaction both in a block and in the mempool.
-- A transaction that leaves the mempool without a block is kept nowhere:
-- haskoin-wallet marks one that its server no longer gives as dead, and
-- brings it back when a server lists it again.
--
-- The bytes are kept and not the decoded transaction: a decoded
-- transaction of haskoin-core takes several times its size, and an answer
-- decodes the few that it shows. The alternative of reading the outputs
-- that a transaction spends at each answer would cost the reads of the
-- settled files for every input of every unconfirmed transaction of a
-- wallet, at each request.
--
-- With its bytes, a member keeps where each of its outputs starts in them
-- ("Haskoin.Indexer.Layers.Outputs"), 4 bytes for each output, so that an
-- output of a member is read in constant time with no decode ('outputOf'):
-- a child that comes reads the output of its parent that it spends, and
-- the unspent outputs of an address are read one by one.
module Haskoin.Indexer.Layers.Mempool
  ( -- * The layer
    Mempool,
    emptyMempool,
    mempoolNetwork,
    mempoolSize,
    memberIds,
    newestTime,
    Coin (..),
    Member (..),

    -- * Changes
    addTx,
    removeTx,
    afterBlock,
    descendants,

    -- * Lookups
    memberOf,
    memberTx,
    outputOf,
    hasTx,
    spenderOf,
    spendersOfTx,
    memTxData,
    AddressPool (..),
    addressPool,
    Summary (..),
    summaryOf,
    unspentOf,
  )
where

import Data.ByteString.Short (ShortByteString, fromShort)
import Data.Containers.ListUtils (nubOrd)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Address (scriptToAddressBS)
import Haskoin.Indexer.Layers.Outputs (Coin (..), OutputStarts, outputIn)
import Haskoin.Indexer.Scan.AddressKey (AddressKey, addressKey)
import Haskoin.Network.Data (Network (..))
import Haskoin.Store.Data (BlockRef (..), Prev (..), Spender (..), TxData (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxIn (..), TxOut (..), decodeTx)
import Haskoin.Util (eitherToMaybe)

-- | A transaction of the mempool.
data Member = Member
  { -- | its bytes, as the node gave them, witness included
    raw :: !ShortByteString,
    -- | where each of its outputs starts in its bytes
    starts :: {-# UNPACK #-} !OutputStarts,
    -- | the second it came, since 1970
    time :: !Word64,
    -- | the output that each input spends, in the order of the inputs
    coins :: ![Coin]
  }
  deriving (Eq, Show)

-- | What the mempool holds for an address: see 'addressPool'.
data AddressPool = AddressPool
  { -- | the transactions that pay it or spend from it, with the second
    -- each came: newest first, and by id within a second
    txs :: !(Set (Down Word64, TxHash)),
    -- | the outputs that the mempool pays to it, with the second their
    -- transaction came and their amount
    paid :: !(Map OutPoint (Word64, Word64)),
    -- | the outputs of it that the mempool spends, with their amount
    spent :: !(Map OutPoint Word64)
  }
  deriving (Eq, Show)

-- | The mempool layer: see the head of the module.
data Mempool = Mempool
  { network :: !Network,
    members :: !(Map TxHash Member),
    -- | the input that spends each output
    spenders :: !(Map OutPoint Spender),
    addresses :: !(Map AddressKey AddressPool),
    -- | the seconds of the transactions, with how many came in each: the
    -- newest is the last one
    times :: !(Map Word64 Int)
  }

-- | A mempool of a network with no transaction.
emptyMempool :: Network -> Mempool
emptyMempool network = Mempool {network, members = Map.empty, spenders = Map.empty, addresses = Map.empty, times = Map.empty}

-- | The network of the transactions of a mempool.
mempoolNetwork :: Mempool -> Network
mempoolNetwork mempool = mempool.network

-- | The count of transactions of a mempool.
mempoolSize :: Mempool -> Int
mempoolSize mempool = Map.size mempool.members

-- | The ids of the transactions of a mempool, in their order.
memberIds :: Mempool -> [TxHash]
memberIds mempool = Map.keys mempool.members

-- | The second that the newest transaction came, if the mempool has one.
newestTime :: Mempool -> Maybe Word64
newestTime mempool = fst <$> Map.lookupMax mempool.times

-- | The mempool with one more transaction, of this id, decoded from the
-- bytes of the member. A transaction that the mempool has stays as it
-- is, and so does one whose coins are not one for each input: no answer
-- could show its inputs.
addTx :: TxHash -> Tx -> Member -> Mempool -> Mempool
addTx txid tx member mempool
  | Map.member txid mempool.members || length member.coins /= length tx.inputs = mempool
  | otherwise =
      Mempool
        { network = mempool.network,
          members = Map.insert txid member mempool.members,
          spenders = foldl' (\known (at, input) -> Map.insert input.outpoint Spender {txid, index = at} known) mempool.spenders (zip [0 ..] tx.inputs),
          addresses = foldl' (\known (key, change) -> Map.alter (Just . change . maybe noPool id) key known) mempool.addresses (addressChanges mempool.network txid tx member True),
          times = Map.insertWith (+) member.time 1 mempool.times
        }

-- | The mempool without the transaction of an id, if it has it. The
-- transactions that spend its outputs stay: the node says when each
-- leaves.
removeTx :: TxHash -> Mempool -> Mempool
removeTx txid mempool = case Map.lookup txid mempool.members >>= \member -> (member,) <$> eitherToMaybe (decodeTx (fromShort member.raw)) of
  Nothing -> mempool
  Just (member, tx) ->
    Mempool
      { network = mempool.network,
        members = Map.delete txid mempool.members,
        spenders = foldl' (flip Map.delete) mempool.spenders [input.outpoint | input <- tx.inputs],
        addresses = foldl' (\known (key, change) -> Map.update (nonEmpty . change) key known) mempool.addresses (addressChanges mempool.network txid tx member False),
        times = Map.update (\count -> if count <= 1 then Nothing else Just (count - 1)) member.time mempool.times
      }
  where
    nonEmpty pool
      | Set.null pool.txs && Map.null pool.paid && Map.null pool.spent = Nothing
      | otherwise = Just pool

-- | What a transaction adds to the pool of each address that it touches,
-- or takes away from it: the transaction itself, the outputs that it pays
-- to the address, and the outputs of the address that it spends.
addressChanges :: Network -> TxHash -> Tx -> Member -> Bool -> [(AddressKey, AddressPool -> AddressPool)]
addressChanges network txid tx member adding =
  [(key, \pool -> AddressPool {txs = change (Set.insert entry) (Set.delete entry) pool.txs, paid = pool.paid, spent = pool.spent}) | key <- nubOrd (map fst paying <> map fst spending)]
    <> [(key, \pool -> AddressPool {txs = pool.txs, paid = change (Map.insert outpoint (member.time, value)) (Map.delete outpoint) pool.paid, spent = pool.spent}) | (key, (outpoint, value)) <- paying]
    <> [(key, \pool -> AddressPool {txs = pool.txs, paid = pool.paid, spent = change (Map.insert outpoint value) (Map.delete outpoint) pool.spent}) | (key, (outpoint, value)) <- spending]
  where
    entry = (Down member.time, txid)
    change :: a -> a -> a
    change add remove = if adding then add else remove
    paying = [(key, (OutPoint txid at, output.value)) | (at, output) <- zip [0 ..] tx.outputs, Just key <- [addressKey network output.script]]
    spending = [(key, (input.outpoint, coin.value)) | (input, coin) <- zip tx.inputs member.coins, Just key <- [addressKey network (fromShort coin.script)]]

-- | A pool with nothing.
noPool :: AddressPool
noPool = AddressPool {txs = Set.empty, paid = Map.empty, spent = Map.empty}

-- | The mempool after a block of these transactions joined the chain:
-- without the transactions of the block, and without those that spend an
-- output that a transaction of the block spends, with every transaction
-- that spends theirs (@removeForBlock@ of Bitcoin Core). The transactions
-- that spend the outputs of a transaction of the block stay: their coins
-- are now in the block.
afterBlock :: [(TxHash, Tx)] -> Mempool -> Mempool
afterBlock block mempool = foldl' (flip removeTx) mempool (confirmedHere <> descendants conflicts mempool)
  where
    ids = Set.fromList (map fst block)
    confirmedHere = [txid | (txid, _) <- block, Map.member txid mempool.members]
    conflicts =
      nubOrd
        [ spender.txid
        | (_, tx) <- block,
          input <- tx.inputs,
          Just spender <- [Map.lookup input.outpoint mempool.spenders],
          spender.txid `Set.notMember` ids
        ]

-- | Transactions of the mempool and every transaction that spends their
-- outputs, at any depth, each once, parents first: each transaction comes
-- before every transaction that spends one of its outputs. An id that the
-- mempool does not have is left out.
--
-- The walk goes in depth, with a stack of its own, and notes a
-- transaction once every transaction that spends its outputs is noted:
-- the reverse of that order puts the parents first. A walk in breadth
-- does not, when a child also spends the output of a sibling. Each
-- transaction and each input that spends it is taken once: a parent of
-- many children, or a long chain, costs what it holds, times the
-- logarithm of the size of the mempool.
descendants :: [TxHash] -> Mempool -> [TxHash]
descendants roots mempool = walk [] Set.empty (map Enter roots)
  where
    walk noted _ [] = noted
    walk noted seen (Leave txid : rest) = walk (txid : noted) seen rest
    walk noted seen (Enter txid : rest)
      | txid `Set.member` seen || Map.notMember txid mempool.members = walk noted seen rest
      | otherwise = walk noted (Set.insert txid seen) ([Enter spender.txid | spender <- IntMap.elems (spendersOfTx mempool txid)] <> (Leave txid : rest))

-- | A step of the walk of 'descendants': a transaction to look at, or one
-- whose descendants are all noted.
data Step = Enter !TxHash | Leave !TxHash

-- | A transaction of the mempool, by its id.
memberOf :: Mempool -> TxHash -> Maybe Member
memberOf mempool txid = Map.lookup txid mempool.members

-- | Whether the mempool has the transaction of an id.
hasTx :: Mempool -> TxHash -> Bool
hasTx mempool txid = Map.member txid mempool.members

-- | The transaction of a member, decoded. The bytes came from the node and
-- were decoded once when it came, so they decode again.
memberTx :: Member -> Maybe Tx
memberTx member = eitherToMaybe (decodeTx (fromShort member.raw))

-- | The output that an outpoint names, when a transaction of the mempool
-- has it: read from the bytes of the transaction, with no decode.
outputOf :: Mempool -> OutPoint -> Maybe Coin
outputOf mempool outpoint = memberOf mempool outpoint.hash >>= \member -> outputIn member.raw member.starts outpoint.index

-- | The input of the mempool that spends an output, if one does.
spenderOf :: Mempool -> OutPoint -> Maybe Spender
spenderOf mempool outpoint = Map.lookup outpoint mempool.spenders

-- | The inputs of the mempool that spend outputs of a transaction, by the
-- index of the output. The transaction may be in the mempool or in a
-- block.
spendersOfTx :: Mempool -> TxHash -> IntMap Spender
spendersOfTx mempool txid =
  IntMap.fromList
    [ (fromIntegral outpoint.index, spender)
    | (outpoint, spender) <- Map.toAscList (Map.takeWhileAntitone (\outpoint -> outpoint.hash == txid) (Map.dropWhileAntitone (\outpoint -> outpoint.hash < txid) mempool.spenders))
    ]

-- | What haskoin-store keeps of a transaction of its mempool: in the
-- mempool since the second it came, which is also its time, not deleted,
-- replaceable when the network replaces unconfirmed transactions by fee
-- (every one on Bitcoin since Bitcoin Core 28), with the outputs that it
-- spends and the inputs of the mempool that spend its outputs.
memTxData :: Mempool -> TxHash -> Tx -> Member -> TxData
memTxData mempool txid tx member =
  TxData
    { block = MemRef member.time,
      tx,
      prevs = IntMap.fromList (zip [0 ..] [Prev {script = fromShort coin.script, value = coin.value} | coin <- member.coins]),
      deleted = False,
      rbf = mempool.network.replaceByFee,
      timestamp = member.time,
      spenders = spendersOfTx mempool txid
    }

-- | What the mempool holds for the address of a key, if anything.
addressPool :: Mempool -> AddressKey -> Maybe AddressPool
addressPool mempool key = Map.lookup key mempool.addresses

-- | The sums of what the mempool does at an address, as haskoin-store
-- keeps them (@MemSummary@): a balance of the chain becomes one with the
-- mempool with them.
data Summary = Summary
  { -- | the transactions that touch it
    txs :: !Word64,
    -- | the amount and the count of the outputs that the mempool pays it
    paid :: !Word64,
    paidCount :: !Word64,
    -- | the amount and the count of its outputs that the mempool spends
    spent :: !Word64,
    spentCount :: !Word64,
    -- | the amount and the count of the outputs that the mempool both
    -- pays it and spends
    both :: !Word64,
    bothCount :: !Word64
  }
  deriving (Eq, Show)

-- | The sums of what the mempool holds for an address.
summaryOf :: AddressPool -> Summary
summaryOf pool =
  Summary
    { txs = fromIntegral (Set.size pool.txs),
      paid = sum (map snd (Map.elems pool.paid)),
      paidCount = fromIntegral (Map.size pool.paid),
      spent = sum (Map.elems pool.spent),
      spentCount = fromIntegral (Map.size pool.spent),
      both = sum (map snd inside),
      bothCount = fromIntegral (length inside)
    }
  where
    inside = Map.elems (Map.intersection pool.paid pool.spent)

-- | The outputs that the mempool pays to an address and does not spend,
-- as unspent outputs in the mempool, in no order.
unspentOf :: Mempool -> AddressPool -> [Unspent]
unspentOf mempool pool =
  [ Unspent
      { block = MemRef time,
        outpoint,
        value,
        script,
        address = eitherToMaybe (scriptToAddressBS mempool.network script)
      }
  | (outpoint, (time, value)) <- Map.toList pool.paid,
    Map.notMember outpoint mempool.spenders,
    Just coin <- [outputOf mempool outpoint],
    let script = fromShort coin.script
  ]
