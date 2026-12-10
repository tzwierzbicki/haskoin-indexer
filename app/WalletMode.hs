{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | Wallet mode: the program follows the accounts of one wallet only, on
-- a node that it prunes as it reads, or on a node that the user runs,
-- and answers the routes that hw asks about them
-- ("Haskoin.Indexer.Wallet.Follow").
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
-- either question, as at the first start ('claimBeforeQuestion'): the
-- follower would refuse it after a yes that had written already.
--
-- __A new first sync.__ With @--new-sync@, a later
-- start asks its own question, then writes the next generation from the
-- live one ("Haskoin.Indexer.Wallet.NewSync"), with the file of the
-- accounts in it, and makes it live by a rewrite of the mode file: on the
-- node that the indexer runs, with @reindex wanted@. Then it deletes the
-- generation before, and goes on as any start, from the first block. All
-- of it before the node is started: the node that the indexer runs gets
-- @-reindex@ at each start while the mode file says @wanted@, and the
-- field says @started@ as soon as the node answers, so that no later
-- start, of the program or of the node after an end of its own, downloads
-- the chain once more. The id of the index stays: the node is still the
-- index's own.
--
-- __The node.__ The node that the indexer runs ("NodeStart") is pruned,
-- confined, and stopped when the indexer ends, whatever the end
-- ("Haskoin.Indexer.Managed.Node.withWalletNode"). Its folder may hold
-- the blocks of another, as the node of a whole index: the question then
-- says that wallet mode deletes them, and only a yes at a terminal, never
-- @--yes@, lets the node run there ('nodeQuestion'). A node of the user's
-- (@--node@) must answer REST, and prune by hand or keep its blocks
-- ("Haskoin.Indexer.Wallet.Node.Kind"); the first start refuses any other
-- before its question. Every start refuses a node of the user's that
-- was loaded from a snapshot and still validates the chain below it.
-- Every start, with either node, first refuses a node of another network
-- than @--net@ ('checkedVersion'), before any other question to the node
-- and any call that changes it; with a node of the user's, also before
-- the question and the files that 'settle' writes. The node that the
-- indexer runs starts after them, since its folder notes the id of the
-- index, with the chain of @--net@: its check runs once it answers. That
-- check asks a node that answers; a data folder that holds only the
-- blocks of another network is refused before, by its files
-- ("NodeStart").
--
-- __Cores.__ The wallet index derives the addresses of its first window,
-- reads blocks and answers on @--cores@ capabilities, 4 by default,
-- from its open on: wallet mode builds nothing on every core.
--
-- __Stopping.__ As for the whole index ("Serve"), the server stops
-- first; then the follower, told to stop, ends where it is and turns the
-- network of the node on again if it turned it off; then its files are
-- closed, after the last answer; and the node stops last. A failure of
-- the follower that lasts closes the server, and the program ends with
-- the code 1, its node stopped.
module WalletMode
  ( WalletStart (..),
    runWalletMode,
  )
where

import Control.Concurrent (setNumCapabilities, threadDelay)
import Control.Concurrent.Async (waitCatch, withAsync)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, writeTVar)
import Control.Exception (IOException, bracket, finally, try)
import Control.Monad (forM_, unless, void, when)
import Data.List (isPrefixOf)
import Data.Maybe (isJust, maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as Text
import Data.Version (showVersion)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import GHC.Conc (getNumProcessors)
import Haskoin.Indexer.Build.Drive (freeBytes)
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Managed.Answer (saysYes)
import Haskoin.Indexer.Managed.Choice (NodeChoice (..))
import Haskoin.Indexer.Managed.Command (NodeSettings (..))
import Haskoin.Indexer.Managed.IndexId (IndexId, keptIndexId, newIndexId, writeIndexId)
import Haskoin.Indexer.Managed.Node (Cleared, OthersFolder (..), agreed, checkNodeFolder, describeOtherOwner, describeStartFailure, withWalletNode)
import Haskoin.Indexer.Managed.Nodes (LinkedNode (..), withLinkedNode)
import Haskoin.Indexer.Managed.Room (walletIndexShortOf, walletShortOf)
import Haskoin.Indexer.Managed.Sync (readiness)
import Haskoin.Indexer.Networks (NetworkFacts (..), WalletNode (..), factsOf)
import Haskoin.Indexer.Node.Rest (chainInfo, restIsOff)
import Haskoin.Indexer.Node.Rest.Client (closeConnection, defaultSettings, describeFailure, newConnection)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..), Rpc, RpcAddress (..), describeRpcAddress, describeRpcFailure, newRpc)
import Haskoin.Indexer.Node.Rpc qualified as Rpc
import Haskoin.Indexer.Node.Version (NodeVersion)
import Haskoin.Indexer.Options (Options (..), blocksPath, cookiePath, descriptorsSource, rpcAddressOf, serverCoresOn)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), RunBy (..), newNode, readNodeState)
import Haskoin.Indexer.Follow.Node qualified as Follow
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.Descriptor (Descriptor, accountLabel)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (inputRefusalText)
import Haskoin.Indexer.Wallet.Follow (Ended (..), Follower (..), NodeAccess (..), closeFollower, describeEnded, followSettings, followWallet, followerSource, shareWallet)
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..), SyncWait (..), WaitReason (..), caughtUpLine, describeStage, nodeDownloads, progressSeconds, readingLine, syncWaitLine)
import Haskoin.Indexer.Wallet.Index (newestHeight, openWallet, peekReaders, quietHooks, walletSettings)
import Haskoin.Indexer.Wallet.Index qualified as Index
import Haskoin.Indexer.Wallet.Input (inputAccounts, readSource)
import Haskoin.Indexer.Wallet.Added (addedPast)
import Haskoin.Indexer.Wallet.Kept (Given (..), chainSettings, followedAlready, givenAgain, leftOut, readKept, writeKept)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..), Reindex (..), Width, firstGeneration, generationFolder, newModeFile, nextGeneration, reindexArguments, seenWidth)
import Haskoin.Indexer.Wallet.Mode.Folder (ModeWriter, changeMode, currentMode, hardLinksWork, newModeWriter, removeUnnamed, writeModeFile)
import Haskoin.Indexer.Wallet.NewSync (newGeneration, startFailed)
import Haskoin.Indexer.Wallet.Mode.Question
import Haskoin.Indexer.Wallet.Mode.Question qualified as Question
import Haskoin.Indexer.Wallet.Mode.Start (Refusal (..), describeRefusal, walletHost)
import Haskoin.Indexer.Wallet.Node.Calls (chainValidation, claimRefusalNow, networkRefusal, nodeBlocks, nodeFacts, othersClaim)
import Haskoin.Indexer.Wallet.Node.Claim (ClaimPlace (..), newClaimHold)
import Haskoin.Indexer.Wallet.Node.Kind (KindRefusal (..), NodeBlocks (..), NodeKind (..), Pruning (..), Validation (..), describeKindRefusal, kindOf)
import Haskoin.Indexer.Wallet.Rest.Range qualified as Range
import Haskoin.Indexer.Wallet.Store.Small (readCarried, writeFirstSync)
import Haskoin.Indexer.Wallet.Web.Published (Serving (..), newlyRefused, refusedKeys, refusedLine)
import Haskoin.Indexer.Web.Answers (nodeAnswers)
import Haskoin.Indexer.Web.Application (application)
import Haskoin.Indexer.Web.Compress (compressed)
import Haskoin.Indexer.Web.Gate (newGate, turnsOn)
import Haskoin.Indexer.Web.Health (HealthLimits (..), beforeFollowing)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Network.Data (Network (..))
import Lines (Log, ask, failWith, logLine, say, warn)
import NodeStart (Preparation (..), indexerHome, prepareNode, startVersion, tellNode)
import Paths_haskoin_indexer qualified as Paths
import Serve (Listen (..), Work (..), serveBeside)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, listDirectory, removeDirectoryRecursive)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (hIsTerminalDevice, stdin)
import System.Posix.Files (fileSize, getFileStatus, setFileCreationMask, setFileMode)

