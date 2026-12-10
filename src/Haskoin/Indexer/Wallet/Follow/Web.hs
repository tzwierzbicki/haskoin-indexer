{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.Web
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The routes of wallet mode over the follower: what the program serves
-- while the follower runs.
--
-- == The problem
--
-- The routes ("Haskoin.Indexer.Wallet.Web.Answers") read a
-- t'Published' of one moment: a wallet, a mempool, a first sync that
-- runs, and warnings. The follower keeps a value of its own in the
-- readers of the wallet index, a t'Follower', which holds more (the
-- pending entries, the ids of the tip layer, the stage). Each question
-- must read the parts of one value, whose files stay open until it ends.
--
-- == The design
--
-- 'followerSource' gives the routes the follower's readers, and the
-- function that picks a t'Published' in each value ('webPublishedOf'):
-- a question picks it inside 'Haskoin.Indexer.Wallet.Index.withReader',
-- so the wallet that it reads is the one that the readers hold. No copy
-- of the state is made, and nothing here runs between two steps of the
-- follower.
--
-- What the value says of itself:
--
-- * __No mempool__ while the node is behind the index (the stage
--   'Haskoin.Indexer.Wallet.Follow.Course.NodeBehind'): the balances,
--   the transactions and the unspent outputs answer from the wallet's
--   blocks only. The node's mempool then belongs to its older chain: it
--   may hold again transactions that blocks of the index above the node
--   confirm, which the answers would count twice, and spend outputs
--   that those blocks spent. A balance without its unconfirmed part is
--   safer than a wrong one. The layer keeps the node's transactions, and
--   the answers read it again once the node is level, after the sweep
--   ('Haskoin.Indexer.Wallet.Follow.Steps.sweepStep') has taken out those
--   that its blocks confirmed. Meanwhile an address that only the node's
--   mempool pays reads as never used, as each balance reads without its
--   unconfirmed part. An id of the node's mempool is left out of an
--   answer that asks for it, as haskoin-store leaves out an id that it
--   does not know, and not refused
--   ('Haskoin.Indexer.Wallet.Web.Published.heldBack'): haskoin-wallet
--   asks for the parents of its pending transactions at each sync, and a
--   refusal, which says that the id is unknown, fails the sync. A list
--   that starts at such an id starts at its newest entry. The ids of the
--   node's mempool are those of the layer, and those that the node
--   listed while it was behind
--   ('Haskoin.Indexer.Wallet.Follow.Steps.heldIds'): a transaction that
--   comes while the node is behind may never reach the layer, nor one
--   that came before a start while the node is behind.
-- * __A first sync__ while the stage is
--   'Haskoin.Indexer.Wallet.Follow.Course.Syncing': the newest height of
--   the wallet, and the node's best height as last read. That stage also
--   covers the read of the blocks that came while the program was
--   stopped, at each start: @\/health@ then says how far that read is.
-- * __A sync that has not ended__, the first or a new one, by the marks
--   of the index ('Haskoin.Indexer.Wallet.Index.walletSync'), whatever
--   the stage, with the stage: the answers refuse the questions about
--   addresses and transactions meanwhile.
-- * __A warning__ while the node is behind the index, and once the
--   follower ended ('Haskoin.Indexer.Wallet.Follow.followWallet' gives
--   the readers its last value with the reason): the sentence of the
--   stage ('Haskoin.Indexer.Wallet.Follow.Course.describeStage'), as
--   "Haskoin.Indexer.Web.Health" writes its warnings.
module Haskoin.Indexer.Wallet.Follow.Web
  ( followerSource,
    webPublishedOf,
  )
where

import Data.Set qualified as Set
import Data.Text (Text)
import Haskoin.Indexer.Layers.Mempool (Mempool, emptyMempool, hasTx, mempoolNetwork)
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..), describeStage)
import Haskoin.Indexer.Wallet.Follow.Pool (Pool (..))
import Haskoin.Indexer.Wallet.Follow.Steps (Follower (..))
import Haskoin.Indexer.Wallet.Index (Readers, newestHeight, walletCarried, walletSync)
import Haskoin.Indexer.Wallet.Store.Small (Carried (..))
import Haskoin.Indexer.Wallet.Web.Answers (walletSource)
import Haskoin.Indexer.Wallet.Web.Published (FirstSync (..), Published (..), Serving, SyncRun (..))
import Haskoin.Indexer.Web.Answers (Source)
import Haskoin.Indexer.Web.Health (warningOf)
import Haskoin.Transaction.Common (TxHash)

-- | The routes of wallet mode over the readers of a follower: see the
-- head of the module.
followerSource :: Serving -> Readers Follower -> IO Source
followerSource serving readers = walletSource serving readers webPublishedOf

-- | What a question reads in a value of the follower: its wallet, its
-- mempool layer, except while the node is behind, when the answers leave
-- the ids of the layer and of the node's last list out instead, a first
-- sync and its warnings (the head of the module). The pending entries are
-- not in the answers: their spent outputs are not all known.
webPublishedOf :: Follower -> Published
webPublishedOf follower =
  Published
    { wallet = follower.wallet,
      mempool = answered,
      heldBack,
      firstSync = syncOf follower,
      syncing = (\kind -> SyncRun {kind, stage = follower.stage}) <$> walletSync follower.wallet,
      warnings = warningsOf follower.stage <> carriedWarning follower
    }
  where
    (answered, heldBack) = mempoolsOf follower

-- | The mempool that the answers read, and whether they leave an id out:
-- while the node is behind the index, no mempool, and the ids of the
-- layer and of the node's last list left out; the layer, and none left
-- out, otherwise (the head of the module).
mempoolsOf :: Follower -> (Mempool, TxHash -> Bool)
mempoolsOf follower = case follower.stage of
  NodeBehind _ _ -> (emptyMempool (mempoolNetwork follower.pool.layer), \txid -> hasTx follower.pool.layer txid || Set.member txid follower.heldIds)
  _ -> (follower.pool.layer, const False)

-- | A first sync that runs, while the follower reads the node's chain.
syncOf :: Follower -> Maybe FirstSync
syncOf follower = case follower.stage of
  Syncing -> Just FirstSync {height, nodeHeight = maybe height (max height) follower.nodeHeight}
  _ -> Nothing
  where
    -- A wallet with no block yet has reached none: 0
    height = max 0 (newestHeight follower.wallet)

-- | The warnings of a stage.
warningsOf :: Stage -> [Text]
warningsOf stage = case stage of
  NodeBehind _ _ -> [warningOf (describeStage stage)]
  BlocksGone _ -> [warningOf (describeStage stage)]
  NodeDisagrees _ -> [warningOf (describeStage stage)]
  Ended _ -> [warningOf (describeStage stage)]
  _ -> []

-- | The warning while a new first sync that follows the node has not
-- ended: the ids of the index before it wait, refused, until it has read
-- the chain again past their height, from a node that holds every block
-- that it knows ("Haskoin.Indexer.Wallet.Follow"). While it reads by
-- height, the warning of the first sync says that it runs.
carriedWarning :: Follower -> [Text]
carriedWarning follower = case (follower.stage, walletCarried follower.wallet) of
  (Following, Just carried) ->
    [ warningOf
        ( "A new first sync runs: it has read the node's chain to height "
            <> show (newestHeight follower.wallet)
            <> ". The transactions of the index before it that no block read since holds are refused until it has read to height "
            <> show carried.reach
            <> ", from a node that has every block of its headers."
        )
    ]
  _ -> []
