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
-- facts of its blocks, the chain that it follows, whether its chain is
-- validated from its first block, @pruneblockchain@ and
-- @setnetworkactive@. The rules are pure, apart:
-- "Haskoin.Indexer.Wallet.Node.Kind",
-- "Haskoin.Indexer.Wallet.Node.Network",
-- "Haskoin.Indexer.Wallet.Node.Prune" and
-- "Haskoin.Indexer.Wallet.Node.Ceiling".
--
-- Each call goes through the RPC of "Haskoin.Indexer.Node.Rpc", the same
-- on both programs. A call that changes the node, @pruneblockchain@ or
-- @setnetworkactive@, follows a look at the node's chain in the same
-- request as the facts that decide it ('pruneDue', 'turnOnIfOff'; and
-- "Haskoin.Indexer.Wallet.Follow.Chain" before 'turnOff' and 'turnOn'):
-- a node of another network is never changed, also one that replaced
-- the node of the start under a running program.
module Haskoin.Indexer.Wallet.Node.Calls
  ( -- * The node's blocks
    nodeBlocks,
    chainValidation,

    -- * The node's network
    nodeFacts,
    networkRefusal,

    -- * Pruning
    PruneAnswer (..),
    pruneDue,
    pruneTo,
    claimUsersNode,
    claimRefusalNow,
    othersClaim,
    nodeLogPath,

    -- * The network
    linkFacts,
    setNetworkActive,
    turnOff,
    turnOn,
    turnOnIfOff,
  )
where

import Data.Aeson (Value (..), toJSON)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Bifunctor (bimap, first)
import Data.Functor ((<&>))
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), RpcFailure (..), call, callMany, describeRpcAddress, describeRpcFailure, rpcAddress)
import Haskoin.Indexer.Options (cookiePath)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..), Reads)
import Haskoin.Indexer.Wallet.Mode.Folder (ModeWriter, changeMode, currentMode)
import Haskoin.Indexer.Wallet.Node.Ceiling (LinkFacts (..), OnAgain (..), countedHeights, isOffline, markOffline, onAgain)
import Haskoin.Indexer.Wallet.Node.Claim (ClaimHold, ClaimPlace (..), PruneRight (..), claimNode, claimedPlace, folderRefusal, holdClaim, othersFile, peekClaim)
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), Pruning (..), Validation, blocksOf, validationOf)
import Haskoin.Indexer.Wallet.Node.Network (NodeChain, chainRefusal, nodeChainOf)
import Haskoin.Indexer.Wallet.Node.Prune (PruneFailure, Reach, checkPruned, notYet, pruneTarget)
import Haskoin.Network.Data (Network)
import System.Directory (canonicalizePath)
import System.FilePath (takeDirectory)

-- | The facts of the node's blocks, as it gives them now.
nodeBlocks :: Rpc -> IO (Either RpcFailure NodeBlocks)
nodeBlocks rpc = (>>= either (Left . Unreadable) Right . blocksOf) <$> call rpc "getblockchaininfo" []

-- | The node's chain ("Haskoin.Indexer.Wallet.Node.Network") and the
-- facts of its blocks, in one request.
nodeFacts :: Rpc -> IO (Either RpcFailure (NodeChain, NodeBlocks))
nodeFacts rpc =
  callMany rpc [("getblockhash", [Number 0]), ("getblockchaininfo", [])] <&> \case
    Right [hashAnswer, infoAnswer] -> do
      hash <- hashAnswer
      info <- infoAnswer
      first Unreadable ((,) <$> nodeChainOf hash info <*> blocksOf info)
    Right _ -> Left (Unreadable "two answers were asked")
    Left failure -> Left failure

-- | The sentence that refuses the node when it is not a node of the
-- network, given its chain
-- ('Haskoin.Indexer.Wallet.Node.Network.chainRefusal').
networkRefusal :: Network -> Rpc -> NodeChain -> Maybe String
networkRefusal network rpc = chainRefusal network (describeRpcAddress (rpcAddress rpc))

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
  | -- | the node is not a node of the network, and was not asked: the
    -- sentence that refuses it
    OtherNetwork !String
  | -- | the node did, and holds less than it was asked to keep
    Failed !PruneFailure
  | -- | the node is the user's, and was not asked: the index cannot
    -- claim it ("Haskoin.Indexer.Wallet.Node.Claim"), with the sentence
    NotClaimed !String
  deriving (Eq, Show)

-- | Prunes a node of the network when the rule says so
-- ('Haskoin.Indexer.Wallet.Node.Prune.pruneTarget'), given the budget,
-- the hold of a new first sync, and where the index stands: 'Nothing'
-- when it does not.
pruneDue :: Network -> PruneRight -> Rpc -> Word64 -> Maybe BlockHeight -> Reach -> IO (Maybe PruneAnswer)
pruneDue network right rpc budget hold reach =
  nodeFacts rpc >>= \case
    Left failure -> pure (Just (CallFailed failure))
    Right (chain, node) -> case networkRefusal network rpc chain of
      Just why -> pure (Just (OtherNetwork why))
      Nothing -> traverse (pruneTo right rpc) (pruneTarget budget hold reach node)

