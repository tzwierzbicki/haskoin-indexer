{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The follower of wallet mode: it drives a wallet index from its node,
-- from an empty folder to the node's best block and then for ever, and
-- gives each state to the answers (@architecture.md@, "Wallet mode").
--
-- == What it does
--
-- 'followWallet' is the one entry. At a start:
--
-- 1. it turns the node's network on, if the mode file says that the
--    indexer turned it off ("Haskoin.Indexer.Wallet.Node.Calls");
-- 2. it decides the kind of the node from the node's own setting
--    ("Haskoin.Indexer.Wallet.Node.Kind"): a node that keeps its blocks,
--    whose journal keeps the folds of the 288 newest blocks, or a node
--    pruned by hand, which it prunes behind its folds; on a node of the
--    user's, it says so once in the log
--    ('Haskoin.Indexer.Wallet.Follow.Course.pruneNotice');
-- 3. it reads the node's chain by height, from the index's newest block
--    to the node's best ("Haskoin.Indexer.Wallet.Follow.Chain"), and
--    waits while the node is behind;
-- 4. it subscribes to the node's notifications, through the follower of
--    the node ("Haskoin.Indexer.Follow.Node"), which then reads the
--    node's whole mempool after the node's best block: the blocks that
--    came during step 3 are read first, then the mempool, then the
--    notifications in their order. Subscribed first, the node's messages
--    would wait unread for the time of a first sync.
--
-- Then each wake of the follower of the node, after the changes of the
-- mempool that it made through the keeper of wallet mode (@keeperOf@),
-- brings the index to the node's best block again. The same order runs
-- after each loss of the notifications: the follower of the node reads
-- the whole mempool again, after the best block.
--
-- It ends when the caller's signal of a stop comes, with the node's
-- network turned on again if the indexer turned it off, or with a
-- failure that lasts, whose sentence it logs and gives to the answers:
-- the folder stays as it is, and the next start goes on from it. A
-- failure that may mend is logged, and tried again after a pause.
--
-- == What the answers read
--
-- The state of the follower, a t'Follower' (the wallet index, the
-- mempool, the node's height and the t'Stage'), is the value of
-- t'Haskoin.Indexer.Wallet.Index.Readers', the readers of the wallet
-- index: an answer runs in 'Haskoin.Indexer.Wallet.Index.withReader' on the
-- state of one moment, whose files stay open until it ends. The follower
-- gives each step's state before the next step that commits
-- ("Haskoin.Indexer.Wallet.Follow.Steps"). The routes of wallet mode
-- read the readers through 'followerSource', which picks in each state
-- what a question reads ("Haskoin.Indexer.Wallet.Follow.Web").
module Haskoin.Indexer.Wallet.Follow
  ( -- * Settings
    FollowSettings (..),
    followSettings,
    NodeAccess (..),

    -- * The entry
    Ended (..),
    describeEnded,
    shareWallet,
    followWallet,
    closeFollower,

    -- * What the answers read
    Follower (..),
    Stage (..),
    describeStage,
    followerSource,
    webPublishedOf,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (forConcurrently, race, withAsync)
import Control.Concurrent.STM (STM, atomically)
import Control.Monad (forM_, replicateM, void)
import Data.ByteString (ByteString)
import Data.IORef (newIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Indexer.Follow.Loop (Timing (..))
import Haskoin.Indexer.Follow.Node (Keeper (..), nodeRpc, nodeRunBy, watchPeers, withNodeTiming)
import Haskoin.Indexer.Follow.Node qualified as Node
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds)
import Haskoin.Indexer.Layers.Mempool (Coin, Mempool)
import Haskoin.Indexer.Node.Rest (chainInfo, restIsOff, spentCoins)
import Haskoin.Indexer.Node.Rest.Client (Connection, closeConnection, defaultSettings, describeFailure, newConnection)
import Haskoin.Indexer.Node.Rpc (Rpc, describeRpcFailure, mempoolEntries, rpcAddress)
import Haskoin.Indexer.Node.Sequence (Change (..))
import Haskoin.Indexer.Wallet.Follow.Chain
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..), describeStage, pruneNotice)
import Haskoin.Indexer.Wallet.Follow.Pool (Pool (..))
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Follow.TipTxids (holdsTxid)
import Haskoin.Indexer.Wallet.Follow.Web (followerSource, webPublishedOf)
import Haskoin.Indexer.Wallet.Index (JournalKeep (..), Point, Readers, Wallet, closeWallet, newReaders, peekReaders, setJournalKeep, walletStore, withReader)
import Haskoin.Indexer.Wallet.Mode.File (Reads (..))
import Haskoin.Indexer.Wallet.Mode.Folder (ModeWriter)
import Haskoin.Indexer.Wallet.Node.Calls (nodeBlocks, turnOnIfOff)
import Haskoin.Indexer.Wallet.Node.Ceiling (Link (..))
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), NodeKind (..), describeKindRefusal, kindOf)
import Haskoin.Indexer.Wallet.Store (storeHeight)
import Haskoin.Network.Data (Network)
import Haskoin.Transaction.Common (OutPoint, TxHash)