-- | How a start of wallet mode begins.
data WalletStart
  = -- | the first start, with the width of the fingerprints of the new
    -- index
    FirstStart !Width
  | -- | a later start, with the mode file of the index
    LaterStart !ModeFile

-- | Runs wallet mode beside the node of the choice, given the home
-- folder, the folder of the index and what sets the action of a signal.
-- Returns when a signal stopped the server.
runWalletMode :: Options -> Log -> FilePath -> FilePath -> NodeChoice -> WalletStart -> (IO () -> IO ()) -> IO ()
runWalletMode options logs home index choice start onSignal = do
  -- The files of the index give every address of the wallet: they are
  -- its owner's alone, as hw keeps ~/.hw
  _ <- setFileCreationMask 0o077
  setFileMode index 0o700
  accounts <- accountsOf options index start
  case choice of
    TheirNode folder -> theirNode options logs home index start accounts folder onSignal
    OwnNode -> ownNode options logs home index start accounts onSignal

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
accountsOf :: Options -> FilePath -> WalletStart -> IO Accounts
accountsOf options index = \case
  FirstStart _ -> do
    -- The start refuses a first start without the option
    given <- maybe (pure []) (readGiven options.network) options.descriptors
    hardLinksWork index >>= either (failWith . describeRefusal index . NoHardLinks) pure
    pure Accounts {followed = given, added = []}
  LaterStart mode -> do
    removed <- removeUnnamed index mode
    forM_ removed (\name -> say ("Deleted " <> (index </> name) <> ", a folder of the wallet index that it no longer uses."))
    kept <- readKept options.network (index </> generationFolder mode.live) >>= either (\why -> failWith ("The folder " <> index <> " holds a wallet index, and " <> why)) pure
    given <- mapM (readGiven options.network) options.descriptors
    let new = maybe [] (\again -> (givenAgain kept again).new) given
        left = maybe [] (leftOut kept) given
    -- An account left out stays: see "Haskoin.Indexer.Wallet.Kept"
    unless (null left) (mapM_ say (lines (leftOutText (labels left))))
    when (isJust given && null new && null left) (say followedAlready)
    pure Accounts {followed = kept, added = new}

