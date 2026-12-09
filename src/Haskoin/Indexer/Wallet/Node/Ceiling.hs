{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Node.Ceiling
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- When wallet mode turns the network of a node that it prunes off, and
-- on again.
--
-- == The problem
--
-- A node with @prune=1@ deletes a block only when the indexer asks, and
-- the indexer asks only below what it has read. If the indexer reads more
-- slowly than the node downloads, the blocks that it has not read pile
-- up on the drive without end. The indexer cannot slow the node's
-- download, but it can cut it: @setnetworkactive false@ drops every
-- peer, on both programs, and the node then only checks the blocks that
-- it has.
--
-- == The design
--
-- The ceiling is on the bytes that the node holds and the indexer has
-- not read: the node's @size_on_disk@, less the bytes of the blocks that
-- the indexer has read and the node still holds. Not on the node's whole
-- size: the node keeps its 288 newest blocks whatever the indexer reads,
-- and 288 full blocks of Bitcoin Cash pass 8 GB. The caller counts the
-- bytes read by height, from the node's lowest height to the lower of its
-- tip and the indexer's read height ('countedHeights'): a node that
-- downloads again blocks that the index has folded holds no unread byte
-- below the folded height.
--
-- 'linkStep' decides, from numbers that the caller gives:
--
-- * off, when the unread bytes pass the ceiling, the node is not behind
--   the index, and the node has connected a block since the network came
--   back on. Turning off drops the blocks in flight, and the node keeps
--   those that it downloaded above the first that it lacks. Off again at
--   once, the node would never get that block, and the indexer would wait
--   for it for ever;
-- * on, once the indexer has read every block that the node has
--   connected. Not once the size falls below a mark: with blocks kept
--   above a gap, it may never fall;
-- * never while the node is behind: the indexer reads nothing then, so
--   its lag is not what grows ("Haskoin.Indexer.Wallet.Node.Prune"
--   bounds the node then);
-- * only on a node that prunes by hand: on a node that keeps its blocks,
--   the blocks not read yet take no room that the node would not take
--   anyway, and a node that prunes by itself is refused at the start
--   ("Haskoin.Indexer.Wallet.Node.Kind"), so its network is not the
--   indexer's to cut.
--
-- The indexer writes in the mode file that it turned the network off
-- before it does, and clears it after it turns it on again, so that a
-- start after a crash turns on the network of a node of the user's
-- ("Haskoin.Indexer.Wallet.Node.Calls").
--
-- A start turns on only a network that the indexer turned off: on a node
-- that prunes by hand ('onAgain'). A node that keeps its blocks, or
-- prunes them by itself, has restarted since the indexer turned its
-- network off: the indexer turns off only a node with @prune=1@, and a
-- node reads that setting only when it starts. A node starts with its
-- network on, whatever @setnetworkactive@ said before, so its network is
-- on, unless its owner turned it off. The start clears the flag, and
-- does not call the node. The flag may also be of another node, one
-- that the folder of the index followed before.
--
-- Pure.
module Haskoin.Indexer.Wallet.Node.Ceiling
  ( Link (..),
    LinkFacts (..),
    LinkStep (..),
    linkStep,
    countedHeights,
    unreadBytes,

    -- * The flag of the mode file
    isOffline,
    markOffline,
    OnAgain (..),
    onAgain,
  )
where

import Data.Word (Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Wallet.Mode.File (Offline (..), Reads (..))
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), Pruning (..))

-- | The node's network, as the indexer last set it.
data Link
  = -- | on; since the node's height when the indexer turned it on again,
    -- or 'Nothing' when the indexer never turned it off in this run
    On !(Maybe BlockHeight)
  | -- | off, by the indexer
    Off
  deriving (Eq, Show)

-- | What 'linkStep' decides from.
data LinkFacts = LinkFacts
  { -- | the node's blocks, read now
    node :: !NodeBlocks,
    -- | the bytes of the blocks of 'countedHeights' that the indexer has
    -- read, with their spent outputs
    readHeld :: !Word64,
    -- | the height of the last block that the indexer has read
    readHeight :: !BlockHeight,
    -- | whether the node is behind the index
    behind :: !Bool
  }
  deriving (Eq, Show)

-- | What to do with the node's network.
data LinkStep = TurnOff | TurnOn | Leave
  deriving (Eq, Show)

-- | What to do with the network of a node, given the ceiling in bytes:
-- see the head of the module.
linkStep :: Word64 -> Link -> LinkFacts -> LinkStep
linkStep limit link facts = case (facts.node.pruning, link) of
  (ByHand _, Off)
    | facts.readHeight >= facts.node.height -> TurnOn
  (ByHand _, On since)
    | not facts.behind,
      unreadBytes facts > limit,
      maybe True (< facts.node.height) since ->
        TurnOff
  _ -> Leave

-- | The bytes that the node holds and the indexer has not read: never
-- below 0, since the count of the bytes read is not exact (a block file
-- is deleted only when all its blocks are below the prune height).
unreadBytes :: LinkFacts -> Word64
unreadBytes facts = facts.node.size - min facts.node.size facts.readHeld

-- | The heights whose read bytes the caller counts, the first and the
-- last, given the height of the last block that the indexer has read:
-- from the node's lowest height to the lower of its height and that one.
-- 'Nothing' when there is none, and on a node that does not prune by hand,
-- where the ceiling does not act.
countedHeights :: BlockHeight -> NodeBlocks -> Maybe (BlockHeight, BlockHeight)
countedHeights readHeight node = case node.pruning of
  ByHand lowest | lowest <= top -> Just (lowest, top)
  _ -> Nothing
  where
    top = min readHeight node.height

-- | Whether the mode file says that the indexer turned the network of a
-- node off: the first node, or the second of a new first sync.
isOffline :: Reads -> Offline -> Bool
isOffline node offline = case node of
  FirstNode -> offline.first
  SecondNode -> offline.second

-- | The field of the mode file with the network of a node off, or on.
markOffline :: Reads -> Bool -> Offline -> Offline
markOffline node off offline = case node of
  FirstNode -> Offline {first = off, second = offline.second}
  SecondNode -> Offline {first = offline.first, second = off}

-- | What a start does with the flag of a node whose network the indexer
-- turned off.
data OnAgain
  = -- | turns the node's network on, then clears the flag
    TurnOnAgain
  | -- | clears the flag, and does not call the node
    ClearOnly
  deriving (Eq, Show)

-- | What a start does with the flag of a node whose network the indexer
-- turned off, given how the node deletes its blocks now: see the head of
-- the module.
onAgain :: Pruning -> OnAgain
onAgain = \case
  ByHand _ -> TurnOnAgain
  _ -> ClearOnly
