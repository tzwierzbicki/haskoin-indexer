{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Run.Wallet
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Wallet mode: a run follows the accounts of one wallet only, on a node
-- that it prunes as it reads, or on a node that the user runs, and
-- answers the routes that hw asks about them
-- ("Haskoin.Indexer.Wallet.Follow").
--
-- Its questions go to the caller ("Haskoin.Indexer.Run.Caller"), which
-- says whether a person can answer, and whether the questions that may
-- be answered in advance are (@--yes@): a caller with no person to ask
-- and a yes in advance goes on where the program goes on with @--yes@
-- and no terminal.
--
-- __The start.__ "Haskoin.Indexer.Wallet.Mode.Start" has decided the mode
-- from the folder of the index, after its lock. The first start then
-- reads the accounts of @--descriptors@ ("Haskoin.Indexer.Wallet.Input"),
-- tests that the folder makes hard links, finds out what the node is,
-- and asks the question before the first sync
-- ("Haskoin.Indexer.Wallet.Mode.Question"): before the node of the
-- indexer is chosen, downloaded or started, but after a node of the
-- user's is read, since the question says whether the indexer prunes
-- it. Only once every question is answered does it write
-- the file of the accounts ("Haskoin.Indexer.Wallet.Kept"), in the folder
-- of the first generation, the id of the index
-- ("Haskoin.Indexer.Managed.IndexId") and the mode file, so that a start
-- that stops at a question leaves no wallet index. A later start deletes
-- the generation folders that the mode file does not name, reads them,
-- and runs at once.
--
-- __Adding accounts.__ No account is removed: an account of the index
-- that a later @--descriptors@ leaves out stays, and the start says so
-- before anything else, so that a user who left it out to remove it is
-- not misled. A later start whose @--descriptors@ names accounts
-- that the index does not follow asks its own question, after the checks
-- of the node and before anything is written or the node of the indexer
-- starts: it says whether the index lacks some of the history of each
-- ("Haskoin.Indexer.Wallet.Added"). On a yes, the file of the accounts of
-- the live generation is written again with them after the others, and
-- the open of the index adds their chains. Without a terminal and without
-- @--yes@, the start goes on with the accounts that the index follows: a
-- service started again with a new account in its file goes on serving
-- the others. With @--new-sync@, the new accounts are simply
-- among those of the new first sync, which reads their whole past. While
-- a new first sync runs, an added account with a past starts it again
-- with every account, after a yes at the terminal
-- ('Haskoin.Indexer.Wallet.Mode.Question.addSyncRunning'). On a
-- node of the user's that deletes its blocks on request, a node that
-- another index claimed, or that cannot be claimed, is refused before
-- either question, as at the first start (@claimBeforeQuestion@): the
-- follower would refuse it after a yes that had written already.
--
-- __A new first sync.__ With @--new-sync@, or with a request of a new
-- first sync in the folder that the index has not taken
-- ("Haskoin.Indexer.Wallet.Mode.Request"), which a program that embeds
-- the indexer writes and which the start reads once, after the lock, a
-- later start asks its own question, then writes the next generation
-- from the live one ("Haskoin.Indexer.Wallet.NewSync"), with the file of
-- the accounts in it, and makes it live by a rewrite of the mode file: on
-- the node that the indexer runs, with @reindex wanted@, and with the id
-- of the request, which the index has then taken. A failure before that
-- rewrite leaves the request pending for the next start, and no start
-- after it takes the request again. Then it deletes the generation
-- before, and goes on as any start, from the first block. All of it
-- before the node is started: the node that the indexer runs gets
-- @-reindex@ at each start while the mode file says @wanted@, and the
-- field says @started@ as soon as the node answers, so that no later
-- start, of the program or of the node after an end of its own, downloads
-- the chain once more. The id of the index stays: the node is still the
-- index's own.
--
-- __The node.__ The node that the indexer runs ("Haskoin.Indexer.Run.Node") is pruned,
-- confined, and stopped when the indexer ends, whatever the end
-- ("Haskoin.Indexer.Managed.Node.withWalletNode"). Its folder may hold
-- the blocks of another, as the node of a whole index: the question then
-- says that wallet mode deletes them, and only a yes at a terminal, never
-- @--yes@, lets the node run there (@nodeQuestion@). A node of the user's
-- (@--node@) must answer REST, and prune by hand or keep its blocks
-- ("Haskoin.Indexer.Wallet.Node.Kind"); the first start refuses any other
-- before its question. Every start refuses a node of the user's that
-- was loaded from a snapshot and still validates the chain below it.
-- Every start, with either node, first refuses a node of another network
-- than @--net@ (@checkedVersion@), before any other question to the node
-- and any call that changes it; with a node of the user's, also before
-- the question and the files that @settle@ writes. The node that the
-- indexer runs starts after them, since its folder notes the id of the
-- index, with the chain of @--net@: its check runs once it answers. That
-- check asks a node that answers; a data folder that holds only the
-- blocks of another network is refused before, by its files
-- ("Haskoin.Indexer.Run.Node").
--
-- __Cores.__ The wallet index derives the addresses of its first window,
-- reads blocks and answers on @--cores@ capabilities, 4 by default,
-- from its open on: wallet mode builds nothing on every core.
--
-- __Stopping.__ As for the whole index ("Haskoin.Indexer.Run.Serve"), the server stops
-- first; then the follower, told to stop, ends where it is and turns the
-- network of the node on again if it turned it off; then its files are
-- closed, after the last answer; and the node stops last. A failure of
-- the follower that lasts closes the server, and the program ends with
-- the code 1, its node stopped: 78 for a damaged file of the index.
-- A later start on an index from before the checksums of its files ends
-- with 78 too, before its node starts.
module Haskoin.Indexer.Run.Wallet
  ( WalletStart (..),
    laterStart,
    runWalletMode,
    setUpWalletMode,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (setNumCapabilities, threadDelay)
import Control.Concurrent.Async (waitCatch, withAsync)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, writeTVar)
import Control.Exception (IOException, bracket, finally, mask, onException, throwIO, try)
import Control.Monad (forM_, unless, void, when)
import Data.ByteString qualified as B
import Data.List (isPrefixOf)
import Data.Maybe (isJust, maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as Text
import Data.Version (showVersion)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import GHC.Conc (getNumProcessors)
import Haskoin.Indexer.Audience (Audience)
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), newNode, readNodeState)
import Haskoin.Indexer.Follow.Node qualified as Follow
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Managed.Answer (saysYes)
import Haskoin.Indexer.Managed.Choice (NodeChoice (..))
import Haskoin.Indexer.Managed.Command (NodeSettings (..))
import Haskoin.Indexer.Managed.IndexId (IndexId, keptIndexId, newIndexId, writeIndexId)
import Haskoin.Indexer.Managed.Node (Cleared, OthersFolder (..), agreed, checkNodeFolder, describeOtherOwner, describeStartFailure, withWalletNode)
import Haskoin.Indexer.Managed.Nodes (LinkedNode (..), withLinkedNode)
import Haskoin.Indexer.Managed.Room (walletIndexShortage, walletShortage)
import Haskoin.Indexer.Managed.Sync (readiness)
import Haskoin.Indexer.Networks (NetworkFacts (..), WalletNode (..), factsOf)
import Haskoin.Indexer.Node.Rest (chainInfo, restIsOff)
import Haskoin.Indexer.Node.Rest.Client (closeConnection, defaultSettings, describeFailure, newConnection)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..), Rpc, RpcAddress (..), describeRpcAddress, describeRpcFailure, newRpc)
import Haskoin.Indexer.Node.Rpc qualified as Rpc
import Haskoin.Indexer.Node.Version (NodeVersion)
import Haskoin.Indexer.Options (blocksPath, cookiePath, serverCoresOn)
import Haskoin.Indexer.Run.Caller (Questions (..), Tell (..), askedAnswer)
import Haskoin.Indexer.Run.Failure (Failure (..), RunFailed (..), failWith)
import Haskoin.Indexer.Run.Node (Held (..), Locks, Preparation (..), prepareNode, startVersion, tellNode)
import Haskoin.Indexer.Run.Serve (Listen (..), Work (..), serveBeside, withPort)
import Haskoin.Indexer.Run.Settings (AccountsFrom (..), Folders (..), Settings (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.Added (addedPast)
import Haskoin.Indexer.Wallet.Descriptor (Descriptor, accountLabel)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (inputRefusalText)
import Haskoin.Indexer.Wallet.Follow (Ended (..), Follower (..), NodeAccess (..), closeFollower, describeEnded, followSettings, followWallet, followerSource, shareWallet)
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..), SyncWait (..), WaitReason (..), caughtUpLine, describeStage, nodeDownloads, progressSeconds, readingLine, syncWaitLine)
import Haskoin.Indexer.Wallet.Index (Wallet, closeWallet, newestHeight, openWallet, peekReaders, quietHooks, walletSettings)
import Haskoin.Indexer.Wallet.Index qualified as Index
import Haskoin.Indexer.Wallet.Input (givenAccounts, inputAccounts, readSource)
import Haskoin.Indexer.Wallet.Kept (Given (..), chainSettings, followedAlready, givenAgain, leftOut, readKept, rebuildAdvice, writeKept)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..), Reindex (..), Width, firstGeneration, generationFolder, newModeFile, nextGeneration, reindexArguments, seenWidth)
import Haskoin.Indexer.Wallet.Mode.Folder (ModeWriter, changeMode, currentMode, hardLinksWork, newModeWriter, readRequest, removeUnnamed, writeModeFile)
import Haskoin.Indexer.Wallet.Mode.Question
import Haskoin.Indexer.Wallet.Mode.Question qualified as Question
import Haskoin.Indexer.Wallet.Mode.Request (RequestId, pendingRequest, requestPath)
import Haskoin.Indexer.Wallet.Mode.Start (Refusal (..), walletHost)
import Haskoin.Indexer.Wallet.NewSync (newGeneration, startFailed)
import Haskoin.Indexer.Wallet.Node.Calls (chainValidation, claimRefusalNow, networkRefusal, nodeBlocks, nodeFacts, othersClaim)
import Haskoin.Indexer.Wallet.Node.Claim (ClaimPlace (..), newClaimHold)
import Haskoin.Indexer.Wallet.Node.Kind (KindRefusal (..), NodeBlocks (..), NodeKind (..), Pruning (..), Validation (..), describeKindRefusal, kindOf)
import Haskoin.Indexer.Wallet.Rest.Range qualified as Range
import Haskoin.Indexer.Wallet.Store.Manifest (storeManifestPath, writtenBeforeChecksums)
import Haskoin.Indexer.Wallet.Store.Small (readCarried, writeFirstSync)
import Haskoin.Indexer.Wallet.Web.Published (Serving (..), newlyRefused, refusedKeys, refusedLine)
import Haskoin.Indexer.Web.Answers (nodeAnswers)
import Haskoin.Indexer.Web.Application (application)
import Haskoin.Indexer.Web.Compress (compressed)
import Haskoin.Indexer.Web.Gate (newGate, turnsOn)
import Haskoin.Indexer.Web.Health (HealthLimits (..))
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Network)
import Network.Socket (Socket)
import Paths_haskoin_indexer qualified as Paths
import Sediment.Drive (freeBytes)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory, removeDirectoryRecursive)
import System.FilePath ((</>))
import System.Posix.Files (fileSize, getFileStatus, setFileCreationMask, setFileMode)