-- | The accounts of the file of @--descriptors@, or of the standard
-- input; or the program ends with a line for each refusal.
readGiven :: Network -> FilePath -> IO [Descriptor]
readGiven network path = do
  read' <- readSource (descriptorsSource path)
  case either (Left . pure) (inputAccounts network) read' of
    Right accounts -> pure accounts
    Left refusals -> mapM_ (warn . Text.unpack . inputRefusalText) refusals >> exitFailure

-- | Wallet mode beside a node that the user runs: see the head of the
-- module.
theirNode :: Options -> Log -> FilePath -> FilePath -> WalletStart -> Accounts -> FilePath -> (IO () -> IO ()) -> IO ()
theirNode options logs home index start accounts folder onSignal = do
  let network = options.network
  address <- either failWith pure (rpcAddressOf options)
  rpc <- newRpc address (cookiePath network folder)
  let described = describeRpcAddress address
  version <- checkedVersion network address rpc
  -- At every start: a node loaded from a snapshot lacks the blocks below it
  chainValidation rpc >>= \case
    Left failure -> failWith (describeRpcFailure address failure)
    Right NotValidated -> failWith (describeKindRefusal InBackground)
    Right Validated -> pure ()
  identity <- indexIdFor index start
  let place = ClaimPlace {folder, index = identity}
      factsWith newSync = (\(node, size) -> QuestionFacts {accounts = labels (every accounts), node, chain = max size (factsOf network).walletNode.chain}) <$> usersNode newSync rpc address folder
  case start of
    FirstStart _ -> do
      -- Another index's claim says why its node lacks blocks
      othersClaim network rpc place >>= mapM_ failWith
      facts <- factsWith False
      -- Before the question: a node that prunes on request serves one index
      case facts.node of
        PrunedNode {} -> claimRefusalNow network rpc place >>= mapM_ failWith
        _ -> pure ()
      askWallet options logs (firstSync facts)
      free <- freeBytes index
      mapM_ failWith (walletIndexShortOf network index free)
    LaterStart _
      -- Before the question of an add or of a new first sync, whose yes
      -- writes: the follower would refuse the node after it
      | options.newSync || not (null accounts.added) -> claimBeforeQuestion network rpc address place
      | otherwise -> pure ()
  (mode, followed) <- settle options logs index start accounts identity (factsWith True)
  writer <- newModeWriter index mode
  follow options logs index writer followed Linking {rpc, address, described, version, runBy = RunByUser, claimPlace = Just place, locks = indexerHome home </> "locks"} onSignal

