{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Follow.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The indexer and its node: the timing of the loop of the follower that
-- the node's messages give, and the mempool layer that they keep up to
-- date (@architecture.md@, "The mempool and the node").
--
-- == The problem
--
-- The mempool and the best block change together: a block takes its
-- transactions out of the mempool, a reorganisation gives some back, a
-- transaction may spend an output of a block that has just come. An
-- answer must count each transaction once, in a block or in the mempool.
-- Bitcoin Core says each change on its ZeroMQ channel @sequence@, in its
-- order ("Haskoin.Indexer.Node.Sequence"), and gives the transactions and
-- the whole mempool by RPC ("Haskoin.Indexer.Node.Rpc"). Bitcoin Cash
-- Node has no such channel, and is followed in a second way, by hints:
-- see "Following a node of Bitcoin Cash" below. The program of the
-- network says which way ('NodeWay', "Haskoin.Indexer.Networks").
--
-- == The design
--
-- One thread makes every change of the layers, in the order of the node:
-- the loop of the follower ("Haskoin.Indexer.Follow.Loop"), whose wakes
-- this module gives ('withNodeTiming'). A wake reads the node's messages,
-- makes the changes of the mempool that come before the next change of
-- the chain, and then gives the loop the block to follow: the hash of a
-- block that joined the chain, or the best block that the RPC names after
-- one that left it. A block that the layers hold already is not followed
-- again: the best block that the RPC named after a block left may be
-- ahead of the messages. The follower takes the transactions of each new
-- block out of the mempool when it publishes it ("Haskoin.Indexer.Follow"),
-- since the node says nothing of them. A transaction that comes after a
-- block, and spends its outputs, comes after it here too.
--
-- The changes of the mempool are made 'loadSize' at a time at most, with
-- one request for the transactions that came. A transaction that left the
-- node's mempool before the request is not given, and its change does
-- nothing: its removal comes later, or its block.
--
-- A second thread only listens: it reads the channel as fast as the node
-- writes, into a queue, so that the node drops nothing while the loop
-- follows a block, and it connects again when the connection ends. It
-- says at once that the connection ended, in the stage and the log. A
-- third asks the node every 10 s, and every second until the node first
-- gives its version, for its peers and its best header, for
-- @\/health@, and for its version, which the log warns of when it changes
-- to one that the indexer is not checked against
-- ("Haskoin.Indexer.Node.Version"). A node that names itself a program
-- of another chain than the network ends the follower, as it ends the
-- program at its start ('withNodeTiming'): a node whose RPC did not answer
-- at the start, as a regtest node started after the indexer, could
-- otherwise have its chain served as the chain of the other program. On
-- regtest the files of the two chains are the same, and the name of the
-- program is the only proof.
--
-- With Bitcoin Core, no timer runs beside the messages: each block comes
-- with its message, and a lost message shows in the counter, after which
-- the whole mempool is read again with the best block of that moment. A
-- timer would only add calls that find nothing, 0.02 to 0.04 s each on
-- mainnet. The timer runs only while the indexer hears nothing from the
-- node: it wakes the loop every 'followSeconds', with the best block that
-- the RPC names when the RPC answers. The whole index then follows the
-- node's files, as the program did before it had a node, and wallet mode
-- asks the node for its new blocks ('BlocksFrom').
--
-- Nothing is counted twice: a transaction is read from the node when its
-- change is made, after the blocks before it, so one that a block
-- confirmed meanwhile is no longer in the node's mempool, and does not
-- join.
--
-- == What follows the node, and what keeps the state
--
-- This module talks to the node: the channel, its counters and gaps, the
-- reads of the whole mempool, the hints and the comparisons, and the RPC
-- reads of the transactions that came. What it changes is kept by a
-- t'Keeper', a record of functions given at the start: the whole index
-- keeps its layers ('wholeIndex'), and a second mode can follow the same
-- node with a state of its own, by a keeper of its own, and this module
-- as it is. The keeper makes each change of the mempool from the bytes and
-- the times that the node gave, as its state needs: the whole index finds
-- the outputs that a transaction spends in its own files. What a keeper
-- must guarantee, and why it is a record, is said at t'Keeper'.
--
-- == Reading the whole mempool
--
-- At each connection to the channel, and when its counter shows a lost
-- message, the mempool is read whole: its ids and the sequence of its
-- next change, between two reads of the best block that must agree, so
-- that the list is the mempool of that block. The loop is woken with that
-- block first; then the transactions are read, 'loadSize' in a request and
-- 'loadsAtOnce' requests at once, the outputs that they spend are found,
-- several at once, and the new mempool replaces the old one whole. The
-- messages that came meanwhile wait in the queue; a change of the mempool
-- below the sequence of the list is in it already, and is skipped. Until
-- the list is read, the answers keep the mempool before it, and
-- @\/health@ says that the indexer is not well.
--
-- The list is read 0.2 s after the subscription is sent: the node takes
-- a subscription in a thread of its own, and drops what it publishes
-- before. On the same machine it takes far less.
--
-- == Following a node of Bitcoin Cash
--
-- Bitcoin Cash Node publishes @hashtx@ and @hashblock@
-- ("Haskoin.Indexer.Node.Hints"), and nothing when a transaction leaves
-- its mempool without a block: in conflict with a block, expired, or
-- evicted. Each message is a hint, which the indexer checks with the RPC,
-- and a comparison of the whole mempool with the node's list finds what
-- no message says. The loop of the follower stays the one writer of the
-- layers.
--
-- What the messages since the last wake make the loop do is 'heedOf': a
-- whole comparison after a lost message, the block that the node names
-- first, or a look at the transactions that they name.
--
-- A @hashtx@ names a transaction. One that the mempool layer or a block
-- of the tip layer holds costs nothing: no call, and a transaction of the
-- mempool keeps the second that it came, as with Bitcoin Core; after the
-- node starts again too, though the node may then give it a later
-- second. The others
-- are asked of the node, 'loadSize' at most, with @getmempoolentry@
-- first and @getrawtransaction@ only for those in its mempool
-- ('mempoolEntriesFirst'): with no index of transactions, the node reads a
-- whole block from its disk for a transaction that a block confirmed.
-- Each one that the node's mempool has joins, at the second that the node
-- gives. More than 'loadSize' unknown transactions at once, as a block of
-- transactions never seen gives, make a comparison instead: one list, not
-- a call for each.
--
-- A @hashblock@ names the node's best block. The node names each
-- transaction of a block before the block, on the same address. A block
-- that the layers do not have is followed first, and the hints that came
-- with it are dropped: those of the block are known then, and the
-- comparison after the block covers the others. A reorganisation of
-- several blocks has one @hashblock@, of its last block, which the loop
-- follows as any best block that the RPC names
-- ("Haskoin.Indexer.Follow"). A block that only leaves the chain has no
-- @hashblock@, but the node names its transactions again: a hint of a
-- transaction that a block of the tip layer holds makes the indexer ask
-- the RPC for the best block, and follow it when the layers do not end
-- there.
--
-- Hints are idempotent, and commute with blocks: a hint asks the node for
-- the state of a transaction now, and adds it only if the node's mempool
-- has it and the layers do not. The loop makes both the follow of a block,
-- which takes the transactions of the block and those in conflict with it
-- out of the mempool, and the hints, so neither runs between the question
-- and the answer of the other. A transaction read just before the node
-- connects the block that confirms it joins the mempool, and leaves it
-- when the loop follows that block: it is never counted twice. A
-- transaction of a block that left the chain at the node is not asked
-- while the tip layer holds that block: the comparison after the loop
-- follows the change adds it.
--
-- A comparison reads the ids of the node's mempool between two reads of
-- its best block that agree, and applies the list only when the layers
-- end at that block: else it gives the loop that block first, and applies
-- the list at the next wake, or reads it again when the node moved on.
-- The node changes its mempool and its best block together, under one
-- lock, so a list of the best block of the layers holds no transaction of
-- their chain. The transactions of the list that the layers do not have
-- are read, as a whole mempool is read, and join; those of the mempool
-- layer that the list lacks leave, with every transaction that spends
-- their outputs ('compareWith'). A comparison runs at each connection,
-- from an empty mempool at the first, and when the RPC answers again
-- after a failure: @\/health@ says that the indexer is not well until it
-- ends ('Unknown'). It runs too after each change of the best block of
-- the layers, and every 'compareSeconds'.
--
-- A comparison runs at once too when a counter shows a lost message
-- ('Gap'), and the stage stays as it is: the indexer stays well. The
-- node keeps 1,000 messages at most for the indexer, so on a busy day
-- each block of more transactions loses some: that is how the indexer
-- works on Bitcoin Cash, and no doubt to fail @\/health@ for. A
-- transaction that left the node's mempool with no message stays in the
-- mempool layer for up to 'compareSeconds' already; a gap leaves less
-- doubt than that, for the time of one comparison. The log says it once
-- for each connection ('gapNews'). A comparison that fails says so as
-- any failure of the RPC does.
--
-- What the indexer cannot know, and for how long:
--
-- * a transaction that left the node's mempool with no block stays in the
--   mempool layer until the next comparison: 'compareSeconds' at most;
-- * a @hashblock@ lost with no message after it waits for the next
--   comparison too: a lost message shows at the next message of its
--   topic, which starts a comparison at once;
-- * while the notifications are not heard, the indexer follows the node's
--   new blocks every 'followSeconds' ('BlocksFrom'), and compares its
--   mempool every 'compareSeconds'.
--
-- A node of Bitcoin Cash past its date of expiry refuses every call, with
-- error -100 ('expired'). The indexer finds it at its next call, within
-- 'compareSeconds', and says so ('Expired'): it keeps its layers as they
-- are and answers from them, follows neither the files nor the node, and
-- asks the node every 'followSeconds' until it answers, to compare the
-- whole mempool then. The third thread warns in the log of that date,
-- once a day from 30 days before ('expiryNews'). What the user does then
-- depends on who runs the node ('RunBy'): the user updates a node that
-- they run, but the node that the indexer runs is the program that the
-- indexer found or downloaded, which the indexer never starts with
-- @expire=0@ ('updateAdvice').
module Haskoin.Indexer.Follow.Node
  ( -- * The node
    Node,
    newNode,
    nodeRpc,
    nodeNetwork,
    nodeRunBy,
    nodeBlocksFrom,
    NodeWay (..),
    RunBy (..),
    BlocksFrom (..),
    updateAdvice,

    -- * What the indexer knows of its node
    NodeState (..),
    Stage (..),
    readNodeState,
    describeStage,
    pendingTxs,

    -- * Following it
    withNodeTiming,
    watchPeers,
    Keeper (..),
    wholeIndex,
    applyChanges,
    loadMempool,
    mempoolNews,
    loadSize,
    loadsAtOnce,

    -- * Following a node by its hints
    unknownOf,
    Comparison (..),
    compareWith,
    compareSeconds,
    Cause (..),
    showsLoading,
    gapNews,
    expiryNews,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race, withAsync)
import Control.Concurrent.STM (TQueue, TVar, atomically, check, flushTQueue, modifyTVar', newTQueueIO, newTVarIO, orElse, readTQueue, readTVar, readTVarIO, registerDelay, tryReadTQueue, writeTQueue, writeTVar)
import Control.Exception (displayException, fromException)
import Control.Monad (forever, guard, unless, when)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString.Short (ShortByteString, toShort)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.List (intercalate, isSuffixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Set qualified as Set
import Data.Time.Clock.POSIX (getPOSIXTime, posixSecondsToUTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Void (Void, absurd)
import Data.Word (Word32, Word64)
import GHC.Clock (getMonotonicTime)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Follow (Follower, changeMempool, readLayers, withLayers)
import Haskoin.Indexer.Follow.Loop (Timing (..), followSeconds, retrySeconds)
import Haskoin.Indexer.Layers (Layers (..), coinsOf, confirmed, tipHoldsTx)
import Haskoin.Indexer.Layers.Mempool (Coin, Member (..), Mempool, addTx, descendants, emptyMempool, hasTx, memberIds, mempoolSize, removeTx)
import Haskoin.Indexer.Layers.Outputs (OutputStarts, outputIn, outputStarts)
import Haskoin.Indexer.Layers.Tip (tipHash)
import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), NodeWay (..), factsOf)
import Haskoin.Indexer.Node.BlocksFolder (pooled)
import Haskoin.Indexer.Node.Hints (Counters, Heed (..), heedOf, hintTopics, hintsAddress, hintsOf)
import Haskoin.Indexer.Node.Rpc (NodeFacts, Rpc, RpcFailure, Snapshot (..), bestBlockHash, describeRpcAddress, describeRpcFailure, expired, mempoolEntries, mempoolEntriesFirst, mempoolIds, mempoolSnapshot, nodeFacts, nodeVersion, rpcAddress, zmqNotifications)
import Haskoin.Indexer.Node.Sequence (Change (..), Meaning (..), meaningOf)
import Haskoin.Indexer.Node.Version (NodeVersion, versionNews, wrongClient)
import Haskoin.Indexer.Node.Zmq (ZmqError (..), ZmqMessage (..), describeZmqAddress, parseZmqAddress, reachableAddress, subscribe)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Lookup, describeFailure, runLookup)
import Haskoin.Network.Data (Network (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxIn (..), decodeTx)

-- | The node of the indexer: its RPC, and what the indexer knows of it.
data Node = Node
  { network :: !Network,
    -- | the program of the network, which says how the indexer follows
    -- the node ('NodeWay') and which release it is checked against
    client :: !Client,
    rpc :: !Rpc,
    -- | the version that the node gave before the indexer followed it,
    -- which the log warned of already when it had to
    version :: !(Maybe NodeVersion),
    -- | who runs the node
    runBy :: !RunBy,
    -- | where the indexer reads the node's new blocks
    blocksFrom :: !BlocksFrom,
    state :: !(TVar NodeState)
  }

-- | Who runs a node.
data RunBy
  = -- | the user, who gave it with @--node@
    RunByUser
  | -- | the indexer ("Haskoin.Indexer.Managed.Node")
    RunByIndexer
  deriving (Eq, Show)

-- | The node of a network that answers on an RPC, not followed yet, with
-- the version that it gave at the start of the program, if it answered,
-- who runs it, and where the indexer reads its new blocks. It is followed
-- in the way of the program of its network.
newNode :: Network -> Rpc -> Maybe NodeVersion -> RunBy -> BlocksFrom -> IO Node
newNode network rpc version runBy blocksFrom = Node network (factsOf network).client rpc version runBy blocksFrom <$> newTVarIO NodeState {stage = Starting, facts = Nothing, held = 0}

-- | What the user does about a release of Bitcoin Cash Node that expires,
-- given who runs the node. The node that the indexer runs is the
-- @bitcoind@ of @--bitcoind@, of the @PATH@ or of a download: the user
-- gives a newer one, or a newer release of the indexer downloads one.
updateAdvice :: RunBy -> String
updateAdvice = \case
  RunByUser -> "Update the node."
  RunByIndexer -> "Give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node."

-- | The RPC of the node.
nodeRpc :: Node -> Rpc
nodeRpc node = node.rpc

-- | The network of the node.
nodeNetwork :: Node -> Network
nodeNetwork node = node.network

-- | Who runs the node.
nodeRunBy :: Node -> RunBy
nodeRunBy node = node.runBy

-- | Where the indexer reads the node's new blocks.
nodeBlocksFrom :: Node -> BlocksFrom
nodeBlocksFrom node = node.blocksFrom

-- | What the indexer knows of its node.
data NodeState = NodeState
  { stage :: !Stage,
    -- | its peers and its best header, as it said them the last time
    -- that it was asked, or 'Nothing' when it did not answer then
    facts :: !(Maybe NodeFacts),
    -- | the transactions of its mempool that could not join the mempool
    -- layer since the mempool was last read whole: an output that they
    -- spend was found nowhere
    held :: !Int
  }
  deriving (Eq, Show)

-- | Where the indexer stands with its node.
data Stage
  = -- | it has not tried to reach it yet
    Starting
  | -- | its RPC does not answer, with why
    NoRpc !String
  | -- | It publishes no channel @sequence@: its @bitcoin.conf@ lacks the
    -- line, or another program holds the port of its address. Bitcoin
    -- Core 32.1 starts without the channel then, and its log has no
    -- error about it. Bitcoin Cash Node 29.2.0 stops at its start when it
    -- cannot open the address of @hashtx@ or @hashblock@, so 'NoHints'
    -- has no such case.
    NoSequence
  | -- | it does not publish @hashtx@ and @hashblock@ on one address, with
    -- the lines of its @bitcoin.conf@ that would make it
    NoHints ![String]
  | -- | the notifications of its way cannot be heard, with why
    NoChannel !NodeWay !String
  | -- | its release of Bitcoin Cash Node is past its date of expiry, and
    -- it refuses every call; with who runs it
    Expired !RunBy
  | -- | its mempool is being read whole: so many transactions of so many
    Loading !Int !Int
  | -- | the indexer follows its messages, and has its whole mempool
    Following
  deriving (Eq, Show)

-- | What the indexer knows of its node now.
readNodeState :: Node -> IO NodeState
readNodeState node = readTVarIO node.state

-- | The transactions of the node's mempool that the indexer has still to
-- read: those of a read of the whole mempool that are not read yet.
pendingTxs :: NodeState -> Int
pendingTxs state = case state.stage of
  Loading done total -> total - done
  _ -> 0

-- | Where the indexer reads the node's new blocks, which the sentences of
-- its troubles say ('describeStage'). The whole index reads the node's
-- block files, which need neither the notifications nor the RPC: without
-- them, it looks at the files every 'followSeconds'. Wallet mode asks the
-- RPC for the node's chain and reads the blocks through the node's REST
-- interface: without the notifications, it asks every 'followSeconds',
-- and without the RPC, it reads no block.
data BlocksFrom
  = -- | the node's block files: the whole index
    FromBlockFiles
  | -- | the node's RPC and REST interface: wallet mode
    FromRest
  deriving (Eq, Show)

-- | A sentence that says where the indexer stands with its node, given
-- where it reads the node's new blocks.
describeStage :: BlocksFrom -> Stage -> String
describeStage from = \case
  Starting -> "The indexer has not reached its node yet."
  NoRpc why -> why <> " Until it answers, the indexer " <> withoutRpc <> ", and its mempool is not kept up to date."
  NoSequence -> "The node publishes no ZeroMQ sequence notifications, which bring the indexer its mempool and its new blocks: add the line zmqpubsequence=tcp://127.0.0.1:28332 to the node's bitcoin.conf, and start the node again. If the line is there, the node could not open its address because another program holds the port: give the line another port, or stop that program, and start the node again. Until then the indexer " <> unheard <> ", and has no mempool."
  NoHints settings -> "The node does not publish the ZeroMQ notifications hashtx and hashblock on one address, which bring the indexer its new transactions and blocks: set " <> both settings <> " in the node's bitcoin.conf, and start the node again. Until then the indexer " <> unheard <> ", and compares its mempool with the node's every " <> show compareSeconds <> " seconds."
  NoChannel SequenceWay why -> "The sequence notifications of the node cannot be heard: " <> why <> ". The indexer tries again, " <> unheard <> " meanwhile, and its mempool is not kept up to date."
  NoChannel HintsWay why -> "The hashtx and hashblock notifications of the node cannot be heard: " <> why <> ". The indexer tries again, " <> unheard <> " meanwhile, and compares its mempool with the node's every " <> show compareSeconds <> " seconds."
  Expired runBy -> "The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry. " <> updateAdvice runBy <> " Until the node answers again, the indexer follows no new block or transaction, and answers from those that it saw last."
  Loading done total -> "The indexer is reading the node's mempool: " <> show done <> " of " <> show total <> " transactions."
  Following -> "The indexer follows the node's mempool and blocks."
  where
    both settings = case settings of
      [one] -> "the line " <> one
      _ -> "the lines " <> intercalate " and " settings
    -- What the indexer does for new blocks while it hears no notification
    unheard = case from of
      FromBlockFiles -> filesEvery
      FromRest -> "asks the node for its new blocks every " <> show followSeconds <> " seconds"
    -- and while the RPC does not answer
    withoutRpc = case from of
      FromBlockFiles -> filesEvery
      FromRest -> "follows no new block"
    filesEvery = "follows the node's block files every " <> show followSeconds <> " seconds"

-- | Whether a stage is a trouble, which the log says when it begins.
trouble :: Stage -> Bool
trouble = \case
  NoRpc _ -> True
  NoSequence -> True
  NoHints _ -> True
  NoChannel _ _ -> True
  Expired _ -> True
  _ -> False

-- | Where the indexer stands with a node whose RPC failed: a node of
-- Bitcoin Cash past its date of expiry ('expired'), or an RPC that does
-- not answer, with why.
failedStage :: Node -> RpcFailure -> Stage
failedStage node failure
  | node.client.way == HintsWay && expired failure = Expired node.runBy
  | otherwise = NoRpc (describeRpcFailure (rpcAddress node.rpc) failure)

-- | What the listening thread heard.
data Heard
  = -- | a message of the channel: its topic, its body and its counter
    Message !ZmqMessage
  | -- | a new connection to the channel, at an address: what came before
    -- is unknown
    Linked !String
  | -- | the connection ended, or could not be made, with where the
    -- indexer stands then
    Unlinked !Stage

-- | What the next wake of the loop does.
data Phase
  = -- | it follows the messages
    Messages
  | -- | it reads the list of the mempool
    Reload
  | -- | it reads the transactions of a list of the mempool, whose block
    -- the loop was given
    Install !Snapshot

-- | What the indexer keeps of the chain and the mempool, as the follower
-- of the node reads it and changes it: the layers of the whole index
-- ('wholeIndex'), or the state of another mode that follows the same node
-- in another way. @s@ is a value of that state, which a question takes
-- whole.
--
-- The follower of the node talks to the node: it hears the
-- notifications, reads the lists of the mempool and the transactions
-- that they name, and gives the loop the blocks to follow. A keeper keeps
-- the state, and makes each change of the mempool from the bytes and the
-- times that the node gave: the whole index finds the outputs that they
-- spend in its own files, where another mode may ask the node.
--
-- What a keeper must guarantee:
--
-- * Every call comes from the one thread that runs the wakes of the
--   loop, those of the t'Timing' that 'withNodeTiming' gives, between
--   the follows of blocks: never two at once, and none while the loop
--   follows a block.
-- * 'current' and 'holding' do not wait: they take the state of now.
--   The other functions of the state are pure, on that value.
-- * 'holdsBlock' is exact, and so is @tipHoldsTx@ for every block above
--   the settled ones. A transaction that a block of the tip holds,
--   wrongly told absent, is asked of the node: when the node took that
--   block off its chain, the transaction joins the mempool while the tip
--   still holds it, and an answer counts it twice until the loop follows
--   the change.
-- * The four changes of the mempool may wait: the whole index's take the
--   lock of its follower, which a fold or a join beside the calls holds
--   while it opens and publishes a new index, and read its files. Each
--   publishes the state that it made before it returns, so that the next
--   'current' has it. They come in the order of the node: 'makeChanges'
--   in the order of the channel @sequence@; 'replaceMempool' once the
--   loop was given the best block of the list, which it may not have
--   followed; 'mendMempool' only when the best block of the state is the
--   block of the list.
--
-- A record of functions, passed once, at the start, and kept by the link
-- of the loop: the calls through it are calls of functions that GHC does
-- not know, a few at each run of the node's changes, beside the RPC
-- request of that run. The type of the state is a parameter with no
-- class, so the module is compiled once for every keeper.
data Keeper s = Keeper
  { -- | the state that a new question takes now
    current :: IO s,
    -- | runs an action on the state of now, with the files that it reads
    -- held open while the action runs
    holding :: forall a. (s -> IO a) -> IO a,
    -- | whether the chain of a state holds the block of a hash
    holdsBlock :: s -> BlockHash -> Bool,
    -- | the best block of a state
    bestBlock :: s -> BlockHash,
    -- | whether a block above the settled blocks of a state holds the
    -- transaction of an id
    tipHoldsTx :: s -> TxHash -> Bool,
    -- | the mempool of a state
    mempoolOf :: s -> Mempool,
    -- | Makes changes of the channel @sequence@, in their order, given
    -- the ids of the transactions that came and what the node gave of
    -- each: its bytes and the second it came, or 'Nothing' when it no
    -- longer had it. Says why it could not, if it could not.
    makeChanges :: [Change] -> [TxHash] -> [Maybe (ByteString, Word64)] -> IO (Maybe String),
    -- | Adds transactions that hints named, given their ids and what the
    -- node gave of each, as 'makeChanges'.
    addTxs :: [TxHash] -> [Maybe (ByteString, Word64)] -> IO (Maybe String),
    -- | Makes the transactions of a whole list of the node's mempool, by
    -- their ids, the mempool, and gives it with the count of those that
    -- could not join it.
    replaceMempool :: Map TxHash (ByteString, Word64) -> IO (Mempool, Int),
    -- | Takes out of the mempool the transactions that a comparison with
    -- the node's list found gone, adds those that it found missing, and
    -- gives the mempool as 'replaceMempool'.
    mendMempool :: [TxHash] -> Map TxHash (ByteString, Word64) -> IO (Mempool, Int)
  }

-- | Runs an action on the state of a keeper now, with its files held
-- ('holding'): a dot cannot select a field of a polymorphic type.
holdingState :: Keeper s -> (s -> IO a) -> IO a
holdingState Keeper {holding} = holding

-- | The keeper of the whole index, given a log and the node: the layers
-- of a follower, whose mempool takes the outputs that it spends from the
-- transactions that came, the mempool, and then the files of the index
-- ('Haskoin.Indexer.Layers.coinsOf').
wholeIndex :: (String -> IO ()) -> Node -> Follower -> Keeper Layers
wholeIndex logLine node follower =
  Keeper
    { current = readLayers follower,
      holding = withLayers follower,
      holdsBlock = \layers hash -> isJust ((confirmed layers).heightOfHash hash),
      bestBlock = \layers -> tipHash layers.tip,
      tipHoldsTx = \layers -> tipHoldsTx layers.tip,
      mempoolOf = \layers -> layers.mempool,
      makeChanges = \changes added entries -> joinMembers follower node added entries (`applyChanges` changes),
      addTxs = \txids entries -> joinMembers follower node txids entries addMembers,
      replaceMempool = \entries -> do
        made@(mempool, _) <- withLayers follower $ \layers -> loadMempool logLine node.network layers entries
        changeMempool follower (const mempool)
        pure made,
      mendMempool = \gone entries -> do
        made@(mempool, _) <- withLayers follower $ \layers -> loadInto logLine layers (foldl' (flip removeTx) layers.mempool gone) entries
        changeMempool follower (const mempool)
        pure made
    }

-- | The link of the loop to the node, from one wake to the next.
data Link s = Link
  { logLine :: !(String -> IO ()),
    node :: !Node,
    keeper :: !(Keeper s),
    queue :: !(TQueue Heard),
    -- | whether the channel is heard
    linked :: !(IORef Bool),
    -- | the counter of the last message heard since the connection
    counter :: !(IORef (Maybe Word32)),
    -- | the sequence of the mempool that the last list was read at
    listedAt :: !(IORef Word64),
    phase :: !(IORef Phase),
    -- | the last block given to the loop, for a retry
    named :: !(IORef (Maybe BlockHash)),
    -- | whether the next wake retries the last block
    retry :: !(IORef Bool)
  }

-- | Runs an action with the timing of the loop of a follower that the
-- node gives, given a log and the keeper of what the loop follows: see
-- the head of the module. The threads that listen to the node end with
-- the action. The action ends early when the node names itself a program
-- of another chain than the network, with the sentence that refuses it
-- ('wrongClient').
withNodeTiming :: (String -> IO ()) -> Node -> Keeper s -> (Timing -> IO a) -> IO (Either String a)
withNodeTiming logLine node keeper action = do
  queue <- newTQueueIO
  wakes <- case node.client.way of
    SequenceWay -> do
      link <- Link logLine node keeper queue <$> newIORef False <*> newIORef Nothing <*> newIORef 0 <*> newIORef Messages <*> newIORef Nothing <*> newIORef False
      pure (wake link, link.retry)
    HintsWay -> do
      hinted <- newHinted logLine node keeper queue
      pure (wakeHinted hinted, hinted.retry)
  withAsync (listen logLine node queue) $ \_ ->
    race (watchFacts logLine node node.version Nothing) $
      action Timing {wake = fst wakes, pause = writeIORef (snd wakes) True >> seconds retrySeconds}

-- | The next block for the loop to follow: see the head of the module.
wake :: Link s -> IO (Maybe BlockHash)
wake link =
  readIORef link.retry >>= \case
    True -> writeIORef link.retry False >> readIORef link.named
    False ->
      readIORef link.phase >>= \case
        Install snapshot -> install link snapshot >> wake link
        Reload -> do
          drain link
          readIORef link.phase >>= \case
            Reload -> reload link
            _ -> step link []
        Messages -> step link []

-- | Gives the loop a block to follow, and keeps it for a retry.
give :: Link s -> Maybe BlockHash -> IO (Maybe BlockHash)
give link hash = writeIORef link.named hash >> pure hash

-- | Reads the messages up to the next change of the chain, and makes the
-- changes of the mempool before it, given those read and not made yet,
-- the last first.
step :: Link s -> [Change] -> IO (Maybe BlockHash)
step link buffered = do
  heard <- if length buffered >= loadSize then pure Nothing else next link (null buffered)
  case heard of
    Nothing
      | null buffered -> give link . either (const Nothing) Just =<< bestBlockHash link.node.rpc
      | otherwise -> made (step link [])
    Just (Unlinked stage) -> made $ do
      writeIORef link.linked False
      setStage link stage
      step link []
    Just (Linked address) -> do
      writeIORef link.linked True
      writeIORef link.counter Nothing
      link.logLine ("The indexer hears the node at " <> address <> ", and reads its whole mempool.")
      reload link
    Just (Message message) -> do
      before <- atomicModifyIORef' link.counter (\previous -> (Just message.counter, previous))
      listedAt <- readIORef link.listedAt
      case meaningOf listedAt before message.counter message.body of
        Lost why -> lost link why
        Known -> step link buffered
        Apply (Connected hash) -> made $ do
          held <- holdingState link.keeper (\state -> pure (link.keeper.holdsBlock state hash))
          if held then step link [] else give link (Just hash)
        Apply (Disconnected _) -> made $ bestBlockHash link.node.rpc >>= either (lost link . rpcReason link) (give link . Just)
        Apply change -> step link (change : buffered)
  where
    made continue = applyRun link (reverse buffered) >>= maybe continue (lost link)

-- | The next thing heard: at once, or 'Nothing', when there are changes to
-- make; else what comes, waiting for it, and for 'followSeconds' at most
-- while the channel is not heard.
next :: Link s -> Bool -> IO (Maybe Heard)
next link idle = do
  linked <- readIORef link.linked
  case (idle, linked) of
    (False, _) -> atomically (tryReadTQueue link.queue)
    (True, True) -> Just <$> atomically (readTQueue link.queue)
    (True, False) -> do
      late <- registerDelay (followSeconds * 1000000)
      atomically ((Just <$> readTQueue link.queue) `orElse` (readTVar late >>= check >> pure Nothing))

-- | Takes what waits in the queue before the mempool is read whole: the
-- list holds the changes of the messages, and only the connection
-- matters.
drain :: Link s -> IO ()
drain link = mapM_ take' =<< atomically (flushTQueue link.queue)
  where
    take' = \case
      Message _ -> pure ()
      Linked _ -> writeIORef link.linked True >> writeIORef link.counter Nothing >> writeIORef link.phase Reload
      Unlinked stage -> writeIORef link.linked False >> writeIORef link.phase Messages >> setStage link stage

-- | Says why the mempool is read whole again, and reads its list. The
-- reason may be a sentence of the RPC, which ends with its own period.
lost :: Link s -> String -> IO (Maybe BlockHash)
lost link why = do
  link.logLine ("The indexer reads the node's whole mempool again: " <> why <> (if "." `isSuffixOf` why then "" else "."))
  reload link

-- | Reads the list of the mempool and its block, and gives the loop the
-- block first; or no block when the RPC does not answer, when the whole
-- index follows the node's files.
reload :: Link s -> IO (Maybe BlockHash)
reload link = do
  writeIORef link.phase Reload
  setStage link (Loading 0 0)
  listed link.node.rpc (mempoolSnapshot link.node.rpc) >>= \case
    Right (best, snapshot) -> writeIORef link.phase (Install snapshot) >> give link (Just best)
    Left failure -> do
      setStage link (NoRpc (rpcReason link failure))
      seconds followSeconds
      give link Nothing

-- | Reads the transactions of a list of the mempool, and makes them the
-- mempool layer: see the head of the module.
install :: Link s -> Snapshot -> IO ()
install link snapshot = do
  let total = length snapshot.txids
  setStage link (Loading 0 total)
  readEntries (mempoolEntries link.node.rpc) (\count -> setStage link (Loading count total)) snapshot.txids >>= \case
    Left failure -> do
      link.logLine ("The transactions of the node's mempool could not be read, and are read again in " <> show followSeconds <> " seconds: " <> rpcReason link failure)
      writeIORef link.phase Reload
      seconds followSeconds
    Right entries -> do
      (mempool, held) <- link.keeper.replaceMempool entries
      updateState link (\now -> NodeState {stage = now.stage, facts = now.facts, held})
      writeIORef link.listedAt snapshot.sequence
      writeIORef link.phase Messages
      setStage link Following
      link.logLine (mempoolNews mempool held)

-- | The line that says that the indexer has read the node's whole
-- mempool, given the mempool and the count of the transactions that spend
-- outputs that it does not have.
mempoolNews :: Mempool -> Int -> String
mempoolNews mempool held =
  "The indexer has the node's mempool: "
    <> show (mempoolSize mempool)
    <> (if mempoolSize mempool == 1 then " transaction" else " transactions")
    <> (if held > 0 then ", and " <> show held <> (if held == 1 then " that spends" else " that spend") <> " outputs that it does not have." else ".")

-- | Makes changes of the mempool, with the transactions that came read
-- from the node, or says why it could not.
applyRun :: Link s -> [Change] -> IO (Maybe String)
applyRun link changes
  | null changes = pure Nothing
  | otherwise =
      mempoolEntries link.node.rpc added >>= \case
        Left failure -> pure (Just ("the RPC of the node did not give the transactions that came: " <> rpcReason link failure))
        Right entries -> link.keeper.makeChanges changes added entries
  where
    added = [txid | Added txid _ <- changes]

-- | Changes the mempool of the whole index with the transactions that the
-- node gave of ids, with the outputs that they spend, given how the
-- change takes them; or says why it could not. A transaction that the
-- node did not give, or that spends an output found nowhere, is not
-- taken: the second is counted as held.
joinMembers :: Follower -> Node -> [TxHash] -> [Maybe (ByteString, Word64)] -> (Map TxHash (Tx, Member) -> Mempool -> Mempool) -> IO (Maybe String)
joinMembers follower node txids entries change = do
  let received = Map.fromList [(txid, entry) | (txid, Just entry) <- zip txids entries]
  found <- withLayers follower $ \layers -> runLookup (membersOf layers (cameOf received) received)
  case found of
    Left failure -> pure (Just ("the outputs that new transactions spend could not be read: " <> describeFailure failure))
    Right (members, held) -> do
      changeMempool follower (change members)
      when (held > 0) $ updateNodeState node (\now -> NodeState {stage = now.stage, facts = now.facts, held = now.held + held})
      pure Nothing

-- | The mempool after changes, in their order, given the transactions that
-- may join it, by their ids: one that is not given does not join it, and
-- the removal of one that it does not hold changes nothing.
applyChanges :: Map TxHash (Tx, Member) -> [Change] -> Mempool -> Mempool
applyChanges members changes mempool = foldl' apply mempool changes
  where
    apply pool = \case
      Added txid _ -> maybe pool (\(tx, member) -> addTx txid tx member pool) (Map.lookup txid members)
      Removed txid _ -> removeTx txid pool
      _ -> pool

-- | Changes what the indexer knows of its node.
updateState :: Link s -> (NodeState -> NodeState) -> IO ()
updateState link = updateNodeState link.node

-- | Changes what the indexer knows of a node.
updateNodeState :: Node -> (NodeState -> NodeState) -> IO ()
updateNodeState node change = atomically (modifyTVar' node.state change)

-- | Sets where the indexer stands with its node, and logs a trouble when
-- it begins.
setStage :: Link s -> Stage -> IO ()
setStage link = setNodeStage link.logLine link.node

-- | Sets where the indexer stands with a node, and logs a trouble when it
-- begins, given a log.
setNodeStage :: (String -> IO ()) -> Node -> Stage -> IO ()
setNodeStage logLine node stage = do
  before <- atomically $ do
    now <- readTVar node.state
    writeTVar node.state NodeState {stage, facts = now.facts, held = now.held}
    pure now.stage
  when (trouble stage && before /= stage) $ logLine (describeStage node.blocksFrom stage)

-- | Transactions of the node's mempool, by their ids, read with a request
-- 'loadSize' at a time and 'loadsAtOnce' requests at once, and told how
-- many are read so far as they are: a transaction that the node no longer
-- has is left out.
readEntries :: ([TxHash] -> IO (Either RpcFailure [Maybe (ByteString, Word64)])) -> (Int -> IO ()) -> [TxHash] -> IO (Either RpcFailure (Map TxHash (ByteString, Word64)))
readEntries request told txids = do
  done <- newIORef 0
  parts <- pooled loadsAtOnce (chunksOf loadSize txids) $ \part -> do
    got <- request part
    count <- atomicModifyIORef' done (\before -> (before + length part, before + length part))
    told count
    pure (zip part <$> got)
  pure ((\read' -> Map.fromList [(txid, entry) | (txid, Just entry) <- concat read']) <$> sequence parts)

-- | A sentence that says why a request to the RPC gave no answer.
rpcReason :: Link s -> RpcFailure -> String
rpcReason link = describeRpcFailure (rpcAddress link.node.rpc)

-- | The list of the mempool of the node that a request gives, and its
-- best block, which two reads of the best block around the list agree on:
-- tried 5 times, and then the last best block is taken.
listed :: Rpc -> IO (Either RpcFailure a) -> IO (Either RpcFailure (BlockHash, a))
listed rpc request = go (5 :: Int)
  where
    go tries = do
      before <- bestBlockHash rpc
      snapshot <- request
      after <- bestBlockHash rpc
      case (,,) <$> before <*> snapshot <*> after of
        Left failure -> pure (Left failure)
        Right (best, list, again)
          | best == again || tries <= 1 -> pure (Right (again, list))
          | otherwise -> go (tries - 1)

-- | A transaction that the node gave, as the mempool layer keeps it but
-- for the outputs that it spends: its bytes, where its outputs start in
-- them, and the second that it entered the mempool.
data Came = Came
  { raw :: !ShortByteString,
    starts :: !OutputStarts,
    time :: !Word64
  }

-- | The transactions that the node gave, each walked once for where its
-- outputs start; one whose bytes are not one whole transaction is left out
-- ('outputStarts').
cameOf :: Map TxHash (ByteString, Word64) -> Map TxHash Came
cameOf = Map.mapMaybe (\(bytes, time) -> let raw = toShort bytes in (\starts -> Came {raw, starts, time}) <$> outputStarts raw)

-- | The transactions of a part of those that the node gave that can join
-- the mempool, by their ids, and the count of those that cannot: an
-- output that they spend was found nowhere. The outputs are found among
-- all the transactions that came, read in their bytes, then in the
-- layers ('coinsOf'). A transaction whose bytes are not one whole
-- transaction is left out, and not counted: it is not in the transactions
-- that came, and it does not decode, as 'outputStarts' and the decode
-- agree.
membersOf :: Layers -> Map TxHash Came -> Map TxHash (ByteString, Word64) -> Lookup (Map TxHash (Tx, Member), Int)
membersOf layers came part = do
  let decoded = Map.mapMaybeWithKey (\txid (bytes, _) -> Map.lookup txid came >>= \one -> (,one) <$> either (const Nothing) Just (decodeTx bytes)) part
      given outpoint = Map.lookup outpoint.hash came >>= \one -> outputIn one.raw one.starts outpoint.index
  coins <- coinsOf layers given (map fst (Map.elems decoded))
  let members = Map.mapMaybe (uncurry (memberOf coins)) decoded
  pure (members, Map.size decoded - Map.size members)

-- | A transaction as the mempool layer keeps it, when every output that it
-- spends was found.
memberOf :: Map OutPoint Coin -> Tx -> Came -> Maybe (Tx, Member)
memberOf coins tx one = do
  spent <- mapM (\input -> Map.lookup input.outpoint coins) tx.inputs
  pure (tx, Member {raw = one.raw, starts = one.starts, time = one.time, coins = spent})

-- | The mempool layer of the transactions of a list of the node's
-- mempool, by their ids, with the count of those that spend an output
-- found nowhere. The outputs that they spend are found among them first,
-- then in the chain of the layers: the mempool of the layers is the one
-- that the list replaces. The transactions are decoded 'loadSize' at a
-- time, so that only those are decoded at once; their bytes and where
-- their outputs start are kept for all, as the layer keeps them.
loadMempool :: (String -> IO ()) -> Network -> Layers -> Map TxHash (ByteString, Word64) -> IO (Mempool, Int)
loadMempool logLine network layers = loadInto logLine layers (emptyMempool network)

-- | A mempool with more transactions that the node gave, by their ids,
-- as 'loadMempool' reads them, with the count of those that spend an
-- output found nowhere: the outputs that they spend are found among them,
-- then in the mempool, then in the chain of the layers.
loadInto :: (String -> IO ()) -> Layers -> Mempool -> Map TxHash (ByteString, Word64) -> IO (Mempool, Int)
loadInto logLine layers start entries = go start 0 (chunksOf loadSize (Map.toList entries))
  where
    chain = Layers {settled = layers.settled, tip = layers.tip, mempool = start}
    came = cameOf entries
    go mempool held [] = pure (mempool, held)
    go mempool held (part : rest) =
      runLookup (membersOf chain came (Map.fromList part)) >>= \case
        Left failure -> do
          logLine ("The outputs that transactions of the mempool spend could not be read: " <> describeFailure failure)
          go mempool (held + length part) rest
        Right (members, notJoined) -> go (addMembers members mempool) (held + notJoined) rest

-- | A mempool with more transactions, by their ids.
addMembers :: Map TxHash (Tx, Member) -> Mempool -> Mempool
addMembers members mempool = Map.foldlWithKey' (\pool txid (tx, member) -> addTx txid tx member pool) mempool members

-- | The transactions that a request asks the node for: 500. A request of
-- 500 transactions and their entries is about 300 kB to answer on
-- mainnet, and a list of 300,000 takes 600 requests.
loadSize :: Int
loadSize = 500

-- | The requests of transactions that are sent at once when the mempool is
-- read whole: 4, the threads that Bitcoin Core gives its RPC by default.
loadsAtOnce :: Int
loadsAtOnce = 4

-- | Lists of so many items, the last one shorter.
chunksOf :: Int -> [a] -> [[a]]
chunksOf size items = case splitAt size items of
  ([], _) -> []
  (part, rest) -> part : chunksOf size rest

-- | The seconds between two comparisons of the mempool with the node's,
-- beside those after each block: 30, a fixed value. See the head of the
-- module.
compareSeconds :: Int
compareSeconds = 30

-- | Why the indexer compares its whole mempool with the node's, which
-- decides what @\/health@ says meanwhile ('showsLoading').
data Cause
  = -- | what the node said before is unknown: at a connection to its
    -- notifications, from an empty mempool at the first; when its RPC
    -- answers again after a failure, which dropped what was heard; and
    -- when transactions that hints named could not join
    Unknown
  | -- | a message was lost: on a busy day, at each block of more
    -- transactions than the node keeps messages (see the head of the
    -- module)
    Gap
  | -- | its turn: after a change of the best block of the layers, every
    -- 'compareSeconds', or for more unknown transactions than 'loadSize'
    -- at once
    Turn
  deriving (Eq, Show)

-- | Whether a comparison shows in the stage as a mempool being read
-- ('Loading'), once the node gave its list, so that @\/health@ fails
-- until it ends, given why it runs and where the indexer stands without
-- the notifications, if they are not heard: only after what the node
-- said became unknown, while the notifications are heard. Else the stage
-- stays: it is well, or it says already that the notifications are not
-- heard, and a comparison does not make the log say it again.
showsLoading :: Cause -> Maybe Stage -> Bool
showsLoading cause unheard = cause == Unknown && isNothing unheard

-- | The line of the log at the first lost message since the indexer
-- connected to the node's notifications. The later ones say nothing.
gapNews :: String
gapNews = "Messages of the node were lost, and the indexer compares its whole mempool with the node's. The node keeps 1,000 messages at most, so this is expected at each block of more than 1,000 transactions: the log does not say it again until the indexer connects to the node again."

-- | What the next wake of the hints way does.
data Pending
  = -- | it hears the node's messages, and compares the mempools when the
    -- time comes or the best block of the layers changed
    Hearing
  | -- | it compares the mempools, for a cause
    Comparing !Cause
  | -- | it applies a list of the node's mempool, which came with the best
    -- block that the loop was given, once the layers have that block
    Listed !Cause !BlockHash ![TxHash]

-- | The link of the loop to a node that the hints way follows, from one
-- wake to the next.
data Hinted s = Hinted
  { logLine :: !(String -> IO ()),
    node :: !Node,
    keeper :: !(Keeper s),
    queue :: !(TQueue Heard),
    -- | 'Nothing' while the notifications are heard, else where the
    -- indexer stands without them
    unheard :: !(IORef (Maybe Stage)),
    counters :: !(IORef Counters),
    pending :: !(IORef Pending),
    -- | the best block of the layers when the mempools were last compared
    compared :: !(IORef (Maybe BlockHash)),
    -- | when the next comparison falls due, in seconds of the monotonic
    -- clock
    due :: !(IORef Double),
    -- | whether the log said 'gapNews' since the connection
    gapSaid :: !(IORef Bool),
    -- | the last block given to the loop, for a retry
    named :: !(IORef (Maybe BlockHash)),
    -- | whether the next wake retries the last block
    retry :: !(IORef Bool)
  }

-- | The link of the hints way, before anything is heard: the first wake
-- compares the mempools, which loads the node's.
newHinted :: (String -> IO ()) -> Node -> Keeper s -> TQueue Heard -> IO (Hinted s)
newHinted logLine node keeper queue =
  Hinted logLine node keeper queue
    <$> newIORef (Just Starting)
    <*> newIORef Map.empty
    <*> newIORef Hearing
    <*> newIORef Nothing
    <*> newIORef 0
    <*> newIORef False
    <*> newIORef Nothing
    <*> newIORef False

-- | The next block for the loop to follow, in the hints way: see the head
-- of the module.
wakeHinted :: Hinted s -> IO (Maybe BlockHash)
wakeHinted hinted =
  readIORef hinted.retry >>= \case
    True -> writeIORef hinted.retry False >> readIORef hinted.named
    False -> do
      best <- layersBest hinted
      readIORef hinted.pending >>= \case
        Listed cause at txids
          | at == best -> applyListed hinted cause at txids >>= maybe (wakeHinted hinted) (unanswered hinted)
          | otherwise -> compareNow hinted cause
        Comparing cause -> compareNow hinted cause
        Hearing -> do
          compared <- readIORef hinted.compared
          due <- isDue hinted
          if compared /= Just best || due then compareNow hinted Turn else hear hinted

-- | Gives the loop a block to follow, and keeps it for a retry.
giveHinted :: Hinted s -> Maybe BlockHash -> IO (Maybe BlockHash)
giveHinted hinted hash = writeIORef hinted.named hash >> pure hash

-- | The best block of the layers.
layersBest :: Hinted s -> IO BlockHash
layersBest hinted = hinted.keeper.bestBlock <$> hinted.keeper.current

-- | Whether the next comparison falls due now.
isDue :: Hinted s -> IO Bool
isDue hinted = (>=) <$> getMonotonicTime <*> readIORef hinted.due

-- | Reads the list of the node's mempool and its best block, for a cause,
-- and applies it when the layers have that block; else gives the loop
-- the block first, and applies the list at the next wake. The stage
-- stays as it is until the node gives its list: a node that does not
-- answer keeps its stage, which the log does not say again.
compareNow :: Hinted s -> Cause -> IO (Maybe BlockHash)
compareNow hinted cause =
  listed hinted.node.rpc (mempoolIds hinted.node.rpc) >>= \case
    Left failure -> unanswered hinted failure
    Right (at, txids) -> do
      writeIORef hinted.pending (Listed cause at txids)
      best <- layersBest hinted
      if at == best then wakeHinted hinted else giveHinted hinted (Just at)

-- | Applies a list of the node's mempool, read for a cause, to the
-- mempool layer, whose chain ends at the block of the list
-- ('compareWith'), or gives the failure of the RPC.
applyListed :: Hinted s -> Cause -> BlockHash -> [TxHash] -> IO (Maybe RpcFailure)
applyListed hinted cause at txids = do
  comparison <- (\state -> compareWith (hinted.keeper.tipHoldsTx state) txids (hinted.keeper.mempoolOf state)) <$> hinted.keeper.current
  loading <- showsLoading cause <$> readIORef hinted.unheard
  let total = length comparison.missing
      told count = when loading $ setNodeStage hinted.logLine hinted.node (Loading count total)
  told 0
  readEntries (mempoolEntriesFirst hinted.node.rpc) told comparison.missing >>= \case
    Left failure -> pure (Just failure)
    Right entries -> do
      (mempool, held) <- hinted.keeper.mendMempool comparison.gone entries
      updateNodeState hinted.node (\now -> NodeState {stage = now.stage, facts = now.facts, held})
      writeIORef hinted.compared (Just at)
      writeIORef hinted.due . (+ fromIntegral compareSeconds) =<< getMonotonicTime
      writeIORef hinted.pending Hearing
      setNodeStage hinted.logLine hinted.node . fromMaybe Following =<< readIORef hinted.unheard
      when (cause == Unknown) $ hinted.logLine (mempoolNews mempool held)
      pure Nothing

-- | Hears what the node says, until a block to follow or a comparison: see
-- the head of the module.
hear :: Hinted s -> IO (Maybe BlockHash)
hear hinted = do
  heard <- waitHeard hinted
  linkedAgain <- or <$> mapM (connection hinted) heard
  -- The messages since the last connection: those before it are of
  -- another one, which the comparison after a connection covers
  let messages = reverse [message | Message message <- takeWhile (not . isLinked) (reverse heard)]
  before <- if linkedAgain then pure Map.empty else readIORef hinted.counters
  let (counters, hints) = hintsOf before messages
  writeIORef hinted.counters counters
  state <- hinted.keeper.current
  if
    | linkedAgain -> compareNow hinted Unknown
    | null heard -> isDue hinted >>= \due -> if due then wakeHinted hinted else followBest hinted
    | otherwise -> case heedOf (hinted.keeper.holdsBlock state) hints of
        CompareAfterLoss -> noteGap >> compareNow hinted Gap
        FollowFirst hash -> giveHinted hinted (Just hash)
        LookAt txids -> lookUp hinted txids
  where
    isLinked = \case
      Linked _ -> True
      _ -> False
    noteGap = do
      said <- readIORef hinted.gapSaid
      unless said $ hinted.logLine gapNews >> writeIORef hinted.gapSaid True

-- | Everything that the listening thread heard: what waits, after a wait
-- for the first item until the next comparison falls due, and for
-- 'followSeconds' at most while the notifications are not heard. Nothing,
-- when the time came first.
waitHeard :: Hinted s -> IO [Heard]
waitHeard hinted = do
  left <- (-) <$> readIORef hinted.due <*> getMonotonicTime
  unheard <- isJust <$> readIORef hinted.unheard
  let wait = if unheard then min left (fromIntegral followSeconds) else left
  late <- registerDelay (max 0 (ceiling (wait * 1000000)))
  first' <- atomically ((Just <$> readTQueue hinted.queue) `orElse` (readTVar late >>= check >> pure Nothing))
  rest <- atomically (flushTQueue hinted.queue)
  pure (maybe rest (: rest) first')

-- | Takes what the listening thread says of the connection, and tells
-- whether it is a new one.
connection :: Hinted s -> Heard -> IO Bool
connection hinted = \case
  Linked address -> do
    writeIORef hinted.unheard Nothing
    writeIORef hinted.gapSaid False
    hinted.logLine ("The indexer hears the node at " <> address <> ", and compares its whole mempool with the node's.")
    pure True
  Unlinked stage -> do
    writeIORef hinted.unheard (Just stage)
    setNodeStage hinted.logLine hinted.node stage
    pure False
  Message _ -> pure False

-- | Looks at the transactions that hints named: those that the layers do
-- not have ('unknownOf') are asked of the node, and join the mempool if it
-- has them; more than 'loadSize' make a comparison instead, which asks
-- the node for its list first. A transaction of a block of the tip layer
-- says that the node may have disconnected that block, which no
-- @hashblock@ says: the RPC names the node's best block, which the loop
-- follows first when the layers do not end there.
lookUp :: Hinted s -> [TxHash] -> IO (Maybe BlockHash)
lookUp hinted txids = do
  state <- keeper.current
  let unknown = unknownOf (\txid -> hasTx (keeper.mempoolOf state) txid || keeper.tipHoldsTx state txid) txids
      ask
        | null unknown = wakeHinted hinted
        | length unknown > loadSize = compareNow hinted Turn
        | otherwise =
            mempoolEntriesFirst hinted.node.rpc unknown >>= \case
              Left failure -> unanswered hinted failure
              Right entries -> keeper.addTxs unknown entries >>= maybe (wakeHinted hinted) (compareAgain hinted)
  if any (keeper.tipHoldsTx state) txids
    then
      bestBlockHash hinted.node.rpc >>= \case
        Left failure | expired failure -> unanswered hinted failure
        Right named | named /= keeper.bestBlock state -> giveHinted hinted (Just named)
        _ -> ask
    else ask
  where
    keeper = hinted.keeper

-- | Says why the transactions that hints named could not join, and
-- compares the whole mempool with the node's, as after a connection.
compareAgain :: Hinted s -> String -> IO (Maybe BlockHash)
compareAgain hinted why = do
  hinted.logLine ("The indexer compares its whole mempool with the node's again: " <> why <> ".")
  compareNow hinted Unknown

-- | Gives the loop the best block that the RPC names, while the
-- notifications are not heard; or no block when the RPC does not answer,
-- when the whole index follows the block of the node's files with the
-- most work.
followBest :: Hinted s -> IO (Maybe BlockHash)
followBest hinted =
  bestBlockHash hinted.node.rpc >>= \case
    Left failure | expired failure -> unanswered hinted failure
    best -> giveHinted hinted (either (const Nothing) Just best)

-- | What the hints way does when the RPC fails. An expired node holds the
-- loop until it answers: the layers stay as they are. Else the indexer
-- wakes the loop every 'followSeconds' meanwhile, with no block, as the
-- way of the channel does. What the listening thread heard meanwhile is
-- dropped, but the connection, so the mempool is compared whole when the
-- RPC answers again, as after a connection ('Unknown').
unanswered :: Hinted s -> RpcFailure -> IO (Maybe BlockHash)
unanswered hinted failure = do
  writeIORef hinted.pending (Comparing Unknown)
  setNodeStage hinted.logLine hinted.node (failedStage hinted.node failure)
  if expired failure
    then frozen
    else do
      seconds followSeconds
      dropHeard
      giveHinted hinted Nothing
  where
    frozen = do
      seconds followSeconds
      dropHeard
      bestBlockHash hinted.node.rpc >>= \case
        Left again | expired again -> frozen
        _ -> wakeHinted hinted
    dropHeard = do
      mapM_ (connection hinted) =<< atomically (flushTQueue hinted.queue)
      writeIORef hinted.counters Map.empty

-- | The ids that hints named that the node is asked for: each once, in
-- their order, but none that the layers have, as told: the mempool layer
-- has it, or a block of the tip layer. A transaction that the mempool has
-- keeps the second it came, and one of a block that left the chain at the
-- node joins with the comparison after the loop follows that change.
unknownOf :: (TxHash -> Bool) -> [TxHash] -> [TxHash]
unknownOf known = go Set.empty
  where
    go _ [] = []
    go seen (txid : rest)
      | txid `Set.member` seen || known txid = go seen rest
      | otherwise = txid : go (Set.insert txid seen) rest

-- | What a list of the node's mempool makes of the mempool layer.
data Comparison = Comparison
  { -- | the ids of the list that the mempool layer does not have, in the
    -- order of the list: to read from the node
    missing :: ![TxHash],
    -- | the transactions of the mempool layer that the list does not
    -- have, with every transaction that spends their outputs, parents
    -- first: to remove
    gone :: ![TxHash]
  }
  deriving (Eq, Show)

-- | What a list of the node's mempool makes of the mempool layer, given
-- whether the chain of the layers holds a transaction: the list is the
-- node's mempool at the best block of the layers, so the chain holds none
-- of it, and one that it holds is not read.
compareWith :: (TxHash -> Bool) -> [TxHash] -> Mempool -> Comparison
compareWith inChain txids mempool =
  Comparison
    { missing = unknownOf (\txid -> hasTx mempool txid || inChain txid) txids,
      gone = descendants [txid | txid <- memberIds mempool, txid `Set.notMember` listedSet] mempool
    }
  where
    listedSet = Set.fromList txids

-- | Listens to the notifications of the node that its way follows, into
-- a queue, and connects again 'followSeconds' after the connection ends:
-- see the head of the module. It sets the stage of a connection that
-- ended at once, given a log, and so writes its line then: the loop reads
-- the queue only at its next wake, which may come after a pause of the
-- follower, and the lines of what the follower did meanwhile would come
-- first. The loop finds the stage set when it reads the end, and writes
-- nothing again.
listen :: (String -> IO ()) -> Node -> TQueue Heard -> IO Void
listen logLine node queue = forever $ do
  zmqNotifications node.rpc >>= \case
    Left failure -> unlinked (failedStage node failure)
    Right published -> case addressOf published of
      Left stage -> unlinked stage
      Right text -> case parseZmqAddress text of
        Left why -> unlinked (NoChannel node.client.way why)
        Right named -> do
          let address = reachableAddress named
              described = describeZmqAddress address
          ended <- trySync (subscribe address topics (seconds' 0.2 >> tell (Linked described)) heard)
          unlinked (NoChannel node.client.way (described <> ": " <> either reasonOf absurd ended))
  where
    -- The topics, and where the node publishes them all, or else where
    -- the indexer stands
    (topics, addressOf) = case node.client.way of
      SequenceWay -> (["sequence"], maybe (Left NoSequence) Right . lookup "pubsequence")
      HintsWay -> (hintTopics, first NoHints . hintsAddress)
    tell = atomically . writeTQueue queue
    heard message = when (message.topic `elem` topics) (tell (Message message))
    unlinked stage = setNodeStage logLine node stage >> tell (Unlinked stage) >> seconds followSeconds
    seconds' :: Double -> IO ()
    seconds' count = threadDelay (round (count * 1000000))
    reasonOf e = case fromException e of
      Just ZmqClosed -> "the node closed the connection"
      Just (ZmqProtocol why) -> why
      Nothing -> displayException e

-- | Asks the node every 10 s for its peers and its best header, for
-- @\/health@, and for its version, given a log and the version that the
-- node gave last: the log warns once of each new version that the
-- indexer is not checked against. Ends with the sentence that refuses a
-- node of a program of another chain, when the node names itself one.
-- Until the node first gives its version, it asks every second: a node
-- whose RPC did not answer at the start may be of the other chain, whose
-- regtest files are those of this one, and the follower ends then before
-- it serves much of that node's mempool and new blocks.
watchFacts :: (String -> IO ()) -> Node -> Maybe NodeVersion -> Maybe Int64 -> IO String
watchFacts logLine node before warned = do
  answer <- askFacts node
  version <- either (const Nothing) Just <$> nodeVersion node.rpc
  case wrongClient (describeRpcAddress (rpcAddress node.rpc)) node.network =<< version of
    Just refusal -> pure refusal
    Nothing -> do
      mapM_ logLine (versionNews node.client before =<< version)
      now <- round <$> getPOSIXTime
      let news = expiryNews node.runBy now (snd =<< answer) warned
      mapM_ (logLine . fst) news
      seconds (if isJust (version <|> before) then 10 else 1)
      watchFacts logLine node (version <|> before) (maybe warned (Just . snd) news)

-- | Asks the node every 10 s for its peers and its best header, for
-- @\/health@, and for nothing else, until it is cancelled: for wallet
-- mode, which reads the node's blocks at its start before it follows the
-- node ('withNodeTiming' then asks them, with the node's version).
watchPeers :: Node -> IO ()
watchPeers node = forever (askFacts node >> seconds 10)

-- | Asks the node for its peers and its best header, and keeps them in
-- its state, or no facts when it does not answer; gives them, with the
-- second that the node's release expires if it names one.
askFacts :: Node -> IO (Maybe (NodeFacts, Maybe Word64))
askFacts node = do
  answer <- either (const Nothing) Just <$> nodeFacts node.rpc
  atomically (modifyTVar' node.state (\now -> NodeState {stage = now.stage, facts = fst <$> answer, held = now.held}))
  pure answer

-- | The line that warns that the node's release of Bitcoin Cash Node
-- expires soon, or has expired, given who runs the node, the second now,
-- the second when it expires, if the node gives one, and the day of the
-- last line: from 30 days before, as the node warns in its own log, one
-- line a day. The day is the count of whole days left, below 0 once the
-- date is past. A node that refuses its calls after that date says
-- nothing more here: its stage says it ('Expired').
expiryNews :: RunBy -> Int64 -> Maybe Word64 -> Maybe Int64 -> Maybe (String, Int64)
expiryNews runBy now expires warned = do
  at <- fromIntegral <$> expires
  let day = (at - now) `div` 86400
  guard (at - now < 30 * 86400 && Just day /= warned)
  pure (line at day, day)
  where
    line at day
      | day >= 0 = "The node's release of Bitcoin Cash Node expires " <> left day <> ", on " <> date at <> ": " <> before <> " After that date the node refuses the calls of the indexer, which then answers from the last state that it saw, and /health fails."
      | otherwise = "The node's release of Bitcoin Cash Node expired on " <> date at <> ", and may be out of consensus with the network" <> after
    -- What to do before the date, and after it
    (before, after) = case runBy of
      RunByUser -> ("update the node before then.", ": update the node.")
      RunByIndexer -> ("before then, give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node.", ". " <> updateAdvice runBy)
    left day
      | day == 0 = "in less than a day"
      | day == 1 = "in 1 day"
      | otherwise = "in " <> show day <> " days"
    date at = formatTime defaultTimeLocale "%Y-%m-%d at %H:%M UTC" (posixSecondsToUTCTime (fromIntegral at))

-- | Waits so many seconds.
seconds :: Int -> IO ()
seconds count = threadDelay (count * 1000000)
