{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Build.Tip
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The chain that a first build works on, from its first step to its
-- last.
--
-- == The problem
--
-- A first build takes minutes, and the node gets a new block every ten
-- minutes. Each run of the indexer maps the node's files again, and the
-- best chain of the new map is not the one of the map before. A step
-- that took the best chain of the moment would join the files of step
-- 2, which describe one chain, with the blocks of another. And a run
-- that gave step 2 the new chain would have it delete its files, since
-- their marker names another tip, and scan 900 GB again: a build that
-- stops and starts would never end.
--
-- == The design
--
-- The marker of step 2 names the tip of the chain that it scanned
-- ("Haskoin.Indexer.Build.ScanFiles"). That tip is the tip of the whole
-- build. The steps after step 2 take the chain that ends there, with
-- 'markedChain', from the newest map: the blocks above the tip are in
-- the map and are not read. A new run of the build takes its chain with
-- 'buildChain', which gives the chain of the marker as long as there is
-- one, so step 2 finds its own marker and does nothing. The blocks that
-- came since are for the indexer to follow when the build is complete.
--
-- A hash names a block with all the blocks before it, so the chain of
-- the marker is the same in every map that holds its tip. A map that
-- does not hold it is the map of other files: a node that was
-- reindexed, or another node. 'markedChain' then gives the error of
-- 'Haskoin.Indexer.Node.ChainMap.chainTo', and the build starts again
-- from step 2.
--
-- The tip of the marker can have left the main chain of the node since
-- step 2. The build goes on for it all the same: its files describe a
-- chain that was the main chain, and a caller that builds for the
-- settled blocks only never sees the case. Whoever follows the chain
-- after the build handles it as any reorganisation.
module Haskoin.Indexer.Build.Tip
  ( markedChain,
    buildChain,
  )
where

import Haskoin.Indexer.Build.ScanFiles (Marker (..))
import Haskoin.Indexer.Node.ChainMap (BlockTree, ChainMap, MapError, Pairing, bestChain, chainTo)

-- | The chain that the files of a complete step 2 describe, in a map of
-- the node's files as they are now: the chain that ends with the tip of
-- the marker, whatever the best chain of the map is.
markedChain :: Marker -> BlockTree -> Pairing -> Either MapError ChainMap
markedChain marker = chainTo marker.tipHash

-- | The chain that a run of the first build takes: the chain of the
-- marker of step 2 when there is a marker and its tip is in the map,
-- and the best chain of the map when not, for a build that starts.
--
-- A caller that knows the best block of the node, or that builds for
-- the settled blocks only, uses 'markedChain' and chooses the chain of
-- a build that starts itself.
buildChain :: Maybe Marker -> BlockTree -> Pairing -> ChainMap
buildChain marker tree pairing = case marker of
  Just found | Right chain <- markedChain found tree pairing -> chain
  _ -> bestChain tree pairing
