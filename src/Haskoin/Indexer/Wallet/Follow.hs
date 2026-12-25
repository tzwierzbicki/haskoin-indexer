{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The follower of wallet mode: it drives a wallet index from its node,
-- from an empty folder to the node's best block and then for ever, and
-- gives each state to the answers (@docs\/design\/wallet\/README.md@, "Wallet mode").
--
-- == What it does
--
-- 'followWallet' is the one entry. At a start:
--
-- 1. it refuses a node of another network than the index's
--    ("Haskoin.Indexer.Wallet.Node.Network"), and decides the kind of
--    the node from the node's own setting
--    ("Haskoin.Indexer.Wallet.Node.Kind"): a node that keeps its blocks,
--    whose journal keeps the folds of the 288 newest blocks, or a node
--    pruned by hand, which it prunes behind its folds; it claims a node
--    of the user's that it prunes for the index, or refuses it
--    ("Haskoin.Indexer.Wallet.Node.Claim");
-- 2. it turns the node's network on, if the mode file says that the
--    indexer turned it off and the node prunes by hand; on a node that
--    does not, it only clears the flag
--    ("Haskoin.Indexer.Wallet.Node.Calls"); on a node of the user's that
--    it prunes, it says once in the log that it does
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
-- During a new first sync ("Haskoin.Indexer.Wallet.NewSync"), two more
-- things:
--
-- * At step 1, a pruned node of the user's that lacks the first blocks,
--   which the user has not started again with @-reindex@, is waited
--   for: the stage says so ('BlocksGone'), and nothing is pruned. A node
--   of another network is refused first, as at any start.
-- * After each wake that leaves the index at the node's best block, and
--   each read of the node's whole mempool, the end of the sync is looked
--   for (@endNewSync@): the ids that it carried become recent ids, and
--   those that nothing holds left ids, once the index has read past their
--   height a chain that the node has whole: its best block is its best
--   header, and it is not in its first download. Then the field
--   @reindex@ of the mode file is cleared. Until then, the log says why
--   the end waits when the reason changes, and how far the index has
--   read every 30 seconds.
--
-- The first sync of an index ends by the same rule, with no id carried
-- and no line of its own, and also waits while a node of regtest that a
-- peer feeds downloads: its mark goes ('firstSyncStep'), and the program
-- says that the index has the node's chain. Until a sync has
-- ended, the answers refuse every question about addresses and
-- transactions ("Haskoin.Indexer.Wallet.Web.Refusals").
--
-- When the node restarted, or another node took its place
-- ('Haskoin.Indexer.Wallet.Follow.Course.restarted'), it runs steps 1
-- and 2 again, in place: a node that a start refuses ends it with the
-- sentence of the start; else it goes on with the kind of the node now,
-- and stays subscribed to the notifications. It then looks at the node
-- by itself every few seconds, until two looks in a row end at the same
-- best block ('Haskoin.Indexer.Wallet.Follow.Course.afterLook'): the
-- notifications may come from another node than the RPC that answered.
--
-- It ends when the caller's signal of a stop comes, with the node's
-- network turned on again if the indexer turned it off, or with a
-- failure that lasts, whose sentence it logs and gives to the answers:
-- the folder stays as it is, and the next start goes on from it. A
-- failure that may mend is logged, and tried again after a pause. A file
-- of the index that a fold, an undo or a merge of the seen set finds
-- damaged ends it too, with the line of the file and how to build the
-- index again ('EndedDamaged').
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
import Control.Exception (displayException, try)
import Control.Monad (forM_, join, replicateM, unless, void, when)
import Data.ByteString (ByteString)
import Data.Either (isRight)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Audience (readerOf)
import Haskoin.Indexer.Exceptions (finallyEach)
import Haskoin.Indexer.Files.Damage (DamagedFile)
import Haskoin.Indexer.Follow.Loop (Timing (..))
import Haskoin.Indexer.Follow.Node (Keeper (..), RunBy (..), nodeNetwork, nodeRpc, nodeRunBy, renewFacts, watchPeers, withNodeTiming)
import Haskoin.Indexer.Follow.Node qualified as Node
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds)
import Haskoin.Indexer.Layers.Mempool (Coin, Mempool)
import Haskoin.Indexer.Managed.Sync (chainState)
import Haskoin.Indexer.Node.Rest (chainInfo, restIsOff, spentCoins)
import Haskoin.Indexer.Node.Rest.Client (Connection, closeConnection, defaultSettings, describeFailure, newConnection)
import Haskoin.Indexer.Node.Rpc (Rpc, describeRpcAddress, describeRpcFailure, mempoolEntries, rpcAddress, rpcRunBy)
import Haskoin.Indexer.Node.Rpc qualified as Rpc (nodeFacts)
import Haskoin.Indexer.Node.Sequence (Change (..))
import Haskoin.Indexer.Wallet.Follow.Chain
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..), SyncEnd (..), Uptime, WaitReason, blocksGoneAt, describeStage, newSyncEnd, nodeAtStart, nodeDownloads, pruneNotice, restartLine, syncEndedLine, syncWaitLine)
import Haskoin.Indexer.Wallet.Follow.Pool (Pool (..))
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Follow.TipTxids (holdsTxid)
import Haskoin.Indexer.Wallet.Follow.Web (followerSource, webPublishedOf)
import Haskoin.Indexer.Wallet.Index (JournalKeep (..), Point, Readers, Wallet, WalletSync (..), closeWallet, newReaders, newestHeight, peekReaders, setJournalKeep, walletCarried, walletStore, walletSync, withReader)
import Haskoin.Indexer.Wallet.Kept (rebuildAdvice)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..))
import Haskoin.Indexer.Wallet.Mode.Folder (ModeWriter, changeMode, currentMode)
import Haskoin.Indexer.Wallet.Node.Calls (claimUsersNode, nodeFacts, othersClaim, turnOnIfOff)
import Haskoin.Indexer.Wallet.Node.Ceiling (Link (..))
import Haskoin.Indexer.Wallet.Node.Claim (ClaimHold, ClaimPlace, PruneRight, RightNeeded (..), othersFile, rightNeeded)
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), NodeKind (..))
import Haskoin.Indexer.Wallet.Store (storeFolder, storeHeight)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Net, Network)
import Haskoin.Transaction.Common (OutPoint, TxHash)

