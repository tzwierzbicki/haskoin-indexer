{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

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
-- That report is a function of the second of the clock, of what the
-- indexer knows of its node, and of the tips of the layers. While the
-- three stay as they were, 'followedSource' gives the report that it made
-- last, with its JSON, and makes no other: half the time of an answer of
-- @\/health@ went to the sentences and the JSON of the same report.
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
    layerTips,
    layerStart,
    lastBlockAtOrBefore,
    searchLastAtOrBefore,

    -- * Where a question takes them
    Source (..),
    Report (..),
    reported,
    keptReport,
    withAnswers,
    sourceHealth,
    followedSource,
    fixedSource,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.ByteString.Lazy qualified as L
import Data.Functor.Identity (Identity (..))
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash (..), BlockHeader (..), BlockHeight)
import Haskoin.Indexer.Answers (AnswerTxs, Limits, Start (..), TxList)
import Haskoin.Indexer.Answers qualified as Layered
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Follow (Follower, readLayers, withLayers)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), Node, NodeState (..), Stage (..), nodeBlocksFrom, nodeNetwork, nodeRpc, readNodeState)
import Haskoin.Indexer.Kernel.Rows (txRowsJson)
import Haskoin.Indexer.Layers (Layers (..), confirmed)
import Haskoin.Indexer.Layers.Mempool (hasTx, newestTime)
import Haskoin.Indexer.Node.Rpc (Sent (..), describeRpcFailure, sendTransaction)
import Haskoin.Indexer.Settled.Blocks (ChainBlock)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.FullTxs (FoundTxs)
import Haskoin.Indexer.Settled.Index (Failure, Index (..), runLookup)
import Haskoin.Indexer.Settled.Txs (findTx)
import Haskoin.Indexer.Web.Health (HealthLimits, Moment (..), Tips (..), healthOf)
import Haskoin.Indexer.Web.Json (healthJson, txRefsPage, unspentsPage, unspentsPart)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (KnownChain, Net, Network)
import Haskoin.Store.Data (Balance, Health (..))
import Haskoin.Store.WebCommon (StartParam (..))
import Haskoin.Transaction.Common (Tx, TxHash (..), txHash)
import System.Posix.Time (epochTime)

-- | The answers that the routes give, each a function, all of one state
-- of the chain: see the head of the module. Each ends with a 'Failure'
-- when a file holds what cannot be right, which the server answers as an
-- error of its own.
data Answers (n :: Net) = Answers
  { -- | @GET \/block\/best@
    bestBlock :: TxList -> IO (Either Failure ChainBlock),
    -- | @GET \/block\/heights@: the blocks at heights, in their order,
    -- each once
    blocksAtHeights :: TxList -> [BlockHeight] -> IO (Either Failure [ChainBlock]),
    -- | @GET \/block\/latest@
    latestBlocks :: TxList -> IO (Either Failure [ChainBlock]),
    -- | @GET \/transactions\/block\/HASH@: 'Nothing' for a block that the
    -- indexer does not have. The transactions of the chain are bytes that
    -- "Haskoin.Indexer.Web.TxsJson" writes the JSON from.
    blockTransactions :: BlockHash -> IO (Either Failure (Maybe [FoundTxs n])),
    -- | @GET \/transactions@, the same, of which a part may be JSON
    -- already
    transactions :: [TxHash] -> IO (Either Failure [AnswerTxs n]),
    -- | @GET \/transactions\/raw@: the bytes of each transaction
    rawTransactions :: [TxHash] -> IO (Either Failure [ByteString]),
    -- | @GET \/address\/balances@
    balances :: [Address n] -> IO (Either Failure [Balance n]),
    -- | @GET \/address\/ADDRESS\/transactions@, with limits that the
    -- routes bounded: a limit of 0 is never asked. The answer is its JSON,
    -- not values as the others: a page has up to 200,000 rows, which the
    -- whole index writes on the threads that read them
    -- ("Haskoin.Indexer.Settled.Rows").
    addressTxs :: Address n -> Limits -> IO (Either Failure Builder),
    -- | @GET \/address\/unspent@, the same
    unspents :: [Address n] -> Limits -> IO (Either Failure Builder),
    -- | Where a list starts, from the parameter @height@ of a request:
    -- 'Nothing' for a list from its newest entry.
    startOf :: StartParam -> IO (Either Failure (Maybe Start)),
    -- | @GET \/health@: the report of now
    health :: IO Health,
    -- | @POST \/transactions@: what became of a transaction to publish
    publish :: Tx n -> IO (Either Failure Publication)
  }