-- | How a start of wallet mode begins.
data WalletStart
  = -- | the first start, with the width of the fingerprints of the new
    -- index
    FirstStart !Width
  | -- | a later start, with the mode file of the index, and the request
    -- of a new first sync that the index has not taken, if any
    LaterStart !ModeFile !(Maybe RequestId)

-- | A later start of wallet mode, given the mode file of the index, once
-- the folder of the index is locked: with the request of a new first
-- sync that the index has not taken ('pendingRequest'). The file of the
-- request is read here, once: a request written while the run goes on
-- waits for the next start ("Haskoin.Indexer.Wallet.Mode.Request").
laterStart :: Settings n -> Tell -> ModeFile -> IO WalletStart
laterStart settings tell mode = LaterStart mode . pendingRequest mode.request <$> requestIn settings tell

-- | The request of a new first sync that the folder of the index holds,
-- if any; or the run ends with why its file is refused, which is never
-- taken for no request: that would lose it.
requestIn :: Settings n -> Tell -> IO (Maybe RequestId)
requestIn settings tell = readRequest index >>= traverse (either refused pure)
  where
    index = settings.folders.index
    refused why = failWith tell (Other ("The file " <> requestPath index <> ", which asks for a new first sync of the wallet index, " <> why <> ". Delete it; then, if a new first sync is still wanted: " <> settings.advice <> "."))

