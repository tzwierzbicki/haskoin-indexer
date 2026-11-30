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
-- The answer of @GET \/health@ while the indexer follows the node's
-- files and has no connection to the node.
--
-- == The problem
--
-- haskoin-wallet asks @\/health@ before it syncs, sweeps or sends, and
-- goes on only when the answer says that the server is well.
-- haskoin-store says so when four checks pass: its blocks reach the best
-- header, the best header is less than 4 hours old, it has a peer, and
-- its database takes writes. The age of its last transaction and the
-- transactions that wait are reported, and decide nothing. The indexer
-- follows the blocks of the node's files, which build-order step 4 of
-- @architecture.md@ wrote. The mempool, publishing and what the node
-- says of its peers come from the node, by RPC and ZeroMQ, which step 5
-- writes.
--
-- == The answer
--
-- The answer is the report of haskoin-store, with what the indexer knows
-- and nothing more:
--
-- * The best header and the best block are the best block of the layers,
--   which the follower keeps up to date with the node's files. The
--   indexer knows no header that the files do not hold.
-- * The ages of the last block and of the last transaction are the age
--   of that block, as haskoin-store gives the age of its best header
--   when its mempool has nothing newer. A node that stops, or that stops
--   getting blocks, makes the last block old, and the check fails after
--   4 hours, as it does for haskoin-store.
-- * It has no peer. The node is its one source, and it has no connection
--   to the node: it cannot hand a transaction to anyone. 0 is the only
--   true count.
--
-- So the report is never well, and @\/health@ answers 503, as
-- haskoin-store does for a store with no peer. haskoin-wallet then
-- refuses to sync, and says why: no peer. A warning of the report says
-- what the indexer does and does not do yet.
--
-- The alternative, a peer for the node's files, would make the report
-- well, and haskoin-wallet would sync. Its blocks would be right, but a
-- sync needs the mempool too: haskoin-wallet marks dead each unconfirmed
-- transaction that the server does not give, a payment to the wallet or
-- one that it sent, and sends again each of its own that the server does
-- not list, which the indexer cannot hand to anyone. The check of peers
-- is the one that says this, since a peer is what gives haskoin-store
-- its mempool and takes the transactions that it publishes.
--
-- The bounds of the checks are the defaults of haskoin-store: 3 blocks
-- behind the headers, a last block of 4 hours, a last transaction of 30
-- minutes, 10,000 transactions that wait, 1 peer.
module Haskoin.Indexer.Web.Health
  ( healthOf,
    noNodeWarning,
  )
where

import Data.Text (Text)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Network.Data (Network (..))
import Haskoin.Store.Data (BlockHealth (..), CountHealth (..), HealthCheck (..), MaxHealth (..), TimeHealth (..))

-- | The report of the indexer at a time, in seconds since 1970, for a
-- version of the indexer whose best block is at a height and has a
-- time: see the head of the module.
healthOf :: Network -> String -> Word64 -> BlockHeight -> Word32 -> HealthCheck
healthOf network version now height timestamp =
  HealthCheck
    { blocks = BlockHealth {headers = height, blocks = height, max = 3},
      lastBlock = TimeHealth {age, max = 4 * 3600},
      lastTx = TimeHealth {age, max = 30 * 60},
      pendingTxs = MaxHealth {count = 0, max = 10000},
      peers = CountHealth {count = 0, min = 1},
      network = network.name,
      version,
      time = now,
      redis = Nothing,
      database = Nothing,
      mempool = Nothing,
      warnings = [noNodeWarning]
    }
  where
    age = fromIntegral now - fromIntegral timestamp

-- | The warning of every report: what the indexer does and does not do
-- yet.
noNodeWarning :: Text
noNodeWarning = "The indexer has no connection to its node yet: it follows the blocks of the node's files, but has no mempool and cannot publish a transaction"