-- | What became of a transaction that a client asked to publish.
data Publication
  = -- | A block holds it already: one of the index, or one of the node's
    -- chain that the index has not read yet, or that wallet mode does not
    -- keep. haskoin-store answers this with the id of the transaction, as
    -- a success.
    InBlock
  | -- | The node took it into its mempool, or had it there already.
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
data NodeAnswers (n :: Net) = NodeAnswers
  { -- | What a report of @\/health@ is made from, beside the layers: the
    -- time of now, and what the indexer knows of its node now. Each mode
    -- makes its report from it ("Haskoin.Indexer.Web.Health").
    moment :: IO (Moment n),
    -- | hands a transaction that no block of the index holds to the
    -- node
    send :: Tx n -> IO Publication
  }

-- | What the answers ask of a node, with the bounds of @\/health@ and a
-- version of the indexer.
nodeAnswers :: HealthLimits -> String -> Node n -> NodeAnswers n
nodeAnswers limits version node =
  NodeAnswers
    { moment = momentOf (nodeBlocksFrom node) limits (nodeNetwork node) version <$> epochSeconds <*> readNodeState node,
      send = \tx ->
        sendTransaction (nodeRpc node) tx >>= \case
          Right Taken -> pure Published
          Right InChain -> pure InBlock
          Right (Declined why) -> pure (Refused why)
          Left failure -> pure (NoNode (describeRpcFailure (nodeRpc node) failure))
    }

-- | What the answers ask of a node, for an indexer of a network and a
-- version that has none: in a test, or for layers that never change.
-- @\/health@ says that it has not reached its node, and a transaction
-- cannot be handed to anyone.
noNode :: HealthLimits -> Network n -> String -> NodeAnswers n
noNode limits network version =
  NodeAnswers
    { moment = (\now -> momentOf FromBlockFiles limits network version now NodeState {stage = Starting, facts = Nothing, held = 0, primed = False}) <$> epochSeconds,
      send = \_ -> pure (NoNode "the indexer has no node")
    }

-- | What a report is made from, for a version of the indexer that reads
-- the node's new blocks from a place, at a time and with what the indexer
-- knows of its node then.
momentOf :: BlocksFrom -> HealthLimits -> Network n -> String -> Word64 -> NodeState -> Moment n
momentOf from limits network version now node = Moment {from, limits, network, version = T.pack version, now, node}

-- | The time of the system, in seconds since 1970.
epochSeconds :: IO Word64
epochSeconds = fromIntegral . fromEnum <$> epochTime

-- | The answers of one value of the layers, with what they ask of the
-- node: see the head of the module.
layerAnswers :: (KnownNetwork n) => NodeAnswers n -> Layers n -> Answers n
layerAnswers node layers =
  Answers
    { bestBlock = Layered.bestBlock layers,
      blocksAtHeights = Layered.blocksAtHeights layers,
      latestBlocks = Layered.latestBlocks layers,
      blockTransactions = Layered.foundInBlock layers,
      transactions = Layered.answerByIds layers,
      rawTransactions = Layered.rawTransactions layers,
      balances = Layered.balances layers,
      addressTxs = \address -> fmap (fmap txRefsPage) . Layered.addressTxsBy txRowsJson layers address,
      unspents = \addresses -> fmap (fmap (unspentsPage network)) . Layered.unspentsBy (unspentsPart network) layers addresses,
      startOf = layerStart layers,
      health = (`healthOf` tips) <$> node.moment,
      publish = \tx ->
        runLookup (findTx chain (txHash tx)) >>= \case
          Left failure -> pure (Left failure)
          Right (Just _) -> pure (Right InBlock)
          Right Nothing -> Right <$> node.send tx
    }
  where
    chain = confirmed layers
    network = layers.settled.network
    tips = layerTips layers