-- | The settings of the follower.
data FollowSettings = FollowSettings
  { -- | the connections to the node's REST that read blocks at once, and
    -- look up the outputs that the mempool spends: 4
    connections :: !Int,
    -- | the kinds of address of the network
    kinds :: !AddressKinds,
    -- | the budget and the ceiling of a node that the indexer prunes, in
    -- bytes ('Haskoin.Indexer.Networks.WalletNode')
    budget :: !Word64,
    ceiling :: !Word64,
    -- | the seconds of the pause after a failure that may mend: 60
    retrySeconds :: !Int,
    -- | the seconds between two looks at a node that is behind: 1
    behindSeconds :: !Int,
    -- | Runs before each wake of the follower of the node: nothing. A
    -- test holds it, to hold the handling of the node's notifications
    -- back.
    beforeWake :: IO (),
    -- | the action at each point of a write of the wallet index: nothing;
    -- a test stops there to play a crash
    point :: Point -> IO ()
  }

-- | The settings of the follower, for the kinds of address, the budget
-- and the ceiling of a network.
followSettings :: AddressKinds -> Word64 -> Word64 -> FollowSettings
followSettings kinds budget top =
  FollowSettings {connections = 4, kinds, budget, ceiling = top, retrySeconds = 60, behindSeconds = 1, beforeWake = pure (), point = \_ -> pure ()}

-- | How the follower reaches its node.
data NodeAccess = NodeAccess
  { -- | the node: its RPC, its network, and the way of its notifications
    node :: !Node.Node,
    -- | where its REST answers: the host and the port of its RPC
    restHost :: !String,
    restPort :: !Int,
    -- | the mode file of the index, whose flag says that the indexer
    -- turned the node's network off
    modeWriter :: !ModeWriter
  }

-- | How the follower ended.
data Ended
  = -- | the caller's signal came
    StoppedBySignal
  | -- | a failure that lasts, with its sentence: only the user can go on
    EndedFor !String
  deriving (Eq, Show)

-- | The sentence of an end. A proposal.
describeEnded :: Ended -> String
describeEnded = \case
  StoppedBySignal -> "The wallet index stopped."
  EndedFor why -> why

-- | The readers of a wallet just opened, with an empty mempool: the
-- answers read their value, and 'followWallet' gives it.
shareWallet :: Network -> Wallet -> IO (Readers Follower)
shareWallet network wallet = newReaders (\follower -> follower.wallet) (newFollower network wallet)

-- | Drives the wallet index of the readers' value from its node, giving
-- each state to the readers, until the signal of a stop, or a failure
-- that lasts: see the head of the module. The wallet is the caller's,
-- opened; the follower leaves the files of its last state open for the
-- answers, and the caller closes them once the answers end
-- ('closeFollower').
followWallet :: FollowSettings -> NodeAccess -> Readers Follower -> (String -> IO ()) -> STM () -> IO Ended
followWallet settings access readers logLine stop = do
  let open = newConnection defaultSettings access.restHost access.restPort
  asker <- open
  others <- replicateM (settings.connections - 1) open
  ended <- either (const StoppedBySignal) id <$> race (atomically stop) (run settings access readers logLine asker (asker : others))
  _ <- turnOnIfOff access.modeWriter FirstNode (nodeRpc access.node)
  mapM_ closeConnection (asker : others)
  pure ended

-- | Closes the files of every wallet that the readers were given: after
-- the follower and the last answer.
closeFollower :: Readers Follower -> IO ()
closeFollower readers = peekReaders readers >>= \follower -> closeWallet follower.wallet