-- | The settings of the follower.
data FollowSettings = FollowSettings
  { -- | the connections to the node's REST that read blocks at once, and
    -- look up the outputs that the mempool spends: 6. Between two folds of
    -- a first sync the readers are the limit: with 4 connections the thread
    -- that applies the blocks waited for a block 28 % of the time, with 6,
    -- 10 %. Each connection may hold one block more ahead of that thread,
    -- so 2 more blocks wait in memory (peak of 389 MB to 445 MB on mainnet,
    -- blocks 856,000 to 897,000). Not 8: with the 4 cores of the default
    -- the processor is the limit first. A node serves 16 requests at once
    -- by default (@-rpcthreads@), and the RPC calls of the follower are
    -- made one at a time, so 6 stay below it.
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
    -- | the seconds between two looks at a node after its restart, or
    -- another node in its place, until two agree: 5
    lookSeconds :: !Int,
    -- | Runs before each wake of the follower of the node: nothing. A
    -- test holds it, to hold the handling of the node's notifications
    -- back.
    beforeWake :: IO (),
    -- | the action at each point of a write of the wallet index: nothing;
    -- a test stops there to play a crash
    point :: Point -> IO (),
    -- | the words that tell the user how to start a new first sync, in the
    -- sentences of the ends that need one
    -- ('Haskoin.Indexer.Wallet.Node.Kind.newSyncAdvice')
    advice :: !String
  }

-- | The settings of the follower, for the kinds of address, the budget
-- and the ceiling of a network, and the words that start a new first
-- sync.
followSettings :: AddressKinds -> Word64 -> Word64 -> String -> FollowSettings
followSettings kinds budget top advice =
  FollowSettings {connections = 6, kinds, budget, ceiling = top, retrySeconds = 60, behindSeconds = 1, lookSeconds = 5, beforeWake = pure (), point = \_ -> pure (), advice}

