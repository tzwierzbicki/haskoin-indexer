{-# LANGUAGE DuplicateRecordFields #-}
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
-- The node says each change on its ZeroMQ channel @sequence@, in its
-- order ("Haskoin.Indexer.Node.Sequence"), and gives the transactions and
-- the whole mempool by RPC ("Haskoin.Indexer.Node.Rpc").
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
-- follows a block, and it connects again when the connection ends. A
-- third asks the node every 10 s for its peers and its best header, for
-- @\/health@, and for its version, which the log warns of when it changes
-- to one that the indexer is not checked against
-- ("Haskoin.Indexer.Node.Version").
--
-- No timer runs beside the messages: each block comes with its message,
-- and a lost message shows in the counter, after which the whole mempool
-- is read again with the best block of that moment. A timer would only
-- add calls that find nothing, 0.02 to 0.04 s each on mainnet. The timer
-- runs only while the indexer hears nothing from the node: it follows
-- the node's files every 'followSeconds', as the program did before it
-- had a node, with the best block that the RPC names when the RPC
-- answers.
--
-- Nothing is counted twice: a transaction is read from the node when its
-- change is made, after the blocks before it, so one that a block
-- confirmed meanwhile is no longer in the node's mempool, and does not
-- join.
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
module Haskoin.Indexer.Follow.Node
  ( -- * The node
    Node,
    newNode,
    nodeRpc,
    nodeNetwork,

    -- * What the indexer knows of its node
    NodeState (..),
    Stage (..),
    readNodeState,
    describeStage,
    pendingTxs,

    -- * Following it
    withNodeTiming,
    applyChanges,
    loadMempool,
    loadSize,
    loadsAtOnce,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM (TQueue, TVar, atomically, check, flushTQueue, modifyTVar', newTQueueIO, newTVarIO, orElse, readTQueue, readTVar, readTVarIO, registerDelay, tryReadTQueue, writeTQueue, writeTVar)
import Control.Exception (SomeAsyncException, SomeException, displayException, fromException, throwIO, try)
import Control.Monad (forever, when)
import Data.ByteString (ByteString)
import Data.ByteString.Short (ShortByteString, toShort)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isSuffixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Void (Void, absurd)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Follow (Follower, changeMempool, withLayers)
import Haskoin.Indexer.Follow.Loop (Timing (..), followSeconds, retrySeconds)
import Haskoin.Indexer.Layers (Layers (..), coinsOf, confirmed)
import Haskoin.Indexer.Layers.Mempool (Coin, Member (..), Mempool, addTx, emptyMempool, mempoolSize, removeTx)
import Haskoin.Indexer.Layers.Outputs (OutputStarts, outputIn, outputStarts)
import Haskoin.Indexer.Node.BlocksFolder (pooled)
import Haskoin.Indexer.Node.Rpc (NodeFacts, Rpc, RpcFailure, Snapshot (..), bestBlockHash, describeRpcFailure, mempoolEntries, mempoolSnapshot, nodeFacts, nodeVersion, rpcAddress, sequenceAddress)
import Haskoin.Indexer.Node.Version (NodeVersion, versionNews)
import Haskoin.Indexer.Node.Sequence (Change (..), Meaning (..), meaningOf)
import Haskoin.Indexer.Node.Zmq (ZmqError (..), ZmqMessage (..), describeZmqAddress, parseZmqAddress, reachableAddress, subscribe)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Lookup, describeFailure, runLookup)
import Haskoin.Network.Data (Network)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxIn (..), decodeTx)

-- | The node of the indexer: its RPC, and what the indexer knows of it.
data Node = Node
  { network :: !Network,
    rpc :: !Rpc,
    -- | the version that the node gave before the indexer followed it,
    -- which the log warned of already when it had to
    version :: !(Maybe NodeVersion),
    state :: !(TVar NodeState)
  }

-- | The node of a network that answers on an RPC, not followed yet, with
-- the version that it gave at the start of the program, if it answered.
newNode :: Network -> Rpc -> Maybe NodeVersion -> IO Node
newNode network rpc version = Node network rpc version <$> newTVarIO NodeState {stage = Starting, facts = Nothing, held = 0}

-- | The RPC of the node.
nodeRpc :: Node -> Rpc
nodeRpc node = node.rpc

-- | The network of the node.
nodeNetwork :: Node -> Network
nodeNetwork node = node.network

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
  | -- | it publishes no channel @sequence@
    NoSequence
  | -- | its channel cannot be heard, with why
    NoChannel !String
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

-- | A sentence that says where the indexer stands with its node.
describeStage :: Stage -> String
describeStage = \case
  Starting -> "The indexer has not reached its node yet."
  NoRpc why -> why <> " Until it answers, the indexer follows the node's block files every " <> show followSeconds <> " seconds, and its mempool is not kept up to date."
  NoSequence -> "The node publishes no ZeroMQ sequence notifications, which bring the indexer its mempool and its new blocks: add the line zmqpubsequence=tcp://127.0.0.1:28332 to the node's bitcoin.conf, and start the node again. Until then the indexer follows the node's block files every " <> show followSeconds <> " seconds, and has no mempool."
  NoChannel why -> "The sequence notifications of the node cannot be heard: " <> why <> ". The indexer tries again, follows the node's block files every " <> show followSeconds <> " seconds meanwhile, and its mempool is not kept up to date."
  Loading done total -> "The indexer is reading the node's mempool: " <> show done <> " of " <> show total <> " transactions."
  Following -> "The indexer follows the node's mempool and blocks."

-- | Whether a stage is a trouble, which the log says when it begins.
trouble :: Stage -> Bool
trouble = \case
  NoRpc _ -> True
  NoSequence -> True
  NoChannel _ -> True
  _ -> False

-- | What the listening thread heard.
data Heard
  = -- | a message of the channel, with its counter
    Message !Word32 !ByteString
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

-- | The link of the loop to the node, from one wake to the next.
data Link = Link
  { logLine :: !(String -> IO ()),
    node :: !Node,
    follower :: !Follower,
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
-- node gives, given a log: see the head of the module. The threads that
-- listen to the node end with the action.
withNodeTiming :: (String -> IO ()) -> Node -> Follower -> (Timing -> IO a) -> IO a
withNodeTiming logLine node follower action = do
  queue <- newTQueueIO
  link <- Link logLine node follower queue <$> newIORef False <*> newIORef Nothing <*> newIORef 0 <*> newIORef Messages <*> newIORef Nothing <*> newIORef False
  withAsync (listen node queue) $ \_ ->
    withAsync (watchFacts logLine node node.version) $ \_ ->
      action Timing {wake = wake link, pause = writeIORef link.retry True >> seconds retrySeconds}

-- | The next block for the loop to follow: see the head of the module.
wake :: Link -> IO (Maybe BlockHash)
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
give :: Link -> Maybe BlockHash -> IO (Maybe BlockHash)
give link hash = writeIORef link.named hash >> pure hash

-- | Reads the messages up to the next change of the chain, and makes the
-- changes of the mempool before it, given those read and not made yet,
-- the last first.
step :: Link -> [Change] -> IO (Maybe BlockHash)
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
    Just (Message number body) -> do
      before <- atomicModifyIORef' link.counter (\previous -> (Just number, previous))
      listedAt <- readIORef link.listedAt
      case meaningOf listedAt before number body of
        Lost why -> lost link why
        Known -> step link buffered
        Apply (Connected hash) -> made $ do
          held <- withLayers link.follower (\layers -> pure (isJust ((confirmed layers).heightOfHash hash)))
          if held then step link [] else give link (Just hash)
        Apply (Disconnected _) -> made $ bestBlockHash link.node.rpc >>= either (lost link . rpcReason link) (give link . Just)
        Apply change -> step link (change : buffered)
  where
    made continue = applyRun link (reverse buffered) >>= maybe continue (lost link)

-- | The next thing heard: at once, or 'Nothing', when there are changes to
-- make; else what comes, waiting for it, and for 'followSeconds' at most
-- while the channel is not heard.
next :: Link -> Bool -> IO (Maybe Heard)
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
drain :: Link -> IO ()
drain link = mapM_ take' =<< atomically (flushTQueue link.queue)
  where
    take' = \case
      Message _ _ -> pure ()
      Linked _ -> writeIORef link.linked True >> writeIORef link.counter Nothing >> writeIORef link.phase Reload
      Unlinked stage -> writeIORef link.linked False >> writeIORef link.phase Messages >> setStage link stage

-- | Says why the mempool is read whole again, and reads its list. The
-- reason may be a sentence of the RPC, which ends with its own period.
lost :: Link -> String -> IO (Maybe BlockHash)
lost link why = do
  link.logLine ("The indexer reads the node's whole mempool again: " <> why <> (if "." `isSuffixOf` why then "" else "."))
  reload link

-- | Reads the list of the mempool and its block, and gives the loop the
-- block first; or follows the node's files when the RPC does not answer.
reload :: Link -> IO (Maybe BlockHash)
reload link = do
  writeIORef link.phase Reload
  setStage link (Loading 0 0)
  listed link.node.rpc >>= \case
    Right (best, snapshot) -> writeIORef link.phase (Install snapshot) >> give link (Just best)
    Left failure -> do
      setStage link (NoRpc (rpcReason link failure))
      seconds followSeconds
      give link Nothing

-- | Reads the transactions of a list of the mempool, and makes them the
-- mempool layer: see the head of the module.
install :: Link -> Snapshot -> IO ()
install link snapshot = do
  let total = length snapshot.txids
  setStage link (Loading 0 total)
  done <- newIORef 0
  parts <- pooled loadsAtOnce (chunksOf loadSize snapshot.txids) $ \part -> do
    got <- mempoolEntries link.node.rpc part
    count <- atomicModifyIORef' done (\before -> (before + length part, before + length part))
    setStage link (Loading count total)
    pure (zip part <$> got)
  case sequence parts of
    Left failure -> do
      link.logLine ("The transactions of the node's mempool could not be read, and are read again in " <> show followSeconds <> " seconds: " <> rpcReason link failure)
      writeIORef link.phase Reload
      seconds followSeconds
    Right read' -> do
      let entries = Map.fromList [(txid, entry) | (txid, Just entry) <- concat read']
      (mempool, held) <- withLayers link.follower $ \layers -> loadMempool link.logLine link.node.network layers entries
      changeMempool link.follower (const mempool)
      updateState link (\now -> NodeState {stage = now.stage, facts = now.facts, held})
      writeIORef link.listedAt snapshot.sequence
      writeIORef link.phase Messages
      setStage link Following
      link.logLine $
        "The indexer has the node's mempool: "
          <> show (mempoolSize mempool)
          <> " transactions"
          <> (if held > 0 then ", and " <> show held <> " that spend outputs that it does not have." else ".")

-- | Makes changes of the mempool, with the transactions that came read
-- from the node, or says why it could not.
applyRun :: Link -> [Change] -> IO (Maybe String)
applyRun link changes
  | null changes = pure Nothing
  | otherwise =
      mempoolEntries link.node.rpc [txid | Added txid _ <- changes] >>= \case
        Left failure -> pure (Just ("the RPC of the node did not give the transactions that came: " <> rpcReason link failure))
        Right entries -> do
          let received = Map.fromList [(txid, entry) | (txid, Just entry) <- zip [txid | Added txid _ <- changes] entries]
          found <- withLayers link.follower $ \layers -> runLookup (membersOf layers (cameOf received) received)
          case found of
            Left failure -> pure (Just ("the outputs that new transactions spend could not be read: " <> describeFailure failure))
            Right (members, held) -> do
              changeMempool link.follower (applyChanges members changes)
              when (held > 0) $ updateState link (\now -> NodeState {stage = now.stage, facts = now.facts, held = now.held + held})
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
updateState :: Link -> (NodeState -> NodeState) -> IO ()
updateState link change = atomically (modifyTVar' link.node.state change)

-- | Sets where the indexer stands with its node, and logs a trouble when
-- it begins.
setStage :: Link -> Stage -> IO ()
setStage link stage = do
  before <- atomically $ do
    now <- readTVar link.node.state
    writeTVar link.node.state NodeState {stage, facts = now.facts, held = now.held}
    pure now.stage
  when (trouble stage && before /= stage) $ link.logLine (describeStage stage)

-- | A sentence that says why a request to the RPC gave no answer.
rpcReason :: Link -> RpcFailure -> String
rpcReason link = describeRpcFailure (rpcAddress link.node.rpc)

-- | The list of the mempool of the node and its best block, which two
-- reads of the best block around the list agree on: tried 5 times, and
-- then the last best block is taken.
listed :: Rpc -> IO (Either RpcFailure (BlockHash, Snapshot))
listed rpc = go (5 :: Int)
  where
    go tries = do
      before <- bestBlockHash rpc
      snapshot <- mempoolSnapshot rpc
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
loadMempool logLine network layers entries = go (emptyMempool network) 0 (chunksOf loadSize (Map.toList entries))
  where
    chain = Layers {settled = layers.settled, tip = layers.tip, mempool = emptyMempool network}
    came = cameOf entries
    go mempool held [] = pure (mempool, held)
    go mempool held (part : rest) =
      runLookup (membersOf chain came (Map.fromList part)) >>= \case
        Left failure -> do
          logLine ("The outputs that transactions of the mempool spend could not be read: " <> describeFailure failure)
          go mempool (held + length part) rest
        Right (members, notJoined) -> do
          let grown = Map.foldlWithKey' (\pool txid (tx, member) -> addTx txid tx member pool) mempool members
          go grown (held + notJoined) rest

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

-- | Listens to the channel @sequence@ of the node, into a queue, and
-- connects again 'followSeconds' after the connection ends: see the head
-- of the module.
listen :: Node -> TQueue Heard -> IO Void
listen node queue = forever $ do
  sequenceAddress node.rpc >>= \case
    Left failure -> unlinked (NoRpc (describeRpcFailure (rpcAddress node.rpc) failure))
    Right Nothing -> unlinked NoSequence
    Right (Just text) -> case parseZmqAddress text of
      Left why -> unlinked (NoChannel why)
      Right named -> do
        let address = reachableAddress named
            described = describeZmqAddress address
        ended <- trySync (subscribe address ["sequence"] (seconds' 0.2 >> tell (Linked described)) heard)
        unlinked (NoChannel (described <> ": " <> either reasonOf absurd ended))
  where
    tell = atomically . writeTQueue queue
    heard message = when (message.topic == "sequence") (tell (Message message.counter message.body))
    unlinked stage = tell (Unlinked stage) >> seconds followSeconds
    seconds' :: Double -> IO ()
    seconds' count = threadDelay (round (count * 1000000))
    reasonOf e = case fromException e of
      Just ZmqClosed -> "the node closed the connection"
      Just (ZmqProtocol why) -> why
      Nothing -> displayException e

-- | Asks the node every 10 s for its peers and its best header, for
-- @\/health@, and for its version, given a log and the version that the
-- node gave last: the log warns once of each new version that the
-- indexer is not checked against.
watchFacts :: (String -> IO ()) -> Node -> Maybe NodeVersion -> IO Void
watchFacts logLine node before = do
  facts <- either (const Nothing) Just <$> nodeFacts node.rpc
  atomically (modifyTVar' node.state (\now -> NodeState {stage = now.stage, facts, held = now.held}))
  version <- either (const Nothing) Just <$> nodeVersion node.rpc
  mapM_ logLine (versionNews before =<< version)
  seconds 10
  watchFacts logLine node (version <|> before)

-- | Waits so many seconds.
seconds :: Int -> IO ()
seconds count = threadDelay (count * 1000000)

-- | An action, or the exception that it threw, unless the exception came
-- from another thread: a stop is not caught.
trySync :: IO a -> IO (Either SomeException a)
trySync action =
  try action >>= \case
    Left e | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
    other -> pure other
