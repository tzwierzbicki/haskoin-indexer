{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.Statement
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The node's chain for one step of the follower of wallet mode, as the
-- node's RPC names it, and what REST may give along it.
--
-- == The problem
--
-- The follower asks the RPC for the node's best block, and reads the
-- blocks through REST, by height. An honest node answers both from one
-- chain state, except in the instant between two requests when its tip
-- moves. A node whose REST and RPC disagree (a broken node, or a proxy in
-- between: @--node-rpc@ may name another machine, over plain HTTP) could
-- name by height the blocks of another branch: the follower then undid
-- its blocks to the fork that REST gave, read that branch past the RPC's
-- best height, and folded it, for good.
--
-- == The design
--
-- One statement decides a step: the best block that the RPC names, and
-- its height. The follower undoes and connects blocks only along the
-- chain that ends at that block:
--
-- * the fork is found on the RPC's hashes (@getblockhash@), not on REST's;
-- * each block that REST gives must have the hash that the RPC names for
--   its height, before it is connected, and so before any fold;
-- * no height above the best block is read
--   ("Haskoin.Indexer.Wallet.Rest.Range" takes it as its top);
-- * each batch of RPC hashes asks the best height too, and holds only
--   while the RPC still names the best block there ('namedOf'): a chain
--   that holds that block at that height holds its ancestors below it.
--   A batch that does not, or that finds no block at a height at or
--   below the best one, is a node that moved, or one whose RPC
--   contradicts itself ('RpcNames'): the step ends, as after a
--   disagreement of REST below.
--
-- REST is trusted for bytes only: each block is checked against its hash
-- ("Haskoin.Indexer.Wallet.Rest.Block"). A block of another hash, or a
-- REST chain that ends or turns below the best block, is a
-- 'Disagreement', and so is an RPC whose hashes contradict its best
-- block. The first is read again at once, from a new statement: the
-- ordinary race of a tip that moves gives a new best block, and agrees.
-- The same disagreement under the same best block twice in a row
-- persists ('respond'): the follower says so (@\/health@ and the log),
-- stays where it is, and asks again after a pause. Without the pause, a
-- node whose RPC names another block at its best height than its best
-- block was asked again at once, about 100 times a second, with no word.
--
-- Rejected: a check of REST's hash at the best height only, before the
-- undo. A REST that names the best block right and another branch below
-- it passes that check, and its blocks would be connected, and folded,
-- before the end of the reading shows the lie.
module Haskoin.Indexer.Wallet.Follow.Statement
  ( -- * The hashes that the RPC names
    namedWindow,
    forkWindow,
    namedOf,
    forkIn,

    -- * Disagreements
    Disagreement (..),
    disagreementLine,
    describeDisagreement,
    Response (..),
    respond,
  )
where

import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Haskoin.Block.Common (BlockHash, blockHashToHex)
import Data.Text qualified as T

-- | The heights of a batch of RPC hashes for the blocks that a step
-- reads, from a height up, given the best height and the size of a
-- batch: at most that many, none above the best height.
namedWindow :: Int -> Int -> Int -> [Int]
namedWindow size best from = [from .. min best (from + size - 1)]

-- | The heights of a batch of RPC hashes for the fork, from a height
-- down, given the size of a batch: at most that many, none below 0.
forkWindow :: Int -> Int -> [Int]
forkWindow size from = [from, from - 1 .. max 0 (from - size + 1)]

-- | The hashes that a batch of the RPC names, by height, given the best
-- block of the step and its height, which the batch asks too: 'Nothing'
-- when the RPC no longer names that block there, as a node that moved.
namedOf :: BlockHash -> Int -> [(Int, BlockHash)] -> Maybe (IntMap BlockHash)
namedOf best height named
  | lookup height named == Just best = Just (IntMap.fromList named)
  | otherwise = Nothing

-- | The highest height of a batch at which the index and the RPC name the
-- same block, given the index's hash at each height of the batch, newest
-- first ('Nothing' where the index has no block), and the RPC's hashes.
forkIn :: [(Int, Maybe BlockHash)] -> IntMap BlockHash -> Maybe Int
forkIn ours named = case [height | (height, Just hash) <- ours, IntMap.lookup height named == Just hash] of
  height : _ -> Just height
  [] -> Nothing

-- | How the node departs from the chain that its RPC names for a step.
data Disagreement
  = -- | at this height, REST gives the first block, and the RPC names the
    -- second
    OtherBlock !Int !BlockHash !BlockHash
  | -- | REST's chain ends or turns below the best block: the reader's
    -- sentence ("Haskoin.Indexer.Wallet.Rest.Range")
    RestSays !String
  | -- | the RPC's @getblockhash@ names, at this height, this block, which
    -- is not the best block at the best height, or no block at a height
    -- at or below the best one
    RpcNames !Int !(Maybe BlockHash)
  deriving (Eq, Show)

-- | The sentence of a disagreement for the log and @\/health@: what
-- disagrees, then 'describeDisagreement'. A proposal.
disagreementLine :: BlockHash -> Int -> Disagreement -> String
disagreementLine best height disagreement = lead <> " " <> describeDisagreement best height disagreement
  where
    lead = case disagreement of
      RpcNames _ _ -> "The node's RPC contradicts itself."
      _ -> "The node's REST and its RPC disagree."

-- | A sentence that says a disagreement, given the best block that the
-- RPC names and its height. A proposal.
describeDisagreement :: BlockHash -> Int -> Disagreement -> String
describeDisagreement best height = \case
  OtherBlock at rest rpc -> "Its REST gives block " <> hex rest <> " at height " <> show at <> "; its RPC names block " <> hex rpc <> " there, on its chain to its best block " <> hex best <> " at height " <> show height <> "."
  RestSays why -> "Its REST: " <> why <> " Its RPC: the best block is " <> hex best <> " at height " <> show height <> "."
  RpcNames at named -> "It names block " <> hex best <> " as its best block, at height " <> show height <> ", and " <> maybe "no block" (("block " <>) . hex) named <> " at height " <> show at <> "."
  where
    hex = T.unpack . blockHashToHex

-- | What the follower does after a disagreement.
data Response
  = -- | it reads the node's best block again at once: the node may have
    -- moved between two requests
    ReadAgain
  | -- | the same best block disagreed the time before: it says so, and
    -- stays where it is
    Persists
  deriving (Eq, Show)

-- | What the follower does after a disagreement under a best block,
-- given the best block of the disagreement before, if the steps since
-- have not ended at the node's best block.
respond :: Maybe BlockHash -> BlockHash -> Response
respond before best
  | before == Just best = Persists
  | otherwise = ReadAgain
