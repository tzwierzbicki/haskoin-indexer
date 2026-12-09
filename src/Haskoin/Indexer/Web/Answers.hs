{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Web.Answers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the routes ask: the answers of the indexer, as a record of
-- functions, the record that one value of the layers gives, and where a
-- question takes it.
--
-- == Why a record
--
-- The routes take the answers as a record, t'Answers', and know nothing
-- of where they come from. So a test serves the routes with a record of
-- its own: one that fails, or one that waits, to see what the server
-- does then. The alternative, routes that take the layers, would tie
-- each route to the files, and a test of an error of the server would
-- need a damaged copy of the index.
--
-- == One state of the chain for each question
--
-- The follower changes the layers while the routes answer: a new block, a
-- reorganisation, a fold that replaces the open index
-- ("Haskoin.Indexer.Follow"). A question takes its answers from a
-- t'Source' ('withAnswers'), which gives the answers of one value of the
-- layers and keeps it, with the files of its index open, until the
-- question ends. So all the reads of a question, from where a list starts
-- to the last item, see one state of the chain, and its answer is encoded
-- before the files of that state may close. The report of @\/health@
-- reads no file: it takes the layers of now and holds nothing
-- ('sourceHealth').
--
-- == What the layers give
--
-- 'layerAnswers' gives the questions of "Haskoin.Indexer.Answers" one
-- value of the layers, and adds three things that only the web layer of
-- haskoin-store needs:
--
-- * where a list starts ('layerStart'), from the parameter @height@, as
--   haskoin-store reads it;
-- * the report of @\/health@ ("Haskoin.Indexer.Web.Health"), from what
--   the indexer knows of its node;
-- * what @POST \/transactions@ does with a transaction: the answer that a
--   block holds it, or the node's answer when the indexer hands it over,
--   both in a t'NodeAnswers'.
module Haskoin.Indexer.Web.Answers
  ( -- * The answers
    Answers (..),
    Publication (..),
    NodeAnswers (..),
    nodeAnswers,
    noNode,
    layerAnswers,
    layerStart,
    lastBlockAtOrBefore,
    searchLastAtOrBefore,

    -- * Where a question takes them
    Source (..),
    HealthReport (..),
    plainReport,
    withAnswers,
    sourceHealth,
    followedSource,
    fixedSource,
  )
where

import Data.Aeson (Value)
import Data.Aeson.Key (Key)
import Data.ByteString (ByteString)
import Data.Functor.Identity (Identity (..))
import Data.Text (Text)
import Data.Word (Word32, Word64)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash (..), BlockHeader (..), BlockHeight)
import Haskoin.Indexer.Answers (Limits, Start (..), TxList)
import Haskoin.Indexer.Answers qualified as Layered
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Follow (Follower, readLayers, withLayers)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), Node, NodeState (..), Stage (..), nodeBlocksFrom, nodeNetwork, nodeRpc, readNodeState)
import Haskoin.Indexer.Layers (Layers (..), confirmed)
import Haskoin.Indexer.Layers.Mempool (hasTx, newestTime)
import Haskoin.Indexer.Node.Rpc (Sent (..), describeRpcFailure, rpcAddress, sendTransaction)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Failure, runLookup)
import Haskoin.Indexer.Settled.Txs (findTx)
import Haskoin.Indexer.Web.Health (HealthLimits, Tips (..), healthOf)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Data (Balance, BlockData, HealthCheck, Transaction, TxRef, Unspent)
import Haskoin.Store.WebCommon (StartParam (..))
import Haskoin.Transaction.Common (Tx, TxHash (..), txHash)
import System.Posix.Time (epochTime)

-- | The answers that the routes give, each a function, all of one state
-- of the chain: see the head of the module. Each ends with a 'Failure'
-- when a file holds what cannot be right, which the server answers as an
-- error of its own.
data Answers = Answers
  { -- | @GET \/block\/best@
    bestBlock :: TxList -> IO (Either Failure BlockData),
    -- | @GET \/block\/heights@: the blocks at heights, in their order,
    -- each once
    blocksAtHeights :: TxList -> [BlockHeight] -> IO (Either Failure [BlockData]),
    -- | @GET \/block\/latest@
    latestBlocks :: TxList -> IO (Either Failure [BlockData]),
    -- | @GET \/transactions\/block\/HASH@: 'Nothing' for a block that the
    -- indexer does not have
    blockTransactions :: BlockHash -> IO (Either Failure (Maybe [Transaction])),
    -- | @GET \/transactions@
    transactions :: [TxHash] -> IO (Either Failure [Transaction]),
    -- | @GET \/transactions\/raw@: the bytes of each transaction
    rawTransactions :: [TxHash] -> IO (Either Failure [ByteString]),
    -- | @GET \/address\/balances@
    balances :: [Address] -> IO (Either Failure [Balance]),
    -- | @GET \/address\/ADDRESS\/transactions@, with limits that the
    -- routes bounded: a limit of 0 is never asked
    addressTxs :: Address -> Limits -> IO (Either Failure [TxRef]),
    -- | @GET \/address\/unspent@, the same
    unspents :: [Address] -> Limits -> IO (Either Failure [Unspent]),
    -- | Where a list starts, from the parameter @height@ of a request:
    -- 'Nothing' for a list from its newest entry.
    startOf :: StartParam -> IO (Either Failure (Maybe Start)),
    -- | @GET \/health@: the report of now
    health :: IO HealthCheck,
    -- | @POST \/transactions@: what became of a transaction to publish
    publish :: Tx -> IO (Either Failure Publication)
  }