-- | Whether a later start begins a new first sync, given the request
-- that the index has not taken: one that the start asks for (the
-- program's @--new-sync@), or that a request asked for before it.
newSyncAsked :: Settings n -> Maybe RequestId -> Bool
newSyncAsked settings pending = settings.newSync || isJust pending

-- | Runs wallet mode beside the node of the settings, given how the start
-- begins and what the run holds. Returns when a signal stopped the
-- server. The port of the server is taken before anything is written in
-- the folder of the index and before the node starts, once every
-- question but those of a later start is answered
-- ("Haskoin.Indexer.Run.Serve").
runWalletMode :: (KnownNetwork n) => Settings n -> Tell -> Questions -> WalletStart -> Held -> IO ()
runWalletMode settings tell questions start held = do
  privateFiles settings.folders.index
  accounts <- accountsOf settings tell start
  case settings.choice of
    TheirNode folder -> theirNode settings tell questions start accounts folder held
    OwnNode -> ownNode settings tell questions start accounts held

-- | The first start of wallet mode with the node that the indexer runs,
-- as 'runWalletMode' makes it, given the width of the fingerprints of
-- the index and the locks of the run, up to the files that it writes
-- in the folder of the index, then a return: no node is started, and no
-- port taken. The next start of the index is a later start, which runs
-- the node from its first block. A start that stopped before the mode
-- file leaves no wallet index, and this one done again writes it.
setUpWalletMode :: (KnownNetwork n) => Settings n -> Tell -> Questions -> Width -> Locks -> IO ()
setUpWalletMode settings tell questions width locks = do
  let start = FirstStart width
  privateFiles settings.folders.index
  accounts <- accountsOf settings tell start
  (identity, _) <- preparedNode settings tell questions start accounts locks
  void (settle settings tell questions start accounts identity (pure (ownFacts settings accounts)))

-- | Makes the files that the process makes from now on, and the folder of
-- the index, its user's alone: the files of the index give every address
-- of the wallet, as hw keeps ~\/.hw. A run whose caller goes on after it
-- puts the mask of the files of the process back ("Haskoin.Indexer.Run").
privateFiles :: FilePath -> IO ()
privateFiles index = setFileCreationMask 0o077 >> setFileMode index 0o700

-- | The accounts of a start: those that the index follows, and those of
-- @--descriptors@ that a later start would add. At the first start,
-- every account given is followed, and none is added.
data Accounts = Accounts
  { followed :: ![Descriptor],
    added :: ![Descriptor]
  }

-- | Every account of a start, the added ones last.
every :: Accounts -> [Descriptor]
every accounts = accounts.followed <> accounts.added

-- | The accounts of a start: at the first start, those of
-- @--descriptors@, after the test of hard links; at a later start, those
-- that the index keeps, and those of @--descriptors@ that it does not
-- keep.
accountsOf :: Settings n -> Tell -> WalletStart -> IO Accounts
accountsOf settings tell = \case
  FirstStart _ -> do
    -- The start refuses a first start without the option
    given <- maybe (pure []) (readGiven tell settings.network) settings.descriptors
    hardLinksWork index >>= either (failWith tell . ModeRefused index . NoHardLinks) pure
    pure Accounts {followed = given, added = []}
  LaterStart mode _ -> do
    refuseWithoutChecksums tell (index </> generationFolder mode.live)
    removed <- removeUnnamed index mode
    forM_ removed (\name -> tell.said ("Deleted " <> (index </> name) <> ", a folder of the wallet index that it no longer uses."))
    kept <- readKept settings.network (index </> generationFolder mode.live) >>= either (\why -> failWith tell (Other ("The folder " <> index <> " holds a wallet index, and " <> why))) pure
    given <- mapM (readGiven tell settings.network) settings.descriptors
    let new = maybe [] (\again -> (givenAgain kept again).new) given
        left = maybe [] (leftOut kept) given
    -- An account left out stays: see "Haskoin.Indexer.Wallet.Kept"
    unless (null left) (mapM_ tell.said (lines (leftOutText tell.audience (labels left))))
    when (isJust given && null new && null left) (tell.said (followedAlready tell.audience))
    pure Accounts {followed = kept, added = new}
  where
    index = settings.folders.index

-- | Ends the run when an indexer from before the checksums wrote the
-- manifest of the wallet index, given the folder of its live generation:
-- no start can read it, so the index must be built again, as one with a
-- damaged file.
refuseWithoutChecksums :: Tell -> FilePath -> IO ()
refuseWithoutChecksums tell generation = do
  there <- doesFileExist (storeManifestPath generation)
  old <- if there then writtenBeforeChecksums <$> B.readFile (storeManifestPath generation) else pure False
  when old $ do
    let line = "The wallet index in " <> generation <> " is of an earlier version of the indexer, which kept no checksums of its files, and this version cannot use it. " <> rebuildAdvice tell.audience generation
    tell.warned line
    throwIO (RunFailed (IndexDamaged line))

-- | The accounts of the file of @--descriptors@, of the standard input,
-- or of the caller; or the run ends with a line for each refusal.
readGiven :: Tell -> Network n -> AccountsFrom -> IO [Descriptor]
readGiven tell network from = do
  read' <- case from of
    FromInput source -> either (Left . pure) (inputAccounts network) <$> readSource source
    FromCaller given -> pure (givenAccounts network given)
  case read' of
    Right accounts -> pure accounts
    Left refusals -> failWith tell (AccountsRefused (map inputRefusalText refusals))

-- | Wallet mode beside a node that the user runs: see the head of the
-- module.
theirNode ::
  (KnownNetwork n) =>
  Settings n ->
  Tell ->
  Questions ->
  WalletStart ->
  Accounts ->
  FilePath ->
  Held ->
  IO ()
theirNode settings tell questions start accounts folder held = do
  let network = settings.network
      index = settings.folders.index
      refuse :: String -> IO a
      refuse = failWith tell . Other
  address <- either refuse pure settings.nodeRpc
  rpc <- newRpc address (cookiePath network folder)
  let described = describeRpcAddress address
  version <- checkedVersion tell network address rpc
  -- At every start: a node loaded from a snapshot lacks the blocks below it
  chainValidation rpc >>= \case
    Left failure -> refuse (describeRpcFailure rpc failure)
    Right NotValidated -> refuse (describeKindRefusal settings.advice InBackground)
    Right Validated -> pure ()
  identity <- indexIdFor tell index start
  let place = ClaimPlace {folder, index = identity}
      factsWith newSync = (\(node, size) -> QuestionFacts {accounts = labels (every accounts), node, chain = max size (factsOf network).walletNode.chain}) <$> usersNode tell settings.advice newSync rpc address folder
  case start of
    FirstStart _ -> do
      -- Another index's claim says why its node lacks blocks
      othersClaim network rpc place >>= mapM_ refuse
      facts <- factsWith False
      -- Before the question: a node that prunes on request serves one index
      case facts.node of
        PrunedNode {} -> claimRefusalNow network rpc place >>= mapM_ refuse
        _ -> pure ()
      askWallet tell questions (firstSync tell.audience facts)
      free <- freeBytes index
      mapM_ (failWith tell . TooLittleRoom) (walletIndexShortage network index free)
    LaterStart _ pending
      -- Before the question of an add or of a new first sync, whose yes
      -- writes: the follower would refuse the node after it
      | newSyncAsked settings pending || not (null accounts.added) -> claimBeforeQuestion tell network rpc place
      | otherwise -> pure ()
  withPort tell walletHost settings.port $ \socket -> do
    (mode, followed) <- settle settings tell questions start accounts identity (factsWith True)
    writer <- newModeWriter index mode
    follow settings tell writer followed Linking {rpc, address, described, version, claimPlace = Just place, locks = settings.folders.programs </> "locks"} socket held.onSignal

-- | The refusal of a node of the user's that deletes its blocks on
-- request, before a question of a later start: the follower claims such
-- a node at each start, and refuses it when another index claimed it or
-- when it cannot be claimed ("Haskoin.Indexer.Wallet.Node.Claim"). Asked
-- after the yes, it would refuse a start whose answer had written the
-- accounts or the next generation already. Reads, and writes nothing.
claimBeforeQuestion :: Tell -> Network n -> Rpc -> ClaimPlace -> IO ()
claimBeforeQuestion tell network rpc place =
  nodeBlocks rpc >>= \case
    Left failure -> failWith tell (Other (describeRpcFailure rpc failure))
    Right NodeBlocks {pruning = ByHand _} -> claimRefusalNow network rpc place >>= mapM_ (failWith tell . Other)
    Right _ -> pure ()

-- | The checks of a node at every start, with either node, before any
-- other question to it and any call that changes it: its program and
-- its version ('startVersion'), then its network
-- ("Haskoin.Indexer.Wallet.Node.Network"). The version; or the run
-- ends with the refusal.
checkedVersion :: Tell -> Network n -> RpcAddress -> Rpc -> IO (Maybe NodeVersion)
checkedVersion tell network address rpc = do
  version <- startVersion tell network (describeRpcAddress address) rpc
  nodeFacts rpc >>= \case
    Left failure -> failWith tell (Other (describeRpcFailure rpc failure))
    Right (chain, _) -> mapM_ (failWith tell . Other) (networkRefusal network rpc chain)
  pure version

-- | What wallet mode does with a node of the user's, for the question of the
-- first sync or of a new first sync, given the words that start a new
-- first sync and which, with the bytes of its blocks; or the run ends
-- with the refusal of the node. A node
-- with @prune=1@ is one that the first sync prunes. A new first sync
-- reads its blocks again, as those of a node that keeps them, while it
-- holds them all; one that has deleted its first blocks, which the first
-- sync refuses, is taken, with the question telling the user to start it
-- with -reindex.
usersNode :: Tell -> String -> Bool -> Rpc -> RpcAddress -> FilePath -> IO (Node, Word64)
usersNode tell advice newSync rpc address folder = do
  let refuse :: String -> IO a
      refuse = failWith tell . Other
  blocks <- nodeBlocks rpc >>= either (refuse . describeRpcFailure rpc) pure
  rest <-
    bracket (newConnection defaultSettings address.host address.port) closeConnection chainInfo >>= \case
      Right _ -> pure True
      Left failure
        | restIsOff failure -> pure False
        | otherwise -> refuse ("The node's REST does not answer: " <> describeFailure failure)
  node <- case (kindOf Nothing rest blocks, newSync) of
    (Left (FirstBlocksGone _), True) -> pure (PrunedNode folder blocks.size)
    (Right PrunesByHand, False) -> pure (PrunedNode folder blocks.size)
    (Right _, _) -> pure (uncurry KeptNode (keptMinutes blocks.size))
    (Left refusal, _) -> refuse (describeKindRefusal advice refusal)
  pure (node, blocks.size)

-- | Wallet mode beside the node that it runs: see the head of the module.
ownNode :: (KnownNetwork n) => Settings n -> Tell -> Questions -> WalletStart -> Accounts -> Held -> IO ()
ownNode settings tell questions start accounts held = do
  let network = settings.network
      index = settings.folders.index
  (identity, (folder, program, cleared)) <- preparedNode settings tell questions start accounts held.locks
  withPort tell walletHost settings.port $ \socket -> do
    (mode, followed) <- settle settings tell questions start accounts identity (pure (ownFacts settings accounts))
    writer <- newModeWriter index mode
    let nodeSettings ports = NodeSettings {binary = program, folder, network, ports, audience = tell.audience}
        -- Asked at each start of the node, its starts again included
        reindexing = (\now -> reindexArguments now.reindex) <$> currentMode writer
    when (mode.reindex == Just ReindexWanted) (tell.said "The node of the indexer starts with -reindex: it deletes its blocks, and downloads the whole chain again.")
    ran <- withLinkedNode readiness nodeSettings (withWalletNode (tellNode tell) cleared reindexing) $ \linked -> do
      -- It answers: no start from now on gives it -reindex again
      _ <- changeMode writer (\now -> pure (now.reindex == Just ReindexWanted)) (\now -> now {reindex = Just ReindexStarted})
      let address = Rpc.rpcAddress linked.rpc
          described = describeRpcAddress address
      version <- checkedVersion tell network address linked.rpc
      follow settings tell writer followed Linking {rpc = linked.rpc, address, described, version, claimPlace = Nothing, locks = settings.folders.programs </> "locks"} socket held.onSignal
    either (failWith tell . Other . describeStartFailure) pure ran

-- | The id of the index, and the data folder of the node that the
-- indexer runs, its program and what clears the folder, once each
-- question of the node is answered, the room checked and the folder
-- locked ('prepareNode').
preparedNode :: Settings n -> Tell -> Questions -> WalletStart -> Accounts -> Locks -> IO (IndexId, (FilePath, FilePath, Cleared))
preparedNode settings tell questions start accounts locks = do
  let network = settings.network
      index = settings.folders.index
  identity <- indexIdFor tell index start
  let first folder = checkNodeFolder identity network folder >>= nodeQuestion settings tell questions start accounts
  (identity,) <$> prepareNode settings tell questions locks Preparation {short = \folder -> walletShortage tell.audience network folder index, first}

-- | What the question of a new first sync, or of an account added with a
-- past, says of the node that the indexer runs.
ownFacts :: Settings n -> Accounts -> QuestionFacts
ownFacts settings accounts = QuestionFacts {accounts = labels (every accounts), node = IndexersNode, chain = (factsOf settings.network).walletNode.chain}

-- | The question of a start with the node that the indexer runs, given
-- what its folder holds: at the first start, the question before the
-- first sync; at a later start, a question only for a folder that holds
-- the blocks of another. The folder that the node may then use.
--
-- A folder that holds the blocks of another is cleared here only
-- ('agreed'), by a yes at the terminal, whatever @--yes@ says: the node
-- of wallet mode deletes those blocks. At the first start, its lines are
-- part of the question of the first sync; at a later start, with
-- @--new-sync@ or not, the question is its own.
nodeQuestion :: Settings n -> Tell -> Questions -> WalletStart -> Accounts -> Either OthersFolder Cleared -> IO Cleared
nodeQuestion settings tell questions start accounts = \case
  Right cleared ->
    cleared <$ case start of
      FirstStart _ -> askWallet tell questions (firstSync tell.audience (facts IndexersNode))
      LaterStart _ _ -> pure ()
  Left others -> do
    size <- filesBytes (blocksPath settings.network others.folder)
    let owner = describeOtherOwner others.owner
        question = case start of
          FirstStart _ -> firstSync tell.audience (facts (Question.OthersFolder others.folder owner size))
          LaterStart _ _ -> nodeFolder others.folder owner size
    -- The one rule: at the terminal only, and without one, say what to do
    agreed others <$ askWallet tell questions question {cannot = NodeFolderOfAnother others.folder owner size, agreedLine = Nothing}
  where
    facts node = QuestionFacts {accounts = labels (every accounts), node, chain = (factsOf settings.network).walletNode.chain}

-- | A question of wallet mode: what it says, with the line that waits,
-- then without it, the line of a no, the failure when no person can
-- answer, and the line of a yes of @--yes@.
data Question = Question
  { asked :: !String,
    text :: !String,
    no :: !String,
    cannot :: !Failure,
    -- | the line of the log after a yes of @--yes@; 'Nothing' for a
    -- question that only the user at the terminal answers
    -- ('TerminalOnly')
    agreedLine :: !(Maybe String)
  }

-- | The question before the first sync, with the line of a yes in
-- advance for a reader.
firstSync :: Audience -> QuestionFacts -> Question
firstSync audience facts = Question (firstSyncQuestion facts) (firstSyncText facts) noFirstSync (Other cannotAskFirstSync) (Just (agreedFirstSync audience))

-- | The question before a new first sync, with the line of a yes in
-- advance for a reader.
newFirstSync :: Audience -> QuestionFacts -> Question
newFirstSync audience facts = Question (newSyncQuestion facts) (newSyncText facts) noNewSync (Other cannotAskNewSync) (Just (agreedNewSync audience))

-- | The question of a node folder that holds the blocks of another, at a
-- later start: 'nodeQuestion' says who may answer it.
nodeFolder :: FilePath -> String -> Word64 -> Question
nodeFolder folder owner size = Question (nodeFolderQuestion folder owner size) (nodeFolderText folder owner size) noNodeFolder (NodeFolderOfAnother folder owner size) Nothing

-- | The question of accounts that a later start adds, with its text for a
-- reader.
adding :: Audience -> String -> AddFacts -> Question
adding audience advice facts = Question (addQuestion advice facts) (addText audience advice facts) noAdd (Other cannotAskAdd) (Just (agreedAdd audience))

-- | Asks a question of wallet mode, and ends the run on any answer but a
-- yes. With @--yes@, for a question that it may answer, or when no person
-- can answer, the log keeps the text of the question, then the yes, or
-- the run ends with the failure of no person to ask.
askWallet :: Tell -> Questions -> Question -> IO ()
askWallet tell questions question = answered tell questions question >>= \yes -> unless yes (failWith tell question.cannot)

-- | The answer to a question of wallet mode: 'True' for a yes, of a
-- person or of @--yes@ ('asking'), whose text the log then keeps; any
-- other answer of a person ends the run. When no person can answer and
-- @--yes@ does not, the log keeps the text, and 'False'.
answered :: Tell -> Questions -> Question -> IO Bool
answered tell questions question = do
  person <- questions.canAsk
  case asking (maybe TerminalOnly (const TerminalOrYes) question.agreedLine) person questions.yes of
    Ask -> askedAnswer questions question.asked >>= \answer -> True <$ unless (saysYes answer) (failWith tell (Other question.no))
    Agreed -> True <$ mapM_ tell.logged (lines question.text <> maybeToList question.agreedLine)
    CannotAsk -> False <$ mapM_ tell.logged (lines question.text)

-- | The mode file of the index, and the accounts that it follows, given
-- the id of the index and how to learn the facts of the node that the
-- question of a new first sync, or of an account added with a past,
-- says. At the first start, the mode file is written with the file of
-- the accounts and the id of the index before it, once every question
-- is answered, and before the node starts; a request of a new first
-- sync that the folder holds already is written in it as taken, so that
-- no later start takes it. A later start with @--new-sync@, or with a
-- request that the index has not taken, starts a new first sync, of the
-- added accounts too; without either, a later start adds them after
-- their question: see the head of the module.
settle :: (KnownNetwork n) => Settings n -> Tell -> Questions -> WalletStart -> Accounts -> IndexId -> IO QuestionFacts -> IO (ModeFile, [Descriptor])
settle settings tell questions start accounts identity facts = case start of
  LaterStart mode pending
    | newSyncAsked settings pending -> do
        when (isJust pending) (tell.said requestedNewSync)
        (,every accounts) <$> (startNewSync settings tell questions mode pending (every accounts) =<< facts)
    | null accounts.added -> pure (mode, accounts.followed)
    | otherwise -> addAccounts settings tell questions mode accounts facts
  FirstStart width -> do
    -- A stray request: one before the set-up, which a request refuses
    stray <- requestIn settings tell
    let index = settings.folders.index
        mode = (newModeFile settings.network width) {request = stray}
        generation = index </> generationFolder firstGeneration
    -- Left by a first start that stopped before the mode file, maybe
    createDirectoryIfMissing False generation
    setFileMode generation 0o700
    writeKept settings.network generation accounts.followed
    -- The first sync is a fact of the index from here to its end
    writeFirstSync generation
    writeIndexId index identity
    (mode, accounts.followed) <$ writeModeFile index mode

-- | Accounts that a later start adds, after their question: the file of
-- the accounts of the live generation is written again with them, after
-- the others, and the open of the index adds their chains. While a new
-- first sync runs, an added account with a past starts it again instead,
-- with every account, on a yes at the terminal only ('addSyncRunning').
-- The facts of the node are learnt only when an added account has a
-- past, for what the new first sync that it needs costs. The mode file
-- and the accounts that the index then follows: without the added ones
-- when no person can answer. See the head of the module.
addAccounts ::
  (KnownNetwork n) =>
  Settings n ->
  Tell ->
  Questions ->
  ModeFile ->
  Accounts ->
  IO QuestionFacts ->
  IO (ModeFile, [Descriptor])
addAccounts settings tell questions mode accounts facts = do
  let network = settings.network
      generation = settings.folders.index </> generationFolder mode.live
      kinds = walletSettings network
      cannotRead :: String -> IO a
      cannotRead why = failWith tell (Other ("Cannot read the wallet index in " <> generation <> ": " <> why <> "."))
  paid <- addedPast kinds (seenWidth mode.width) generation [chainSettings network [account] | account <- accounts.added] >>= either cannotRead pure
  -- The file of the carried ids marks a new first sync until its end
  running <- isJust <$> (readCarried generation >>= either cannotRead pure)
  -- The node only when the question says what a new first sync costs on it
  sync <- if or paid then Just <$> facts else pure Nothing
  let added = AddFacts {followed = labels accounts.followed, added = zip (labels accounts.added) paid, sync, running}
      (question, onYes, notAsked) = case sync of
        Just node
          -- No request is pending here: 'settle' begins a new first sync
          -- for one
          | addSyncRunning added -> ((adding tell.audience settings.advice added) {cannot = Other notAddedNow, agreedLine = Nothing}, (,every accounts) <$> switchGeneration settings tell mode Nothing (every accounts) node, notAddedNow)
        _ -> (adding tell.audience settings.advice added, (mode, every accounts) <$ writeKept network generation (every accounts), cannotAskAdd)
      notAddedNow = cannotAskAddRunning tell.audience settings.advice
  yes <- answered tell questions question
  if yes then onYes else (mode, accounts.followed) <$ tell.logged notAsked

-- | The id of the index ("Haskoin.Indexer.Managed.IndexId"): a new one
-- at the first start, which 'settle' writes; the one that the folder
-- keeps at a later start.
indexIdFor :: Tell -> FilePath -> WalletStart -> IO IndexId
indexIdFor tell index = \case
  FirstStart _ -> newIndexId
  LaterStart _ _ -> keptIndexId index >>= either (\why -> failWith tell (Other ("The folder " <> index <> " holds a wallet index, and " <> why <> "."))) pure

-- | A new first sync, after its question ('switchGeneration'), given
-- the request that the index has not taken, if any. A no to a request
-- leaves it: the next start asks again.
startNewSync :: (KnownNetwork n) => Settings n -> Tell -> Questions -> ModeFile -> Maybe RequestId -> [Descriptor] -> QuestionFacts -> IO ModeFile
startNewSync settings tell questions mode pending accounts facts = do
  let question = newFirstSync tell.audience facts
  askWallet tell questions (maybe question (const question {no = noRequestedSync (requestPath settings.folders.index)}) pending)
  switchGeneration settings tell mode pending accounts facts

-- | The start of a new first sync, once the user said yes, given the
-- request that the index has not taken, if any: the next generation
-- written, made live by the mode file, and the one before deleted. Its
-- mode file. The run ends when the generation cannot be written: for
-- lack of room, which 'newGeneration' checks before it writes, or a
-- write that fails, which leaves the generation before live.
--
-- The rewrite of the mode file that makes the next generation live also
-- takes the request: it writes its id, in the one durable step of the
-- switch. Every failure before it leaves the id before, and the next
-- start finds the request pending again; every start after it finds the
-- ids equal ("Haskoin.Indexer.Wallet.Mode.Request").
switchGeneration ::
  (KnownNetwork n) =>
  Settings n ->
  Tell ->
  ModeFile ->
  Maybe RequestId ->
  [Descriptor] ->
  QuestionFacts ->
  IO ModeFile
switchGeneration settings tell mode pending accounts facts = do
  let network = settings.network
      index = settings.folders.index
      next = nextGeneration mode.live
      before = index </> generationFolder mode.live
      after = index </> generationFolder next
      kinds = walletSettings network
      cannot :: String -> IO a
      cannot why = failWith tell (Other ("Cannot start a new first sync in " <> index <> ": " <> why <> "."))
      changed = mode {live = next, reindex = if facts.node == IndexersNode then Just ReindexWanted else Nothing, request = pending <|> mode.request}
  tell.said ("Starting a new first sync of the wallet index in " <> after <> ".")
  written <- try @IOException $ do
    newGeneration kinds (seenWidth mode.width) before after (chainSettings network accounts) >>= either cannot pure
    writeKept network after accounts
    writeModeFile index changed
  either (cannot . startFailed) pure written
  removeDirectoryRecursive before
  pure changed

-- | The RPC of the node, where it answers, which its REST shares, how the
-- program names it, and the version that the node gave at the start.
-- The RPC says who runs the node.
data Linking = Linking
  { rpc :: !Rpc,
    address :: !RpcAddress,
    described :: !String,
    version :: !(Maybe NodeVersion),
    -- | where the follower claims a node of the user's before it prunes
    -- it ("Haskoin.Indexer.Wallet.Node.Claim")
    claimPlace :: !(Maybe ClaimPlace),
    -- | the folder of the locks in the folder of the programs, where the
    -- running index also locks its claim ("Haskoin.Indexer.FolderLock")
    locks :: !FilePath
  }

-- | Opens the wallet index of the mode file, follows the node and serves
-- the answers on a socket bound already, given what sets the action of a
-- signal, until a signal or a failure of the follower that lasts: see the
-- head of the module.
follow ::
  (KnownNetwork n) =>
  Settings n ->
  Tell ->
  ModeWriter ->
  [Descriptor] ->
  Linking ->
  Socket ->
  (IO () -> IO ()) ->
  IO ()
follow settings tell writer accounts linking socket onSignal = do
  mode <- currentMode writer
  let network = settings.network
      index = settings.folders.index
      kinds = addressKinds network
      generation = index </> generationFolder mode.live
      limits = (factsOf network).walletNode
      host = linking.address.host
      port = linking.address.port
  cores <- (`serverCoresOn` settings) <$> getNumProcessors
  setNumCapabilities cores
  tell.said ("Opening the wallet index of " <> show (length accounts) <> (if length accounts == 1 then " account" else " accounts") <> " in " <> index <> ".")
  withFollower tell network generation (openWallet (walletSettings network) (seenWidth mode.width) generation (chainSettings network accounts) quietHooks) $ \readers -> do
    node <- newNode network linking.rpc linking.version FromRest
    gate <- newGate (turnsOn cores)
    stop <- newTVarIO False
    bracket (newConnection defaultSettings host port) closeConnection $ \routes -> do
      let serving =
            Serving
              { network,
                node = nodeAnswers HealthLimits {blockTimeout = settings.blockTimeout, txTimeout = settings.txTimeout} (showVersion Paths.version) node,
                readBlock = Range.readBlock routes kinds,
                nodeFacts = (\state -> state.facts) <$> readNodeState node,
                advice = settings.advice
              }
      source <- followerSource serving readers
      claimHold <- newClaimHold linking.locks
      let access = NodeAccess {node, restHost = host, restPort = port, modeWriter = writer, claimPlace = linking.claimPlace, claimHold}
          app = compressed (application tell.logged defaultLimits gate source)
          ready = do
            tell.said ("Serving the wallet index on " <> walletHost <> ":" <> show settings.port <> " with " <> show cores <> " cores.")
            tell.said ("It follows the node through its RPC at " <> linking.described <> ", its REST interface and its ZeroMQ notifications.")
          following = withAsync (tellCourse network tell settings.advice node readers) $ \_ ->
            trySync (followWallet (followSettings kinds limits.budget limits.ceiling settings.advice) access readers tell.logged (readTVar stop >>= check)) >>= \case
              Right StoppedBySignal -> pure Nothing
              -- Written in the log by the follower
              Right (EndedFor why) -> pure (Just (WalletStopped why))
              Right end@(EndedDamaged _) -> pure (Just (IndexDamaged (describeEnded end)))
              Left failure -> do
                let why = "Cannot follow the chain: " <> show failure
                Just (WalletStopped why) <$ trySync (tell.logged (describeEnded (EndedFor why)))
          halt running = atomically (writeTVar stop True) >> void (waitCatch running)
      served <- serveBeside tell Listen {socket, host = walletHost, port = settings.port, ready} onSignal Work {run = following, halt} app
      -- The line of the failure is in the log already
      mapM_ (throwIO . RunFailed) served

-- | Opens the wallet index, given the open, and runs an action on its
-- readers: the files of the index are closed after the action, however
-- it ends, and when the index cannot be shared. The open runs with
-- asynchronous exceptions masked, as the start of a bracket: a stop by a
-- signal then lands before the open, or once its files are in the hands
-- of the close.
withFollower ::
  Tell ->
  Network n ->
  FilePath ->
  IO (Either String (Wallet n)) ->
  (Index.Readers n (Follower n) -> IO a) ->
  IO a
withFollower tell network generation open action = mask $ \restore -> do
  -- A failure of the open closes what it opened
  wallet <- open >>= either (cannot "open") pure
  readers <- (shareWallet network wallet >>= either (cannot "read") pure) `onException` closeWallet wallet
  restore (action readers) `finally` closeFollower readers
  where
    cannot :: String -> String -> IO a
    cannot verb why = failWith tell (Other ("Cannot " <> verb <> " the wallet index in " <> generation <> ": " <> why <> "."))

-- | Says how the wallet index follows the node, for the whole run. On
-- the standard output, as the progress of the first build: how far the
-- index has read the node's chain, once the node's height is known, then
-- every 30 seconds at most, and once when it has the node's chain. The
-- index at the node's best block has the chain only once the node no
-- longer downloads it ('nodeDownloads'), as at a first start on the node
-- of the indexer: until then, why, then how far every 30 seconds at
-- most, as a new first sync that waits says it ('syncWaitLine'), which
-- tells its own wait; and only once the first sync of the index has
-- ended, when the answers take questions about addresses
-- ('Haskoin.Indexer.Wallet.Index.walletSync'). In the log, each later
-- change of the stage: a node behind the index, and its end; and the
-- addresses refused for blocks that the index did not keep, once the
-- index has the node's chain and each time that more are ('refusedLine'),
-- in the words of the caller that start a new first sync. It peeks at the
-- state that the routes read, and at what the node said of itself last, every half
-- second, and holds only the keys of the refused addresses told.
tellCourse :: (KnownNetwork n) => Network n -> Tell -> String -> Follow.Node n -> Index.Readers n (Follower n) -> IO ()
tellCourse network tell advice node readers = reading Nothing
  where
    reading :: Maybe Double -> IO ()
    reading lastLine = do
      follower <- peekReaders readers
      now <- getMonotonicTime
      let newest = newestHeight follower.wallet
      case follower.stage of
        Syncing
          | Just height <- follower.nodeHeight,
            maybe True (\time -> now - time >= progressSeconds) lastLine ->
              tell.said (readingLine newest height) >> wait >> reading (Just now)
          | otherwise -> wait >> reading lastLine
        Following -> settling Nothing
        Ended _ -> pure ()
        behind -> tell.said (describeStage behind) >> following behind Set.empty
    -- At the node's best block, until the node no longer downloads the
    -- chain, with the reason told last and the second of its last line
    settling :: Maybe (WaitReason, Double) -> IO ()
    settling told = do
      follower <- peekReaders readers
      state <- readNodeState node
      now <- getMonotonicTime
      let newest = newestHeight follower.wallet
      case (follower.stage, state.facts) of
        (Following, Just facts)
          | nodeDownloads network facts newest -> do
              let (next, line) = syncWaitLine told now SyncWait {why = NodeDownloads, newest, bestHeader = fromIntegral facts.headers}
              unless (isJust (Index.walletCarried follower.wallet)) (mapM_ tell.said line)
              wait >> settling next
          -- The mark of the first sync goes a moment after the node's
          -- download, once the follower has seen the node whole
          | Index.walletSync follower.wallet == Just Index.FirstSyncRuns -> wait >> settling told
          | otherwise -> tell.said (caughtUpLine newest) >> following Following Set.empty
        -- What the node says of itself is not known yet
        (Following, Nothing) -> wait >> settling told
        (Ended _, _) -> pure ()
        (stage, _) -> tell.said (describeStage stage) >> following stage Set.empty
    -- The stage and the keys of the refused addresses that the log has told
    following :: Stage -> Set AddressKey -> IO ()
    following told refused = do
      follower <- peekReaders readers
      let now = refusedKeys follower.wallet
      unless (now `Set.isSubsetOf` refused) $
        mapM_ (tell.logged . Text.unpack) (uncurry (refusedLine advice) (newlyRefused network follower.wallet refused))
      case follower.stage of
        -- The follower writes why in the log
        Ended _ -> pure ()
        stage
          | sameStage stage told -> wait >> following told now
          | otherwise -> tell.logged (describeStage stage) >> wait >> following stage now
    wait = threadDelay 500000

-- | Whether two stages are the same for the log, whatever the heights of
-- a node behind: a node that downloads its blocks again climbs one at a
-- time, and its line says so once. A disagreement of the node's REST and
-- RPC is said once too, whatever its blocks.
sameStage :: Stage -> Stage -> Bool
sameStage a b = case (a, b) of
  (NodeBehind _ _, NodeBehind _ _) -> True
  (NodeDisagrees _, NodeDisagrees _) -> True
  _ -> a == b

-- | The accounts, by their type and their origin, as the question names
-- them.
labels :: [Descriptor] -> [String]
labels = map (Text.unpack . accountLabel)

-- | The bytes of the block and undo files of a folder of blocks, or 0
-- when it is not there.
filesBytes :: FilePath -> IO Word64
filesBytes folder = do
  there <- doesDirectoryExist folder
  if not there
    then pure 0
    else do
      names <- filter (\name -> any (`isPrefixOf` name) ["blk", "rev"]) <$> listDirectory folder
      sum <$> mapM (\name -> fromIntegral . fileSize <$> getFileStatus (folder </> name)) names