-- | Asks the node to delete its blocks up to a height, and reads back the
-- lowest height that it holds then. A node of the user's is claimed again
-- first ("Haskoin.Indexer.Wallet.Node.Claim"): a claim that another index
-- took, or that cannot be written, leaves the node as it is.
pruneTo :: PruneRight -> Rpc -> BlockHeight -> IO PruneAnswer
pruneTo right rpc height =
  held >>= \case
    Left why -> pure (NotClaimed why)
    Right () ->
      call rpc "pruneblockchain" [toJSON height] >>= \case
        Left (NodeError code message) | notYet code message -> pure (NotYet message)
        Left failure -> pure (CallFailed failure)
        Right _ -> either CallFailed (either Failed Pruned . checkPruned height) <$> nodeBlocks rpc
  where
    held = case right of
      IndexersNode -> pure (Right ())
      UsersNode claim -> fmap (const ()) <$> claimNode (claimedPlace claim)
      NoPrune -> pure (Left "The node keeps its blocks: the indexer does not prune it.")

-- | Claims a node of the user's that prunes on request for an index
-- ("Haskoin.Indexer.Wallet.Node.Claim"), once its log path shows that
-- the folder is the node's, on this machine, and holds the lock of the
-- claim, given the log and the hold of the running index: the right to
-- prune it, or the sentence that refuses it.
claimUsersNode :: (String -> IO ()) -> Network -> Rpc -> ClaimHold -> ClaimPlace -> IO (Either String PruneRight)
claimUsersNode logLine network rpc hold place =
  nodeFolderRefusal network rpc place >>= \case
    Just why -> pure (Left why)
    Nothing ->
      claimNode place >>= \case
        Left why -> pure (Left why)
        Right claim -> maybe (Right (UsersNode claim)) Left <$> holdClaim logLine hold claim

-- | Why a start refuses a node of the user's that prunes on request,
-- before its question and before it writes anything: the first start,
-- and a later start that asks about added accounts or a new first sync.
-- The node cannot be claimed, or another index claimed it. Reads, and
-- writes nothing: the follower claims the node.
claimRefusalNow :: Network -> Rpc -> ClaimPlace -> IO (Maybe String)
claimRefusalNow network rpc place =
  nodeFolderRefusal network rpc place >>= \case
    Just why -> pure (Just why)
    Nothing -> peekClaim place

-- | Why a node of the network that prunes on request is refused by the
-- file of its claim, as another index's above all: before the blocks that
-- the node deleted refuse it, since the other index deleted them. Reads, and writes
-- nothing. 'Nothing' for a node of another network, a node that does not
-- prune on request, or a node that the RPC does not describe.
othersClaim :: Network -> Rpc -> ClaimPlace -> IO (Maybe String)
othersClaim network rpc place =
  nodeFacts rpc >>= \case
    Right (chain, NodeBlocks {pruning = ByHand _}) | isNothing (networkRefusal network rpc chain) -> othersFile place
    _ -> pure Nothing

-- | Why the folder of a node of the user's is not one that the indexer
-- can claim it in: see 'Haskoin.Indexer.Wallet.Node.Claim.folderRefusal'.
nodeFolderRefusal :: Network -> Rpc -> ClaimPlace -> IO (Maybe String)
nodeFolderRefusal network rpc place =
  nodeLogPath rpc >>= \case
    Left failure -> pure (Just (describeRpcFailure (rpcAddress rpc) failure))
    Right logPath -> do
      logged <- canonicalizePath logPath
      networkFolder <- canonicalizePath (takeDirectory (cookiePath network place.folder))
      pure (folderRefusal (rpcAddress rpc).host place.folder networkFolder logged)

-- | Where the node writes its log (@getrpcinfo@): in the folder of its
-- network's files, unless its owner moved it.
nodeLogPath :: Rpc -> IO (Either RpcFailure FilePath)
nodeLogPath rpc =
  call rpc "getrpcinfo" [] <&> \case
    Right (Object fields) | Just (String path) <- KeyMap.lookup "logpath" fields -> Right (T.unpack path)
    Right _ -> Left (Unreadable "the answer to getrpcinfo has no logpath")
    Left failure -> Left failure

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
-- mode file says that the indexer turned it off, and the node is a node
-- of the network that prunes by hand; on a node of the network that does
-- not, only clears the flag
-- ('Haskoin.Indexer.Wallet.Node.Ceiling.onAgain'). The node is asked how
-- it deletes its blocks at the time of the call. On a node of another
-- network, it neither calls nor clears, and gives the sentence that
-- refuses the node. Whether it turned the network on.
turnOnIfOff :: Network -> ModeWriter -> Reads -> Rpc -> IO (Either String Bool)
turnOnIfOff network writer node rpc = do
  mode <- currentMode writer
  if not (isOffline node mode.offline)
    then pure (Right False)
    else
      nodeFacts rpc >>= \case
        Left failure -> pure (Left (describeRpcFailure (rpcAddress rpc) failure))
        Right (chain, blocks)
          | Just why <- networkRefusal network rpc chain -> pure (Left why)
          | otherwise -> case onAgain blocks.pruning of
              TurnOnAgain -> bimap (describeRpcFailure (rpcAddress rpc)) (const True) <$> turnOn writer node rpc
              ClearOnly -> Right False <$ changeMode writer (const (pure True)) (withOffline node False)

-- | The change of the mode file that sets the flag of a node.
withOffline :: Reads -> Bool -> ModeFile -> ModeFile
withOffline node off mode = mode {offline = markOffline node off mode.offline}