-- | What became of a transaction that a client asked to publish.
data Publication
  = -- | A block holds it already. haskoin-store answers this with the id
    -- of the transaction, as a success.
    InBlock
  | -- | The node took it, or had it already.
    Published
  | -- | The node refused it, with its reason.
    Refused !Text
  | -- | The indexer could not hand the transaction to its node, with why.
    -- haskoin-store answers a store with no peer to hand a transaction
    -- to with a server error, which haskoin-wallet words as "could not
    -- hand the transaction to a node".
    NoNode !String
  deriving (Eq, Show)

-- | What the answers ask of the node, beside the layers.
data NodeAnswers = NodeAnswers
  { -- | the report of @\/health@, with the tips of the layers of the
    -- question
    report :: Tips -> IO HealthCheck,
    -- | hands a transaction that no block holds to the node
    send :: Tx -> IO Publication
  }

-- | What the answers ask of a node, given what each report of
-- @\/health@ becomes with the node's state that made it, with the bounds
-- of @\/health@ and a version of the indexer. The whole index changes
-- nothing of the report (@const id@), and wallet mode gives the node's
-- peers before it follows the node
-- ('Haskoin.Indexer.Web.Health.beforeFollowing').
nodeAnswers :: (NodeState -> HealthCheck -> HealthCheck) -> HealthLimits -> String -> Node -> NodeAnswers
nodeAnswers reported limits version node =
  NodeAnswers
    { report = \tips -> do
        now <- epochTime
        known <- readNodeState node
        pure (reported known (healthOf (nodeBlocksFrom node) limits (nodeNetwork node) version (fromIntegral (fromEnum now)) known tips)),
      send = \tx ->
        sendTransaction (nodeRpc node) tx >>= \case
          Right Taken -> pure Published
          Right (Declined why) -> pure (Refused why)
          Left failure -> pure (NoNode (describeRpcFailure (rpcAddress (nodeRpc node)) failure))
    }

-- | What the answers ask of a node, for an indexer of a network and a
-- version that has none: in a test, or for layers that never change.
-- @\/health@ says that it has not reached its node, and a transaction
-- cannot be handed to anyone.
noNode :: HealthLimits -> Network -> String -> NodeAnswers
noNode limits network version =
  NodeAnswers
    { report = \tips -> (\now -> healthOf FromBlockFiles limits network version (fromIntegral (fromEnum now)) NodeState {stage = Starting, facts = Nothing, held = 0} tips) <$> epochTime,
      send = \_ -> pure (NoNode "the indexer has no node")
    }

-- | The answers of one value of the layers, with what they ask of the
-- node: see the head of the module.
layerAnswers :: NodeAnswers -> Layers -> Answers
layerAnswers node layers =
  Answers
    { bestBlock = Layered.bestBlock layers,
      blocksAtHeights = Layered.blocksAtHeights layers,
      latestBlocks = Layered.latestBlocks layers,
      blockTransactions = Layered.blockTransactions layers,
      transactions = Layered.transactions layers,
      rawTransactions = Layered.rawTransactions layers,
      balances = Layered.balances layers,
      addressTxs = Layered.addressTxs layers,
      unspents = Layered.unspents layers,
      startOf = layerStart layers,
      health = node.report Tips {height = chain.best, blockTime = timestamp, txTime = newestTime layers.mempool},
      publish = \tx ->
        runLookup (findTx chain (txHash tx)) >>= \case
          Left failure -> pure (Left failure)
          Right (Just _) -> pure (Right InBlock)
          Right Nothing -> Right <$> node.send tx
    }
  where
    chain = confirmed layers
    timestamp = maybe 0 (\entry -> entry.header.timestamp) (chain.entryAt chain.best)

