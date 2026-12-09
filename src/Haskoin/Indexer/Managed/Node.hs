{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The node that the indexer runs: its start, its watch and its stop.
--
-- == The problem
--
-- By default the user runs no node: the indexer starts a @bitcoind@ of
-- its own, in a folder of its own, and stops it when it stops. A node
-- holds the chain in files that a hard stop can damage, and a node that
-- lost its files downloads the chain again, for days. So the indexer
-- must never kill its node, must not start a second one on the same
-- folder, and must find again a node that outlived it.
--
-- == The design
--
-- 'withManagedNode' starts the node, runs an action beside it, and stops
-- the node when the action ends, however it ends.
--
-- __The start.__ The node is a child of the indexer, in a session of
-- its own, so that a Ctrl-C in the terminal reaches the indexer alone,
-- which then stops the node in its turn. One function in C starts it,
-- with nothing to read on its standard input
-- ("Haskoin.Indexer.Managed.Spawn"). It gets its settings as
-- arguments ("Haskoin.Indexer.Managed.Command"), with two ports that the
-- indexer found free on this machine: those of the last run of the node
-- when they still are, so that a user who calls @bitcoin-cli@ on the
-- node keeps its port from one start to the next. The indexer writes the
-- process and the ports in the file @indexer-node@ of the data folder,
-- and what the node writes on its standard error, which is why a start
-- failed, in @indexer-bitcoind.err@ there.
--
-- __Confined.__ Each start, the first and those of the watch, confines
-- the node to its folder and to the folders of the system, and refuses it
-- Unix sockets, on a system that can: "Haskoin.Indexer.Managed.Confine"
-- says why, what the rule holds, and what happens on a system that
-- cannot. The first start says which, in one line ('Confining'), before
-- the node runs. A node taken again was confined, or not, by the start
-- that made it.
--
-- __A node that is there already.__ An indexer that was killed leaves
-- its node running, which is the safe thing for the node's files. The
-- next start reads @indexer-node@, and when that process still runs with
-- this data folder among its arguments, the indexer takes it as its
-- node, with the ports of the file, and starts none.
--
-- __Ready.__ A node that starts loads its files before its RPC answers,
-- for seconds or minutes. The indexer waits for it, and says what the
-- node says that it does. A node that ends before it answers, at this
-- first start, ends the indexer with the last line of the node's errors:
-- another program holds its folder or its port, or the program is not a
-- @bitcoind@.
--
-- __One network in a folder.__ Bitcoin Core and Bitcoin Cash Node keep
-- the blocks of mainnet in @blocks@ of the data folder, and those of a
-- test network in a subfolder of its name. A node of another network
-- given the folder of a node would add its subfolder there, read the
-- @bitcoin.conf@ of that node, and get the node file of the indexer at
-- the root, which notes one node only. So a start refuses a data folder
-- that holds the blocks of another network and none of its own
-- ('otherNetworkBlocks'), whoever made it, in both modes, before it
-- writes there: such a folder is a mistake of @--node-data@ most often,
-- and another folder costs nothing.
--
-- __The watch.__ When the node ends by itself later, the indexer says
-- so, with the last line of the node's errors, and starts it again on
-- the same ports after 5 seconds. A node that ends within a minute of
-- its start waits twice as long each time, up to a minute. The follower
-- of the chain reaches the node again by itself, as it does with a node
-- that the user runs.
--
-- __The stop.__ The indexer sends the node SIGTERM, on which Bitcoin
-- Core and Bitcoin Cash Node stop as on their command @stop@, also while
-- they start, and waits
-- for the process to end, with no limit: a node writes its cache to the
-- drive first, which can take minutes. A second signal to the indexer
-- does not end the wait, and a line of the stop that cannot be written
-- does not skip it. The indexer never sends SIGKILL. A node that
-- has ended already, by itself or by the stop of another indexer, is not
-- stopped again: the indexer asks @\/proc@ whether its process still
-- runs, since the thread that waits for the process can learn of its end
-- later.
--
-- == The node of wallet mode
--
-- 'withWalletNode' runs the node of wallet mode with the same start, the
-- same watch and the same stop, and three differences, all because the
-- indexer deletes that node's blocks itself, once it has read them.
--
-- __The death signal.__ The node gets SIGTERM from the system when the
-- indexer ends, however it ends, a @kill -9@ included, and stops cleanly
-- ("Haskoin.Indexer.Managed.Spawn"). A node left running would keep
-- every new block, since @prune=1@ deletes nothing by itself. A prune
-- target that the node keeps by itself (@prune=550@ or more) would bound
-- it without the indexer, but would delete the blocks that the indexer
-- has not read.
--
-- __No adoption.__ A node that a wallet index left from before is either
-- stopping (it got its signal) or was started without the signal. The
-- start stops it (SIGTERM, then a wait for its end, as a stop does), and
-- starts its own; after a crash, that costs one start of the node.
--
-- __Whose folder.__ The node file of wallet mode has two more lines,
-- @mode wallet@ and @index@ with the id of the index, which a copy of
-- the folder of the index keeps ("Haskoin.Indexer.Managed.IndexId"):
-- the lock of the folder refuses a second indexer only while the first
-- runs, and a start of wallet mode on the folder of a whole index, or of
-- another wallet index, would prune its blocks for good. So before it
-- stops or starts any node, the start needs a t'Cleared' folder: the
-- node file names this index, or there is no node file and no block file
-- ('checkNodeFolder'); otherwise the user has said yes to the question
-- of a node of the user's ('agreed'). The whole index keeps its node file
-- of three lines and its strict reader, which takes the file of wallet
-- mode for one not written whole: it finds no node to take, and starts
-- its own, with @-prune=0@, which a node that has pruned refuses. It
-- names no index: it never deletes a block, and takes again only a node
-- that runs on the folder, so a copy of its folder starts as the folder
-- did.
--
-- What is pure is apart and tested alone: the file @indexer-node@
-- ('renderNodeFile', 'parseNodeFile', 'renderOwnedNodeFile',
-- 'parseOwnedNodeFile'), the owner of a node folder ('otherOwner'), the
-- refusal of a folder of another network ('describeOtherNetwork') and
-- the test of a process by its arguments ('runsOn').
module Haskoin.Indexer.Managed.Node
  ( -- * The node
    ManagedNode,
    NodeEvent (..),
    describeNodeEvent,
    StartFailure (..),
    describeStartFailure,
    Readiness (..),
    withManagedNode,
    nodePorts,
    otherNetworkBlocks,
    describeOtherNetwork,

    -- * The node of wallet mode
    withWalletNode,
    Cleared,
    OthersFolder (..),
    OtherOwner (..),
    checkNodeFolder,
    agreed,
    describeOtherOwner,

    -- * Pure parts
    NodeFile (..),
    renderNodeFile,
    parseNodeFile,
    Owner (..),
    renderOwnedNodeFile,
    parseOwnedNodeFile,
    otherOwner,
    runsOn,
    nodeFilePath,
    errorsPath,
  )
where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, readMVar, threadDelay, tryReadMVar)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVarIO, writeTVar)
import Control.Exception (IOException, bracket, displayException, finally, mask_, onException, try, uninterruptibleMask_)
import Control.Monad (filterM, unless, when)
import Data.ByteString.Char8 qualified as C
import Data.List (sort)
import Data.Maybe (isJust, listToMaybe)
import Data.Void (Void)
import GHC.Clock (getMonotonicTime)
import Haskoin.Indexer.Build.Drive (writeDurably)
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Managed.Command (NodeSettings (..), Ports (..), nodeArguments, walletArguments)
import Haskoin.Indexer.Managed.Confine (System (..), confinementFor, describeSystem, probeSystem)
import Haskoin.Indexer.Managed.IndexId (IndexId, indexIdText, parseIndexId)
import Haskoin.Indexer.Managed.Spawn (Child (..), Program (..), startChild)
import Haskoin.Indexer.Node.BlocksFolder (hasBlockFiles)
import Haskoin.Indexer.Options (blocksPath)
import Haskoin.Network.Data (Network (..))
import Network.Socket (Family (..), SockAddr (..), SocketOption (..), SocketType (..), bind, close, defaultProtocol, setSocketOption, socket, socketPort, tupleToHostAddress)
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.FilePath ((</>))
import System.IO (readFile')
import System.Posix.Signals (sigTERM, signalProcess)
import System.Posix.Types (ProcessID)
import Text.Read (readMaybe)

-- | What the indexer notes of its node, in the file @indexer-node@ of the
-- node's data folder.
data NodeFile = NodeFile
  { -- | the process of the node
    pid :: !ProcessID,
    ports :: !Ports
  }
  deriving (Eq, Show)

-- | The file @indexer-node@ of a data folder.
nodeFilePath :: FilePath -> FilePath
nodeFilePath folder = folder </> "indexer-node"

-- | The file of a data folder that takes what the node writes on its
-- standard error.
errorsPath :: FilePath -> FilePath
errorsPath folder = folder </> "indexer-bitcoind.err"

-- | The lines of the file @indexer-node@. The port of the notifications
-- is on the line @sequence@, the first notification that it carried, on
-- Bitcoin Cash Node too: the files of the nodes of earlier releases of
-- the indexer stay readable.
renderNodeFile :: NodeFile -> String
renderNodeFile file = unlines ["pid " <> show file.pid, "rpc " <> show file.ports.rpc, "sequence " <> show file.ports.notifications]

-- | What a file @indexer-node@ says, or 'Nothing' for one that the
-- indexer did not write whole.
parseNodeFile :: String -> Maybe NodeFile
parseNodeFile text = case map words (lines text) of
  [["pid", pid], ["rpc", rpc], ["sequence", channel]] -> NodeFile <$> (fromInteger <$> readMaybe pid) <*> (Ports <$> readMaybe rpc <*> readMaybe channel)
  _ -> Nothing

-- | Whether the arguments of a process, as @\/proc\/PID\/cmdline@ gives
-- them, are those of a node on a data folder: the system gives a number
-- of process again to another program once the first has ended.
runsOn :: FilePath -> C.ByteString -> Bool
runsOn folder arguments = C.pack ("-datadir=" <> folder) `elem` C.split '\0' arguments

-- | Whose node it is, which decides how it is started, noted and found
-- again: see the head of the module.
data Owner
  = -- | the whole index: no death signal, a node file of three lines, and
    -- a node left from before taken again
    WholeIndex
  | -- | a wallet index, by its id: the death signal, two more lines in
    -- the node file, and a node left from before stopped
    WalletIndex !IndexId
  deriving (Eq, Show)

-- | The lines of the file @indexer-node@ of a node of an owner: those of
-- 'renderNodeFile', then, in wallet mode, @mode wallet@ and @index@ with
-- the id of the index.
renderOwnedNodeFile :: Owner -> NodeFile -> String
renderOwnedNodeFile owner file = renderNodeFile file <> case owner of
  WholeIndex -> ""
  WalletIndex index -> unlines ["mode wallet", "index " <> indexIdText index]

-- | What a file @indexer-node@ of either mode says, or 'Nothing' for one
-- that the indexer did not write whole.
parseOwnedNodeFile :: String -> Maybe (Owner, NodeFile)
parseOwnedNodeFile text = case splitAt 3 (lines text) of
  (noted, []) -> (WholeIndex,) <$> parseNodeFile (unlines noted)
  (noted, [mode, index])
    | ["mode", "wallet"] <- words mode,
      ["index", name] <- words index ->
        (,) <$> (WalletIndex <$> parseIndexId name) <*> parseNodeFile (unlines noted)
  _ -> Nothing

-- | Who else's files a node folder holds, for a start of wallet mode.
data OtherOwner
  = -- | the node of a whole index: its node file
    AWholeIndex
  | -- | the node of another wallet index: its node file names the id of
    -- that index
    AWalletIndex !IndexId
  | -- | block files and no node file, or a node file that the indexer
    -- did not write whole: a node of the user's, most often
    Unknown
  deriving (Eq, Show)

-- | Whose a node folder is, for a start of the wallet index of this id,
-- from its node file, if any, and whether it holds block files:
-- 'Nothing' when this index may use it, its node file naming this index,
-- or a new folder with neither.
otherOwner :: IndexId -> Maybe String -> Bool -> Maybe OtherOwner
otherOwner index noted blocks = case parseOwnedNodeFile <$> noted of
  Just (Just (WalletIndex other, _))
    | other == index -> Nothing
    | otherwise -> Just (AWalletIndex other)
  Just (Just (WholeIndex, _)) -> Just AWholeIndex
  Just Nothing -> Just Unknown
  Nothing -> if blocks then Just Unknown else Nothing

-- | A node folder that a start of wallet mode may use, for the index of
-- this id: the only way to 'withWalletNode'. Made by 'checkNodeFolder'
-- or by 'agreed', so that no node is stopped, started or pruned on a
-- folder that holds another's blocks before the user has said yes.
data Cleared = Cleared
  { index :: !IndexId,
    folder :: !FilePath
  }

-- | A node folder that holds another's files: see 'OtherOwner'.
data OthersFolder = OthersFolder
  { index :: !IndexId,
    folder :: !FilePath,
    owner :: !OtherOwner
  }
  deriving (Eq, Show)

-- | Whether a start of the wallet index of this id may use a node folder
-- of a network: see 'otherOwner'. Reads the folder, and changes nothing.
checkNodeFolder :: IndexId -> Network -> FilePath -> IO (Either OthersFolder Cleared)
checkNodeFolder index network folder = do
  noted <- either (\(_ :: IOException) -> Nothing) Just <$> try (readFile' (nodeFilePath folder))
  blocks <- hasBlockFiles (blocksPath network folder)
  pure $ case otherOwner index noted blocks of
    Nothing -> Right Cleared {index, folder}
    Just owner -> Left OthersFolder {index, folder, owner}

-- | The folder of another, once the user has said yes to the question of
-- a node of the user's on it: wallet mode may then stop its node and
-- prune its blocks.
agreed :: OthersFolder -> Cleared
agreed others = Cleared {index = others.index, folder = others.folder}

-- | Whose files a node folder holds, in a few words, for the question.
-- A proposal.
describeOtherOwner :: OtherOwner -> String
describeOtherOwner = \case
  AWholeIndex -> "the node of a whole index of haskoin-indexer"
  AWalletIndex other -> "the node of another wallet index of haskoin-indexer, whose file index-id holds " <> indexIdText other
  Unknown -> "the blocks of a node that haskoin-indexer did not start"

-- | The folder of the blocks of another network that a data folder
-- holds, when it holds none of this network: see the head of the module.
-- The blocks of mainnet are in @blocks@, and those of a test network in
-- @blocks@ of a subfolder; a folder that is not there, or that cannot be
-- read, holds none.
otherNetworkBlocks :: Network -> FilePath -> IO (Maybe FilePath)
otherNetworkBlocks network folder = do
  own <- holds (blocksPath network folder)
  if own
    then pure Nothing
    else do
      names <- either (\(_ :: IOException) -> []) sort <$> try (listDirectory folder)
      let others = (folder </> "blocks") : [folder </> name </> "blocks" | name <- names]
      listToMaybe <$> filterM holds (filter (/= blocksPath network folder) others)
  where
    holds blocks = either (\(_ :: IOException) -> False) id <$> try (hasBlockFiles blocks)

-- | Why a start refuses a data folder of the node of a network, given the
-- folder of the blocks of another network that it holds.
describeOtherNetwork :: Network -> FilePath -> FilePath -> String
describeOtherNetwork network folder blocks =
  "The folder " <> folder <> " holds the blocks of a node of another network, in " <> blocks <> ", and none of " <> network.name <> ". The indexer runs its node of " <> network.name <> " in a folder of that network only: give it another folder with --node-data."

-- | The node of the indexer.
data ManagedNode = ManagedNode
  { owner :: !Owner,
    settings :: !NodeSettings,
    -- | the arguments that each spawn adds, asked at that spawn: none for
    -- the whole index; @-reindex@ for the node of wallet mode while the
    -- mode file wants it
    added :: IO [String],
    running :: !(TVar Child)
  }

-- | The ports of the node.
nodePorts :: ManagedNode -> Ports
nodePorts node = node.settings.ports

-- | What happens to the node, for the log.
data NodeEvent
  = -- | the indexer starts a node in this data folder
    Starting !FilePath
  | -- | how the system lets the indexer confine that node, before its
    -- first start: never 'CannotConfine', which ends the start
    Confining !System
  | -- | a node of the indexer runs already on this data folder
    Found !FilePath
  | -- | the node ended by itself, with the last line of its errors; it
    -- is started again after so many seconds
    Ended !(Maybe String) !Int
  | -- | the node could not be started again, with the reason; the next
    -- try comes after so many seconds
    NotStarted !String !Int
  | -- | the indexer has started the node again
    Again
  | -- | what the node says that it does before its RPC answers
    Loading !String
  | -- | the indexer stops the node
    Stopping
  | -- | the node has stopped
    Stopped
  | -- | in wallet mode, a node that an earlier run left runs on this
    -- data folder: the indexer stops it, and starts it again
    LeftBefore !FilePath
  deriving (Eq, Show)

-- | The line of an event.
describeNodeEvent :: NodeEvent -> String
describeNodeEvent = \case
  Starting folder -> "Starting the node of the indexer, with its files in " <> folder <> "."
  Confining system -> describeSystem system
  Found folder -> "The node of the indexer runs already, with its files in " <> folder <> ": the indexer uses it."
  Ended why wait -> "The node stopped by itself" <> maybe "" (\line -> ", and said: " <> line) why <> ". The indexer starts it again in " <> show wait <> " s."
  NotStarted why wait -> "The node did not start: " <> why <> " The indexer tries again in " <> show wait <> " s."
  Again -> "The indexer has started the node again."
  Loading what -> "The node is starting: " <> what
  Stopping -> "Stopping the node, which writes its data to the drive first: this can take minutes."
  Stopped -> "The node has stopped."
  LeftBefore folder -> "A node that an earlier run of the indexer started still runs, with its files in " <> folder <> ": the indexer stops it, and starts it again."

-- | Why the node did not start.
data StartFailure
  = -- | the program cannot be run, with its path and the reason
    NoProgram !FilePath !String
  | -- | the data folder cannot be used, with the reason
    NoFolder !FilePath !String
  | -- | the node ended before its RPC answered, with the last line of
    -- its errors
    EndedAtStart !(Maybe String)
  deriving (Eq, Show)

-- | Whether the RPC of the node answers.
data Readiness
  = Ready
  | -- | not yet: the node loads its files, and says what it does
    Warming !String
  | -- | not yet, and the node says nothing
    Silent
  deriving (Eq, Show)

-- | A sentence that says why the node did not start.
describeStartFailure :: StartFailure -> String
describeStartFailure = \case
  NoProgram path why -> "The indexer cannot run " <> path <> ": " <> why <> "."
  NoFolder path why -> "The indexer cannot use the folder " <> path <> " for its node: " <> why <> "."
  EndedAtStart why -> "The node ended as it started" <> maybe "." (\line -> ", and said: " <> line) why

-- | Runs an action beside the node of the indexer, on a data folder and
-- with a program: the node that runs there already, or one that it
-- starts, on ports that it finds. The action runs once the RPC of the
-- node answers, which the third argument asks, given the ports. The node
-- is watched meanwhile, and stopped after the action: see the head of
-- the module. The first argument takes the lines of the log.
withManagedNode :: (NodeEvent -> IO ()) -> FilePath -> (Ports -> NodeSettings) -> (Ports -> IO Readiness) -> (ManagedNode -> IO a) -> IO (Either StartFailure a)
withManagedNode tell = withNodeOf WholeIndex (pure []) tell

-- | 'withManagedNode' for the node of wallet mode, on a folder cleared
-- for that index: see the head of the module. The node starts with
-- 'walletArguments', the arguments that the action given asks at each
-- spawn, the first and each start again after an end of its own, and
-- the death signal; a node that runs there already is stopped first,
-- and started again.
withWalletNode :: (NodeEvent -> IO ()) -> Cleared -> IO [String] -> (Ports -> NodeSettings) -> (Ports -> IO Readiness) -> (ManagedNode -> IO a) -> IO (Either StartFailure a)
withWalletNode tell cleared added = withNodeOf (WalletIndex cleared.index) added tell cleared.folder

-- | The node of an owner beside an action: see 'withManagedNode'.
withNodeOf :: Owner -> IO [String] -> (NodeEvent -> IO ()) -> FilePath -> (Ports -> NodeSettings) -> (Ports -> IO Readiness) -> (ManagedNode -> IO a) -> IO (Either StartFailure a)
withNodeOf owner added tell folder settingsWith ready action = do
  made <- try (createDirectoryIfMissing True folder)
  case made of
    Left (e :: IOException) -> pure (Left (NoFolder folder (displayException e)))
    Right () ->
      -- Masked from the start to the end of the stop: a signal between
      -- the two cannot leave a node that the indexer forgot
      bracket (mask_ start) (either (const (pure ())) stop) $ \case
        Left failure -> pure (Left failure)
        Right node ->
          answers node Nothing >>= \case
            Left failure -> pure (Left failure)
            Right () -> Right <$> withAsync (watch tell node) (\_ -> action node)
  where
    -- Waits for the RPC, and says each new thing that the node does
    answers node said = do
      running <- readTVarIO node.running
      gone <- isJust <$> tryReadMVar running.ended
      if gone
        then Left . EndedAtStart <$> lastError folder
        else
          ready node.settings.ports >>= \case
            Ready -> pure (Right ())
            Warming what | said /= Just what -> tell (Loading what) >> pause >> answers node (Just what)
            _ -> pause >> answers node said
    pause = threadDelay 500000
    start = case owner of
      WholeIndex ->
        adopted folder >>= \case
          Just (file, running) -> do
            tell (Found folder)
            Right . ManagedNode owner (settingsWith file.ports) added <$> newTVarIO running
          Nothing -> fresh
      WalletIndex _ -> stopLeft >> fresh
    fresh = do
      ports <- portsFor owner folder
      let settings = settingsWith ports
      tell (Starting folder)
      -- The line before the node runs: a line that throws leaves no node
      probed <- try probeSystem
      case probed of
        Right system | told system -> tell (Confining system)
        _ -> pure ()
      either (\(e :: IOException) -> pure (Left (displayException e))) (spawn owner settings added) probed >>= \case
        Left why -> pure (Left (NoProgram settings.binary why))
        Right running -> Right . ManagedNode owner settings added <$> newTVarIO running
    told = \case
      CannotConfine {} -> False
      _ -> True
    -- Not the indexer's child: the end is seen in /proc, as for a node
    -- taken again. With no limit, as a stop
    stopLeft =
      notedIn owner folder >>= mapM_ (\file -> do
        there <- alive folder file.pid
        when there $ do
          tell (LeftBefore folder)
          -- As in the stop below, the line does not hold the stop
          tell Stopping `finally` do
            _ <- try (signalProcess sigTERM file.pid) :: IO (Either IOException ())
            let wait = alive folder file.pid >>= \still -> when still (threadDelay 500000 >> wait)
            wait
          tell Stopped)
    stop node = do
      running <- readTVarIO node.running
      over <- hasEnded node.settings.folder running
      unless over $ do
        -- The node stops even when the line cannot be written, as on a
        -- standard output whose reader has ended: the line throws, and
        -- the node would run on with nothing to stop it
        tell Stopping `finally` do
          -- Gone between the two lines: nothing to stop
          _ <- try (signalProcess sigTERM running.pid) :: IO (Either IOException ())
          -- A second signal to the indexer does not end the wait: the
          -- indexer would leave a node that still writes its files
          uninterruptibleMask_ (readMVar running.ended)
        tell Stopped

-- | Whether a node has ended: the thread that waits for its process has
-- seen it end, or the process no longer runs as a node on the data
-- folder.
--
-- The second test sees an end at once. A node that the indexer started
-- is its child: from its end until the thread that waits for it runs
-- again, its process is a zombie, which gives no arguments. With the
-- first test alone, a stop in that moment said that it stopped a node
-- that had ended, and sent SIGTERM to a number of process that the
-- system may have given to another program. That happened when a second
-- indexer had taken the node and stopped it, or when the node ended by
-- itself as the indexer stopped.
hasEnded :: FilePath -> Child -> IO Bool
hasEnded folder running = do
  seen <- isJust <$> tryReadMVar running.ended
  if seen then pure True else not <$> alive folder running.pid

-- | The node that the file @indexer-node@ of a data folder names, when
-- its process still runs on that folder.
adopted :: FilePath -> IO (Maybe (NodeFile, Child))
adopted folder = do
  noted <- notedIn WholeIndex folder
  case noted of
    Nothing -> pure Nothing
    Just file -> do
      there <- alive folder file.pid
      if not there
        then pure Nothing
        else do
          ended <- newEmptyMVar
          let wait = do
                still <- alive folder file.pid
                if still then threadDelay 500000 >> wait else putMVar ended ()
          _ <- forkIO wait
          pure (Just (file, Child {pid = file.pid, ended}))

-- | What the file @indexer-node@ of a data folder says, if it is there
-- and whole, as an owner reads it: the whole index reads only its own
-- form ('parseNodeFile'), wallet mode both.
notedIn :: Owner -> FilePath -> IO (Maybe NodeFile)
notedIn owner folder = either (\(_ :: IOException) -> Nothing) parse <$> try (readFile (nodeFilePath folder))
  where
    parse = case owner of
      WholeIndex -> parseNodeFile
      WalletIndex _ -> fmap snd . parseOwnedNodeFile

-- | Whether a process runs, as a node on a data folder.
alive :: FilePath -> ProcessID -> IO Bool
alive folder pid = either (\(_ :: IOException) -> False) (runsOn folder) <$> try (C.readFile ("/proc" </> show pid </> "cmdline"))

-- | Starts the node of an owner, confined as the system allows, and
-- notes it in its data folder: the node, or why the program did not run
-- or could not be confined. A node that cannot be noted is stopped: no
-- later start would find it, and the whole index would start a second
-- node on the folder.
--
-- A stop of the indexer in the meantime, such as Ctrl-C while the loader
-- lists the libraries of the program, is not a failure of the start: it
-- goes on as a stop, after the node, if it runs, has stopped.
spawn :: Owner -> NodeSettings -> IO [String] -> System -> IO (Either String Child)
spawn owner settings added system =
  trySync (added >>= \more -> startChild . program more =<< confinementFor system settings.folder settings.binary) >>= \case
    Left e -> pure (Left (displayException e))
    Right child ->
      (trySync (writeDurably (nodeFilePath settings.folder) (C.pack (renderOwnedNodeFile owner NodeFile {pid = child.pid, ports = settings.ports}))) `onException` stopChild child) >>= \case
        Right () -> pure (Right child)
        Left e -> stopChild child >> pure (Left (displayException e))
  where
    stopChild child = do
      _ <- try (signalProcess sigTERM child.pid) :: IO (Either IOException ())
      uninterruptibleMask_ (readMVar child.ended)
    program more confinement = case owner of
      WholeIndex -> Program {path = settings.binary, arguments = nodeArguments settings <> more, errors, deathSignal = Nothing, confinement}
      WalletIndex _ -> Program {path = settings.binary, arguments = walletArguments settings <> more, errors, deathSignal = Just sigTERM, confinement}
    errors = errorsPath settings.folder

-- | 'spawn', after a probe of the system: the start of the watch, which
-- says nothing of the confinement.
spawnAgain :: Owner -> NodeSettings -> IO [String] -> IO (Either String Child)
spawnAgain owner settings added = try probeSystem >>= either (\(e :: IOException) -> pure (Left (displayException e))) (spawn owner settings added)

-- | Starts the node again each time that it ends by itself.
watch :: (NodeEvent -> IO ()) -> ManagedNode -> IO Void
watch tell node = getMonotonicTime >>= go firstWait
  where
    go wait started = do
      running <- readTVarIO node.running
      readMVar running.ended
      lived <- subtract started <$> getMonotonicTime
      -- A node that ran for a while is started again soon; one that
      -- ends as it starts, less and less often
      let now = if lived > 60 then firstWait else wait
      said <- lastError node.settings.folder
      tell (Ended said now)
      again now
      go (min 60 (2 * now)) =<< getMonotonicTime
    again wait = do
      threadDelay (wait * 1000000)
      -- Masked: a stop of the indexer between the start and its note
      -- would leave a node that nothing stops
      mask_ (spawnAgain node.owner node.settings node.added >>= either (pure . Left) (\running -> Right <$> atomically (writeTVar node.running running))) >>= \case
        Right () -> tell Again
        Left why -> do
          let next = min 60 (2 * wait)
          tell (NotStarted (why <> ".") next)
          again next
    firstWait = 5

-- | The last line that the node wrote on its standard error, if any.
lastError :: FilePath -> IO (Maybe String)
lastError folder = either (\(_ :: IOException) -> Nothing) (listToMaybe . reverse . filter (not . null) . lines) <$> try (readFile (errorsPath folder))

-- | The ports of a node to start on a data folder: those of its last
-- run when no program listens on them, or two that are free. Another
-- program can take one before the node does: the node then fails to
-- start, and says so.
portsFor :: Owner -> FilePath -> IO Ports
portsFor owner folder =
  notedIn owner folder >>= \case
    Just file -> do
      free <- and <$> mapM (fmap isJust . listenOn) [file.ports.rpc, file.ports.notifications]
      if free then pure file.ports else fresh
    Nothing -> fresh
  where
    fresh = Ports <$> anyPort <*> anyPort
    anyPort = maybe (ioError (userError "this machine has no free port")) pure =<< listenOn 0

-- | Listens for a moment on a port of this machine, or on any free one
-- for 0: the port, or 'Nothing' when a program holds it.
listenOn :: Int -> IO (Maybe Int)
listenOn port = bracket (socket AF_INET Stream defaultProtocol) close $ \listener -> do
  -- As Bitcoin Core listens: a port that a node left a moment ago,
  -- whose last connections the system still remembers, is free
  setSocketOption listener ReuseAddr 1
  bound <- try (bind listener (SockAddrInet (fromIntegral port) (tupleToHostAddress (127, 0, 0, 1))))
  case bound of
    Left (_ :: IOException) -> pure Nothing
    Right () -> Just . fromIntegral <$> socketPort listener
