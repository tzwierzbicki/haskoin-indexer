{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Node.Prune
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- How far wallet mode deletes the blocks of a node that it prunes by
-- hand, and what the node's answers to @pruneblockchain@ mean.
--
-- == The problem
--
-- A node with @prune=1@ deletes nothing by itself: the indexer calls
-- @pruneblockchain(h)@, on which the node deletes each block file whose
-- blocks are all at or below the lower of @h@ and its tip less 288. A
-- deleted block cannot come back but by a new download of the whole
-- chain. So the indexer must never ask above what it no longer needs:
-- the blocks that it has folded, and made durable, and none that the
-- journal may still have to undo. And each call that deletes a file makes
-- the node write its cache of coins to the drive, so it calls only once
-- the node's blocks pass a budget.
--
-- == The design
--
-- 'pruneTarget' gives the height to ask, or none, from numbers that the
-- caller gives: where the index stands ('Reach'), the node's blocks, the
-- budget, and the hold of a new first sync in the background. The rules:
--
-- * nothing below the budget: the node's @size_on_disk@ must pass it;
-- * never above what is durable: after a fold, the folded height;
-- * while the node is behind the index (after @-reindex@, or from an
--   older copy of its folder), @J - 1@, with @J@ the lowest height that
--   the node held at the last prune, which is the bottom of the journal.
--   The journal holds the fold of @J@, and to undo it the indexer needs
--   block @J@ again: @pruneblockchain(J)@ would delete a file whose last
--   block is @J@. Without a prune during the wait, the node keeps every
--   block that it downloads again, up to the folded height;
-- * never above the node's height: both programs refuse it;
-- * never above the hold, the height that a new first sync in the
--   background has folded;
-- * nothing when the blocks to that height are gone already;
-- * nothing on a node that keeps its blocks.
--
-- Two refusals of both programs mean "not yet", not a failure
-- ('notYet'): "Blockchain is too short for pruning." (a chain below the
-- network's first height of pruning: 100,000 on mainnet, 1000 on testnet4
-- and regtest) and "Blockchain is shorter than the attempted prune
-- height." (the node's height fell, by a reorganisation, between the
-- read of its height and the call).
--
-- After the call, the indexer reads the node's lowest height back: it
-- is the next @J@. Bitcoin Core answers the call with that height,
-- Bitcoin Cash Node with the height asked; @getblockchaininfo@ gives it on
-- both. 'checkPruned' refuses a node that holds less than it was asked
-- to keep: another program prunes it, and the index may need what it
-- lost.
--
-- Pure: "Haskoin.Indexer.Wallet.Node.Calls" makes the calls.
module Haskoin.Indexer.Wallet.Node.Prune
  ( Reach (..),
    pruneTarget,
    notYet,
    PruneFailure (..),
    checkPruned,
    describePruneFailure,
  )
where

import Data.Text (Text)
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), Pruning (..))

-- | Where the index stands against the node, for 'pruneTarget'.
data Reach
  = -- | it follows the node, and has folded and made durable the blocks
    -- up to this height
    Folded !BlockHeight
  | -- | the node is behind it, and held its blocks from this height at
    -- the last prune ('checkPruned'): the bottom of the journal
    Behind !BlockHeight
  deriving (Eq, Show)

-- | The height to ask @pruneblockchain@ for, or 'Nothing': see the head
-- of the module. The arguments: the budget in bytes, the height that a
-- new first sync in the background has folded, if one holds the node,
-- where the index stands, and the node's blocks.
pruneTarget :: Word64 -> Maybe BlockHeight -> Reach -> NodeBlocks -> Maybe BlockHeight
pruneTarget budget hold reach node = case node.pruning of
  ByHand lowest | node.size > budget -> do
    durable <- case reach of
      Folded height -> Just height
      -- Before any prune, J is 0, and nothing is below it
      Behind bottom -> if bottom == 0 then Nothing else Just (bottom - 1)
    let target = minimum (durable : node.height : maybe [] pure hold)
    if target >= lowest then Just target else Nothing
  _ -> Nothing

-- | Whether a refusal of @pruneblockchain@, by its code and its message,
-- means "not yet": see the head of the module. The same on both
-- programs. Other refusals of the same codes are failures: a node that
-- does not prune (−1), a height that the indexer should never ask (−8).
notYet :: Int -> Text -> Bool
notYet code message =
  (code, message)
    `elem` [ (-1, "Blockchain is too short for pruning."),
             (-8, "Blockchain is shorter than the attempted prune height.")
           ]

-- | What went wrong in a prune, once the call was made.
data PruneFailure
  = -- | after a call to this height, the node holds its blocks from the
    -- second height only, above the next one
    PrunedPast !BlockHeight !BlockHeight
  | -- | after the call, the node no longer prunes by hand
    NotByHand !Pruning
  deriving (Eq, Show)

-- | The lowest height that a node holds after @pruneblockchain@ to a
-- height, from its blocks read after the call: the next @J@. The node
-- keeps every block above the height asked, so its lowest height is at
-- most the next one.
checkPruned :: BlockHeight -> NodeBlocks -> Either PruneFailure BlockHeight
checkPruned asked node = case node.pruning of
  ByHand lowest
    | lowest <= asked + 1 -> Right lowest
    | otherwise -> Left (PrunedPast asked lowest)
  other -> Left (NotByHand other)

-- | The sentence of a failure. A proposal.
describePruneFailure :: PruneFailure -> String
describePruneFailure = \case
  PrunedPast asked lowest ->
    "The indexer asked the node to delete its blocks up to height " <> show asked <> ", and the node has deleted them up to height " <> show (lowest - 1) <> ": another program deletes its blocks, which wallet mode may still need."
  NotByHand KeepsAll ->
    "The node no longer prunes its blocks: it was started again with another setting."
  NotByHand _ ->
    "The node now deletes its old blocks by itself (prune=550 or more): it was started again with another setting, and deletes blocks that the indexer has not read yet."
