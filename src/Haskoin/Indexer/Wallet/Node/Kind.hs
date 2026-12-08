{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Node.Kind
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What wallet mode does with a node, by the node's own setting.
--
-- == The problem
--
-- Wallet mode reads every block once, through REST, and needs no block
-- that it has read below its journal. On the node that the indexer runs,
-- it deletes them. A node of the user's is the user's: the indexer never
-- starts, stops or configures it, so the node's own setting decides, as
-- the node gives it in @getblockchaininfo@ at each start.
--
-- == The design
--
-- 'blocksOf' reads the facts of the node's blocks, a t'NodeBlocks', and
-- 'kindOf' decides, with no other input than these facts, whether REST
-- answers and how far the index has read:
--
-- * a node that keeps its blocks ('KeepsBlocks'): never pruned, with no
--   word about pruning;
-- * a node pruned by hand, @prune=1@ ('PrunesByHand'): the indexer prunes
--   it behind its folds ("Haskoin.Indexer.Wallet.Node.Prune"). On a node
--   of the user's, the first start asks first; a node set to @prune=1@
--   between two starts is pruned from the next one with no question,
--   and each start says so in the log
--   ('Haskoin.Indexer.Wallet.Follow.Course.pruneNotice');
-- * a node that prunes by itself, @prune=550@ or more: refused. Its target
--   deletes the oldest blocks whatever the indexer has read, so a first
--   sync that falls behind the node loses blocks that it never read.
--
-- Refused as well: a node whose REST does not answer, the indexer's only
-- way to read a block; for a first sync, a node that has deleted any
-- block; later, a node that has deleted a block that the index has not
-- folded.
--
-- Pure: the caller asks the node and its REST.
module Haskoin.Indexer.Wallet.Node.Kind
  ( -- * The node's blocks
    NodeBlocks (..),
    Pruning (..),
    blocksOf,

    -- * The kind of a node
    NodeKind (..),
    KindRefusal (..),
    kindOf,
    describeKindRefusal,
  )
where

import Data.Aeson (Value, withObject, (.:))
import Data.Aeson.Types (Parser, parseEither)
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHeight)

-- | What a node says of its blocks in @getblockchaininfo@, the same
-- fields on Bitcoin Core and Bitcoin Cash Node.
data NodeBlocks = NodeBlocks
  { -- | the height of its best block (@blocks@)
    height :: !BlockHeight,
    -- | the bytes of its block and undo files (@size_on_disk@)
    size :: !Word64,
    pruning :: !Pruning
  }
  deriving (Eq, Show)

-- | How a node deletes its blocks (@pruned@, @automatic_pruning@,
-- @pruneheight@).
data Pruning
  = -- | it keeps them all
    KeepsAll
  | -- | only on @pruneblockchain@ (@prune=1@); the lowest height whose
    -- block it still holds, which is 0 before any deletion
    ByHand !BlockHeight
  | -- | by itself, past a target (@prune=550@ or more); the lowest height
    -- whose block it still holds
    Automatic !BlockHeight
  deriving (Eq, Show)

-- | The facts of a node's blocks, from its answer to
-- @getblockchaininfo@, or what is missing.
blocksOf :: Value -> Either String NodeBlocks
blocksOf = parseEither . withObject "getblockchaininfo" $ \info -> do
  height <- info .: "blocks"
  size <- info .: "size_on_disk"
  pruned <- info .: "pruned"
  pruning <-
    if not pruned
      then pure KeepsAll
      else do
        automatic <- info .: "automatic_pruning"
        lowest <- info .: "pruneheight" :: Parser BlockHeight
        pure (if automatic then Automatic lowest else ByHand lowest)
  pure NodeBlocks {height, size, pruning}

-- | What wallet mode does with a node.
data NodeKind
  = -- | it reads the node, and never prunes it
    KeepsBlocks
  | -- | it prunes the node behind its folds
    PrunesByHand
  deriving (Eq, Show)

-- | Why wallet mode refuses a node.
data KindRefusal
  = -- | the node deletes blocks by itself
    PrunesByItself
  | -- | the REST of the node does not answer
    NoRest
  | -- | for a first sync: the node has deleted its blocks below this
    -- height
    FirstBlocksGone !BlockHeight
  | -- | the node has deleted its blocks below the first height, and the
    -- index has folded those up to the second only
    UnreadBlocksGone !BlockHeight !BlockHeight
  deriving (Eq, Show)

-- | What wallet mode does with a node: see the head of the module. The
-- first argument is the height that the index has folded, or 'Nothing'
-- before its first sync; the second, whether the node's REST answers.
--
-- A node that keeps its blocks needs every block above the folded height
-- too, which it has. A pruned node must hold the block above the folded
-- height: its lowest height may be that block, or any below.
kindOf :: Maybe BlockHeight -> Bool -> NodeBlocks -> Either KindRefusal NodeKind
kindOf folded rest node = case node.pruning of
  Automatic _ -> Left PrunesByItself
  _ | not rest -> Left NoRest
  KeepsAll -> Right KeepsBlocks
  ByHand lowest -> case folded of
    Nothing
      | lowest > 0 -> Left (FirstBlocksGone lowest)
    Just height
      | lowest > height + 1 -> Left (UnreadBlocksGone lowest height)
    _ -> Right PrunesByHand

-- | The sentence of a refusal. A proposal.
describeKindRefusal :: KindRefusal -> String
describeKindRefusal = \case
  PrunesByItself ->
    "The node deletes its old blocks by itself (prune=550 or more): wallet mode needs prune=1, or no pruning. A node that prunes by itself deletes blocks that the indexer has not read yet."
  NoRest ->
    "The node does not answer REST, through which wallet mode reads the blocks: set rest=1 in its bitcoin.conf, and start it again."
  FirstBlocksGone lowest ->
    "The node has deleted its blocks below height " <> show lowest <> ", and the first sync of wallet mode reads every block: start the node with -reindex, which downloads them again, or give another node."
  UnreadBlocksGone lowest folded ->
    "The node has deleted its blocks below height " <> show lowest <> ", but the index has read the blocks up to height " <> show folded <> " only: the blocks between are lost to it, and the index needs a new first sync."