-- | The refusal of a node of the user's that deletes its blocks on
-- request, before a question of a later start: the follower claims such
-- a node at each start, and refuses it when another index claimed it or
-- when it cannot be claimed ("Haskoin.Indexer.Wallet.Node.Claim"). Asked
-- after the yes, it would refuse a start whose answer had written the
-- accounts or the next generation already. Reads, and writes nothing.
claimBeforeQuestion :: Network -> Rpc -> RpcAddress -> ClaimPlace -> IO ()
claimBeforeQuestion network rpc address place =
  nodeBlocks rpc >>= \case
    Left failure -> failWith (describeRpcFailure address failure)
    Right NodeBlocks {pruning = ByHand _} -> claimRefusalNow network rpc place >>= mapM_ failWith
    Right _ -> pure ()

-- | The checks of a node at every start, with either node, before any
-- other question to it and any call that changes it: its program and
-- its version ('startVersion'), then its network
-- ("Haskoin.Indexer.Wallet.Node.Network"). The version; or the program
-- ends with the refusal.
checkedVersion :: Network -> RpcAddress -> Rpc -> IO (Maybe NodeVersion)
checkedVersion network address rpc = do
  version <- startVersion network (describeRpcAddress address) rpc
  nodeFacts rpc >>= \case
    Left failure -> failWith (describeRpcFailure address failure)
    Right (chain, _) -> mapM_ failWith (networkRefusal network rpc chain)
  pure version

-- | What wallet mode does with a node of the user's, for the question of
-- the first sync or of a new first sync, given which, with the bytes of
-- its blocks; or the program ends with the refusal of the node. A node
-- with @prune=1@ is one that the first sync prunes. A new first sync
-- reads its blocks again, as those of a node that keeps them, while it
-- holds them all; one that has deleted its first blocks, which the first
-- sync refuses, is taken, with the question telling the user to start it
-- with -reindex.
usersNode :: Bool -> Rpc -> RpcAddress -> FilePath -> IO (Node, Word64)
usersNode newSync rpc address folder = do
  blocks <- nodeBlocks rpc >>= either (failWith . describeRpcFailure address) pure
  rest <-
    bracket (newConnection defaultSettings address.host address.port) closeConnection chainInfo >>= \case
      Right _ -> pure True
      Left failure
        | restIsOff failure -> pure False
        | otherwise -> failWith ("The node's REST does not answer: " <> describeFailure failure)
  node <- case (kindOf Nothing rest blocks, newSync) of
    (Left (FirstBlocksGone _), True) -> pure (PrunedNode folder blocks.size)
    (Right PrunesByHand, False) -> pure (PrunedNode folder blocks.size)
    (Right _, _) -> pure (uncurry KeptNode (keptMinutes blocks.size))
    (Left refusal, _) -> failWith (describeKindRefusal refusal)
  pure (node, blocks.size)

