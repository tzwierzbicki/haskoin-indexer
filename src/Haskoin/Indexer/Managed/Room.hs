{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Room
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The room on the drive that a node of the indexer and its index need,
-- asked before the node downloads anything.
--
-- == The problem
--
-- A node of mainnet downloads 900 GB over hours or days. On a drive that
-- is too small, it stops when the drive is full, and the user has
-- waited for nothing. The first build then needs room of its own.
--
-- == The design
--
-- 'needOf' gives, for a network, the room that its node and the first
-- build of its index took on the dates given, as measured. The chain
-- only grows, so they are the least that a later start needs: a drive
-- with less is refused for certain, and a drive with a little more may
-- still fill up. 'shortOf' compares them with the room of the drives of
-- the two folders, which may be one drive. The indexer asks only before
-- the first start of its node: later, the node holds part of the chain
-- already.
module Haskoin.Indexer.Managed.Room
  ( Need (..),
    needOf,
    Drives (..),
    shortOf,
  )
where

import Data.Word (Word64)
import Haskoin.Indexer.Networks (Need (..), NetworkFacts (..), OwnNode (..), factsOf)
import Haskoin.Network.Data (Network (..))

-- | The room that a network took, as measured: see the head of the
-- module, and the measures in "Haskoin.Indexer.Networks". A network
-- whose node the indexer does not run needs none here: the indexer
-- never starts such a node.
needOf :: Network -> Need
needOf network = maybe Need {node = 0, build = 0} (.room) (factsOf network).ownNode

-- | The room that is free for the two folders, in bytes.
data Drives = Drives
  { -- | on the drive of the data folder of the node
    node :: !Word64,
    -- | on the drive of the folder of the index
    index :: !Word64,
    -- | whether the two are one drive
    same :: !Bool
  }
  deriving (Eq, Show)

-- | The sentence that refuses a first start for lack of room, given the
-- two folders, or 'Nothing' when the drives have the room of 'needOf'.
shortOf :: Network -> FilePath -> FilePath -> Drives -> Maybe String
shortOf network nodeFolder indexFolder drives
  | drives.same, gb drives.node < need.node + need.build =
      Just ("The drive of " <> nodeFolder <> " has " <> show (gb drives.node) <> " GB free. The node of " <> network.name <> " needs " <> show need.node <> " GB there or more, and the first build of the index " <> show need.build <> " GB: " <> show (need.node + need.build) <> " GB in all. " <> advice)
  | gb drives.node < need.node =
      Just ("The drive of " <> nodeFolder <> " has " <> show (gb drives.node) <> " GB free, and the node of " <> network.name <> " needs " <> show need.node <> " GB there or more. " <> advice)
  | not drives.same, gb drives.index < need.build =
      Just ("The drive of " <> indexFolder <> " has " <> show (gb drives.index) <> " GB free, and the first build of the index needs " <> show need.build <> " GB there or more. " <> advice)
  | otherwise = Nothing
  where
    need = needOf network
    gb bytes = bytes `div` 1000000000
    advice = "Free some room, or give folders on other drives with --node-data and --dir."
