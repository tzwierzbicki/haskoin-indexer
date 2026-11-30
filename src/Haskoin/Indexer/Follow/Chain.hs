{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Follow.Chain
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The chain above the last settled block, from what the node's files
-- hold: which blocks the tip layer must have.
--
-- == The design
--
-- The blocks that the watch of the node's files keeps
-- ("Haskoin.Indexer.Follow.Watch") link to a settled block, the last one
-- or one below it, or to nothing that is known. Each linked block has a
-- height and the work of its chain, from the work of the settled block
-- that it links to.
--
-- The best block is the one that the node names, when it names one
-- (its message or its RPC, "Haskoin.Indexer.Follow.Node"). Without it,
-- the best block is the one with the most work among the blocks whose
-- every block above the settled chain has an undo record, as in the map
-- of the first build: the node writes an undo record when it connects a
-- block. Of two with the same work, the one that is first in the files.
--
-- The chain of the best block must leave the settled chain at its last
-- block. When it leaves it lower, the node reorganised deeper than the
-- tip layer: the settled files would lose blocks, which the indexer
-- never does (decision 5 of @architecture.md@), and the index must be
-- built again.
module Haskoin.Indexer.Follow.Chain
  ( Link (..),
    ChainProblem (..),
    describeChainProblem,
    chainAbove,
  )
where

import Data.List (sortOn)
import Control.Monad (join)
import Data.Map.Lazy qualified as Lazy
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Ord (Down (..))
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight, blockHashToHex)
import Haskoin.Block.Headers (headerWork)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), Blocks, blockAt, blockCount, heightOfHash)
import Haskoin.Indexer.Follow.Watch (Seen (..), Watch (..))
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Data.Text qualified as T
import Text.Printf (printf)

-- | A block of the chain above the last settled block.
data Link = Link
  { block :: !Seen,
    height :: !BlockHeight,
    -- | the work of the chain up to it, the block included
    work :: !Integer,
    -- | The places of the undo records whose checksum fits the block: one,
    -- or more when blocks of one file with one parent and one count of
    -- transactions share them. The first is the one that the map of the
    -- first build gives the block: such blocks take the records in the
    -- order in which both came, and a block left without one takes the
    -- last ("Haskoin.Indexer.Node.ChainMap"). So a fold writes the undo
    -- place that the first build writes, also when the records are the
    -- same bytes.
    undo :: ![Place]
  }
  deriving (Eq, Show)

-- | Why the node's files give no chain for the tip layer.
data ChainProblem
  = -- | The best chain leaves the settled chain at this height, below the
    -- last settled block: the index must be built again.
    DeepReorganisation !BlockHash !BlockHeight
  | -- | The node names a best block that its files do not hold yet, or
    -- that links to no block that they hold.
    UnknownBest !BlockHash
  | -- | The node names a best block whose chain has a block with no undo
    -- record yet, by its hash.
    NoUndoYet !BlockHash
  deriving (Eq, Show)

-- | A sentence that says why the node's files give no chain.
describeChainProblem :: ChainProblem -> String
describeChainProblem = \case
  DeepReorganisation best height ->
    printf "The best chain of the node, to block %s, leaves the settled blocks at height %d: the node reorganised deeper than the blocks that the index keeps in memory. Build the index again." (T.unpack (blockHashToHex best)) height
  UnknownBest best -> "The node's files do not hold the best block " <> T.unpack (blockHashToHex best) <> " yet."
  NoUndoYet hash -> "The node's files do not hold the undo data of block " <> T.unpack (blockHashToHex hash) <> " yet."

-- | Where a block of the watch is: its height, the work of its chain,
-- and the height of the settled block that its chain leaves the
-- settled chain at.
data Linked = Linked
  { height :: !BlockHeight,
    work :: !Integer,
    fork :: !BlockHeight
  }

-- | The blocks of the chain above the last settled block, from the lowest
-- to the best block: see the head of the module. The table of blocks
-- gives the settled chain, and the hash names the best block of the node
-- when it is known.
chainAbove :: Blocks -> Watch -> Maybe BlockHash -> Either ChainProblem [Link]
chainAbove blocks watch named = case named of
  Just best
    | Just height <- heightOfHash blocks best ->
        if height == top then Right [] else Left (DeepReorganisation best height)
    | otherwise -> case Map.lookup best watch.seen >>= \block -> (block,) <$> linkedOf block.hash of
        Nothing -> Left (UnknownBest best)
        Just (block, place)
          | place.fork /= top -> Left (DeepReorganisation best place.fork)
          | otherwise -> case filter (null . (.undo)) (pathTo block) of
              missing : _ -> Left (NoUndoYet missing.block.hash)
              [] -> Right (pathTo block)
  Nothing -> case sortOn rank candidates of
    [] -> Right []
    (block, place) : _
      | place.fork /= top -> Left (DeepReorganisation block.hash place.fork)
      | otherwise -> Right (pathTo block)
  where
    top = fromIntegral (blockCount blocks - 1)
    topWork = maybe 0 (\entry -> entry.work) (blockAt blocks top)
    -- Where each block of the watch links, computed once: the value of a
    -- block refers to the value of its parent, so the map is lazy in its
    -- values, and has every block of the watch as a key
    linked :: Map BlockHash (Maybe Linked)
    linked = Lazy.map linkOf watch.seen
    linkedOf hash = join (Map.lookup hash linked)
    linkOf block = case Map.lookup block.header.prev watch.seen of
      Just parent -> (\above -> Linked {height = above.height + 1, work = above.work + headerWork block.header, fork = above.fork}) <$> linkedOf parent.hash
      Nothing -> do
        height <- heightOfHash blocks block.header.prev
        entry <- blockAt blocks height
        pure Linked {height = height + 1, work = entry.work + headerWork block.header, fork = height}
    undoOf block = Map.findWithDefault [] block.hash inTurn
    -- The records of each block, the one of its turn first: see 'Link'
    inTurn =
      Map.fromList
        [ (member.hash, turned turn (Map.findWithDefault [] member.hash watch.undo))
        | family <- Map.elems families,
          (turn, member) <- zip [0 ..] (sortOn (\block -> block.place.offset) family)
        ]
    families = Map.fromListWith (<>) [((block.place.file, block.header.prev, block.txCount), [block]) | block <- Map.elems watch.seen]
    turned turn places = case drop turn places <> reverse places of
      chosen : _ -> chosen : filter (/= chosen) places
      [] -> []
    linkAt block = (\place -> Link {block, height = place.height, work = place.work, undo = undoOf block}) <$> linkedOf block.hash
    -- The blocks from the settled chain up to a linked block
    pathTo block = reverse (go block)
      where
        go b = case linkAt b of
          Nothing -> []
          Just link -> link : maybe [] go (Map.lookup b.header.prev watch.seen)
    -- Whether the node connected each block: it has an undo record, and
    -- so has each block of the watch below it
    connected block = Map.findWithDefault False block.hash connectedMap
    connectedMap = Lazy.map (\block -> Map.member block.hash watch.undo && maybe True connected (Map.lookup block.header.prev watch.seen)) watch.seen
    -- The blocks with more work than the last settled block whose chain
    -- the node connected
    candidates = [(block, place) | block <- Map.elems watch.seen, Just place <- [linkedOf block.hash], place.work > topWork, connected block]
    -- Most work first, then first in the files
    rank (block, place) = (Down place.work, block.place.file, block.place.offset)