-- | Wallet mode beside the node that it runs: see the head of the module.
ownNode :: Options -> Log -> FilePath -> FilePath -> WalletStart -> Accounts -> (IO () -> IO ()) -> IO ()
ownNode options logs home index start accounts onSignal = do
  let network = options.network
  identity <- indexIdFor index start
  let first folder = checkNodeFolder identity network folder >>= nodeQuestion options logs start accounts
  (folder, program, cleared) <- prepareNode options home index Preparation {short = \folder -> walletShortOf network folder index, first}
  (mode, followed) <- settle options logs index start accounts identity (pure QuestionFacts {accounts = labels (every accounts), node = IndexersNode, chain = (factsOf network).walletNode.chain})
  writer <- newModeWriter index mode
  let settings ports = NodeSettings {binary = program, folder, network, ports}
      -- Asked at each start of the node, its starts again included
      reindexing = (\now -> reindexArguments now.reindex) <$> currentMode writer
  when (mode.reindex == Just ReindexWanted) (say "The node of the indexer starts with -reindex: it deletes its blocks, and downloads the whole chain again.")
  ran <- withLinkedNode readiness settings (withWalletNode (tellNode logs) cleared reindexing) $ \linked -> do
    -- It answers: no start from now on gives it -reindex again
    _ <- changeMode writer (\now -> pure (now.reindex == Just ReindexWanted)) (\now -> now {reindex = Just ReindexStarted})
    let address = Rpc.rpcAddress linked.rpc
        described = describeRpcAddress address
    version <- checkedVersion network address linked.rpc
    follow options logs index writer followed Linking {rpc = linked.rpc, address, described, version, runBy = RunByIndexer, claimPlace = Nothing, locks = indexerHome home </> "locks"} onSignal
  either (failWith . describeStartFailure) pure ran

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
nodeQuestion :: Options -> Log -> WalletStart -> Accounts -> Either OthersFolder Cleared -> IO Cleared
nodeQuestion options logs start accounts = \case
  Right cleared -> cleared <$ case start of
    FirstStart _ -> askWallet options logs (firstSync (facts IndexersNode))
    LaterStart _ -> pure ()
  Left others -> do
    size <- filesBytes (blocksPath options.network others.folder)
    let owner = describeOtherOwner others.owner
        question = case start of
          FirstStart _ -> firstSync (facts (Question.OthersFolder others.folder owner size))
          LaterStart _ -> nodeFolder others.folder owner size
    -- The one rule: at the terminal only, and without one, say what to do
    agreed others <$ askWallet options logs question {cannot = cannotAskNodeFolder others.folder owner size, agreedLine = Nothing}
  where
    facts node = QuestionFacts {accounts = labels (every accounts), node, chain = (factsOf options.network).walletNode.chain}

-- | A question of wallet mode: what it says, with the line that waits,
-- then without it, and the lines of a no, of no terminal, and of a yes
-- of @--yes@.
data Question = Question
  { asked :: !String,
    text :: !String,
    no :: !String,
    cannot :: !String,
    -- | the line of the log after a yes of @--yes@; 'Nothing' for a
    -- question that only the user at the terminal answers
    -- ('TerminalOnly')
    agreedLine :: !(Maybe String)
  }

-- | The question before the first sync.
firstSync :: QuestionFacts -> Question
firstSync facts = Question (firstSyncQuestion facts) (firstSyncText facts) noFirstSync cannotAskFirstSync (Just agreedFirstSync)

-- | The question before a new first sync.
newFirstSync :: QuestionFacts -> Question
newFirstSync facts = Question (newSyncQuestion facts) (newSyncText facts) noNewSync cannotAskNewSync (Just agreedNewSync)

-- | The question of a node folder that holds the blocks of another, at a
-- later start: 'nodeQuestion' says who may answer it.
nodeFolder :: FilePath -> String -> Word64 -> Question
nodeFolder folder owner size = Question (nodeFolderQuestion folder owner size) (nodeFolderText folder owner size) noNodeFolder (cannotAskNodeFolder folder owner size) Nothing