-- | How the follower reaches its node.
data NodeAccess (n :: Net) = NodeAccess
  { -- | the node: its RPC, its network, and the way of its notifications
    node :: !(Node.Node n),
    -- | where its REST answers: the host and the port of its RPC
    restHost :: !String,
    restPort :: !Int,
    -- | the mode file of the index, whose flag says that the indexer
    -- turned the node's network off
    modeWriter :: !ModeWriter,
    -- | where a node of the user's is claimed for the index before the
    -- follower prunes it ("Haskoin.Indexer.Wallet.Node.Claim"); 'Nothing'
    -- for the node that the indexer runs
    claimPlace :: !(Maybe ClaimPlace),
    -- | the lock of the node's folder, which the running index holds
    -- from its first claim of the node
    claimHold :: !ClaimHold
  }

-- | How the follower ended.
data Ended
  = -- | the caller's signal came
    StoppedBySignal
  | -- | a failure that lasts, with its sentence: only the user can go on
    EndedFor !String
  | -- | a file of the index is damaged, with its sentence
    -- ("Haskoin.Indexer.Files.Damage") and how to build the index again
    EndedDamaged !String
  deriving (Eq, Show)

-- | The sentence of an end.
describeEnded :: Ended -> String
describeEnded = \case
  StoppedBySignal -> "The wallet index stopped."
  EndedFor why -> describeStage (Ended why)
  EndedDamaged why -> describeStage (Ended why)

-- | The readers of a wallet just opened, with an empty mempool: the
-- answers read their value, and 'followWallet' gives it. Or why a line
-- of the wallet's blocks does not read ('newFollower').
shareWallet :: Network n -> Wallet n -> IO (Either String (Readers n (Follower n)))
shareWallet network wallet = newFollower network wallet >>= traverse (newReaders (\follower -> follower.wallet))

-- | Drives the wallet index of the readers' value from its node, giving
-- each state to the readers, until the signal of a stop, or a failure
-- that lasts: see the head of the module. The wallet is the caller's,
-- opened; the follower leaves the files of its last state open for the
-- answers, and the caller closes them once the answers end
-- ('closeFollower').
followWallet ::
  (KnownNetwork n) =>
  FollowSettings ->
  NodeAccess n ->
  Readers n (Follower n) ->
  (String -> IO ()) ->
  STM () ->
  IO Ended
followWallet settings access readers logLine stop = do
  let open = newConnection defaultSettings access.restHost access.restPort
  asker <- open
  others <- replicateM (settings.connections - 1) open
  -- On every way out, a failure of the follower too: a node of the user's
  -- whose network the ceiling turned off would stay offline
  (either (const StoppedBySignal) id <$> race (atomically stop) (run settings access readers logLine asker (asker : others)))
    `finallyEach` [void (turnOnIfOff (nodeNetwork access.node) access.modeWriter (nodeRpc access.node)), mapM_ closeConnection (asker : others)]

-- | Closes the files of every wallet that the readers were given: after
-- the follower and the last answer.
closeFollower :: Readers n (Follower n) -> IO ()
closeFollower readers = peekReaders readers >>= \follower -> closeWallet follower.wallet

-- | The follower, from its start, given the connection that asks the
-- node and every connection: see the head of the module.
run ::
  (KnownNetwork n) =>
  FollowSettings ->
  NodeAccess n ->
  Readers n (Follower n) ->
  (String -> IO ()) ->
  Connection ->
  [Connection] ->
  IO Ended
