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
-- A node of mainnet downloads 900 GB over hours or days on Bitcoin, and
-- 250 GB on Bitcoin Cash. On a drive that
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
--
-- Wallet mode checks the same way, with the room of its pruned node and
-- of the wallet index ('walletShortOf'), measured or estimated in
-- "Haskoin.Indexer.Networks"; with a node that the user runs, the room of
-- the wallet index alone ('walletIndexShortOf').
module Haskoin.Indexer.Managed.Room
  ( Need (..),
    needOf,
    Drives (..),
    shortOf,
    walletShortOf,
    walletIndexShortOf,
  )
where

import Data.Word (Word64)
import Haskoin.Indexer.Networks (Need (..), NetworkFacts (..), OwnNode (..), WalletNode (..), factsOf)
import Haskoin.Network.Data (Network (..))

-- | The room that a network took, as measured: see the head of the
-- module, and the measures in "Haskoin.Indexer.Networks".
needOf :: Network -> Need
needOf network = (factsOf network).ownNode.room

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
shortOf network = shortFor "the first build of the index" network (needOf network)

-- | The sentence that refuses the first start of wallet mode with the
-- node that the indexer runs for lack of room, as 'shortOf' says it, with
-- the room of the pruned node and of the wallet index.
walletShortOf :: Network -> FilePath -> FilePath -> Drives -> Maybe String
walletShortOf network = shortFor "the wallet index" network (factsOf network).walletNode.room

-- | The sentence that refuses the first start of wallet mode with a node
-- that the user runs for lack of room, given the folder of the index and
-- the bytes free on its drive.
walletIndexShortOf :: Network -> FilePath -> Word64 -> Maybe String
walletIndexShortOf network indexFolder free
  | gb free < need = Just ("The drive of " <> indexFolder <> " has " <> show (gb free) <> " GB free, and the wallet index needs " <> show need <> " GB there or more. Free some room, or give a folder on another drive with --dir.")
  | otherwise = Nothing
  where
    need = (factsOf network).walletNode.room.build

-- | The sentence of 'shortOf', given what the folder of the index holds,
-- in a few words, and the room needed.
shortFor :: String -> Network -> Need -> FilePath -> FilePath -> Drives -> Maybe String
shortFor what network need nodeFolder indexFolder drives
  | drives.same, gb drives.node < need.node + need.build =
      Just ("The drive of " <> nodeFolder <> " has " <> show (gb drives.node) <> " GB free. The node of " <> network.name <> " needs " <> show need.node <> " GB there or more, and " <> what <> " " <> show need.build <> " GB: " <> show (need.node + need.build) <> " GB in all. " <> advice)
  | gb drives.node < need.node =
      Just ("The drive of " <> nodeFolder <> " has " <> show (gb drives.node) <> " GB free, and the node of " <> network.name <> " needs " <> show need.node <> " GB there or more. " <> advice)
  | not drives.same, gb drives.index < need.build =
      Just ("The drive of " <> indexFolder <> " has " <> show (gb drives.index) <> " GB free, and " <> what <> " needs " <> show need.build <> " GB there or more. " <> advice)
  | otherwise = Nothing
  where
    advice = "Free some room, or give folders on other drives with --node-data and --dir."

-- | Bytes in whole gigabytes, rounded down.
gb :: Word64 -> Word64
gb bytes = bytes `div` 1000000000