-- | The follower, from its start, given the connection that asks the
-- node and every connection: see the head of the module.
run :: FollowSettings -> NodeAccess -> Readers Follower -> (String -> IO ()) -> Connection -> [Connection] -> IO Ended
run settings access readers logLine asker connections = do
  let rpc = nodeRpc access.node
      context = Context {readers, point = settings.point, source = restSource asker settings.kinds, lookups = nodeLookups rpc connections, logLine}
  turnedOn <-
    turnOnIfOff access.modeWriter FirstNode rpc >>= \case
      Right True -> True <$ logLine "The indexer turned the node's network on again: it had turned it off before it stopped."
      _ -> pure False
  start <- currentState context
  ended <-
    nodeKind settings logLine rpc asker start.wallet >>= \case
      Left why -> pure (EndedFor why)
      Right (kind, node) -> do
        mapM_ logLine (pruneNotice (nodeRunBy access.node) kind)
        give context start {wallet = setJournalKeep (if kind == KeepsBlocks then Newest 288 else ToPruneHeight) start.wallet, stage = Syncing}
        stageOf <- newIORef Syncing
        link <- newIORef (newNodeLink (On (if turnedOn then Just node.height else Nothing)))
        let env = Env {context, connections, kinds = settings.kinds, rpc, nodeKind = kind, budget = settings.budget, ceiling = settings.ceiling, modeWriter = access.modeWriter, stageOf, link}
        -- The node's peers and best header for @\/health@ meanwhile
        -- ('Haskoin.Indexer.Web.Health.beforeFollowing')
        withAsync (watchPeers access.node) (\_ -> syncFirst settings env) >>= \case
          Just why -> pure (EndedFor why)
          Nothing -> do
            writeIORef stageOf Following
            -- Given at once: @\/health@ no longer names a first sync
            synced <- currentState context
            give context synced {stage = Following}
            either EndedFor id <$> withNodeTiming logLine access.node (keeperOf env) (followLoop settings env False)
  case ended of
    EndedFor why -> do
      logLine why
      follower <- currentState context
      give context follower {stage = Ended why}
    StoppedBySignal -> pure ()
  pure ended

-- | The kind of the node and its blocks, or why the follower refuses it.
-- Asked again after a pause while the node does not answer.
nodeKind :: FollowSettings -> (String -> IO ()) -> Rpc -> Connection -> Wallet -> IO (Either String (NodeKind, NodeBlocks))
nodeKind settings logLine rpc asker wallet = do
  blocks <- nodeBlocks rpc
  rest <- chainInfo asker
  let height = storeHeight (walletStore wallet)
      folded = if height >= 0 then Just (fromIntegral height) else Nothing
  case (blocks, rest) of
    (Left failure, _) -> again (describeRpcFailure (rpcAddress rpc) failure)
    (_, Left failure) | not (restIsOff failure) -> again ("The node's REST does not answer: " <> describeFailure failure)
    (Right node, _) -> pure (either (Left . describeKindRefusal) (Right . (,node)) (kindOf folded (either (const False) (const True) rest) node))
  where
    again why = do
      logLine why
      pause settings.retrySeconds
      nodeKind settings logLine rpc asker wallet

-- | Steps 3 of the head of the module: the index brought to the node's
-- best block, before the notifications. 'Nothing' at the node's best
-- block, or a failure that lasts.
syncFirst :: FollowSettings -> Env -> IO (Maybe String)
syncFirst settings env =
  guardedCatchUp env >>= \case
    Right () -> do
      follower <- currentState env.context
      case follower.stage of
        NodeBehind _ _ -> pause settings.behindSeconds >> syncFirst settings env
        _ -> pure Nothing
    Left (Retry why) -> env.context.logLine why >> pause settings.retrySeconds >> syncFirst settings env
    Left (Lasting why) -> pure (Just why)

-- | The loop of the follower, on the wakes of the follower of the node:
-- after each, the index is brought to the node's best block, or waits
-- for a node that is behind, which the next block that it connects
-- wakes again. After a failure that may mend, it tries again after a
-- pause. The block that a wake names is not used: the node's best block
-- is read again, which a wake follows anyway.
--
-- While the node is behind, a wake waits 'behindSeconds' first. The
-- follower of the node may wake the loop at once, again and again, then:
-- with the hints of Bitcoin Cash Node, it compares the mempool at each
-- wake until the index stands at the block of the node's list, which a
-- node behind never names; and each comparison names that block, which
-- is a wake. On regtest, that loop called the node's RPC some 2,000
-- times a second. A second still prunes the node soon after each new
-- best block, and sees soon that it is level.
followLoop :: FollowSettings -> Env -> Bool -> Timing -> IO Ended
followLoop settings env retrying timing = do
  woke <-
    if retrying
      then Right () <$ pause settings.retrySeconds
      else settings.beforeWake >> (void <$> guarded timing.wake)
  either (pure . Left . Retry) (const (guardedCatchUp env)) woke >>= \case
    Right () -> do
      follower <- currentState env.context
      case follower.stage of
        NodeBehind _ _ -> pause settings.behindSeconds
        _ -> pure ()
      followLoop settings env False timing
    Left (Retry why) -> env.context.logLine why >> followLoop settings env True timing
    Left (Lasting why) -> pure (EndedFor why)

-- | 'catchUp', with an exception that is not a stop taken as a failure
-- that may mend.
guardedCatchUp :: Env -> IO (Either Halt ())
guardedCatchUp env = either (Left . Retry) id <$> guarded (catchUp env)

-- | Waits for so many seconds.
pause :: Int -> IO ()
pause count = threadDelay (count * 1000000)