-- | Where a list starts, as haskoin-store reads the parameter @height@
-- (@parseStart@ of @Haskoin.Store.Web@), on the layers:
--
-- * a hash is the transaction of that id when the mempool or the chain
--   has one, else the block of that hash, else no start at all: the list
--   starts at its newest entry;
-- * a height is the block at that height, even above the best block;
-- * a time is the last block whose time is at or before it
--   ('lastBlockAtOrBefore'), or no start when the first block is after
--   it.
layerStart :: Layers -> StartParam -> IO (Either Failure (Maybe Start))
layerStart layers = \case
  StartParamHash {hash}
    | hasTx layers.mempool (TxHash hash) -> pure (Right (Just (AtTx (TxHash hash))))
    | otherwise ->
        runLookup $
          findTx chain (TxHash hash) >>= \case
            Just _ -> pure (Just (AtTx (TxHash hash)))
            Nothing -> pure (AtBlock <$> chain.heightOfHash (BlockHash hash))
  StartParamHeight {height} -> pure (Right (Just (AtBlock (fromIntegral height))))
  StartParamTime {time} -> pure (Right (AtBlock <$> lastBlockAtOrBefore chain time))
  where
    chain = confirmed layers

-- | The height of the last block of a chain whose time is at or before a
-- time, in seconds since 1970, or 'Nothing' when the first block is
-- after it.
--
-- The times of the blocks of a chain do not always rise, so "the last
-- block" depends on how it is searched. This is the search of
-- haskoin-store, which is @lastSmallerOrEqual@ of haskoin-core: a
-- search by halves between the first block and the best one, step for
-- step, so that both give the same block for any time.
lastBlockAtOrBefore :: Confirmed -> Word64 -> Maybe BlockHeight
lastBlockAtOrBefore chain = runIdentity . searchLastAtOrBefore (\height -> Identity ((\entry -> entry.header.timestamp) <$> chain.entryAt height)) chain.best

-- | The search of 'lastBlockAtOrBefore', given the time of the block at a
-- height ('Nothing' for no block there) through an action, and the height
-- of the best block: for a chain whose blocks are read from a file, as in
-- wallet mode. Each step reads the times that the search of haskoin-core
-- compares, in its order.
searchLastAtOrBefore :: (Monad m) => (BlockHeight -> m (Maybe Word32)) -> BlockHeight -> Word64 -> m (Maybe BlockHeight)
searchLastAtOrBefore timeAt best time = go 0 best
  where
    order height = maybe GT (\at -> compare (fromIntegral at) time) <$> timeAt height
    go low high = do
      atLow <- order low
      if atLow == GT then pure Nothing else do
        atHigh <- order high
        if atHigh /= GT then pure (Just high) else
          if high - low <= 1 then pure (Just low) else do
            atMiddle <- order middle
            stepTo atLow atHigh atMiddle
      where
        middle = low + (high - low) `div` 2
        stepTo atLow atHigh atMiddle
          | atLow /= GT && atMiddle /= LT = go low middle
          | atMiddle /= GT && atHigh /= LT = go middle high
          | otherwise = pure Nothing

-- | Where each question takes its answers: see the head of the module.
data Source = Source
  { -- | the network of the answers, for the addresses of the requests
    -- and of the answers
    network :: Network,
    -- | Runs a question on the answers of one state of the chain, which
    -- stays whole until the question ends ('withAnswers').
    answering :: forall a. (Answers -> IO a) -> IO a,
    -- | the report of @\/health@ of now ('sourceHealth')
    healthNow :: IO HealthReport
  }

-- | The answer of @\/health@: the report of haskoin-store, and the fields
-- that a mode of the indexer adds to its object. The report is a record
-- of haskoin-store-data, closed to fields of the indexer's own; a client
-- that does not know a field passes over it, as haskoin-wallet does.
data HealthReport = HealthReport
  { check :: !HealthCheck,
    -- | none for the whole index
    fields :: ![(Key, Value)]
  }

-- | A report with no field of the indexer's own: the whole index's.
plainReport :: HealthCheck -> HealthReport
plainReport check = HealthReport {check, fields = []}

-- | Runs a question on the answers of one state of the chain: see the
-- head of the module.
withAnswers :: Source -> (Answers -> IO a) -> IO a
withAnswers Source {answering} = answering

-- | The report of @\/health@ of now. It reads no file, so it does not
-- hold the layers that it takes ('Haskoin.Indexer.Follow.readLayers').
sourceHealth :: Source -> IO HealthReport
sourceHealth Source {healthNow} = healthNow

-- | The answers of the layers that a follower keeps up to date, for a
-- network, with what they ask of the node: each question takes the
-- layers of now, and holds them until it ends.
followedSource :: Network -> NodeAnswers -> Follower -> Source
followedSource network node follower =
  Source
    { network,
      answering = \question -> withLayers follower (question . layerAnswers node),
      healthNow = readLayers follower >>= \layers -> plainReport <$> (layerAnswers node layers).health
    }

-- | The same answers for every question, of a network: for a test, or
-- for layers that never change.
fixedSource :: Network -> Answers -> Source
fixedSource network answers = Source {network, answering = \question -> question answers, healthNow = plainReport <$> answers.health}
