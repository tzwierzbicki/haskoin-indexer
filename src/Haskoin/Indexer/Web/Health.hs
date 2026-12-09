{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Web.Health
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The answer of @GET \/health@: whether haskoin-wallet can rely on the
-- indexer now.
--
-- == The problem
--
-- haskoin-wallet asks @\/health@ before it syncs, sweeps or sends, and
-- goes on only when the answer says that the server is well.
-- haskoin-store says so when four checks pass: its blocks reach the best
-- header, the best header is less than 4 hours old, it has a peer, and
-- its database takes writes. The age of its last transaction and the
-- transactions that wait are reported, and decide nothing. A wallet needs
-- more than the blocks: the unconfirmed transactions, its own included,
-- and a way to publish one. The indexer has both from its node only.
--
-- == The answer
--
-- The answer is the report of haskoin-store, each check with what the
-- indexer knows ('healthOf'):
--
-- * The best header is the one that the node gives by RPC, and the best
--   block that of the layers: a node that still syncs, or an indexer that
--   cannot follow its files, fails the check. The node's header is asked
--   every 10 s, so a block may come after it: the best header is then
--   that block, which the node has, and not a header below it.
-- * The age of the last block is that of the best block of the layers:
--   a node that stops getting blocks fails the check after 4 hours, as
--   haskoin-store does.
-- * The age of the last transaction is that of the newest transaction of
--   the mempool, or of the best block when it is newer.
-- * The transactions that wait are those of a read of the whole mempool
--   that are not read yet.
-- * The peers are those of the node, while the indexer follows its
--   messages and has its whole mempool; else none, with a warning that
--   says why and what to do, and what the indexer does meanwhile, in the
--   words of the mode: where it reads the node's new blocks, a
--   t'Haskoin.Indexer.Follow.Node.BlocksFrom'. Without the messages, or while the mempool
--   is read, the indexer lists fewer unconfirmed transactions than the
--   node has, and haskoin-wallet would take one of its own that the
--   indexer does not list yet as one that the network forgot. A warning
--   is the sentence of the log without its last period, as haskoin-store
--   writes its warnings: the text of the report puts one after each.
--
-- The report of the mempool says the same: one source, the node, while
-- the indexer follows it; @syncing@ while its mempool is read, @synced@
-- once it is, and @unknown@ without the node; the transactions held,
-- which spend an output found nowhere.
--
-- == Wallet mode
--
-- Wallet mode reads the node's blocks at each start before it follows
-- the node's messages: the blocks that came while it was stopped, or the
-- whole chain at its first start. Its report ('beforeFollowing') gives
-- the node's peers until it has the node's whole mempool, and says that
-- the mempool is read (@syncing@). haskoin-wallet, from 0.10, refuses a
-- store whose mempool is read with a sentence of its own, "still loading
-- its unconfirmed transactions", where a report with no peer made it say
-- that the store has no peer, for the whole first sync. It still takes
-- no unconfirmed transaction of its own that the index does not list yet
-- for one that the network forgot. The report is well then, as that of
-- haskoin-store while its mempool is read: haskoin-store-data counts the
-- blocks, the last block, the peers and the database, and not the
-- mempool.
--
-- The bounds of the checks are the defaults of haskoin-store: 3 blocks
-- behind the headers, a last block of 4 hours and a last transaction of
-- 30 minutes, which the options of the program change as those of
-- haskoin-store do, 10,000 transactions that wait, 1 peer.
module Haskoin.Indexer.Web.Health
  ( HealthLimits (..),
    defaultHealthLimits,
    Tips (..),
    healthOf,
    beforeFollowing,
    warningOf,
  )
where

import Data.Text qualified as T
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), Stage (..), describeStage, pendingTxs)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Network.Data (Network (..))
import Haskoin.Store.Data (BlockHealth (..), CountHealth (..), HealthCheck (..), MaxHealth (..), MempoolHealth (..), MempoolSync (..), TimeHealth (..))

