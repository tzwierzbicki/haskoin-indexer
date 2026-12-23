{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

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
-- == A node loaded from a snapshot
--
-- Bitcoin Core can start from a snapshot of the set of unspent outputs
-- (@loadtxoutset@): it is at the tip soon, and validates the chain below
-- the snapshot in the background, in a second chainstate, which
-- downloads those blocks again. Until that ends, the node does not hold
-- the blocks below the snapshot, its @pruneheight@ is the height above
-- the snapshot although it deleted nothing, @pruneblockchain@ deletes
-- nothing below the snapshot, and ZeroMQ says nothing of the blocks of
-- the background. A first sync would take the missing blocks for pruned
-- ones, and a later start would prune nothing. 'validationOf' reads the
-- answer of @getchainstates@: a node with more than one chainstate, or
-- one that is not validated, is refused ('InBackground') until it has
-- validated its whole chain, which @getchainstates@ then shows as one
-- validated chainstate. Bitcoin Cash Node has neither the call nor the
-- snapshots: its answer \"Method not found\" means a chain validated from
-- its first block. The node that the indexer runs never loads a
-- snapshot, so the program asks only a node of the user's.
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

    -- * What a new first sync costs
    SyncNode (..),
    programAdvice,
    newSyncAdvice,

    -- * A node loaded from a snapshot
    Validation (..),
    validationOf,
  )
where

import Data.Bytewise.Json (Parser, Value, parseEither, withObject, (.:))
import Data.Char (toUpper)
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Node.Rpc (RpcFailure (..))
import Haskoin.Indexer.Options (newSyncOption)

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
  | -- | the node was loaded from a snapshot, and still validates the
    -- chain below it ('validationOf')
    InBackground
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

-- | The node of an index, as far as the cost of a new first sync depends
-- on it.
data SyncNode
  = -- | the node that the indexer runs, which deletes its blocks
    OwnNode
  | -- | a node of the user's that keeps its blocks
    UsersKeptNode
  | -- | a node of the user's with @prune=1@, which the indexer prunes
    UsersPrunedNode
  deriving (Eq, Show)

-- | The words of the program that tell the user how to start a new
-- first sync: its option, which starts one in the folder of the index
-- ("Haskoin.Indexer.Wallet.NewSync"). Every sentence that names the
-- remedy takes these words from its caller, so that a program that
-- embeds the indexer, whose user cannot type the option, gives its own
-- ('newSyncAdvice').
programAdvice :: String
programAdvice = "start the indexer again with " <> newSyncOption

-- | What the user does when the index needs a new first sync, at the
-- end of the sentences that say so: the words that start one, as the
-- caller gives them ('programAdvice' for the program), and what it
-- costs on the node of the index. A sentence that does not know the
-- node ('Nothing'), such as the refusal of an address, says the cost on
-- each kind, so that the user needs no other place to decide.
newSyncAdvice :: String -> Maybe SyncNode -> String
newSyncAdvice start = \case
  Just node -> start <> ": " <> cost node
  Nothing -> start <> ". " <> capitalised (on OwnNode) <> "; " <> on UsersKeptNode <> "; " <> on UsersPrunedNode
  where
    cost = \case
      OwnNode -> "the node of the indexer downloads the whole chain again"
      UsersKeptNode -> "the index reads the whole chain again from your node"
      UsersPrunedNode -> "then start your node again with -reindex, which downloads the whole chain again, and the index waits for it"
    on = \case
      OwnNode -> "on the node that the indexer runs, " <> cost OwnNode
      UsersKeptNode -> "on a node of yours that keeps its blocks, " <> cost UsersKeptNode
      UsersPrunedNode -> "on a node of yours with prune=1, start that node again with -reindex, which downloads the whole chain again, and the index waits for it"
    capitalised = \case
      c : rest -> toUpper c : rest
      [] -> []

-- | The sentence of a refusal, given the words that start a new first
-- sync ('newSyncAdvice').
describeKindRefusal :: String -> KindRefusal -> String
describeKindRefusal advice = \case
  PrunesByItself ->
    "The node deletes its old blocks by itself (prune=550 or more): wallet mode needs prune=1, or no pruning. A node that prunes by itself deletes blocks that the indexer has not read yet."
  NoRest ->
    "The node does not answer REST, through which wallet mode reads the blocks: set rest=1 in its bitcoin.conf, and start it again."
  FirstBlocksGone lowest ->
    "The node has deleted its blocks below height " <> show lowest <> ", and the first sync of wallet mode reads every block: start the node with -reindex, which downloads them again, or give another node."
  UnreadBlocksGone lowest folded ->
    "The node has deleted its blocks below height " <> show lowest <> ", but the index has read the blocks up to height " <> show folded <> " only: the blocks between are lost to it. The index needs a new first sync: " <> newSyncAdvice advice Nothing <> "."
  InBackground ->
    "The node started from a snapshot of the unspent outputs (loadtxoutset), and still validates the chain below the snapshot in the background: it does not hold those blocks yet, which wallet mode reads. Start the indexer again when the node has validated its whole chain (getchainstates then gives one chainstate, validated), or give another node."

-- | Whether a node's chain is validated from its first block: see the
-- head of the module.
data Validation
  = -- | one chainstate, validated
    Validated
  | -- | a node loaded from a snapshot, before the end of its validation
    -- in the background
    NotValidated
  deriving (Eq, Show)

-- | What a node's answer to @getchainstates@ says of its chain: an
-- answer \"Method not found\", the one of Bitcoin Cash Node, is a chain
-- validated from its first block, and any other failure stays one.
validationOf :: Either RpcFailure Value -> Either RpcFailure Validation
validationOf = \case
  Left (NodeError (-32601) _) -> Right Validated
  Left failure -> Left failure
  Right answer -> either (Left . Unreadable) Right (parseEither states answer)
  where
    states = withObject "getchainstates" $ \info -> do
      chainstates <- info .: "chainstates"
      validated <- mapM (withObject "chainstate" (.: "validated")) chainstates
      pure (if validated == [True] then Validated else NotValidated)