run settings access readers logLine asker connections = do
  mergeRefused <- newIORef False
  let context = Context {readers, point = settings.point, source = restSource asker settings.kinds, lookups = nodeLookups (nodeRpc access.node) connections, logLine, gate = \_ -> pure (), mergeRefused}
      again = checkedAgain settings access asker
      firstRead =
        checkNode settings access context asker >>= \case
          Left why -> pure (Left why)
          Right checked -> do
            when (isJust checked.since) $ logLine "The indexer turned the node's network on again: it had turned it off before it stopped."
            mapM_ logLine (pruneNotice (nodeRunBy access.node) checked.kind)
            start <- currentState context
            give context start {stage = Syncing}
            stageOf <- newIORef Syncing
            link <- newIORef (newNodeLink (On checked.since) checked.uptime)
            syncFirst settings again Env {context, indexNetwork = nodeNetwork access.node, connections, kinds = settings.kinds, rpc = nodeRpc access.node, nodeKind = checked.kind, pruneRight = checked.right, budget = settings.budget, ceiling = settings.ceiling, modeWriter = access.modeWriter, stageOf, link, advice = settings.advice, beforeLeave = renewFacts access.node}
  ended <-
    try @DamagedFile $
      -- The node's peers and best header for @\/health@ until the follower
      -- follows the node's messages, also while the look at the start
      -- waits for the node's blocks ('Haskoin.Indexer.Web.Health.Course')
      withAsync (watchPeers access.node) (const firstRead) >>= \case
        Left why -> pure why
        Right synced -> do
          writeIORef synced.stageOf Following
          -- Given at once: @\/health@ no longer names a first sync
          follower <- currentState context
          give context follower {stage = Following}
          told <- newIORef Nothing
          let ending whole = endNewSync synced told whole
              afterWake = Node.readNodeState access.node >>= \state -> ending (state.stage == Node.Following)
          either id id <$> withNodeTiming logLine access.node (keeperOf synced (ending True)) (followLoop settings again afterWake synced False)
  follower <- currentState context
  let advice = rebuildAdvice (readerOf (nodeRunBy access.node)) (storeFolder (walletStore follower.wallet))
      (why, end) = either (\damaged -> (displayException damaged <> " " <> advice, EndedDamaged)) (,EndedFor) ended
  logLine (describeEnded (end why))
  give context follower {stage = Ended why}
  pure (end why)

-- | What steps 1 and 2 of the head of the module find of the node.
data Checked = Checked
  { uptime :: !Uptime,
    kind :: !NodeKind,
    -- | who may prune the node
    right :: !PruneRight,
    -- | the node's height when the indexer turned its network on again,
    -- 'Nothing' when it did not
    since :: !(Maybe BlockHeight)
  }

-- | Steps 1 and 2 of the head of the module, at a start and after each
-- restart of the node: the node checked, and a node of the user's that
-- prunes on request claimed for the index before any call that changes
-- the node ("Haskoin.Indexer.Wallet.Node.Claim"); or why the follower
-- refuses the node. The journal of the next folds keeps what the kind
-- needs from then on.
checkNode :: FollowSettings -> NodeAccess n -> Context n -> Connection -> IO (Either String Checked)
checkNode settings access context asker = do
  let rpc = nodeRpc access.node
      network = nodeNetwork access.node
  start <- currentState context
  startLook settings context (nodeRunBy access.node) access.claimPlace network rpc asker start.wallet >>= \case
    -- Another index's claim says why its node lacks blocks
    Left why -> Left . fromMaybe why . join <$> traverse (othersClaim network rpc) access.claimPlace
    Right (uptime, kind, node) ->
      rightOf (rightNeeded access.claimPlace kind) >>= \case
        Left why -> pure (Left why)
        Right right -> do
          turnedOn <- (== Right True) <$> turnOnIfOff network access.modeWriter rpc
          follower <- currentState context
          -- The stage before the look, if a wait for the node's blocks changed it
          give context follower {wallet = setJournalKeep (if kind == KeepsBlocks then Newest 288 else ToPruneHeight) follower.wallet, stage = start.stage}
          pure (Right Checked {uptime, kind, right, since = if turnedOn then Just node.height else Nothing})
      where
        rightOf = \case
          Given right -> pure (Right right)
          ToClaim place -> claimUsersNode context.logLine network rpc access.claimHold place

-- | The node after a restart, or another node in its place, checked as a
-- start checks it ('checkNode'): a node that the start refuses ends the
-- follower with the sentence of the start. Else the follower goes on in
-- place with the kind of the node now: the subscription to the
-- notifications stays, and so does what the follower knows of the blocks
-- that the index read ('relinked'). A kind that changed to one that
-- prunes by hand is said in the log, as at a start.
checkedAgain :: FollowSettings -> NodeAccess n -> Connection -> Env n -> IO (Either String (Env n))
checkedAgain settings access asker env = do
  env.context.logLine restartLine
  checkNode settings access env.context asker >>= \case
    Left why -> pure (Left why)
    Right checked -> do
      when (checked.kind /= env.nodeKind) $ mapM_ env.context.logLine (pruneNotice (nodeRunBy access.node) checked.kind)
      modifyIORef' env.link (relinked (On checked.since) checked.uptime)
      pure (Right env {nodeKind = checked.kind, pruneRight = checked.right})