-- | The keeper of wallet mode, for the follower of the node: the state is
-- the follower's, and each change of the mempool is a step of
-- "Haskoin.Indexer.Wallet.Follow.Steps", which gives it to the readers.
-- The keeper runs on the thread of the loop, which calls the wakes: no
-- step runs beside another.
--
-- When the window could not move for transactions that came, they wait
-- as pending entries, and are tried again with the next change. A change
-- that failed whole says why, and the follower of the node reads the
-- whole mempool again; a whole list that failed throws, and the next
-- wake reads it again. Either way the state is the last that a part of
-- the change gave.
--
-- 'Haskoin.Indexer.Wallet.Follow.Steps.holdsBlock' says absent for a
-- folded block older than the last one, and for every block while the
-- node is behind, which costs a look at the node's chain and misses
-- nothing: the loop reads the node's best block at each wake whatever
-- the follower of the node names.
keeperOf :: Env -> Keeper Follower
keeperOf env =
  Keeper
    { current = currentState env.context,
      holding = withReader env.context.readers,
      holdsBlock = holdsBlock,
      bestBlock = bestOf,
      tipHoldsTx = \follower -> holdsTxid follower.tipTxids,
      mempoolOf = \follower -> follower.pool.layer,
      makeChanges = \changes added entries -> change env (\context follower -> changesStep context follower changes (given added entries)),
      addTxs = \txids entries -> change env (\context follower -> takeEntries context follower (given txids entries)),
      replaceMempool = \entries -> changeWhole env (\context follower -> replaceStep context follower entries),
      mendMempool = \gone entries -> changeWhole env (\context follower -> mendStep context follower gone entries)
    }
  where
    given txids entries = Map.fromList [(txid, entry) | (txid, Just entry) <- zip txids entries]

-- | Runs a change of the mempool on the state, and logs why transactions
-- wait, if they do; or says why it failed whole.
change :: Env -> (Context -> Follower -> IO (Follower, Maybe String)) -> IO (Maybe String)
change env step = do
  before <- currentState env.context
  guarded (step env.context before) >>= \case
    Left why -> pure (Just ("a change of the mempool failed: " <> why))
    Right (_, why) -> Nothing <$ forM_ why (logWaiting env)

-- | Runs a change of the whole mempool on the state, logs why
-- transactions wait, if they do, and gives the mempool layer and the
-- count of the pending entries.
changeWhole :: Env -> (Context -> Follower -> IO (Follower, Maybe String)) -> IO (Mempool, Int)
changeWhole env step = do
  (after, why) <- currentState env.context >>= step env.context
  forM_ why (logWaiting env)
  pure (after.pool.layer, Map.size after.pool.pending)

-- | Logs why transactions of the mempool wait.
logWaiting :: Env -> String -> IO ()
logWaiting env why = env.context.logLine ("Transactions of the node's mempool wait, and are tried again with the next change: " <> why)

-- | Changes of the channel @sequence@, in their order: the transactions
-- that came, by runs between two removals, and the removals. A
-- transaction that came and left in one run is neither.
changesStep :: Context -> Follower -> [Change] -> Map TxHash (ByteString, Word64) -> IO (Follower, Maybe String)
changesStep context start changes received = go start [] changes
  where
    go follower run' = \case
      [] -> takeEntries context follower (Map.restrictKeys received (setOf run'))
      Added txid _ : rest -> go follower (txid : run') rest
      Removed txid _ : rest
        | txid `elem` run' -> go follower (filter (/= txid) run') rest
        | otherwise -> do
            (taken, _) <- if null run' then pure (follower, Nothing) else takeEntries context follower (Map.restrictKeys received (setOf run'))
            left <- leaveStep context taken [txid]
            go left [] rest
      _ : rest -> go follower run' rest
    setOf = Set.fromList

-- | How the steps ask the node: the spent outputs through REST, with the
-- connections at once, and the mempool entries through the RPC.
nodeLookups :: Rpc -> [Connection] -> Lookups
nodeLookups rpc connections = Lookups {coins, stillHeld}
  where
    coins :: [OutPoint] -> IO (Either String (Map OutPoint Coin))
    coins [] = pure (Right Map.empty)
    coins outpoints = do
      let parts = chunksOf 750 outpoints
          count = length connections
      found <- forConcurrently (zip [0 ..] connections) $ \(rank, connection) ->
        mapM (spentCoins connection) [part | (at, part) <- zip [0 :: Int ..] parts, at `mod` count == rank]
      pure (either (Left . describeFailure) (Right . Map.unions) (sequence (concat found)))
    chunksOf size items = case splitAt size items of
      ([], _) -> []
      (part, rest) -> part : chunksOf size rest
    stillHeld txids = either (Left . describeRpcFailure (rpcAddress rpc)) (\entries -> Right (Map.fromList [(txid, entry) | (txid, Just entry) <- zip txids entries])) <$> mempoolEntries rpc txids
