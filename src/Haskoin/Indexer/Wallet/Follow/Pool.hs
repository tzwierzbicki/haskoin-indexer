{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.Pool
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The mempool of wallet mode, and its rules: which transactions of the
-- node's mempool join the mempool layer, which wait as pending entries,
-- and which of them the wallet records (@architecture.md@, "Wallet mode").
--
-- == The problem
--
-- The mempool layer ("Haskoin.Indexer.Layers.Mempool") keeps with each
-- transaction the output that each of its inputs spends, and takes no
-- transaction that lacks one. The whole index finds them in its own
-- files; wallet mode has no such files, and asks the node: a parent in
-- the layer, else the node's chain (@\/rest\/getutxos@, which still gives
-- an output that only the mempool spends), else the parent in the node's
-- mempool (@\/rest\/tx@), which a reorganisation needs: a parent that comes
-- back from a block that left the chain is in the node's mempool, and its
-- child stays there with no word of the node
-- ('Haskoin.Indexer.Node.Rest.spentCoins'). But the node changes between
-- two calls, and an output may then be found nowhere for a moment.
--
-- == The design
--
-- A transaction whose outputs are all found joins the layer. One that
-- lacks one is asked of the node again (@getmempoolentry@): if the node
-- no longer holds it, it is dropped, since a block or a removal that
-- covers it is in the node's queue of notifications; if it does, it
-- waits as a __pending entry__, out of the layer, and is tried again
-- after each notification. The layer never holds a transaction whose
-- parent is a pending entry: such a parent counts as not found, even
-- when the node's mempool gives it, so its child waits too; and when a
-- transaction becomes pending, the transactions of the layer that spend
-- it, and theirs, leave the layer and wait with it ('pendAll'). Else,
-- while the follower lags, an answer could show a child's spend without
-- its parent's payment.
--
-- The layer holds every transaction of the node's mempool, not only the
-- wallet's: an address that is not watched is "never used" only when no
-- key map holds it, the mempool's included. The wallet's own are found
-- from the layer and the window when they matter ('recordIds'): a
-- transaction that pays or spends a watched address is a wallet
-- transaction, one that spends an output of a wallet transaction is a
-- spender record.
--
-- An output pays a watched address by the rule of the blocks
-- ('Haskoin.Indexer.Wallet.Window.isWatchedScript'): its key is watched,
-- and its whole script is the script of the watched addresses of that
-- key. The layer indexes its transactions by key alone, and is the whole
-- index's: so each rule here reads the scripts, those of the outputs in
-- the bytes of the transaction, and those that it spends in its coins. A
-- stranger's script with the key of a watched address then makes no
-- record and no use.
--
-- Pure: "Haskoin.Indexer.Wallet.Follow.Steps" asks the node.
module Haskoin.Indexer.Wallet.Follow.Pool
  ( -- * The mempool of wallet mode
    Pool (..),
    emptyPool,
    pendingIds,

    -- * Transactions that come
    Came (..),
    cameOf,
    cameOfMember,
    wanted,
    Joined (..),
    joinCame,
    pendAll,

    -- * Transactions that go
    leaveTxs,
    afterConfirm,

    -- * What the wallet records
    recordIds,
    usesOf,
    usesAtKeys,
    membersAtKeys,
    spendersOf,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Short (fromShort, toShort)
import Data.Containers.ListUtils (nubOrd)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Indexer.Layers.Mempool (AddressPool (..), Coin (..), Member (..), Mempool, addTx, addressPool, afterBlock, descendants, emptyMempool, hasTx, memberOf, memberTx, outputOf, removeTx, spenderOf, spendersOfTx)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds)
import Haskoin.Indexer.Layers.Outputs (OutputStarts, outputIn, outputStarts)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.Window (Window, isWatchedScript, watchedKeyOf)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Data (Spender (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxIn (..), decodeTx)

-- | The mempool of wallet mode: the layer, and the pending entries.
data Pool = Pool
  { layer :: !Mempool,
    pending :: !(Map TxHash Came)
  }

-- | No transaction, on a network.
emptyPool :: Network -> Pool
emptyPool network = Pool {layer = emptyMempool network, pending = Map.empty}

-- | The ids of the pending entries.
pendingIds :: Pool -> Set TxHash
pendingIds pool = Map.keysSet pool.pending

-- | A transaction that the node gave: decoded, its bytes, where its
-- outputs start in them, and the second that it came.
data Came = Came
  { tx :: !Tx,
    raw :: !ByteString,
    starts :: !OutputStarts,
    time :: !Word64
  }

-- | A transaction from what the node gave of it: its bytes and the second
-- it came. 'Nothing' for bytes that are not one whole transaction.
cameOf :: (ByteString, Word64) -> Maybe Came
cameOf (raw, time) = do
  starts <- outputStarts (toShort raw)
  tx <- either (const Nothing) Just (decodeTx raw)
  pure Came {tx, raw, starts, time}

-- | A transaction of the layer, as it came.
cameOfMember :: Member -> Maybe Came
cameOfMember member = (\tx -> Came {tx, raw = fromShort member.raw, starts = member.starts, time = member.time}) <$> memberTx member

-- | The outputs to ask the node for, for transactions that came: those
-- whose transaction is neither in the layer nor among those that came,
-- and is not a pending entry, which counts as not found.
wanted :: Pool -> Map TxHash Came -> [OutPoint]
wanted pool batch =
  nubOrd
    [ input.outpoint
    | came <- Map.elems batch,
      input <- came.tx.inputs,
      let parent = input.outpoint.hash,
      not (hasTx pool.layer parent),
      Map.notMember parent batch,
      Map.notMember parent pool.pending
    ]

-- | What came of a batch of transactions.
data Joined = Joined
  { -- | the pool with those that joined the layer
    pool :: !Pool,
    -- | the ids of those that joined, parents first
    joined :: ![TxHash],
    -- | those that lack an output, for the node to say whether it still
    -- holds them
    lacking :: !(Map TxHash Came)
  }

-- | Transactions that came join the layer, given the outputs that the
-- node gave: each whose every spent output is found in the layer (its
-- parents of the batch first) or among those given, and whose parent is
-- no pending entry. A transaction that the layer or the pending entries
-- hold already is left out.
joinCame :: Pool -> Map TxHash Came -> Map OutPoint Coin -> Joined
joinCame start batch found = go start [] (Map.filterWithKey (\txid _ -> not (hasTx start.layer txid) && Map.notMember txid start.pending) batch)
  where
    go pool joined waiting =
      let (ready, rest) = Map.partition (isJust . coinsFor pool waiting) waiting
          pool' = Map.foldlWithKey' (\p txid came -> maybe p (\coins -> p {layer = addTx txid came.tx (memberOf' came coins) p.layer}) (coinsFor p waiting came)) pool ready
       in if Map.null ready
            then Joined {pool, joined = reverse joined, lacking = waiting}
            else go pool' (reverse (Map.keys ready) <> joined) rest
    -- The spent outputs of a transaction, when each is found now: a parent
    -- still waiting is not found yet
    coinsFor pool waiting came = mapM (coinOf pool waiting) came.tx.inputs
    coinOf pool waiting input
      | Map.member parent pool.pending || Map.member parent waiting = Nothing
      | hasTx pool.layer parent = outputOf pool.layer input.outpoint
      | otherwise = Map.lookup input.outpoint found
      where
        parent = input.outpoint.hash
    memberOf' came coins = Member {raw = toShort came.raw, starts = came.starts, time = came.time, coins}

-- | Transactions that the node still holds and whose outputs were not all
-- found become pending entries; the transactions of the layer that spend
-- theirs, at any depth, leave the layer and wait with them. The ids of
-- those that left the layer.
pendAll :: Map TxHash Came -> Pool -> (Pool, [TxHash])
pendAll new pool = (Pool {layer, pending = Map.unions [pool.pending, new, Map.fromList moved]}, map fst moved)
  where
    children = nubOrd [spender.txid | txid <- Map.keys new, spender <- IntMap.elems (spendersOfTx pool.layer txid)]
    moved = [(txid, came) | txid <- descendants children pool.layer, Just came <- [memberOf pool.layer txid >>= cameOfMember]]
    layer = foldl' (flip removeTx) pool.layer (map fst moved)

-- | Transactions leave the mempool with no block: out of the layer or the
-- pending entries. The ids of those that the pool held. The
-- transactions that spend their outputs stay: the node says when each
-- leaves.
leaveTxs :: [TxHash] -> Pool -> (Pool, [TxHash])
leaveTxs txids pool = (Pool {layer = foldl' (flip removeTx) pool.layer txids, pending = foldl' (flip Map.delete) pool.pending txids}, held)
  where
    held = [txid | txid <- txids, hasTx pool.layer txid || Map.member txid pool.pending]

-- | The pool after a block of these transactions joined the chain: its
-- transactions leave the layer and the pending entries, and so do the
-- transactions of the layer that spend an output that the block spends,
-- with every transaction that spends theirs
-- ('Haskoin.Indexer.Layers.Mempool.afterBlock'). The ids of the latter,
-- which left the mempool with no block.
afterConfirm :: [(TxHash, Tx)] -> Pool -> (Pool, [TxHash])
afterConfirm block pool = (Pool {layer = afterBlock block pool.layer, pending = foldl' (flip Map.delete) pool.pending (map fst block)}, descendants conflicts pool.layer)
  where
    ids = Set.fromList (map fst block)
    conflicts = nubOrd [spender.txid | (_, tx) <- block, input <- tx.inputs, Just spender <- [spenderOf pool.layer input.outpoint], spender.txid `Set.notMember` ids]

-- | Of transactions of the layer, the ids of those that the wallet
-- records: a wallet transaction pays or spends a watched address; a
-- spender record spends an output of a wallet transaction, given whether
-- a transaction outside the mempool is one.
recordIds :: AddressKinds -> Window -> (TxHash -> Bool) -> Mempool -> [TxHash] -> Set TxHash
recordIds kinds window outside layer txids = Set.fromList [txid | txid <- txids, Just member <- [memberOf layer txid], Just tx <- [memberTx member], records member tx]
  where
    records member tx = walletMember member || any (walletTx . (\input -> input.outpoint.hash)) tx.inputs
    walletTx txid
      | hasTx layer txid = maybe False walletMember (memberOf layer txid)
      | otherwise = outside txid
    walletMember member = any (isWatchedScript kinds window) (outputScripts member <> map (\coin -> fromShort coin.script) member.coins)

-- | The script fields of the outputs of a transaction of the layer, read
-- in its bytes.
outputScripts :: Member -> [ByteString]
outputScripts member = go 0
  where
    go index = case outputIn member.raw member.starts index of
      Just coin -> fromShort coin.script : go (index + 1)
      Nothing -> []

-- | The watched keys that transactions of the layer pay, each by an
-- output whose script is the script of its addresses: their uses.
usesOf :: AddressKinds -> Window -> Mempool -> [TxHash] -> [AddressKey]
usesOf kinds window layer txids =
  nubOrd
    [ key
    | txid <- txids,
      Just member <- [memberOf layer txid],
      script <- outputScripts member,
      Just (key, _) <- [watchedKeyOf kinds window script]
    ]

-- | Of keys that entered a window, those that the layer pays by an
-- output whose script is the script of their addresses: their uses, for
-- the pass over the mempool of 'Haskoin.Indexer.Wallet.Index.enterKeys'.
usesAtKeys :: AddressKinds -> Window -> Mempool -> [AddressKey] -> [AddressKey]
usesAtKeys kinds window layer keys = [key | key <- keys, Just pool <- [addressPool layer key], any paysScript (Map.keys pool.paid)]
  where
    paysScript outpoint = maybe False (\coin -> isWatchedScript kinds window (fromShort coin.script)) (outputOf layer outpoint)

-- | The transactions of the layer that pay or spend keys.
membersAtKeys :: Mempool -> [AddressKey] -> [TxHash]
membersAtKeys layer keys = nubOrd [txid | key <- keys, Just pool <- [addressPool layer key], (_, txid) <- Set.toList pool.txs]

-- | The transactions of the layer that spend outputs of transactions.
spendersOf :: Mempool -> [TxHash] -> [TxHash]
spendersOf layer txids = nubOrd [spender.txid | txid <- txids, spender <- IntMap.elems (spendersOfTx layer txid)]
