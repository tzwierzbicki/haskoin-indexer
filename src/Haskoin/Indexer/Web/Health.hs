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
-- The answer of @GET \/health@ while the indexer has no connection to its
-- node.
--
-- == The problem
--
-- haskoin-wallet asks @\/health@ before it syncs, and syncs only when the
-- answer says that the server is well. haskoin-store says so when it
-- keeps up with its peers: its blocks reach the best header, its last
-- block is recent, and it has peers. The indexer learns all of that from
-- its node, by RPC and ZeroMQ, which build-order step 5 of
-- @architecture.md@ writes. Until then it serves the blocks of its first
-- build and nothing newer, and it cannot tell how far behind the node
-- they are.
--
-- == The answer
--
-- The answer is the report of haskoin-store, with what the indexer knows
-- and nothing more. The best header and the best block are its last
-- settled block, and the ages of the last block and of the last
-- transaction are the age of that block. It has no peer: the node is
-- its one source, and it has no connection to the node. So the report
-- is never well, and @\/health@ answers 503, as haskoin-store does for a
-- store with no peer. haskoin-wallet then refuses to sync, and says why:
-- no peer, and a last block that is old on a chain that has blocks
-- every ten minutes. A warning of the report says what the indexer does
-- and does not do yet.
--
-- The alternative, a report that says that all is well, would let
-- haskoin-wallet sync against blocks that are 100 blocks old or more,
-- with no mempool: it would miss payments, and a transaction that it
-- sent would never show.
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
-- version of the indexer whose last settled block is at a height and
-- has a time: see the head of the module.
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

-- | The warning of every report: what the indexer does not do yet.
noNodeWarning :: Text
noNodeWarning = "The indexer has no connection to its node yet: it serves the blocks of its first build only, has no mempool, and cannot publish a transaction"
