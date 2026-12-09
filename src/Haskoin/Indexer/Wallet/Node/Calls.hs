{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Node.Calls
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The calls with which wallet mode drives a node that it prunes: the
-- facts of its blocks, whether its chain is validated from its first
-- block, @pruneblockchain@ and @setnetworkactive@. The
-- rules are pure, apart: "Haskoin.Indexer.Wallet.Node.Kind",
-- "Haskoin.Indexer.Wallet.Node.Prune" and
-- "Haskoin.Indexer.Wallet.Node.Ceiling".
--
-- Each call goes through the RPC of "Haskoin.Indexer.Node.Rpc", the same
-- on both programs.
module Haskoin.Indexer.Wallet.Node.Calls
  ( -- * The node's blocks
    nodeBlocks,
    chainValidation,

    -- * Pruning
    PruneAnswer (..),
    pruneDue,
    pruneTo,

    -- * The network
    linkFacts,
    setNetworkActive,
    turnOff,
    turnOn,
    turnOnIfOff,
  )
where

import Data.Aeson (Value (..), toJSON)
import Data.Text (Text)
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcFailure (..), call)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..), Reads)
import Haskoin.Indexer.Wallet.Mode.Folder (ModeWriter, changeMode, currentMode)
import Haskoin.Indexer.Wallet.Node.Ceiling (LinkFacts (..), countedHeights, isOffline, markOffline)
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks, Validation, blocksOf, validationOf)
import Haskoin.Indexer.Wallet.Node.Prune (PruneFailure, Reach, checkPruned, notYet, pruneTarget)

-- | The facts of the node's blocks, as it gives them now.
nodeBlocks :: Rpc -> IO (Either RpcFailure NodeBlocks)
nodeBlocks rpc = (>>= either (Left . Unreadable) Right . blocksOf) <$> call rpc "getblockchaininfo" []

-- | Whether the node's chain is validated from its first block, or the
-- node was loaded from a snapshot that it still validates
-- ('Haskoin.Indexer.Wallet.Node.Kind.validationOf').
chainValidation :: Rpc -> IO (Either RpcFailure Validation)
chainValidation rpc = validationOf <$> call rpc "getchainstates" []

-- | What came of a prune.
data PruneAnswer
  = -- | the node holds its blocks from this height: the bottom of the
    -- journal, the next @J@
    Pruned !BlockHeight
  | -- | the node refused, for a reason that means "not yet"
    -- ('Haskoin.Indexer.Wallet.Node.Prune.notYet'), in its words
    NotYet !Text
  | -- | the RPC failed, or the node refused for another reason
    CallFailed !RpcFailure
  | -- | the node did, and holds less than it was asked to keep
    Failed !PruneFailure
  deriving (Eq, Show)

-- | Prunes the node when the rule says so
-- ('Haskoin.Indexer.Wallet.Node.Prune.pruneTarget'), given the budget,
-- the hold of a new first sync, and where the index stands: 'Nothing'
-- when it does not.
pruneDue :: Rpc -> Word64 -> Maybe BlockHeight -> Reach -> IO (Maybe PruneAnswer)
pruneDue rpc budget hold reach =
  nodeBlocks rpc >>= \case
    Left failure -> pure (Just (CallFailed failure))
    Right node -> traverse (pruneTo rpc) (pruneTarget budget hold reach node)

-- | Asks the node to delete its blocks up to a height, and reads back the
-- lowest height that it holds then.
pruneTo :: Rpc -> BlockHeight -> IO PruneAnswer
pruneTo rpc height =
  call rpc "pruneblockchain" [toJSON height] >>= \case
    Left (NodeError code message) | notYet code message -> pure (NotYet message)
    Left failure -> pure (CallFailed failure)
    Right _ -> either CallFailed (either Failed Pruned . checkPruned height) <$> nodeBlocks rpc

-- | The facts of the ceiling, given the reader's count of the bytes that
-- it has read between two heights, both included, the height of the
-- last block that it has read, whether the node is behind, and the
-- node's blocks. The count is the reader's: by the size of each block
-- that it has read, with its spent outputs.
linkFacts :: (BlockHeight -> BlockHeight -> IO Word64) -> BlockHeight -> Bool -> NodeBlocks -> IO LinkFacts
linkFacts readBetween readHeight behind node = do
  readHeld <- maybe (pure 0) (uncurry readBetween) (countedHeights readHeight node)
  pure LinkFacts {node, readHeld, readHeight, behind}

-- | Turns the node's network on or off.
setNetworkActive :: Rpc -> Bool -> IO (Either RpcFailure ())
setNetworkActive rpc on = fmap (const ()) <$> call rpc "setnetworkactive" [Bool on]

-- | Turns a node's network off, once the mode file says so: a start
-- after a crash turns it on again ('turnOnIfOff').
turnOff :: ModeWriter -> Reads -> Rpc -> IO (Either RpcFailure ())
turnOff writer node rpc = do
  _ <- changeMode writer (const (pure True)) (withOffline node True)
  setNetworkActive rpc False

-- | Turns a node's network on, then clears the mode file's flag.
turnOn :: ModeWriter -> Reads -> Rpc -> IO (Either RpcFailure ())
turnOn writer node rpc =
  setNetworkActive rpc True >>= \case
    Right () -> Right () <$ changeMode writer (const (pure True)) (withOffline node False)
    Left failure -> pure (Left failure)

-- | At a start and at a clean stop: turns a node's network on when the
-- mode file says that the indexer turned it off. Whether it did.
turnOnIfOff :: ModeWriter -> Reads -> Rpc -> IO (Either RpcFailure Bool)
turnOnIfOff writer node rpc = do
  mode <- currentMode writer
  if isOffline node mode.offline then (True <$) <$> turnOn writer node rpc else pure (Right False)

-- | The change of the mode file that sets the flag of a node.
withOffline :: Reads -> Bool -> ModeFile -> ModeFile
withOffline node off mode = mode {offline = markOffline node off mode.offline}