-- | The question of accounts that a later start adds.
adding :: AddFacts -> Question
adding facts = Question (addQuestion facts) (addText facts) noAdd cannotAskAdd (Just agreedAdd)

-- | Asks a question of wallet mode on the terminal, and ends the program
-- on any answer but a yes. With @--yes@, for a question that it may
-- answer, or without a terminal, the log keeps the text of the question,
-- then the yes, or the program ends with the line of no terminal.
askWallet :: Options -> Log -> Question -> IO ()
askWallet options logs question = answered options logs question >>= \yes -> unless yes (failWith question.cannot)

-- | The answer to a question of wallet mode: 'True' for a yes, at the
-- terminal or of @--yes@ ('asking'), whose text the log then keeps; any
-- other answer at the terminal ends the program. Without a terminal and
-- without a yes of @--yes@, the log keeps the text, and 'False'.
answered :: Options -> Log -> Question -> IO Bool
answered options logs question = do
  terminal <- hIsTerminalDevice stdin
  case asking (maybe TerminalOnly (const TerminalOrYes) question.agreedLine) terminal options.yes of
    Ask -> ask question.asked >>= \answer -> True <$ unless (saysYes answer) (failWith question.no)
    Agreed -> True <$ mapM_ (logLine logs) (lines question.text <> maybeToList question.agreedLine)
    CannotAsk -> False <$ mapM_ (logLine logs) (lines question.text)

-- | The mode file of the index, and the accounts that it follows, given
-- the id of the index and how to learn the facts of the node that the
-- question of a new first sync, or of an account added with a past,
-- says. At the first start, the mode file is written with the file of
-- the accounts and the id of the index before it, once every question
-- is answered, and before the node starts. A later start with
-- @--new-sync@ starts a new first sync, of the added accounts
-- too; without it, a later start adds them after their question: see the
-- head of the module.
settle :: Options -> Log -> FilePath -> WalletStart -> Accounts -> IndexId -> IO QuestionFacts -> IO (ModeFile, [Descriptor])
settle options logs index start accounts identity facts = case start of
  LaterStart mode
    | options.newSync -> (,every accounts) <$> (startNewSync options logs index mode (every accounts) =<< facts)
    | null accounts.added -> pure (mode, accounts.followed)
    | otherwise -> addAccounts options logs index mode accounts facts
  FirstStart width -> do
    let mode = newModeFile options.network width
        generation = index </> generationFolder firstGeneration
    -- Left by a first start that stopped before the mode file, maybe
    createDirectoryIfMissing False generation
    setFileMode generation 0o700
    writeKept options.network generation accounts.followed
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
-- when the program cannot ask. See the head of the module.
addAccounts :: Options -> Log -> FilePath -> ModeFile -> Accounts -> IO QuestionFacts -> IO (ModeFile, [Descriptor])
addAccounts options logs index mode accounts facts = do
  let network = options.network
      generation = index </> generationFolder mode.live
      settings = walletSettings (addressKinds network)
      cannotRead :: String -> IO a
      cannotRead why = failWith ("Cannot read the wallet index in " <> generation <> ": " <> why <> ".")
  paid <- addedPast settings (seenWidth mode.width) generation [chainSettings network [account] | account <- accounts.added] >>= either cannotRead pure
  -- The file of the carried ids marks a new first sync until its end
  running <- isJust <$> (readCarried generation >>= either cannotRead pure)
  -- The node only when the question says what a new first sync costs on it
  sync <- if or paid then Just <$> facts else pure Nothing
  let added = AddFacts {followed = labels accounts.followed, added = zip (labels accounts.added) paid, sync, running}
      (question, onYes, notAsked) = case sync of
        Just node
          | addSyncRunning added -> ((adding added) {cannot = cannotAskAddRunning, agreedLine = Nothing}, (,every accounts) <$> switchGeneration options index mode (every accounts) node, cannotAskAddRunning)
        _ -> (adding added, (mode, every accounts) <$ writeKept network generation (every accounts), cannotAskAdd)
  yes <- answered options logs question
  if yes then onYes else (mode, accounts.followed) <$ logLine logs notAsked