-- | The node at step 1 of the head of the module, given who runs it: its
-- uptime first, so that a restart after this look shows at the next;
-- then its network, its kind and its blocks; or why the follower refuses
-- it, in the sentence of the start of the program. Asked again after a
-- pause while the node does not answer, and while a pruned node of the
-- user's, of the network, lacks the first blocks of a new first sync
-- ('Haskoin.Indexer.Wallet.Follow.Course.blocksGoneAt'): the stage says
-- so meanwhile, which the log and @\/health@ tell, until the user starts
-- the node again with @-reindex@. Not when the file of the claim in the
-- node's folder, given, refuses the node: it names another wallet index,
-- which deletes those blocks again, names none, or cannot be opened. The
-- follower refuses the node then, with the sentence of the claim
-- ("Haskoin.Indexer.Wallet.Node.Claim").
startLook :: FollowSettings -> Context n -> RunBy -> Maybe ClaimPlace -> Network n -> Rpc -> Connection -> Wallet n -> IO (Either String (Uptime, NodeKind, NodeBlocks))
startLook settings context runBy claimPlace network rpc asker wallet = do
  uptime <- nodeUptime rpc
  facts <- nodeFacts rpc
  rest <- chainInfo asker
  let height = storeHeight (walletStore wallet)
      folded = if height >= 0 then Just (fromIntegral height) else Nothing
      described = describeRpcAddress (rpcAddress rpc)
      decided chain node answers = nodeAtStart (rpcRunBy rpc) settings.advice network described folded answers chain node
  case (uptime, facts, rest) of
    (Left why, _, _) -> again why
    (_, Left failure, _) -> again (describeRpcFailure rpc failure)
    (_, Right (chain, node), _)
      | Just lowest <- blocksGoneAt runBy network described folded (isRight rest) chain node ->
          maybe (pure Nothing) othersFile claimPlace >>= \case
            Just why -> pure (Left why)
            Nothing -> do
              follower <- currentState context
              let stage = BlocksGone lowest
              when (follower.stage /= stage) (give context follower {stage})
              pause settings.behindSeconds
              startLook settings context runBy claimPlace network rpc asker wallet
    -- A REST that fails matters only to a node that the start would take
    (_, Right (chain, node), Left failure)
      | not (restIsOff failure),
        Right _ <- decided chain node True ->
          again ("The node's REST does not answer: " <> describeFailure failure)
    (Right seen, Right (chain, node), _) -> pure ((seen,,node) <$> decided chain node (isRight rest))
  where
    again why = do
      context.logLine why
      pause settings.retrySeconds
      startLook settings context runBy claimPlace network rpc asker wallet

-- | Step 3 of the head of the module: the index brought to the node's
-- best block, before the notifications. The follower's state at the
-- node's best block, or the sentence of a failure that lasts. After a
-- restart of the node, the node is checked again ('checkedAgain', given)
-- and the sync goes on.
syncFirst ::
  (KnownNetwork n) =>
  FollowSettings ->
  (Env n -> IO (Either String (Env n))) ->
  Env n ->
  IO (Either String (Env n))
syncFirst settings again env =
  guardedCatchUp env >>= \case
    Right () -> do
      follower <- currentState env.context
      case follower.stage of
        NodeBehind _ _ -> pause settings.behindSeconds >> syncFirst settings again env
        NodeDisagrees _ -> pause settings.retrySeconds >> syncFirst settings again env
        _ -> pure (Right env)
    Left (Retry why) -> env.context.logLine why >> pause settings.retrySeconds >> syncFirst settings again env
    Left Restarted -> again env >>= either (pure . Left) (syncFirst settings again)
    Left (Lasting why) -> pure (Left why)