-- | The bounds of the checks that the options of the program set.
data HealthLimits = HealthLimits
  { -- | the most seconds since the best block (@--block-timeout@)
    blockTimeout :: !Word64,
    -- | the most seconds since the last transaction (@--tx-timeout@)
    txTimeout :: !Word64
  }
  deriving (Eq, Show)

-- | The bounds of haskoin-store: 4 hours for a block, 30 minutes for a
-- transaction.
defaultHealthLimits :: HealthLimits
defaultHealthLimits = HealthLimits {blockTimeout = 4 * 3600, txTimeout = 30 * 60}

-- | What the layers of a question say of the newest block and
-- transaction.
data Tips = Tips
  { -- | the height of the best block
    height :: !BlockHeight,
    -- | its time, in seconds since 1970
    blockTime :: !Word32,
    -- | the second that the newest transaction of the mempool came, if
    -- the mempool has one
    txTime :: !(Maybe Word64)
  }
  deriving (Eq, Show)

-- | The report of the indexer at a time, in seconds since 1970, for a
-- version of the indexer that reads the node's new blocks from a place,
-- with bounds, what it knows of its node, and the tips of its layers: see
-- the head of the module.
healthOf :: BlocksFrom -> HealthLimits -> Network -> String -> Word64 -> NodeState -> Tips -> HealthCheck
healthOf from limits network version now node tips =
  HealthCheck
    { blocks = BlockHealth {headers = maybe tips.height (max tips.height . (.headers)) node.facts, blocks = tips.height, max = 3},
      lastBlock = TimeHealth {age = ageOf (fromIntegral tips.blockTime), max = fromIntegral limits.blockTimeout},
      lastTx = TimeHealth {age = ageOf (maybe blockTime (max blockTime) tips.txTime), max = fromIntegral limits.txTimeout},
      pendingTxs = MaxHealth {count = fromIntegral (pendingTxs node), max = 10000},
      peers = CountHealth {count = if following then maybe 0 (\facts -> fromIntegral facts.connections) node.facts else 0, min = 1},
      network = network.name,
      version,
      time = now,
      redis = Nothing,
      database = Nothing,
      mempool =
        Just
          MempoolHealth
            { sources = if following then 1 else 0,
              dirty = not following,
              known = fromIntegral (pendingTxs node),
              held = fromIntegral node.held,
              sync = case node.stage of
                Following -> MempoolSynced
                Loading _ _ -> MempoolSyncing
                _ -> MempoolUnknown
            },
      warnings =
        [warningOf (describeStage from node.stage) | not following]
          <> ["The RPC of the node did not answer the last time that the indexer asked for its peers" | following, Nothing <- [node.facts]]
    }
  where
    following = node.stage == Following
    blockTime = fromIntegral tips.blockTime
    ageOf :: Word64 -> Int64
    ageOf time = fromIntegral now - fromIntegral time

-- | The report of wallet mode, from that of 'healthOf' and the node's
-- state that made it ("Wallet mode" in the head of the module). While
-- the indexer has not reached the node's messages ('Starting') or reads
-- its mempool ('Loading'), and has the node's peers and best header: the
-- node's peers, a mempool that is read, and no warning that the indexer
-- has not reached its node. Otherwise the report of 'healthOf'.
beforeFollowing :: NodeState -> HealthCheck -> HealthCheck
beforeFollowing node check = case (node.stage, node.facts) of
  (Starting, Just facts) -> reading facts (filter (/= warningOf (describeStage FromRest Starting)) check.warnings)
  (Loading _ _, Just facts) -> reading facts check.warnings
  _ -> check
  where
    reading facts warnings =
      check
        { peers = CountHealth {count = fromIntegral facts.connections, min = 1},
          mempool = readMempool <$> check.mempool,
          warnings
        }
    readMempool pool = MempoolHealth {sources = pool.sources, dirty = pool.dirty, known = pool.known, held = pool.held, sync = MempoolSyncing}

-- | A warning of the report, from a sentence of the log: without its last
-- period. A warning of haskoin-store has none, and the text of the report
-- puts one after each ('Haskoin.Store.Data.healthText').
warningOf :: String -> T.Text
warningOf sentence = let text = T.pack sentence in fromMaybe text (T.stripSuffix "." text)