-- | The id of the index ("Haskoin.Indexer.Managed.IndexId"): a new one
-- at the first start, which 'settle' writes; the one that the folder
-- keeps at a later start.
indexIdFor :: FilePath -> WalletStart -> IO IndexId
indexIdFor index = \case
  FirstStart _ -> newIndexId
  LaterStart _ -> keptIndexId index >>= either (\why -> failWith ("The folder " <> index <> " holds a wallet index, and " <> why <> ".")) pure

-- | A new first sync, after its question ('switchGeneration').
startNewSync :: Options -> Log -> FilePath -> ModeFile -> [Descriptor] -> QuestionFacts -> IO ModeFile
startNewSync options logs index mode accounts facts = do
  askWallet options logs (newFirstSync facts)
  switchGeneration options index mode accounts facts

-- | The start of a new first sync, once the user said yes: the next
-- generation written, made live by the mode file, and the one before
-- deleted. Its mode file. The program ends when the generation cannot be
-- written: for lack of room, which 'newGeneration' checks before it
-- writes, or a write that fails, which leaves the generation before live.
switchGeneration :: Options -> FilePath -> ModeFile -> [Descriptor] -> QuestionFacts -> IO ModeFile
switchGeneration options index mode accounts facts = do
  let network = options.network
      next = nextGeneration mode.live
      before = index </> generationFolder mode.live
      after = index </> generationFolder next
      settings = walletSettings (addressKinds network)
      cannot why = failWith ("Cannot start a new first sync in " <> index <> ": " <> why <> ".")
      changed = mode {live = next, reindex = if facts.node == IndexersNode then Just ReindexWanted else Nothing}
  say ("Starting a new first sync of the wallet index in " <> after <> ".")
  written <- try @IOException $ do
    newGeneration settings (seenWidth mode.width) before after (chainSettings network accounts) >>= either cannot pure
    writeKept network after accounts
    writeModeFile index changed
  either (cannot . startFailed) pure written
  removeDirectoryRecursive before
  pure changed

-- | The RPC of the node, where it answers, which its REST shares, how the
-- program names it, the version that the node gave at the start, and who
-- runs the node.
data Linking = Linking
  { rpc :: !Rpc,
    address :: !RpcAddress,
    described :: !String,
    version :: !(Maybe NodeVersion),
    runBy :: !RunBy,
    -- | where the follower claims a node of the user's before it prunes
    -- it ("Haskoin.Indexer.Wallet.Node.Claim")
    claimPlace :: !(Maybe ClaimPlace),
    -- | the folder of the locks in the home folder, where the running
    -- index also locks its claim ("Haskoin.Indexer.FolderLock")
    locks :: !FilePath
  }