-- | The loop of the follower, on the wakes of the follower of the node:
-- after each, the index is brought to the node's best block, or waits
-- for a node that is behind, which the next block that it connects
-- wakes again. After a failure that may mend, it tries again after a
-- pause. The block that a wake names is not used: the node's best block
-- is read again, which a wake follows anyway. After a restart of the
-- node, the node is checked again ('checkedAgain', given), and the index
-- brought to its best block at once; then the loop looks at the node
-- again every 'lookSeconds', with no wake, until two looks in a row end
-- at the same best block ('Haskoin.Indexer.Wallet.Follow.Course.afterLook').
-- The notifications wait meanwhile, and the wakes read them after. It
-- ends with the sentence of a failure that lasts.
--
-- While the node is behind, a wake waits 'behindSeconds' first. The
-- follower of the node may wake the loop at once, again and again, then:
-- with the hints of Bitcoin Cash Node, it compares the mempool at each
-- wake until the index stands at the block of the node's list, which a
-- node behind never names; and each comparison names that block, which
-- is a wake. On regtest, that loop called the node's RPC some 2,000
-- times a second. A second still prunes the node soon after each new
-- best block, and sees soon that it is level.
followLoop ::
  (KnownNetwork n) =>
  FollowSettings ->
  (Env n -> IO (Either String (Env n))) ->
  IO () ->
  Env n ->
  Bool ->
  Timing ->
  IO String
followLoop settings again ending env retrying timing = do
  looking <- looksAgain env
  woke <- case (retrying, looking) of
    (True, _) -> Right () <$ pause settings.retrySeconds
    (_, True) -> Right () <$ pause settings.lookSeconds
    _ -> settings.beforeWake >> (void <$> guarded timing.wake)
  either (pure . Left . Retry) (const (guardedCatchUp env)) woke >>= afterCatchUp settings again ending env timing

-- | What 'followLoop' does after a catch-up: looks for the end of a new
-- sync (the action given) and waits for the next wake, or tries again
-- after a pause, also when that end could not write, or checks the node
-- again after a restart and catches up at once, or ends.
afterCatchUp :: (KnownNetwork n) => FollowSettings -> (Env n -> IO (Either String (Env n))) -> IO () -> Env n -> Timing -> Either Halt () -> IO String
afterCatchUp settings again ending env timing = \case
  Right () -> do
    follower <- currentState env.context
    case follower.stage of
      NodeBehind _ _ -> pause settings.behindSeconds >> followLoop settings again ending env False timing
      -- No wake is due: the node may agree again with no new block
      NodeDisagrees _ -> followLoop settings again ending env True timing
      -- An end that cannot write, on a full drive say, is tried again
      _ ->
        guarded ending >>= \case
          Right () -> followLoop settings again ending env False timing
          Left why -> env.context.logLine why >> followLoop settings again ending env True timing
  Left (Retry why) -> env.context.logLine why >> followLoop settings again ending env True timing
  Left Restarted ->
    again env >>= \case
      Left why -> pure why
      Right checked -> guardedCatchUp checked >>= afterCatchUp settings again ending checked timing
  Left (Lasting why) -> pure why

-- | Looks for the end of a new first sync, or of the first sync of the
-- index ('newSyncEnd'), after a wake
-- and after each read of the node's whole mempool, given the last reason
-- to wait that the log told with the second of its last line
-- ('Haskoin.Indexer.Wallet.Follow.Course.syncWaitLine'), and whether the
-- indexer has the node's whole mempool: see the head of the module. The
-- ids go to the recent ids before the mark of the mode file is cleared,
-- so that a stop between the two leaves a sync that the next start
-- ends. A node that does not answer is asked again at the next wake.
-- The first sync says nothing here: the program tells how far it is.
endNewSync :: Env n -> IORef (Maybe (WaitReason, Double)) -> Bool -> IO ()
endNewSync env told whole = do
  follower <- currentState env.context
  mode <- currentMode env.modeWriter
  let carried = walletCarried follower.wallet
      newest = newestHeight follower.wallet
      first = walletSync follower.wallet == Just FirstSyncRuns
      marked = isJust mode.reindex
  when (isJust carried || marked || first) $
    chainState env.rpc >>= \case
      Left _ -> pure ()
      Right chain -> case newSyncEnd env.indexNetwork newest carried (marked || first) whole chain of
        NoNewSync -> pure ()
        SyncWaitsForMempool -> pure ()
        -- No generation of a first sync carries ids, nor has the mark of
        -- the mode file. 'newSyncEnd' takes a node of regtest for past its
        -- first download, so that a node of a new chain with no peer has
        -- its chain at once; one that a peer feeds still downloads, as the
        -- log says ('nodeDownloads'), and the first sync waits for it.
        SyncEnds | first -> do
          downloading <- either (const True) (\(facts, _) -> nodeDownloads env.indexNetwork facts newest) <$> Rpc.nodeFacts env.rpc
          unless downloading (void (firstSyncStep env.context follower))
        SyncEnds -> do
          _ <- carryStep env.context follower
          _ <- changeMode env.modeWriter (\_ -> pure True) (\m -> m {reindex = Nothing})
          env.context.logLine (syncEndedLine newest)
        SyncWaits _ | first -> pure ()
        SyncWaits wait -> do
          now <- getMonotonicTime
          (next, line) <- (\said -> syncWaitLine said now wait) <$> readIORef told
          writeIORef told next
          mapM_ env.context.logLine line