-- | The tips that the report of health reads in one value of the layers.
-- The next block is a one-minute block once the chain has switched, which
-- the layers know: the report reads no block but the best one.
layerTips :: Layers n -> Tips
layerTips layers =
  Tips {height = chain.best, blockTime = timestamp, faster = isJust layers.switched, txTime}
  where
    chain = confirmed layers
    -- In full, so that tips which are kept keep no mempool
    !txTime = case newestTime layers.mempool of
      Just !time -> Just time
      Nothing -> Nothing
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
layerStart :: (KnownChain n) => Layers n -> StartParam -> IO (Either Failure (Maybe Start))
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
lastBlockAtOrBefore :: Confirmed n -> Word64 -> Maybe BlockHeight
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
      if atLow == GT
        then pure Nothing
        else do
          atHigh <- order high
          if atHigh /= GT
            then pure (Just high)
            else
              if high - low <= 1
                then pure (Just low)
                else do
                  atMiddle <- order middle
                  stepTo atLow atHigh atMiddle
      where
        middle = low + (high - low) `div` 2
        stepTo atLow atHigh atMiddle
          | atLow /= GT && atMiddle /= LT = go low middle
          | atMiddle /= GT && atHigh /= LT = go middle high
          | otherwise = pure Nothing

-- | Where each question takes its answers: see the head of the module.
data Source (n :: Net) = Source
  { -- | the network of the answers, for the addresses of the requests
    -- and of the answers
    network :: Network n,
    -- | Runs a question on the answers of one state of the chain, which
    -- stays whole until the question ends ('withAnswers').
    answering :: forall a. (Answers n -> IO a) -> IO a,
    -- | the report of @\/health@ of now ('sourceHealth')
    healthNow :: IO Report
  }

-- | A report of @\/health@ as the server sends it.
data Report = Report
  { -- | no check of it fails
    ok :: Bool,
    -- | its JSON, made when it is first sent
    json :: L.ByteString
  }

-- | A report with its JSON.
reported :: Health -> Report
reported health = Report {ok = health.ok, json = toLazyByteString (healthJson health)}

-- | Runs a question on the answers of one state of the chain: see the
-- head of the module.
withAnswers :: Source n -> (Answers n -> IO a) -> IO a
withAnswers Source {answering} = answering

-- | The report of @\/health@ of now. It reads no file, so it does not
-- hold the layers that it takes ('Haskoin.Indexer.Follow.readLayers').
sourceHealth :: Source n -> IO Report
sourceHealth Source {healthNow} = healthNow

-- | The answers of the layers that a follower keeps up to date, for a
-- network, with what they ask of the node: each question takes the
-- layers of now, and holds them until it ends.
followedSource :: (KnownNetwork n) => Network n -> NodeAnswers n -> Follower n -> IO (Source n)
followedSource network node follower = do
  reportFrom <- keptReport
  let healthNow = do
        tips <- layerTips <$> readLayers follower
        moment <- node.moment
        reportFrom moment tips
  pure Source {network, answering = \question -> withLayers follower (question . layerAnswers node), healthNow}

-- | The report of a moment and of the tips of the layers ('healthOf'),
-- which is the one given last while the second, the state of the node and
-- the tips are those of the last. The rest of a moment, the network, the
-- version and the limits, must be the same in every call, as it is while
-- an indexer runs.
--
-- Two requests that find the last report old at once both make the next
-- one, which is the same.
keptReport :: IO (Moment n -> Tips -> IO Report)
keptReport = do
  lastReport <- newIORef Nothing
  pure $ \moment tips -> do
    let facts = (moment.now, moment.node, tips)
    readIORef lastReport >>= \case
      Just (known, report) | known == facts -> pure report
      _ -> do
        let report = reported (healthOf moment tips)
        writeIORef lastReport (Just (facts, report))
        pure report

-- | The same answers for every question, of a network: for a test, or
-- for layers that never change.
fixedSource :: Network n -> Answers n -> Source n
fixedSource network answers = Source {network, answering = \question -> question answers, healthNow = reported <$> answers.health}