-- | Opens the wallet index of the mode file, follows the node and serves
-- the answers, until a signal or a failure of the follower that lasts:
-- see the head of the module.
follow :: Options -> Log -> FilePath -> ModeWriter -> [Descriptor] -> Linking -> (IO () -> IO ()) -> IO ()
follow options logs index writer accounts linking onSignal = do
  mode <- currentMode writer
  let network = options.network
      kinds = addressKinds network
      generation = index </> generationFolder mode.live
      limits = (factsOf network).walletNode
      host = linking.address.host
      port = linking.address.port
  cores <- (`serverCoresOn` options) <$> getNumProcessors
  setNumCapabilities cores
  say ("Opening the wallet index of " <> show (length accounts) <> (if length accounts == 1 then " account" else " accounts") <> " in " <> index <> ".")
  wallet <- openWallet (walletSettings kinds) (seenWidth mode.width) generation (chainSettings network accounts) quietHooks >>= either (\why -> failWith ("Cannot open the wallet index in " <> generation <> ": " <> why <> ".")) pure
  readers <- shareWallet network wallet
  node <- newNode network linking.rpc linking.version linking.runBy FromRest
  gate <- newGate (turnsOn cores)
  stop <- newTVarIO False
  routes <- newConnection defaultSettings host port
  let serving =
        Serving
          { network,
            node = nodeAnswers beforeFollowing HealthLimits {blockTimeout = options.blockTimeout, txTimeout = options.txTimeout} (showVersion Paths.version) node,
            readBlock = Range.readBlock routes kinds,
            nodeFacts = (\state -> state.facts) <$> readNodeState node
          }
  source <- followerSource serving readers
  claimHold <- newClaimHold linking.locks
  let access = NodeAccess {node, restHost = host, restPort = port, modeWriter = writer, claimPlace = linking.claimPlace, claimHold}
      app = compressed (application (logLine logs) defaultLimits gate source)
      ready = do
        say ("Serving the wallet index on " <> walletHost <> ":" <> show options.port <> " with " <> show cores <> " cores.")
        say ("It follows the node through its RPC at " <> linking.described <> ", its REST interface and its ZeroMQ notifications.")
      following = withAsync (tellCourse network logs node readers) $ \_ ->
        trySync (followWallet (followSettings kinds limits.budget limits.ceiling) access readers (logLine logs) (readTVar stop >>= check)) >>= \case
          Right StoppedBySignal -> pure Nothing
          -- Written in the log by the follower
          Right (EndedFor why) -> pure (Just why)
          Left failure -> do
            let why = "Cannot follow the chain: " <> show failure
            Just why <$ trySync (logLine logs (describeEnded (EndedFor why)))
      halt running = atomically (writeTVar stop True) >> void (waitCatch running)
  served <- serveBeside logs Listen {host = walletHost, port = options.port, ready} onSignal Work {run = following, halt} app `finally` (closeFollower readers >> closeConnection routes)
  when (isJust served) exitFailure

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
-- index has the node's chain and each time that more are ('refusedLine'). It peeks at the state that the
-- routes read, and at what the node said of itself last, every half
-- second, and holds only the keys of the refused addresses told.
tellCourse :: Network -> Log -> Follow.Node -> Index.Readers Follower -> IO ()
tellCourse network logs node readers = reading Nothing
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
              say (readingLine newest height) >> wait >> reading (Just now)
          | otherwise -> wait >> reading lastLine
        Following -> settling Nothing
        Ended _ -> pure ()
        behind -> say (describeStage behind) >> following behind Set.empty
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
              unless (isJust (Index.walletCarried follower.wallet)) (mapM_ say line)
              wait >> settling next
          -- The mark of the first sync goes a moment after the node's
          -- download, once the follower has seen the node whole
          | Index.walletSync follower.wallet == Just Index.FirstSyncRuns -> wait >> settling told
          | otherwise -> say (caughtUpLine newest) >> following Following Set.empty
        -- What the node says of itself is not known yet
        (Following, Nothing) -> wait >> settling told
        (Ended _, _) -> pure ()
        (stage, _) -> say (describeStage stage) >> following stage Set.empty
    -- The stage and the keys of the refused addresses that the log has told
    following :: Stage -> Set AddressKey -> IO ()
    following told refused = do
      follower <- peekReaders readers
      let now = refusedKeys follower.wallet
      unless (now `Set.isSubsetOf` refused) $
        mapM_ (logLine logs . Text.unpack) (uncurry refusedLine (newlyRefused network follower.wallet refused))
      case follower.stage of
        -- The follower writes why in the log
        Ended _ -> pure ()
        stage
          | sameStage stage told -> wait >> following told now
          | otherwise -> logLine logs (describeStage stage) >> wait >> following stage now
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