-- | 'catchUp', with an exception that is not a stop taken as a failure
-- that may mend.
guardedCatchUp :: (KnownNetwork n) => Env n -> IO (Either Halt ())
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
-- the change gave. After a read of the whole mempool, the action given
-- looks for the end of a new first sync (@endNewSync@): on a quiet
-- chain, no wake comes after that read.
--
-- 'Haskoin.Indexer.Wallet.Follow.Steps.holdsBlock' says absent for a
-- folded block older than the last one, and for every block while the
-- node is behind, which costs a look at the node's chain and misses
-- nothing: the loop reads the node's best block at each wake whatever
-- the follower of the node names.
keeperOf :: (KnownNetwork n) => Env n -> IO () -> Keeper n (Follower n)
keeperOf env afterWhole =
  Keeper
    { current = currentState env.context,
      holding = withReader env.context.readers,
      holdsBlock = holdsBlock,
      bestBlock = bestOf,
      tipHoldsTx = \follower -> holdsTxid follower.tipTxids,
      mempoolOf = \follower -> follower.pool.layer,
      makeChanges = \changes added entries -> change env (\context follower -> changesStep context follower changes (given added entries)),
      addTxs = \txids entries -> change env (\context follower -> takeEntries context follower (given txids entries)),
      replaceMempool = \entries -> changeWhole env (\context follower -> replaceStep context follower entries) <* afterWhole,
      mendMempool = \gone entries -> changeWhole env (\context follower -> mendStep context follower gone entries) <* afterWhole
    }
  where
    given txids entries = Map.fromList [(txid, entry) | (txid, Just entry) <- zip txids entries]

-- | Runs a change of the mempool on the state, and logs why transactions
-- wait, if they do; or says why it failed whole.
change :: Env n -> (Context n -> Follower n -> IO (Follower n, Maybe String)) -> IO (Maybe String)
change env step = do
  before <- currentState env.context
  guarded (step env.context before) >>= \case
    Left why -> pure (Just ("a change of the mempool failed: " <> why))
    Right (_, why) -> Nothing <$ forM_ why (logWaiting env)

-- | Runs a change of the whole mempool on the state, logs why
-- transactions wait, if they do, and gives the mempool layer and the
-- count of the pending entries.
changeWhole :: Env n -> (Context n -> Follower n -> IO (Follower n, Maybe String)) -> IO (Mempool n, Int)
changeWhole env step = do
  (after, why) <- currentState env.context >>= step env.context
  forM_ why (logWaiting env)
  pure (after.pool.layer, Map.size after.pool.pending)

-- | Logs why transactions of the mempool wait.
logWaiting :: Env n -> String -> IO ()
logWaiting env why = env.context.logLine ("Transactions of the node's mempool wait, and are tried again with the next change: " <> why)

-- | Changes of the channel @sequence@, in their order: the transactions
-- that came, by runs between two removals, and the removals. A
-- transaction that came and left in one run is neither.
changesStep ::
  (KnownNetwork n) =>
  Context n ->
  Follower n ->
  [Change] ->
  Map TxHash (ByteString, Word64) ->
  IO (Follower n, Maybe String)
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
    stillHeld txids = either (Left . describeRpcFailure rpc) (\entries -> Right (Map.fromList [(txid, entry) | (txid, Just entry) <- zip txids entries])) <$> mempoolEntries rpc txids
