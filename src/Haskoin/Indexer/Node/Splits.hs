{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Node.Splits
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Whether the block files of a node hold the chain of the network, by the
-- blocks where the chains split.
--
-- == The problem
--
-- Bitcoin and Bitcoin Cash were one chain up to block 478,558. Their
-- nodes write the same files, with the same magic bytes, and the same
-- first block: the readers would map the files of a node of Bitcoin Cash
-- as a chain of Bitcoin, and the indexer would serve its blocks as
-- blocks of Bitcoin. Bitcoin SV and eCash split from Bitcoin Cash in the
-- same way. The name of the node ("Haskoin.Indexer.Node.Version") tells
-- most of them apart, but a node may not answer, or be a program that
-- the indexer does not know, such as Bitcoin Unlimited.
--
-- == The design
--
-- The files say which chain they hold by the block at the height of a
-- split ('Haskoin.Indexer.Networks.proofs'): the chain of Bitcoin Cash
-- holds its block, and the chain of Bitcoin holds another one at height
-- 478,559. 'chainMismatch' compares the blocks of a chain with the proofs
-- of its network. The indexer checks the chain of its first build when it
-- has mapped the node's files, before it reads a block, and the chain of
-- its index and of the node's newer blocks at each start.
--
-- A chain that does not reach the height of a split proves nothing, and
-- is not refused: below the split, both chains are the same blocks, and
-- the indexer serves them right for both. Once the node passes the
-- height, the next start checks the block. The follower does not check
-- each new block: a node passes a split while it is followed only in its
-- first download, and the start has refused a node of another chain by
-- its name already, when it answers.
module Haskoin.Indexer.Node.Splits
  ( ChainMismatch (..),
    chainMismatch,
    describeMismatch,
  )
where

import Data.List (intercalate)
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, BlockHeight, blockHashToHex)
import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), Proof (..), Split (..), factsOf)
import Haskoin.Network.Data (Network (..))

-- | A proof of a network that a chain fails: the block of the chain at the
-- height of the split.
data ChainMismatch = ChainMismatch
  { network :: !Network,
    proof :: !Proof,
    found :: !BlockHash
  }
  deriving (Eq, Show)

-- | The first proof of the network that a chain fails, given the hash of
-- the block of the chain at a height, if the chain is that high.
chainMismatch :: Network -> (BlockHeight -> Maybe BlockHash) -> Maybe ChainMismatch
chainMismatch network hashAt = listToMaybe (mapMaybe failed (factsOf network).proofs)
  where
    failed proof = case proof of
      Holds split | Just found <- hashAt split.height, found /= split.block -> Just ChainMismatch {network, proof, found}
      Lacks split | Just found <- hashAt split.height, found == split.block -> Just ChainMismatch {network, proof, found}
      _ -> Nothing

-- | The sentence that refuses the block files of a folder, for the user.
describeMismatch :: FilePath -> ChainMismatch -> String
describeMismatch folder mismatch = case mismatch.proof of
  Lacks split ->
    "The block files in " <> folder <> " hold the chain of Bitcoin Cash: their block " <> grouped split.height <> " is " <> hex mismatch.found <> ", the first block of Bitcoin Cash after its split from " <> split.other <> ", and --net " <> mismatch.network.name <> " is " <> expected.chain <> ". " <> advice
  Holds split ->
    "The block files in " <> folder <> " do not hold the chain of " <> expected.chain <> ", which --net " <> mismatch.network.name <> " names: their block " <> grouped split.height <> " is " <> hex mismatch.found <> ", and the one of Bitcoin Cash is " <> hex split.block <> ", its first block after its split from " <> split.other <> ". " <> advice
  where
    expected = (factsOf mismatch.network).client
    advice = "Give the data folder of a node that runs " <> expected.name <> "."
    hex = T.unpack . blockHashToHex

-- | A height with a comma between each group of three digits, as the
-- messages write numbers: 478,559.
grouped :: BlockHeight -> String
grouped = intercalate "," . reverse . map reverse . groups . reverse . show
  where
    groups digits = case splitAt 3 digits of
      (group, []) -> [group]
      (group, rest) -> group : groups rest
